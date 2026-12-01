import CoreServices
import Foundation
import ServiceManagement

private let agentPlistName = "dev.yieldd.agent.plist"

struct LocalAgentService {
    let status: () -> SMAppService.Status
    let register: () throws -> Void
    let unregister: () async throws -> Void
    var refreshBundleRegistration: () throws -> Void = {}
}

func enableAgent(service: LocalAgentService) throws {
    switch service.status() {
    case .enabled, .requiresApproval: break
    case .notRegistered:
        do { try service.register() }
        catch { guard service.status() == .requiresApproval else { throw error } }
    case .notFound: throw AgentError.serviceNotFound
    @unknown default: throw AgentError.unknownStatus
    }
}

func disableAgent(service: LocalAgentService) async throws {
    switch service.status() {
    case .enabled, .requiresApproval, .notFound:
        do { try await service.unregister() }
        catch {
            let err = error as NSError
            guard err.domain == SMAppServiceErrorDomain && err.code == Int(kSMErrorJobNotFound) else { throw error }
        }
    case .notRegistered: break
    @unknown default: throw AgentError.unknownStatus
    }
}

func localAgentService() throws -> LocalAgentService {
    let bundleURL = Bundle.main.bundleURL
    let plistURL = bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/\(agentPlistName)")
    guard bundleURL.pathExtension == "app", FileManager.default.fileExists(atPath: plistURL.path) else {
        throw AgentError.notPackaged
    }
    let service = SMAppService.agent(plistName: agentPlistName)
    return LocalAgentService(
        status: { service.status },
        register: { try service.register() },
        unregister: { try await service.unregister() },
        refreshBundleRegistration: {
            let installed = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications", isDirectory: true).resolvingSymlinksInPath()
                .appendingPathComponent("yieldd.app", isDirectory: true)
            guard bundleURL.resolvingSymlinksInPath().path == installed.path else { throw AgentError.notInstalled }
            let status = LSRegisterURL(bundleURL as CFURL, true)
            guard status == noErr else { throw AgentError.bundleRegistration(status) }
        }
    )
}

func registrationStatusDescription(_ status: SMAppService.Status) -> String {
    switch status {
    case .notRegistered: "Local agent is not registered."
    case .enabled: "Local agent is enabled."
    case .requiresApproval: "Local agent requires approval in System Settings > General > Login Items & Extensions."
    case .notFound: "macOS could not resolve the local agent registration."
    @unknown default: "Local agent registration status is unknown."
    }
}

enum AgentError: Error, Equatable, LocalizedError {
    case notPackaged, notInstalled, connectedConfigurationRequired, configurationChanged, serviceNotFound, unknownStatus
    case bundleRegistration(OSStatus)

    var errorDescription: String? {
        switch self {
        case .connectedConfigurationRequired: "Run the installer to enroll this Mac."
        case .notPackaged: "Local agent commands must run from the packaged yieldd application."
        case .notInstalled: "Run the installer to enroll the app at ~/Applications/yieldd.app."
        case let .bundleRegistration(status): "Launch Services could not register the installed yieldd app (OSStatus \(status))."
        case .configurationChanged: "The local agent is already configured differently. Uninstall it before changing its configuration."
        case .serviceNotFound: "macOS could not locate the bundled dev.yieldd.agent login item."
        case .unknownStatus: "macOS returned an unknown local agent registration status."
        }
    }
}
