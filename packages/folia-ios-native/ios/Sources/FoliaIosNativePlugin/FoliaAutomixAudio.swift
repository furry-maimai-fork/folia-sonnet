import Foundation
import AVFoundation

// 当前文件：iOS 本地大模型推理的音频解码（本地路径 / file:// / http(s) -> 目标采样率 PCM）。
// 对应 Android 的 TrackPcmDecoder：节拍用 22050Hz 单声道，SCNet 用 44100Hz 双声道。

enum FoliaAutomixAudioError: LocalizedError {
    case invalidURL(String)
    case downloadFailed(String)
    case unsupportedSource(String)
    case emptyAudio
    case decoder(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidURL(let value): return "无效的音频地址: \(value)"
        case .downloadFailed(let value): return "下载音频失败: \(value)"
        case .unsupportedSource(let value): return "不支持的音频地址: \(value)"
        case .emptyAudio: return "音频是空的"
        case .decoder(let value): return "解码音频失败: \(value)"
        case .cancelled: return "已取消"
        }
    }
}

struct FoliaPcmResult {
    let left: [Float]
    let right: [Float]?
    let sampleRate: Int

    var frames: Int { left.count }
}

enum FoliaAutomixAudio {
    static let beatRate = 22050
    static let stemRate = 44100

    /// 解码一段音频到目标采样率。`seconds` 为 nil 时最多解 `maxSeconds` 秒。
    static func decode(
        url rawURL: String,
        targetRate: Int,
        stereo: Bool,
        maxSeconds: Double = 480,
        fromSeconds: Double = 0,
        seconds: Double? = nil,
        progress: ((Double) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> FoliaPcmResult {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw FoliaAutomixAudioError.invalidURL(rawURL) }
        let (localURL, temporary) = try resolveLocalURL(trimmed)
        defer {
            if temporary { try? FileManager.default.removeItem(at: localURL) }
        }

        let file: AVAudioFile
        do {
            file = try AVAudioFile(
                forReading: localURL,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        } catch {
            throw FoliaAutomixAudioError.decoder(error.localizedDescription)
        }

        let inputFormat = file.processingFormat
        let sourceRate = inputFormat.sampleRate
        let sourceChannels = Int(inputFormat.channelCount)
        guard sourceRate > 0, sourceChannels > 0 else {
            throw FoliaAutomixAudioError.decoder("音频格式无效")
        }

        let requestedStart = AVAudioFramePosition(max(0, fromSeconds) * sourceRate)
        let startFrame = min(max(0, requestedStart), file.length)
        if startFrame > 0 { file.framePosition = startFrame }
        let remainingFrames = max(0, file.length - startFrame)
        let capSeconds: Double
        if let seconds = seconds {
            capSeconds = max(0, seconds)
        } else {
            capSeconds = max(0, maxSeconds)
        }
        let framesToRead = min(remainingFrames, AVAudioFramePosition(capSeconds * sourceRate))
        guard framesToRead > 0 else { throw FoliaAutomixAudioError.emptyAudio }

        let convertedChannels: AVAudioChannelCount = sourceChannels == 1 ? 1 : 2
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(targetRate),
            channels: convertedChannels,
            interleaved: false
        ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw FoliaAutomixAudioError.decoder("无法创建音频转换器")
        }

        let inputCapacity: AVAudioFrameCount = 32768
        let estimatedOutput = Int(Double(inputCapacity) * Double(targetRate) / sourceRate) + 4096
        let outputCapacity: AVAudioFrameCount = AVAudioFrameCount(max(8192, estimatedOutput))
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: inputCapacity),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputCapacity) else {
            throw FoliaAutomixAudioError.decoder("无法分配解码缓冲")
        }

        let estimatedTotal = Int(Double(framesToRead) * Double(targetRate) / sourceRate) + 1024
        var left: [Float] = []
        var right: [Float] = []
        left.reserveCapacity(estimatedTotal)
        if stereo { right.reserveCapacity(estimatedTotal) }

        var framesRead: AVAudioFramePosition = 0
        var inputDone = false
        var readError: Error?
        var dryRounds = 0

        while true {
            if isCancelled?() == true { throw FoliaAutomixAudioError.cancelled }
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { requested, outStatus in
                if inputDone {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let remaining = framesToRead - framesRead
                if remaining <= 0 {
                    inputDone = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                inputBuffer.frameLength = 0
                let wantFrames = AVAudioFramePosition(min(
                    remaining,
                    AVAudioFramePosition(inputBuffer.frameCapacity),
                    AVAudioFramePosition(max(1, requested))
                ))
                do {
                    try file.read(into: inputBuffer, frameCount: AVAudioFrameCount(wantFrames))
                } catch {
                    readError = error
                    inputDone = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if inputBuffer.frameLength == 0 {
                    inputDone = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                framesRead += AVAudioFramePosition(inputBuffer.frameLength)
                outStatus.pointee = .haveData
                return inputBuffer
            }
            if let readError = readError {
                throw FoliaAutomixAudioError.decoder(readError.localizedDescription)
            }
            if let conversionError = conversionError {
                throw FoliaAutomixAudioError.decoder(conversionError.localizedDescription)
            }
            if status == .error {
                throw FoliaAutomixAudioError.decoder("音频转换失败")
            }

            let produced = Int(outputBuffer.frameLength)
            if produced > 0, let channels = outputBuffer.floatChannelData {
                let leftPointer = channels[0]
                if stereo {
                    if convertedChannels == 1 {
                        let start = left.count
                        left.append(contentsOf: UnsafeBufferPointer(start: leftPointer, count: produced))
                        right.append(contentsOf: left[start..<(start + produced)])
                    } else {
                        left.append(contentsOf: UnsafeBufferPointer(start: leftPointer, count: produced))
                        right.append(contentsOf: UnsafeBufferPointer(start: channels[1], count: produced))
                    }
                } else {
                    if convertedChannels == 1 {
                        left.append(contentsOf: UnsafeBufferPointer(start: leftPointer, count: produced))
                    } else {
                        let rightPointer = channels[1]
                        for index in 0..<produced {
                            left.append((leftPointer[index] + rightPointer[index]) * 0.5)
                        }
                    }
                }
            }
            if framesToRead > 0 {
                progress?(min(1.0, max(0.0, Double(framesRead) / Double(framesToRead))))
            }
            if status == .endOfStream || (inputDone && produced == 0) { break }
            if status == .inputRanDry && produced == 0 {
                dryRounds += 1
                if dryRounds > 16 { throw FoliaAutomixAudioError.decoder("音频转换长时间没有输出") }
            } else {
                dryRounds = 0
            }
        }

        guard !left.isEmpty else { throw FoliaAutomixAudioError.emptyAudio }
        return FoliaPcmResult(
            left: left,
            right: stereo ? right : nil,
            sampleRate: targetRate
        )
    }

    private static func resolveLocalURL(_ raw: String) throws -> (URL, Bool) {
        let lower = raw.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let remote = URL(string: raw) else {
                throw FoliaAutomixAudioError.invalidURL(raw)
            }
            let ext = remote.pathExtension.isEmpty ? "audio" : remote.pathExtension
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("folia-automix-\(UUID().uuidString)")
                .appendingPathExtension(ext)
            try download(remote, to: destination)
            return (destination, true)
        }
        if lower.hasPrefix("file://") {
            guard let url = URL(string: raw) else {
                throw FoliaAutomixAudioError.invalidURL(raw)
            }
            return (url, false)
        }
        if raw.hasPrefix("/") {
            return (URL(fileURLWithPath: raw), false)
        }
        if let url = URL(string: raw), url.scheme != nil {
            throw FoliaAutomixAudioError.unsupportedSource(raw)
        }
        return (URL(fileURLWithPath: raw), false)
    }

    /// 把远端音频下载到临时文件：AVAudioFile 只接受本地文件。
    private static func download(_ remote: URL, to destination: URL) throws {
        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var failure: String?
        var statusCode = 0

        let task = URLSession.shared.downloadTask(with: remote) { temporaryURL, response, error in
            defer { semaphore.signal() }
            if let error = error {
                lock.lock(); failure = error.localizedDescription; lock.unlock()
                return
            }
            if let http = response as? HTTPURLResponse {
                lock.lock(); statusCode = http.statusCode; lock.unlock()
                guard (200..<300).contains(http.statusCode) else { return }
            }
            guard let temporaryURL = temporaryURL else {
                lock.lock(); failure = "服务器没有返回音频"; lock.unlock()
                return
            }
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: temporaryURL, to: destination)
            } catch {
                lock.lock(); failure = error.localizedDescription; lock.unlock()
            }
        }
        task.resume()
        semaphore.wait()

        lock.lock()
        let storedFailure = failure
        let storedStatus = statusCode
        lock.unlock()
        if let storedFailure = storedFailure {
            throw FoliaAutomixAudioError.downloadFailed(storedFailure)
        }
        if storedStatus != 0 && !(200..<300).contains(storedStatus) {
            throw FoliaAutomixAudioError.downloadFailed("HTTP \(storedStatus)")
        }
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw FoliaAutomixAudioError.downloadFailed("下载结果为空")
        }
    }
}
