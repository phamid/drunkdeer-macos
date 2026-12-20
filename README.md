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
.build/release/DrunkDeerMac
```

The app lives in the menu bar (speaker icon). Click it to:

- toggle **Music Reactive Mode**
- pick a fixed **LED Mode** (Wave, Spectrum, Ripple, Serpent, …)
- pick a fixed **Colour**
- **Rescan** the keyboard
- **Quit**

## Architecture

Single-file Swift executable (`Sources/DrunkDeerMac/main.swift`):

- `HIDController` — IOHIDManager device discovery + 64-byte report sender
- `AudioAnalyser` — AVAudioEngine + CoreAudio process tap, vDSP FFT, band extraction
- `MusicReactiveDriver` — maps bands → LED mode/speed/brightness/colour
- `AppDelegate` — NSStatusItem menu

## Credits

- HID protocol research: [mojobojo/drunkdeer-daemon](https://github.com/mojobojo/drunkdeer-daemon)
- Music-reactive macOS app: Patrick Hamid (InstaHost)

## License

MIT
