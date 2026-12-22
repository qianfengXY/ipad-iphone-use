import Foundation

/// Only the menu writes these settings. A missing or damaged file grants no access.
struct MacControlSettings {
    let support: URL
    var policy: URL { support.appendingPathComponent("mac-apps.json") }
    private var toggle: URL { support.appendingPathComponent("mac-control.json") }
    private struct Switch: Codable { let enabled: Bool }
    private struct Grants: Codable { let allowed: [String] }

    private static let denied = Set([
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.apple.systempreferences",
        "com.apple.keychainaccess", "com.apple.Passwords", "com.1password.1password", "com.bitwarden.desktop",
        "com.apple.SecurityAgent", "com.apple.loginwindow"
    ].map { $0.lowercased() })

    static func refused(_ bundle: String) -> Bool {
        bundle.isEmpty || denied.contains(bundle.lowercased())
    }
    var enabled: Bool {
        guard let bytes = try? Data(contentsOf:toggle) else { return false }
        return (try? JSONDecoder().decode(Switch.self,from:bytes))?.enabled == true
    }
    static func allowed(at path: URL) -> Set<String> {
        guard let bytes = try? Data(contentsOf:path),
              let grants = try? JSONDecoder().decode(Grants.self,from:bytes) else { return [] }
        return Set(grants.allowed.filter { !refused($0) })
    }
    func setEnabled(_ value: Bool) throws {
        try JSONEncoder().encode(Switch(enabled:value)).write(to:toggle,options:.atomic)
    }
    func setAllowed(_ bundle: String, _ value: Bool) throws {
        guard !Self.refused(bundle) else { return }
        var current = Self.allowed(at:policy)
        if value { current.insert(bundle) } else { current.remove(bundle) }
        try JSONEncoder().encode(Grants(allowed:current.sorted())).write(to:policy,options:.atomic)
    }
}
