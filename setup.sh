#!/bin/zsh
# Fetch the pinned inference engine and public models for source builds.
set -euo pipefail
cd "$(dirname "$0")"
export UV_CACHE_DIR="$PWD/.cache"
mkdir -p .build Models
[[ -x .venv/bin/python ]] || uv venv --python 3.12 .venv
uv pip install --only-binary :all: sherpa-onnx==2.0.4 sherpa-onnx-core==2.0.4
base=https://github.com/k2-fsa/sherpa-onnx/releases/download
function fetch_meeting_model() {
    if [[ ! -f "$2" ]]; then
        curl -fLSs --retry 3 "$base/$1" -o "$2.part"
        mv "$2.part" "$2"
    fi
    echo "$3  $2" | shasum -a 256 -c -
}
asr=sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17
seg=sherpa-onnx-pyannote-segmentation-3-0
fetch_meeting_model "asr-models/$asr.tar.bz2" .build/asr.tar.bz2 7d1efa2138a65b0b488df37f8b89e3d91a60676e416f515b952358d83dfd347e
fetch_meeting_model "speaker-segmentation-models/$seg.tar.bz2" .build/seg.tar.bz2 24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488
fetch_meeting_model speaker-recongition-models/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx Models/speaker.onnx e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25
fetch_meeting_model asr-models/silero_vad.onnx Models/vad.onnx 9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6
tar -xf .build/asr.tar.bz2 -C .build
tar -xf .build/seg.tar.bz2 -C .build
cp ".build/$seg/model.onnx" Models/segment.onnx
cp ".build/$seg/LICENSE" Models/LICENSE-segmentation
cp ".build/$asr/LICENSE" Models/LICENSE-sensevoice
cp ".build/$asr/model.int8.onnx" ".build/$asr/tokens.txt" Models/
