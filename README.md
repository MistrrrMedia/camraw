# camraw

cool af raw camera with manual control and physics based granular film simulation

**warning:** this shit is not even done yet. come back later. see what works below. see what doesn't (yet) further down.

## What works

### Camera

- ProRAW: apple merges a bunch of raw captures and cleans them up.
- VeryRAW: _one_ raw sensor capture and... that's it
- manual ISO, shutter, white balance and focus
- lens switching
    - aspect ratio switching on square selfie sensors
- flash

### Film sim (Mac only for now)

no LUTs. each step copies something real film does:

| Film | FilmRAW |
|---|---|
| Three colour layers | Splits the photo into three overlapped layers |
| Halation: light bounces off the film base | Blurs the light and adds it back, mostly to red |
| Silver crystal grain | Adds noise based on how many crystals fit in a pixel |
| Layers affect each other | Pushes colours apart, then bleeds them a little |
| Paper print | Balances colour, flips the negative, adds contrast |

reads iPhone HDR data, so light bulbs glow and white walls mostly don't.

five formats from 120 to 8 mm. all of it is metal work.

**film sim on a Mac, with an iPhone HDR photo:**

```sh
swiftc -O camraw/FilmShaders.swift camraw/FilmParams.swift camraw/FilmEngine.swift Tools/FilmHarness/main.swift -o filmtest
mkdir -p out
./filmtest photo.HEIC out
```

## What doesn't work (yet)

- FilmRAW: like the whole damn thing
	- Live film look in the viewfinder
	- granular controls
	- metal film pipeline in iOS
- (manual) focus peaking, loupe, and zebras
- hdr
- camera control pad/button whatever
- lockscreen/cc shortcut

## Build it

needs Xcode 27 and at least iOS 18. open `camraw.xcodeproj`, set your team and bundle id, run. 

tests: `Tools/test.sh`.

how the code works: [docs/code.md](docs/code.md).

## License

[MIT](LICENSE)
