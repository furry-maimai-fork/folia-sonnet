// packages/folia-ios-native/ios/OnnxBridge/foliaAutomixBridge.cpp
// ONNX Runtime C API bridge + native DSP for beat_this and SCNet on iOS.
// The DSP constants and loop structure mirror BeatThisRunner.kt / ScnetRunner.kt so the
// pre-processing stays numerically aligned with Android.

#include "folia_onnx.h"
#include "onnxruntime_c_api.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <functional>
#include <memory>
#include <mutex>
#include <new>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace {

constexpr double kPi = 3.14159265358979323846;

// beat_this pre-processing (matches BeatThisRunner.kt).
constexpr int kBeatSampleRate = 22050;
constexpr int kNfft = 1024;
constexpr int kHop = 441;
constexpr int kNMels = 128;
constexpr double kFmin = 30.0;
constexpr double kFmax = 11000.0;
constexpr double kLogMultiplier = 1000.0;
constexpr double kAmin = 1e-10;
constexpr double kBeatFps = static_cast<double>(kBeatSampleRate) / kHop;
constexpr int kChunkFrames = 2048;
constexpr int kOverlapFrames = 50;

// SCNet STFT (matches ScnetRunner.kt).
constexpr int kScnetSampleRate = 44100;
constexpr int kScnetNfft = 4096;
constexpr int kScnetHop = 1024;
constexpr int kScnetBins = kScnetNfft / 2 + 1;
constexpr int kScnetFrames = 476;
constexpr int kScnetPadded = 486400;
constexpr int kScnetSegment = 485100;

struct Defer {
    std::function<void()> fn;
    ~Defer() {
        if (fn) fn();
    }
};

void set_error(char **out_error, const std::string &message) {
    if (out_error == nullptr) return;
    char *copy = static_cast<char *>(std::malloc(message.size() + 1));
    if (copy == nullptr) {
        *out_error = nullptr;
        return;
    }
    std::memcpy(copy, message.c_str(), message.size() + 1);
    *out_error = copy;
}

void check_status(const OrtApi *api, OrtStatus *status) {
    if (status == nullptr) return;
    std::string message = api->GetErrorMessage(status);
    api->ReleaseStatus(status);
    throw std::runtime_error(message);
}

void fft_ortho(std::vector<float> &re, std::vector<float> &im) {
    const int n = static_cast<int>(re.size());
    int j = 0;
    for (int i = 1; i < n; ++i) {
        int bit = n >> 1;
        while ((j & bit) != 0) {
            j ^= bit;
            bit >>= 1;
        }
        j |= bit;
        if (i < j) {
            std::swap(re[i], re[j]);
            std::swap(im[i], im[j]);
        }
    }
    for (int length = 2; length <= n; length <<= 1) {
        const double angle = -2.0 * kPi / static_cast<double>(length);
        const float wRe = static_cast<float>(std::cos(angle));
        const float wIm = static_cast<float>(std::sin(angle));
        const int half = length / 2;
        for (int start = 0; start < n; start += length) {
            float curRe = 1.0f;
            float curIm = 0.0f;
            for (int k = 0; k < half; ++k) {
                const int even = start + k;
                const int odd = even + half;
                const float tRe = re[odd] * curRe - im[odd] * curIm;
                const float tIm = re[odd] * curIm + im[odd] * curRe;
                re[odd] = re[even] - tRe;
                im[odd] = im[even] - tIm;
                re[even] += tRe;
                im[even] += tIm;
                const float nextRe = curRe * wRe - curIm * wIm;
                curIm = curRe * wIm + curIm * wRe;
                curRe = nextRe;
            }
        }
    }
    const float scale = 1.0f / std::sqrt(static_cast<float>(n));
    for (int i = 0; i < n; ++i) {
        re[i] *= scale;
        im[i] *= scale;
    }
}

double hz_to_mel(double hz) {
    const double fSp = 200.0 / 3.0;
    if (hz < 1000.0) return hz / fSp;
    return 1000.0 / fSp + std::log(hz / 1000.0) / (std::log(6.4) / 27.0);
}

double mel_to_hz(double mel) {
    const double fSp = 200.0 / 3.0;
    const double minLogMel = 1000.0 / fSp;
    if (mel < minLogMel) return fSp * mel;
    return 1000.0 * std::exp((std::log(6.4) / 27.0) * (mel - minLogMel));
}

struct MelBand {
    std::vector<float> weights;
    int start = 0;
    int end = 0;
};

std::vector<MelBand> build_filterbank() {
    const int bins = kNfft / 2 + 1;
    const double melMin = hz_to_mel(kFmin);
    const double melMax = hz_to_mel(kFmax);
    std::vector<double> corners(kNMels + 2);
    for (int i = 0; i < kNMels + 2; ++i) {
        corners[i] = mel_to_hz(melMin + (melMax - melMin) * i / (kNMels + 1));
    }
    std::vector<MelBand> bands;
    bands.reserve(kNMels);
    for (int band = 0; band < kNMels; ++band) {
        MelBand entry;
        entry.weights.assign(bins, 0.0f);
        const double left = corners[band];
        const double centre = corners[band + 1];
        const double right = corners[band + 2];
        for (int bin = 0; bin < bins; ++bin) {
            const double hz = static_cast<double>(bin) * kBeatSampleRate / kNfft;
            const double rising = centre == left ? 0.0 : (hz - left) / (centre - left);
            const double falling = right == centre ? 0.0 : (right - hz) / (right - centre);
            entry.weights[bin] = static_cast<float>(std::max(0.0, std::min(rising, falling)));
        }
        int from = 0;
        while (from < bins && entry.weights[from] == 0.0f) ++from;
        int to = bins;
        while (to > from && entry.weights[to - 1] == 0.0f) --to;
        entry.start = from;
        entry.end = to;
        bands.push_back(std::move(entry));
    }
    return bands;
}

struct Mel {
    std::vector<float> data;
    size_t frames = 0;
};

Mel mel_spectrogram(const float *mono, size_t count, folia_progress_cb progress, void *context) {
    Mel mel;
    if (count == 0 || mono == nullptr) return mel;
    const std::vector<MelBand> bands = build_filterbank();
    std::vector<float> window(kNfft);
    for (int i = 0; i < kNfft; ++i) {
        window[i] = static_cast<float>(0.5 * (1.0 - std::cos(2.0 * kPi * i / kNfft)));
    }
    const size_t pad = kNfft / 2;
    if (count + 2 * pad < static_cast<size_t>(kNfft)) return mel;
    const size_t frames = (count + 2 * pad - kNfft) / kHop + 1;
    if (frames == 0) return mel;
    mel.data.resize(frames * kNMels);
    mel.frames = frames;

    std::vector<float> real(kNfft);
    std::vector<float> imag(kNfft);
    std::vector<float> magnitude(kNfft / 2 + 1);
    const float scale = static_cast<float>(1.0 / std::sqrt(static_cast<double>(kNfft)));
    const int64_t last = static_cast<int64_t>(count) - 1;

    for (size_t frame = 0; frame < frames; ++frame) {
        if ((frame & 1023) == 0 && progress != nullptr) {
            progress(context, FOLIA_PROGRESS_STAGE_MEL,
                     static_cast<double>(frame) / static_cast<double>(frames));
        }
        const int64_t start = static_cast<int64_t>(frame) * kHop - static_cast<int64_t>(pad);
        for (int index = 0; index < kNfft; ++index) {
            const int64_t source = start + index;
            float sample;
            if (source < 0) {
                int64_t at = -source;
                if (at > last) at = last;
                sample = mono[at];
            } else if (source > last) {
                int64_t at = 2 * last - source;
                if (at < 0) at = 0;
                sample = mono[at];
            } else {
                sample = mono[source];
            }
            real[index] = sample * window[index];
            imag[index] = 0.0f;
        }
        fft_ortho(real, imag);
        for (int bin = 0; bin <= kNfft / 2; ++bin) {
            magnitude[bin] = std::sqrt(real[bin] * real[bin] + imag[bin] * imag[bin]) * scale;
        }
        for (int band = 0; band < kNMels; ++band) {
            const MelBand &entry = bands[band];
            float energy = 0.0f;
            for (int bin = entry.start; bin < entry.end; ++bin) {
                energy += magnitude[bin] * entry.weights[bin];
            }
            mel.data[frame * kNMels + band] = static_cast<float>(
                std::log1p(kLogMultiplier * std::max(static_cast<double>(energy), kAmin)));
        }
    }
    return mel;
}

float sigmoid(float value) {
    return static_cast<float>(1.0 / (1.0 + std::exp(-static_cast<double>(value))));
}

std::vector<FoliaBeatPoint> pick_peaks(const std::vector<float> &beat,
                                       const std::vector<float> &downbeat, size_t to) {
    const size_t limit = std::min(to, beat.size());
    std::vector<FoliaBeatPoint> out;
    if (limit == 0 || downbeat.size() < limit) return out;
    std::vector<float> sig(limit);
    std::vector<float> dsig(limit);
    for (size_t i = 0; i < limit; ++i) {
        sig[i] = sigmoid(beat[i]);
        dsig[i] = sigmoid(downbeat[i]);
    }
    const float threshold = 0.28f;
    const int peakRadius = 3;
    const int minGapFrames = static_cast<int>(0.15 * kBeatFps);
    int64_t lastFrame = -minGapFrames;
    for (size_t frame = 0; frame < limit; ++frame) {
        const float value = sig[frame];
        if (value < threshold) continue;
        bool isPeak = true;
        for (int offset = 1; offset <= peakRadius; ++offset) {
            if (frame >= static_cast<size_t>(offset) && sig[frame - offset] > value) {
                isPeak = false;
                break;
            }
            if (frame + offset < limit && sig[frame + offset] > value) {
                isPeak = false;
                break;
            }
        }
        if (!isPeak) continue;
        if (static_cast<int64_t>(frame) - lastFrame < minGapFrames) continue;
        lastFrame = static_cast<int64_t>(frame);
        FoliaBeatPoint point{};
        point.time = static_cast<double>(frame) / kBeatFps;
        point.confidence = value;
        point.downbeat = dsig[frame] >= 0.5f ? 1 : 0;
        out.push_back(point);
    }
    return out;
}

}  // namespace

struct FoliaOrtSession {
    const OrtApi *api = nullptr;
    OrtEnv *env = nullptr;
    OrtSession *session = nullptr;
    OrtMemoryInfo *memory_info = nullptr;
    int32_t kind = 0;
    std::string input_name;
    std::vector<std::string> output_names;
    std::mutex run_mutex;

    ~FoliaOrtSession() {
        if (api == nullptr) return;
        if (session != nullptr) api->ReleaseSession(session);
        if (memory_info != nullptr) api->ReleaseMemoryInfo(memory_info);
        if (env != nullptr) api->ReleaseEnv(env);
    }
};

struct FoliaBeatResult {
    std::vector<FoliaBeatPoint> beats;
    size_t frames = 0;
    double fps = kBeatFps;
    bool cancelled = false;
};

struct FoliaStemResult {
    std::array<std::vector<float>, 4> left;
    std::array<std::vector<float>, 4> right;
    size_t length = 0;
    bool cancelled = false;
};

namespace {

struct SessionOptionsGuard {
    const OrtApi *api = nullptr;
    OrtSessionOptions *options = nullptr;
    ~SessionOptionsGuard() {
        if (api != nullptr && options != nullptr) api->ReleaseSessionOptions(options);
    }
};

void read_tensor_prefix(const OrtApi *api, OrtValue *value, std::vector<float> &out, size_t need) {
    OrtTensorTypeAndShapeInfo *info = nullptr;
    Defer cleanup_info{[&]() {
        if (info != nullptr) api->ReleaseTensorTypeAndShapeInfo(info);
    }};
    check_status(api, api->GetTensorTypeAndShape(value, &info));
    size_t elements = 0;
    check_status(api, api->GetTensorShapeElementCount(info, &elements));
    if (elements < need) throw std::runtime_error("model returned a tensor that is too small");
    void *raw = nullptr;
    check_status(api, api->GetTensorMutableData(value, &raw));
    out.resize(need);
    std::memcpy(out.data(), raw, need * sizeof(float));
}

void run_beat_chunk(FoliaOrtSession *s, const float *input_data, int64_t frames,
                    std::vector<float> &beat, std::vector<float> &downbeat) {
    const OrtApi *api = s->api;
    OrtValue *input = nullptr;
    OrtValue *outputs[2] = {nullptr, nullptr};
    Defer cleanup{[&]() {
        for (OrtValue *&value : outputs) {
            if (value != nullptr) {
                api->ReleaseValue(value);
                value = nullptr;
            }
        }
        if (input != nullptr) {
            api->ReleaseValue(input);
            input = nullptr;
        }
    }};

    const int64_t shape[3] = {1, frames, kNMels};
    const size_t elements = static_cast<size_t>(frames) * kNMels;
    check_status(api, api->CreateTensorWithDataAsOrtValue(
                          s->memory_info, const_cast<float *>(input_data),
                          elements * sizeof(float), shape, 3,
                          ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &input));
    const char *input_names[1] = {s->input_name.c_str()};
    const OrtValue *inputs[1] = {input};
    const char *output_names[2] = {s->output_names[0].c_str(), s->output_names[1].c_str()};
    check_status(api, api->Run(s->session, nullptr, input_names, inputs, 1, output_names, 2, outputs));
    if (outputs[0] == nullptr || outputs[1] == nullptr) {
        throw std::runtime_error("beat_this returned no output tensor");
    }
    read_tensor_prefix(api, outputs[0], beat, static_cast<size_t>(frames));
    read_tensor_prefix(api, outputs[1], downbeat, static_cast<size_t>(frames));
}

void irfft(std::vector<float> &re, std::vector<float> &im) {
    const int n = static_cast<int>(re.size());
    for (int k = n / 2 + 1; k < n; ++k) {
        re[k] = re[n - k];
        im[k] = -im[n - k];
    }
    for (int k = 0; k < n; ++k) im[k] = -im[k];
    fft_ortho(re, im);
    for (int k = 0; k < n; ++k) im[k] = -im[k];
}

void scnet_stft(const std::vector<float> &mono, std::vector<float> &out) {
    const int plane = kScnetBins * kScnetFrames;
    std::vector<float> re(kScnetNfft);
    std::vector<float> im(kScnetNfft);
    for (int channel = 0; channel < 2; ++channel) {
        const int base = channel * kScnetPadded;
        for (int frame = 0; frame < kScnetFrames; ++frame) {
            const int origin = frame * kScnetHop - kScnetNfft / 2;
            for (int index = 0; index < kScnetNfft; ++index) {
                const int pos = origin + index;
                int at;
                if (pos < 0) {
                    at = -pos;
                } else if (pos >= kScnetPadded) {
                    at = 2 * kScnetPadded - 2 - pos;
                } else {
                    at = pos;
                }
                if (at < 0) at = 0;
                if (at >= kScnetPadded) at = kScnetPadded - 1;
                re[index] = mono[static_cast<size_t>(base + at)];
                im[index] = 0.0f;
            }
            fft_ortho(re, im);
            const int real_plane = channel * 2 * plane;
            for (int bin = 0; bin < kScnetBins; ++bin) {
                const int offset = real_plane + bin * kScnetFrames + frame;
                out[static_cast<size_t>(offset)] = re[bin];
                out[static_cast<size_t>(offset + plane)] = im[bin];
            }
        }
    }
}

void scnet_istft_into(const float *plane_out, size_t plane, int source, int channel,
                      float *target, size_t length, size_t cursor, size_t start,
                      std::vector<float> &acc, std::vector<float> &tally,
                      std::vector<float> &re, std::vector<float> &im) {
    const size_t base = static_cast<size_t>((source * 2 + channel) * 2) * plane;
    const int half = kScnetNfft / 2;
    std::fill(acc.begin(), acc.end(), 0.0f);
    std::fill(tally.begin(), tally.end(), 0.0f);
    for (int frame = 0; frame < kScnetFrames; ++frame) {
        for (int bin = 0; bin < kScnetBins; ++bin) {
            re[bin] = plane_out[base + static_cast<size_t>(bin * kScnetFrames + frame)];
            im[bin] = plane_out[base + plane + static_cast<size_t>(bin * kScnetFrames + frame)];
        }
        irfft(re, im);
        const int origin = frame * kScnetHop;
        for (int index = 0; index < kScnetNfft; ++index) {
            const size_t at = static_cast<size_t>(origin + index);
            if (at >= acc.size()) break;
            acc[at] += re[index];
            tally[at] += 1.0f;
        }
    }
    const size_t offset = cursor - start;
    for (int index = 0; index < kScnetPadded; ++index) {
        const size_t to = offset + static_cast<size_t>(index);
        if (to >= length) break;
        const size_t at = static_cast<size_t>(half + index);
        const float w = tally[at] > 0.0f ? tally[at] : 1.0f;
        target[to] += acc[at] / w;
    }
}

}  // namespace

extern "C" {

int32_t folia_ort_create_session(const char *model_path, int32_t kind, int32_t threads,
                                 int32_t optimize_all, int32_t disable_mem_pattern,
                                 int32_t disable_cpu_arena, FoliaOrtSession **out_session,
                                 char **out_error) {
    if (out_error != nullptr) *out_error = nullptr;
    if (out_session != nullptr) *out_session = nullptr;
    try {
        if (model_path == nullptr || *model_path == '\0' || out_session == nullptr) {
            throw std::invalid_argument("model path is required");
        }
        if (kind != FOLIA_MODEL_BEAT_THIS && kind != FOLIA_MODEL_SCNET) {
            throw std::invalid_argument("unknown automix model kind");
        }
        const OrtApi *api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
        if (api == nullptr) throw std::runtime_error("ONNX Runtime C API is unavailable");
        auto holder = std::unique_ptr<FoliaOrtSession>(new FoliaOrtSession());
        holder->api = api;
        holder->kind = kind;
        check_status(api, api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "folia-automix", &holder->env));

        SessionOptionsGuard options_guard;
        options_guard.api = api;
        check_status(api, api->CreateSessionOptions(&options_guard.options));
        check_status(api, api->SetIntraOpNumThreads(options_guard.options, std::max(1, threads)));
        check_status(api, api->SetSessionGraphOptimizationLevel(
                              options_guard.options, optimize_all != 0 ? ORT_ENABLE_ALL : ORT_ENABLE_BASIC));
        if (disable_mem_pattern != 0) {
            check_status(api, api->DisableMemPattern(options_guard.options));
        }
        if (disable_cpu_arena != 0) {
            check_status(api, api->DisableCpuMemArena(options_guard.options));
        }
        check_status(api, api->CreateSession(holder->env, model_path, options_guard.options,
                                             &holder->session));
        check_status(api, api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault,
                                                   &holder->memory_info));

        size_t input_count = 0;
        size_t output_count = 0;
        check_status(api, api->SessionGetInputCount(holder->session, &input_count));
        check_status(api, api->SessionGetOutputCount(holder->session, &output_count));
        if (kind == FOLIA_MODEL_BEAT_THIS) {
            if (input_count < 1 || output_count < 2) {
                throw std::runtime_error("beat_this model does not expose input_spectrogram/beat/downbeat");
            }
            holder->input_name = "input_spectrogram";
            holder->output_names = {"beat", "downbeat"};
        } else {
            if (input_count < 1 || output_count < 1) {
                throw std::runtime_error("scnet model does not expose mix_spec/stems_spec");
            }
            holder->input_name = "mix_spec";
            holder->output_names = {"stems_spec"};
        }
        *out_session = holder.release();
        return 0;
    } catch (const std::exception &error) {
        set_error(out_error, error.what());
        return 1;
    } catch (...) {
        set_error(out_error, "unknown error while creating ONNX Runtime session");
        return 1;
    }
}

void folia_ort_release_session(FoliaOrtSession *session) { delete session; }

void folia_ort_free_error(char *error) { std::free(error); }

int32_t folia_beat_analyze(FoliaOrtSession *session, const float *mono, size_t count,
                           folia_cancel_cb cancelled, folia_progress_cb progress,
                           folia_beat_chunk_cb on_chunk, void *context,
                           FoliaBeatResult **out_result, char **out_error) {
    if (out_error != nullptr) *out_error = nullptr;
    if (out_result != nullptr) *out_result = nullptr;
    try {
        if (session == nullptr || session->kind != FOLIA_MODEL_BEAT_THIS) {
            throw std::invalid_argument("beat_this session is not loaded");
        }
        if (out_result == nullptr) throw std::invalid_argument("result pointer is required");
        std::lock_guard<std::mutex> lock(session->run_mutex);
        auto result = std::make_unique<FoliaBeatResult>();
        if (mono == nullptr || count == 0) {
            *out_result = result.release();
            return 0;
        }
        const Mel mel = mel_spectrogram(mono, count, progress, context);
        if (mel.frames == 0) {
            *out_result = result.release();
            return 0;
        }
        std::vector<float> beat_logits(mel.frames, 0.0f);
        std::vector<float> downbeat_logits(mel.frames, 0.0f);
        std::vector<uint8_t> filled(mel.frames, 0);
        size_t start = 0;
        while (start < mel.frames) {
            if (cancelled != nullptr && cancelled(context) != 0) {
                result->beats = pick_peaks(beat_logits, downbeat_logits, start);
                result->frames = start;
                result->cancelled = true;
                *out_result = result.release();
                return 0;
            }
            const size_t end = std::min(mel.frames, start + static_cast<size_t>(kChunkFrames));
            const size_t length = end - start;
            std::vector<float> beat;
            std::vector<float> downbeat;
            run_beat_chunk(session, mel.data.data() + start * kNMels,
                           static_cast<int64_t>(length), beat, downbeat);
            for (size_t i = 0; i < length; ++i) {
                const size_t frame = start + i;
                if (filled[frame] != 0) {
                    beat_logits[frame] = (beat_logits[frame] + beat[i]) / 2.0f;
                    downbeat_logits[frame] = (downbeat_logits[frame] + downbeat[i]) / 2.0f;
                } else {
                    beat_logits[frame] = beat[i];
                    downbeat_logits[frame] = downbeat[i];
                    filled[frame] = 1;
                }
            }
            if (progress != nullptr) {
                progress(context, FOLIA_PROGRESS_STAGE_INFER,
                         static_cast<double>(end) / static_cast<double>(mel.frames));
            }
            if (on_chunk != nullptr) {
                const std::vector<FoliaBeatPoint> partial =
                    pick_peaks(beat_logits, downbeat_logits, end);
                on_chunk(context, partial.data(), partial.size(),
                         static_cast<double>(end) / kBeatFps);
            }
            if (end >= mel.frames) break;
            start = end - static_cast<size_t>(kOverlapFrames);
            if (start <= 0) start = end;
        }
        result->beats = pick_peaks(beat_logits, downbeat_logits, mel.frames);
        result->frames = mel.frames;
        result->cancelled = false;
        *out_result = result.release();
        return 0;
    } catch (const std::exception &error) {
        set_error(out_error, error.what());
        return 1;
    } catch (...) {
        set_error(out_error, "unknown error during beat analysis");
        return 1;
    }
}

size_t folia_beat_result_count(const FoliaBeatResult *result) {
    return result == nullptr ? 0 : result->beats.size();
}

const FoliaBeatPoint *folia_beat_result_beats(const FoliaBeatResult *result) {
    return result == nullptr || result->beats.empty() ? nullptr : result->beats.data();
}

size_t folia_beat_result_frames(const FoliaBeatResult *result) {
    return result == nullptr ? 0 : result->frames;
}

double folia_beat_result_fps(const FoliaBeatResult *result) {
    return result == nullptr ? kBeatFps : result->fps;
}

int32_t folia_beat_result_cancelled(const FoliaBeatResult *result) {
    return result != nullptr && result->cancelled ? 1 : 0;
}

void folia_beat_result_free(FoliaBeatResult *result) { delete result; }

int32_t folia_scnet_separate(FoliaOrtSession *session, const float *left, const float *right,
                             size_t count, size_t from_sample, size_t to_sample,
                             uint32_t wanted_mask, folia_cancel_cb cancelled,
                             folia_progress_cb progress, void *context,
                             FoliaStemResult **out_result, char **out_error) {
    if (out_error != nullptr) *out_error = nullptr;
    if (out_result != nullptr) *out_result = nullptr;
    try {
        if (session == nullptr || session->kind != FOLIA_MODEL_SCNET) {
            throw std::invalid_argument("scnet session is not loaded");
        }
        if (out_result == nullptr) throw std::invalid_argument("result pointer is required");
        if (left == nullptr || right == nullptr) throw std::invalid_argument("stereo input is required");
        if (from_sample > count || to_sample > count || from_sample >= to_sample) {
            throw std::invalid_argument("invalid sample range");
        }
        if ((wanted_mask & 0x0Fu) == 0) throw std::invalid_argument("no stems requested");
        std::lock_guard<std::mutex> lock(session->run_mutex);
        auto result = std::make_unique<FoliaStemResult>();
        const size_t range = to_sample - from_sample;
        result->length = range;
        for (int stem = 0; stem < 4; ++stem) {
            if ((wanted_mask & (1u << stem)) != 0) {
                result->left[stem].assign(range, 0.0f);
                result->right[stem].assign(range, 0.0f);
            }
        }

        const OrtApi *api = session->api;
        const int plane = kScnetBins * kScnetFrames;
        const size_t plane_size = static_cast<size_t>(plane);
        std::vector<float> mono(static_cast<size_t>(2 * kScnetPadded), 0.0f);
        std::vector<float> spec(static_cast<size_t>(4 * plane), 0.0f);
        std::vector<float> re(kScnetNfft);
        std::vector<float> im(kScnetNfft);
        std::vector<float> acc(static_cast<size_t>(kScnetPadded + kScnetNfft));
        std::vector<float> tally(static_cast<size_t>(kScnetPadded + kScnetNfft));
        const size_t total_windows = (range + kScnetSegment - 1) / kScnetSegment;
        size_t window = 0;
        size_t cursor = from_sample;

        while (cursor < to_sample) {
            if (cancelled != nullptr && cancelled(context) != 0) {
                result->cancelled = true;
                result->length = std::min(cursor, to_sample) - from_sample;
                *out_result = result.release();
                return 0;
            }
            for (int channel = 0; channel < 2; ++channel) {
                const float *samples = channel == 0 ? left : right;
                const size_t base = static_cast<size_t>(channel * kScnetPadded);
                for (int index = 0; index < kScnetPadded; ++index) {
                    const size_t at = cursor + static_cast<size_t>(index);
                    mono[base + static_cast<size_t>(index)] = at < to_sample ? samples[at] : 0.0f;
                }
            }
            scnet_stft(mono, spec);

            {
                const int64_t shape[4] = {1, 4, kScnetBins, kScnetFrames};
                const char *input_names[1] = {session->input_name.c_str()};
                const char *output_names[1] = {session->output_names[0].c_str()};
                OrtValue *input = nullptr;
                OrtValue *output = nullptr;
                Defer cleanup{[&]() {
                    if (output != nullptr) api->ReleaseValue(output);
                    if (input != nullptr) api->ReleaseValue(input);
                }};
                check_status(api, api->CreateTensorWithDataAsOrtValue(
                                      session->memory_info, spec.data(),
                                      spec.size() * sizeof(float), shape, 4,
                                      ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &input));
                const OrtValue *inputs[1] = {input};
                check_status(api, api->Run(session->session, nullptr, input_names, inputs, 1,
                                           output_names, 1, &output));
                if (output == nullptr) throw std::runtime_error("scnet returned no output tensor");
                OrtTensorTypeAndShapeInfo *info = nullptr;
                Defer cleanup_info{[&]() {
                    if (info != nullptr) api->ReleaseTensorTypeAndShapeInfo(info);
                }};
                check_status(api, api->GetTensorTypeAndShape(output, &info));
                size_t elements = 0;
                check_status(api, api->GetTensorShapeElementCount(info, &elements));
                if (elements < static_cast<size_t>(16) * plane_size) {
                    throw std::runtime_error("scnet output tensor has an unexpected shape");
                }
                void *raw = nullptr;
                check_status(api, api->GetTensorMutableData(output, &raw));
                const float *output_plane = static_cast<const float *>(raw);
                for (int stem = 0; stem < 4; ++stem) {
                    if ((wanted_mask & (1u << stem)) == 0) continue;
                    for (int channel = 0; channel < 2; ++channel) {
                        float *target = channel == 0 ? result->left[stem].data()
                                                     : result->right[stem].data();
                        scnet_istft_into(output_plane, plane_size, stem, channel, target, range,
                                         cursor, from_sample, acc, tally, re, im);
                    }
                }
            }
            cursor += kScnetSegment;
            ++window;
            if (progress != nullptr) {
                progress(context, FOLIA_PROGRESS_STAGE_SEPARATE,
                         static_cast<double>(window) / static_cast<double>(total_windows));
            }
        }
        result->length = range;
        result->cancelled = false;
        *out_result = result.release();
        return 0;
    } catch (const std::exception &error) {
        set_error(out_error, error.what());
        return 1;
    } catch (...) {
        set_error(out_error, "unknown error during stem separation");
        return 1;
    }
}

const float *folia_stem_result_left(const FoliaStemResult *result, int32_t stem) {
    if (result == nullptr || stem < 0 || stem >= 4 || result->left[stem].empty()) return nullptr;
    return result->left[stem].data();
}

const float *folia_stem_result_right(const FoliaStemResult *result, int32_t stem) {
    if (result == nullptr || stem < 0 || stem >= 4 || result->right[stem].empty()) return nullptr;
    return result->right[stem].data();
}

size_t folia_stem_result_length(const FoliaStemResult *result) {
    return result == nullptr ? 0 : result->length;
}

int32_t folia_stem_result_cancelled(const FoliaStemResult *result) {
    return result != nullptr && result->cancelled ? 1 : 0;
}

void folia_stem_result_free(FoliaStemResult *result) { delete result; }

}  // extern "C"
