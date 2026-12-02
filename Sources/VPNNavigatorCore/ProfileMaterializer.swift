import Foundation

public struct ProfileMaterialRequirement: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case ca, cert, key, pkcs12, tlsAuth = "tls-auth", tlsCrypt = "tls-crypt", tlsCryptV2 = "tls-crypt-v2"

        var title: String {
            switch self {
            case .ca: return L10n.text("CA 证书")
            case .cert: return L10n.text("客户端证书")
            case .key: return L10n.text("客户端私钥")
            case .pkcs12: return "PKCS#12"
            case .tlsAuth, .tlsCrypt, .tlsCryptV2: return rawValue
            }
        }
    }

    public let kind: Kind
    public let line: Int?
    public let problem: String?
    public var id: String { kind.rawValue + ":" + (line.map { String($0) } ?? "") }
    public var title: String {
        guard let line else { return kind.title }
        return L10n.format("第 {0} 行的 {1}", [String(line), kind.title])
    }
    init(kind: Kind, line: Int? = nil, problem: String? = nil) {
        self.kind = kind; self.line = line; self.problem = problem
    }
}

public struct ProfileMaterialPrompt: LocalizedError, Equatable, Sendable {
    public let requirements: [ProfileMaterialRequirement]
    let fingerprint: String
    let accepted: [String: String]
    public var errorDescription: String? { ProfileMaterialError.required(requirements).errorDescription }
    public func selecting(_ files: [String: URL], choosing id: String? = nil) -> ProfileMaterialSelection {
        // Only materials still requested can be submitted as a new choice.
        // A previous choice must carry its verified digest into the next pass.
        let requested = Set(requirements.map(\.id))
        var verified = accepted
        if let id, requested.contains(id) { verified[id] = nil }
        return .init(fingerprint: fingerprint, files: files.filter { requested.contains($0.key) || verified[$0.key] != nil },
                     accepted: verified)
    }
}

public struct ProfileMaterialSelection: Sendable {
    let fingerprint: String
    let files: [String: URL]
    let accepted: [String: String]
}

public enum ProfileMaterialError: Error, LocalizedError, Sendable {
    case required([ProfileMaterialRequirement]), missingAuthentication, conflictingIdentity, staleSource

    public var errorDescription: String? {
        switch self {
        case .required(let requirements):
            let items = requirements.map { requirement in
                requirement.problem.map { requirement.title + " – " + $0 } ?? requirement.title
            }
            return L10n.format("请补选配置材料：{0}", [items.joined(separator: ", ")])
        case .missingAuthentication:
            return L10n.text("配置缺少客户端认证方式，请向管理员确认并获取完整配置。")
        case .conflictingIdentity:
            return L10n.text("PKCS#12 与单独的客户端证书或私钥冲突，请向管理员确认应使用哪种材料。")
        case .staleSource:
            return L10n.text("配置内容已改变，请重新选择配置并检查所需材料。")
        }
    }
}

// Interpret comments only after a complete, allowed tag. The canonical
// output keeps the tag on its original physical line.
enum ProfileInlineTag {
    static func opening(_ line: String) -> ProfileMaterialRequirement.Kind? {
        guard line.first == "<", let end = line.firstIndex(of: ">"),
              let kind = ProfileMaterialRequirement.Kind(rawValue: String(line[line.index(after: line.startIndex)..<end])),
              matches(line, tag: "<\(kind.rawValue)>") else { return nil }
        return kind
    }

    static func matches(_ line: String, tag: String) -> Bool {
        guard line.hasPrefix(tag) else { return false }
        let suffix = line.dropFirst(tag.count)
        guard let first = suffix.first else { return true }
        return (first == " " || first == "\t") &&
            suffix.drop(while: { $0 == " " || $0 == "\t" }).first.map { $0 == "#" || $0 == ";" } == true
    }
}

/// Resolves user files before the configuration is passed to the helper.
public enum ProfileMaterializer {
    public static func materialize(text: String, directory: URL) throws -> String {
        try prepare(text: text, directory: directory, fingerprint: ProfileHealth.digest(Data(text.utf8)),
                    requireAuthentication: false)
    }

    static func prepare(text: String, directory: URL?, fingerprint: String,
                        selection: ProfileMaterialSelection? = nil, mode: RoutingMode = .original,
                        requireAuthentication: Bool = true) throws -> String {
        if let selection, selection.fingerprint != fingerprint { throw ProfileMaterialError.staleSource }
        guard text.utf8.count <= 2_000_000 else { throw ProfileValidationError.tooLarge }

        let source = ProfileSafety.lines(text)
        let directedTLSAuth = text.contains("tls-auth") && usesTLSAuthDirection(source)
        let base = directory?.standardizedFileURL.resolvingSymlinksInPath()
        var rows: [String] = [], origins: [Int] = []
        var byteCount = 0
        var pending: [ProfileMaterialRequirement] = []
        var accepted = selection?.accepted ?? [:]
        var caPlaceholder: Int?

        func append(_ row: String, origin: Int) throws {
            byteCount += (rows.isEmpty ? 0 : 1) + row.utf8.count
            guard byteCount <= 2_000_000 else { throw ProfileValidationError.tooLarge }
            rows.append(row); origins.append(origin)
        }

        func replace(_ requirement: ProfileMaterialRequirement, relative: String? = nil, at origin: Int) throws {
            let selected = selection?.files[requirement.id]
            let file = selected ?? adjacent(relative, base: base)
            var body: String?
            var problem = requirement.problem
            if let file {
                do {
                    let data = try readMaterial(file, selected: selected != nil)
                    let digest = selected.map { _ in ProfileHealth.digest(data) }
                    if let expected = selection?.accepted[requirement.id], digest != expected {
                        throw InvalidMaterial.changed
                    }
                    body = try materialBody(data, kind: requirement.kind, validate: requireAuthentication || selected != nil, directedTLSAuth: directedTLSAuth)
                    accepted[requirement.id] = digest
                } catch InvalidMaterial.changed {
                    problem = L10n.text("已选材料内容已改变，请重新选择。")
                } catch InvalidMaterial.legacyRC2 {
                    problem = legacyPFXProblem
                } catch ProfileFileIO.Failure.tooLarge {
                    problem = L10n.text("材料文件超过大小限制。")
                } catch is ProfileFileIO.Failure {
                    problem = L10n.text("无法读取材料文件，请检查文件权限。")
                } catch {
                    problem = L10n.text("所选材料为空或格式不正确，请选择对应的文件。")
                }
            }
            if body == nil {
                pending.append(.init(kind: requirement.kind, line: requirement.line, problem: problem))
            }
            try append("<\(requirement.kind.rawValue)>", origin: origin)
            if let body {
                for row in ProfileSafety.lines(body) { try append(row, origin: origin) }
            }
            try append("</\(requirement.kind.rawValue)>", origin: origin)
        }

        var index = 0
        while index < source.count {
            let row = source[index]
            let line = index + 1
            let trimmed = row.trimmingCharacters(in: .whitespacesAndNewlines)
            index += 1
            if let kind = ProfileInlineTag.opening(trimmed) {
                if kind == .ca { caPlaceholder = nil }
                let close = "</\(kind.rawValue)>"
                let start = index
                while index < source.count {
                    let bodyRow = source[index].trimmingCharacters(in: .whitespacesAndNewlines)
                    if bodyRow.hasPrefix(close) {
                        guard ProfileInlineTag.matches(bodyRow, tag: close) else { throw ProfileValidationError.invalidLine(index + 1) }
                        break
                    }
                    index += 1
                }
                guard index < source.count else { throw ProfileValidationError.unterminatedBlock }
                let body = source[start..<index].joined(separator: "\n")
                let problem = requireAuthentication ? formatProblem(body, kind: kind, directedTLSAuth: directedTLSAuth) : nil
                if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || problem != nil {
                    try replace(.init(kind: kind, line: line, problem: problem), at: line)
                } else {
                    try append("<\(kind.rawValue)>", origin: line)
                    for offset in start..<index { try append(source[offset], origin: offset + 1) }
                    try append(close, origin: index + 1)
                }
                index += 1
                continue
            }
            let tokens: [String]
            do { tokens = try OpenVPNOptionLexer.tokens(trimmed) }
            catch { throw ProfileValidationError.invalidLine(line) }
            if tokens == ["ca", "[inline]"] {
                caPlaceholder = line
                try append("", origin: line)
            } else if let command = tokens.first, let kind = ProfileMaterialRequirement.Kind(rawValue: command) {
                if kind == .ca { caPlaceholder = nil }
                let direction = kind == .tlsAuth && tokens.count == 3 ? tokens[2] : nil
                guard tokens.count <= 2 || direction == "0" || direction == "1" else {
                    throw ProfileValidationError.invalidLine(line)
                }
                try replace(.init(kind: kind, line: line), relative: tokens.count > 1 ? tokens[1] : nil, at: line)
                if let direction { try append("key-direction \(direction)", origin: line) }
            } else if tokens.count == 2 && tokens[0] == "auth-user-pass" {
                guard tokens[1] != "username-only" else { throw ProfileValidationError.unsupported(line, "auth-user-pass username-only") }
                try append("auth-user-pass", origin: line)
            } else {
                try append(row, origin: line)
            }
        }
        if let line = caPlaceholder { try replace(.init(kind: .ca, line: line), at: line) }
        func validate() throws -> ValidatedProfile {
            do {
                let profile = try ProfileSafety.validate(rows.joined(separator: "\n"), requireTrustMaterial: false, forStartup: requireAuthentication)
                try ManagedRoutingPolicy.validate(profile, mode: mode)
                return profile
            } catch ProfileValidationError.unsupported(let line, let option) {
                throw ProfileValidationError.unsupported(origins[line - 1], option)
            } catch ProfileValidationError.invalidLine(let line) {
                throw ProfileValidationError.invalidLine(origins[line - 1])
            } catch ManagedRoutingPolicyError.conflictingDirective(let line, let option) {
                throw ManagedRoutingPolicyError.conflictingDirective(line: origins[line - 1], option: option)
            }
        }
        let profile = try validate()
        if requireAuthentication, let error = profile.authenticationError { throw error }
        for requirement in profile.missingMaterials where requirement.line == nil {
            if !requireAuthentication && requirement.kind != .ca { continue }
            try replace(requirement, at: source.count)
        }
        if !pending.isEmpty {
            throw ProfileMaterialPrompt(requirements: pending.sorted { ($0.line ?? Int.max) < ($1.line ?? Int.max) },
                                        fingerprint: fingerprint, accepted: accepted)
        }
        let ready = profile.missingMaterials.contains(where: { $0.line == nil }) ? try validate() : profile
        return try ready.engineText()
    }

    private static func adjacent(_ relative: String?, base: URL?) -> URL? {
        guard let relative, let base, !relative.isEmpty, !relative.hasPrefix("/"),
              !relative.contains("\\") && !relative.contains("\0") && !relative.contains("~"),
              !relative.split(separator: "/").contains(".."),
              relative.split(separator: "/").first?.contains(":") == false else { return nil }
        let file = base.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        return file.path.hasPrefix(prefix) ? file : nil
    }

    private static func readMaterial(_ url: URL, selected: Bool) throws -> Data {
        guard url.isFileURL else { throw ProfileFileIO.Failure.unreadable }
        let granted = selected && url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        return try ProfileFileIO.read(url, maximumBytes: 999_999)
    }

    private static func materialBody(_ data: Data, kind: ProfileMaterialRequirement.Kind, validate: Bool, directedTLSAuth: Bool) throws -> String {
        if kind == .pkcs12 {
            guard !data.isEmpty else { throw InvalidMaterial.format }
            if validate {
                switch ProfileMaterialFormat.inspectPFX(data) {
                case .invalid: throw InvalidMaterial.format
                case .legacyRC2: throw InvalidMaterial.legacyRC2
                case .valid: break
                }
            }
            return data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        }
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else { throw InvalidMaterial.format }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !body.contains("</\(kind.rawValue)>"),
              !validate || formatProblem(body, kind: kind, directedTLSAuth: directedTLSAuth) == nil else { throw InvalidMaterial.format }
        return body
    }

    static func usesTLSAuthDirection(_ rows: [String]) -> Bool {
        var inline: ProfileMaterialRequirement.Kind?
        for raw in rows {
            let row = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let kind = inline {
                if ProfileInlineTag.matches(row, tag: "</\(kind.rawValue)>") { inline = nil }
                continue
            }
            if let kind = ProfileInlineTag.opening(row) { inline = kind; continue }
            guard let tokens = try? OpenVPNOptionLexer.tokens(row) else { continue }
            if tokens == ["key-direction", "0"] || tokens == ["key-direction", "1"] { return true }
            if tokens.count == 3 && tokens[0] == "tls-auth" && ["0", "1"].contains(tokens[2]) { return true }
        }
        return false
    }

    static func formatProblem(_ body: String, kind: ProfileMaterialRequirement.Kind, directedTLSAuth: Bool) -> String? {
        let valid: Bool
        switch kind {
        case .ca, .cert:
            valid = ProfileMaterialFormat.validCertificates(body, client: kind == .cert)
        case .pkcs12:
            switch Data(base64Encoded: body.filter { !$0.isWhitespace }).map(ProfileMaterialFormat.inspectPFX) {
            case .legacyRC2?: return legacyPFXProblem
            case .valid?: valid = true
            default: valid = false
            }
        case .key:
            valid = ProfileMaterialFormat.validPrivateKey(body)
        case .tlsAuth:
            valid = ProfileMaterialFormat.validStaticKey(body, minimumBytes: directedTLSAuth ? 256 : 128)
        case .tlsCrypt:
            valid = ProfileMaterialFormat.validStaticKey(body, minimumBytes: 256)
        case .tlsCryptV2:
            valid = ProfileMaterialFormat.validWrappedKey(body)
        }
        return valid ? nil : L10n.text("材料为空或格式不正确，请选择对应的文件。")
    }

    static func normalizeBundles(_ text: String) -> String {
        guard text.contains("<pkcs12>") else { return text }
        var output: [String] = []
        var inline: ProfileMaterialRequirement.Kind?
        var bundle: [String] = []
        for row in ProfileSafety.lines(text) {
            let tag = row.trimmingCharacters(in: .whitespacesAndNewlines)
            if let kind = inline {
                if tag == "</\(kind.rawValue)>" {
                    if kind == .pkcs12 {
                        if let bytes = Data(base64Encoded: bundle.joined().filter({ !$0.isWhitespace })), !bytes.isEmpty {
                            output.append(bytes.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]))
                        } else {
                            output.append(contentsOf: bundle)
                        }
                        bundle.removeAll(keepingCapacity: true)
                    }
                    inline = nil
                } else if kind == .pkcs12 {
                    bundle.append(row)
                    continue
                }
            } else if tag.hasPrefix("<"), tag.hasSuffix(">") {
                inline = .init(rawValue: String(tag.dropFirst().dropLast()))
            }
            output.append(row)
        }
        output.append(contentsOf: bundle)
        return output.joined(separator: "\n")
    }

    private static var legacyPFXProblem: String {
        L10n.text("此 PKCS#12 使用旧版 RC2-40 加密，请换用 AES 加密的 PKCS#12，或向管理员索取新证书包。")
    }
    private enum InvalidMaterial: Error { case format, changed, legacyRC2 }
}
