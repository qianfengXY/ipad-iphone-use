import ServiceManagement

@MainActor struct LoginItemControl {
    var status: () -> SMAppService.Status = { SMAppService.mainApp.status }
    var register: () throws -> Void = { try SMAppService.mainApp.register() }
    var unregister: () throws -> Void = { try SMAppService.mainApp.unregister() }

    // Only the user's menu action calls this. Reading status during app launch has no side effects.
    func toggle() throws {
        if [.enabled,.requiresApproval].contains(status()) { try unregister() }
        else { try register() }
    }
}
