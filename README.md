# MacCallRecorder

A small macOS menu-bar app that records your calls, **both sides**, into one clean stereo file.
No virtual audio driver, no subscription, no cloud. Works with Teams, Zoom, Meet, FaceTime,
WhatsApp or anything else that plays sound, and with Bluetooth headphones.

*(Italiano più in basso.)*

## Why this app exists

On a Mac you cannot simply record a call:

1. **The other side is out of reach.** macOS does not let ordinary apps record what the Mac is
   playing. The usual workaround is a virtual audio driver (BlackHole, Loopback): it has to be
   installed and routed for every call, and it breaks as soon as you use Bluetooth headphones.
2. **Your own voice comes out almost silent.** As soon as a call app uses the microphone, it
   turns on Apple's voice processing (echo and noise reduction) for itself, and macOS then gives
   every *other* app only the raw signal of the built-in microphone capsules: no combining, no
   cleaning, no gain. Measured on a MacBook Air: your voice ends up **20 to 28 dB quieter**
   (roughly 10 to 25 times weaker) and buried in room noise.

MacCallRecorder takes **the same channels the call apps use**:

- **the others:** a Core Audio *process tap*, the digital copy of everything the Mac plays, taken
  before it reaches the speakers or headphones (so any output works, Bluetooth included);
- **you:** Apple's *voice processing*, the very same echo and noise reduction and automatic level
  that the call app gets, including the Mic Mode you choose in Control Center (Standard, Voice
  Isolation, or Wide Spectrum to catch every voice in a room).

The result is one stereo `.m4a`: **left channel = you, right channel = the others**, both clean
and at the right level. A mono mixdown contains the whole conversation, and the split lets a
transcription step tell who is speaking without any AI guessing.

## Features

- One click in the menu bar to start and stop, with live levels for both sides.
- Microphone on/off at any time, even mid-recording (remembered, and always visible in the icon).
- Choice of microphone and of the recordings folder (default `~/Music/MacCallRecorder`).
- Crash-safe: audio is written to disk continuously and recovered at the next launch after a
  crash. The app never loses audio silently: anything lost is reported.
- Your voice and the others stay aligned over long calls (two independent clocks, kept in step).
- Menu in English or Italian, following the Mac's language.
- No dependencies: Swift and Apple frameworks only.

## Requirements

- macOS 15 or later (developed and tested on macOS 27, Apple silicon).
- Apple's Command Line Tools to build it (`xcode-select --install`). Xcode is not needed.

## Install

There is no signed download (no Apple developer certificate): build it from source, it takes a
minute.

```bash
git clone https://github.com/RinaldiPortanova/MacCallRecorder.git
cd MacCallRecorder
./build.sh --install
open /Applications/MacCallRecorder.app
```

At the first recording macOS asks for permission to use the **microphone** and to **record system
audio**: allow both. After rebuilding the app, macOS may ask again.

## Use

Click the microphone icon in the menu bar, then **Start Recording**. The icon turns red with the
elapsed time. **Stop Recording** saves `YYYY-MM-DD HH-mm-ss recording.m4a` in the recordings
folder (about 58 MB per hour).

## Good to know

- **Other apps get quieter while you record.** Apple's voice processing lowers the sound of other
  apps (music, a video) by about 8 dB, and macOS does not allow switching that off. The call
  itself is not lowered. If it bothers you (for example when recording a webinar), turn off
  **Microphone → Apple Voice Processing** before starting: your voice is then recorded raw.
- A recording starts about 1 to 1.5 seconds after the click (Apple's voice processing needs that
  time to start).
- Switching between headphones and speakers during a recording loses about half a second of the
  other side. Changing the Mic Mode during a recording leaves about half a second of silence in
  your track.
- A Bluetooth headset's own microphone records at phone-call quality, and lowers the quality of
  what you hear. Keep the Mac's built-in microphone selected (the default) and use the headset for
  listening.
- Technical details, measurements and test switches: [`rules.md`](rules.md). History:
  [`CHANGELOG.md`](CHANGELOG.md).

## Recording consent

Recording a conversation without the other people's consent is illegal in many countries. The app
does not announce itself: telling the others, and asking for their consent, is up to you.

## License

[MIT](LICENSE).

---

## In italiano

**MacCallRecorder** registra le tue chiamate dal Mac, **entrambe le parti**, in un unico file
stereo pulito: canale sinistro la tua voce, canale destro gli altri. Nessun driver audio, nessun
abbonamento, niente cloud. Funziona con qualsiasi app (Teams, Zoom, Meet, FaceTime, WhatsApp…) e
con le cuffie Bluetooth.

**Perché esiste.** Sul Mac registrare una chiamata non è possibile in modo semplice. L'audio
degli altri non è accessibile alle app senza un driver virtuale, che va configurato a ogni
chiamata e non funziona con le cuffie Bluetooth. E la tua voce esce quasi muta: appena l'app
della chiamata usa il microfono, accende per sé la pulizia vocale di Apple e il Mac passa alle
altre app solo il segnale grezzo delle capsule del microfono, 20-28 dB più basso e pieno di
rumore di fondo. MacCallRecorder usa **lo stesso canale delle app di chiamata**: per gli altri la
copia digitale di ciò che il Mac riproduce, per te la stessa pulizia vocale di Apple, con la
Modalità microfono scelta nel Centro di Controllo (Standard, Isolamento vocale, Spettro ampio).

**Installazione:** vedi i comandi qui sopra (`./build.sh --install`). Il menu è in italiano se il
Mac (o l'app, in Impostazioni di Sistema → Generali → Lingua e Regione → Applicazioni) è in
italiano.

**Da sapere:** mentre registri, il Mac abbassa di circa 8 dB i suoni delle altre app (non la
chiamata); la registrazione parte dopo circa un secondo; registrare qualcuno senza il suo consenso
è vietato in molti paesi, avvisare gli altri spetta a te.
