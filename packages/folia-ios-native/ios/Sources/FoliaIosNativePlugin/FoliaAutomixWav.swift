import Foundation

// 当前文件：iOS 本地推理结果的 WAV 写出（16bit PCM）与桥接用 Float32/base64 编解码。

enum FoliaAutomixWav {
    static let sampleRate = 44100

    /// 16bit 立体声 PCM WAV 的 44 字节头。
    static func header(frames: Int, sampleRate: Int = sampleRate, channels: Int = 2) -> Data {
        let bytesPerSample = 2
        let blockAlign = channels * bytesPerSample
        let dataSize = frames * blockAlign
        var data = Data()
        data.reserveCapacity(44)
        data.append(contentsOf: Array("RIFF".utf8))
        appendUInt32LE(UInt32(36 + dataSize), to: &data)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        appendUInt32LE(16, to: &data)
        appendUInt16LE(1, to: &data)
        appendUInt16LE(UInt16(channels), to: &data)
        appendUInt32LE(UInt32(sampleRate), to: &data)
        appendUInt32LE(UInt32(sampleRate * blockAlign), to: &data)
        appendUInt16LE(UInt16(blockAlign), to: &data)
        appendUInt16LE(UInt16(bytesPerSample * 8), to: &data)
        data.append(contentsOf: Array("data".utf8))
        appendUInt32LE(UInt32(dataSize), to: &data)
        return data
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func pcm16(_ sample: Float) -> Int16 {
        guard sample.isFinite else { return 0 }
        let scaled = Double(sample) * 32767.0
        let clamped = Swift.max(-32768.0, Swift.min(32767.0, scaled))
        return Int16(clamped)
    }

    /// 逐帧交织的清唱 PCM16 数据（不含 WAV 头）。
    static func vocalPCM16(
        vocalLeft: UnsafePointer<Float>,
        vocalRight: UnsafePointer<Float>,
        count: Int
    ) -> Data {
        var samples = [Int16](repeating: 0, count: max(0, count) * 2)
        samples.withUnsafeMutableBufferPointer { destination in
            for index in 0..<count {
                destination[index * 2] = pcm16(vocalLeft[index]).littleEndian
                destination[index * 2 + 1] = pcm16(vocalRight[index]).littleEndian
            }
        }
        return samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return Data() }
            return Data(bytes: base, count: buffer.count * MemoryLayout<Int16>.size)
        }
    }

    /// 伴奏 = 原曲 − 清唱，与 Android InstrumentalBuilder.mixMinusVocals 一致。
    static func instrumentalPCM16(
        mixLeft: UnsafePointer<Float>,
        mixRight: UnsafePointer<Float>,
        vocalLeft: UnsafePointer<Float>,
        vocalRight: UnsafePointer<Float>,
        count: Int
    ) -> Data {
        var samples = [Int16](repeating: 0, count: max(0, count) * 2)
        samples.withUnsafeMutableBufferPointer { destination in
            for index in 0..<count {
                destination[index * 2] = pcm16(mixLeft[index] - vocalLeft[index]).littleEndian
                destination[index * 2 + 1] = pcm16(mixRight[index] - vocalRight[index]).littleEndian
            }
        }
        return samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return Data() }
            return Data(bytes: base, count: buffer.count * MemoryLayout<Int16>.size)
        }
    }
}

/// float32 小端数组 → base64（与 Android encodeFloats / JS decodeChunk 对齐）。
func foliaEncodeFloats(_ pointer: UnsafePointer<Float>?, count: Int) -> String {
    guard let pointer = pointer, count > 0 else { return "" }
    let data = Data(bytes: pointer, count: count * MemoryLayout<Float>.size)
    return data.base64EncodedString()
}

/// base64 → float32 小端数组；长度不是 4 的倍数时抛错。
func foliaDecodeFloats(_ encoded: String) throws -> [Float] {
    guard !encoded.isEmpty, let data = Data(base64Encoded: encoded), !data.isEmpty,
          data.count % MemoryLayout<Float>.size == 0 else {
        throw FoliaAutomixAudioError.decoder("样本不是 float32 数组")
    }
    let byteCount = data.count
    return data.withUnsafeBytes { raw -> [Float] in
        guard let base = raw.baseAddress else { return [] }
        let count = byteCount / MemoryLayout<Float>.size
        var output = [Float](repeating: 0, count: count)
        output.withUnsafeMutableBytes { destination in
            for index in 0..<count {
                let value = base.loadUnaligned(
                    fromByteOffset: index * MemoryLayout<Float>.size,
                    as: UInt32.self
                )
                destination.storeBytes(
                    of: Float(bitPattern: UInt32(littleEndian: value)),
                    toByteOffset: index * MemoryLayout<Float>.size,
                    as: Float.self
                )
            }
        }
        return output
    }
}
