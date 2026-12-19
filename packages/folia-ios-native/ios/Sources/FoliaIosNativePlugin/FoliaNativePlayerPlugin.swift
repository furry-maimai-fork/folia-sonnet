import Foundation
import AVFoundation
import UIKit
import Capacitor
import MediaPlayer

// 当前文件：iOS 原生播放桥（FoliaNativePlayer）。用 AVPlayer 播放 JS 引擎下发的
// http(s) / file 音源，方法和事件名对齐 src/services/playbackEngine/nativePlayerPlugin.ts
// 与 android/.../player/FoliaNativePlayerPlugin.kt 的核心子集：prepare / play / pause /
// stop / seek / seekForResume / setVolume / setSpeed / setRepeatMode / getSnapshot / release，
// 事件 ready / playing / paused / ended / position / seeked / buffering / error / idle。
//
// 线程：Capacitor iOS 在名为 bridge 的后台队列上调用插件方法，AVPlayer 与下面这些状态
// 只在主线程读写。所以每个入口先 DispatchQueue.main.async，KVO 与通知也统一回主线程。
//
// DSP：FoliaNativeEqualizer.swift 用 MTAudioProcessingTap 挂到 AVPlayerItem 上，
// 在 tap 里执行十段 EQ / 高通低通 / 后置 EQ / 总增益与 512 点 FFT 频谱；
// 队列：FoliaPlaybackQueue.swift 提供 iOS 的原生队列状态与 FoliaPlayback 插件；
// 人声/伴奏：FoliaSeparationTracks.swift 注册预拆好的音轨文件，按 setVocalTrackMode 切换。
// 后台播放：Info.plist 已声明 UIBackgroundModes=audio，音频会话用 .playback 并处理中断。
// 做不到的部分（HLS 流上的 tap、没有地址时的原生换源、真正的模型推理）都有明确的回退路径。

@objc(FoliaNativePlayerPlugin)
public class FoliaNativePlayerPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "FoliaNativePlayerPlugin"
    public let jsName = "FoliaNativePlayer"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "prepare", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "play", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "pause", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "seek", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "seekForResume", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setVolume", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setSpeed", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setRepeatMode", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setEqualizer", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getEqualizerState", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setSpectrumEnabled", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setVocalCancelEnabled", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setVocalOnlyEnabled", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setVocalTrackMode", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "clearSeparationCache", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "prepareSongTracks", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setPrebuildTracksEnabled", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getInstrumentalState", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "registerSeparatedTracks", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "reportSeparationStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getSpectrum", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getSnapshot", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getAudioPipelineDiagnostics", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "release", returnType: CAPPluginReturnPromise)
    ]

    private static let eventName = "foliaNativePlayer"
    /// 与 Android 旧协议一致：播放中每秒一次 position；JS 引擎主要靠墙钟插值，这个事件只是校准。
    private static let positionInterval = CMTime(seconds: 1, preferredTimescale: 600)
    /// AVURLAsset 的 cookie 选项（未公开但是长期存在的键，用字面量避免依赖 SDK 是否导出该常量）。
    private static let assetCookiesKey = "AVURLAssetHTTPCookiesKey"

    // MARK: - 只在主线程读写的状态

    private var player: AVPlayer?
    private var item: AVPlayerItem?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var timeObserver: Any?

    private var currentUrl: String?
    private var currentSongKey: String?
    private var currentSourceToken: String?
    /// 同 androidx.media3.common.Player：0 OFF / 1 ONE / 2 ALL。2 在单首队列里等价于重播。
    private var repeatMode = 0
    private var volume: Float = 1
    /// 倍速跨装源保留（JS 的 setSource 不会重发 setSpeed，与 Android 常驻播放器行为一致）。
    private var speed: Float = 1
    /// 用户想不想让它在播。pause / stop / ended / error 清掉；buffering / seek 不清。
    private var playIntent = false
    private var isBuffering = false
    private var isReady = false
    /// prepare 的起点，或 ready 之前收到的 seek 位置；ready 时由 handleItemStatus 消费。
    private var pendingStartMs: Double?
    private var pendingSeekIsUser = false
    /// ready 后的起点 seek（或用户 seek）还没完成：这期间 play() 只记意图、报 buffering，
    /// 等 seek 完再出声，免得 AVPlayer 先从旧位置播一下再跳走。
    private var seekInFlight = false
    /// seek 完成的回调可能晚于下一次 seek / 换源；对不上就丢掉这次回执。
    private var seekGeneration = 0
    private var remoteCommandsConfigured = false
    /// 当前 AVPlayerItem 上挂的 MTAudioProcessingTap（EQ / 频谱）。换源时随旧 item 一起丢掉。
    private var activeTap: Any?
    /// 原生自己换源用的令牌序号（`n:ios.<n>`，与 Web 的 `w:` 令牌区分）。
    private var nativeSourceSeq = 0
    /// 原生队列换到下一首后，等它真的出声（timeControlStatus == .playing）再发 syncTo：
    /// 这样 Web 认领时拿到的快照 playing 已经是 true，界面不会先闪一下暂停。
    private var pendingQueueSync = false
    private var interruptionObserver: NSObjectProtocol?
    private var interruptedWasPlaying = false
    /// FoliaPlayback 插件（iOS 队列）需要读播放器状态 / 起播队列条目。
    static weak var shared: FoliaNativePlayerPlugin?
    private var nowPlayingTitle: String = ""
    private var nowPlayingArtist: String = ""
    private var nowPlayingAlbum: String = ""
    private var nowPlayingArtworkUrl: String?
    private var nowPlayingArtwork: UIImage?
    private var nowPlayingArtworkSource: String?

    @objc override public func load() {
        FoliaNativePlayerPlugin.shared = self
        setupAudioSessionObservers()
    }

    deinit {
        itemStatusObservation?.invalidate()
        timeControlObservation?.invalidate()
        if let token = timeObserver, let player = player {
            player.removeTimeObserver(token)
        }
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = failObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        player?.pause()
    }

    // MARK: - 核心播放方法

    @objc public func prepare(_ call: CAPPluginCall) {
        let rawUrl = call.getString("url") ?? ""
        let startMs = call.getDouble("startPositionMs")
        let requestedRepeat = call.getInt("repeatMode")
        let songKey = call.getString("songKey")
        let sourceToken = call.getString("sourceToken")
        let title = call.getString("title") ?? ""
        let artist = call.getString("artist") ?? ""
        let album = call.getString("album") ?? ""
        let artworkUrl = call.getString("artworkUrl")

        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                call.reject("The player is not ready.")
                return
            }
            guard !rawUrl.isEmpty, let url = URL(string: rawUrl), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" || scheme == "file" else {
                call.reject("A url is required.")
                return
            }
            if let error = self.loadMedia(
                rawUrl: rawUrl, startMs: startMs, requestedRepeat: requestedRepeat, songKey: songKey,
                sourceToken: sourceToken, title: title, artist: artist, album: album,
                artworkUrl: artworkUrl, playWhenReady: false
            ) {
                call.reject(error)
                return
            }
            call.resolve(["ok": true])
        }
    }

    /// 装一首新源（JS 的 prepare、原生队列的自动下一首 / 锁屏切歌共用同一条路）。
    /// 返回 nil 表示已受理；返回字符串是给 `prepare` reject 用的错误说明。
    /// 调用方必须在主线程。
    @discardableResult
    private func loadMedia(
        rawUrl: String,
        startMs: Double?,
        requestedRepeat: Int?,
        songKey: String?,
        sourceToken: String?,
        title: String,
        artist: String,
        album: String,
        artworkUrl: String?,
        playWhenReady: Bool
    ) -> String? {
        guard let url = URL(string: rawUrl), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "file" else {
            return "A url is required."
        }
        // 换源：先收掉旧媒体，旧的 KVO / 通知都不能再发事件。
        teardown(emitIdle: false)
        if let mode = requestedRepeat {
            repeatMode = min(max(mode, 0), 2)
        }
        currentUrl = rawUrl
        currentSongKey = songKey
        currentSourceToken = sourceToken
        nowPlayingTitle = title
        nowPlayingArtist = artist
        nowPlayingAlbum = album
        setNowPlayingArtwork(url: artworkUrl)
        setupRemoteCommandsIfNeeded()
        updateNowPlayingInfo()
        pendingStartMs = (startMs != nil && startMs! > 0) ? startMs : nil
        pendingSeekIsUser = false
        // 播放意图先立起来：readyToPlay 时 handleItemStatus 看到它就会 startPlayback()。
        playIntent = playWhenReady
        isBuffering = false

        var options: [String: Any] = [:]
        if scheme != "file" {
            if let cookies = HTTPCookieStorage.shared.cookies(for: url), !cookies.isEmpty {
                options[Self.assetCookiesKey] = cookies
            }
        }
        let assetOptions: [String: Any]? = options.isEmpty ? nil : options
        let asset = AVURLAsset(url: url, options: assetOptions)
        let newItem = AVPlayerItem(asset: asset)
        let newPlayer = AVPlayer(playerItem: newItem)
        newPlayer.automaticallyWaitsToMinimizeStalling = true
        newPlayer.actionAtItemEnd = .pause
        newPlayer.volume = volume

        player = newPlayer
        item = newItem

        itemStatusObservation = newItem.observe(\.status, options: [.new]) { [weak self] observed, _ in
            DispatchQueue.main.async { self?.handleItemStatus(observed) }
        }
        timeControlObservation = newPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            DispatchQueue.main.async { self?.handleTimeControl(observed) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: newItem,
            queue: .main
        ) { [weak self] notification in
            guard let observed = notification.object as? AVPlayerItem else { return }
            self?.handleEnded(observed)
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: newItem,
            queue: .main
        ) { [weak self] notification in
            guard let observed = notification.object as? AVPlayerItem else { return }
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            self?.handleFailure(observed, message: error?.localizedDescription ?? "Playback failed")
        }
        timeObserver = newPlayer.addPeriodicTimeObserver(
            forInterval: Self.positionInterval,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, let current = self.player, current === newPlayer else { return }
            guard self.playIntent, self.isReady, current.timeControlStatus == .playing else { return }
            self.emit("position", playing: true, buffering: false)
        }
        // EQ / 频谱 tap：等音频轨加载完再写 audioMix（item 已经换掉就放弃这次）。
        activeTap = FoliaAudioTapBridge.install(on: newItem, asset: asset) { [weak self] in
            self?.item === newItem
        }
        // 把这首歌的地址记进原生队列，并让队列下标跟到它（Web 点歌也走这里）。
        FoliaPlaybackQueue.shared.noteLoaded(songKey: songKey, url: rawUrl)
        return nil
    }

    @objc public func play(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.player != nil, let item = self.item else {
                call.reject("The player is not ready.")
                return
            }
            if item.status == .failed {
                call.reject(item.error?.localizedDescription ?? "The player failed to load media.")
                return
            }
            self.playIntent = true
            if self.isReady && !self.seekInFlight {
                self.startPlayback()
            } else if !self.isBuffering {
                // 还没就绪（或起点 seek 还在路上）：先报 buffering，JS 的墙钟会停在当前位置等
                // playing 事件，而不是从 play() 返回起就往前跑。
                self.isBuffering = true
                self.emit("buffering", playing: false, buffering: true)
            }
            call.resolve(["ok": true])
        }
    }

    @objc public func pause(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let player = self.player, self.item != nil else {
                call.reject("The player is not ready.")
                return
            }
            // 先清意图：紧接着到来的 KVO paused 就会跳过，免得重复发一条 paused。
            self.playIntent = false
            self.isBuffering = false
            player.pause()
            self.emit("paused", playing: false, buffering: false)
            call.resolve(["ok": true])
        }
    }

    @objc public func stop(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            self?.teardown(emitIdle: true)
            call.resolve(["ok": true])
        }
    }

    @objc public func seek(_ call: CAPPluginCall) {
        let position = call.getDouble("positionMs")
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.player != nil, self.item != nil else {
                call.reject("The player is not ready.")
                return
            }
            guard let position = position else {
                call.reject("positionMs is required.")
                return
            }
            self.pendingStartMs = nil
            self.pendingSeekIsUser = false
            self.performSeek(toMs: position, emitSeeked: true, completion: nil)
            call.resolve(["ok": true])
        }
    }

    @objc public func seekForResume(_ call: CAPPluginCall) {
        let position = call.getDouble("positionMs")
        let songKey = call.getString("songKey")
        let sourceToken = call.getString("sourceToken")
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.player != nil, self.item != nil,
                  let position = position, let songKey = songKey, !songKey.isEmpty,
                  let sourceToken = sourceToken, !sourceToken.isEmpty else {
                call.reject("A player, positionMs, songKey and sourceToken are required.")
                return
            }
            // 用户在这条会话恢复命令排队期间已经换歌 / 换源：不要拿旧位置打断新歌。
            guard songKey == self.currentSongKey, sourceToken == self.currentSourceToken else {
                call.resolve(["ok": false, "stale": true])
                return
            }
            self.performSeek(toMs: position, emitSeeked: true) {
                call.resolve(["ok": true])
            }
        }
    }

    @objc public func setVolume(_ call: CAPPluginCall) {
        let volume = call.getDouble("volume")
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                call.reject("The player is not ready.")
                return
            }
            guard let volume = volume else {
                call.reject("volume is required.")
                return
            }
            // 声音可能先于 prepare 到达（JS 的 setSource 与 setVolume 不是同一条命令链）。
            // 这里先记下来，下一次 prepare 建播放器时会用上。
            let clamped = Float(min(max(volume, 0), 1))
            self.volume = clamped
            self.player?.volume = clamped
            call.resolve()
        }
    }

    @objc public func setSpeed(_ call: CAPPluginCall) {
        let speed = call.getDouble("speed")
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                call.reject("The player is not ready.")
                return
            }
            guard let speed = speed else {
                call.reject("speed is required.")
                return
            }
            let clamped = Float(min(max(speed, 0.1), 4.0))
            self.speed = clamped
            // AVPlayer 的 rate 非零即开播：暂停 / 还没就绪时只记住，等下一次 play / startPlayback 再套用。
            if self.playIntent && self.isReady && !self.seekInFlight, let player = self.player {
                player.rate = clamped
            }
            call.resolve()
        }
    }

    @objc public func setRepeatMode(_ call: CAPPluginCall) {
        let mode = call.getInt("repeatMode")
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                call.reject("The player is not ready.")
                return
            }
            guard let mode = mode else {
                call.reject("repeatMode is required.")
                return
            }
            self.repeatMode = min(max(mode, 0), 2)
            call.resolve()
        }
    }

    @objc public func getSnapshot(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                call.resolve(["positionMs": 0, "durationMs": 0, "playing": false, "buffering": false, "speed": 1])
                return
            }
            var payload: [String: Any] = [
                "positionMs": self.currentPositionMs(),
                "durationMs": self.currentDurationMs(),
                "playing": self.currentPlaying(),
                "buffering": self.isBuffering,
                "speed": Double(self.speed)
            ]
            if self.item != nil {
                payload["songKey"] = self.currentSongKey ?? ""
                payload["sourceToken"] = self.currentSourceToken ?? ""
            }
            call.resolve(payload)
        }
    }

    @objc public func release(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            self?.teardown(emitIdle: false)
            call.resolve()
        }
    }

    // MARK: - 播放器内部

    private func teardown(emitIdle: Bool) {
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let token = timeObserver {
            player?.removeTimeObserver(token)
            timeObserver = nil
        }
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
            endObserver = nil
        }
        if let observer = failObserver {
            NotificationCenter.default.removeObserver(observer)
            failObserver = nil
        }
        playIntent = false
        isReady = false
        isBuffering = false
        seekInFlight = false
        pendingStartMs = nil
        pendingSeekIsUser = false
        // 让还在路上的 seek 完成回调作废（它们会看到代数对不上）。
        seekGeneration += 1
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        item = nil
        // 旧 item 的 audioMix / tap 随它一起放掉；顺手清掉 DSP 的滤波器与频谱尾巴。
        activeTap = nil
        pendingQueueSync = false
        FoliaAudioDSP.shared.requestFlush()
        currentUrl = nil
        currentSongKey = nil
        currentSourceToken = nil
        if emitIdle {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            nowPlayingArtwork = nil
            nowPlayingArtworkSource = nil
            nowPlayingTitle = ""
            nowPlayingArtist = ""
            nowPlayingAlbum = ""
            emit("idle", positionMs: 0, durationMs: 0, playing: false, buffering: false)
        }
    }

    private func activateAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            NSLog("[FoliaNativePlayer] Unable to activate the playback audio session: %@", error.localizedDescription)
        }
    }

    private func startPlayback() {
        guard playIntent, isReady, !seekInFlight, let player = player, let item = item,
              item.status == .readyToPlay else { return }
        activateAudioSession()
        player.play()
        // play() 会把 rate 置成 1；倍速要在它之后套回去（iOS 15 没有 defaultRate）。
        if speed != 1 {
            player.rate = speed
        }
    }

    private func handleItemStatus(_ observed: AVPlayerItem) {
        guard observed === item else { return }
        switch observed.status {
        case .readyToPlay:
            if isReady { return }
            isReady = true
            let startMs = pendingStartMs
            let userSeek = pendingSeekIsUser
            pendingStartMs = nil
            pendingSeekIsUser = false
            emit(
                "ready",
                positionMs: startMs ?? currentPositionMs(),
                durationMs: currentDurationMs(),
                playing: currentPlaying(),
                buffering: false
            )
            if let startMs = startMs, startMs > 0 || userSeek {
                // 先 seek 到起点（或 ready 前用户拖到的位置），完成后再开始出声，避免从 0 闪一下。
                // performSeek 完成后会按当时的 playIntent 决定是否 startPlayback。
                performSeek(toMs: startMs, emitSeeked: userSeek)
            } else if playIntent {
                startPlayback()
            }
        case .failed:
            handleFailure(observed, message: observed.error?.localizedDescription ?? "Unable to load media")
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func handleTimeControl(_ observed: AVPlayer) {
        guard observed === player else { return }
        switch observed.timeControlStatus {
        case .playing:
            isBuffering = false
            if playIntent {
                emit("playing", playing: true, buffering: false)
                if pendingQueueSync {
                    pendingQueueSync = false
                    FoliaPlaybackPlugin.shared?.emitSyncTo()
                }
            }
        case .waitingToPlayAtSpecifiedRate:
            if playIntent && !isBuffering {
                isBuffering = true
                emit("buffering", playing: false, buffering: true)
            }
        case .paused:
            // 用户 pause、stop、换源都会先清 playIntent，由对应方法自己发 paused / idle。
            guard playIntent else { return }
            // 播到末尾时 AVPlayer 也会先变 paused；接下来由 playToEnd 通知处理（单曲循环 / ended）。
            // seek 途中偶尔也会闪一下 paused，此时不能清意图，seek 完成后会自己接着播。
            if reachedEnd() || seekInFlight { return }
            // 其余情况（音频会话被系统打断等）是播放器自己停的：如实报 paused 并把意图清掉。
            playIntent = false
            isBuffering = false
            emit("paused", playing: false, buffering: false)
        @unknown default:
            break
        }
    }

    private func handleEnded(_ observed: AVPlayerItem) {
        guard observed === item else { return }
        let duration = currentDurationMs()
        let queue = FoliaPlaybackQueue.shared
        if repeatMode == 1 || repeatMode == 2 || queue.loopMode == "one" {
            // 单曲循环由播放器自己重播，不发 ended，否则 JS 会把队列推进到下一首。
            isBuffering = false
            pendingStartMs = nil
            pendingSeekIsUser = false
            // 回绕完成后 performSeek 会按仍为 true 的 playIntent 重新起播。
            performSeek(toMs: 0, emitSeeked: true)
            return
        }
        let previousIndex = queue.index
        switch queue.decideOnFinished() {
        case .replayCurrent:
            isBuffering = false
            pendingStartMs = nil
            pendingSeekIsUser = false
            performSeek(toMs: 0, emitSeeked: true)
        case .play(let entry, _):
            // 原生队列的下一首有现成地址：不经过 JS 解析，直接换源接着播；再发 syncTo
            // 让 Web 拉快照认领新歌（与 Android 的 syncTo 命令同一条路径）。
            let token = nextNativeSourceToken()
            let failure = loadMedia(
                rawUrl: entry.url, startMs: nil, requestedRepeat: nil, songKey: entry.songKey,
                sourceToken: token, title: entry.title, artist: entry.artist, album: entry.album,
                artworkUrl: entry.coverUrl, playWhenReady: true
            )
            if let failure = failure {
                NSLog("[FoliaNativePlayer] Native queue advance failed: %@", failure)
                queue.setIndex(previousIndex)
                playIntent = false
                isBuffering = false
                player?.pause()
                emit("ended", positionMs: duration, durationMs: duration, playing: false, buffering: false)
            } else {
                pendingQueueSync = true
            }
        case .handOffToWeb:
            // 相邻曲没有原生可用的地址、或队列到头：发 ended，由 Web 队列推进 / 停止。
            // 下标没有被动过：Web 的 playSong 成功后 prepare → noteLoaded 再把它对齐。
            playIntent = false
            isBuffering = false
            player?.pause()
            emit("ended", positionMs: duration, durationMs: duration, playing: false, buffering: false)
        }
    }

    private func handleFailure(_ observed: AVPlayerItem, message: String) {
        guard observed === item else { return }
        playIntent = false
        isBuffering = false
        pendingQueueSync = false
        player?.pause()
        emit("error", playing: false, buffering: false, message: message)
    }

    /// 在 ready 前后都能用：ready 前只记下位置，由 handleItemStatus 在就绪后执行。
    private func performSeek(toMs rawMs: Double, emitSeeked: Bool, completion: (() -> Void)? = nil) {
        guard let player = player, let item = item, isReady else {
            pendingStartMs = max(0, rawMs)
            pendingSeekIsUser = pendingSeekIsUser || emitSeeked
            completion?()
            return
        }
        let duration = currentDurationMs()
        var target = max(0, rawMs)
        if duration > 0 {
            target = min(target, duration)
        }
        seekGeneration += 1
        let generation = seekGeneration
        seekInFlight = true
        let time = CMTime(value: CMTimeValue(target.rounded()), timescale: 1000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self else {
                    completion?()
                    return
                }
                guard self.player === player, self.item === item else {
                    // 播放器已经换掉 / 释放：seekInFlight 由新的一次 performSeek 或 teardown 维护。
                    completion?()
                    return
                }
                // 期间又发起了一次 seek：这次回执已经过期。新的那次负责清 seekInFlight 与起播。
                guard self.seekGeneration == generation else {
                    completion?()
                    return
                }
                self.seekInFlight = false
                if emitSeeked {
                    // 用 playIntent 而不是此刻的 timeControlStatus：seek 完成的一瞬间 AVPlayer
                    // 常常还在 paused / waiting，真正的状态由随后的 playing / buffering 事件补上。
                    self.emit(
                        "seeked",
                        positionMs: self.currentPositionMs(),
                        durationMs: self.currentDurationMs(),
                        playing: self.playIntent,
                        buffering: self.isBuffering
                    )
                }
                // 原来在播（或 play() 在 seek 途中到达）：seek 完成后接着出声。
                // 暂停时的 seek 不会走到这里：playIntent 是 false。
                if self.playIntent {
                    self.startPlayback()
                }
                completion?()
            }
        }
    }

    private func reachedEnd() -> Bool {
        guard let item = item else { return false }
        let duration = CMTimeGetSeconds(item.duration)
        guard duration.isFinite, duration > 0 else { return false }
        let current = CMTimeGetSeconds(player?.currentTime() ?? CMTime.zero)
        return current.isFinite && current >= duration - 0.1
    }

    private func currentPositionMs() -> Double {
        guard let player = player else { return 0 }
        let seconds = CMTimeGetSeconds(player.currentTime())
        return seconds.isFinite && seconds > 0 ? seconds * 1000.0 : 0
    }

    private func currentDurationMs() -> Double {
        guard let item = item else { return 0 }
        let seconds = CMTimeGetSeconds(item.duration)
        return seconds.isFinite && seconds > 0 ? seconds * 1000.0 : 0
    }

    private func currentPlaying() -> Bool {
        guard playIntent, let player = player else { return false }
        return player.timeControlStatus == .playing
    }

    private func emit(
        _ type: String,
        positionMs: Double? = nil,
        durationMs: Double? = nil,
        playing: Bool? = nil,
        buffering: Bool? = nil,
        message: String? = nil
    ) {
        var payload: [String: Any] = [
            "type": type,
            "positionMs": positionMs ?? currentPositionMs(),
            "durationMs": durationMs ?? currentDurationMs(),
            "wallMs": Date().timeIntervalSince1970 * 1000.0,
            "playing": playing ?? currentPlaying(),
            "buffering": buffering ?? isBuffering
        ]
        if let key = currentSongKey, !key.isEmpty {
            payload["songKey"] = key
        }
        if let token = currentSourceToken, !token.isEmpty {
            payload["sourceToken"] = token
        }
        if let message = message {
            payload["message"] = message
        }
        notifyListeners(Self.eventName, data: payload)
        updateNowPlayingInfo()
    }

    // MARK: - iOS Now Playing / lock-screen remote controls

    private func setupRemoteCommandsIfNeeded() {
        guard !remoteCommandsConfigured else { return }
        remoteCommandsConfigured = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async { self.remotePlay() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async { self.remotePause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                if self.currentPlaying() { self.remotePause() } else { self.remotePlay() }
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async { self.remoteSkip(direction: 1) }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async { self.remoteSkip(direction: -1) }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self = self, let position = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            DispatchQueue.main.async { self.performSeek(toMs: position.positionTime * 1000.0, emitSeeked: true) }
            return .success
        }
    }

    private func remotePlay() {
        guard player != nil else { return }
        playIntent = true
        if isReady && !seekInFlight {
            startPlayback()
        } else if !isBuffering {
            isBuffering = true
            emit("buffering", playing: false, buffering: true)
        }
        updateNowPlayingInfo()
    }

    private func remotePause() {
        guard player != nil else { return }
        playIntent = false
        isBuffering = false
        player?.pause()
        emit("paused", playing: false, buffering: false)
        updateNowPlayingInfo()
    }

    /// 锁屏 / 控制中心 / 耳机按键的 next / previous。
    /// 原生队列里相邻曲有可用地址就自己换源（并 syncTo 让 Web 认领）；否则沿用
    /// remoteNext / remotePrevious 事件，由 Web 的队列推进（它可能要先解析地址）。
    private func remoteSkip(direction: Int) {
        guard player != nil else { return }
        if let target = FoliaPlaybackQueue.shared.skipTarget(direction: direction),
           playQueueEntry(target.entry, at: target.index) {
            return
        }
        emit(direction > 0 ? "remoteNext" : "remotePrevious", playing: currentPlaying(), buffering: isBuffering)
    }

    // MARK: - 原生队列（iOS 版 FoliaPlayback 插件 ↔ FoliaNativePlayer 的桥）

    private func nextNativeSourceToken() -> String {
        nativeSourceSeq += 1
        return "n:ios.\(nativeSourceSeq)"
    }

    /// 从原生队列起播某一首（它必须带可用地址）。成功时发 syncTo 让 Web 拉快照认领，
    /// 事件链与 JS 直接 prepare 一致（ready / playing …）。调用方在主线程。
    @discardableResult
    func playQueueEntry(_ entry: FoliaQueueEntry, at index: Int) -> Bool {
        guard let url = entry.playableUrl else { return false }
        let queue = FoliaPlaybackQueue.shared
        let previousIndex = queue.index
        queue.setIndex(index)
        let token = nextNativeSourceToken()
        if let failure = loadMedia(
            rawUrl: url, startMs: nil, requestedRepeat: nil, songKey: entry.songKey,
            sourceToken: token, title: entry.title, artist: entry.artist, album: entry.album,
            artworkUrl: entry.coverUrl, playWhenReady: true
        ) {
            NSLog("[FoliaNativePlayer] Queue entry playback failed: %@", failure)
            queue.setIndex(previousIndex)
            return false
        }
        pendingQueueSync = true
        return true
    }

    /// FoliaPlayback.getQueueState 的返回：队列 + 当前播放状态 + nativeMedia（与 Android
    /// queueStateJson 同形状；Web 的 adoptNativePlaybackState 直接认它）。主线程调用。
    func queueStatePayload() -> [String: Any] {
        let queue = FoliaPlaybackQueue.shared
        var payload = queue.snapshot()
        let key = currentSongKey ?? ""
        let hasMedia = item != nil && !key.isEmpty
        let entry = queue.entry(for: key)
        payload["hasSong"] = hasMedia
        payload["songKey"] = hasMedia ? key : ""
        payload["title"] = hasMedia ? nowPlayingTitle : ""
        payload["artist"] = hasMedia ? nowPlayingArtist : ""
        payload["album"] = hasMedia ? nowPlayingAlbum : ""
        payload["durationMs"] = currentDurationMs()
        payload["positionMs"] = currentPositionMs()
        payload["playing"] = currentPlaying()
        payload["liked"] = entry?.liked ?? false
        payload["canLike"] = entry?.canLike ?? false
        payload["providerId"] = entry?.providerId ?? ""
        payload["serverSongId"] = entry?.songId ?? ""
        payload["artworkUrl"] = nowPlayingArtworkUrl ?? entry?.coverUrl ?? ""
        if let media = nativeMediaPayload() {
            payload["nativeMedia"] = media
        }
        return payload
    }

    /// FoliaPlayback.getPlaybackSnapshot 的返回（与 Android snapshotJson 同字段）。
    func playbackSnapshotPayload() -> [String: Any] {
        let key = currentSongKey ?? ""
        let hasMedia = item != nil && !key.isEmpty
        let entry = FoliaPlaybackQueue.shared.entry(for: key)
        return [
            "hasSong": hasMedia,
            "songKey": hasMedia ? key : "",
            "title": hasMedia ? nowPlayingTitle : "",
            "artist": hasMedia ? nowPlayingArtist : "",
            "album": hasMedia ? nowPlayingAlbum : "",
            "durationMs": currentDurationMs(),
            "positionMs": currentPositionMs(),
            "playing": currentPlaying(),
            "liked": entry?.liked ?? false,
            "canLike": entry?.canLike ?? false,
            "providerId": entry?.providerId ?? "",
            "serverSongId": entry?.songId ?? "",
            "artworkUrl": nowPlayingArtworkUrl ?? entry?.coverUrl ?? ""
        ]
    }

    /// 与 Android NativeMediaSnapshot.toJson 同字段：队列快照里的 nativeMedia。
    private func nativeMediaPayload() -> [String: Any]? {
        guard item != nil, let url = currentUrl, let key = currentSongKey, !key.isEmpty else { return nil }
        var media: [String: Any] = [
            "songKey": key,
            "url": url,
            "positionMs": currentPositionMs(),
            "durationMs": currentDurationMs(),
            "playing": currentPlaying(),
            "speed": Double(speed),
            "buffering": isBuffering,
            "sourceToken": currentSourceToken ?? ""
        ]
        return media
    }

    private func setNowPlayingArtwork(url: String?) {
        let trimmed = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let next = trimmed.isEmpty ? nil : trimmed
        if next == nowPlayingArtworkSource { return }
        nowPlayingArtworkSource = next
        nowPlayingArtwork = nil
        guard let next = next, let artworkUrl = URL(string: next) else { return }
        URLSession.shared.dataTask(with: artworkUrl) { [weak self] data, _, _ in
            guard let data = data, let image = UIImage(data: data) else { return }
            DispatchQueue.main.async {
                guard let self = self, self.nowPlayingArtworkSource == next else { return }
                self.nowPlayingArtwork = image
                self.updateNowPlayingInfo()
            }
        }.resume()
    }

    private func updateNowPlayingInfo() {
        guard player != nil, !nowPlayingTitle.isEmpty else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: nowPlayingTitle
        ]
        if !nowPlayingArtist.isEmpty { info[MPMediaItemPropertyArtist] = nowPlayingArtist }
        if !nowPlayingAlbum.isEmpty { info[MPMediaItemPropertyAlbumTitle] = nowPlayingAlbum }
        let duration = currentDurationMs() / 1000.0
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentPositionMs() / 1000.0
        info[MPNowPlayingInfoPropertyPlaybackRate] = currentPlaying() ? Double(speed) : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        if let artwork = nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - DSP：EQ / 频谱（FoliaNativeEqualizer.swift）

    @objc public func setEqualizer(_ call: CAPPluginCall) {
        guard let settings = call.getObject("settings") else {
            call.reject("settings is required.")
            return
        }
        // JSObject（[String: JSValue]）走一遍 JSONSerialization 变成 [String: Any]，
        // 取值时全是 Foundation 的 NSString / NSNumber / NSDictionary，解析不用猜桥类型。
        guard let data = try? JSONSerialization.data(withJSONObject: settings as NSDictionary, options: []),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            call.reject("settings is invalid.")
            return
        }
        call.resolve(FoliaAudioDSP.shared.applySettings(raw))
    }

    @objc public func getEqualizerState(_ call: CAPPluginCall) {
        call.resolve(FoliaAudioDSP.shared.snapshotState())
    }

    @objc public func setSpectrumEnabled(_ call: CAPPluginCall) {
        FoliaAudioDSP.shared.setSpectrumEnabled(call.getBool("enabled", false))
        call.resolve()
    }

    @objc public func getSpectrum(_ call: CAPPluginCall) {
        let bands = FoliaAudioDSP.shared.spectrumSnapshot()
        call.resolve(["bands": bands.map { Double($0) }])
    }

    // MARK: - 人声 / 伴奏分流（FoliaSeparationTracks.swift）

    @objc public func setVocalCancelEnabled(_ call: CAPPluginCall) {
        let enabled = call.getBool("enabled", false)
        DispatchQueue.main.async { [weak self] in
            let current = FoliaSeparationStore.shared.mode
            // 「关闭人声」= 播伴奏。关掉时只撤销自己这一档，不动「只留人声」。
            self?.applyVocalMode(enabled ? "instrumental" : (current == "instrumental" ? "off" : current))
            call.resolve()
        }
    }

    @objc public func setVocalOnlyEnabled(_ call: CAPPluginCall) {
        let enabled = call.getBool("enabled", false)
        DispatchQueue.main.async { [weak self] in
            let current = FoliaSeparationStore.shared.mode
            self?.applyVocalMode(enabled ? "vocal" : (current == "vocal" ? "off" : current))
            call.resolve()
        }
    }

    @objc public func setVocalTrackMode(_ call: CAPPluginCall) {
        let requested = call.getString("mode") ?? "off"
        DispatchQueue.main.async { [weak self] in
            self?.applyVocalMode(requested)
            call.resolve()
        }
    }

    @objc public func clearSeparationCache(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            let store = FoliaSeparationStore.shared
            let wasSeparated = store.currentTrack != "original"
            store.clear()
            if wasSeparated, let self = self, let base = self.currentUrl {
                _ = self.switchSeparatedTrack(kind: "original", url: base)
            }
            self?.emitInstrumentalEvent()
            call.resolve(["ok": true, "mode": "off", "usedCount": 0, "usedBytes": 0, "limitBytes": 0])
        }
    }

    /// 模型推理代理完成后调用：登记某一首的两条分离音轨（本地 file:// 或 http(s) URL）。
    @objc public func registerSeparatedTracks(_ call: CAPPluginCall) {
        let songKey = call.getString("songKey") ?? ""
        // 兼容两套命名：模型代理产出的是 vocals / instrumental 的文件 URL 或路径。
        let vocalUrl = call.getString("vocalUrl") ?? call.getString("vocalPath")
            ?? call.getString("vocalsUrl") ?? call.getString("vocalsPath") ?? ""
        let instrumentalUrl = call.getString("instrumentalUrl") ?? call.getString("instrumentalPath") ?? ""
        let normalizedVocal = FoliaSeparationStore.normalizePath(vocalUrl)
        let normalizedInstrumental = FoliaSeparationStore.normalizePath(instrumentalUrl)
        let durationMs = call.getDouble("durationMs") ?? 0
        DispatchQueue.main.async { [weak self] in
            guard !songKey.isEmpty, FoliaQueueEntry.isPlayable(normalizedVocal), FoliaQueueEntry.isPlayable(normalizedInstrumental) else {
                call.reject("songKey, vocalUrl and instrumentalUrl are required.")
                return
            }
            let store = FoliaSeparationStore.shared
            store.register(songKey: songKey, vocalUrl: normalizedVocal, instrumentalUrl: normalizedInstrumental, durationMs: durationMs)
            if let self = self, songKey == self.currentSongKey, store.mode != "off" {
                self.applyVocalMode(store.mode)
            }
            call.resolve(["ok": true])
        }
    }

    /// 模型推理代理汇报进度 / 失败：state = 'building' | 'ready' | 'failed'，percent = 0..100。
    @objc public func reportSeparationStatus(_ call: CAPPluginCall) {
        let songKey = call.getString("songKey") ?? ""
        let state = (call.getString("state") ?? "building").lowercased()
        let percent = call.getDouble("percent") ?? 0
        DispatchQueue.main.async { [weak self] in
            let store = FoliaSeparationStore.shared
            if state == "ready" {
                store.status = "ready"
                store.percent = 100
            } else if state == "failed" {
                store.status = "failed"
                store.percent = 0
            } else if state == "idle" {
                store.status = "idle"
                store.percent = 0
            } else {
                store.status = "building"
                store.percent = min(max(percent, 0), 100)
                if !songKey.isEmpty { store.pendingKey = songKey }
            }
            self?.emitInstrumentalEvent()
            call.resolve(["ok": true])
        }
    }

    /// 提前备歌：只登记「等这首歌的结果」。真正的推理由模型代理发起（它的插件 / JS 任务），
    /// 已经登记过结果就直接回 ok。
    @objc public func prepareSongTracks(_ call: CAPPluginCall) {
        let url = call.getString("url") ?? ""
        let songKey = call.getString("songKey")
        DispatchQueue.main.async { [weak self] in
            let store = FoliaSeparationStore.shared
            let key = songKey ?? self?.currentSongKey
            if let key = key, !key.isEmpty {
                store.pendingKey = key
                if store.tracks(for: key) != nil {
                    if store.currentTrack == store.mode || store.mode == "off" {
                        store.status = store.mode == "off" ? "idle" : "ready"
                        store.percent = store.mode == "off" ? 0 : 100
                    }
                }
            }
            if !url.isEmpty, let key = key, !key.isEmpty {
                FoliaAutomixService.shared.requestPrebuild(url: url, songKey: key, durationMs: nil)
            }
            call.resolve(["ok": true])
        }
    }

    /// 由 FoliaAutomixService 在 worker 上通过 main.async 调用：更新预拆进度。
    func updateSeparationState(songKey: String, state: String, percent: Double) {
        let store = FoliaSeparationStore.shared
        guard store.pendingKey == nil || store.pendingKey == songKey else { return }
        store.pendingKey = songKey
        store.status = state
        store.percent = min(100, max(0, percent))
        emitInstrumentalEvent()
    }

    /// 由 FoliaAutomixService 在 main.async 调用：两轨 WAV 写完并原子落盘。
    func separationDidFinish(
        songKey: String,
        vocalUrl: String,
        instrumentalUrl: String,
        durationMs: Double
    ) {
        let store = FoliaSeparationStore.shared
        store.register(
            songKey: songKey,
            vocalUrl: vocalUrl,
            instrumentalUrl: instrumentalUrl,
            durationMs: durationMs
        )
        if songKey == currentSongKey, store.mode != "off" {
            applyVocalMode(store.mode)
        }
        emitInstrumentalEvent()
    }

    /// 由 FoliaAutomixService 在 main.async 调用：预拆失败 / 被新的请求或用户取消。
    func separationDidFail(songKey: String, message: String, cancelled: Bool) {
        let store = FoliaSeparationStore.shared
        guard store.pendingKey == nil || store.pendingKey == songKey else { return }
        NSLog("[FoliaNativePlayer] separation for %@ ended (%@): %@",
              songKey, cancelled ? "cancelled" : "failed", message)
        store.status = cancelled ? "idle" : "failed"
        store.percent = 0
        emitInstrumentalEvent()
    }

    @objc public func setPrebuildTracksEnabled(_ call: CAPPluginCall) {
        FoliaSeparationStore.shared.prebuildEnabled = call.getBool("enabled", false)
        call.resolve()
    }

    @objc public func getInstrumentalState(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            let store = FoliaSeparationStore.shared
            call.resolve(store.statePayload(currentSongKey: self?.currentSongKey))
        }
    }

    /// 把用户意图（off / vocal / instrumental）落到正在播的这一首上。
    private func applyVocalMode(_ requested: String) {
        let store = FoliaSeparationStore.shared
        let mode: String = requested == "vocal" ? "vocal" : (requested == "instrumental" ? "instrumental" : "off")
        store.mode = mode
        guard mode != "off" else {
            // 回到原曲：当前装着分离轨的话，换回原始地址（currentUrl 始终记着对外的原曲地址）。
            if store.currentTrack != "original", let base = currentUrl {
                _ = switchSeparatedTrack(kind: "original", url: base)
            }
            store.currentTrack = "original"
            store.status = "idle"
            store.percent = 0
            emitInstrumentalEvent()
            return
        }
        guard item != nil, let key = currentSongKey, !key.isEmpty else {
            // 还没装源：记下意图，等 prepare 到达后再套用（见 handleItemStatus / prepare 的 note）。
            store.status = "idle"
            emitInstrumentalEvent()
            return
        }
        guard let tracks = store.tracks(for: key) else {
            // 还没有分离结果：保持意图、进入 building；registerSeparatedTracks 到达后自动切轨。
            store.pendingKey = key
            store.status = "building"
            store.percent = 0
            if let url = currentUrl, !url.isEmpty {
                FoliaAutomixService.shared.requestPrebuild(url: url, songKey: key, durationMs: nil)
            }
            emitInstrumentalEvent()
            return
        }
        if store.currentTrack == mode {
            store.status = "ready"
            store.percent = 100
            emitInstrumentalEvent()
            return
        }
        let url = mode == "vocal" ? tracks.vocalUrl : tracks.instrumentalUrl
        if switchSeparatedTrack(kind: mode, url: url) {
            store.status = "ready"
            store.percent = 100
        } else {
            store.status = "failed"
        }
        emitInstrumentalEvent()
    }

    /// 在原曲 / 清唱 / 伴奏之间换源：保留当前播放位置与播放意图，对外的 currentUrl 与
    /// songKey 不变（队列、快照、Now Playing 仍认为在放这一首）。
    @discardableResult
    private func switchSeparatedTrack(kind: String, url: String) -> Bool {
        guard item != nil, let baseUrl = currentUrl, let key = currentSongKey else { return false }
        guard URL(string: url) != nil else { return false }
        let positionMs = currentPositionMs()
        let shouldPlay = playIntent
        let token = currentSourceToken
        let title = nowPlayingTitle
        let artist = nowPlayingArtist
        let album = nowPlayingAlbum
        let artworkSource = nowPlayingArtworkSource
        let failure = loadMedia(
            rawUrl: url, startMs: positionMs > 0 ? positionMs : nil, requestedRepeat: nil,
            songKey: key, sourceToken: token, title: title, artist: artist, album: album,
            artworkUrl: artworkSource, playWhenReady: shouldPlay
        )
        guard failure == nil else { return false }
        // loadMedia 把 actual url 记成了 currentUrl 并写进队列；这里恢复对外的原曲地址。
        currentUrl = baseUrl
        FoliaPlaybackQueue.shared.noteLoaded(songKey: key, url: baseUrl)
        FoliaSeparationStore.shared.currentTrack = kind
        return true
    }

    private func emitInstrumentalEvent() {
        let store = FoliaSeparationStore.shared
        var payload: [String: Any] = ["state": store.status, "percent": Double(store.percent)]
        if let key = currentSongKey, !key.isEmpty { payload["songKey"] = key }
        notifyListeners("instrumental", data: payload)
    }

    // MARK: - 音频会话中断（来电 / 其它 App 抢占）

    private func setupAudioSessionObservers() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            self?.handleInterruption(notification)
        }
    }

    /// 中断开始：暂停并如实发 paused（清掉播放意图）；中断结束且系统建议恢复时接着播。
    private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            interruptedWasPlaying = playIntent
            guard player != nil else { return }
            // 先清意图再 pause：随后的 KVO paused 就不会再发一条。
            playIntent = false
            isBuffering = false
            player?.pause()
            emit("paused", playing: false, buffering: false)
        case .ended:
            let wasPlaying = interruptedWasPlaying
            interruptedWasPlaying = false
            guard wasPlaying, player != nil, item?.status == .readyToPlay else { return }
            let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            if AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume) {
                remotePlay()
            }
        @unknown default:
            break
        }
    }

    // MARK: - 音频链路诊断

    @objc public func getAudioPipelineDiagnostics(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            let players = (self?.player != nil) ? 1 : 0
            let tap = FoliaAudioDSP.shared.tapFormat()
            let flags = FoliaAudioDSP.shared.stateFlags()
            let dspActive = flags.equalizer || flags.spectrum
            call.resolve([
                "players": players,
                "inputSampleRate": tap.sampleRate,
                "inputChannels": tap.channels,
                "inputPcm": tap.sampleRate > 0 ? "32-bit float" : "",
                "inputMime": "",
                "inputBitrateKbps": 0,
                "inputCodecs": "",
                "trackSampleRate": tap.sampleRate,
                "trackChannels": tap.channels,
                "trackPcm": tap.sampleRate > 0 ? "32-bit float" : "",
                "trackBufferMs": 0,
                "trackTunneling": false,
                "trackOffload": false,
                "underrunCount": 0,
                "underrunBytes": 0,
                "sinkErrorCount": 0,
                "lastSinkError": "",
                "dspActive": dspActive,
                "dspFrames": 0,
                "dspPassthroughFrames": 0,
                "dspBypassCount": 0,
                "dspBlockCount": 0,
                "dspCostP50Us": 0,
                "dspCostP99Us": 0,
                "dspLoadPercent": 0,
                "positionTicks": 0,
                "cpuMs": 0,
                "cpuCores": 0,
                "batteryPercent": -1,
                "batteryCurrentMa": 0,
                "interactive": UIApplication.shared.applicationState == .active,
                "verdict": "iOS AVPlayer + MTAudioProcessingTap：EQ（\(flags.equalizer ? "开" : "关")）/ 频谱（\(flags.spectrum ? "开" : "关")）在 tap 内执行；采样率 / 声道是 tap 拿到的 PCM 格式。其余 Android AudioTrack 指标不适用。"
            ])
        }
    }
}
