import Foundation
import Darwin
import VPNNavigatorCore

@main struct ProfileSafetyRegression {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
    }
    static func rules() throws {
        let base = "client\ndev tun\nremote fixture.example\n<ca>\n\(HealthCertificateFixture.pem)\n</ca>\nauth-user-pass\n"
        for option in ["remote-cert-tls server", "remote-cert-tls\tserver # role", "\"remote-cert-tls\" \"server\"", "verify-x509-name expected name", "verify-x509-name 'CN=expected' subject", "verify-x509-name 'CN=expected'"] {
            let source = base + option + "\n"
            require(try! ProfileSafety.validateForConnection(source).text == source, "Valid identity constraint changed")
        }
        for suffix in ["", "# remote-cert-tls server", "; verify-x509-name expected name", "<cert>\nremote-cert-tls server\n</cert>\n<key>\nTEST_KEY\n</key>", "verify-x509-name expected name-prefix", "verify-x509-name expected name\nverify-x509-name broad name-prefix"] {
            do { _ = try ServerIdentityPolicy.validate(ProfileSafety.validate(base + suffix)); fatalError("Missing identity was accepted") }
            catch ServerIdentityError.missing {}
        }
        for suffix in ["remote-cert-tls client", "remote-cert-tls server\nremote-cert-tls client", "remote-cert-tls client\nremote-cert-tls server"] {
            do { _ = try ProfileSafety.validateForConnection(base + suffix); fatalError("Client role was accepted") }
            catch ServerIdentityError.wrongRole {}
        }
        for suffix in ["remote-cert-tls server extra", "verify-x509-name ''", "verify-x509-name expected invalid"] {
            do { _ = try ProfileSafety.validateForConnection(base + suffix); fatalError("Invalid identity option accepted") }
            catch ServerIdentityError.invalid {}
        }
        _ = try ProfileSafety.validate(base)
        require(ProfileHealth.inspect(runtime: base).issues.contains { $0.id == "server-identity" && $0.severity == .error }, "Missing health error")
        let legacy = HealthCertificateFixture.config.replacingOccurrences(of: "remote-cert-tls server\n", with: "")
        let now = HealthCertificateFixture.start.addingTimeInterval(100 * 86_400)
        let report = ProfileHealth.inspect(runtime: legacy, now: now)
        require(report.certificates.count == 1 && report.issues.map(\.id) == ["server-identity"], "Valid CA hid missing identity constraint")
        require(ProfileHealth.inspect(runtime: HealthCertificateFixture.config, now: now).issues.isEmpty, "Constrained valid fixture should be healthy")
        print("PASS identity: server role/exact names, whitespace, inline/comments, wrong roles, repeated options, prefixes, malformed options, legacy repair")
    }
    static func materials(fixtures: URL) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vpnnav-materials-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.ovpn")
        let directory = root.appendingPathComponent("profiles")
        let store = ProfileStore(root: directory)
        let base = "client\ndev tun\nremote fixture.example\nremote-cert-tls server\n"
        let account = base + "auth-user-pass\n"
        let pem = root.appendingPathComponent("selected.pem")
        try ProfileFileIO.write(Data(HealthCertificateFixture.pem.utf8), to: pem)
        let adjacent = root.appendingPathComponent("adjacent.pem")
        try ProfileFileIO.write(Data(HealthCertificateFixture.pem.utf8), to: adjacent)
        let bad = root.appendingPathComponent("bad.ovpn")
        try ProfileFileIO.write(Data([0xff, 0xfe, 0x80]), to: bad)
        let unsupported = root.appendingPathComponent("unsupported.ovpn")
        let unsupportedText = account + "ca adjacent.pem\nreneg-bytes 1048576\n"
        try ProfileFileIO.write(Data(unsupportedText.replacingOccurrences(of: "\n", with: "\r\n").utf8), to: unsupported)
        let valid = root.appendingPathComponent("valid.ovpn")
        try ProfileFileIO.write(Data(HealthCertificateFixture.config.utf8), to: valid)
        let missing = account + "ca /outside/missing.pem\ntls-auth missing.key 1\n"
        try ProfileFileIO.write(Data(missing.utf8), to: source)
        let results = try await ProfileBatchImporter(store: store).run([bad, unsupported, source, valid], cancellation: .init())
        require(results[0].status == .failed(.input(.invalidUTF8)), "Invalid UTF-8 was misclassified")
        guard case .failed(.configuration(.unsupported(7, _))) = results[1].status,
              case .needsMaterials(let prompt) = results[2].status, case .imported(let id) = results[3].status,
              let request = prompt.requirements.first, request.kind == .ca, request.line == 6 else {
            fatalError("Batch failed to preserve source lines, missing material or sibling results")
        }
        let indexed = try await store.list()
        require(indexed.count == 1, "Incomplete profiles were published")
        let wrong = root.appendingPathComponent("wrong.pem")
        try ProfileFileIO.write(Data("not a PEM certificate".utf8), to: wrong)
        do {
            _ = try await store.importProfile(from: source, materials: prompt.selecting([request.id: wrong]))
            fatalError("Wrong material type was accepted")
        } catch let invalid as ProfileMaterialPrompt {
            require(invalid.requirements.first?.problem != nil, "Selection failure has no explanation")
        }
        let key = root.appendingPathComponent("provided.key")
        func staticKey(rows: Int) -> String {
            let hex = Array(repeating: "0123456789abcdef0123456789abcdef", count: rows).joined(separator: "\n")
            return "-----BEGIN OpenVPN Static key V1-----\n\(hex)\n-----END OpenVPN Static key V1-----\n"
        }
        try ProfileFileIO.write(Data(staticKey(rows: 16).utf8), to: key)
        let imported: VPNProfile
        do {
            _ = try await store.importProfile(from: source, materials: prompt.selecting([request.id: pem]))
            fatalError("Partially supplied materials were published")
        } catch let remaining as ProfileMaterialPrompt {
            guard remaining.requirements.count == 1, let next = remaining.requirements.first, next.kind == .tlsAuth else {
                fatalError("Selection state lost remaining requirements")
            }
            imported = try await store.importProfile(from: source, materials: remaining.selecting([request.id: pem, next.id: key]))
        }
        // Retry with the same path after its contents change between choices.
        do {
            _ = try await store.importProfile(from: source, materials: prompt.selecting([request.id: pem]))
            fatalError("Partially supplied materials were published")
        } catch let remaining as ProfileMaterialPrompt {
            try ProfileFileIO.write(Data((HealthCertificateFixture.pem + "\n# replacement").utf8), to: pem)
            let choices = [request.id: pem, remaining.requirements[0].id: key]
            do {
                _ = try await store.importProfile(from: source, materials: remaining.selecting(choices))
                fatalError("A previously selected CA was silently replaced")
            } catch let changed as ProfileMaterialPrompt {
                require(changed.requirements.count == 1 && changed.requirements[0].id == request.id &&
                        changed.requirements[0].problem != nil, "Changed material did not return to the picker")
                do {
                    _ = try await store.importProfile(from: source, materials: changed.selecting(choices))
                    fatalError("Retry accepted changed bytes without an explicit choice")
                } catch is ProfileMaterialPrompt { }
                let acknowledged = try await store.importProfile(from: source,
                    materials: changed.selecting(choices, choosing: request.id))
                let acceptedRuntime = try await store.runtimeConfig(for: acknowledged)
                require(acceptedRuntime.contains("# replacement"), "Explicit re-selection was not used")
            }
        }
        let original = try await store.original(for: imported)
        let runtime = try await store.runtimeConfig(for: imported)
        require(original == missing && runtime.contains(HealthCertificateFixture.pem) && runtime.contains("key-direction 1"), "Source or material was not preserved")
        try ProfileFileIO.write(Data((missing + "# changed\n").utf8), to: source)
        do {
            _ = try await store.importProfile(from: source, materials: prompt.selecting([request.id: pem]))
            fatalError("Selections survived a changed source")
        } catch ProfileMaterialError.staleSource { }

        let runtimeURL = directory.appendingPathComponent(id.uuidString + ".runtime.ovpn")
        let legacy = account + "ca previously-missing.pem\n"
        try ProfileFileIO.write(Data(legacy.utf8), to: runtimeURL)
        do {
            _ = try await store.previewMaterialRepair(id: id)
            fatalError("Legacy missing material was missed")
        } catch let repair as ProfileMaterialPrompt {
            let preview = try await store.previewMaterialRepair(id: id, materials: repair.selecting([repair.requirements[0].id: pem]))
            require(preview.identityChanged, "New trust material reused old credentials")
            let updated = try await store.applyUpdate(preview)
            require(updated.id == id, "Repair lost the profile's ID")
            let snapshot = try await store.backupSnapshot(profileIDs: [id])
            require(snapshot.revisionCount == 1 && snapshot.entries[0].revisions[0].runtime == legacy, "Repair lost old material references from history")
        }

        for options in [base + "<ca>\nCA\n</ca>\n", account + "<ca>\nCA\n</ca>\n<key>\nKEY\n</key>\n"] {
            do { _ = try ProfileSafety.validateForConnection(options); fatalError("Incomplete client authentication passed preflight") }
            catch is ProfileMaterialError { }
        }
        let malformed = root.appendingPathComponent("malformed.ovpn")
        try ProfileFileIO.write(Data("malformed CA".utf8), to: wrong)
        for body in ["<ca>\nbroken\n</ca>\n", "ca wrong.pem\n", "<pkcs12>\nYWJj\n</pkcs12>\n"] {
            try ProfileFileIO.write(Data((account + body).utf8), to: malformed)
            do { _ = try await store.importProfile(from: malformed); fatalError("Malformed material was imported") }
            catch let invalid as ProfileMaterialPrompt {
                require(invalid.requirements.count == 1 && invalid.requirements[0].line == 6 &&
                        invalid.requirements[0].problem != nil, "Malformed material did not offer a replacement")
            }
            if body.hasPrefix("<") {
                do { _ = try ProfileSafety.validateForConnection(account + body); fatalError("Malformed material passed preflight") }
                catch ProfileMaterialError.required { }
                require(ProfileHealth.inspect(runtime: account + body).issues.contains { $0.id == "materials" && $0.severity == .error },
                    "Health checks missed the invalid material")
            }
        }
        let protoSource = HealthCertificateFixture.config + "proto invalid_fixture\n"
        for (text, expected) in [(protoSource, ProfileValidationError.invalidLine(protoSource.split(separator: "\n").count)),
                                 (HealthCertificateFixture.config.replacingOccurrences(of: "client\n", with: ""), .missingClientTLS)] {
            do { _ = try ProfileSafety.validateForConnection(text); fatalError("Invalid basic option passed preflight") }
            catch let actual as ProfileValidationError { require(expected == actual, "Wrong startup validation error") }
        }
        let compatText = account + "ca [inline]\n<ca> # OpenVPN comment\n" + HealthCertificateFixture.pem + "\n</ca> ; comment\n"
        let compatBytes = Data(compatText.replacingOccurrences(of: "\n", with: "\r\n").utf8)
        try ProfileFileIO.write(compatBytes, to: malformed)
        let compatible = try await store.importProfile(from: malformed)
        let compatRuntime = try await store.runtimeConfig(for: compatible)
        _ = try ProfileSafety.validateForConnection(compatRuntime)
        let originalBytes = try Data(contentsOf: directory.appendingPathComponent(compatible.relativePath))
        require(originalBytes == compatBytes && compatRuntime.contains("<ca>\n"), "Comments or placeholder changed source semantics")
        let invalidProto = compatText + "proto invalid_fixture\n"
        try ProfileFileIO.write(Data(invalidProto.utf8), to: malformed)
        do { _ = try await store.importProfile(from: malformed); fatalError("Bad proto was imported") }
        catch let error as ProfileValidationError {
            require(error == .invalidLine(invalidProto.split(separator: "\n").count), "Invalid proto row moved after material processing")
        }
        let fixtureEnvelope = try Data(contentsOf: fixtures.appendingPathComponent("bundle.p12"))
        let legacyBase64 = fixtureEnvelope.base64EncodedString()
        let bundle = try ProfileSafety.validateForConnection(base + "<pkcs12>\n" + legacyBase64 + "\n</pkcs12>\n")
        let engineText = try bundle.engineText()
        let body = engineText.components(separatedBy: "<pkcs12>\n")[1].components(separatedBy: "\n</pkcs12>")[0]
        require(body.split(separator: "\n").allSatisfy { $0.count <= 64 }, "Legacy PKCS#12 was not wrapped")
        require(body.replacingOccurrences(of: "\n", with: "") == legacyBase64, "Normalizing PKCS#12 changed bytes")
        let certificate = try String(contentsOf: fixtures.appendingPathComponent("cert.pem"), encoding: .utf8)
        let plainKey = try String(contentsOf: fixtures.appendingPathComponent("key.pem"), encoding: .utf8)
        let encryptedKey = try String(contentsOf: fixtures.appendingPathComponent("encrypted.pem"), encoding: .utf8)
        let clientCertificate = base + "<ca>\n" + certificate + "</ca>\n<cert>\n" + certificate + "</cert>\n"
        for key in [plainKey, encryptedKey] {
            _ = try ProfileSafety.validateForConnection(clientCertificate + "<key>\n" + key + "</key>\n")
        }
        let shortKey = "<tls-auth>\n" + staticKey(rows: 8) + "</tls-auth>\n"
        _ = try ProfileSafety.validateForConnection(HealthCertificateFixture.config + shortKey)
        let corruptCertificate = "-----BEGIN CERTIFICATE-----\nQUJD\n-----END CERTIFICATE-----\n"
        let corruptKey = "-----BEGIN PRIVATE KEY-----\nQUJD\n-----END PRIVATE KEY-----\n"
        let corruptPFX = Data([0x30, 0x07, 0x02, 0x01, 0x03, 0x30, 0x02, 0x05, 0x00]).base64EncodedString()
        let corruptMaterials: [(String, ProfileMaterialRequirement.Kind)] = [
            (account + "<ca>\n" + certificate + corruptCertificate + "</ca>\n", .ca),
            (clientCertificate + "<key>\n" + corruptKey + "</key>\n", .key),
            (base + "<pkcs12>\n" + corruptPFX + "\n</pkcs12>\n", .pkcs12),
            (HealthCertificateFixture.config + "<tls-auth>\n" + staticKey(rows: 7) + "</tls-auth>\n", .tlsAuth),
            (HealthCertificateFixture.config + shortKey + "key-direction 1\n", .tlsAuth),
            (HealthCertificateFixture.config + "<tls-crypt>\n" + staticKey(rows: 8) + "</tls-crypt>\n", .tlsCrypt)
        ]
        for (text, kind) in corruptMaterials {
            do { _ = try ProfileSafety.validateForConnection(text); fatalError("Malformed \(kind) passed preflight") }
            catch ProfileMaterialError.required { }
            try ProfileFileIO.write(Data(text.utf8), to: malformed)
            do { _ = try await store.importProfile(from: malformed); fatalError("Malformed \(kind) was imported") }
            catch let prompt as ProfileMaterialPrompt {
                require(prompt.requirements.map(\.kind) == [kind] && prompt.requirements[0].problem != nil,
                        "Import did not request the damaged item")
            }
            require(ProfileHealth.inspect(runtime: text).issues.contains { $0.id == "materials" && $0.severity == .error },
                    "Health checks missed malformed \(kind)")
        }
        var log = OpenVPNStartupLog()
        log.receive(Data("TLS Error: BIO read failed\nError reading inline PKCS#12 file\n".utf8))
        require(log.failure == .certificate, "Generic TLS masked a certificate failure")
        var flow = ManagementAuthentication()
        guard case .privateKeyFailed = flow.receive(">PASSWORD:Verification Failed: 'Private Key'") else {
            fatalError("Key passphrase failure was reported as an account failure")
        }
        print("PASS materials: original lines, mixed batch, file selection, stale source, legacy repair and backup, PKCS#12 and certificate diagnostics")
    }

    static func revisionsAndCompatibility(fixtures: URL) async throws {
        let root = fixtures.appendingPathComponent("editing")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let repository = root.appendingPathComponent("profiles")
        let store = ProfileStore(root: repository)
        let input = root.appendingPathComponent("source.ovpn")
        let good = HealthCertificateFixture.config
        let pem = HealthCertificateFixture.pem
        let external = good.replacingOccurrences(of: "<ca>\n\(pem)\n</ca>", with: "ca adjacent.pem")
        let rawSource = Data(external.replacingOccurrences(of: "\n", with: "\r\n").utf8)
        try ProfileFileIO.write(Data(pem.utf8), to: root.appendingPathComponent("adjacent.pem"))
        try ProfileFileIO.write(rawSource, to: input)
        let profile = try await store.importProfile(from: input)
        let storedSource = repository.appendingPathComponent(profile.relativePath)
        let initialRuntime = try await store.runtimeConfig(for: profile)
        let unchanged = try await store.previewEdit(id: profile.id, text: initialRuntime)
        require(!unchanged.contentChanged, "Opening a materialized profile changed the original source")
        let broken = good.replacingOccurrences(of: pem, with: "-----BEGIN CERTIFICATE-----\nQUJD\n-----END CERTIFICATE-----")
        do { try await store.revise(profile, text: broken); fatalError("Editor saved damaged CA") }
        catch ProfileMaterialError.required(let requirements) { require(requirements.map(\.kind) == [.ca], "Wrong editor error") }
        require(try! ProfileFileIO.read(storedSource) == rawSource, "Invalid edit overwrote the source")
        let emptyHistory = try await store.revisions(for: profile)
        require(emptyHistory.isEmpty, "Invalid edit archived a version")

        let edited = good + "# updated by editor\n"
        try await store.revise(profile, text: edited)
        let oldRevision = try await store.revisions(for: profile)[0]
        let history = repository.appendingPathComponent("History").appendingPathComponent(profile.id.uuidString)
        let oldRuntimeFile = history.appendingPathComponent(oldRevision.filename)
        try ProfileFileIO.write(Data(broken.utf8), to: oldRuntimeFile)
        do { try await store.restore(profile, revision: oldRevision.filename); fatalError("Restored damaged CA") }
        catch ProfileMaterialError.required { }
        require(try! ProfileFileIO.read(storedSource) == Data(edited.utf8), "Invalid restore overwrote the source")
        try ProfileFileIO.write(Data(initialRuntime.utf8), to: oldRuntimeFile)
        try await store.restore(profile, revision: oldRevision.filename)
        let restoredRuntime = try await store.runtimeConfig(for: profile)
        require(try! ProfileFileIO.read(storedSource) == rawSource && restoredRuntime == initialRuntime,
                "Restore did not recover original and runtime independently")
        let snapshot = try await store.backupSnapshot(profileIDs: [profile.id])
        require(snapshot.revisionCount == 2 && snapshot.entries[0].revisions.contains { $0.source == edited && $0.runtime == edited },
                "Restore did not archive the version it replaced")
        try FileManager.default.removeItem(at: oldRuntimeFile.deletingPathExtension().appendingPathExtension("source.ovpn"))
        try await store.restore(profile, revision: oldRevision.filename)
        require(try! ProfileFileIO.read(storedSource) == Data(initialRuntime.utf8), "Legacy history failed to restore")

        for option in ["tls-version-min 9.9", "auth-retry impossible", "topology impossible",
                       "tls-version-min", "auth-retry none extra", "topology subnet extra"] {
            let badSource = external + option
            let badRuntime = good + option
            let sourceLine = external.components(separatedBy: "\n").count
            try ProfileFileIO.write(Data(badSource.replacingOccurrences(of: "\n", with: "\r\n").utf8), to: input)
            do { _ = try await store.importProfile(from: input); fatalError("Imported invalid option") }
            catch let error as ProfileValidationError { require(error == .invalidLine(sourceLine), "Materialization moved the original line") }
            do { _ = try ProfileSafety.validateForConnection(badRuntime); fatalError("Prepared invalid option") }
            catch ProfileValidationError.invalidLine { }
            require(ProfileHealth.inspect(runtime: badRuntime).issues.contains { $0.id == "compatibility" && $0.severity == .error },
                    "Invalid option passed health check")
        }
        for option in ["tls-version-min 1.0", "tls-version-min 1.1", "tls-version-min 1.2", "tls-version-min 1.3",
                       "tls-version-min \"9.9\" or-highest", "auth-retry interact", "auth-retry nointeract", "auth-retry none",
                       "topology net30", "topology p2p", "topology subnet"] {
            _ = try ProfileSafety.validateForConnection(good + option)
        }
        print("PASS editing, paired revision restore, runtime-only history fallback and original option line numbers")
    }

    static func legacyBundles(fixtures: URL) async throws {
        let store = ProfileStore(root: fixtures.appendingPathComponent("bundle-profiles"))
        let source = fixtures.appendingPathComponent("bundle.ovpn")
        let base = "client\ndev tun\nremote fixture.example\nremote-cert-tls server\n"
        let aes = fixtures.appendingPathComponent("bundle.p12")
        for name in ["legacy-cert.p12", "legacy-key.p12"] {
            let bytes = try Data(contentsOf: fixtures.appendingPathComponent(name))
            let inline = base + "<pkcs12>\n" + bytes.base64EncodedString() + "\n</pkcs12>\n"
            do { _ = try ProfileSafety.validateForConnection(inline); fatalError("Legacy PKCS#12 passed preflight") }
            catch ProfileMaterialError.required(let requirements) {
                require(requirements.count == 1 && requirements[0].problem?.contains("RC2-40") == true, "Wrong preflight explanation")
            }
            require(ProfileHealth.inspect(runtime: inline).issues.contains { $0.id == "materials" && $0.message.contains("RC2-40") },
                    "Legacy bundle passed health check")
            _ = try ProfileExport.render(runtime: inline, kind: .portable, mode: .original, rules: nil)
            for text in [inline, base + "pkcs12 \(name)\n"] {
                try ProfileFileIO.write(Data(text.utf8), to: source)
                do { _ = try await store.importProfile(from: source); fatalError("Imported legacy PKCS#12") }
                catch let prompt as ProfileMaterialPrompt {
                    guard prompt.requirements.count == 1, let material = prompt.requirements.first, material.kind == .pkcs12,
                          material.line == 5, material.problem?.contains("RC2-40") == true else { fatalError("Wrong import explanation") }
                    do {
                        let legacy = fixtures.appendingPathComponent(name)
                        _ = try await store.importProfile(from: source, materials: prompt.selecting([material.id: legacy], choosing: material.id))
                        fatalError("Accepted a legacy bundle from the replacement picker")
                    } catch let retry as ProfileMaterialPrompt {
                        require(retry.requirements.first?.problem?.contains("RC2-40") == true, "Picker lost the reason for rejection")
                    }
                    let profile = try await store.importProfile(from: source, materials: prompt.selecting([material.id: aes], choosing: material.id))
                    let runtime = try await store.runtimeConfig(for: profile)
                    _ = try ProfileSafety.validateForConnection(runtime)
                    if text == inline {
                        let backup = try await store.backupSnapshot(profileIDs: [profile.id])
                        try backup.validate()
                        require(backup.entries[0].source == inline && backup.entries[0].runtime == runtime,
                                "Backup lost the imported original with the legacy bundle")
                    }
                }
            }
        }
        print("PASS RC2-40 certificate and key encryption are identified in inline and external bundles; AES replacement passes")
    }

    static func main() async throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--hold-lock" {
            let lock = URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("profiles.lock")
            let fd = open(lock.path, O_RDWR | O_CLOEXEC)
            require(fd >= 0 && flock(fd, LOCK_EX) == 0, "Child lock unavailable")
            print("LOCKED"); fflush(stdout)
            var byte: UInt8 = 0
            _ = Darwin.read(STDIN_FILENO, &byte, 1)
            // Skip Swift cleanup deliberately: process exit itself must
            // release the kernel lock, including after an interrupted owner.
            _exit(0)
        }
        if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--writer", let count = Int(CommandLine.arguments[4]) {
            let store = ProfileStore(root: URL(fileURLWithPath: CommandLine.arguments[2]))
            for _ in 0..<count { _ = try await store.importProfile(from: URL(fileURLWithPath: CommandLine.arguments[3])) }
            print("writer committed \(count)"); return
        }
        try rules()
        let fixtures = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try await materials(fixtures: fixtures)
        try await revisionsAndCompatibility(fixtures: fixtures)
        try await legacyBundles(fixtures: fixtures)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vpnnav-profile-regression-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("fixture.ovpn"), root = folder.appendingPathComponent("Profiles")
        let source = "client\ndev tun\nremote fixture.example\nremote-cert-tls server\n<ca>\n\(HealthCertificateFixture.pem)\n</ca>\nauth-user-pass\n"
        try source.write(to: input, atomically: true, encoding: .utf8)
        let first = ProfileStore(root: root), second = ProfileStore(root: root)
        let profile = try await first.importProfile(from: input)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<40 {
                let store = i % 2 == 0 ? first : second
                group.addTask { _ = try await store.importProfile(from: input) }
            }
            try await group.waitForAll()
        }
        let afterActors = try await first.list()
        require(afterActors.count == 41, "Successful imports lost across actor instances")
        print("PASS actors: 41 successful imports, 41 indexed profiles")

        var children: [(Process, Pipe)] = []
        for _ in 0..<4 {
            let task = Process(), output = Pipe()
            task.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            task.arguments = ["--writer", root.path, input.path, "10"]
            task.standardInput = FileHandle.nullDevice; task.standardOutput = output; task.standardError = output
            try task.run(); children.append((task, output))
        }
        for (task, output) in children {
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            task.waitUntilExit(); require(task.terminationStatus == 0, "Child writer failed: " + text)
        }
        let afterProcesses = try await second.list(), backup = try await first.indexBackupInfo()
        require(afterProcesses.count == 81 && Set(afterProcesses.map(\.id)).count == 81, "Cross-process imports lost")
        require(backup.matchesCurrentIndex && backup.profileCount == 81, "Index checkpoint diverged")
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        require(files.filter { $0.pathExtension == "ovpn" && !$0.lastPathComponent.contains(".runtime.") }.count == 81, "Source/index count differs")
        print("PASS processes: 4 concurrent writers; 81 successful imports, 81 indexed profiles and matching checkpoint")

        try await first.revise(profile, text: source + "# revision\n")
        let snapshot = try await second.backupSnapshot(profileIDs: [profile.id])
        require(snapshot.revisionCount == 1, "Revision transaction was interrupted")
        let current = try await first.list(), restored = try await second.restoreBackup(snapshot, expecting: current)
        require(restored.count == 1, "Nested restore failed")
        let restoredCount = try await first.list().count
        require(restoredCount == 82, "Restore lost existing profiles")
        print("PASS transactions: revisions, snapshots and nested restore preserve all existing profiles")

        do {
            let fd = open(root.appendingPathComponent("profiles.lock").path, O_RDWR | O_CLOEXEC)
            require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "Fixture lock unavailable")
            defer { flock(fd, LOCK_UN); close(fd) }
            let pending = Task { try await second.list() }
            try await Task.sleep(nanoseconds: 30_000_000); pending.cancel()
            do { _ = try await pending.value; fatalError("Lock wait ignored cancellation") } catch is CancellationError {}
        }
        let afterCancellation = try await first.list().count
        require(afterCancellation == 82, "Cancellation damaged library")
        print("PASS cancellation: waiting for a foreign lock cancels promptly and preserves data")

        let owner = Process(), ownerOutput = Pipe(), ownerInput = Pipe()
        owner.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); owner.arguments = ["--hold-lock", root.path]
        owner.standardInput = ownerInput; owner.standardOutput = ownerOutput; owner.standardError = ownerOutput
        try owner.run()
        let ready = String(decoding: ownerOutput.fileHandleForReading.availableData, as: UTF8.self)
        require(ready.contains("LOCKED"), "Child lock readiness failed: " + ready)
        let waiting = Task { try await second.list() }
        try await Task.sleep(nanoseconds: 30_000_000)
        try ownerInput.fileHandleForWriting.write(contentsOf: Data([1]))
        owner.waitUntilExit(); require(owner.terminationStatus == 0, "Child owner failed")
        let released = try await waiting.value
        require(released.count == 82, "Exited owner did not release transaction lock")
        print("PASS owner exit: pending reader proceeds after process exit without explicit lock cleanup")

        let unsafe = folder.appendingPathComponent("Unsafe")
        try FileManager.default.createDirectory(at: unsafe, withIntermediateDirectories: true)
        let unrelated = folder.appendingPathComponent("unrelated"), lock = unsafe.appendingPathComponent("profiles.lock")
        try Data().write(to: unrelated)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: unrelated)
        do { _ = try await ProfileStore(root: unsafe).list(); fatalError("Symlink lock accepted") } catch ProfileStoreLockError.unsafe {}
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.linkItem(at: unrelated, to: lock)
        do { _ = try await ProfileStore(root: unsafe).list(); fatalError("Hardlinked lock accepted") } catch ProfileStoreLockError.unsafe {}
        require(try! Data(contentsOf: unrelated).isEmpty, "Unrelated file changed")
        print("PASS lock integrity: symlinks and hardlinks refused without changing unrelated files")
    }
}
