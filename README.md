# Crossfade

A small macOS app that mixes the audio of two other apps (e.g. Chrome and Spotify) with a DJ-style crossfader.
Proof of concept, built for one machine.

## Features
- Captures audio from two chosen apps (Core Audio process taps) and plays a crossfaded mix to the main output
- 4 s auto crossfade (**Shift+Space**), mute/unmute main output (**Space**)
- Headphone monitor output with auto cue: previews the deck that is not on air
- Beat sync: detects each deck's BPM and speeds the incoming deck to match during a crossfade
- DJ filter and echo on the main mix, per-deck volume, window pin-on-top

## Requirements
macOS 14.2+ (process taps), Xcode command line tools (`swiftc`). Grant the audio capture permission on first run.

## Build
```sh
./build.sh                                   # produces Crossfade.app (ad-hoc signed)
cp -R Crossfade.app /Applications/           # optional install
```

## Layout
- `Crossfade.swift`: audio engine, real-time DSP, SwiftUI interface
- `BeatAnalyzer.swift`: onset extraction and tempo estimation
- `Icon/`: app icon sources and `.icns`
- `build.sh`, `Info.plist`: build and bundle metadata

## Known limits
Beat sync adds ~2 s latency and changes pitch with speed (varispeed); it matches tempo only, not beat phase.
The app is ad-hoc signed, so macOS may re-ask for permission after a rebuild.

## License
MIT, see [LICENSE](LICENSE).
