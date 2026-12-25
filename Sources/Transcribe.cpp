// Runs in a child process. The working directory is the app's read-only Models folder.
#include <sherpa-onnx/c-api/c-api.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <memory>
#include <string>
#include <vector>

namespace fs = std::filesystem;
using namespace std;
constexpr int rate = 16000;
struct Span { int start, end, id; };
struct Line { int start, end; string name, text; };
static void status(const string &s) { cout << s << endl; }
static int32_t progress(int32_t i, int32_t n) {
    if (n > 0 && (i % max(1, n/100) == 0 || i == n))
        status("区分说话人  " + to_string(int(100.0*i/n)) + "%");
    return 0;
}
static vector<Span> diarize(const SherpaOnnxWave &w, int count) {
    SherpaOnnxOfflineSpeakerDiarizationConfig cfg{};
    cfg.segmentation.pyannote.model = "segment.onnx";
    cfg.segmentation.num_threads = 2;
    cfg.embedding.model = "speaker.onnx";
    cfg.embedding.num_threads = 2;
    cfg.clustering.num_clusters = count > 0 ? count : -1;
    cfg.clustering.threshold = 0.5;
    cfg.min_duration_on = 0.25;
    cfg.min_duration_off = 0.38;
    vector<Span> turns;
    auto d = SherpaOnnxCreateOfflineSpeakerDiarization(&cfg);
    if (!d) return turns;
    auto r = SherpaOnnxOfflineSpeakerDiarizationProcessWithCallbackNoArg(d, w.samples, w.num_samples, progress);
    if (r) {
        int n = SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments(r);
        auto a = SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime(r);
        if (a) {
            for (int i = 0; i < n; ++i) {
                int b = max(0, int(a[i].start*rate)), e = min(w.num_samples, int(a[i].end*rate));
                if (e <= b) continue;
                // Overlapping voices share one waveform. Avoid decoding overlaps twice.
                if (!turns.empty() && b < turns.back().end) {
                    if (e <= turns.back().end) continue;
                    b = turns.back().end = b + (turns.back().end - b)/2;
                }
                if (!turns.empty() && a[i].speaker == turns.back().id && b - turns.back().end < rate/2)
                    turns.back().end = e;
                else turns.push_back({b, e, a[i].speaker});
            }
            SherpaOnnxOfflineSpeakerDiarizationDestroySegment(a);
        }
        SherpaOnnxOfflineSpeakerDiarizationDestroyResult(r);
    }
    SherpaOnnxDestroyOfflineSpeakerDiarization(d);
    return turns;
}

static vector<Span> speech(const SherpaOnnxWave &w) {
    SherpaOnnxVadModelConfig cfg{};
    cfg.silero_vad.model = "vad.onnx";
    cfg.silero_vad.threshold = 0.4;
    cfg.silero_vad.min_silence_duration = 0.55;
    cfg.silero_vad.min_speech_duration = 0.2;
    cfg.silero_vad.max_speech_duration = 22;
    cfg.silero_vad.window_size = 512;
    cfg.sample_rate = rate;
    cfg.num_threads = 1;
    auto vad = SherpaOnnxCreateVoiceActivityDetector(&cfg, 60);
    if (!vad) throw runtime_error("无法加载人声检测模型");
    vector<Span> turns;
    for (int i = 0; i < w.num_samples; i += 512) {
        int n = min(512, w.num_samples-i);
        SherpaOnnxVoiceActivityDetectorAcceptWaveform(vad, w.samples+i, n);
        if (i+n == w.num_samples) SherpaOnnxVoiceActivityDetectorFlush(vad);
        while (!SherpaOnnxVoiceActivityDetectorEmpty(vad)) {
            auto s = SherpaOnnxVoiceActivityDetectorFront(vad);
            if (s) {
                turns.push_back({max(0, int(s->start)), min(w.num_samples, int(s->start+s->n)), 0});
                SherpaOnnxDestroySpeechSegment(s);
            }
            SherpaOnnxVoiceActivityDetectorPop(vad);
        }
    }
    SherpaOnnxDestroyVoiceActivityDetector(vad);
    return turns;
}

// Split long monologues at a low-energy gap, keeping ASR inputs below 30 seconds.
static int cut(const float *x, int b, int e) {
    if (e-b <= 27*rate) return e;
    double lowest = 1e10;
    int best = b + 24*rate;
    for (int i=b+18*rate; i<b+26*rate; i+=320) {
        double energy = 0;
        for (int j=-480; j<480; ++j) energy += x[i+j]*x[i+j];
        if (energy < lowest) { best=i; lowest=energy; }
    }
    return best;
}

static void transcribe(const fs::path &path, const SherpaOnnxOfflineRecognizer *asr,
                       bool mic, int count, vector<Line> &lines) {
    status(mic ? "分析麦克风" : "分析录音");
    unique_ptr<const SherpaOnnxWave, decltype(&SherpaOnnxFreeWave)> wave(
        SherpaOnnxReadWave(path.c_str()), SherpaOnnxFreeWave);
    if (!wave || wave->sample_rate != rate) throw runtime_error("录音文件无法读取");
    auto &w = *wave;
    if (w.num_samples < rate/5 || none_of(w.samples, w.samples+w.num_samples,
        [](float x) { return abs(x) > 0.0002f; })) return;
    vector<Span> turns;
    if (!mic && count != 1 && w.num_samples >= 10*rate) turns = diarize(w, count);
    bool grouped = !turns.empty() || count == 1;
    if (turns.empty()) turns = speech(w);
    map<int,int> names;
    int lastPercent = -1;
    for (auto &t: turns) {
        for (int b=t.start; b<t.end;) {
            int p = int(100.0*b/w.num_samples);
            if (p != lastPercent) status(string(mic ? "转写麦克风  " : "转写录音  ")+to_string(p)+"%");
            lastPercent = p;
            int e = cut(w.samples, b, t.end);
            int start = b == t.start ? max(0, b-1600) : b;
            int end = e == t.end ? min(w.num_samples, e+1600) : e;
            auto st = SherpaOnnxCreateOfflineStream(asr);
            if (!st) throw runtime_error("无法创建识别任务");
            SherpaOnnxAcceptWaveformOffline(st, rate, w.samples+start, end-start);
            SherpaOnnxDecodeOfflineStream(asr, st);
            auto result = SherpaOnnxGetOfflineStreamResult(st);
            string text = result && result->text ? result->text : "";
            if (result) SherpaOnnxDestroyOfflineRecognizerResult(result);
            SherpaOnnxDestroyOfflineStream(st);
            text.erase(0, text.find_first_not_of(" \n\t"));
            if (!text.empty()) {
                int id = names.emplace(t.id, int(names.size()+1)).first->second;
                string name = mic ? "麦克风" : grouped ? "说话人 "+to_string(id) : "说话人";
                lines.push_back({b,e,name,text});
            }
            b = e;
        }
    }
}
static string timestamp(int sample, bool ms) {
    int t = sample/rate;
    char buf[48];
    snprintf(buf, sizeof buf, "%02d:%02d:%02d,%03d", t/3600, t/60%60, t%60, sample%rate/16);
    string s(buf);
    return ms ? s : s.substr(0,s.size()-4);
}
int main(int argc, char **argv) try {
    if (argc < 2) return 1;
    fs::path dir(argv[1]);
    int count = argc >= 3 ? atoi(argv[2]) : 0;
    SherpaOnnxOfflineRecognizerConfig cfg{};
    cfg.feat_config.sample_rate = rate;
    cfg.feat_config.feature_dim = 80;
    cfg.model_config.sense_voice.model = "model.int8.onnx";
    cfg.model_config.sense_voice.language = "auto";
    cfg.model_config.sense_voice.use_itn = 1;
    cfg.model_config.tokens = "tokens.txt";
    cfg.model_config.num_threads = 3;
    cfg.decoding_method = "greedy_search";
    auto asr = SherpaOnnxCreateOfflineRecognizer(&cfg);
    if (!asr) throw runtime_error("语音模型加载失败");
    vector<Line> lines;
    // Prefer the original sources for legacy sessions. Never decode the mix twice.
    if (fs::exists(dir/"会议声音.wav") && fs::exists(dir/"麦克风.wav")) {
        transcribe(dir/"会议声音.wav",asr,false,count,lines);
        transcribe(dir/"麦克风.wav",asr,true,1,lines);
    } else {
        auto audio = fs::exists(dir/"完整录音.wav") ? "完整录音.wav" : "会议声音.wav";
        transcribe(dir/audio,asr,false,count,lines);
    }
    SherpaOnnxDestroyOfflineRecognizer(asr);
    stable_sort(lines.begin(),lines.end(),[](auto &a,auto &b){ return a.start<b.start; });
    ofstream txt(dir/".text.tmp"), sub(dir/".sub.tmp");
    txt << dir.filename().string() << "\n\n";
    if (lines.empty()) txt << "未识别到清晰的人声，请检查音源和录音权限。\n";
    int i=0;
    for (auto &line:lines) {
        txt << "[" << timestamp(line.start,false) << "]  " << line.name << "　" << line.text << "\n\n";
        sub << ++i << "\n" << timestamp(line.start,true) << " --> " << timestamp(line.end,true)
            << "\n" << line.name << "　" << line.text << "\n\n";
    }
    txt.close(); sub.close();
    if (!txt || !sub) throw runtime_error("写入文字稿失败");
    fs::rename(dir/".sub.tmp",dir/"字幕.srt");
    fs::rename(dir/".text.tmp",dir/"文字稿.txt");
    return lines.empty() ? 2 : 0;
} catch (const exception &e) { cerr << e.what() << endl; return 1; }
