import Foundation
import Capacitor

// 当前文件：iOS 本地大模型插件 FoliaAutomixModels（与 Android 同名同 JS 契约）。
// 提供模型状态、beat_this 节拍分析、SCNet 四轨分离；重计算全部在共享串行队列上。

@objc(FoliaAutomixModelsPlugin)
public class FoliaAutomixModelsPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "FoliaAutomixModelsPlugin"
    public let jsName = "FoliaAutomixModels"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "getStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "download", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "remove", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "verify", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setInferenceEnabled", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cancelAutomix", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "analyzeBeats", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "analyzeBeatsFromUrl", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "separateStems", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "separateStemsFromUrl", returnType: CAPPluginReturnPromise),
    ]

    private let service = FoliaAutomixService.shared

    private func resolveOnMain(_ call: CAPPluginCall, _ payload: [String: Any]) {
        DispatchQueue.main.async {
            call.resolve(payload)
        }
    }

    private func rejectOnMain(_ call: CAPPluginCall, _ message: String) {
        DispatchQueue.main.async {
            call.reject(message)
        }
    }

    private func notifyOnMain(_ eventName: String, _ payload: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            self?.notifyListeners(eventName, data: payload)
        }
    }

    // MARK: - 模型状态（与 Android FoliaAutomixModelsPlugin 对齐）

    @objc public func getStatus(_ call: CAPPluginCall) {
        resolveOnMain(call, FoliaAutomixModelStore.status())
    }

    @objc public func download(_ call: CAPPluginCall) {
        let name = call.getString("name") ?? ""
        guard !name.isEmpty else {
            rejectOnMain(call, "缺少 name")
            return
        }
        do {
            let url = try FoliaAutomixModelStore.verifiedExistingFile(for: name)
            notifyOnMain("modelProgress", ["name": name, "status": "done"])
            resolveOnMain(call, ["ok": true, "path": url.path])
        } catch {
            notifyOnMain("modelProgress", ["name": name, "status": "failed"])
            rejectOnMain(call, error.localizedDescription)
        }
    }

    @objc public func remove(_ call: CAPPluginCall) {
        // 模型只在 App bundle 里，不能也不需要在运行时删除。保留接口供 JS 的 removeModel 调用。
        resolveOnMain(call, ["ok": true])
    }

    @objc public func verify(_ call: CAPPluginCall) {
        let name = call.getString("name") ?? ""
        guard !name.isEmpty else {
            rejectOnMain(call, "缺少 name")
            return
        }
        DispatchQueue.global(qos: .utility).async {
            do {
                let result = try FoliaAutomixModelStore.verify(name: name)
                self.resolveOnMain(call, result)
            } catch {
                self.rejectOnMain(call, error.localizedDescription)
            }
        }
    }

    @objc public func setInferenceEnabled(_ call: CAPPluginCall) {
        let enabled = call.getBool("enabled") ?? false
        let actual = service.setInferenceEnabled(enabled)
        resolveOnMain(call, ["enabled": actual])
    }

    @objc public func cancelAutomix(_ call: CAPPluginCall) {
        service.cancelAutomix()
        resolveOnMain(call, ["ok": true])
    }

    // MARK: - beat_this

    @objc public func analyzeBeats(_ call: CAPPluginCall) {
        guard service.isInferenceEnabled() else {
            rejectOnMain(call, "automix-inference-disabled")
            return
        }
        guard let encoded = call.getString("samples"), !encoded.isEmpty else {
            rejectOnMain(call, "缺少 samples")
            return
        }
        let token = service.currentGeneration()
        service.enqueueWork { [weak self] in
            guard let self = self else { return }
            do {
                let mono = try foliaDecodeFloats(encoded)
                let result = try self.service.runBeat(mono: mono, token: token)
                self.resolveOnMain(call, result)
            } catch {
                self.rejectOnMain(call, "节拍分析失败: \(error.localizedDescription)")
            }
        }
    }

    @objc public func analyzeBeatsFromUrl(_ call: CAPPluginCall) {
        guard service.isInferenceEnabled() else {
            rejectOnMain(call, "automix-inference-disabled")
            return
        }
        guard let url = call.getString("url"), !url.isEmpty else {
            rejectOnMain(call, "缺少 url")
            return
        }
        let token = service.currentGeneration()
        service.enqueueWork { [weak self] in
            guard let self = self else { return }
            do {
                let decoded = try FoliaAutomixAudio.decode(
                    url: url,
                    targetRate: FoliaAutomixAudio.beatRate,
                    stereo: false,
                    maxSeconds: 480,
                    progress: { fraction in
                        self.notifyOnMain("beatAnalysisProgress", [
                            "stage": "decode",
                            "percent": fraction,
                        ])
                    },
                    isCancelled: { self.service.isCancelled(token) }
                )
                self.notifyOnMain("beatAnalysisProgress", ["stage": "decode", "percent": 1.0])
                let result = try self.service.runBeat(
                    mono: decoded.left,
                    token: token,
                    onProgress: { stage, fraction in
                        self.notifyOnMain("beatAnalysisProgress", [
                            "stage": stage == 0 ? "mel" : "infer",
                            "percent": fraction,
                        ])
                    },
                    onBeatChunk: { beats, until in
                        self.notifyOnMain("beatAnalysisChunk", [
                            "beats": beats,
                            "until": until,
                            "final": false,
                        ])
                    }
                )
                var payload = result
                payload["seconds"] = Double(decoded.frames) / Double(FoliaAutomixAudio.beatRate)
                self.resolveOnMain(call, payload)
            } catch {
                self.rejectOnMain(call, "节拍分析失败: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - SCNet

    private func parseStems(_ raw: String?) -> [Int] {
        guard let raw = raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return [0, 1, 2, 3]
        }
        var picked: [Int] = []
        for piece in raw.split(separator: ",") {
            let name = piece.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let index = foliaAutomixStemNames.firstIndex(of: name), !picked.contains(index) {
                picked.append(index)
            }
        }
        return picked.isEmpty ? [0, 1, 2, 3] : picked
    }

    private func makeProgressEmitter() -> ((Int) -> Void) {
        let lock = NSLock()
        var lastPercent = -1
        return { [weak self] percent in
            lock.lock()
            let bucket = percent / 5
            let lastBucket = lastPercent / 5
            let shouldEmit = bucket != lastBucket && percent < 100
            if shouldEmit { lastPercent = percent }
            lock.unlock()
            guard shouldEmit else { return }
            self?.notifyOnMain("modelProgress", [
                "name": "scnet",
                "status": "analyzing",
                "percent": percent,
            ])
        }
    }

    @objc public func separateStems(_ call: CAPPluginCall) {
        guard service.isInferenceEnabled() else {
            rejectOnMain(call, "automix-inference-disabled")
            return
        }
        guard let leftEncoded = call.getString("left"), !leftEncoded.isEmpty else {
            rejectOnMain(call, "缺少 left")
            return
        }
        let rightEncoded = call.getString("right") ?? leftEncoded
        let wanted = parseStems(call.getString("stems"))
        let token = service.currentGeneration()
        let emitProgress = makeProgressEmitter()
        service.enqueueWork { [weak self] in
            guard let self = self else { return }
            do {
                let left = try foliaDecodeFloats(leftEncoded)
                let right = try foliaDecodeFloats(rightEncoded)
                guard left.count == right.count else {
                    throw FoliaAutomixError.invalidInput("左右声道长度必须一致")
                }
                let result = try self.service.runStems(
                    left: left,
                    right: right,
                    fromSample: 0,
                    toSample: left.count,
                    wanted: wanted,
                    token: token,
                    onModelProgress: emitProgress
                )
                self.resolveOnMain(call, result)
            } catch {
                self.rejectOnMain(call, "四轨分离失败: \(error.localizedDescription)")
            }
        }
    }

    @objc public func separateStemsFromUrl(_ call: CAPPluginCall) {
        guard service.isInferenceEnabled() else {
            rejectOnMain(call, "automix-inference-disabled")
            return
        }
        guard let url = call.getString("url"), !url.isEmpty else {
            rejectOnMain(call, "缺少 url")
            return
        }
        let wanted = parseStems(call.getString("stems"))
        let startSeconds = max(0.0, call.getDouble("startSeconds") ?? 0.0)
        let requestedSeconds = call.getDouble("seconds")
        var decodeSeconds: Double?
        if let requestedSeconds = requestedSeconds, requestedSeconds > 0 {
            decodeSeconds = requestedSeconds
        }
        let token = service.currentGeneration()
        let emitProgress = makeProgressEmitter()
        service.enqueueWork { [weak self] in
            guard let self = self else { return }
            do {
                let decoded = try FoliaAutomixAudio.decode(
                    url: url,
                    targetRate: FoliaAutomixAudio.stemRate,
                    stereo: true,
                    maxSeconds: 480,
                    fromSeconds: startSeconds,
                    seconds: decodeSeconds,
                    isCancelled: { self.service.isCancelled(token) }
                )
                guard let right = decoded.right else {
                    throw FoliaAutomixAudioError.decoder("没有解码出立体声")
                }
                var result = try self.service.runStems(
                    left: decoded.left,
                    right: right,
                    fromSample: 0,
                    toSample: decoded.left.count,
                    wanted: wanted,
                    token: token,
                    onModelProgress: emitProgress
                )
                result["fromSample"] = Int(startSeconds * Double(FoliaAutomixAudio.stemRate))
                self.resolveOnMain(call, result)
            } catch {
                self.rejectOnMain(call, "四轨分离失败: \(error.localizedDescription)")
            }
        }
    }
}
