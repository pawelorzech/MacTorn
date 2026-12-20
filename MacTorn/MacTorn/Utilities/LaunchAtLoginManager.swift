import Foundation
import Observation
import ServiceManagement
import os.log

private let logger = Logger(subsystem: TornConstants.logSubsystem, category: "LaunchAtLoginManager")

@MainActor
@Observable
final class LaunchAtLoginManager {
    var isEnabled: Bool = false
    var errorMessage: String?

    @ObservationIgnored private let statusReader: @Sendable () -> SMAppService.Status
    @ObservationIgnored private let registerService: () throws -> Void
    @ObservationIgnored private let unregisterService: () throws -> Void
    @ObservationIgnored private var statusGeneration: UInt64 = 0

    init(
        statusReader: @escaping @Sendable () -> SMAppService.Status = { SMAppService.mainApp.status },
        register: @escaping () throws -> Void = { try SMAppService.mainApp.register() },
        unregister: @escaping () throws -> Void = { try SMAppService.mainApp.unregister() }
    ) {
        self.statusReader = statusReader
        self.registerService = register
        self.unregisterService = unregister
    }

    func updateStatus() {
        statusGeneration &+= 1
        isEnabled = statusReader() == .enabled
    }

    func refreshStatus() async {
        guard !Task.isCancelled else { return }
        statusGeneration &+= 1
        let generation = statusGeneration
        let reader = statusReader
        let status = await Task.detached(priority: .userInitiated) {
            reader()
        }.value
        guard !Task.isCancelled, statusGeneration == generation else { return }
        isEnabled = status == .enabled
    }

    func toggle() {
        statusGeneration &+= 1
        do {
            if isEnabled {
                try unregisterService()
            } else {
                try registerService()
            }
            errorMessage = nil
            updateStatus()
        } catch {
            logger.error("Launch at Login error: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }
}
