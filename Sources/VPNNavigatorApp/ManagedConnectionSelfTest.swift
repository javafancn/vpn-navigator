#if VPNNAV_LOCAL_TEST
import Foundation
import Darwin
import VPNNavigatorCore

/// Installed disposable CI only. Calls the same import, selection, connection
/// and live-switch actions as the UI, with an isolated profile library.
@MainActor
enum ManagedConnectionSelfTest {
    struct Request: Decodable {
        let profilePath: String
        let rulesPath: String
        let reportPath: String
        let mode: RoutingMode
        let customRules: [CustomRouteRule]
        let switchRoundTrip: Bool
        let expectStartupFailure: Bool?
        let disconnectRoundTrip: Bool?
        let switchProfile: Bool?
    }
    static func run() async throws {
        guard BuildChannel.isLocal, ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
              let index = CommandLine.arguments.firstIndex(of: "--vpnnav-local-managed-connect"),
              CommandLine.arguments.count == index + 2,
              let approval = try? LocalInstallation.load(), LocalInstallation.selfMatches([.app], approval: approval) else { throw Failure.check("approved installed app and CI arguments") }
        let request = try JSONDecoder().decode(Request.self, from: ProfileFileIO.read(URL(fileURLWithPath: CommandLine.arguments[index + 1]), maximumBytes: 64_000))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vpnnav-managed-app-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let defaults = UserDefaults(suiteName: root.lastPathComponent) else { throw Failure.check("isolated preferences") }
        defer {
            defaults.removePersistentDomain(forName: root.lastPathComponent)
            try? FileManager.default.removeItem(at: root)
        }
        let rulesRoot = root.appendingPathComponent("Rules")
        let model = AppModel(backgroundServiceDefaults: defaults, profileStoreRoot: root.appendingPathComponent("Profiles"), libraryDefaults: defaults, smartDefaults: defaults, routingRuleCacheRoot: rulesRoot)
        await model.load()
        guard model.rules != nil, model.message == nil else { throw Failure.check("bundled rule bootstrap: " + (model.message ?? "missing rules")) }
        await model.refreshConnectionStatus()
        guard model.sessionState == .disconnected else { throw Failure.check("initial disconnected session: " + model.connectionStatus) }
        await model.importFile(URL(fileURLWithPath: request.profilePath))
        guard let profile = model.profiles.first, let result = model.importResults.first,
              case .imported(let importedID) = result.status, importedID == profile.id else { throw Failure.check("profile import: " + (model.message ?? "no result")) }
        model.clearImportReport()
        // The normal single-file import shows a success message. Acknowledge
        // that message exactly as a user does; verify the structured result.
        model.message = nil
        model.selectedID = profile.id
        // Bootstrap was checked above. Replace only this disposable cache with
        // the fixture so production's pre-connect cache reload reads it too.
        let fixtureRules = try RuleSet(text: String(decoding: ProfileFileIO.read(URL(fileURLWithPath: request.rulesPath)), as: UTF8.self))
        try FileManager.default.removeItem(at: rulesRoot.appendingPathComponent("routing-rules.json"))
        try await RuleUpdater(folder: rulesRoot).commit(fixtureRules)
        model.rules = fixtureRules
        model.killSwitch = false
        model.requireDualStack = false
        model.reconnectOriginal = false
        model.rememberCredentials = false
        // Zero is the normal preference: the application resolves it to 60 seconds.
        model.connectionTimeout = 0
        guard model.sessionPreferences.connectionTimeout == 60 else { throw Failure.check("default connection timeout") }
        if let problem = await model.saveCustomRules(for: profile.id, original: [], draft: request.customRules) { throw Failure.check("save direct exceptions: " + problem) }
        await model.setMode(request.mode, for: profile.id)
        guard model.selected?.mode == request.mode, model.message == nil else { throw Failure.check("persist routing mode: " + (model.message ?? "mode mismatch")) }
        let started = ProcessInfo.processInfo.systemUptime
        await model.connectSelected()
        if request.expectStartupFailure == true {
            let observed = await HelperClient.shared.sessionReport()
            print("Startup failure observation: state=" + (observed?.state.rawValue ?? "unavailable") +
                " category=" + (observed?.failureCode?.rawValue ?? "none") +
                " recovery=" + String(observed?.requiresNetworkRecovery ?? true))
            guard let message = model.message, message.hasPrefix("ERROR:"), message.contains("OpenVPN"),
                  !message.contains("management socket is unavailable"),
                  let report = observed, report.state == .failed,
                  report.failureCode == .configuration, report.activeProfileID == nil,
                  !report.requiresNetworkRecovery, !report.firewallActive,
                  ProcessInfo.processInfo.systemUptime - started < 15 else {
                throw Failure.check("early startup failure classification and cleanup")
            }
            try ProfileFileIO.write(JSONEncoder().encode(report), to: URL(fileURLWithPath: request.reportPath))
            print("PASS: real engine early startup failure is classified and cleaned in " + request.mode.rawValue)
            return
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 180
        while !model.connected && ProcessInfo.processInfo.systemUptime < deadline {
            await model.refreshConnectionStatus()
            if let message = model.message {
                // Inputs/certificates here are exclusively synthetic CI values.
                print("Managed application connection failed: " + message)
                throw Failure.check("connection request")
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        guard model.connected else { throw Failure.check("connection deadline") }
        print("METRIC: connection mode=\(request.mode.rawValue) seconds=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - started))")
        if let timings = await HelperClient.shared.sessionReport()?.connectionTimings {
            print("METRIC: connection stages " + String(decoding: try JSONEncoder().encode(timings), as: UTF8.self))
        }
        try await verify(model, mode: request.mode)
        if request.switchRoundTrip {
            guard request.mode != .original else { throw Failure.check("live switching requires managed mode") }
            let other: RoutingMode = request.mode == .fullVPN ? .chinaDirect : .fullVPN
            await model.setMode(other, for: profile.id)
            try await verify(model, mode: other)
            await model.setMode(request.mode, for: profile.id)
            try await verify(model, mode: request.mode)
            print("PASS: real application live routing mode round trip preserves the TLS session and validated kernel routes.")
        }
        if request.disconnectRoundTrip == true {
            var finished = false
            let stop = Task { await model.disconnect(); finished = true }
            while !finished {
                await model.refreshConnectionStatus()
                guard model.sessionState != .failed, model.message == nil else { throw Failure.check("manual disconnect presented a false error") }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            await stop.value
            guard model.sessionState == .disconnected, !model.networkRecoveryRequired, !model.firewallRecoveryRequired, model.message == nil else { throw Failure.check("manual disconnect recovery receipt") }
            await model.connectSelected()
            try await verify(model, mode: request.mode)
            print("PASS: real manual Disconnect stays in stopping during route recovery, then reconnects cleanly without an error banner.")
        }
        if request.switchProfile == true {
            guard let previous = model.quickAccessSession, previous.profileID == profile.id,
                  let previouslyActive = await HelperClient.shared.sessionReport(), previous.matches(previouslyActive) else {
                throw Failure.check("verified profile A session")
            }
            let targetFile = root.appendingPathComponent("Profile-B.ovpn")
            let source = try ProfileFileIO.read(URL(fileURLWithPath: request.profilePath))
            try ProfileFileIO.write(source, to: targetFile)
            await model.importFile(targetFile)
            guard let result = model.importResults.first, case .imported(let targetID) = result.status,
                  targetID != profile.id, model.selectedID == targetID else { throw Failure.check("profile B import") }
            model.clearImportReport()
            model.message = nil
            if let problem = await model.saveCustomRules(for: targetID, original: [], draft: request.customRules) {
                throw Failure.check("profile B custom rules: " + problem)
            }
            await model.setMode(request.mode, for: targetID)
            guard model.selected?.mode == request.mode, model.quickAccessSession == previous, model.message == nil else {
                throw Failure.check("prepare profile B beside active profile A")
            }
            await model.switchToSelected(expectedSession: previous)
            try await verify(model, mode: request.mode)
            guard let next = model.quickAccessSession, next.profileID == targetID, next.attemptID != previous.attemptID,
                  let active = await HelperClient.shared.sessionReport(), next.matches(active),
                  active.customRuleDigest == previouslyActive.customRuleDigest,
                  active.customRuleCount == previouslyActive.customRuleCount else {
                throw Failure.check("verified profile B session and route plan")
            }
            print("PASS: installed application replaced profile A with profile B and verified a new TLS attempt with the expected route plan.")
        }
        guard let report = await HelperClient.shared.sessionReport(), report.state == .connected,
              report.routingMode == request.mode, !report.requiresNetworkRecovery else { throw Failure.check("final authenticated session report") }
        try ProfileFileIO.write(JSONEncoder().encode(report), to: URL(fileURLWithPath: request.reportPath))
        print("PASS: installed application imports and directly connects in " + request.mode.rawValue + "; remains connected across the network watchdog.")
    }
    private static func verify(_ model: AppModel, mode: RoutingMode) async throws {
        // Cross at least one real watchdog tick; a transient CONNECTED receipt
        // before route/network verification is insufficient.
        try await Task.sleep(nanoseconds: 6_000_000_000)
        await model.refreshConnectionStatus()
        guard model.connected, model.activeRoutingMode == mode, !model.networkRecoveryRequired,
              !model.firewallRecoveryRequired, model.message == nil else {
            print("Managed application stability check failed: " + (model.message ?? model.connectionStatus))
            throw Failure.check("watchdog stability")
        }
    }
    enum Failure: Error, LocalizedError {
        case check(String)
        var errorDescription: String? {
            switch self { case .check(let stage): return "Managed connection fixture failed at " + stage }
        }
    }
}
#endif
