import AppKit
import Foundation

umask(0o077)
MainActor.assumeIsolated {
    do {
        let installation = try AppInstallation.installed()
        let app = NSApplication.shared
        let delegate = MainMenu(installation:installation)
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    } catch {
        FileHandle.standardError.write(Data((error.localizedDescription+"\n").utf8))
        exit(1)
    }
}
