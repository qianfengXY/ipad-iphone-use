import Darwin
import Foundation

@main
struct CaptureCommand {
    static func main() {
        umask(0o077)
        AppPaths.watchParent()
        guard CommandLine.arguments.dropFirst().elementsEqual(["daemon"]) else { exit(64) }
        runIPadDaemon()
    }
}
