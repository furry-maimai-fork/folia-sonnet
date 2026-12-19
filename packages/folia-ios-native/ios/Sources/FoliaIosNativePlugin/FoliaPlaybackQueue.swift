import Foundation
import UIKit
import Capacitor
import AVFoundation

// 当前文件：iOS 的原生播放队列（FoliaPlaybackQueue）与 iOS 版 FoliaPlayback 插件。
//
// 与 Android 的关系：方法名、字段名对齐 android/.../FoliaPlaybackPlugin.kt 与
// player/NativePlayQueue.kt 的队列子集 —— setQueueMirror / setQueueMirrorIndex /
// setLoopMode / getQueueState / getPlaybackSnapshot / requestSkip / playFromQueue。
// Android 的实现里「解析取流地址」由 Kotlin 网关完成；iOS 没有那套网关，所以这里的
// 条目只在带可用 url（JS 已解析过 / 预热过）时由原生直接起播，否则把决定交回 Web：
//   · 自动下一首：相邻曲有 url → 原生换源；没有 → 发 ended 让 Web 的队列推进；
//   · 锁屏 / 控制中心 next/prev：同样，有 url 原生切，没有就沿用 remoteNext/Previous 事件；
//   · requestSkip：有 url 返回 skipped=true，没有返回 false，调用方照常走 Web 流程。
// 这样 Web 端仍然只需要一个「镜像 + 下标 + 循环模式」的同步口，iOS 与 Android 共用
// nativeQueueBridge / useNativePlaybackReconciliation 的认领路径，而不是另开一套。
//
// 线程：与 FoliaNativePlayerPlugin 同一条规则 —— 所有状态只在主线程读写，插件入口
// 先 DispatchQueue.main.async。

// MARK: - 队列条目

struct FoliaQueueEntry {
    var songKey = ""
    var providerId = ""
    var songId = ""
    var mid = ""
    var hash = ""
    var albumAudioId = ""
    var url = ""
    var title = ""
    var artist = ""
    var album = ""
    var coverUrl = ""
    var durationSec: Double = 0
    var liked = false
    var canLike = false

    static func isPlayable(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed), let scheme = parsed.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https" || scheme == "file"
    }

    var playableUrl: String? {
        Self.isPlayable(url) ? url : nil
    }

    /// 两套字段名都写：Web 的镜像（queueMirrorEntry.ts）用 serverSongId / providerMid /
    /// providerHash / providerAlbumAudioId / artworkUrl / durationMs，Android 的状态机
    /// （以及读取它的 Web 代码）用 songId / mid / hash / albumAudioId / coverUrl / durationSec。
    func toJson() -> [String: Any] {
        return [
            "songKey": songKey,
            "providerId": providerId,
            "songId": songId,
            "serverSongId": songId,
            "mid": mid,
            "providerMid": mid,
            "hash": hash,
            "providerHash": hash,
            "albumAudioId": albumAudioId,
            "providerAlbumAudioId": albumAudioId,
            "url": url,
            "title": title,
            "artist": artist,
            "album": album,
            "coverUrl": coverUrl,
            "artworkUrl": coverUrl,
            "durationSec": durationSec,
            "durationMs": (durationSec * 1000).rounded(),
            "liked": liked,
            "canLike": canLike
        ]
    }

    static func firstNonEmpty(_ object: [String: Any], _ names: String...) -> String {
        for name in names {
            if let value = object[name] as? String, !value.isEmpty, value != "null" { return value }
        }
        return ""
    }

    static func parse(_ object: [String: Any]) -> FoliaQueueEntry {
        var entry = FoliaQueueEntry()
        entry.songKey = object["songKey"] as? String ?? ""
        entry.providerId = object["providerId"] as? String ?? ""
        entry.songId = firstNonEmpty(object, "songId", "serverSongId")
        entry.mid = firstNonEmpty(object, "mid", "providerMid")
        entry.hash = firstNonEmpty(object, "hash", "providerHash")
        entry.albumAudioId = firstNonEmpty(object, "albumAudioId", "providerAlbumAudioId")
        entry.url = firstNonEmpty(object, "url", "resolvedUrl")
        entry.title = object["title"] as? String ?? ""
        entry.artist = object["artist"] as? String ?? ""
        entry.album = object["album"] as? String ?? ""
        entry.coverUrl = firstNonEmpty(object, "coverUrl", "artworkUrl")
        if let seconds = object["durationSec"] as? NSNumber {
            entry.durationSec = seconds.doubleValue
        } else if let millis = object["durationMs"] as? NSNumber {
            entry.durationSec = millis.doubleValue / 1000.0
        }
        if let liked = object["liked"] as? Bool { entry.liked = liked }
        else if let liked = object["liked"] as? NSNumber { entry.liked = liked.boolValue }
        if let canLike = object["canLike"] as? Bool { entry.canLike = canLike }
        else if let canLike = object["canLike"] as? NSNumber { entry.canLike = canLike.boolValue }
        return entry
    }

    static func parseList(_ json: String?) -> [FoliaQueueEntry] {
        guard let json = json, let data = json.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let array = raw as? [[String: Any]] else { return [] }
        return array.map { FoliaQueueEntry.parse($0) }
    }
}

// MARK: - 队列状态机（规则与 Android player/NativePlayQueue.kt 一致）

final class FoliaPlaybackQueue {
    static let shared = FoliaPlaybackQueue()

    private(set) var entries: [FoliaQueueEntry] = []
    /// 当前下标；-1 = 没有队列 / 空队列。
    private(set) var index = -1
    /// "off" | "all" | "one"（与 Android NativeLoopMode.wire 一致）。
    private(set) var loopMode = "off"
    private(set) var shuffle = false
    /// 队列内容、条目地址或下标变化都 +1；Web 据此判断快照是否更新。
    private(set) var revision = 0

    private init() {}

    func current() -> FoliaQueueEntry? {
        guard index >= 0, index < entries.count else { return nil }
        return entries[index]
    }

    func entry(for songKey: String) -> FoliaQueueEntry? {
        guard !songKey.isEmpty, let found = entries.firstIndex(where: { $0.songKey == songKey }) else { return nil }
        return entries[found]
    }

    func index(of songKey: String?) -> Int {
        guard let songKey = songKey, !songKey.isEmpty else { return -1 }
        return entries.firstIndex(where: { $0.songKey == songKey }) ?? -1
    }

    private func bump() {
        revision += 1
    }

    /// 整份替换（Web 推镜像 / 换队列）。下标越界时夹到合法范围；空队列回 -1。
    /// 新镜像里没带 url 时保留旧条目已经拿到的地址（同一 songKey），不因为 Web 不知道
    /// 地址就把原生已经能直连的下一首丢掉。
    func replaceMirror(_ next: [FoliaQueueEntry], startIndex: Int) {
        var oldUrls: [String: String] = [:]
        for entry in entries where !entry.url.isEmpty {
            if oldUrls[entry.songKey] == nil { oldUrls[entry.songKey] = entry.url }
        }
        var merged = next
        for position in 0..<merged.count where merged[position].url.isEmpty {
            if let cached = oldUrls[merged[position].songKey] { merged[position].url = cached }
        }
        let sameEntries = merged.count == entries.count && zip(merged, entries).allSatisfy { pair in
            let next = pair.0
            let old = pair.1
            return next.songKey == old.songKey && next.title == old.title && next.artist == old.artist
                && next.album == old.album && next.coverUrl == old.coverUrl && next.url == old.url
                && next.liked == old.liked && next.canLike == old.canLike
        }
        let clamped = merged.isEmpty ? -1 : min(max(startIndex, 0), merged.count - 1)
        if !sameEntries {
            entries = merged
            index = clamped
            bump()
            return
        }
        if clamped >= 0 && index != clamped {
            index = clamped
            bump()
        } else if index >= entries.count {
            index = entries.isEmpty ? -1 : entries.count - 1
            bump()
        }
    }

    /// 只推游标。越界不收（与 Android seekTo 的「越界不收」一致）。
    @discardableResult
    func setIndex(_ target: Int) -> Bool {
        guard target >= 0, target < entries.count else { return false }
        if index != target {
            index = target
            bump()
        }
        return true
    }

    func setLoopMode(_ mode: String?, shuffle nextShuffle: Bool?) {
        let normalized: String
        switch (mode ?? "").lowercased() {
        case "all": normalized = "all"
        case "one": normalized = "one"
        case "off": normalized = "off"
        default: normalized = ""
        }
        var changed = false
        if !normalized.isEmpty && normalized != loopMode {
            loopMode = normalized
            changed = true
        }
        if let nextShuffle = nextShuffle, nextShuffle != shuffle {
            shuffle = nextShuffle
            changed = true
        }
        if changed { bump() }
    }

    /// 播放器装上了某首歌：记下它的地址，并让队列下标跟到这首歌。
    func noteLoaded(songKey: String?, url: String) {
        guard let songKey = songKey, !songKey.isEmpty else { return }
        var changed = false
        if let found = entries.firstIndex(where: { $0.songKey == songKey }) {
            if FoliaQueueEntry.isPlayable(url) && entries[found].url != url {
                entries[found].url = url
                changed = true
            }
            if index != found {
                index = found
                changed = true
            }
        }
        if changed { bump() }
    }

    /// 给某个 songKey 补一条可用地址（Web 预热 / 解析完相邻曲后推过来）。
    func noteUrl(songKey: String, url: String) {
        guard !songKey.isEmpty, FoliaQueueEntry.isPlayable(url),
              let found = entries.firstIndex(where: { $0.songKey == songKey }) else { return }
        if entries[found].url != url {
            entries[found].url = url
            bump()
        }
    }

    /// 下一首 / 上一首该落在哪一格（NativePlayQueue.pickNext 的逐条移植）。
    /// 手动跳过时单曲循环也真的换一首；顺序播放越界回 nil；随机只影响前进方向。
    func nextIndex(direction: Int) -> Int? {
        guard !entries.isEmpty else { return nil }
        let step = direction < 0 ? -1 : 1
        if entries.count == 1 {
            return (loopMode == "off" && step > 0) ? nil : 0
        }
        if shuffle && step > 0 {
            var candidate = index
            var attempts = 0
            while candidate == index && attempts < 32 {
                candidate = Int.random(in: 0..<entries.count)
                attempts += 1
            }
            if candidate == index { candidate = (index + 1) % entries.count }
            return candidate
        }
        let base = index < 0 ? (step > 0 ? -1 : entries.count) : index
        let target = base + step
        if target < 0 { return loopMode == "off" ? nil : entries.count - 1 }
        if target >= entries.count { return loopMode == "off" ? nil : 0 }
        return target
    }

    /// 放完当前这一首：下一步该怎么办。只有相邻曲确实带可用地址时才改下标并让原生换源；
    /// 否则保持下标不动，把决定交回 Web（ended → Web 队列推进 / 队尾停止）。
    enum Advance {
        case replayCurrent
        case play(entry: FoliaQueueEntry, index: Int)
        case handOffToWeb
    }

    func decideOnFinished() -> Advance {
        guard index >= 0, index < entries.count else { return .handOffToWeb }
        if loopMode == "one" { return .replayCurrent }
        guard let next = nextIndex(direction: 1), entries[next].playableUrl != nil else {
            return .handOffToWeb
        }
        index = next
        bump()
        return .play(entry: entries[next], index: next)
    }

    /// 锁屏 / 控制中心的 next/prev：只看不动；调用方确认要原生切之后再 setIndex。
    func skipTarget(direction: Int) -> (entry: FoliaQueueEntry, index: Int)? {
        guard let next = nextIndex(direction: direction), entries[next].playableUrl != nil else { return nil }
        return (entries[next], next)
    }

    func snapshot() -> [String: Any] {
        return [
            "entries": entries.map { $0.toJson() },
            "index": index,
            "size": entries.count,
            "loopMode": loopMode,
            "shuffle": shuffle,
            "revision": revision
        ]
    }

    /// 队列本身（不含播放器）的空状态：与 Android queueStateJson 在服务不在时同形状。
    func emptyState() -> [String: Any] {
        var state = snapshot()
        state["hasSong"] = false
        state["songKey"] = ""
        state["title"] = ""
        state["artist"] = ""
        state["album"] = ""
        state["durationMs"] = 0
        state["positionMs"] = 0
        state["playing"] = false
        state["liked"] = false
        state["canLike"] = false
        state["providerId"] = ""
        state["serverSongId"] = ""
        state["artworkUrl"] = ""
        return state
    }
}

// MARK: - iOS 版 FoliaPlayback 插件

@objc(FoliaPlaybackPlugin)
public class FoliaPlaybackPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "FoliaPlaybackPlugin"
    public let jsName = "FoliaPlayback"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "setQueueMirror", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setQueueMirrorIndex", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setLoopMode", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getQueueState", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getPlaybackSnapshot", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestSkip", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "playFromQueue", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "consumeLikeOverrides", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setEntryUrl", returnType: CAPPluginReturnPromise)
    ]

    /// 给 FoliaNativePlayerPlugin 用：原生换源后通知 Web 拉快照认领（与 Android 的 syncTo 命令同义）。
    static weak var shared: FoliaPlaybackPlugin?

    @objc override public func load() {
        FoliaPlaybackPlugin.shared = self
    }

    func emitSyncTo() {
        notifyListeners("foliaPlaybackCommand", data: ["command": "syncTo"])
    }

    @objc public func setQueueMirror(_ call: CAPPluginCall) {
        let json = call.getString("queueJson")
        let requestedIndex = call.getInt("index") ?? -1
        DispatchQueue.main.async {
            let parsed = FoliaQueueEntry.parseList(json)
            FoliaPlaybackQueue.shared.replaceMirror(parsed, startIndex: requestedIndex)
            call.resolve()
        }
    }

    @objc public func setQueueMirrorIndex(_ call: CAPPluginCall) {
        let requestedIndex = call.getInt("index")
        DispatchQueue.main.async {
            if let requestedIndex = requestedIndex {
                FoliaPlaybackQueue.shared.setIndex(requestedIndex)
            }
            call.resolve()
        }
    }

    @objc public func setLoopMode(_ call: CAPPluginCall) {
        let mode = call.getString("mode")
        let shuffle: Bool? = call.getBool("shuffle")
        DispatchQueue.main.async {
            let queue = FoliaPlaybackQueue.shared
            queue.setLoopMode(mode, shuffle: shuffle)
            var result = queue.snapshot()
            result["ok"] = true
            call.resolve(result)
        }
    }

    @objc public func getQueueState(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            if let player = FoliaNativePlayerPlugin.shared {
                call.resolve(player.queueStatePayload())
            } else {
                call.resolve(FoliaPlaybackQueue.shared.emptyState())
            }
        }
    }

    @objc public func getPlaybackSnapshot(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            if let player = FoliaNativePlayerPlugin.shared {
                call.resolve(player.playbackSnapshotPayload())
            } else {
                call.resolve(["hasSong": false])
            }
        }
    }

    /// 默认播放器的下一首/上一首：相邻曲有可用地址时由原生直接换源并回 skipped=true；
    /// 否则 skipped=false，调用方走自己的 Web 流程（解析地址、prepare）。
    @objc public func requestSkip(_ call: CAPPluginCall) {
        let direction = call.getInt("direction") ?? 1
        let step = direction < 0 ? -1 : 1
        DispatchQueue.main.async {
            guard let player = FoliaNativePlayerPlugin.shared,
                  let target = FoliaPlaybackQueue.shared.skipTarget(direction: step),
                  player.playQueueEntry(target.entry, at: target.index) else {
                call.resolve(["skipped": false])
                return
            }
            call.resolve(["skipped": true])
        }
    }

    /// 两轨合一（App 内点歌交给原生）在 iOS 上只支持条目已带可用地址的情况：
    /// 先把整份队列落进原生，再起播目标条目。任一条不满足回 ok=false，Web 回退自己的流程。
    @objc public func playFromQueue(_ call: CAPPluginCall) {
        let songKey = call.getString("songKey") ?? ""
        let queueJson = call.getString("queueJson") ?? ""
        let requestedIndex = call.getInt("index") ?? -1
        DispatchQueue.main.async {
            let queue = FoliaPlaybackQueue.shared
            let parsed = FoliaQueueEntry.parseList(queueJson)
            guard !parsed.isEmpty, FoliaNativePlayerPlugin.shared != nil else {
                call.resolve(["ok": false])
                return
            }
            queue.replaceMirror(parsed, startIndex: requestedIndex)
            let targetIndex = queue.index(of: songKey) >= 0 ? queue.index(of: songKey) : requestedIndex
            guard targetIndex >= 0, targetIndex < queue.entries.count else {
                call.resolve(["ok": false])
                return
            }
            let entry = queue.entries[targetIndex]
            guard let player = FoliaNativePlayerPlugin.shared, player.playQueueEntry(entry, at: targetIndex) else {
                call.resolve(["ok": false])
                return
            }
            call.resolve(["ok": true])
        }
    }

    /// iOS 没有通知栏红心兜底：永远回空记录。
    @objc public func consumeLikeOverrides(_ call: CAPPluginCall) {
        call.resolve(["overrides": []])
    }

    /// 给队列里的某一条补地址（Web 预热完相邻曲的地址后推过来，原生下一首就能直接接上）。
    @objc public func setEntryUrl(_ call: CAPPluginCall) {
        let songKey = call.getString("songKey") ?? ""
        let url = call.getString("url") ?? ""
        DispatchQueue.main.async {
            FoliaPlaybackQueue.shared.noteUrl(songKey: songKey, url: url)
            call.resolve()
        }
    }
}
