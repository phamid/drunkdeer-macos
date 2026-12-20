# DrunkDeerMac

macOS menu-bar app that makes the LEDs on your **Drunkdeer** gaming keyboard
dance with the music. 🎵⌨️

It captures the **system audio output** (whatever you're listening to —
Spotify, YouTube, a game, a local file), runs a lightweight FFT to extract
bass / mid / treble / energy, and drives the keyboard's built-in LED effects
over HID in real time:

- **Speed** follows the overall energy of the track
- **Brightness** follows the bass
- **Effects cycle** on strong beats
- **Colour** shifts with the treble/bass balance

### Styles & tuning

The menu-bar menu (speaker icon) gives you full control:

- **Style**
  - *Equaliser* — locks the keyboard to the Spectrum effect and rides its
    speed on the live audio energy, like a real EQ
  - *Beat Cycling* — switches effects on bass beats (default)
  - *Hold One Effect* — pick any of the 20 built-in modes and let it pulse
    to the music
- **Tuning** — live sliders, applied instantly:
  - *Sensitivity* (0.2–3.0) — how hard the music drives LED speed
  - *Bass Drive* (0.2–3.0) — how much bass pumps the brightness
  - *Beat Threshold* — how punchy a beat must be to switch effects
  - *Update Rate* — how often LEDs receive new commands (0.1–2 s)
  - *Brightness Floor* — minimum brightness when the music is quiet
  - *Tempo Sync* (⌘T) — detects the track's BPM via spectral-flux onset
    analysis and locks LED speed to the tempo: fast tracks speed the LEDs
    up, slow tracks slow them down. Drum hits also fire an instant kick.
  - *Beat Pulse* (⌘P) — flashes the whole keyboard to maximum brightness
    for ~180 ms on every detected beat, with an optional dedicated
    **Flash Colour** (e.g. white flashes on a red base).
  - *Reset Defaults*

Reactions are immediate: every detected audio onset (attack / drum hit)
bypasses the update-rate limiter and sends a new LED command on the spot.
- **Colour** — Auto (red when bass-heavy, cyan when treble-heavy, rainbow
  otherwise) or lock any of the 8 fixed colours

All settings persist between launches (UserDefaults).

## How it works

The keyboard speaks a 64-byte HID protocol (report ID `0x04`, command byte,
payload). The LED command is `0xAE`:

```
[0x04, 0xAE, 0x01, reserved, device, mode, speed, brightness, color]
```

All protocol details — command codes, lighting modes, colour modes, and the
vendor/product IDs — were reverse-engineered by **mojobojo** in
[drunkdeer-daemon](https://github.com/mojobojo/drunkdeer-daemon) (Rust, Linux).
This app is the macOS companion: same protocol, Swift, plus music reactivity.

## Supported keyboards

| Model | Vendor ID | Product ID |
|---|---|---|
| Drunkdeer G60 | `0x352D` | `0x2384` |
| Drunkdeer G65 | `0x352D` | `0x2382` |
| Drunkdeer A75 family | `0x352D` | `0x2383` |
| Drunkdeer G75 | `0x352D` | `0x2386` |

## Requirements

- macOS 14.2 or later (uses CoreAudio process taps for system-audio capture)
- A Drunkdeer keyboard connected over USB

## Permissions

On first run macOS will ask for:

1. **Capture Audio** (system audio tap) — required for music reactivity.
2. **Input Monitoring / HID access** — required to talk to the keyboard.

Grant both in *System Settings → Privacy & Security*. Without audio capture
permission the app still runs but the LEDs won't react.

## Build & run

```bash
swift build -c release
codesign -s - $(swift build -c release --show-bin-path)/DrunkDeerMac
```

Or package it as a proper .app bundle (recommended — gives it its own TCC
permission identity instead of inheriting the launcher's):

```bash
BIN=$(swift build -c release --show-bin-path)/DrunkDeerMac
mkdir -p DrunkDeerMac.app/Contents/MacOS
printf 'APPL????' > DrunkDeerMac.app/Contents/PkgInfo
cp "$BIN" DrunkDeerMac.app/Contents/MacOS/DrunkDeerMac
# add an Info.plist with CFBundleIdentifier + LSUIElement, then:
codesign --force --deep -s - DrunkDeerMac.app
open DrunkDeerMac.app
```

For a proper release, sign with your Developer ID identity (stable TCC
identity across updates, notarisation-ready, Gatekeeper-accepted):

```bash
codesign --force --options runtime --timestamp \
  --sign "Developer ID Application: Patrick Hamid (E4DUZ8FY37)" DrunkDeerMac.app
```

The app lives in the menu bar (speaker icon). Click it to toggle **Music
Reactive Mode**, choose a **Style**, adjust **Tuning** sliders, pick a
**Colour**, **Rescan** the keyboard, or **Quit**.

## Architecture

Single-file Swift executable (`Sources/DrunkDeerMac/main.swift`):

- `HIDController` — IOHIDManager device discovery + 64-byte report sender
- `AudioAnalyser` — AVAudioEngine + CoreAudio process tap, vDSP FFT, band extraction
- `MusicReactiveDriver` — maps bands → LED mode/speed/brightness/colour,
  with a `Codable` `Tuning` struct persisted to UserDefaults
- `AppDelegate` — NSStatusItem menu with style, tuning sliders and colour

## Credits

- HID protocol research: [mojobojo/drunkdeer-daemon](https://github.com/mojobojo/drunkdeer-daemon)
- Music-reactive macOS app: Patrick Hamid (InstaHost)

## License

MIT
