# someCamera

An open-source iPhone camera that shoots RAW and develops it through a physics-based film simulation, with a viewfinder that matches the saved file.

> **Status:** early. The film engine works; the camera is a debug screen (live preview, lens switching, RAW capture timing) while the real camera screen is built.

## What it does today

- Develops photos through a simulated colour negative and print:
  - three emulsion layers of silver halide grain
  - halation off the film base, at full resolution
  - dye coupling and a paper print curve
- Reads the HDR gain map in iPhone HEICs (ISO 21496-1), so highlights keep their real brightness.
- Six stocks, five formats from 120 to Regular 8, and granular controls for exposure, grain, halation and print.
- All image work runs on the GPU in Metal compute kernels. A full 24 MP frame develops in under 200 ms on Apple silicon.

## Planned

- Four capture modes: ProRAW, VeryRAW (unprocessed Bayer sensor data), FilmRAW and B&W
- Viewfinder that matches the saved file: strict in VeryRAW, close in the others
- Auto and manual exposure with standard ⅓-stop values only
- AF/MF with focus peaking, loupe and zebras
- Flash on/off; HDR on/off (off means SDR everywhere)
- Camera Control, volume buttons, Lock Screen and Action button
- PNG or JPEG, with or without DNG
- Restore last settings on launch, custom filenames
- Full 4:3 frame visible on every iPhone, minimal overlay

## Building

Requires Xcode 26 or later and iOS 18 or later.

1. Open `someCamera.xcodeproj`.
2. Set your own development team and bundle identifier under Signing & Capabilities.
3. Run on a phone, or in the simulator, where a fake camera plays a test pattern.

Tests: `Tools/test.sh` runs the unit tests in the simulator. Tests that need the camera run on a phone with `xcodebuild test -scheme someCamera -destination 'platform=iOS,name=<phone name>'`; open the app once and allow the camera first.

### Mac harness

Runs the same film engine on a photo from the command line and writes JPEGs:

```sh
swiftc -O someCamera/FilmShaders.swift someCamera/FilmParams.swift someCamera/FilmEngine.swift Tools/FilmHarness/main.swift -o filmtest
./filmtest photo.HEIC out
```

## Layout

```
someCamera/           iOS app (SwiftUI + Metal)
someCameraTests/      unit tests and on-phone capture tests
someCamera.xcodeproj
Tools/FilmHarness/   Mac command-line test runner for the film engine
Tools/Darkroom/      the earlier photo-developing app's screens, not built; reworked into the harness later
```

## License

[MIT](LICENSE)
