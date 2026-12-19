import Foundation

// 当前文件：iOS 本地人声 / 伴奏分离结果的注册表（只消费文件地址，不做模型推理）。
//
// 分工：模型推理由 FoliaNativeModelsPlugin（另一个插件，负责模型资产 / ORT / 推理）
// 完成，产出两条本地音轨文件（清唱 vocal、伴奏 instrumental，推荐放在 App 私有
// Caches/Separation/<songKey>/ 下）。推理完成后调用 FoliaNativePlayer 的
//   registerSeparatedTracks({ songKey, vocalUrl, instrumentalUrl, durationMs })
// 把结果登记到这里；FoliaNativePlayer 随后按 setVocalTrackMode('vocal' | 'instrumental' | 'off')
// 在 AVPlayer 上切换音轨（保留进度与播放意图），并通过 'instrumental' 事件汇报状态。
// 推理过程中可用 reportSeparationStatus({ songKey, state: 'building'|'failed', percent })
// 更新进度；没有登记结果时切到人声/伴奏会保持 'building' 意图，等 register 到达后自动生效。
//
// 线程：与插件一致，只在主线程读写。

final class FoliaSeparationStore {
    static let shared = FoliaSeparationStore()

    struct Tracks {
        var songKey: String
        var vocalUrl: String
        var instrumentalUrl: String
        var durationMs: Double
        var updatedAt: TimeInterval
    }

    /// 登记过的分离结果，按 songKey 索引。
    var tracks: [String: Tracks] = [:]
    /// 用户意图：off | vocal | instrumental。
    var mode = "off"
    /// idle | building | ready | failed。
    var status = "idle"
    var percent: Double = 0
    /// 播放器此刻真正装着的那一轨：original | vocal | instrumental。
    var currentTrack = "original"
    /// 正在等待（或刚完成）的 songKey；用于「这条状态是不是当前歌的」判断。
    var pendingKey: String?
    var prebuildEnabled = false

    private init() {}

    /// 接受 file:// / http(s):// URL、绝对 POSIX 路径；其它形态原样返回交给调用方拒绝。
    static func normalizePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("file://") || lower.hasPrefix("http://") || lower.hasPrefix("https://") { return trimmed }
        if trimmed.hasPrefix("/") { return URL(fileURLWithPath: trimmed).absoluteString }
        return trimmed
    }

    func tracks(for songKey: String?) -> Tracks? {
        guard let songKey = songKey, !songKey.isEmpty else { return nil }
        return tracks[songKey]
    }

    func register(songKey: String, vocalUrl: String, instrumentalUrl: String, durationMs: Double) {
        let entry = Tracks(
            songKey: songKey, vocalUrl: vocalUrl, instrumentalUrl: instrumentalUrl,
            durationMs: durationMs, updatedAt: Date().timeIntervalSince1970
        )
        tracks[songKey] = entry
        if status == "building" && (pendingKey == nil || pendingKey == songKey) {
            status = "ready"
            percent = 100
        }
    }

    /// 估算占用：本地 file:// 文件取文件大小。
    func usedBytes() -> Int {
        var total = 0
        for entry in tracks.values {
            for raw in [entry.vocalUrl, entry.instrumentalUrl] {
                guard raw.lowercased().hasPrefix("file://"), let url = URL(string: raw) else { continue }
                if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                   let size = attributes[.size] as? NSNumber {
                    total += size.intValue
                }
            }
        }
        return total
    }

    func clear() {
        tracks.removeAll()
        mode = "off"
        status = "idle"
        percent = 0
        pendingKey = nil
    }

    func statePayload(currentSongKey: String?, lyricPresent: Bool = false) -> [String: Any] {
        let key = pendingKey ?? currentSongKey ?? ""
        let forCurrent = key.isEmpty || currentSongKey == nil || key == currentSongKey
        let belongs = currentSongKey != nil && key == currentSongKey
        let reportedState: String
        if !forCurrent || currentSongKey == nil {
            reportedState = "idle"
        } else if mode == "off" {
            reportedState = "idle"
        } else {
            reportedState = status
        }
        let usedCount = tracks.count
        var payload: [String: Any] = [
            "state": reportedState,
            "percent": Double(percent),
            "key": key.isEmpty ? NSNull() : key,
            "forCurrent": belongs || key.isEmpty,
            "usedCount": usedCount,
            "usedBytes": usedBytes(),
            "limitBytes": 0,
            "mode": mode,
            "currentTrack": currentTrack
        ]
        payload["prebuildEnabled"] = prebuildEnabled
        return payload
    }
}
