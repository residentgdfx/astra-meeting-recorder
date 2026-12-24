#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
lib="$PWD/.venv/lib/python3.12/site-packages/sherpa_onnx"
app="$PWD/会议录音.app"
out="$app/Contents"
mkdir -p "$out"/{Resources/Models,MacOS,Frameworks} .build/Meeting.iconset
cp Info.plist "$out"
cp Models/* "$out/Resources/Models/"
cp .venv/lib/python3.12/site-packages/sherpa_onnx-*.dist-info/licenses/LICENSE "$out/Resources/LICENSE-sherpa-onnx"
cp "$lib"/lib/{libonnxruntime,libsherpa-onnx-c-api}.dylib "$out/Frameworks/"
cp Sources/Icon.tool .build/icon.swift
swift -module-cache-path .build/cache .build/icon.swift
cp .build/Meeting.icns "$out/Resources/Meeting.icns"
clang++ -std=c++17 -O2 Sources/Transcribe.cpp -I"$lib/include" -L"$lib/lib" -lsherpa-onnx-c-api \
    -Wl,-rpath,@executable_path/../Frameworks -o "$out/MacOS/Transcribe"
swiftc -module-cache-path .build/cache -swift-version 5 -O -target arm64-apple-macos15.0 Sources/*.swift -o "$out/MacOS/MeetingRecorder"
for file in "$out"/Frameworks/*.dylib "$out/MacOS/Transcribe" "$app"; do
    codesign --force --sign - "$file"
done
codesign --verify --deep --strict --verbose=2 "$app"
