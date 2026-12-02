import Foundation

/// Reject unsafe or unsupported OpenVPN commands BEFORE passing a profile to a privileged process.
/// This is a strict, intentionally incomplete compatibility profile: denial is safer than guessing.
public enum ProfileSafety {
    public static func validateForConnection(_ content: String) throws -> ValidatedProfile {
        let profile = try validateRuntime(content)
        try ServerIdentityPolicy.validate(profile)
        _ = try profile.engineText()
        return profile
    }

    static func validateRuntime(_ content: String) throws -> ValidatedProfile {
        let profile = try validate(content, requireTrustMaterial: false, forStartup: true)
        let missing = profile.missingMaterials
        if !missing.isEmpty { throw ProfileMaterialError.required(missing) }
        if let error = profile.authenticationError { throw error }
        return profile
    }
    private static let allowed: Set<String> = [
        "client", "tls-client", "dev", "dev-type", "proto", "remote", "remote-random",
        "resolv-retry", "nobind", "persist-key", "persist-tun", "auth", "cipher",
        "data-ciphers", "data-ciphers-fallback", "remote-cert-tls", "verb", "mute",
        "mute-replay-warnings", "auth-nocache", "tls-version-min", "tls-cipher",
        "tls-ciphersuites", "key-direction", "auth-user-pass", "reneg-sec",
        "explicit-exit-notify", "push-peer-info", "connect-retry", "connect-timeout", "server-poll-timeout", "socket-flags",
        "keepalive", "ping", "ping-restart", "tun-mtu", "mssfix", "sndbuf",
        "rcvbuf", "float", "verify-x509-name", "auth-retry", "tls-timeout",
        "remote-random-hostname", "topology", "pull", "allow-compression", "static-challenge",
        "redirect-gateway", "route", "route-ipv6", "dhcp-option", "dns", "ifconfig-ipv6"
    ]
    private static let clientProtocols: Set<String> = [
        "udp", "udp4", "udp6", "tcp", "tcp4", "tcp6", "tcp-client", "tcp4-client", "tcp6-client"
    ]

    public static func validate(_ content: String) throws -> ValidatedProfile {
        try validate(content, requireTrustMaterial: true)
    }

    static func lines(_ content: String) -> [String] {
        var text = content
        if text.first == "\u{FEFF}" { text.removeFirst() }
        return text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
    }

    static func validate(_ content: String, requireTrustMaterial: Bool, forStartup: Bool = false) throws -> ValidatedProfile {
        guard content.utf8.count <= 2_000_000 else { throw ProfileValidationError.tooLarge }
        var openMaterial: ProfileMaterialRequirement?
        var materialBody: [String] = []
        var materials: [ProfileMaterialRequirement.Kind: [ProfileMaterialRequirement]] = [:]
        var unusableMaterials: [ProfileMaterialRequirement] = []
        var pulls = false
        var tlsClient = false
        var endpoints: [String] = []
        var requestsCredentials = false
        var sanitized: [String] = []
        let rows = lines(content)
        let directedTLSAuth = forStartup && content.contains("tls-auth") && ProfileMaterializer.usesTLSAuthDirection(rows)
        for (offset, raw) in rows.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.contains("\0") && !line.contains("\r") else {
                throw ProfileValidationError.invalidLine(offset + 1)
            }
            if let material = openMaterial {
                let closing = "</\(material.kind.rawValue)>"
                if ProfileInlineTag.matches(line, tag: closing) {
                    let body = materialBody.joined(separator: "\n")
                    if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        unusableMaterials.append(material)
                    } else if forStartup, let problem = ProfileMaterializer.formatProblem(body, kind: material.kind, directedTLSAuth: directedTLSAuth) {
                        unusableMaterials.append(.init(kind: material.kind, line: material.line, problem: problem))
                    }
                    materialBody.removeAll()
                    openMaterial = nil
                    sanitized.append(line == closing ? raw : closing)
                } else {
                    // OpenVPN accepts a close-tag prefix in inline data.
                    guard !line.hasPrefix(closing), raw.utf8.count < 255 || !line.contains(closing) else {
                        throw ProfileValidationError.invalidLine(offset + 1)
                    }
                    materialBody.append(raw)
                    sanitized.append(raw)
                }
                continue
            }
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") {
                sanitized.append(raw)
                continue
            }
            if line.hasPrefix("<") {
                guard let kind = ProfileInlineTag.opening(line) else {
                    throw ProfileValidationError.unsupported(offset + 1, line)
                }
                let material = ProfileMaterialRequirement(kind: kind, line: offset + 1)
                materials[kind, default: []].append(material)
                openMaterial = material
                let tag = "<\(kind.rawValue)>"
                sanitized.append(line == tag ? raw : tag)
                continue
            }
            // Remove comments only after validating the directive itself.
            let tokens: [String]
            do { tokens = try OpenVPNOptionLexer.tokens(line) }
            catch { throw ProfileValidationError.invalidLine(offset + 1) }
            // Common cross-platform exports mark this Windows WFP option as
            // optional. Accept only these exact targets, preserving the text
            // for OpenVPN's own optional-option semantics and portable export.
            // Never enable general setenv/ignore-unknown-option passthrough.
            if tokens == ["ignore-unknown-option", "block-outside-dns"] ||
               tokens == ["setenv", "opt", "block-outside-dns"] {
                sanitized.append(raw)
                continue
            }
            guard let cmd = tokens.first, !cmd.hasPrefix("--"), allowed.contains(cmd) else {
                throw ProfileValidationError.unsupported(offset + 1, line)
            }
            switch cmd {
            case "client", "tls-client", "pull":
                guard tokens.count == 1 else { throw ProfileValidationError.invalidLine(offset + 1) }
                pulls = pulls || cmd != "tls-client"
                tlsClient = tlsClient || cmd != "pull"
            case "proto" where forStartup:
                guard tokens.count == 2, clientProtocols.contains(tokens[1]) else {
                    throw ProfileValidationError.invalidLine(offset + 1)
                }
            case "key-direction" where forStartup:
                guard tokens.count == 2, ["0", "1"].contains(tokens[1]) else {
                    throw ProfileValidationError.invalidLine(offset + 1)
                }
            case "tls-version-min" where forStartup:
                let knownVersion = tokens.count == 2 && ["1.0", "1.1", "1.2", "1.3"].contains(tokens[1])
                let fallback = tokens.count == 3 && tokens[2] == "or-highest"
                guard knownVersion || fallback else { throw ProfileValidationError.invalidLine(offset + 1) }
            case "auth-retry" where forStartup:
                guard tokens.count == 2, ["interact", "nointeract", "none"].contains(tokens[1]) else {
                    throw ProfileValidationError.invalidLine(offset + 1)
                }
            case "topology" where forStartup:
                guard tokens.count == 2, ["net30", "p2p", "subnet"].contains(tokens[1]) else {
                    throw ProfileValidationError.invalidLine(offset + 1)
                }
            case "server-poll-timeout":
                guard tokens.count == 2, let seconds = UInt32(tokens[1]), (1...3600).contains(seconds) else {
                    throw ProfileValidationError.invalidLine(offset + 1)
                }
            case "socket-flags":
                guard tokens == ["socket-flags", "TCP_NODELAY"] else { throw ProfileValidationError.unsupported(offset + 1, line) }
            case "sndbuf", "rcvbuf":
                guard tokens.count == 2, let bytes = UInt32(tokens[1]), bytes <= 4_194_304 else {
                    throw ProfileValidationError.invalidLine(offset + 1)
                }
            case "remote":
                guard (2...4).contains(tokens.count),
                      let host = tokens.dropFirst().first, isSafeHost(host) else {
                    throw ProfileValidationError.invalidLine(offset + 1)
                }
                if tokens.count >= 3 {
                    guard let port = UInt16(tokens[2]), port > 0 else {
                        throw ProfileValidationError.invalidLine(offset + 1)
                    }
                }
                if tokens.count == 4 {
                    guard clientProtocols.contains(tokens[3]) else {
                        throw ProfileValidationError.invalidLine(offset + 1)
                    }
                }
                endpoints.append(host)
            case "auth-user-pass":
                if tokens == ["auth-user-pass", "username-only"] {
                    throw ProfileValidationError.unsupported(offset + 1, "auth-user-pass username-only")
                }
                guard tokens.count == 1 else { throw ProfileValidationError.unsupported(offset + 1, line) }
                requestsCredentials = true
            case "dev-type":
                guard tokens == ["dev-type", "tun"] else { throw ProfileValidationError.unsupported(offset + 1, line) }
            case "dev":
                guard tokens.count == 2, tokens[1] == "tun" || tokens[1].hasPrefix("utun") else {
                    throw ProfileValidationError.unsupported(offset + 1, line)
                }
            case "redirect-gateway":
                let safeFlags: Set<String> = ["def1", "bypass-dhcp", "bypass-dns", "ipv6", "!ipv4"]
                guard tokens.dropFirst().allSatisfy({ safeFlags.contains($0) }) else {
                    throw ProfileValidationError.unsupported(offset + 1, line)
                }
            case "ifconfig-ipv6":
                guard tokens.count == 3, (try? IPv6CIDR(tokens[1])) != nil, IPAddress.isIPv6(tokens[2]) else { throw ProfileValidationError.invalidLine(offset + 1) }
            case "route-ipv6":
                guard (2...4).contains(tokens.count), (try? IPv6CIDR(tokens[1])) != nil,
                      tokens.count < 3 || IPAddress.isIPv6(tokens[2]), tokens.count < 4 || UInt32(tokens[3]) != nil else { throw ProfileValidationError.invalidLine(offset + 1) }
            case "route":
                guard (3...5).contains(tokens.count),
                      IPv4CIDR.parseAddress(tokens[1]) != nil,
                      IPv4CIDR.parseAddress(tokens[2]) != nil || UInt8(tokens[2]) != nil,
                      tokens.count < 4 || ["vpn_gateway", "net_gateway"].contains(tokens[3]) ||
                          IPv4CIDR.parseAddress(tokens[3]) != nil else {
                    throw ProfileValidationError.unsupported(offset + 1, line)
                }
            case "allow-compression":
                guard tokens.count == 2, tokens[1] == "no" else {
                    throw ProfileValidationError.unsupported(offset + 1, line)
                }
            default:
                break
            }
            sanitized.append(raw)
        }
        guard openMaterial == nil else { throw ProfileValidationError.unterminatedBlock }
        guard !endpoints.isEmpty else { throw ProfileValidationError.missingRemote }
        if forStartup && !tlsClient { throw ProfileValidationError.missingClientTLS }
        let hasBundle = materials[.pkcs12] != nil
        let hasCA = materials[.ca] != nil
        if requireTrustMaterial && !hasCA && !hasBundle { throw ProfileValidationError.missingInlineCA }
        let hasCert = materials[.cert] != nil, hasKey = materials[.key] != nil
        var missing = unusableMaterials
        if !hasCA && !hasBundle { missing.append(.init(kind: .ca)) }
        if !hasBundle {
            let needsPair = hasCert || hasKey || (tlsClient && !pulls)
            if needsPair && !hasCert { missing.append(.init(kind: .cert)) }
            if needsPair && !hasKey { missing.append(.init(kind: .key)) }
        }
        let authenticationError: ProfileMaterialError?
        if hasBundle && (hasCert || hasKey) { authenticationError = .conflictingIdentity }
        else if !hasBundle && !hasCert && !hasKey && !requestsCredentials && !(tlsClient && !pulls) {
            authenticationError = .missingAuthentication
        } else { authenticationError = nil }
        return ValidatedProfile(text: sanitized.joined(separator: "\n"), remoteHosts: endpoints,
            requestsCredentials: requestsCredentials, missingMaterials: missing, authenticationError: authenticationError)
    }
    private static func isSafeHost(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count < 254 else { return false }
        return value.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == ":")
        }
    }
}
public struct ValidatedProfile: Sendable {
    public let text: String
    public let remoteHosts: [String]
    public let requestsCredentials: Bool
    let missingMaterials: [ProfileMaterialRequirement]
    let authenticationError: ProfileMaterialError?
    public func engineText() throws -> String {
        let normalized = ProfileMaterializer.normalizeBundles(text)
        guard normalized.utf8.count <= 2_000_000 else { throw ProfileValidationError.tooLarge }
        return normalized
    }
}
public enum ProfileValidationError: Error, Equatable, LocalizedError, Sendable {
    case unsupported(Int, String), invalidLine(Int), missingRemote, missingClientTLS, missingInlineCA, unterminatedBlock, tooLarge
    public var errorDescription: String? {
        switch self {
        case .unsupported(let line, let row):
            let option = (try? OpenVPNOptionLexer.tokens(row))?.first ?? ""
            if row == "auth-user-pass username-only" || option.range(of: #"^[a-z][a-z0-9-]{0,39}$"#, options: .regularExpression) != nil {
                let display = row == "auth-user-pass username-only" ? row : option
                return L10n.format("第 {0} 行暂不支持 OpenVPN 指令 {1}。", [String(line), display])
            }
            return L10n.format("Unsupported OpenVPN directive on line {0}.", [String(line)])
        case .invalidLine(let line): return L10n.format("Invalid OpenVPN option on line {0}.", [String(describing: line)])
        case .missingRemote: return L10n.text("No remote VPN server configured.")
        case .missingClientTLS: return L10n.text("配置缺少客户端 TLS 模式，请检查 client 或 tls-client 指令。")
        case .missingInlineCA: return L10n.text("配置需要 CA 证书或包含 CA 的 PKCS#12。")
        case .unterminatedBlock: return L10n.text("Unterminated inline certificate/key block.")
        case .tooLarge: return L10n.text("OpenVPN configuration exceeds size limit.")
        }
    }
}

