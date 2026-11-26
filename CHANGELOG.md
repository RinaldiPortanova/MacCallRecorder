# Changelog

Significant changes and the reasons behind them. Measurements are in `rules.md`.

## 1.0 (2026-11-26): first public release

- **The voice goes through Apple's voice processing.** In a real call the voice came out ~18 dB
  too low: while a call app uses voice processing, macOS gives every other app only the raw
  capsules of the built-in microphone. Recording the voice through voice processing ourselves
  gives the same clean, levelled voice the call app gets, and the Mic Modes of Control Center
  (Standard, Voice Isolation, Wide Spectrum). Side by side on the same speech: 35 dB of voice
  above the background instead of 16 dB. It can be switched off from the menu.
- **System audio and voice as two independent streams**, aligned by time stamps (start offset,
  gaps, clock drift). With the microphone inside the system-audio device, every output switch
  and every microphone restart also cut ~0.6 s of system audio.
- **Fallback:** if voice processing cannot start or stops mid-recording, the raw microphone takes
  over without interrupting the recording, and the menu says so.
- Microphone on/off at any time, also mid-recording, remembered and always visible.
- The microphone list is greyed out during a recording: the device is fixed at Start, and the
  list only *looked* clickable before.
- Recordings folder chosen from the menu and remembered; a missing folder falls back to the
  default one with an alert, and is never recreated.
- Menu and alerts in English and Italian.

## Development versions (2026-11-24 / 25)

- First prototype: Core Audio process tap for the system audio, plus the microphone, in one
  stereo file (left = microphone, right = system audio). No driver, works with Bluetooth
  headphones.
- An aggregate device containing a tap delivers nothing until some app plays sound: the app plays
  silence on the output for the whole recording ("keep-alive").
- A real recording silently lost everything after 87 s (one failed asynchronous disk write
  stopped all later writes). Replaced by a 60 s lock-free buffer, a writer thread, alerts on any
  loss, and protection from App Nap.
- Crash-safe CAF while recording, converted to AAC `.m4a` only at the end.
