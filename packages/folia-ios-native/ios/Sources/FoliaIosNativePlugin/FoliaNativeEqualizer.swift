import Foundation
import AVFoundation
import MediaToolbox

// 当前文件：iOS 原生播放（AVPlayer）的实时音频处理：十段均衡器与 512 点 FFT 频谱。
//
// AVPlayer 本身没有可插入的 DSP 节点；这里用 MTAudioProcessingTap 把解码后的 PCM
// 借出来（PreEffects），在 tap 里跑与 Android BiquadFilter.kt / TenBandEq.kt /
// SpectrumAnalyzer.kt 同一套公式的二阶滤波与 FFT，再把结果写回 buffer list。
// 因此 EQ 设置（FoliaNativePlayer.setEqualizer）与频谱（getSpectrum）都作用在
// 「真正送去出声的那份 PCM」上，而不是另开一台不参与播放的引擎。
//
// 能生效的范围：支持 audioMix / audioProcessingTap 的 AVPlayerItem（渐进式 HTTP /
// 本地文件）。HLS 这类由系统管理的流媒体不保证把 PCM 交给 tap —— 拿不到就保持原声
// （fail-open：绝不因为 DSP 装不上而让播放失败）。
//
// 线程：FoliaAudioDSP 的字段由 NSLock 保护，桥线程写设置、音频线程每块读一份快照；
// FoliaRealtimeProcessor / FoliaSpectrumAnalyzer 只属于音频线程，不加锁。
// 系数与频段映射和 Android 逐公式一致，两个平台的听感与频谱刻度才能对得上。

// MARK: - 均衡器配置（协议 version 2 的执行子集）

struct FoliaEqualizerConfig: Equatable {
    static let bandCount = 10
    /// 与 Android EQ_BAND_FREQUENCIES / Web 的 AUDIO_EQUALIZER_BANDS 一致。
    static let bandFrequencies: [Float] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    /// GEQ 的固定 Q（Web connectAudioEqualizerGraph 的 filter.Q = 1.4）。
    static let bandQ: Float = 1.4
    static let minQ: Float = 0.3
    static let maxQ: Float = 8

    var enabled = false
    var gains: [Float] = [Float](repeating: 0, count: FoliaEqualizerConfig.bandCount)
    var mode = 0
    var q: Float = 1.4
    var globalGainDb: Float = 0
    var highpassHz: Float = 20
    var lowpassHz: Float = 20000
    var postEnabled = false
    var postGains: [Float] = [Float](repeating: 0, count: FoliaEqualizerConfig.bandCount)
    var postMode = 0
    var postQ: Float = 1.4
    var postGlobalGainDb: Float = 0

    /// 解析 Web 推来的 NativeEqualizerSettings；只取本实现会执行的部分。
    /// 其余块（混响 / 压缩 / 饱和 / 母带…）参数缺席或超出范围时按中性处理，不会让设置失败。
    static func parse(_ raw: [String: Any]) -> FoliaEqualizerConfig {
        var config = FoliaEqualizerConfig()
        config.enabled = foliaBool(raw["enabled"])
        let gains = foliaDoubleArray(raw["gains"])
        for index in 0..<bandCount {
            let value = index < gains.count ? gains[index] : 0
            config.gains[index] = Float(min(max(value, -12), 12))
        }
        if let eq = raw["eq"] as? [String: Any] {
            config.mode = ((eq["mode"] as? String)?.lowercased() == "peq") ? 1 : 0
            config.q = Float(min(max(foliaNumber(eq["q"]) ?? 1.4, 0.3), 8.0))
            config.globalGainDb = Float(min(max(foliaNumber(eq["globalGainDb"]) ?? 0, -24.0), 12.0))
        }
        if let effects = raw["effects"] as? [String: Any] {
            config.highpassHz = Float(min(max(foliaNumber(effects["highpass"]) ?? 20, 20), 2000))
            config.lowpassHz = Float(min(max(foliaNumber(effects["lowpass"]) ?? 20000, 500), 20000))
        }
        if let post = raw["postEq"] as? [String: Any] {
            config.postEnabled = foliaBool(post["enabled"])
            let postGains = foliaDoubleArray(post["gains"])
            for index in 0..<bandCount {
                let value = index < postGains.count ? postGains[index] : 0
                config.postGains[index] = Float(min(max(value, -12), 12))
            }
            config.postMode = ((post["mode"] as? String)?.lowercased() == "peq") ? 1 : 0
            config.postQ = Float(min(max(foliaNumber(post["q"]) ?? 1.4, 0.3), 8.0))
            config.postGlobalGainDb = Float(min(max(foliaNumber(post["globalGainDb"]) ?? 0, -24.0), 12.0))
        }
        return config
    }
}

/// 一次音频块处理要读的全部状态；`flushGeneration` 变化表示 seek / 换源，要清滤波器尾巴。
struct FoliaAudioSnapshot {
    var config = FoliaEqualizerConfig()
    var spectrumEnabled = false
    var flushGeneration = 0
    var spectrumGeneration = 0
}

// MARK: - JSON 取值小工具（JSValue 可能桥成 NSNumber / String / [String: JSValue]）

private func foliaNumber(_ value: Any?) -> Double? {
    if value == nil || value is NSNull { return nil }
    if let number = value as? NSNumber { return number.doubleValue }
    if let double = value as? Double { return double }
    if let int = value as? Int { return Double(int) }
    if let float = value as? Float { return Double(float) }
    if let string = value as? String { return Double(string) }
    return nil
}

private func foliaBool(_ value: Any?) -> Bool {
    if value == nil || value is NSNull { return false }
    if let bool = value as? Bool { return bool }
    if let number = value as? NSNumber { return number.boolValue }
    return false
}

private func foliaDoubleArray(_ value: Any?) -> [Double] {
    guard let array = value as? [Any] else { return [] }
    return array.map { foliaNumber($0) ?? 0 }
}

// MARK: - 单个二阶节（RBJ Audio EQ Cookbook，系数与 Android BiquadFilter.kt 一致）

private struct FoliaBiquad {
    private static let maxChannels = 8

    var b0: Float = 1
    var b1: Float = 0
    var b2: Float = 0
    var a1: Float = 0
    var a2: Float = 0
    var z1 = [Float](repeating: 0, count: FoliaBiquad.maxChannels)
    var z2 = [Float](repeating: 0, count: FoliaBiquad.maxChannels)
    var active = false

    mutating func reset() {
        for index in 0..<Self.maxChannels {
            z1[index] = 0
            z2[index] = 0
        }
    }

    mutating func bypass() {
        if active { reset() }
        active = false
        b0 = 1
        b1 = 0
        b2 = 0
        a1 = 0
        a2 = 0
    }

    mutating func process(_ input: Float, _ channel: Int) -> Float {
        if !active { return input }
        let index = (channel >= 0 && channel < Self.maxChannels) ? channel : 0
        let output = b0 * input + z1[index]
        z1[index] = b1 * input - a1 * output + z2[index]
        z2[index] = b2 * input - a2 * output
        return output
    }

    private mutating func normalize(_ b0: Float, _ b1: Float, _ b2: Float, _ a0: Float, _ a1: Float, _ a2: Float) {
        self.b0 = b0 / a0
        self.b1 = b1 / a0
        self.b2 = b2 / a0
        self.a1 = a1 / a0
        self.a2 = a2 / a0
        active = true
    }

    private static func omega(_ sampleRate: Float, _ frequency: Float) -> Float {
        let clamped = min(max(frequency, 10), sampleRate * 0.475)
        return 6.283185307179586 * clamped / sampleRate
    }

    mutating func setPeaking(sampleRate: Float, frequency: Float, q: Float, gainDb: Float) {
        if abs(gainDb) < 0.01 {
            bypass()
            return
        }
        let w0 = Self.omega(sampleRate, frequency)
        let cosW0 = cosf(w0)
        let alpha = sinf(w0) / (2 * max(q, 0.1))
        let a = powf(10, gainDb / 40)
        normalize(1 + alpha * a, -2 * cosW0, 1 - alpha * a,
                  1 + alpha / a, -2 * cosW0, 1 - alpha / a)
    }

    mutating func setLowShelf(sampleRate: Float, frequency: Float, gainDb: Float) {
        if abs(gainDb) < 0.01 {
            bypass()
            return
        }
        let w0 = Self.omega(sampleRate, frequency)
        let cosW0 = cosf(w0)
        let sinW0 = sinf(w0)
        let a = powf(10, gainDb / 40)
        let alpha = sinW0 / 2 * sqrtf(2)
        let twoSqrtAAlpha = 2 * sqrtf(a) * alpha
        normalize(a * ((a + 1) - (a - 1) * cosW0 + twoSqrtAAlpha),
                  2 * a * ((a - 1) - (a + 1) * cosW0),
                  a * ((a + 1) - (a - 1) * cosW0 - twoSqrtAAlpha),
                  (a + 1) + (a - 1) * cosW0 + twoSqrtAAlpha,
                  -2 * ((a - 1) + (a + 1) * cosW0),
                  (a + 1) + (a - 1) * cosW0 - twoSqrtAAlpha)
    }

    mutating func setHighShelf(sampleRate: Float, frequency: Float, gainDb: Float) {
        if abs(gainDb) < 0.01 {
            bypass()
            return
        }
        let w0 = Self.omega(sampleRate, frequency)
        let cosW0 = cosf(w0)
        let sinW0 = sinf(w0)
        let a = powf(10, gainDb / 40)
        let alpha = sinW0 / 2 * sqrtf(2)
        let twoSqrtAAlpha = 2 * sqrtf(a) * alpha
        normalize(a * ((a + 1) + (a - 1) * cosW0 + twoSqrtAAlpha),
                  -2 * a * ((a - 1) + (a + 1) * cosW0),
                  a * ((a + 1) + (a - 1) * cosW0 - twoSqrtAAlpha),
                  (a + 1) - (a - 1) * cosW0 + twoSqrtAAlpha,
                  2 * ((a - 1) - (a + 1) * cosW0),
                  (a + 1) - (a - 1) * cosW0 - twoSqrtAAlpha)
    }

    mutating func setHighPass(sampleRate: Float, frequency: Float, q: Float) {
        // 20 Hz 是 Web 侧的中性值：再低只切直流，不值得多跑一遍。
        if frequency <= 21 {
            bypass()
            return
        }
        let w0 = Self.omega(sampleRate, frequency)
        let cosW0 = cosf(w0)
        let alpha = sinf(w0) / (2 * max(q, 0.1))
        normalize((1 + cosW0) / 2, -(1 + cosW0), (1 + cosW0) / 2,
                  1 + alpha, -2 * cosW0, 1 - alpha)
    }

    mutating func setLowPass(sampleRate: Float, frequency: Float, q: Float) {
        let ceiling = sampleRate * 0.475
        if frequency >= ceiling - 1 || frequency >= 19000 {
            bypass()
            return
        }
        let w0 = Self.omega(sampleRate, frequency)
        let cosW0 = cosf(w0)
        let alpha = sinf(w0) / (2 * max(q, 0.1))
        normalize((1 - cosW0) / 2, 1 - cosW0, (1 - cosW0) / 2,
                  1 + alpha, -2 * cosW0, 1 - alpha)
    }
}

// MARK: - 频谱（照 Android SpectrumAnalyzer.kt：512 点 FFT、Hann、32 段对数频段、0..1 = -90..0 dB）

final class FoliaSpectrumAnalyzer {
    static let fftSize = 512
    static let bandCount = 32
    private static let minHz = 20.0
    private static let maxHz = 20000.0
    private static let frameMs: Float = 48
    private static let floorDb: Float = -90

    private let sampleRate: Float
    private let window: [Float]
    private let cosTable: [Float]
    private let sinTable: [Float]
    private let reverse: [Int]
    private let bandStart: [Int]
    private let bandEnd: [Int]
    private let hopFrames: Int

    private var re: [Float]
    private var im: [Float]
    private var ring: [Float]
    private var ringIndex = 0
    private var written = 0
    private var framesSinceAnalysis = 0
    private var smoothed: [Float]
    private(set) var bands: [Float]

    init(sampleRate: Float) {
        let n = Self.fftSize
        self.sampleRate = sampleRate
        var window = [Float](repeating: 0, count: n)
        for index in 0..<n {
            window[index] = 0.5 - 0.5 * cosf(2 * Float.pi * Float(index) / Float(n - 1))
        }
        var cosTable = [Float](repeating: 0, count: n / 2)
        var sinTable = [Float](repeating: 0, count: n / 2)
        for index in 0..<(n / 2) {
            let angle = 2 * Float.pi * Float(index) / Float(n)
            cosTable[index] = cosf(angle)
            sinTable[index] = -sinf(angle)
        }
        var reverse = [Int](repeating: 0, count: n)
        let bits = 9
        for index in 0..<n {
            var source = index
            var reversed = 0
            for _ in 0..<bits {
                reversed = (reversed << 1) | (source & 1)
                source >>= 1
            }
            reverse[index] = reversed
        }
        var bandStart = [Int](repeating: 0, count: Self.bandCount)
        var bandEnd = [Int](repeating: 0, count: Self.bandCount)
        let nyquist = Double(sampleRate) / 2.0
        let binHz = Double(sampleRate) / Double(n)
        let ratio = Self.maxHz / Self.minHz
        for band in 0..<Self.bandCount {
            let low = Self.minHz * pow(ratio, Double(band) / Double(Self.bandCount))
            let high = Self.minHz * pow(ratio, Double(band + 1) / Double(Self.bandCount))
            let start = min(max(Int(low / binHz), 1), n / 2 - 1)
            let end = min(max(Int(high / binHz), start + 1), n / 2)
            bandStart[band] = start
            bandEnd[band] = end
            if low > nyquist {
                bandStart[band] = n / 2 - 1
                bandEnd[band] = n / 2
            }
        }
        self.window = window
        self.cosTable = cosTable
        self.sinTable = sinTable
        self.reverse = reverse
        self.bandStart = bandStart
        self.bandEnd = bandEnd
        self.hopFrames = max(1, Int((Self.frameMs / 1000) * sampleRate))
        self.re = [Float](repeating: 0, count: n)
        self.im = [Float](repeating: 0, count: n)
        self.ring = [Float](repeating: 0, count: n)
        self.smoothed = [Float](repeating: 0, count: Self.bandCount)
        self.bands = [Float](repeating: 0, count: Self.bandCount)
    }

    func reset() {
        for index in 0..<ring.count { ring[index] = 0 }
        ringIndex = 0
        written = 0
        framesSinceAnalysis = 0
        for index in 0..<smoothed.count { smoothed[index] = 0 }
        bands = [Float](repeating: 0, count: Self.bandCount)
    }

    /// 喂一个单声道样本（各声道平均）。返回 true 表示刚产出一帧新的 32 段结果。
    func push(_ sample: Float) -> Bool {
        ring[ringIndex] = sample
        ringIndex += 1
        if ringIndex >= Self.fftSize { ringIndex = 0 }
        if written < Self.fftSize { written += 1 }
        framesSinceAnalysis += 1
        if framesSinceAnalysis >= hopFrames {
            framesSinceAnalysis = 0
            if written >= Self.fftSize {
                analyse()
                return true
            }
        }
        return false
    }

    private func analyse() {
        let n = Self.fftSize
        var cursor = ringIndex
        for index in 0..<n {
            re[index] = ring[cursor] * window[index]
            im[index] = 0
            cursor += 1
            if cursor >= n { cursor = 0 }
        }
        fft()
        for band in 0..<Self.bandCount {
            var peak: Float = 0
            let start = bandStart[band]
            let end = bandEnd[band]
            if start < end {
                for bin in start..<end {
                    let magnitude = re[bin] * re[bin] + im[bin] * im[bin]
                    if magnitude > peak { peak = magnitude }
                }
            }
            let amplitude = sqrtf(peak) / Float(n / 4)
            let db = 20 * log10f(max(amplitude, 1e-7))
            let normalized = min(max((db - Self.floorDb) / -Self.floorDb, 0), 1)
            let previous = smoothed[band]
            smoothed[band] = normalized > previous
                ? previous + (normalized - previous) * 0.6
                : previous + (normalized - previous) * 0.18
        }
        bands = smoothed
    }

    /// 原地 radix-2 复数 FFT（与 Android 的迭代实现逐行对应）。
    private func fft() {
        let n = Self.fftSize
        for index in 0..<n {
            let target = reverse[index]
            if target > index {
                re.swapAt(index, target)
                im.swapAt(index, target)
            }
        }
        var size = 2
        while size <= n {
            let half = size / 2
            let step = n / size
            var start = 0
            while start < n {
                var k = 0
                for index in start..<(start + half) {
                    let cosValue = cosTable[k]
                    let sinValue = sinTable[k]
                    let evenRe = re[index]
                    let evenIm = im[index]
                    let oddRe = re[index + half]
                    let oddIm = im[index + half]
                    let twiddleRe = oddRe * cosValue - oddIm * sinValue
                    let twiddleIm = oddRe * sinValue + oddIm * cosValue
                    re[index] = evenRe + twiddleRe
                    im[index] = evenIm + twiddleIm
                    re[index + half] = evenRe - twiddleRe
                    im[index + half] = evenIm - twiddleIm
                    k += step
                }
                start += size
            }
            size *= 2
        }
    }
}

// MARK: - 实时处理器（只在音频线程持有与访问）

private final class FoliaRealtimeProcessor {
    private let sampleRate: Float
    private let formatChannels: Int
    private let isFloat32: Bool
    private let isInterleaved: Bool
    private let dsp: FoliaAudioDSP

    private var snapshot = FoliaAudioSnapshot()
    private var hasSnapshot = false

    private var front = [FoliaBiquad](repeating: FoliaBiquad(), count: FoliaEqualizerConfig.bandCount)
    private var highpass = FoliaBiquad()
    private var lowpass = FoliaBiquad()
    private var post = [FoliaBiquad](repeating: FoliaBiquad(), count: FoliaEqualizerConfig.bandCount)
    private var frontGain: Float = 1
    private var postGain: Float = 1

    private var analyzer: FoliaSpectrumAnalyzer
    private var spectrumGeneration = -1
    private var spectrumOn = false

    init?(format: AudioStreamBasicDescription, dsp: FoliaAudioDSP) {
        guard format.mSampleRate > 0, format.mChannelsPerFrame > 0 else { return nil }
        self.sampleRate = Float(format.mSampleRate)
        self.formatChannels = Int(format.mChannelsPerFrame)
        self.isFloat32 = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && format.mBitsPerChannel == 32
        self.isInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        self.dsp = dsp
        self.analyzer = FoliaSpectrumAnalyzer(sampleRate: Float(format.mSampleRate))
        dsp.noteFormat(sampleRate: Float(format.mSampleRate), channels: Int(format.mChannelsPerFrame))
        applyConfig(FoliaEqualizerConfig(), force: true)
    }

    /// 每次音频块之前调用：只在设置真的变了（seq / flushGeneration）时重算。
    func apply(snapshot next: FoliaAudioSnapshot) {
        let first = !hasSnapshot
        let configChanged = first || next.config != snapshot.config
        let flushChanged = first || next.flushGeneration != snapshot.flushGeneration
        let spectrumChanged = next.spectrumGeneration != spectrumGeneration
        if flushChanged {
            for index in 0..<front.count { front[index].reset() }
            highpass.reset()
            lowpass.reset()
            for index in 0..<post.count { post[index].reset() }
            analyzer.reset()
        }
        if configChanged {
            applyConfig(next.config, force: first)
        }
        if spectrumChanged {
            analyzer.reset()
            spectrumGeneration = next.spectrumGeneration
        }
        spectrumOn = next.spectrumEnabled
        snapshot = next
        hasSnapshot = true
    }

    /// seek / 流边界：清掉滤波器与 FFT 的历史，避免新位置的头几毫秒带着旧尾巴。
    func requestFlush() {
        for index in 0..<front.count { front[index].reset() }
        highpass.reset()
        lowpass.reset()
        for index in 0..<post.count { post[index].reset() }
        analyzer.reset()
    }

    private func applyConfig(_ config: FoliaEqualizerConfig, force: Bool) {
        frontGain = powf(10, config.globalGainDb / 20)
        postGain = powf(10, config.postGlobalGainDb / 20)
        let qUsed = (config.mode == 1 ? min(max(config.q, FoliaEqualizerConfig.minQ), FoliaEqualizerConfig.maxQ) : FoliaEqualizerConfig.bandQ)
        for index in 0..<FoliaEqualizerConfig.bandCount {
            let gain = config.enabled ? config.gains[index] : 0
            let frequency = FoliaEqualizerConfig.bandFrequencies[index]
            if config.mode == 1 {
                front[index].setPeaking(sampleRate: sampleRate, frequency: frequency, q: qUsed, gainDb: gain)
            } else if index == 0 {
                front[index].setLowShelf(sampleRate: sampleRate, frequency: frequency, gainDb: gain)
            } else if index == FoliaEqualizerConfig.bandCount - 1 {
                front[index].setHighShelf(sampleRate: sampleRate, frequency: frequency, gainDb: gain)
            } else {
                front[index].setPeaking(sampleRate: sampleRate, frequency: frequency, q: FoliaEqualizerConfig.bandQ, gainDb: gain)
            }
        }
        if config.enabled {
            highpass.setHighPass(sampleRate: sampleRate, frequency: config.highpassHz, q: 0.7071)
            lowpass.setLowPass(sampleRate: sampleRate, frequency: config.lowpassHz, q: 0.7071)
        } else {
            highpass.bypass()
            lowpass.bypass()
        }
        let postQ = (config.postMode == 1 ? min(max(config.postQ, FoliaEqualizerConfig.minQ), FoliaEqualizerConfig.maxQ) : FoliaEqualizerConfig.bandQ)
        for index in 0..<FoliaEqualizerConfig.bandCount {
            let gain = (config.enabled && config.postEnabled) ? config.postGains[index] : 0
            let frequency = FoliaEqualizerConfig.bandFrequencies[index]
            if config.postMode == 1 {
                post[index].setPeaking(sampleRate: sampleRate, frequency: frequency, q: postQ, gainDb: gain)
            } else if index == 0 {
                post[index].setLowShelf(sampleRate: sampleRate, frequency: frequency, gainDb: gain)
            } else if index == FoliaEqualizerConfig.bandCount - 1 {
                post[index].setHighShelf(sampleRate: sampleRate, frequency: frequency, gainDb: gain)
            } else {
                post[index].setPeaking(sampleRate: sampleRate, frequency: frequency, q: FoliaEqualizerConfig.bandQ, gainDb: gain)
            }
        }
    }

    private func processSample(_ input: Float, channel: Int) -> Float {
        guard snapshot.config.enabled else { return input }
        var sample = input
        for index in 0..<front.count {
            sample = front[index].process(sample, channel)
        }
        if abs(frontGain - 1) > 0.0001 { sample *= frontGain }
        sample = highpass.process(sample, channel)
        sample = lowpass.process(sample, channel)
        if snapshot.config.postEnabled {
            for index in 0..<post.count {
                sample = post[index].process(sample, channel)
            }
            if abs(postGain - 1) > 0.0001 { sample *= postGain }
        }
        return sample
    }

    /// 原地处理 tap 取到的 PCM；返回实际处理的帧数。
    func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard frames > 0, isFloat32 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        let eqEnabled = snapshot.config.enabled
        for bufferIndex in 0..<buffers.count {
            let buffer = buffers[bufferIndex]
            guard let raw = buffer.mData else { continue }
            let ptr = raw.assumingMemoryBound(to: Float.self)
            let channels = max(1, Int(buffer.mNumberChannels))
            if isInterleaved {
                let stride = channels
                for frame in 0..<frames {
                    let base = frame * stride
                    for channel in 0..<channels {
                        let index = base + channel
                        ptr[index] = eqEnabled ? processSample(ptr[index], channel: channel) : ptr[index]
                    }
                }
            } else {
                // 非交错：一个 buffer 就是一个声道，各声道要各自保留滤波状态。
                let channel = bufferIndex
                for frame in 0..<frames {
                    ptr[frame] = eqEnabled ? processSample(ptr[frame], channel: channel) : ptr[frame]
                }
            }
        }
        guard spectrumOn else { return }
        // 频谱取处理后的信号（单声道平均），与 Android 的「后置链路之后」一致。
        if isInterleaved, let first = buffers.first, let raw = first.mData {
            let ptr = raw.assumingMemoryBound(to: Float.self)
            let channels = max(1, Int(first.mNumberChannels))
            var produced = false
            for frame in 0..<frames {
                var sum: Float = 0
                let base = frame * channels
                for channel in 0..<channels { sum += ptr[base + channel] }
                if analyzer.push(sum / Float(channels)) { produced = true }
            }
            if produced { dsp.publishSpectrum(analyzer.bands) }
        } else {
            var produced = false
            for frame in 0..<frames {
                var sum: Float = 0
                var counted = 0
                for buffer in buffers {
                    guard let raw = buffer.mData else { continue }
                    let ptr = raw.assumingMemoryBound(to: Float.self)
                    let channels = max(1, Int(buffer.mNumberChannels))
                    for channel in 0..<channels {
                        sum += ptr[frame * channels + channel]
                        counted += 1
                    }
                }
                if counted > 0 && analyzer.push(sum / Float(counted)) { produced = true }
            }
            if produced { dsp.publishSpectrum(analyzer.bands) }
        }
    }
}

// MARK: - 共享 DSP 状态（桥线程写设置 / 取频谱，音频线程读快照 / 写频谱）

final class FoliaAudioDSP {
    static let shared = FoliaAudioDSP()

    private let lock = NSLock()
    private var config = FoliaEqualizerConfig()
    private var rawState: [String: Any] = FoliaAudioDSP.neutralState()
    private var seq = 0
    private var spectrumOn = false
    private var spectrumBands = [Float](repeating: 0, count: 32)
    private var flushGeneration = 0
    private var spectrumGeneration = 0
    private var tapSampleRate = 0
    private var tapChannels = 0

    private init() {}

    /// 给 `getEqualizerState()` 的中性形状：与 TS NativeEqualizerState 一致，全部关闭。
    static func neutralState() -> [String: Any] {
        let band: [String: Any] = [
            "enabled": false, "thresholdDb": -18.0, "ratio": 3.0, "attackMs": 10.0,
            "releaseMs": 200.0, "makeupDb": 0.0, "kneeDb": 6.0, "mix": 1.0
        ]
        let zero = [Double](repeating: 0, count: 10)
        let eqNeutral: [String: Any] = ["mode": "geq", "q": 1.0, "globalGainDb": 0.0]
        let effectsNeutral: [String: Any] = ["highpass": 20.0, "lowpass": 20000.0]
        let reverbNeutral: [String: Any] = [
            "enabled": false, "preset": 0, "rt60": 1.8, "roomLevelDb": -12.0,
            "damping": 0.5, "preDelayMs": 0.0, "mix": 0.0, "tailOnPause": false
        ]
        let compressorNeutral: [String: Any] = [
            "enabled": false, "bandCount": 4, "profile": 0,
            "crossovers": [250.0, 2000.0, 8000.0],
            "bands": [band, band, band, band]
        ]
        let postNeutral: [String: Any] = ["enabled": false, "gains": zero, "mode": "geq", "q": 1.0, "globalGainDb": 0.0]
        let stereoNeutral: [String: Any] = ["enabled": false, "width": 1.0, "bassMonoHz": 0.0, "crossfeed": 0.0, "rotation": 0.0]
        let saturationNeutral: [String: Any] = ["enabled": false, "mode": "tape", "driveDb": 0.0, "mix": 0.0, "outputDb": 0.0]
        let limiterNeutral: [String: Any] = ["ceilingDb": 0.0, "releaseMs": 100.0]
        return [
            "version": 2,
            "enabled": false,
            "gains": zero,
            "eq": eqNeutral,
            "effects": effectsNeutral,
            "reverb": reverbNeutral,
            "compressor": compressorNeutral,
            "postEq": postNeutral,
            "stereo": stereoNeutral,
            "saturation": saturationNeutral,
            "limiter": limiterNeutral,
            "glideMs": 15.0
        ]
    }

    /// 收下一份 NativeEqualizerSettings。返回 Android 同形状的 `{applied, active, seq}`。
    func applySettings(_ raw: [String: Any]) -> [String: Any] {
        let parsed = FoliaEqualizerConfig.parse(raw)
        lock.lock()
        config = parsed
        // 原样保留 Web 传来的其余块，诊断时能看到「发下来了什么」；只把本实现会执行的
        // 那几项按夹紧后的值回写，和 Android getEqualizerState 的语义一致。
        var echo = FoliaAudioDSP.neutralState()
        for (key, value) in raw { echo[key] = value }
        echo["enabled"] = parsed.enabled
        echo["gains"] = parsed.gains.map { Double($0) }
        let eqEcho: [String: Any] = [
            "mode": parsed.mode == 1 ? "peq" : "geq",
            "q": Double(parsed.q),
            "globalGainDb": Double(parsed.globalGainDb)
        ]
        let effectsEcho: [String: Any] = ["highpass": Double(parsed.highpassHz), "lowpass": Double(parsed.lowpassHz)]
        let postEcho: [String: Any] = [
            "enabled": parsed.postEnabled,
            "gains": parsed.postGains.map { Double($0) },
            "mode": parsed.postMode == 1 ? "peq" : "geq",
            "q": Double(parsed.postQ),
            "globalGainDb": Double(parsed.postGlobalGainDb)
        ]
        echo["eq"] = eqEcho
        echo["effects"] = effectsEcho
        echo["postEq"] = postEcho
        rawState = echo
        seq += 1
        let appliedSeq = seq
        lock.unlock()
        return ["applied": true, "active": parsed.enabled, "seq": appliedSeq]
    }

    func snapshotState() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var state = rawState
        state["seq"] = seq
        return state
    }

    func setSpectrumEnabled(_ enabled: Bool) {
        lock.lock()
        spectrumOn = enabled
        spectrumGeneration += 1
        if !enabled { spectrumBands = [Float](repeating: 0, count: 32) }
        lock.unlock()
    }

    func spectrumSnapshot() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return spectrumBands
    }

    func publishSpectrum(_ bands: [Float]) {
        lock.lock()
        if spectrumOn { spectrumBands = bands }
        lock.unlock()
    }

    func requestFlush() {
        lock.lock()
        flushGeneration += 1
        spectrumBands = [Float](repeating: 0, count: 32)
        lock.unlock()
    }

    func noteFormat(sampleRate: Float, channels: Int) {
        lock.lock()
        tapSampleRate = Int(sampleRate)
        tapChannels = channels
        lock.unlock()
    }

    func tapFormat() -> (sampleRate: Int, channels: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (tapSampleRate, tapChannels)
    }

    func stateFlags() -> (equalizer: Bool, spectrum: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (config.enabled, spectrumOn)
    }

    func currentSnapshot() -> FoliaAudioSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return FoliaAudioSnapshot(
            config: config,
            spectrumEnabled: spectrumOn,
            flushGeneration: flushGeneration,
            spectrumGeneration: spectrumGeneration
        )
    }

    /// 创建一个挂到 AVMutableAudioMixInputParameters 上的处理 tap。失败返回 nil（fail-open）。
    func makeTap() -> MTAudioProcessingTap? {
        let state = FoliaTapState(dsp: self)
        let clientInfo = Unmanaged.passRetained(state).toOpaque()
        let initCallback: MTAudioProcessingTapInitCallback = { _, info, storageOut in
            storageOut.pointee = info
        }
        let finalizeCallback: MTAudioProcessingTapFinalizeCallback = { tap in
            let storage = MTAudioProcessingTapGetStorage(tap)
            Unmanaged<FoliaTapState>.fromOpaque(storage).release()
        }
        let prepareCallback: MTAudioProcessingTapPrepareCallback = { tap, _, format in
            let storage = MTAudioProcessingTapGetStorage(tap)
            let state = Unmanaged<FoliaTapState>.fromOpaque(storage).takeUnretainedValue()
            state.processor = FoliaRealtimeProcessor(format: format.pointee, dsp: state.dsp)
            state.dsp.requestFlushForNewTrack()
        }
        let unprepareCallback: MTAudioProcessingTapUnprepareCallback = { tap in
            let storage = MTAudioProcessingTapGetStorage(tap)
            let state = Unmanaged<FoliaTapState>.fromOpaque(storage).takeUnretainedValue()
            state.processor = nil
        }
        let processCallback: MTAudioProcessingTapProcessCallback = { tap, numberFrames, _, bufferList, numberFramesOut, flagsOut in
            let storage = MTAudioProcessingTapGetStorage(tap)
            let state = Unmanaged<FoliaTapState>.fromOpaque(storage).takeUnretainedValue()
            let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferList, flagsOut, nil, numberFramesOut)
            guard status == noErr, let processor = state.processor, numberFramesOut.pointee > 0 else { return }
            let flags = flagsOut.pointee
            if (flags & kMTAudioProcessingTapFlag_StartOfStream) != 0
                || (flags & kMTAudioProcessingTapFlag_EndOfStream) != 0 {
                processor.requestFlush()
            }
            processor.apply(snapshot: state.dsp.currentSnapshot())
            processor.process(bufferList: bufferList, frames: Int(numberFramesOut.pointee))
        }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: clientInfo,
            init: initCallback,
            finalize: finalizeCallback,
            prepare: prepareCallback,
            unprepare: unprepareCallback,
            process: processCallback
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap)
        if status != noErr || tap == nil {
            // 创建失败时 finalize 不会跑：自己把 passRetained 的那份放掉。
            Unmanaged<FoliaTapState>.fromOpaque(clientInfo).release()
            return nil
        }
        return tap
    }

    /// 新 tap prepare 时清掉上一首留下的滤波器状态（音频线程看到 flushGeneration 变化后重置）。
    func requestFlushForNewTrack() {
        requestFlush()
    }
}

/// tap 的 storage：持有共享 DSP 与只属于音频线程的处理器。
private final class FoliaTapState {
    let dsp: FoliaAudioDSP
    var processor: FoliaRealtimeProcessor?

    init(dsp: FoliaAudioDSP) {
        self.dsp = dsp
    }
}

// MARK: - 挂到 AVPlayerItem 上

enum FoliaAudioTapBridge {
    /// 给新的 AVPlayerItem 装 EQ / 频谱 tap。异步等 asset 的音频轨加载出来再写 audioMix；
    /// item 已经换掉（teardown 后 isCurrent() 为 false）就放弃。
    /// 返回 tap 本身，调用方持有它直到换源，避免 audioMix 被释放前 tap 先没（保险）。
    static func install(on item: AVPlayerItem, asset: AVAsset, isCurrent: @escaping () -> Bool) -> MTAudioProcessingTap? {
        guard let tap = FoliaAudioDSP.shared.makeTap() else { return nil }
        asset.loadTracks(withMediaType: .audio) { tracks, _ in
            DispatchQueue.main.async {
                guard isCurrent(), let track = tracks?.first else { return }
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.audioTapProcessor = tap
                let mix = AVMutableAudioMix()
                mix.inputParameters = [parameters]
                // AVPlayerItem 只在还没开始出声前接受 audioMix；这里和 prepare 同在主线程，
                // 通常早于 readyToPlay。晚到也只是这一首没有 EQ，不影响播放。
                item.audioMix = mix
            }
        }
        return tap
    }
}
