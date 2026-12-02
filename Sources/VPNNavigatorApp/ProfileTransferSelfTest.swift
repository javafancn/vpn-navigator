import Foundation
import Combine
import AppKit
import UniformTypeIdentifiers
import VPNNavigatorCore

@MainActor
enum ProfileTransferSelfTest {
    // Public fixture certificate. No private key is needed for these model checks.
    static let ca = """
    -----BEGIN CERTIFICATE-----
    MIIBUTCB+KADAgECAgRq3gBwMAoGCCqGSM49BAMCMDExLzAtBgNVBAMMJlZQTiBO
    YXZpZ2F0b3Igc3ludGhldGljIGhlYWx0aCBmaXh0dXJlMB4XDTMwMDEwMTAwMDAw
    MFoXDTQwMDEwMTAwMDAwMFowMTEvMC0GA1UEAwwmVlBOIE5hdmlnYXRvciBzeW50
    aGV0aWMgaGVhbHRoIGZpeHR1cmUwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQw
    CnQ+jIx9QBN4yasfgydc09uTgeGed+/cu82t0/mcwTYq5HqTSF4qYq8Z1D+ZVlfz
    cEII4WxymLArFGJcx/RpMAoGCCqGSM49BAMCA0gAMEUCIQCvQtJSh4rfWP7beCqR
    kY3eO7rRc3/9MbvsyxwKqs8FWgIgDCVFMsyTMtVkAm/NjZMFqeseV4YriWS2iWz5
    4gHRHso=
    -----END CERTIFICATE-----
    """

    static func run() async throws {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { throw Failure.check }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vpnnav-transfer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = "client\ndev tun\nremote fixture.example 1194\n<ca>\n\(ProfileTransferSelfTest.ca)\n</ca>\nauth-user-pass\n"
        let first = root.appendingPathComponent("first.ovpn"), bad = root.appendingPathComponent("bad.ovpn"), second = root.appendingPathComponent("second.ovpn")
        try sample.write(to: first, atomically: true, encoding: .utf8)
        try "INVALID".write(to: bad, atomically: true, encoding: .utf8)
        try sample.write(to: second, atomically: true, encoding: .utf8)
        let model = AppModel(profileStoreRoot: root.appendingPathComponent("profiles"))
        var sawExitBlocked = false
        let observation = model.$importResults.sink { results in
            if !results.isEmpty && model.profileImportInProgress { sawExitBlocked = !model.canQuit }
        }
        await model.importFiles([first, bad, second])
        observation.cancel()
        guard sawExitBlocked, !model.profileImportInProgress, model.showingImportReport,
              model.importResults.count == 3, model.profiles.count == 2,
              model.importResults[1].status == .failed(.configuration(.unsupported(1, "INVALID"))) else { throw Failure.check }
        guard case .imported = model.importResults[0].status,
              case .imported = model.importResults[2].status else { throw Failure.check }
        model.clearImportReport()
        guard model.importResults.isEmpty, !model.showingImportReport else { throw Failure.check }
        let active = model.profiles[0].id
        model.activeProfileID = active
        model.connectionStatus = "connected: in-memory fixture only"
        let cancellation = model.$importResults.sink { results in
            if let first = results.first, case .imported = first.status { model.cancelProfileImport() }
        }
        await model.importFiles([first, root.appendingPathComponent("never-read.ovpn")])
        cancellation.cancel()
        guard model.profiles.count == 3, model.activeProfileID == active, model.connected,
              model.importResults.last?.status == .cancelled,
              !model.profileImportInProgress else { throw Failure.check }
        model.clearImportReport()
        try await checkNativeFileRequests(root: root, first: first, bad: bad, second: second)
        try await checkMaterialCompletionAndSwitch(root: root, valid: first)
        try await checkSwitchReadiness(root: root, oldFile: first)
        print("PASS: production import model preserves mixed results, blocks Quit during writes, cancels between files and leaves active session identity unchanged; no VPN requests.")
    }
    private static func checkNativeFileRequests(root: URL, first: URL, bad: URL, second: URL) async throws {
        let privateStore = root.appendingPathComponent("incoming-profiles")
        let incoming = AppModel(profileStoreRoot: privateStore)
        var mainRequests = 0
        incoming.quickAccess.openMainWindow = { mainRequests += 1 }
        incoming.showingSetup = true
        let lifecycle = ApplicationLifecycle()
        lifecycle.application(NSApplication.shared, open: [first, bad, second])
        lifecycle.model = incoming
        guard incoming.incomingProfiles.urls == [first, bad, second], !incoming.incomingPresentationReady,
              mainRequests == 1, !FileManager.default.fileExists(atPath: privateStore.path) else { throw Failure.check }
        incoming.showingSetup = false; incoming.showingAccountCredentials = true
        incoming.presentIncomingProfiles()
        guard !incoming.showingImportReport else { throw Failure.check }
        incoming.showingAccountCredentials = false; incoming.presentIncomingProfiles()
        guard incoming.reviewingIncomingProfiles, incoming.profiles.isEmpty,
              !FileManager.default.fileExists(atPath: privateStore.path) else { throw Failure.check }
        await incoming.importFiles([first])
        guard !incoming.canChooseProfileFiles, incoming.reviewingIncomingProfiles,
              incoming.incomingProfiles.urls.count == 3,
              !FileManager.default.fileExists(atPath: privateStore.path) else { throw Failure.check }
        incoming.message = nil
        incoming.clearImportReport()
        guard incoming.incomingProfiles.isEmpty, !FileManager.default.fileExists(atPath: privateStore.path) else { throw Failure.check }
        lifecycle.application(NSApplication.shared, open: [first, bad, second, first, root.appendingPathComponent("notes.txt")])
        incoming.presentIncomingProfiles()
        guard incoming.incomingProfiles.duplicateCount == 1, incoming.incomingProfiles.unsupportedCount == 1 else { throw Failure.check }
        await incoming.confirmIncomingProfiles()
        guard incoming.profiles.count == 2, incoming.showingImportReport, !incoming.reviewingIncomingProfiles,
              incoming.importResults.count == 3, incoming.importResults[1].status == .failed(.configuration(.unsupported(1, "INVALID"))) else { throw Failure.check }
        lifecycle.application(NSApplication.shared, open: [second])
        guard !incoming.incomingPresentationReady, incoming.incomingProfiles.urls == [second] else { throw Failure.check }
        incoming.clearImportReport()
        incoming.busy = true; incoming.presentIncomingProfiles()
        guard !incoming.showingImportReport else { throw Failure.check }
        incoming.busy = false; incoming.presentIncomingProfiles()
        guard incoming.reviewingIncomingProfiles else { throw Failure.check }
        incoming.clearImportReport()

        let slow = NSItemProvider()
        slow.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { completion(Data(first.absoluteString.utf8), nil) }
            return nil
        }
        let fast = NSItemProvider(item: second as NSURL, typeIdentifier: UTType.fileURL.identifier)
        let never = NSItemProvider()
        never.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { _ in nil }
        let loaded: ([URL], Int, Int) = await withCheckedContinuation { continuation in
            ProfileDropLoader.start([slow, fast, never], timeoutNanoseconds: 300_000_000) {
                continuation.resume(returning: ($0, $1, $2))
            }
        }
        guard loaded.0 == [first, second], loaded.1 == 1, loaded.2 == 0 else { throw Failure.check }
        guard incoming.receiveProfileDrop([fast]) else { throw Failure.check }
        for _ in 0..<100 where incoming.profileDropLoading { try await Task.sleep(nanoseconds: 10_000_000) }
        guard !incoming.profileDropLoading, incoming.incomingProfiles.urls == [second],
              incoming.profiles.count == 2 else { throw Failure.check }
        incoming.presentIncomingProfiles(); incoming.clearImportReport()
        incoming.quickAccess.shutdown()
        print("PASS: native cold-start delegate, confirmation before file reads, cancellation, deferred requests and ordered/timed-out file-URL providers; no VPN requests.")
    }
    private static func checkMaterialCompletionAndSwitch(root: URL, valid: URL) async throws {
        let folder = root.appendingPathComponent("repair-profiles")
        let model = AppModel(profileStoreRoot: folder)
        model.quickAccess.openMainWindow = {}
        let incomplete = root.appendingPathComponent("missing.ovpn")
        let key = root.appendingPathComponent("provided.key")
        let text = "client\ndev tun\nremote fixture.example\nremote-cert-tls server\n<ca>\n\(ProfileTransferSelfTest.ca)\n</ca>\nauth-user-pass\ntls-crypt missing.key\n"
        try ProfileFileIO.write(Data(text.utf8), to: incomplete)
        let hex = Array(repeating: "0123456789abcdef0123456789abcdef", count: 16).joined(separator: "\n")
        try ProfileFileIO.write(Data("-----BEGIN OpenVPN Static key V1-----\n\(hex)\n-----END OpenVPN Static key V1-----\n".utf8), to: key)
        await model.importFiles([incomplete, valid])
        guard model.profiles.count == 1, let original = model.selected,
              let row = model.importResults.first, case .needsMaterials(let prompt) = row.status,
              let requirement = prompt.requirements.first else { throw Failure.check }
        await model.provideImportMaterial(key, requirement: requirement, resultID: row.id)
        guard model.profiles.count == 2, let selected = model.selected, selected.id != original.id,
              model.importResults.first?.status == .imported(selected.id) else { throw Failure.check }
        model.clearImportReport()
        let runtime = folder.appendingPathComponent(selected.id.uuidString + ".runtime.ovpn")
        let missingCA = "client\ndev tun\nremote fixture.example\nremote-cert-tls server\nauth-user-pass\n"
        try ProfileFileIO.write(Data(missingCA.utf8), to: runtime)
        let attempt = UUID()
        model.applyVerifiedSessionReport(.init(state: .connected, message: "fixture", activeProfileID: original.id,
                                              receivedBytes: nil, sentBytes: nil, attemptID: attempt))
        await model.switchToSelected()
        guard model.connected, model.activeProfileID == original.id, model.quickAccessSession?.attemptID == attempt,
              model.profileMaterialActionID == selected.id, model.message != nil else { throw Failure.check }
        model.quickAccess.shutdown()
        print("PASS material selection commits only its own batch row, and target preflight preserves an active VPN")
    }

    private static func checkSwitchReadiness(root: URL, oldFile: URL) async throws {
        let folder = root.appendingPathComponent("switch-profiles")
        let cache = root.appendingPathComponent("switch-rules")
        let targetFile = root.appendingPathComponent("Target.ovpn")
        let thirdFile = root.appendingPathComponent("Third.ovpn")
        let targetText = "client\ndev tun\nremote fixture.example\nremote-cert-tls server\n<ca>\n\(ca)\n</ca>\nauth-user-pass\n"
        try ProfileFileIO.write(Data(targetText.utf8), to: targetFile)
        try ProfileFileIO.write(Data(targetText.utf8), to: thirdFile)
        var session: SessionReport?
        var actions: [String] = []
        var started: AppModel.ConnectionRequest?
        var duringDisconnect: () -> Void = {}
        var recoveryRequired = false
        let operations = AppModel.ConnectionOperations(snapshot: { session }, disconnect: { expected in
            guard let current = session, expected.matches(current) else { return "ERROR: stale fixture" }
            actions.append("disconnect")
            duringDisconnect()
            session = .init(state: .disconnected, message: "fixture", activeProfileID: nil, receivedBytes: nil, sentBytes: nil,
                networkRecoveryRequired: recoveryRequired)
            return "Disconnected"
        }, connect: { request in
            actions.append("connect"); started = request
            session = .init(state: .connected, message: "fixture", activeProfileID: request.profile.id,
                            receivedBytes: nil, sentBytes: nil, attemptID: request.attemptID)
            return "Accepted"
        })
        let model = AppModel(profileStoreRoot: folder, routingRuleCacheRoot: cache, connectionOperations: operations)
        model.quickAccess.openMainWindow = {}
        let originalRemember = model.rememberCredentials
        defer { model.rememberCredentials = originalRemember; model.quickAccess.shutdown() }
        model.rememberCredentials = false
        await model.importFiles([oldFile, targetFile])
        guard model.profiles.count == 2, let old = model.selected,
              let target = model.profiles.first(where: { $0.id != old.id }) else { throw Failure.check }
        model.clearImportReport()
        await model.importFile(thirdFile)
        guard let third = model.selected, third.id != old.id, third.id != target.id else { throw Failure.check }
        model.clearImportReport()
        model.message = nil
        let oldSession = SessionReport(state: .connected, message: "fixture", activeProfileID: old.id,
            receivedBytes: nil, sentBytes: nil, attemptID: UUID())
        session = oldSession
        model.applyVerifiedSessionReport(oldSession)
        model.selectedID = target.id
        await model.switchToSelected()
        guard model.showingAccountCredentials, model.requestingSwitchCredentials, model.activeProfileID == old.id,
              actions.isEmpty else { throw Failure.check }
        model.password = "fixture"
        model.showingAccountCredentials = false
        guard model.password.isEmpty, model.connected, actions.isEmpty else { throw Failure.check }

        await model.switchToSelected()
        model.username = "fixture"
        model.password = "fixture"
        session = .init(state: .connected, message: "replacement session", activeProfileID: old.id,
                        receivedBytes: nil, sentBytes: nil, attemptID: UUID())
        await model.submitAccountCredentials()
        guard !model.showingAccountCredentials, model.connected, actions.isEmpty, model.message != nil else { throw Failure.check }
        model.message = nil
        session = oldSession
        model.applyVerifiedSessionReport(oldSession)

        await model.setMode(.chinaDirect, for: target.id)
        guard model.selected?.mode == .chinaDirect else { throw Failure.check }
        let cacheFile = cache.appendingPathComponent("routing-rules.json")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try ProfileFileIO.write(Data("broken cache".utf8), to: cacheFile)
        await model.switchToSelected()
        guard model.connected, actions.isEmpty, !model.showingAccountCredentials, model.message != nil else { throw Failure.check }
        model.message = nil

        try FileManager.default.removeItem(at: cacheFile)
        let rules = try RuleSet(text: (0..<128).map { "23.0.\($0).0/24" }.joined(separator: "\n"))
        try await RoutingRuleUpdate.commit(root: cache, ipv4: rules) { _ in "NO_ACTIVE_SPLIT" }
        await model.switchToSelected()
        guard model.showingAccountCredentials, actions.isEmpty else { throw Failure.check }
        recoveryRequired = true
        model.username = "fixture"
        model.password = "fixture"
        await model.submitAccountCredentials()
        guard actions == ["disconnect"], model.profileSwitchTargetID == nil, model.networkRecoveryRequired,
              model.message != nil else { throw Failure.check }
        actions = []
        recoveryRequired = false
        session = oldSession
        model.applyVerifiedSessionReport(oldSession)
        model.message = nil

        await model.switchToSelected()
        guard model.showingAccountCredentials, actions.isEmpty else { throw Failure.check }
        duringDisconnect = { [weak model] in model?.selectedID = third.id }
        model.username = "fixture"
        model.password = "fixture"
        await model.submitAccountCredentials()
        guard actions == ["disconnect", "connect"], let started, started.profile.id == target.id,
              started.credentials.username == "fixture", !started.rules.isEmpty,
              model.activeProfileID == target.id, model.selectedID == target.id,
              model.profileSwitchTargetID == nil else { throw Failure.check }
        let sentRules = try RoutingRuleBundle.decoded(started.rules)
        guard try RuleSet(text: sentRules.ipv4).routes == rules.routes else { throw Failure.check }
        print("PASS: cancelling credentials, stale sessions and bad rules preserve the active VPN. A committed switch starts the original target exactly once even if selection changes.")
    }

    enum Failure: Error { case check }
}
