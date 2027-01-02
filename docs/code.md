# How the code works

camraw is an iPhone app that takes RAW photos and saves them to the Photos library. A RAW photo holds the light the sensor measured, before the phone turns it into a finished picture. camraw saves RAW photos as DNG files, a common RAW file format.

The app is written in Swift and needs iOS 18 or later. It uses no third-party code.

## Apple frameworks

| Framework | What camraw uses it for |
|---|---|
| SwiftUI | Draws the screens |
| Observation | Tells SwiftUI when the screen's data changes |
| UIKit | Holds the preview layer, reads how the phone is held, asks for time to finish work in the background |
| AVFoundation | Controls the camera: lenses, exposure, focus, preview frames and photos |
| CoreMedia, CoreVideo | Time values and image buffers for the camera frames |
| Metal, QuartzCore | Draw the preview on the graphics chip (GPU) |
| Photos | Saves photos to the library and reads the newest one |
| ImageIO | Names of the photo details, such as ISO. The film code also uses it to read HDR data |
| CoreImage, MetalPerformanceShaders | Film code only: load photos, blur images and measure brightness |
| CoreGraphics | Sizes, points and the fake camera's test picture |
| Foundation | Files, dates and JSON |
| os | Logs, locks and time measurements |

The tests use Swift Testing and XCTest. `QuickSaveTests` also uses CryptoKit, to check that files did not change. The Darkroom tool uses PhotosUI to let you pick a photo.

## Files and folders

### `camraw/`: the app

- `CamrawApp.swift`: the start of the app. It creates the parts below and connects them.
- `Camera/`
  - `CaptureServicing.swift`: the list of functions that every camera must have, and the events that it sends back.
  - `CaptureService.swift`: the real camera.
  - `FakeCaptureService.swift`: a fake camera for the simulator and the tests. It plays a test picture or a video, and creates no photo files.
  - `Capabilities.swift`: what each lens can do, such as its ISO range and RAW types. The app reads this once, at launch.
  - `CameraControls.swift`: the exposure, white balance and focus values that the app sends to the camera.
- `Preview/`
  - `PreviewRenderer.swift`: draws the camera frames with Metal.
  - `PreviewTransition.swift`: the timing and sizes of the animation between two lenses.
  - `PreviewView.swift`: puts the drawing into the SwiftUI screen.
- `Saving/`
  - `JobStore.swift`: keeps each new photo on disk until it is in the library.
  - `Writer.swift`: moves photos from the disk to the library.
  - `LastPhoto.swift`: finds the newest photo in the library, for the small picture next to the shutter button.
- `Screen/`
  - `CameraScreen.swift`: all the views of the camera screen.
  - `CameraScreenModel.swift`: the data and actions behind those views.
  - `ControlScales.swift`: the ISO, shutter and aperture steps, and the white balance and focus ranges.
  - `ControlRowGeometry.swift`, `ScreenMetrics.swift`: positions and sizes.
  - `LensPicker.swift`: the menu for lenses and for the shape of selfies.
  - `NoAccessScreen.swift`: the screen shown when Camera or Photos access is off.
- `FilmEngine.swift`, `FilmShaders.swift`, `FilmParams.swift`: the film look. They are compiled into the app, but no screen uses them yet.
- `Fixtures/`: saved lens tables in JSON, used by the fake camera and the tests. The `iPhone…` files come from real phones.

### Other folders

- `camrawTests/`: the tests. `Snapshots/` holds the saved pictures of the screen.
- `Tools/test.sh`: runs the tests on a simulator.
- `Tools/FilmHarness/`: a Mac command that puts the film look on a photo. [README.md](../README.md) shows how to build it.
- `Tools/Darkroom/`: two source files for a screen to try the film settings. The Xcode project does not build them.

## Capture modes

| Mode | What the camera takes |
|---|---|
| ProRAW | Apple ProRAW: a RAW photo that Apple has already processed in part |
| VeryRAW | Bayer RAW: the data from the sensor, without that processing |
| FilmRAW | Bayer RAW, without the film look for now. Apple's finished photo on a lens without Bayer RAW |
| Basic | Apple's finished photo. Shown only on a lens without ProRAW |

## Who works where

Each part has its own place to run, so slow work does not block the screen.

- `CameraScreenModel` runs on the main thread, like the views.
- `CaptureService`, `JobStore` and `Writer` are actors. An actor is a Swift type that lets only one piece of code use its data at a time.
- `CaptureService` runs on its own queue. Preview frames use another queue.

## From the shutter button to the library

1. You press the shutter. `CameraScreenModel` notes the time, waits until your last settings are sent, and calls `press` on `CaptureService`.
2. `CaptureService` puts the press in a queue, so quick presses are not lost. It takes the photo when the camera is ready and the chosen exposure is in use.
3. When iOS starts to take the photo, the preview goes black for a moment.
4. iOS gives the finished photo to `CaptureService`, which passes it to `JobStore`.
5. `JobStore` writes the photo and a small `job.json` file to a temporary folder, then renames the folder. So a half-written photo never looks complete. The folders are in `Jobs`, inside the app's Application Support folder.
6. `CaptureService` sends a `stored` event. `CameraScreenModel` then starts `Writer`.
7. `Writer` adds the photos to the library one at a time, oldest first. Just before it adds a photo, it writes the photo's library ID to the disk.
8. When the photo is in the library, its folder is deleted.

If the app stops before step 8, the folder is still there. At the next launch, `Writer` looks for the library ID. If that photo is already in the library, it deletes the folder. If not, it saves the photo. So each photo is saved once.

When you leave the app, it asks iOS for more time to finish steps 4 to 8.

## From the camera to the preview

1. `CaptureService` gets each frame from iOS. iOS drops frames that come too late.
2. It passes the frame, with the name of its lens, to `PreviewRenderer`.
3. `PreviewRenderer` gives the frame to the GPU, which draws it into a Metal layer.
4. `PreviewView` shows that layer on the screen.

A new lens needs a moment to start. During that time `PreviewRenderer` keeps the last frame and zooms it, then fades in the new lens. Between the front and back cameras, the new picture spreads from the centre instead. With Reduce Motion on, it only fades.

## Not finished yet

The HDR, self-timer and settings buttons are on the screen but do not change the photo or open anything. The film controls side of FilmRAW is empty.

## Run the app without a camera

The simulator always uses the fake camera. These environment variables change what the app does at launch:

- `CAMRAW_FAKE=1`: use the fake camera on a phone.
- `CAMRAW_FIXTURE`: the name of the lens table to use, for example `iPhone19,2`.
- `CAMRAW_FEED`: the path of a video to play as the preview.
- `CAMRAW_ASK_PERMISSION=1`: ask for real Camera and Photos access, with the fake camera.

## Run the tests

On a simulator:

```sh
Tools/test.sh
```

This picks an iPhone simulator with the newest iOS. GitHub runs the same script after each push to `main`.

- The `Photos library` tests run only on a simulator, and only if the app may use Photos. Install the app on a running simulator once, then run `xcrun simctl privacy booted grant photos local.somecamera.app`. Each run adds a few small photos to that simulator.
- The `Snapshots` tests also run only on a simulator. They compare the screen with the pictures in `camrawTests/Snapshots/`. After a planned design change, run `TEST_RUNNER_RECORD_SNAPSHOTS=1 Tools/test.sh` to save new pictures, and look at them before you commit.

On a phone, open camraw once and allow the camera. Then run:

```sh
xcodebuild test -scheme camraw -destination 'platform=iOS,name=<phone name>'
```

### Tests that need a phone

All tests written with XCTest (the classes that end in `: XCTestCase`) need a real phone. They are skipped on a simulator. The other tests use Swift Testing (`@Test`).

- **Check that the app works:** `DeviceCaptureTests`, `ExposureProbeTests`, `FocusProbeTests`, `FlashPhotoTests`, `ModeSwitchPhotoTests`, `PhotoOrientationTests`, `PreviewSpeedTests`, `LensSwitchTimingTests`, `QuickPressTests`, `ShotsOnDiskTests`, `QuickSaveTests`.
- **Measure what iPhones and iOS do:** `CaptureSpeedSweepTests`, `FixedExposureTests`, `LargeRawExperimentTests`, `LensSwitchProbeTests`, `ModeSwitchProbeTests`, `RawFormatSurveyTests`, `RotationSurveyTests`, `SquareSensorProbeTests`. They print results, and most of them check nothing.

Two of them add photos to the phone's library:

- `QuickSaveTests` saves up to 10 photos, then asks to delete them. Someone must tap Delete. It runs only if you put `TEST_RUNNER_SAVE_TO_PHOTOS=1` before the command.
- `SquareSensorProbeTests.testPhotosOriginalPlusEdit` adds up to two test pictures and does not delete them.
