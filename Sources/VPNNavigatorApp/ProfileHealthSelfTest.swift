import Foundation
import VPNNavigatorCore

@MainActor
enum ProfileHealthSelfTest {
    static func run() async throws {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { throw Failure.check }
        let suite = "VPNNavHealthCI-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure.check }
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var report = SessionReport(state: .disconnected, message: "synthetic", activeProfileID: nil,
            receivedBytes: nil, sentBytes: nil, networkRecoveryRequired: false)
        let operations = AppModel.ConnectionOperations(snapshot: { report }, disconnect: { _ in "ERROR: unexpected disconnect" },
            connect: { _ in "ERROR: unexpected connect" })
        let model = AppModel(backgroundServiceDefaults: defaults, profileStoreRoot: root.appendingPathComponent("profiles"),
            libraryDefaults: defaults, smartDefaults: defaults, connectionOperations: operations)
        defer { model.profileHealth.stop(); model.smartConnection.stop(); model.quickAccess.shutdown() }
        let config = "client\nremote-cert-tls server\ndev tun\nremote fixture.example 1194\n<ca>\n\(ProfileTransferSelfTest.ca)\n</ca>\nauth-user-pass\n"
        let originalFile = root.appendingPathComponent("old.ovpn")
        try config.write(to: originalFile, atomically: true, encoding: .utf8)
        await model.importFile(originalFile); model.clearImportReport()
        guard let original = model.selected else { throw Failure.check }
        let otherFile = root.appendingPathComponent("other.ovpn")
        try config.write(to: otherFile, atomically: true, encoding: .utf8)
        await model.importFile(otherFile); model.clearImportReport()
        guard let other = model.selected, other.id != original.id else { throw Failure.check }
        model.applyVerifiedSessionReport(report)
        model.selectedID = original.id
        model.showProfileHealth(original.id, updating: true)
        guard model.profileHealthTarget?.id == original.id, model.smartConnectionContext().occupied,
              model.quickAccessAction(for: original.id) == .blocked else { throw Failure.check }
        let newFile = root.appendingPathComponent("new.ovpn")
        try config.replacingOccurrences(of: "fixture.example", with: "new.example").write(to: newFile, atomically: true, encoding: .utf8)
        let controller = ProfileUpdateController(model: model, id: original.id)
        controller.read(newFile)
        for _ in 0..<300 { if !controller.busy { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        guard let preview = controller.preview, preview.identityChanged, !controller.canApply else { throw Failure.check }
        controller.confirmed = true
        guard !controller.canApply else { throw Failure.check }
        controller.identityConfirmed = true
        guard !controller.canApply else { throw Failure.check } // synthetic CA requires acknowledgement
        controller.healthConfirmed = true
        guard controller.canApply else { throw Failure.check }
        model.applyVerifiedSessionReport(.init(state: .connected, message: "synthetic", activeProfileID: original.id,
            receivedBytes: nil, sentBytes: nil, attemptID: UUID(), networkRecoveryRequired: false, routingMode: .original))
        guard !controller.canApply else { throw Failure.check }
        do { try await model.applyProfileUpdate(preview); throw Failure.check } catch is Failure { throw Failure.check } catch { }
        model.applyVerifiedSessionReport(.init(state: .disconnected, message: "synthetic", activeProfileID: nil,
            receivedBytes: nil, sentBytes: nil, networkRecoveryRequired: false))
        model.username = "draft-user"; model.password = "synthetic-draft"
        let apply = Task { try await model.applyProfileUpdate(preview) }
        for _ in 0..<300 { if model.profileUpdateInProgress { break }; await Task.yield() }
        guard model.profileUpdateInProgress, !model.canQuit else { throw Failure.check }
        try await apply.value
        guard model.profiles.count == 2, let updated = model.selected, updated.id == original.id,
              updated.credentialID != original.credentialID, updated.sourceFilename == "new.ovpn",
              model.username.isEmpty, model.password.isEmpty else { throw Failure.check }
        let history = await model.revisions(for: updated); guard history.count == 1 else { throw Failure.check }
        do { try await model.applyProfileUpdate(preview); throw Failure.check } catch is Failure { throw Failure.check } catch { }

        try config.replacingOccurrences(of: "fixture.example", with: "next.example").write(to: newFile, atomically: true, encoding: .utf8)
        let next = try await model.previewProfileUpdate(id: original.id, from: newFile)
        func otherSession(_ attempt: UUID) -> SessionReport {
            .init(state: .connected, message: "synthetic", activeProfileID: other.id,
                receivedBytes: nil, sentBytes: nil, attemptID: attempt, networkRecoveryRequired: false, routingMode: .original)
        }
        report = otherSession(UUID())
        model.applyVerifiedSessionReport(report)
        model.selectedID = other.id
        model.username = "other-user"; model.password = "other-draft"
        guard model.canUpdateProfile(original.id), !model.canUpdateProfile(other.id), !model.canRestoreProfileBackup else { throw Failure.check }
        let newAttempt = UUID()
        report = otherSession(newAttempt)
        do { try await model.applyProfileUpdate(next); throw Failure.check } catch ProfileUpdateFailure.sessionChanged { }
        let unchangedHistory = await model.revisions(for: updated)
        guard unchangedHistory.count == 1, model.quickAccessSession?.attemptID == newAttempt else { throw Failure.check }
        try await model.applyProfileUpdate(next)
        guard model.quickAccessSession?.attemptID == newAttempt, model.activeProfileID == other.id,
              model.selectedID == other.id, model.username == "other-user", model.password == "other-draft" else { throw Failure.check }

        report = .init(state: .failed, message: "synthetic", activeProfileID: nil, receivedBytes: nil, sentBytes: nil,
            networkRecoveryRequired: true)
        model.applyVerifiedSessionReport(report)
        let last = try await model.previewProfileUpdate(id: original.id, from: originalFile)
        guard !model.canUpdateProfile(original.id) else { throw Failure.check }
        report = .init(state: .failed, message: "synthetic", activeProfileID: nil, receivedBytes: nil, sentBytes: nil,
            networkRecoveryRequired: false)
        model.applyVerifiedSessionReport(report)
        guard model.canUpdateProfile(original.id) else { throw Failure.check }
        try await model.applyProfileUpdate(last)
        let finalHistory = await model.revisions(for: updated)
        guard finalHistory.count == 3, model.sessionState == .failed, model.username == "other-user" else { throw Failure.check }

        report = otherSession(newAttempt)
        model.applyVerifiedSessionReport(report)
        let changed = config + "# edited\n"
        do { try await model.saveSource(for: other, text: changed); throw Failure.check }
        catch ProfileUpdateFailure.pending { }
        let invalid = config.replacingOccurrences(of: ProfileTransferSelfTest.ca, with: "damaged")
        do { try await model.saveSource(for: updated, text: invalid); throw Failure.check }
        catch ProfileMaterialError.required { }
        try await model.saveSource(for: updated, text: changed)
        let previousRevisions = Set(finalHistory.map(\.filename))
        guard let edited = await model.editSource(for: updated), edited == changed,
              let beforeEdit = await model.revisions(for: updated).first(where: { !previousRevisions.contains($0.filename) }) else {
            throw Failure.check
        }
        guard await model.restoreSource(for: updated, revision: beforeEdit.filename),
              let restored = await model.editSource(for: updated), restored == config,
              model.quickAccessSession?.attemptID == newAttempt, model.password == "other-draft" else { throw Failure.check }
        controller.reset(); guard controller.preview == nil, !controller.canApply else { throw Failure.check }
        guard !model.profileHealth.remindersEnabled else { throw Failure.check }
        print("PASS profile health: active profile is protected, inactive profile updates preserve the verified session and credentials, changed sessions and pending recovery block writes, clean failed sessions allow updates, and previous revisions are archived.")
        print("PASS editor and history use the same verified-session checks and preserve the active profile.")
    }
    enum Failure: Error { case check }
}
