import Foundation
import CryptoKit
import FoliaOnnxBridge

// 当前文件：iOS 本地 Automix 推理服务（FoliaOnnxBridge 会话、串行队列、SCNet 预拆到缓存 WAV）。
// 算法在 C++ bridge 中；这里负责会话生命周期、取消世代、输入输出转换和与播放器的衔接。

enum FoliaAutomixError: LocalizedError {
    case inferenceDisabled
    case runtime(String)
    case invalidInput(String)

    var errorDescription: String? {
        switch self {
        case .inferenceDisabled: return "automix-inference-disabled"
        case .runtime(let message): return message
        case .invalidInput(let message): return message
        }
    }
}

private final class FoliaInferenceCallbacks {
    let isCancelled: () -> Bool
    let onProgress: ((Int32, Double) -> Void)?
    let onBeatChunk: (([FoliaBeatPoint], Double) -> Void)?

    init(
        isCancelled: @escaping () -> Bool,
        onProgress: ((Int32, Double) -> Void)? = nil,
        onBeatChunk: (([FoliaBeatPoint], Double) -> Void)? = nil
    ) {
        self.isCancelled = isCancelled
        self.onProgress = onProgress
        self.onBeatChunk = onBeatChunk
    }
}

private func foliaCancelTrampoline(_ context: UnsafeMutableRawPointer?) -> Int32 {
    guard let context = context else { return 0 }
    let callbacks = Unmanaged<FoliaInferenceCallbacks>.fromOpaque(context).takeUnretainedValue()
    return callbacks.isCancelled() ? 1 : 0
}

private func foliaProgressTrampoline(_ context: UnsafeMutableRawPointer?, _ stage: Int32, _ fraction: Double) {
    guard let context = context else { return }
    let callbacks = Unmanaged<FoliaInferenceCallbacks>.fromOpaque(context).takeUnretainedValue()
    callbacks.onProgress?(stage, fraction)
}

private func foliaBeatChunkTrampoline(
    _ context: UnsafeMutableRawPointer?,
    _ beats: UnsafePointer<FoliaBeatPoint>?,
    _ count: Int,
    _ until: Double
) {
    guard let context = context else { return }
    let callbacks = Unmanaged<FoliaInferenceCallbacks>.fromOpaque(context).takeUnretainedValue()
    let points: [FoliaBeatPoint]
    if let beats = beats, count > 0 {
        points = Array(UnsafeBufferPointer(start: beats, count: count))
    } else {
        points = []
    }
    callbacks.onBeatChunk?(points, until)
}

/// 与 Android ScnetRunner.STEMS 同序。
let foliaAutomixStemNames = ["drums", "bass", "other", "vocals"]
let foliaAutomixScnetSegment = 485100
let foliaAutomixScnetRate = 44100

final class FoliaAutomixService {
    static let shared = FoliaAutomixService()

    private let workerQueue = DispatchQueue(label: "top.izuna.foliamajor.automix", qos: .userInitiated)
    private let stateLock = NSLock()
    private var inferenceEnabled = true
    private var generation = 0
    private var prebuildGeneration = 0
    private var prebuildKeys = Set<String>()

    // 只允许在 workerQueue 上读写。
    private var beatSession: OpaquePointer?
    private var scnetSession: OpaquePointer?

    private init() {}

    func enqueueWork(_ work: @escaping () -> Void) {
        workerQueue.async(execute: work)
    }

    // MARK: - 总闸与取消世代

    func setInferenceEnabled(_ enabled: Bool) -> Bool {
        stateLock.lock()
        inferenceEnabled = enabled
        if !enabled {
            generation += 1
            prebuildGeneration += 1
            prebuildKeys.removeAll()
        }
        stateLock.unlock()
        if !enabled {
            workerQueue.async { [weak self] in self?.releaseSessionsOnWorker() }
        }
        return enabled
    }

    func isInferenceEnabled() -> Bool {
        stateLock.lock()
        let value = inferenceEnabled
        stateLock.unlock()
        return value
    }

    func currentGeneration() -> Int {
        stateLock.lock()
        let value = generation
        stateLock.unlock()
        return value
    }

    func isCancelled(_ token: Int) -> Bool {
        stateLock.lock()
        let cancelled = token != generation
        stateLock.unlock()
        return cancelled
    }

    func cancelAutomix() {
        stateLock.lock()
        generation += 1
        stateLock.unlock()
    }

    func releaseSessions() {
        stateLock.lock()
        generation += 1
        prebuildGeneration += 1
        prebuildKeys.removeAll()
        stateLock.unlock()
        workerQueue.async { [weak self] in self?.releaseSessionsOnWorker() }
    }

    private func releaseSessionsOnWorker() {
        if let session = beatSession {
            folia_ort_release_session(session)
            beatSession = nil
        }
        if let session = scnetSession {
            folia_ort_release_session(session)
            scnetSession = nil
        }
    }

    // MARK: - 会话

    private func ensureBeatSession() throws -> OpaquePointer {
        guard isInferenceEnabled() else { throw FoliaAutomixError.inferenceDisabled }
        if let session = beatSession { return session }
        let url = try FoliaAutomixModelStore.verifiedExistingFile(for: "beat_this")
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let threads: Int32 = cores >= 4 ? 2 : 1
        let session = try createSession(
            path: url.path,
            kind: 0,
            threads: threads,
            optimizeAll: true,
            disableMemPattern: false,
            disableCpuArena: false
        )
        beatSession = session
        return session
    }

    private func ensureScnetSession() throws -> OpaquePointer {
        guard isInferenceEnabled() else { throw FoliaAutomixError.inferenceDisabled }
        if let session = scnetSession { return session }
        let url = try FoliaAutomixModelStore.verifiedExistingFile(for: "scnet")
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let threads = Int32(min(6, max(2, cores)))
        let session = try createSession(
            path: url.path,
            kind: 1,
            threads: threads,
            optimizeAll: false,
            disableMemPattern: true,
            disableCpuArena: true
        )
        scnetSession = session
        return session
    }

    private func createSession(
        path: String,
        kind: Int32,
        threads: Int32,
        optimizeAll: Bool,
        disableMemPattern: Bool,
        disableCpuArena: Bool
    ) throws -> OpaquePointer {
        var session: OpaquePointer?
        var error: UnsafeMutablePointer<CChar>?
        let status = path.withCString { cPath in
            folia_ort_create_session(
                cPath,
                kind,
                threads,
                optimizeAll ? 1 : 0,
                disableMemPattern ? 1 : 0,
                disableCpuArena ? 1 : 0,
                &session,
                &error
            )
        }
        if status != 0 || session == nil {
            let message = error.map { String(cString: $0) } ?? "ONNX Runtime 创建会话失败"
            if let error = error { folia_ort_free_error(error) }
            throw FoliaAutomixError.runtime(message)
        }
        return session!
    }

    private func runtimeMessage(_ error: UnsafeMutablePointer<CChar>?, fallback: String) -> String {
        let message = error.map { String(cString: $0) } ?? fallback
        if let error = error { folia_ort_free_error(error) }
        return message
    }

    // MARK: - beat_this

    func runBeat(
        mono: [Float],
        token: Int,
        onProgress: ((Int32, Double) -> Void)? = nil,
        onBeatChunk: (([[String: Any]], Double) -> Void)? = nil
    ) throws -> [String: Any] {
        let session = try ensureBeatSession()
        var chunkForwarder: (([FoliaBeatPoint], Double) -> Void)?
        if let handler = onBeatChunk {
            chunkForwarder = { points, until in
                handler(FoliaAutomixService.beatPayload(points), until)
            }
        }
        let callbackBox = FoliaInferenceCallbacks(
            isCancelled: { [weak self] in self?.isCancelled(token) ?? true },
            onProgress: onProgress,
            onBeatChunk: chunkForwarder
        )
        var result: OpaquePointer?
        var error: UnsafeMutablePointer<CChar>?
        let rawContext = Unmanaged.passUnretained(callbackBox).toOpaque()
        let status: Int32 = mono.withUnsafeBufferPointer { buffer in
            withExtendedLifetime(callbackBox) {
                folia_beat_analyze(
                    session,
                    buffer.baseAddress,
                    buffer.count,
                    foliaCancelTrampoline,
                    foliaProgressTrampoline,
                    foliaBeatChunkTrampoline,
                    rawContext,
                    &result,
                    &error
                )
            }
        }
        if status != 0 || result == nil {
            throw FoliaAutomixError.runtime(runtimeMessage(error, fallback: "节拍分析失败"))
        }
        guard let result = result else { throw FoliaAutomixError.runtime("节拍分析没有返回结果") }
        defer { folia_beat_result_free(result) }

        let frameCount = folia_beat_result_frames(result)
        let beatCount = folia_beat_result_count(result)
        let points: [FoliaBeatPoint]
        if let rawBeats = folia_beat_result_beats(result), beatCount > 0 {
            points = Array(UnsafeBufferPointer(start: rawBeats, count: beatCount))
        } else {
            points = []
        }
        return [
            "beats": FoliaAutomixService.beatPayload(points),
            "fps": folia_beat_result_fps(result),
            "frames": frameCount,
            "cancelled": folia_beat_result_cancelled(result) != 0,
        ]
    }

    static func beatPayload(_ points: [FoliaBeatPoint]) -> [[String: Any]] {
        points.map { point in
            [
                "time": point.time,
                "downbeat": point.downbeat != 0,
                "confidence": Double(point.confidence),
            ]
        }
    }

    // MARK: - SCNet

    func runStems(
        left: [Float],
        right: [Float],
        fromSample: Int,
        toSample: Int,
        wanted: [Int],
        token: Int,
        onProgress: ((Double) -> Void)? = nil,
        onModelProgress: ((Int) -> Void)? = nil
    ) throws -> [String: Any] {
        guard left.count == right.count, !left.isEmpty else {
            throw FoliaAutomixError.invalidInput("左右声道长度必须一致且非空")
        }
        let uniqueWanted = Array(Set(wanted.filter { $0 >= 0 && $0 < 4 })).sorted()
        guard !uniqueWanted.isEmpty else { throw FoliaAutomixError.invalidInput("没有要分离的轨") }
        let from = min(max(0, fromSample), left.count)
        let to = min(max(from, toSample), left.count)
        guard to > from else { throw FoliaAutomixError.invalidInput("音频是空的") }

        let session = try ensureScnetSession()
        let callbackBox = FoliaInferenceCallbacks(
            isCancelled: { [weak self] in self?.isCancelled(token) ?? true },
            onProgress: { _, fraction in
                onProgress?(fraction)
                onModelProgress?(max(0, min(100, Int((fraction * 100.0).rounded()))))
            }
        )
        let mask = uniqueWanted.reduce(UInt32(0)) { $0 | (UInt32(1) << UInt32($1)) }
        var result: OpaquePointer?
        var error: UnsafeMutablePointer<CChar>?
        let rawContext = Unmanaged.passUnretained(callbackBox).toOpaque()
        let status: Int32 = left.withUnsafeBufferPointer { leftBuffer in
            right.withUnsafeBufferPointer { rightBuffer in
                withExtendedLifetime(callbackBox) {
                    folia_scnet_separate(
                        session,
                        leftBuffer.baseAddress,
                        rightBuffer.baseAddress,
                        leftBuffer.count,
                        from,
                        to,
                        mask,
                        foliaCancelTrampoline,
                        foliaProgressTrampoline,
                        rawContext,
                        &result,
                        &error
                    )
                }
            }
        }
        if status != 0 || result == nil {
            throw FoliaAutomixError.runtime(runtimeMessage(error, fallback: "四轨分离失败"))
        }
        guard let result = result else { throw FoliaAutomixError.runtime("四轨分离没有返回结果") }
        defer { folia_stem_result_free(result) }

        let length = folia_stem_result_length(result)
        var stems: [String: [String: String]] = [:]
        for index in uniqueWanted {
            let name = foliaAutomixStemNames[index]
            guard let leftPointer = folia_stem_result_left(result, Int32(index)),
                  let rightPointer = folia_stem_result_right(result, Int32(index)) else {
                throw FoliaAutomixError.runtime("SCNet 没有返回 \(name) 轨")
            }
            stems[name] = [
                "left": foliaEncodeFloats(leftPointer, count: length),
                "right": foliaEncodeFloats(rightPointer, count: length),
            ]
        }
        return [
            "stems": stems,
            "samples": length,
            "sampleRate": foliaAutomixScnetRate,
            "fromSample": from,
            "cancelled": folia_stem_result_cancelled(result) != 0,
        ]
    }

    /// 预拆一个 11 秒以内的窗口，只取 vocals；返回拷贝后的左右声道。
    private func runVocalsWindow(
        left: [Float],
        right: [Float],
        from: Int,
        to: Int,
        token: Int
    ) throws -> (left: [Float], right: [Float], cancelled: Bool) {
        let session = try ensureScnetSession()
        let callbackBox = FoliaInferenceCallbacks(
            isCancelled: { [weak self] in self?.isCancelled(token) ?? true }
        )
        var result: OpaquePointer?
        var error: UnsafeMutablePointer<CChar>?
        let rawContext = Unmanaged.passUnretained(callbackBox).toOpaque()
        let mask = UInt32(1) << UInt32(3)
        let status: Int32 = left.withUnsafeBufferPointer { leftBuffer in
            right.withUnsafeBufferPointer { rightBuffer in
                withExtendedLifetime(callbackBox) {
                    folia_scnet_separate(
                        session,
                        leftBuffer.baseAddress,
                        rightBuffer.baseAddress,
                        leftBuffer.count,
                        from,
                        to,
                        mask,
                        foliaCancelTrampoline,
                        foliaProgressTrampoline,
                        rawContext,
                        &result,
                        &error
                    )
                }
            }
        }
        if status != 0 || result == nil {
            throw FoliaAutomixError.runtime(runtimeMessage(error, fallback: "SCNet 预拆失败"))
        }
        guard let result = result else { throw FoliaAutomixError.runtime("SCNet 预拆没有返回结果") }
        defer { folia_stem_result_free(result) }
        let cancelled = folia_stem_result_cancelled(result) != 0
        let length = folia_stem_result_length(result)
        guard let rawLeft = folia_stem_result_left(result, 3),
              let rawRight = folia_stem_result_right(result, 3) else {
            throw FoliaAutomixError.runtime("SCNet 没有返回 vocals 轨")
        }
        return (
            Array(UnsafeBufferPointer(start: rawLeft, count: length)),
            Array(UnsafeBufferPointer(start: rawRight, count: length)),
            cancelled
        )
    }

    // MARK: - 预拆整曲 -> 缓存 WAV -> 注册给播放器

    /// 播放器插件（主线程）调用：为某首歌离线生成 vocals.wav 与 instrumental.wav。
    func requestPrebuild(url: String, songKey: String, durationMs: Double?) {
        guard !url.isEmpty, !songKey.isEmpty else { return }
        stateLock.lock()
        if prebuildKeys.contains(songKey) {
            stateLock.unlock()
            return
        }
        prebuildKeys.removeAll()
        prebuildKeys.insert(songKey)
        prebuildGeneration += 1
        let token = prebuildGeneration
        let enabled = inferenceEnabled
        stateLock.unlock()

        if !enabled {
            finishPrebuildFailure(songKey: songKey, token: token, message: "automix-inference-disabled", cancelled: false)
            return
        }
        workerQueue.async { [weak self] in
            self?.performPrebuild(url: url, songKey: songKey, durationMs: durationMs, token: token)
        }
    }

    private func isPrebuildTokenValid(_ token: Int) -> Bool {
        stateLock.lock()
        let valid = token == prebuildGeneration
        stateLock.unlock()
        return valid
    }

    private func releasePrebuildKey(_ songKey: String, token: Int) {
        stateLock.lock()
        if token == prebuildGeneration { prebuildKeys.remove(songKey) }
        stateLock.unlock()
    }

    private func separationDirectory(for songKey: String) -> URL {
        let digest = SHA256.hash(data: Data(songKey.utf8))
        let key = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Separation", isDirectory: true)
            .appendingPathComponent(key, isDirectory: true)
    }

    private func notifyStatus(songKey: String, state: String, percent: Int) {
        DispatchQueue.main.async {
            FoliaNativePlayerPlugin.shared?.updateSeparationState(
                songKey: songKey, state: state, percent: Double(percent)
            )
        }
    }

    private func finishPrebuildFailure(songKey: String, token: Int, message: String, cancelled: Bool) {
        releasePrebuildKey(songKey, token: token)
        NSLog("[FoliaAutomixModels] prebuild %@ %@: %@", songKey,
              cancelled ? "cancelled" : "failed", message)
        DispatchQueue.main.async {
            FoliaNativePlayerPlugin.shared?.separationDidFail(
                songKey: songKey, message: message, cancelled: cancelled
            )
        }
    }

    private func performPrebuild(url: String, songKey: String, durationMs: Double?, token: Int) {
        if !isPrebuildTokenValid(token) { return }
        let directory = separationDirectory(for: songKey)
        let vocalFinal = directory.appendingPathComponent("vocals.wav")
        let instrumentalFinal = directory.appendingPathComponent("instrumental.wav")
        let vocalTemp = directory.appendingPathComponent("vocals.wav.part")
        let instrumentalTemp = directory.appendingPathComponent("instrumental.wav.part")
        let fm = FileManager.default

        if fm.fileExists(atPath: vocalFinal.path), fm.fileExists(atPath: instrumentalFinal.path) {
            let instSize = FoliaAutomixModelStore.size(of: instrumentalFinal)
            let vocalSize = FoliaAutomixModelStore.size(of: vocalFinal)
            if instSize > 44, vocalSize > 44 {
                let frames = (instSize - 44) / 4
                let ms = durationMs ?? (Double(frames) / Double(foliaAutomixScnetRate) * 1000.0)
                releasePrebuildKey(songKey, token: token)
                DispatchQueue.main.async {
                    FoliaNativePlayerPlugin.shared?.separationDidFinish(
                        songKey: songKey,
                        vocalUrl: vocalFinal.absoluteString,
                        instrumentalUrl: instrumentalFinal.absoluteString,
                        durationMs: ms
                    )
                }
                return
            }
        }

        var vocalHandle: FileHandle?
        var instrumentalHandle: FileHandle?
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fm.removeItem(at: vocalTemp)
            try? fm.removeItem(at: instrumentalTemp)
            notifyStatus(songKey: songKey, state: "building", percent: 0)

            let decoded = try FoliaAutomixAudio.decode(
                url: url,
                targetRate: foliaAutomixScnetRate,
                stereo: true,
                maxSeconds: 30 * 60,
                progress: { [weak self] fraction in
                    let percent = min(3, max(1, 1 + Int(fraction * 2.0)))
                    self?.notifyStatus(songKey: songKey, state: "building", percent: percent)
                },
                isCancelled: { [weak self] in self?.isPrebuildTokenValid(token) == false }
            )
            guard let right = decoded.right, decoded.frames > 0 else {
                throw FoliaAutomixAudioError.emptyAudio
            }
            guard isPrebuildTokenValid(token) else { throw FoliaAutomixAudioError.cancelled }
            let totalFrames = decoded.frames
            guard totalFrames * 4 + 44 <= Int(UInt32.max) else {
                throw FoliaAutomixAudioError.decoder("音频太长，WAV 超出 4GB 限制")
            }

            guard fm.createFile(atPath: vocalTemp.path, contents: nil),
                  fm.createFile(atPath: instrumentalTemp.path, contents: nil) else {
                throw FoliaAutomixAudioError.decoder("无法创建缓存文件")
            }
            let vocal = try FileHandle(forWritingTo: vocalTemp)
            vocalHandle = vocal
            let instrumental = try FileHandle(forWritingTo: instrumentalTemp)
            instrumentalHandle = instrumental
            let header = FoliaAutomixWav.header(frames: totalFrames)
            try vocal.write(contentsOf: header)
            try instrumental.write(contentsOf: header)

            notifyStatus(songKey: songKey, state: "building", percent: 6)
            let totalWindows = (totalFrames + foliaAutomixScnetSegment - 1) / foliaAutomixScnetSegment
            let left = decoded.left
            var cursor = 0
            var windowsDone = 0
            while cursor < totalFrames {
                guard isPrebuildTokenValid(token) else { throw FoliaAutomixAudioError.cancelled }
                let end = min(totalFrames, cursor + foliaAutomixScnetSegment)
                let window = try runVocalsWindow(left: left, right: right, from: cursor, to: end, token: token)
                if window.cancelled || window.left.isEmpty {
                    throw FoliaAutomixAudioError.cancelled
                }
                let count = window.left.count
                let vocalData = window.left.withUnsafeBufferPointer { vocalLeft in
                    window.right.withUnsafeBufferPointer { vocalRight in
                        FoliaAutomixWav.vocalPCM16(
                            vocalLeft: vocalLeft.baseAddress!,
                            vocalRight: vocalRight.baseAddress!,
                            count: count
                        )
                    }
                }
                let instrumentalData = window.left.withUnsafeBufferPointer { vocalLeft in
                    window.right.withUnsafeBufferPointer { vocalRight in
                        left.withUnsafeBufferPointer { mixLeft in
                            right.withUnsafeBufferPointer { mixRight in
                                FoliaAutomixWav.instrumentalPCM16(
                                    mixLeft: mixLeft.baseAddress!.advanced(by: cursor),
                                    mixRight: mixRight.baseAddress!.advanced(by: cursor),
                                    vocalLeft: vocalLeft.baseAddress!,
                                    vocalRight: vocalRight.baseAddress!,
                                    count: count
                                )
                            }
                        }
                    }
                }
                try vocal.write(contentsOf: vocalData)
                try instrumental.write(contentsOf: instrumentalData)
                cursor += count
                windowsDone += 1
                let percent = min(99, 6 + windowsDone * 93 / max(1, totalWindows))
                notifyStatus(songKey: songKey, state: "building", percent: percent)
            }

            try vocal.close()
            vocalHandle = nil
            try instrumental.close()
            instrumentalHandle = nil
            try? fm.removeItem(at: vocalFinal)
            try? fm.removeItem(at: instrumentalFinal)
            try fm.moveItem(at: vocalTemp, to: vocalFinal)
            try fm.moveItem(at: instrumentalTemp, to: instrumentalFinal)
            releasePrebuildKey(songKey, token: token)
            let ms = durationMs ?? (Double(totalFrames) / Double(foliaAutomixScnetRate) * 1000.0)
            DispatchQueue.main.async {
                FoliaNativePlayerPlugin.shared?.separationDidFinish(
                    songKey: songKey,
                    vocalUrl: vocalFinal.absoluteString,
                    instrumentalUrl: instrumentalFinal.absoluteString,
                    durationMs: ms
                )
            }
        } catch {
            try? vocalHandle?.close()
            try? instrumentalHandle?.close()
            try? fm.removeItem(at: vocalTemp)
            try? fm.removeItem(at: instrumentalTemp)
            var cancelled = false
            if let audioError = error as? FoliaAutomixAudioError, case .cancelled = audioError {
                cancelled = true
            }
            finishPrebuildFailure(
                songKey: songKey, token: token, message: error.localizedDescription, cancelled: cancelled
            )
        }
    }
}
