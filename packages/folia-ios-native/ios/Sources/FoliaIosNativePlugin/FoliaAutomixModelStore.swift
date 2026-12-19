import Foundation
import CryptoKit

// 当前文件：iOS 随包模型（App.app/automix-models/*.onnx）的路径、状态与校验。
// 与 Android 不同，iOS 包里就是真实文件，ONNX Runtime 直接读 bundle 路径，不需要拷到私有目录。

struct FoliaAutomixModelDescriptor {
    let name: String
    let file: String
    let bytes: Int
    let sha256: String
}

enum FoliaAutomixModelStore {
    static let models: [FoliaAutomixModelDescriptor] = [
        FoliaAutomixModelDescriptor(
            name: "beat_this",
            file: "beat_this.onnx",
            bytes: 83077778,
            sha256: "c5c1466e08abdb03fdeb50668a06f244b787d564c212490482231a9cfbe9ccbd"
        ),
        FoliaAutomixModelDescriptor(
            name: "scnet",
            file: "scnet.int8.onnx",
            bytes: 12900277,
            sha256: "98228931494151762a1c4ab1ec7899a894b1f81fd4a509921a9d2f9bacc50845"
        ),
    ]

    static func descriptor(for name: String) -> FoliaAutomixModelDescriptor? {
        models.first { $0.name == name }
    }

    static func modelDirectory() -> URL {
        if let resource = Bundle.main.resourceURL {
            return resource.appendingPathComponent("automix-models", isDirectory: true)
        }
        return Bundle.main.bundleURL.appendingPathComponent("automix-models", isDirectory: true)
    }

    static func bundledFile(for name: String) -> URL? {
        guard let entry = descriptor(for: name) else { return nil }
        let direct = modelDirectory().appendingPathComponent(entry.file)
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        let stem = (entry.file as NSString).deletingPathExtension
        let ext = (entry.file as NSString).pathExtension
        if let found = Bundle.main.url(forResource: stem, withExtension: ext, subdirectory: "automix-models") {
            return found
        }
        return nil
    }

    static func existingPath(for name: String) -> String? {
        guard let url = bundledFile(for: name) else { return nil }
        return url.path
    }

    static func size(of url: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let number = attributes?[.size] as? NSNumber
        return number?.intValue ?? 0
    }

    static func status() -> [String: Any] {
        var entries: [[String: Any]] = []
        for model in models {
            let url = bundledFile(for: model.name)
            let actualSize = url.map { size(of: $0) } ?? 0
            let ready = url != nil && actualSize == model.bytes
            var entry: [String: Any] = [
                "name": model.name,
                "supported": true,
                "bytes": model.bytes,
                "ready": ready,
            ]
            entry["path"] = url?.path ?? NSNull()
            entries.append(entry)
        }
        return [
            "models": entries,
            "dir": modelDirectory().path,
            "bundled": true,
        ]
    }

    /// 供推理/校验使用：文件必须在包里且大小正确。
    static func verifiedExistingFile(for name: String) throws -> URL {
        guard let entry = descriptor(for: name) else {
            throw FoliaAutomixAudioError.decoder("未知模型: \(name)")
        }
        guard let url = bundledFile(for: name) else {
            throw FoliaAutomixAudioError.decoder("\(name) 未随包内置")
        }
        let actual = size(of: url)
        guard actual == entry.bytes else {
            throw FoliaAutomixAudioError.decoder("\(name) 大小不符: \(actual) != \(entry.bytes)")
        }
        return url
    }

    static func verify(name: String) throws -> [String: Any] {
        guard let entry = descriptor(for: name) else {
            throw FoliaAutomixAudioError.decoder("未知模型: \(name)")
        }
        guard let url = bundledFile(for: name) else {
            throw FoliaAutomixAudioError.decoder("\(name) 还没落盘")
        }
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        let digest = SHA256.hash(data: data)
        let actual = digest.map { String(format: "%02x", $0) }.joined()
        return [
            "ok": actual == entry.sha256,
            "expected": entry.sha256,
            "actual": actual,
        ]
    }
}
