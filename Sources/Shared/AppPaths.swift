import Darwin
import Foundation

// The main application supplies its own container and owns the workers' entire lifetime.
enum AppPaths {
    private static func directory(_ key: String) -> URL {
        guard let path = ProcessInfo.processInfo.environment[key], path.hasPrefix("/") else {
            FileHandle.standardError.write(Data("缺少主应用的运行目录配置。\n".utf8))
            exit(64)
        }
        return URL(fileURLWithPath:path,isDirectory:true).standardizedFileURL
    }
    static let support = directory("IPADUSE_APP_SUPPORT")
    static let run = support.appendingPathComponent("run",isDirectory:true)
    static let logs = directory("IPADUSE_APP_LOGS")
    static let bundle = directory("IPADUSE_APP_BUNDLE")
    static let resources = bundle.appendingPathComponent("Contents/Resources",isDirectory:true)

    // All workers launch in run. AF_UNIX's small sun_path therefore never contains the user's home path.
    static func socketName(_ absolute: String) throws -> String {
        let root = run.path + "/"
        let cwd = FileManager.default.currentDirectoryPath
        guard absolute.hasPrefix(root), cwd == run.path || cwd == run.resolvingSymlinksInPath().path else {
            throw NSError(domain:NSPOSIXErrorDomain,code:Int(EINVAL),
                          userInfo:[NSLocalizedDescriptionKey:"本地连接目录与主应用不一致。"])
        }
        return String(absolute.dropFirst(root.count))
    }

    private static var parentWatch: DispatchSourceProcess?
    static func watchParent() {
        guard let value = ProcessInfo.processInfo.environment["IPADUSE_APP_PARENT_PID"], let parent = Int32(value),
              parent > 1, getppid() == parent else { exit(64) }
        let watch = DispatchSource.makeProcessSource(identifier:parent,eventMask:.exit,queue:.global())
        watch.setEventHandler { exit(0) }
        parentWatch = watch
        watch.resume()
        // Cover parent termination between reading its PID and arming the source.
        if getppid() != parent { exit(0) }
    }
}

@_cdecl("IPadWatchApplicationParent")
func watchApplicationParent() { AppPaths.watchParent() }
