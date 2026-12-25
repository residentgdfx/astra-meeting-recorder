#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
opts=(-module-cache-path .build/cache -swift-version 5 -target arm64-apple-macos15.0)
swiftc $opts Sources/{Audio,Storage}.swift Tests/StorageTest.swift -o .build/testStorage
.build/testStorage
swiftc $opts Sources/{Audio,Storage,Microphone,Session}.swift Tests/Defaults.swift -o .build/testDefaults
.build/testDefaults
swiftc $opts Sources/Microphone.swift Tests/Toolbar.swift -o .build/testToolbar
.build/testToolbar
if [[ "${1:-}" == "--windows" ]]; then
    swiftc $opts Sources/Microphone.swift Tests/WindowCapture.swift -o .build/testWindow
    .build/testWindow
fi
swiftc $opts Sources/Audio.swift Tests/AudioTest.swift -o .build/testAudio
fixture=.build/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17/test_wavs/zh.wav
testdir="$(mktemp -d "$PWD/.build/audio-test.XXXXXX")"
.build/testAudio "$testdir" "$fixture"
cd "会议录音.app/Contents/Resources/Models"
../../MacOS/Transcribe "$testdir" 0
grep -q '说话人' "$testdir/文字稿.txt"
grep -q -- '-->' "$testdir/字幕.srt"
[[ ! -e "$testdir/会议声音.wav" && ! -e "$testdir/麦克风.wav" ]]
../../MacOS/Transcribe "$testdir" 1
grep -q '说话人 1' "$testdir/文字稿.txt"
mkdir "$testdir/legacy"
cp "$testdir/完整录音.wav" "$testdir/legacy/会议声音.wav"
cp "$testdir/完整录音.wav" "$testdir/legacy/麦克风.wav"
../../MacOS/Transcribe "$testdir/legacy" 1
grep -q '麦克风' "$testdir/legacy/文字稿.txt"
grep -q '说话人 1' "$testdir/legacy/文字稿.txt"
echo "单文件转写、说话人分析、字幕和旧版分轨兼容测试通过"
