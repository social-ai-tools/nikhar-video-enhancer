#!/bin/zsh
# Builds Nikhar.app with only the free Command Line Tools (no Xcode). usage: ./build.sh [output folder]
set -e; cd "${0:a:h}"; OUT="${1:-build}"; mkdir -p "$OUT"; T=$(mktemp -d); A="$T/Nikhar.app"; mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"
pids=(); for a in arm64 x86_64; do swiftc -O -swift-version 5 -suppress-warnings -target $a-apple-macos14.0 Sources/*.swift -o "$T/n-$a" & pids+=$!; done
swiftc -O tools/compile_models.swift -o "$T/cm" & pids+=$!
for p in $pids; do wait $p; done
lipo -create "$T/n-arm64" "$T/n-x86_64" -output "$A/Contents/MacOS/Nikhar"; ditto -x -k Resources/models.zip "$T/models"; "$T/cm" "$T/models" "$A/Contents/Resources"
# the four model shapes share identical weights: keep one copy
R="$A/Contents/Resources"; first=($R/detail_*.mlmodelc(N)); for m in ${first[2,-1]}; do cmp -s "$m/weights/weight.bin" "$first[1]/weights/weight.bin" && ln -sf "../../${first[1]:t}/weights/weight.bin" "$m/weights/weight.bin"; done
cp Resources/Shaders.metal Resources/Real-ESRGAN-LICENSE.txt "$A/Contents/Resources/"; [ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$A/Contents/Resources/"
cp Info.plist "$A/Contents/Info.plist"; codesign --force --deep -s - "$A"; rm -rf "$OUT/Nikhar.app"; ditto "$A" "$OUT/Nikhar.app"; rm -rf "$T"; du -sh "$OUT/Nikhar.app"
