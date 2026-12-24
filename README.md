# Nikhar Video Enhancer

Upscales, cleans and sharpens video on your own device. No account, no uploads, no watermark.

- **In the browser** (Windows, Mac, Android): https://nikhar-video-enhancer.netlify.app (files in `web/`). Needs a browser with WebGPU, such as current Chrome or Edge.
- **Mac app**: [download](downloads/Nikhar-mac.zip). It is not notarised by Apple, so the first launch must be allowed in System Settings > Privacy & Security.

## Instagram Reel preset
One click sets everything: natural AI detail, colours held to the source, clean-up measured per clip, and a file inside [Meta's published Reels limits](https://developers.facebook.com/documentation/instagram-platform/instagram-graph-api/reference/ig-user/media.md): up to 1080×1920, H.264 (HEVC for HDR), about 20 Mb/s with a 25 Mb/s ceiling, constant frame rate, closed GOP, under 300 MB.

Instagram re-encodes every upload, and no export setting prevents that. The preset gives it the best file to start from.

## Mac app features

- **Detail AI**: Real-ESRGAN compact network on the Apple Neural Engine
- **Natural AI**: Apple's temporal video super-resolution (macOS 26 or newer; downloads about 120 MB once, from Apple)
- **Turbo**: GPU-only resize and sharpening, for quick jobs and older computers
- Noise reduction across frames, compression clean-up, halo control, grain, clarity, vibrance
- Higher frame rate and slow motion with generated in-between frames (macOS 26 or newer)
- Output up to 8K in HEVC, HEVC 10-bit, H.264 or ProRes, with original audio
- Before/after preview, presets, automatic settings, export queue
- Repeated frames are detected and not processed twice

## Build
Needs only Apple's free Command Line Tools (`xcode-select --install`).

    ./build.sh ~/Desktop

Requires macOS 14 or newer.

## Browser version
Serve the `web/` folder with any static server: `python3 -m http.server -d web`. There is no build step. `tools/build_web_model.py` packs the weights.

## Command line
    Nikhar.app/Contents/MacOS/Nikhar --cli in.mp4 --preset "4K Enhance" --out folder

Options: `--engine turbo|detail|natural`, `--size "4K"`, `--codec "H.264"`, `--fps 60`, `--slow 2`, `--best`, `--auto`, `--denoise 0.3`, `--preview 2.5`, `--set sharpen=0.3,grain=0`

`tools/check.py source output [slow-motion factor]` compares every exported frame with the source.

## Licences
Browser video reading and writing: Mediabunny, MPL-2.0 (see `web/mediabunny-LICENSE.txt`). App code: MIT (see LICENSE). Bundled model: Real-ESRGAN by Xintao Wang et al., BSD-3-Clause (see `Resources/Real-ESRGAN-LICENSE.txt`).
Not affiliated with Topaz Labs or Apple.
