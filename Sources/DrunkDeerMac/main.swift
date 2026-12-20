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

    func scanAndOpen() {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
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

        guard let devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>,
              let dev = devices.first else {
            NSLog("DrunkDeerMac: no Drunkdeer device found")
            return
        }

        let pid = (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? UInt64) ?? 0
        productName = DrunkDeer.products[pid] ?? String(format: "Drunkdeer (pid 0x%04x)", pid)

        if let size = IOHIDDeviceGetProperty(dev, kIOHIDMaxOutputReportSizeKey as CFString) as? Int, size > 0 {
            reportLength = max(size, 64)
        }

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
            NSLog("DrunkDeerMac: send cmd 0x%x failed 0x%x", command, UInt32(bitPattern: r))
        }
    }

    // MARK: Protocol helpers (from drunkdeer-daemon README)

    func setLEDMode(mode: UInt8, speed: UInt8, brightness: UInt8, color: UInt8) {
        // payload offsets: 1=mode flag, 2=reserved, 3=device, 4=mode, 5=speed, 6=brightness, 7=color
        send(command: 0xAE, payload: [0x01, 0x00, 0x00, mode, speed, brightness, color])
    }

    func queryIdentity() {
        send(command: 0xA0, payload: [])
    }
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
    }

    private let engine = AVAudioEngine()
    private let fftSize = 1024
    private var buffer: [Float] = []
    private var hann = [Float](repeating: 0, count: 1024)
    private let fftSetup: FFTSetup

    private(set) var lastBands = Bands()
    private(set) var isActive = false
    private var activeTapID: AudioObjectID = kAudioObjectUnknown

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

        lastBands = Bands(bass: bass, mid: mid, treble: treble, energy: energy)
    }
}

// MARK: - Music-reactive driver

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
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.tick() }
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

    private func tick() {
        let bands = analyser.lastBands
        let now = Date()
        guard now.timeIntervalSince(lastSend) > 0.4 else { return }

        // Map energy to speed (1-10)
        let speed = UInt8(max(1, min(10, Int(bands.energy * 10))))

        // Map bass to brightness (1-10)
        let brightness = UInt8(max(1, min(10, Int(bands.bass * 10))))

        // Cycle mode on strong beats (bass spike)
        var mode = reactiveModes[modeIndex].rawValue
        if bands.bass > 0.75 && bands.energy > 0.5 {
            modeIndex = (modeIndex + 1) % reactiveModes.count
            mode = reactiveModes[modeIndex].rawValue
        }

        // Color follows treble/mid balance
        var color: UInt8 = LEDColor.rainbow.rawValue
        if bands.treble > bands.mid * 1.5 { color = LEDColor.cyan.rawValue }
        else if bands.bass > bands.mid * 1.5 { color = LEDColor.red.rawValue }

        if mode != lastMode || speed != lastSpeed || brightness != lastBrightness {
            hid.setLEDMode(mode: mode, speed: speed, brightness: brightness, color: color)
            lastMode = mode
            lastSpeed = speed
            lastBrightness = brightness
            lastSend = now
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
        hid.scanAndOpen()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "speaker.wave.3.fill", accessibilityDescription: "DrunkDeer")
        }
        statusItem.menu = buildMenu()

        // Auto-start music reactive mode
        driver.enabled = true    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        let status = hid.connected ? "Connected: \(hid.connectedProduct)" : "No Drunkdeer keyboard found"
        menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
        menu.addItem(.separator())

        let reactive = NSMenuItem(title: "Music Reactive Mode", action: #selector(toggleReactive), keyEquivalent: "m")
        reactive.target = self
        reactive.state = driver.enabled ? .on : .off
        menu.addItem(reactive)

        menu.addItem(.separator())

        // Manual modes submenu
        let modesMenu = NSMenu()
        for mode in LEDMode.allCases {
            let item = NSMenuItem(title: mode.label, action: #selector(setMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: mode.rawValue)
            modesMenu.addItem(item)
        }
        let modesItem = NSMenuItem(title: "Set LED Mode", action: nil, keyEquivalent: "")
        modesItem.submenu = modesMenu
        menu.addItem(modesItem)

        // Color submenu
        let colorMenu = NSMenu()
        for color in LEDColor.allCases {
            let item = NSMenuItem(title: color.label, action: #selector(setColor(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: color.rawValue)
            colorMenu.addItem(item)
        }
        let colorItem = NSMenuItem(title: "Set Color", action: nil, keyEquivalent: "")
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)

        menu.addItem(.separator())
        let rescan = NSMenuItem(title: "Rescan Device", action: #selector(rescan), keyEquivalent: "r")
        rescan.target = self
        menu.addItem(rescan)
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        return menu
    }

    @objc func toggleReactive() {
        driver.enabled.toggle()
        statusItem.menu = buildMenu()
    }

    @objc func setMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? UInt8, let mode = LEDMode(rawValue: raw) else { return }
        driver.enabled = false
        hid.setLEDMode(mode: mode.rawValue, speed: 5, brightness: 7, color: LEDColor.rainbow.rawValue)
        statusItem.menu = buildMenu()
    }

    @objc func setColor(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? UInt8, let color = LEDColor(rawValue: raw) else { return }
        driver.enabled = false
        hid.setLEDMode(mode: LEDMode.staticMode.rawValue, speed: 5, brightness: 7, color: color.rawValue)
        statusItem.menu = buildMenu()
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
