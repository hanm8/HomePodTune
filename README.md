# HomePod Tune: automatic room correction EQ for HomePod on macOS

[![Test](https://github.com/hanm8/HomePodTune/actions/workflows/test.yml/badge.svg)](https://github.com/hanm8/HomePodTune/actions/workflows/test.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Platform: macOS 14.2+](https://img.shields.io/badge/platform-macOS%2014.2%2B-lightgrey.svg)
![Swift 5.9+](https://img.shields.io/badge/Swift-5.9%2B-orange.svg)

**HomePod Tune** is a free, open-source macOS app that measures your room through a microphone while you listen, and continuously equalizes the sound your Mac sends to a pair of HomePods (or any AirPlay speaker). It needs no test tones and no calibration sweeps: it works on whatever is playing, whether that's music, movies, YouTube, podcasts, or games.

It also recognises what is playing (speech, singing, rhythm-led music, other music) and adjusts the tone to suit. For talk it can use Apple's on-device voice-isolation model to turn the background down under dialogue.

Website: **[hanm8.github.io/HomePodTune](https://hanm8.github.io/HomePodTune/)**

![HomePod Tune window showing the measured room response, the target curve and the correction applied across 32 bands from 40 Hz to 8 kHz](docs/screenshot.png)

## Features

- **Automatic room EQ, live.** Compares what the Mac played with what the microphone heard and corrects the difference. Because it measures a transfer function, the music cancels out of the measurement, so normal listening is the test signal.
- **Built for room bass problems.** Resolution is 1/6 octave up to 250 Hz, where room modes are narrow, and 1/3 octave above with broad smoothing. Peaks are cut by up to 12 dB. Dips are boosted by at most 2–4 dB, because a dip from a cancellation can't be filled.
- **Target curves people actually like.** The target has a bass shelf with a gentle treble roll-off instead of a flat line, following listener-preference research. *Warm*, *Neutral* and *Bright* presets.
- **Content-aware tone.** Apple's Sound Analysis classifier detects speech, singing, drum- and bass-led music, and individual instruments. *Auto* switches the tone automatically: clearer dialogue for talk, a little vocal presence for songs, a little low-end weight for rhythm-led music.
- **Voice focus (optional).** Uses Apple's `AUSoundIsolation` neural voice-isolation model to lower background music and effects by about 8 dB while someone is speaking, with voices kept at their original level.
- **Stereo preserved.** Room correction applies to both channels. The tone is applied only to the centre (mid) signal, so the stereo image stays intact.
- **Low latency.** Minimum-phase biquad EQ adds no delay. Voice focus adds 76 ms, but only while speech is being focused, and the delay is eased in and out so no audio is skipped or repeated.
- **Verified acoustically.** A second measurement checks that the correction the microphone hears matches the correction that was applied.
- **Private by design.** All processing is local and real-time. Nothing is recorded, stored or sent anywhere.

## How it works

```
apps ──▶ Core Audio process tap ──▶ [voice focus] ──▶ mid/side biquad EQ ──▶ HomePods (AirPlay)
                                                         ▲                      │
                                     room model ◀── transfer function ◀── microphone
```

1. A **Core Audio process tap** (macOS 14.2+) captures all system audio headed for the AirPlay output and mutes the original, so the app can process it and play it back.
2. The **microphone** signal is aligned to the played signal with GCC-PHAT delay estimation. The AirPlay path is typically about a third of a second.
3. **Welch cross-spectra with coherence gating** estimate the room's frequency response in 32 bands from 40 Hz to 8 kHz. Bands where the microphone isn't hearing the speakers (noise, talking in the room) are ignored.
4. A **room model** averages the response over time, compares it with the target curve, and steps the correction toward it slowly (1 dB per second at most).
5. A **graphic EQ designer** solves for a cascade of peaking biquads that realises the correction. Gain is lowered to match the filter's true peak, so the output never clips.

## Requirements

- macOS 14.2 (Sonoma) or later. Voice focus also needs the system's `AUSoundIsolation` unit; where it is missing, the toggle is disabled and everything else works.
- Swift 5.9+ (Xcode 15 or the Xcode Command Line Tools)
- HomePods (or another AirPlay speaker) selected as the Mac's sound output
- A microphone near your listening position. A built-in Mac or webcam microphone works, and a measurement microphone is better above 4 kHz.

## Installation

Build from source:

```bash
git clone https://github.com/hanm8/HomePodTune.git
cd HomePodTune
./Scripts/build-app.sh
open dist/HomePodTune.app
```

`build-app.sh` signs the app with your first *Apple Development* certificate if you have one. That lets macOS remember the Microphone and System Audio Recording permissions across rebuilds. Without one it signs ad hoc and works the same, but macOS asks for permissions again after each rebuild. To choose a certificate, set `SIGN_IDENTITY`.

Run the tests with:

```bash
swift test
```

## Usage

1. Choose your HomePods as the Mac's sound output (Control Center → Sound).
2. Open HomePod Tune and allow **Microphone** and **System Audio Recording** access when asked.
3. Pick the microphone in the **Mic** menu and place it where you sit.
4. Play something. The status line shows **Locked** once the app has matched the microphone to the output, and the curves fill in over the first minute.

| Control | What it does |
|---|---|
| **Correction** | Turns room correction on or off. |
| **Tone** | *Off*: room correction only. *Auto*: tone follows the content. *Dialogue*: speech clarity always on. |
| **Voice focus** | Lowers the background under speech using the voice-isolation model (Auto/Dialogue only). |
| **Target** | Bass level of the target curve: *Warm* +7 dB, *Neutral* +5 dB, *Bright* +3 dB below 80 Hz. |
| **Strength** | How much of the measured correction to apply. |
| **Reset** | Forgets the measurement, for example after moving the speakers or the microphone. |

On the chart, **orange** is your room's response, **green** is the response after correction (as measured), the **dashed line** is the target, and the **blue bars** are the correction applied.

## FAQ

**Does it work with a single HomePod, HomePod mini, or other AirPlay 2 speakers?**
It works with whatever AirPlay device is the Mac's sound output. It has been tested with a stereo pair of HomePods.

**Why not just use HomePod's built-in room sensing?**
HomePod adapts to nearby walls from its own position. HomePod Tune measures at *your* listening position, which is where room modes (boomy bass notes) actually matter.

**Does it add delay to video?**
Room correction adds none. Voice focus adds 76 ms while it is focusing speech, which macOS does not compensate for in lip-sync. Turn voice focus off if you notice it.

**Is my audio recorded?**
No. Audio is analysed in memory in a 16-second rolling buffer and never written to disk or sent over the network.

**Why is the treble correction so gentle?**
Webcam and laptop microphones aren't accurate above a few kHz, and above about 1 kHz a single microphone position says more about the microphone than about the room. Correction fades out between 1 and 4 kHz on purpose.

## Contributing

Contributions are welcome. See [docs/contributing.md](docs/contributing.md) and the [code of conduct](docs/code-of-conduct.md).

## License

HomePod Tune is released under the [MIT License](LICENSE).

## Disclaimer

HomePod Tune is an independent project. It is not affiliated with, endorsed by, or sponsored by Apple Inc. HomePod, AirPlay and macOS are trademarks of Apple Inc., registered in the U.S. and other countries.
