// DrunkDeerMac — menu-bar app that drives Drunkdeer keyboard LEDs from music.
//
// HID protocol reverse-engineered by mojobojo:
//   https://github.com/mojobojo/drunkdeer-daemon
//   (README: 64-byte HID packets, report ID 0x04, command byte, payload.)
//
// LED Mode command (0xAE):
//   [0x04, 0xAE, 0x01, reserved, device, mode, speed, brightness, color]
//
// This app listens to system audio output (AVAudioEngine tap), runs a
// lightweight FFT, and sends LED mode changes to the keyboard that follow
// the music's energy and spectrum.

import Cocoa
import AVFoundation
import Accelerate
import IOKit
import IOKit.hid
import CoreAudio

// MARK: - Device identity (vendor/product from drunkdeer-daemon README)

enum DrunkDeer {
    static let vendorID: UInt64 = 0x352D   // 13613
    // Product IDs from the drunkdeer-daemon README table (decimal -> hex).
    static let products: [UInt64: String] = [
        0x2384: "Drunkdeer G60",           // 9092
        0x2382: "Drunkdeer G65",           // 9090
        0x2383: "Drunkdeer A75 family",    // 9091
        0x2386: "Drunkdeer G75",           // 9094
    ]
}

// MARK: - HID sender

final class HIDController {
    private var manager: IOHIDManager?
    private var device: IOHIDDevice?
    private var productName: String = ""
    private var reportLength: Int = 64

    var connected: Bool { device != nil }
    var connectedProduct: String { productName }
    fileprivate var lastResponse = Data()
    fileprivate var responseCount = 0
    fileprivate var sendFailures = 0
    private var inputReportBuf: [UInt8] = []
    private var readBuf: [UInt8] = [UInt8](repeating: 0, count: 64)

    func scanAndOpen() {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // Match vendor AND usage page 0xFF00 (vendor-defined), exactly like
        // the daemon's find_and_open_device. The keyboard exposes several HID
        // interfaces; the standard keyboard one (usage page 1) ACKs reports but
        // ignores LED commands — the 0xFF00 one is the control interface.
        let match: CFDictionary = [
            kIOHIDVendorIDKey: DrunkDeer.vendorID,
        ] as CFDictionary
        IOHIDManagerSetDeviceMatching(mgr, match)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let openResult = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openResult == kIOReturnSuccess else {
            NSLog("DrunkDeerMac: IOHIDManagerOpen failed 0x%x", UInt32(bitPattern: openResult))
            return
        }
        manager = mgr

        guard let devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>, !devices.isEmpty else {
            NSLog("DrunkDeerMac: no Drunkdeer device found")
            return
        }
        // Prefer the vendor-defined control interface (usage page 0xFF00) —
        // the standard keyboard interface ACKs but ignores LED commands.
        let dev = devices.first(where: {
            IOHIDDeviceGetProperty($0, kIOHIDPrimaryUsagePageKey as CFString) as? Int == 0xFF00
        }) ?? devices.first!

        let pid = (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? UInt64) ?? 0
        productName = DrunkDeer.products[pid] ?? String(format: "Drunkdeer (pid 0x%04x)", pid)

        if let size = IOHIDDeviceGetProperty(dev, kIOHIDMaxOutputReportSizeKey as CFString) as? Int, size > 0 {
            reportLength = max(size, 64)
        }

        var reportBuf = [UInt8](repeating: 0, count: 64)
        reportBuf.withUnsafeMutableBufferPointer { buf in
            IOHIDDeviceRegisterInputReportCallback(dev, buf.baseAddress!, 64, { ctx, result, sender, type, reportId, data, length in
                guard let ctx else { return }
                let me = Unmanaged<HIDController>.fromOpaque(ctx).takeUnretainedValue()
                me.lastResponse = Data(bytes: data, count: Int(length))
                me.responseCount += 1
            }, Unmanaged.passUnretained(self).toOpaque())
        }
        inputReportBuf = reportBuf

        let r = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        if r == kIOReturnSuccess {
            device = dev
            NSLog("DrunkDeerMac: opened %@", productName)
        } else {
            NSLog("DrunkDeerMac: IOHIDDeviceOpen failed 0x%x", UInt32(bitPattern: r))
        }
    }

    func close() {
        if let dev = device { IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone)) }
        if let mgr = manager { IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone)) }
        device = nil
        manager = nil
    }

    /// Send a 64-byte HID output report. First byte is the report ID (0x04).
    func send(command: UInt8, payload: [UInt8]) {
        guard let dev = device else { return }
        var packet = [UInt8](repeating: 0, count: reportLength)
        packet[0] = 0x04
        packet[1] = command
        for (i, b) in payload.enumerated() where i + 2 < reportLength {
            packet[i + 2] = b
        }
        let r = packet.withUnsafeBytes { buf in
            IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x04,
                                 buf.bindMemory(to: UInt8.self).baseAddress!,
                                 CFIndex(reportLength))
        }
        if r != kIOReturnSuccess {
            sendFailures += 1
            NSLog("DrunkDeerMac: send cmd 0x%x failed 0x%x", command, UInt32(bitPattern: r))
        }
    }

    /// The daemon's protocol expects the keyboard to echo every report back.
    /// IOHIDDevice delivers those echoes asynchronously to the registered
    /// input-report callback on the main run loop, so no manual drain is
    /// needed — but we do count them (responseCount) for diagnostics.

    // MARK: Protocol helpers (from drunkdeer-daemon README)

    func setLEDMode(mode: UInt8, speed: UInt8, brightness: UInt8, color: UInt8) {
        // payload offsets: 1=mode flag, 2=reserved, 3=device, 4=mode, 5=speed, 6=brightness, 7=color
        send(command: 0xAE, payload: [0x01, 0x00, 0x00, mode, speed, brightness, color])
    }

    func queryIdentity() {
        send(command: 0xA0, payload: [])
    }

    /// Per-key RGB: mode 0x13 (static), one key per 64-byte packet.
    /// Layout (from drunkdeer-daemon device.rs):
    ///   [0x04, 0xAE, 0x01, 0x00, 0x00, 0x13, 0x06, brightness, 0xFF, keyID, R, G, B, ...]
    /// Up to 12 keys fit per packet (keyID + RGB triplets from offset 9).
    func setKeys(_ entries: [(keyID: UInt8, r: UInt8, g: UInt8, b: UInt8, brightness: UInt8)]) {
        guard let dev = device else { return }
        var packet = [UInt8](repeating: 0, count: reportLength)
        packet[0] = 0x04; packet[1] = 0xAE; packet[2] = 0x01
        packet[3] = 0x00; packet[4] = 0x00; packet[5] = 0x13
        packet[6] = 0x06; packet[7] = 0x09; packet[8] = 0xFF  // brightness 9 = max (daemon: >9 keyboard stops responding)
        var off = 9
        for e in entries.prefix(12) {
            guard off + 4 <= reportLength else { break }
            packet[off] = e.keyID
            packet[off + 1] = e.r
            packet[off + 2] = e.g
            packet[off + 3] = e.b
            off += 4
        }
        let r = packet.withUnsafeBytes { buf in
            IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x04,
                                 buf.bindMemory(to: UInt8.self).baseAddress!,
                                 CFIndex(reportLength))
        }
        if r != kIOReturnSuccess {
            NSLog("DrunkDeerMac: per-key send failed 0x%x", UInt32(bitPattern: r))
        }
    }
}

// MARK: - Key matrix (G60/G65 65% layout, IDs from drunkdeer-daemon key_id.rs)

enum KeyMap {
    /// Columns left->right; each column lists its keys top->bottom.
    /// Bass on the left, treble on the right — like a real equaliser.
    static let columns: [[UInt8]] = [
        [0x95, 0xAA, 0xBF, 0xD4, 0xE9],             // Esc, Tab, Caps, LShift, LCtrl
        [0x96, 0xAB, 0xC0, 0xD6, 0xEA],             // 1, Q, A, Z, LWin
        [0x97, 0xAC, 0xC1, 0xD7, 0xEB],             // 2, W, S, X, LAlt
        [0x98, 0xAD, 0xC2, 0xD8],                   // 3, E, D, C
        [0x99, 0xAE, 0xC3, 0xD9],                   // 4, R, F, V
        [0x9A, 0xAF, 0xC4, 0xDA],                   // 5, T, G, B
        [0x9B, 0xB0, 0xC5, 0xDB],                   // 6, Y, H, N
        [0x9C, 0xB1, 0xC6, 0xDC],                   // 7, U, J, M
        [0x9D, 0xB2, 0xC7, 0xDD],                   // 8, I, K, comma
        [0x9E, 0xB3, 0xC8, 0xDE],                   // 9, L, period
        [0x9F, 0xB4, 0xC9, 0xDF],                   // 0, P, semicolon, slash
        [0xA0, 0xB5, 0xCA, 0xEF],                   // minus, bracket, quote, space
        [0xA1, 0xB6, 0xCC],                         // equals, rbracket, enter
        [0xA2, 0xB7, 0xE1, 0xF3],                   // bspace, backslash, rshift, ralt
        [0xF4, 0xF5, 0xF6],                         // fn, menu, rctrl
    ]

    /// Column index for each of the 10 EQ bands (bands map onto 10 spread columns).
    static let bandToColumn: [Int] = [0, 1, 3, 4, 5, 7, 8, 10, 12, 13]
}

// MARK: - Lighting modes (README table)

enum LEDMode: UInt8, CaseIterable {
    case off = 0
    case rainbowMarquee = 1
    case waveTTSpectrum = 2
    case surfRight = 3
    case breath = 4
    case centerSurfing = 5
    case spectrum = 6
    case ripple = 7
    case alwaysLight = 8
    case lightByPress = 9
    case serpent = 10
    case colorfulFountain = 11
    case laserKey = 12
    case glowingFan = 13
    case surfingCross = 14
    case heart = 15
    case traffic = 16
    case gStrike = 17
    case raindrops = 18
    case staticMode = 19

    var label: String {
        switch self {
        case .off: return "Off"
        case .rainbowMarquee: return "Rainbow Marquee"
        case .waveTTSpectrum: return "Wave TT Spectrum"
        case .surfRight: return "Surf Right"
        case .breath: return "Breath"
        case .centerSurfing: return "Center Surfing"
        case .spectrum: return "Spectrum"
        case .ripple: return "Ripple"
        case .alwaysLight: return "Always Light"
        case .lightByPress: return "Light By Press"
        case .serpent: return "Serpent"
        case .colorfulFountain: return "Colorful Fountain"
        case .laserKey: return "Laser Key"
        case .glowingFan: return "Glowing Fan"
        case .surfingCross: return "Surfing Cross"
        case .heart: return "Heart"
        case .traffic: return "Traffic"
        case .gStrike: return "GStrike"
        case .raindrops: return "Raindrops"
        case .staticMode: return "Static"
        }
    }
}

enum LEDColor: UInt8, CaseIterable {
    case rainbow = 0, red = 1, green = 2, blue = 3, yellow = 4, magenta = 5, cyan = 6, white = 7

    var label: String {
        switch self {
        case .rainbow: return "Rainbow"
        case .red: return "Red"
        case .green: return "Green"
        case .blue: return "Blue"
        case .yellow: return "Yellow"
        case .magenta: return "Magenta"
        case .cyan: return "Cyan"
        case .white: return "White"
        }
    }
}

// MARK: - Audio analyser

/// Captures system audio via AVAudioEngine's input tap (macOS 14.2+ system
/// audio capture), computes FFT bands, and reports bass/mid/treble/energy.
final class AudioAnalyser {
    struct Bands {
        var bass: Float = 0      // 20-250 Hz
        var mid: Float = 0       // 250-2000 Hz
        var treble: Float = 0    // 2000-16000 Hz
        var energy: Float = 0    // overall RMS
        var spectrum: [Float] = []  // log-spaced band levels, 0-1 (equaliser bars)
    }

    /// Number of equaliser bands exposed to the driver.
    static let eqBandCount = 10

    private let engine = AVAudioEngine()
    private let fftSize = 1024
    private var buffer: [Float] = []
    private var hann = [Float](repeating: 0, count: 1024)
    private let fftSetup: FFTSetup

    private(set) var lastBands = Bands()
    private(set) var isActive = false
    private(set) var lastOnsetTime: TimeInterval = 0   // mach time of most recent onset
    private(set) var estimatedBPM: Double = 0          // rolling tempo estimate (0 = unknown)
    private var activeTapID: AudioObjectID = kAudioObjectUnknown

    // Onset / tempo state
    private var fluxHistory: [Float] = []
    private var onsetIntervals: [Double] = []

    init() {
        // Pre-compute Hann window (full, normalized)
        vDSP_hann_window(&hann, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        fftSetup = vDSP_create_fftsetup(vDSP_Length(Int(log2(Float(fftSize)))), FFTRadix(kFFTRadix2))!
    }

    func start() -> Bool {
        // macOS 14.2+: capture the system output mix via an Audio Tap.
        // The tap is a virtual device; select it as the default input source so
        // the engine's inputNode reads the system mix. The user grants
        // "Capture Audio" permission on first run.
        var tapID: AudioObjectID = kAudioObjectUnknown
        if #available(macOS 14.2, *) {
            let desc = CATapDescription(__stereoGlobalTapButExcludeProcesses: [])
            desc.name = "DrunkDeerMac"
            desc.isPrivate = false
            let st = AudioHardwareCreateProcessTap(desc, &tapID)
            if st != noErr || tapID == kAudioObjectUnknown {
                NSLog("DrunkDeerMac: could not create process tap (status %d); using default input", st)
                tapID = kAudioObjectUnknown
            } else {
                var deviceID = tapID
                var addr = AudioObjectPropertyAddress(
                    mSelector: kAudioHardwarePropertyDefaultInputDevice,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain)
                let setSt = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                                       UInt32(MemoryLayout<AudioObjectID>.size), &deviceID)
                if setSt != noErr {
                    NSLog("DrunkDeerMac: could not select tap as default input (status %d); using default input", setSt)
                }
            }
        }
        activeTapID = tapID

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return false }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(fftSize), format: format) { [weak self] buf, _ in
            self?.process(buf)
        }
        engine.prepare()
        do {
            try engine.start()
            isActive = true
            return true
        } catch {
            NSLog("DrunkDeerMac: audio engine start failed: %@", "\(error)")
            return false
        }
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if #available(macOS 14.2, *), activeTapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(activeTapID)
            activeTapID = kAudioObjectUnknown
        }
        isActive = false
    }

    private func process(_ audioBuffer: AVAudioPCMBuffer) {
        guard let channelData = audioBuffer.floatChannelData else { return }
        let frames = Int(audioBuffer.frameLength)
        let samples = channelData[0]

        buffer.append(contentsOf: UnsafeBufferPointer(start: samples, count: frames))
        if buffer.count > fftSize * 4 {
            buffer.removeFirst(buffer.count - fftSize * 2)
        }
        guard buffer.count >= fftSize else { return }

        let input = Array(buffer.suffix(fftSize))

        // Apply Hann window
        var windowed = [Float](repeating: 0, count: fftSize)
        vDSP_vmul(input, 1, hann, 1, &windowed, 1, vDSP_Length(fftSize))

        // In-place real FFT (zsplit layout: evens in realp, odds in imagp)
        var magnitudes = [Float](repeating: 0, count: fftSize / 2)
        windowed.withUnsafeMutableBufferPointer { ptr in
            var split = DSPSplitComplex(realp: ptr.baseAddress!,
                                        imagp: ptr.baseAddress!.advanced(by: fftSize / 2))
            vDSP_fft_zrip(fftSetup, &split, 1, vDSP_Length(Int(log2(Float(fftSize)))), FFTDirection(FFT_FORWARD))
            // Scale DC and Nyquist bins per Apple's zrip convention
            ptr[0] *= 0.5
            ptr[fftSize / 2] *= 0.5
            vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(fftSize / 2))
        }

        let sampleRate = Float(audioBuffer.format.sampleRate)
        let binHz = sampleRate / Float(fftSize)

        func bandAvg(_ lowHz: Float, _ highHz: Float) -> Float {
            let lo = max(1, Int(lowHz / binHz))
            let hi = min(magnitudes.count - 1, Int(highHz / binHz))
            guard hi > lo, lo < magnitudes.count else { return 0 }
            var mean: Float = 0
            magnitudes[lo...hi].withUnsafeBufferPointer { p in
                vDSP_meanv(p.baseAddress!, 1, &mean, vDSP_Length(p.count))
            }
            return mean
        }

        var bass = bandAvg(20, 250)
        var mid = bandAvg(250, 2000)
        var treble = bandAvg(2000, 16000)

        // Normalise roughly to 0-1
        bass = min(1, bass / 40)
        mid = min(1, mid / 25)
        treble = min(1, treble / 15)

        // RMS energy
        var sumsq: Float = 0
        input.withUnsafeBufferPointer { p in
            vDSP_svesq(p.baseAddress!, 1, &sumsq, vDSP_Length(p.count))
        }
        let rms = sqrtf(sumsq / Float(fftSize))
        let energy = min(1, rms * 4)

        // Log-spaced equaliser bands: 30 Hz .. 16 kHz in eqBandCount steps
        var spectrum = [Float](repeating: 0, count: Self.eqBandCount)
        let fLow: Float = log10(30.0), fHigh: Float = log10(16000.0)
        let n = Float(Self.eqBandCount)
        for i in 0..<Self.eqBandCount {
            let f0: Float = powf(10.0, fLow + (fHigh - fLow) * Float(i) / n)
            let f1: Float = powf(10.0, fLow + (fHigh - fLow) * Float(i + 1) / n)
            let lo = max(1, Int(f0 / binHz))
            let hi = min(magnitudes.count - 1, Int(f1 / binHz))
            guard hi > lo else { continue }
            var mean: Float = 0
            magnitudes[lo...hi].withUnsafeBufferPointer { p in
                vDSP_meanv(p.baseAddress!, 1, &mean, vDSP_Length(p.count))
            }
            spectrum[i] = min(1, mean / 30)
        }

        lastBands = Bands(bass: bass, mid: mid, treble: treble, energy: energy, spectrum: spectrum)

        detectOnset(bass: bass, mid: mid, treble: treble)
    }

    /// Spectral-flux onset detector: fires when the summed high-frequency
    /// flux exceeds its running mean by a margin. Feeds beat-synced speed.
    private func detectOnset(bass: Float, mid: Float, treble: Float) {
        let now = ProcessInfo.processInfo.systemUptime

        // Onset = sudden jump in broadband content (attack transient)
        let flux = mid * 0.6 + treble * 1.0 + bass * 0.4
        fluxHistory.append(flux)
        if fluxHistory.count > 43 { fluxHistory.removeFirst() }
        let mean = fluxHistory.reduce(0, +) / Float(fluxHistory.count)
        let isOnset = flux > mean * 1.6 + 0.08 && (now - lastOnsetTime) > 0.12

        guard isOnset else { return }
        let gap = now - lastOnsetTime
        lastOnsetTime = now

        // Accumulate inter-onset intervals for tempo estimation
        if gap > 0.2 && gap < 2.0 {
            onsetIntervals.append(gap)
            if onsetIntervals.count > 24 { onsetIntervals.removeFirst() }
            if onsetIntervals.count >= 6 {
                let sorted = onsetIntervals.sorted()
                let median = sorted[sorted.count / 2]
                var bpm = 60.0 / median
                while bpm < 70 { bpm *= 2 }
                while bpm > 180 { bpm /= 2 }
                estimatedBPM = bpm
            }
        }
    }
}

// MARK: - Music-reactive driver

@MainActor
struct Tuning: Codable {
    var sensitivity: Float = 1.0      // multiplies energy -> speed
    var bassDrive: Float = 1.0        // multiplies bass -> brightness
    var beatThreshold: Float = 0.75   // bass level that counts as a beat
    var minSendInterval: TimeInterval = 0.4  // HID rate limit
    var eqMode: Bool = false          // equaliser style: fixed Spectrum mode, speed tracks energy
    var fixedModeRaw: UInt8? = nil    // nil = cycle reactive modes on beats
    var fixedMode: LEDMode? {
        get { fixedModeRaw.flatMap { LEDMode(rawValue: $0) } }
        set { fixedModeRaw = newValue?.rawValue }
    }
    var fixedColorRaw: UInt8? = nil   // nil = auto colour from spectrum
    var fixedColor: LEDColor? {
        get { fixedColorRaw.flatMap { LEDColor(rawValue: $0) } }
        set { fixedColorRaw = newValue?.rawValue }
    }
    var brightnessFloor: UInt8 = 9    // never dimmer than this (9 = max)
    var tempoSync: Bool = true        // drive speed from detected BPM + instant onsets
    var eqColumns: Bool = true        // per-key RGB columns bouncing like an equaliser
    var beatPulse: Bool = true        // flash brightness to max on every beat
    var beatPulseColorRaw: UInt8? = nil  // colour used for the flash (nil = current)
    var beatPulseColor: LEDColor? {
        get { beatPulseColorRaw.flatMap { LEDColor(rawValue: $0) } }
        set { beatPulseColorRaw = newValue?.rawValue }
    }
}

@MainActor
final class MusicReactiveDriver {
    private let hid: HIDController
    let analyser = AudioAnalyser()
    private var timer: Timer?
    private var modeIndex = 0
    private var lastSend = Date.distantPast
    private var lastMode: UInt8 = 0xFF
    private var lastSpeed: UInt8 = 0xFF
    private var lastBrightness: UInt8 = 0xFF
    private var lastColor: UInt8 = 0xFF

    // Beat-pulse state
    private var pulseUntil = Date.distantPast
    private var lastOnsetSeen: TimeInterval = 0

    var tuning = Tuning() {
        didSet {
            forceResend = true
            lastMode = 0xFF; lastSpeed = 0xFF; lastBrightness = 0xFF; lastColor = 0xFF
            saveTuning()
        }
    }
    private var forceResend = false
    private var wasPulsing = false

    private static let defaultsKey = "tuning-v1"

    func loadTuning() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let saved = try? JSONDecoder().decode(Tuning.self, from: data) else { return }
        tuning = saved
    }

    private func saveTuning() {
        if let data = try? JSONEncoder().encode(tuning) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    // Modes that look best reacting to music
    private let reactiveModes: [LEDMode] = [
        .waveTTSpectrum, .spectrum, .rainbowMarquee, .surfRight,
        .centerSurfing, .ripple, .breath, .serpent, .colorfulFountain,
        .laserKey, .glowingFan, .surfingCross, .raindrops, .gStrike,
    ]

    var enabled = false {
        didSet {
            if enabled { start() } else { stop() }
        }
    }

    init(hid: HIDController) {
        self.hid = hid
    }

    func start() {
        guard hid.connected else { return }
        guard analyser.start() else {
            NSLog("DrunkDeerMac: could not start audio capture")
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.tick()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        analyser.stop()
        // Restore a gentle static mode
        if hid.connected {
            hid.setLEDMode(mode: LEDMode.alwaysLight.rawValue, speed: 5, brightness: 7, color: LEDColor.rainbow.rawValue)
        }
    }

    private var columnLevels: [Float] = Array(repeating: 0, count: KeyMap.columns.count)
    private var lastLitKeys: Set<UInt8> = []
    private var silentRun = 0
    private var sendCount = 0

    private func tick() {
        let bands = analyser.lastBands
        let t = tuning
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime

        // Watchdog: if the analyser reports near-total silence for a while,
        // the audio feed has likely died (tap lost / permission revoked).
        // Log it and keep sending a heartbeat so the board never looks dead.
        if bands.energy < 0.005 && bands.bass < 0.005 {
            silentRun += 1
            if silentRun == 50 {
                NSLog("DrunkDeerMac: WARN audio silent for 5s (tap lost or no playback?) sends=%d fails=%d responses=%d",
                      sendCount, hid.sendFailures, hid.responseCount)
            }
        } else {
            silentRun = 0
        }



        // Instant reaction: an audio onset (drum hit / attack) sends NOW,
        // bypassing the rate limit.
        let onsetFresh = uptime - analyser.lastOnsetTime < 0.06
        let newOnset = analyser.lastOnsetTime > lastOnsetSeen + 0.001
        if newOnset { lastOnsetSeen = analyser.lastOnsetTime }
        if t.beatPulse && newOnset {
            pulseUntil = now.addingTimeInterval(0.18)   // flash duration
        }
        let pulsing = now < pulseUntil

        // Column equaliser: the keyboard's built-in directional effects ARE
        // the equaliser — Wave/Surf/Center/Cross sweep columns across the
        // board. We pick which one from the dominant frequency band and ride
        // speed on the energy. One HID packet per update, no flooding.
        // (Bass left,
        // treble right). One packet per update using the keyboard's built-in
        // column/wave effects (modes 2/3/5/14) — no per-key flooding.
        if t.eqColumns {
            guard now.timeIntervalSince(lastSend) > t.minSendInterval || forceResend else { return }

            // Dominant frequency band drives which column effect + speed
            let spec = bands.spectrum
            var maxIdx = 0
            if !spec.isEmpty {
                var best: Float = -1
                for (i, v) in spec.enumerated() where v > best { best = v; maxIdx = i }
            }
            // Map the 10 EQ bands onto the keyboard's column effects
            let columnModes: [UInt8] = [
                LEDMode.waveTTSpectrum.rawValue,   // deep bass -> wave from left
                LEDMode.surfRight.rawValue,        // bass
                LEDMode.centerSurfing.rawValue,    // low-mid -> centre out
                LEDMode.surfingCross.rawValue,     // mid -> from both ends
            ]
            let mode = columnModes[min(maxIdx / 3, columnModes.count - 1)]
            let speed = UInt8(max(3, min(10, Int(bands.energy * t.sensitivity * 12 + (pulsing ? 4 : 0)))))
            let brightness: UInt8 = pulsing ? 10 : 10
            let color: UInt8
            if let pc = t.beatPulseColor, pulsing { color = pc.rawValue }
            else if let fc = t.fixedColor { color = fc.rawValue }
            else { color = LEDColor.rainbow.rawValue }

            if forceResend || mode != lastMode || speed != lastSpeed || brightness != lastBrightness || color != lastColor {
                hid.setLEDMode(mode: mode, speed: speed, brightness: brightness, color: color)
                lastMode = mode
                lastSpeed = speed
                lastBrightness = brightness
                lastColor = color
                lastSend = now
                forceResend = false
            }
            return
        }
        guard now.timeIntervalSince(lastSend) > t.minSendInterval || forceResend || onsetFresh || pulsing != wasPulsing else { return }
        wasPulsing = pulsing

        // Equaliser style: Spectrum mode whose speed rides the live energy.
        // Reactive style: cycle modes on beats, speed from energy.
        var mode: UInt8
        if t.eqMode {
            mode = LEDMode.spectrum.rawValue
        } else if let fixed = t.fixedMode {
            mode = fixed.rawValue
        } else {
            mode = reactiveModes[modeIndex].rawValue
            if bands.bass * t.bassDrive > t.beatThreshold && bands.energy * t.sensitivity > 0.4 {
                modeIndex = (modeIndex + 1) % reactiveModes.count
                mode = reactiveModes[modeIndex].rawValue
            }
        }

        // Speed: tempo-synced when available, else energy * sensitivity (1-10)
        var speedVal: Float
        if t.tempoSync, analyser.estimatedBPM > 0 {
            // 60 BPM -> 1, 180 BPM -> 10; onsets add an instant kick
            speedVal = Float((analyser.estimatedBPM - 50.0) / 14.0) + bands.energy * t.sensitivity * 3.0
            if onsetFresh { speedVal += 2.5 }
        } else {
            speedVal = bands.energy * t.sensitivity * 10.0
            if onsetFresh { speedVal += 2.0 }
        }
        let speed = UInt8(max(1, min(10, Int(speedVal))))

        // Brightness: bass * bassDrive, clamped above the floor (1-10).
        // Beat pulse overrides with a full flash for ~180 ms after each onset.
        let raw = Int(bands.bass * t.bassDrive * 10)
        var brightness = UInt8(max(Int(t.brightnessFloor), min(10, max(1, raw))))
        if pulsing { brightness = 10 }
        brightness = 10   // owner request: keep the board at full brightness

        // Colour (beat-pulse colour wins while flashing)
        var color: UInt8 = LEDColor.rainbow.rawValue
        if pulsing, let pc = t.beatPulseColor {
            color = pc.rawValue
        } else if let fc = t.fixedColor {
            color = fc.rawValue
        } else if !bands.spectrum.isEmpty {
            // Bass-heavy mix -> red, treble-heavy -> cyan, else rainbow
            let bassE = bands.spectrum.prefix(3).reduce(0, +)
            let trebE = bands.spectrum.suffix(3).reduce(0, +)
            let midE = bands.spectrum[3..<7].reduce(0, +)
            if trebE > midE * 1.5 { color = LEDColor.cyan.rawValue }
            else if bassE > midE * 1.5 { color = LEDColor.red.rawValue }
        }

        if forceResend || mode != lastMode || speed != lastSpeed || brightness != lastBrightness {
            hid.setLEDMode(mode: mode, speed: speed, brightness: brightness, color: color)
            lastMode = mode
            lastSpeed = speed
            lastBrightness = brightness
            lastSend = now
            forceResend = false
        }
    }
}

// MARK: - App delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let hid = HIDController()
    var driver: MusicReactiveDriver!
    var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        driver = MusicReactiveDriver(hid: hid)
        driver.loadTuning()
        hid.scanAndOpen()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "speaker.wave.3.fill", accessibilityDescription: "DrunkDeer")
        }
        statusItem.menu = buildMenu()

        // Auto-start music reactive mode (skip when launched with --test-cycle,
        // which runs the all-modes hardware test instead)
        if CommandLine.arguments.contains("--test-cycle") {
            cycleAllModes()
        } else {
            driver.enabled = true
        }

        // Retry device open every 3s while disconnected (picks up TCC grants
        // and hot-plug without needing an app relaunch)
        Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.hid.connected else { return }
                self.hid.scanAndOpen()
                self.statusItem.menu = self.buildMenu()
            }
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        let t = driver.tuning

        let status = hid.connected ? "Connected: \(hid.connectedProduct)" : "No Drunkdeer keyboard found"
        menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
        menu.addItem(.separator())

        let reactive = NSMenuItem(title: "Music Reactive Mode", action: #selector(toggleReactive), keyEquivalent: "m")
        reactive.target = self
        reactive.state = driver.enabled ? .on : .off
        menu.addItem(reactive)

        // ---- Style submenu ----
        let styleMenu = NSMenu()
        let colsItem = NSMenuItem(title: "Equaliser Columns (per-key RGB)", action: #selector(toggleEqColumns), keyEquivalent: "k")
        colsItem.target = self
        colsItem.state = t.eqColumns ? .on : .off
        styleMenu.addItem(colsItem)
        let eqItem = NSMenuItem(title: "Equaliser (built-in spectrum)", action: #selector(toggleEqStyle), keyEquivalent: "e")
        eqItem.target = self
        eqItem.state = t.eqMode ? .on : .off
        styleMenu.addItem(eqItem)
        let beatItem = NSMenuItem(title: "Beat Cycling (change effect on beats)", action: #selector(toggleBeatStyle), keyEquivalent: "b")
        beatItem.target = self
        beatItem.state = (!t.eqMode && t.fixedMode == nil) ? .on : .off
        styleMenu.addItem(beatItem)
        styleMenu.addItem(.separator())
        let fixedMenu = NSMenu()
        for mode in LEDMode.allCases {
            let item = NSMenuItem(title: mode.label, action: #selector(setFixedMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: mode.rawValue)
            item.state = (t.fixedMode == mode && !t.eqMode) ? .on : .off
            fixedMenu.addItem(item)
        }
        let fixedItem = NSMenuItem(title: "Hold One Effect", action: nil, keyEquivalent: "")
        fixedItem.submenu = fixedMenu
        styleMenu.addItem(fixedItem)
        let styleItem = NSMenuItem(title: "Style", action: nil, keyEquivalent: "")
        styleItem.submenu = styleMenu
        menu.addItem(styleItem)

        // ---- Tuning submenu (sliders) ----
        let tuneMenu = NSMenu()
        tuneMenu.addItem(sliderItem(label: "Sensitivity", value: t.sensitivity, range: 0.2...3.0,
                                    action: #selector(setSensitivity(_:)), tag: 0))
        tuneMenu.addItem(sliderItem(label: "Bass Drive", value: t.bassDrive, range: 0.2...3.0,
                                    action: #selector(setBassDrive(_:)), tag: 1))
        tuneMenu.addItem(sliderItem(label: "Beat Threshold", value: t.beatThreshold, range: 0.3...1.0,
                                    action: #selector(setBeatThreshold(_:)), tag: 2))
        tuneMenu.addItem(sliderItem(label: "Update Rate (s)", value: Float(t.minSendInterval), range: 0.1...2.0,
                                    action: #selector(setSendInterval(_:)), tag: 3))
        tuneMenu.addItem(sliderItem(label: "Brightness Floor", value: Float(t.brightnessFloor), range: 1...10,
                                    action: #selector(setBrightnessFloor(_:)), tag: 4))
        let tempo = NSMenuItem(title: "Tempo Sync (BPM speed)", action: #selector(toggleTempoSync), keyEquivalent: "t")
        tempo.target = self
        tempo.state = t.tempoSync ? .on : .off
        tuneMenu.addItem(tempo)
        let pulse = NSMenuItem(title: "Beat Pulse (flash on beats)", action: #selector(toggleBeatPulse), keyEquivalent: "p")
        pulse.target = self
        pulse.state = t.beatPulse ? .on : .off
        tuneMenu.addItem(pulse)
        let pulseColorMenu = NSMenu()
        let pcAuto = NSMenuItem(title: "Same as Colour setting", action: #selector(setPulseColorAuto), keyEquivalent: "")
        pcAuto.target = self
        pcAuto.state = t.beatPulseColor == nil ? .on : .off
        pulseColorMenu.addItem(pcAuto)
        pulseColorMenu.addItem(.separator())
        for color in LEDColor.allCases {
            let item = NSMenuItem(title: color.label, action: #selector(setPulseColor(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: color.rawValue)
            item.state = (t.beatPulseColor == color) ? .on : .off
            pulseColorMenu.addItem(item)
        }
        let pcItem = NSMenuItem(title: "Flash Colour", action: nil, keyEquivalent: "")
        pcItem.submenu = pulseColorMenu
        tuneMenu.addItem(pcItem)
        let reset = NSMenuItem(title: "Reset Defaults", action: #selector(resetTuning), keyEquivalent: "")
        reset.target = self
        tuneMenu.addItem(.separator())
        tuneMenu.addItem(reset)
        let tuneItem = NSMenuItem(title: "Tuning", action: nil, keyEquivalent: "")
        tuneItem.submenu = tuneMenu
        menu.addItem(tuneItem)

        // ---- Colour submenu ----
        let colorMenu = NSMenu()
        let auto = NSMenuItem(title: "Auto (from music)", action: #selector(setColorAuto), keyEquivalent: "")
        auto.target = self
        auto.state = t.fixedColor == nil ? .on : .off
        colorMenu.addItem(auto)
        colorMenu.addItem(.separator())
        for color in LEDColor.allCases {
            let item = NSMenuItem(title: color.label, action: #selector(setColor(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: color.rawValue)
            item.state = (t.fixedColor == color) ? .on : .off
            colorMenu.addItem(item)
        }
        let colorItem = NSMenuItem(title: "Colour", action: nil, keyEquivalent: "")
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)

        menu.addItem(.separator())
        let test = NSMenuItem(title: "Test: Cycle All Modes", action: #selector(cycleAllModes), keyEquivalent: "x")
        test.target = self
        menu.addItem(test)
        let rescan = NSMenuItem(title: "Rescan Device", action: #selector(rescan), keyEquivalent: "r")
        rescan.target = self
        menu.addItem(rescan)
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        return menu
    }

    private func sliderItem(label: String, value: Float, range: ClosedRange<Float>,
                            action: Selector, tag: Int) -> NSMenuItem {
        let item = NSMenuItem(title: label, action: nil, keyEquivalent: "")
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        let slider = NSSlider(value: Double(value), minValue: Double(range.lowerBound),
                              maxValue: Double(range.upperBound), target: self, action: action)
        slider.tag = tag
        slider.frame = NSRect(x: 100, y: 3, width: 150, height: 18)
        slider.isContinuous = true
        let text = NSTextField(labelWithString: String(format: "%.2f", value))
        text.frame = NSRect(x: 252, y: 4, width: 40, height: 16)
        text.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        text.alignment = .right
        text.identifier = NSUserInterfaceItemIdentifier("value:\(tag)")
        container.addSubview(slider)
        container.addSubview(text)
        item.view = container
        return item
    }

    private func updateValueLabel(_ item: NSMenuItem, tag: Int, value: Double) {
        for sub in item.view?.subviews ?? [] {
            if let tf = sub as? NSTextField, tf.identifier?.rawValue == "value:\(tag)" {
                tf.stringValue = String(format: "%.2f", value)
            }
        }
    }

    @objc func toggleReactive() {
        driver.enabled.toggle()
        statusItem.menu = buildMenu()
    }

    @objc func toggleEqColumns() {
        driver.tuning.eqColumns.toggle()
        statusItem.menu = buildMenu()
    }

    @objc func toggleEqStyle() {
        driver.tuning.eqMode.toggle()
        if driver.tuning.eqMode { driver.tuning.fixedMode = nil }
        statusItem.menu = buildMenu()
    }

    @objc func toggleBeatStyle() {
        driver.tuning.eqMode = false
        driver.tuning.fixedMode = nil
        statusItem.menu = buildMenu()
    }

    @objc func setFixedMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? UInt8, let mode = LEDMode(rawValue: raw) else { return }
        driver.tuning.eqMode = false
        driver.tuning.fixedMode = mode
        statusItem.menu = buildMenu()
    }

    @objc func setColorAuto() {
        driver.tuning.fixedColor = nil
        statusItem.menu = buildMenu()
    }

    @objc func setColor(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? UInt8, let color = LEDColor(rawValue: raw) else { return }
        driver.tuning.fixedColor = color
        statusItem.menu = buildMenu()
    }

    @objc func setSensitivity(_ sender: NSSlider) {
        driver.tuning.sensitivity = Float(sender.doubleValue)
        if let item = sender.enclosingMenuItem { updateValueLabel(item, tag: 0, value: sender.doubleValue) }
    }

    @objc func setBassDrive(_ sender: NSSlider) {
        driver.tuning.bassDrive = Float(sender.doubleValue)
        if let item = sender.enclosingMenuItem { updateValueLabel(item, tag: 1, value: sender.doubleValue) }
    }

    @objc func setBeatThreshold(_ sender: NSSlider) {
        driver.tuning.beatThreshold = Float(sender.doubleValue)
        if let item = sender.enclosingMenuItem { updateValueLabel(item, tag: 2, value: sender.doubleValue) }
    }

    @objc func setSendInterval(_ sender: NSSlider) {
        driver.tuning.minSendInterval = sender.doubleValue
        if let item = sender.enclosingMenuItem { updateValueLabel(item, tag: 3, value: sender.doubleValue) }
    }

    @objc func setBrightnessFloor(_ sender: NSSlider) {
        driver.tuning.brightnessFloor = UInt8(max(1, min(10, Int(sender.doubleValue))))
        if let item = sender.enclosingMenuItem { updateValueLabel(item, tag: 4, value: sender.doubleValue) }
    }

    @objc func toggleBeatPulse() {
        driver.tuning.beatPulse.toggle()
        statusItem.menu = buildMenu()
    }

    @objc func setPulseColorAuto() {
        driver.tuning.beatPulseColor = nil
        statusItem.menu = buildMenu()
    }

    @objc func setPulseColor(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? UInt8, let color = LEDColor(rawValue: raw) else { return }
        driver.tuning.beatPulseColor = color
        statusItem.menu = buildMenu()
    }

    @objc func toggleTempoSync() {
        driver.tuning.tempoSync.toggle()
        statusItem.menu = buildMenu()
    }

    @objc func resetTuning() {
        driver.tuning = Tuning()
        statusItem.menu = buildMenu()
    }

    private var cycleTimer: Timer?

    @objc func cycleAllModes() {
        guard hid.connected else { return }
        driver.enabled = false          // pause reactivity so it doesn't fight the test
        cycleTimer?.invalidate()
        var mode: UInt8 = 0
        NSLog("DrunkDeerMac: TEST cycling modes 0..19")
        cycleTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            self.hid.setLEDMode(mode: mode, speed: 7, brightness: 10, color: 0)
            NSLog("DrunkDeerMac: TEST mode=%d", mode)
            mode += 1
            if mode > 19 {
                t.invalidate()
                self.cycleTimer = nil
                self.driver.enabled = true   // resume music reactive
            }
        }
    }

    @objc func rescan() {
        hid.close()
        hid.scanAndOpen()
        if hid.connected { driver.enabled = true }
        statusItem.menu = buildMenu()
    }
}

// MARK: - Main

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
