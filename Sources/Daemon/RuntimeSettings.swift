import CoreFoundation
import Darwin
import Foundation

final class RuntimeSettings {
    static let defaults = ["downMs":12, "upMs":9, "clickMs":15, "minMs":80, "maxMs":1200,
                           "frameGapMs":60, "lumaDelta":8, "changedPermille":5, "iphoneIdleSeconds":30,
                           "ipadCaptureIdleSeconds":5, "previewActions":1]
    static let shared = RuntimeSettings(directory:AppPaths.run)
    private let directory: URL
    private let guardLock = NSLock()
    private var values = defaults
    private var loadError: Error?

    init(directory: URL) {
        self.directory = directory
        do { values = try load() }
        catch { loadError = error }
    }

    var current: [String:Int] { guardLock.withLock { values } }

    private func merged(_ updates: Object, into previous: [String:Int]) throws -> [String:Int] {
        var result = previous
        for (key, val) in updates {
            let range: ClosedRange<Int>
            switch key {
            case "downMs","upMs","clickMs": range = 0...1000
            case "minMs","maxMs": range = 0...60000
            case "iphoneIdleSeconds","ipadCaptureIdleSeconds": range = 1...3600
            case "previewActions": range = 0...1
            case "frameGapMs": range = 1...60000
            case "lumaDelta": range = 0...255
            case "changedPermille": range = 0...999
            default: throw ServiceError("invalid_argument","未知运行时配置项「\(key)」。")
            }
            guard let num = val as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(),
                  let n = Int(exactly:num.doubleValue), range.contains(n) else {
                throw ServiceError("invalid_argument","配置项「\(key)」须为允许范围内的整数。")
            }
            result[key] = n
        }
        guard result["minMs"]! <= result["maxMs"]! else { throw ServiceError("invalid_argument","稳定检测最短等待不能大于最长等待。") }
        return result
    }

    private var file: URL { directory.appendingPathComponent("input-timing.json") }

    private func load() throws -> [String:Int] {
        do {
            let data = try Data(contentsOf:file)
            guard let dict = try JSONSerialization.jsonObject(with:data) as? Object else {
                throw ServiceError("invalid_config","配置文件应为 JSON 对象。")
            }
            return try merged(dict, into:Self.defaults)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return Self.defaults
        }
    }

    func configure(_ updates: Object) throws -> Object {
        try guardLock.withLock {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            let lockFile = directory.appendingPathComponent("configuration.lock").path
            let fd = open(lockFile, O_NOFOLLOW|O_CREAT|O_RDWR|O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw ServiceError("config_io","无法打开配置锁。") }
            defer { close(fd) }
            guard flock(fd, LOCK_EX) == 0 else { throw ServiceError("config_io","无法锁定配置文件。") }
            let old = try load()
            let proposed = try merged(updates, into:old)
            if !updates.isEmpty && proposed != old {
                let temp = directory.appendingPathComponent(".configuration-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at:temp) }
                let bytes = try JSONSerialization.data(withJSONObject:proposed,options:[.sortedKeys]) + Data([10])
                guard FileManager.default.createFile(atPath:temp.path, contents:nil, attributes:[.posixPermissions:0o600]) else {
                    throw ServiceError("config_io","无法创建临时配置。")
                }
                let output = try FileHandle(forWritingTo:temp)
                do { try output.write(contentsOf:bytes); try output.synchronize(); try output.close() }
                catch { try? output.close(); throw error }
                guard rename(temp.path, file.path) == 0 else { throw ServiceError("config_io","无法原子替换配置。") }
            }
            values = proposed
            loadError = nil
            return ["settings":proposed,"changed":proposed != old]
        }
    }

    func validated() throws -> [String:Int] {
        try guardLock.withLock {
            if let loadError { throw loadError }
            return values
        }
    }
}
