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
// iOS 没有实现 Android 的 DSP 链路：EQ / 频谱 / 人声分离 / 音轨预拆 / 音频诊断的方法
// 在这里返回空结果或不支持，保证现有 JS 引擎调用时不会因为方法不存在而报错。
// 也没有后台播放、锁屏控制、原生队列（FoliaPlayback）——那些仍只在 Android 上存在。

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
    private var nowPlayingTitle: String = ""
    private var nowPlayingArtist: String = ""
    private var nowPlayingAlbum: String = ""
    private var nowPlayingArtworkUrl: String?
    private var nowPlayingArtwork: UIImage?
    private var nowPlayingArtworkSource: String?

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
            // 换源：先收掉旧媒体，旧的 KVO / 通知都不能再发事件。
            self.teardown(emitIdle: false)
            if let mode = requestedRepeat {
                self.repeatMode = min(max(mode, 0), 2)
            }
            self.currentUrl = rawUrl
            self.currentSongKey = songKey
            self.currentSourceToken = sourceToken
            self.nowPlayingTitle = title
            self.nowPlayingArtist = artist
            self.nowPlayingAlbum = album
            self.setNowPlayingArtwork(url: artworkUrl)
            self.setupRemoteCommandsIfNeeded()
            self.updateNowPlayingInfo()
            self.pendingStartMs = (startMs != nil && startMs! > 0) ? startMs : nil
            self.pendingSeekIsUser = false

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
            newPlayer.volume = self.volume

            self.player = newPlayer
            self.item = newItem

            self.itemStatusObservation = newItem.observe(\.status, options: [.new]) { [weak self] observed, _ in
                DispatchQueue.main.async { self?.handleItemStatus(observed) }
            }
            self.timeControlObservation = newPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
                DispatchQueue.main.async { self?.handleTimeControl(observed) }
            }
            self.endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: newItem,
                queue: .main
            ) { [weak self] notification in
                guard let observed = notification.object as? AVPlayerItem else { return }
                self?.handleEnded(observed)
            }
            self.failObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: newItem,
                queue: .main
            ) { [weak self] notification in
                guard let observed = notification.object as? AVPlayerItem else { return }
                let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                self?.handleFailure(observed, message: error?.localizedDescription ?? "Playback failed")
            }
            self.timeObserver = newPlayer.addPeriodicTimeObserver(
                forInterval: Self.positionInterval,
                queue: .main
            ) { [weak self] _ in
                guard let self = self, let current = self.player, current === newPlayer else { return }
                guard self.playIntent, self.isReady, current.timeControlStatus == .playing else { return }
                self.emit("position", playing: true, buffering: false)
            }

            call.resolve(["ok": true])
        }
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
        if repeatMode == 1 || repeatMode == 2 {
            // 单曲循环由播放器自己重播，不发 ended，否则 JS 会把队列推进到下一首。
            isBuffering = false
            pendingStartMs = nil
            pendingSeekIsUser = false
            // 回绕完成后 performSeek 会按仍为 true 的 playIntent 重新起播。
            performSeek(toMs: 0, emitSeeked: true)
            return
        }
        playIntent = false
        isBuffering = false
        player?.pause()
        emit("ended", positionMs: duration, durationMs: duration, playing: false, buffering: false)
    }

    private func handleFailure(_ observed: AVPlayerItem, message: String) {
        guard observed === item else { return }
        playIntent = false
        isBuffering = false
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
            DispatchQueue.main.async { self.emit("remoteNext", playing: self.currentPlaying(), buffering: self.isBuffering) }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async { self.emit("remotePrevious", playing: self.currentPlaying(), buffering: self.isBuffering) }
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

    // MARK: - Android 专属能力的空实现（不崩溃，返回中性值）

    @objc public func setEqualizer(_ call: CAPPluginCall) {
        guard call.getObject("settings") != nil else {
            call.reject("settings is required.")
            return
        }
        call.resolve(["applied": false, "active": false, "seq": 0])
    }

    @objc public func getEqualizerState(_ call: CAPPluginCall) {
        call.resolve(neutralEqualizerState())
    }

    @objc public func setSpectrumEnabled(_ call: CAPPluginCall) {
        // iOS 没有音频链路里的 FFT。明确拒绝一次，JS 的 nativeSpectrumBridge 会把这条路
        // 标记为不可用并退回它自己的兜底，而不是每帧都跨桥要一份空频谱。
        if call.getBool("enabled", false) {
            call.reject("Spectrum capture is not supported on iOS.", "UNSUPPORTED")
        } else {
            call.resolve()
        }
    }

    @objc public func setVocalCancelEnabled(_ call: CAPPluginCall) {
        call.resolve()
    }

    @objc public func setVocalOnlyEnabled(_ call: CAPPluginCall) {
        call.resolve()
    }

    @objc public func setVocalTrackMode(_ call: CAPPluginCall) {
        call.resolve()
    }

    @objc public func clearSeparationCache(_ call: CAPPluginCall) {
        call.resolve(["ok": true, "mode": "off", "usedCount": 0, "usedBytes": 0, "limitBytes": 0])
    }

    @objc public func prepareSongTracks(_ call: CAPPluginCall) {
        call.resolve(["ok": false])
    }

    @objc public func setPrebuildTracksEnabled(_ call: CAPPluginCall) {
        call.resolve()
    }

    @objc public func getInstrumentalState(_ call: CAPPluginCall) {
        call.resolve([
            "state": "idle",
            "percent": 0,
            "key": NSNull(),
            "forCurrent": true,
            "usedCount": 0,
            "usedBytes": 0,
            "limitBytes": 0,
            "mode": "off",
            "currentTrack": "original"
        ])
    }

    @objc public func getSpectrum(_ call: CAPPluginCall) {
        let bands: [Double] = []
        call.resolve(["bands": bands])
    }

    @objc public func getAudioPipelineDiagnostics(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            let players = (self?.player != nil) ? 1 : 0
            call.resolve([
                "players": players,
                "inputSampleRate": 0,
                "inputChannels": 0,
                "inputPcm": "",
                "inputMime": "",
                "inputBitrateKbps": 0,
                "inputCodecs": "",
                "trackSampleRate": 0,
                "trackChannels": 0,
                "trackPcm": "",
                "trackBufferMs": 0,
                "trackTunneling": false,
                "trackOffload": false,
                "underrunCount": 0,
                "underrunBytes": 0,
                "sinkErrorCount": 0,
                "lastSinkError": "",
                "dspActive": false,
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
                "verdict": "iOS AVPlayer：不经过 Android 的 AudioTrack / DSP 链路，EQ、频谱与诊断指标不适用。"
            ])
        }
    }

    /// 给 `getEqualizerState()` 的中性形状：与 TS 的 NativeEqualizerState 对齐、全部关闭。
    private func neutralEqualizerState() -> [String: Any] {
        let band: [String: Any] = [
            "enabled": false,
            "thresholdDb": -18.0,
            "ratio": 3.0,
            "attackMs": 10.0,
            "releaseMs": 200.0,
            "makeupDb": 0.0,
            "kneeDb": 6.0,
            "mix": 1.0
        ]
        let zeroGains = [Double](repeating: 0, count: 10)
        return [
            "seq": 0,
            "version": 2,
            "enabled": false,
            "gains": zeroGains,
            "eq": ["mode": "geq", "q": 1.0, "globalGainDb": 0.0],
            "effects": ["highpass": 20.0, "lowpass": 20000.0],
            "reverb": [
                "enabled": false,
                "preset": 0,
                "rt60": 1.8,
                "roomLevelDb": -12.0,
                "damping": 0.5,
                "preDelayMs": 0.0,
                "mix": 0.0,
                "tailOnPause": false
            ],
            "compressor": [
                "enabled": false,
                "bandCount": 4,
                "profile": 0,
                "crossovers": [200.0, 1000.0, 4000.0],
                "bands": [band, band, band, band]
            ],
            "postEq": ["enabled": false, "gains": zeroGains, "mode": "geq", "q": 1.0, "globalGainDb": 0.0],
            "stereo": ["enabled": false, "width": 1.0, "bassMonoHz": 0.0, "crossfeed": 0.0, "rotation": 0.0],
            "saturation": ["enabled": false, "mode": "tape", "driveDb": 0.0, "mix": 0.0, "outputDb": 0.0],
            "limiter": ["ceilingDb": 0.0, "releaseMs": 100.0],
            "glideMs": 15.0
        ]
    }
}
