import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Only predefined messages cross into a support report. Raw OpenVPN output,
/// addresses, domain names, profile paths and authentication values are excluded.
public enum DiagnosticCode: String, Codable, Sendable {
    case starting, connected, stopped, cancelled, timeout, authentication, certificate
    case tls, dns, transport, cipher, route, networkChanged, unexpectedExit, recovery, configuration, engineSetup
    public var summary: String {
        switch self {
        case .starting: return L10n.text("正在启动 OpenVPN")
        case .connected: return L10n.text("隧道已建立并通过所选路由策略检查")
        case .stopped: return L10n.text("会话已停止")
        case .cancelled: return L10n.text("用户取消连接")
        case .timeout: return L10n.text("连接或认证超时，请检查服务器及网络")
        case .authentication: return L10n.text("认证失败，请检查用户名、密码或认证方式")
        case .certificate: return L10n.text("证书或私钥校验失败，请检查材料、有效期和解锁密码")
        case .tls: return L10n.text("TLS 协商失败，请检查证书、服务端和网络")
        case .dns: return L10n.text("服务器名称解析或 DNS 配置失败")
        case .transport: return L10n.text("连接传输失败，请检查地址、端口及网络")
        case .cipher: return L10n.text("加密算法协商失败，请检查服务端兼容性")
        case .route: return L10n.text("路由操作失败，需要核验系统网络状态")
        case .networkChanged: return L10n.text("网络路径发生变化，会话已停止")
        case .unexpectedExit: return L10n.text("OpenVPN 异常退出，请检查诊断及服务端状态")
        case .recovery: return L10n.text("已执行安全网络恢复检查")
        case .configuration: return L10n.text("OpenVPN 配置参数无效或与内置引擎不兼容，请检查配置健康报告")
        case .engineSetup: return L10n.text("应用内置 DNS 脚本启动失败，请更新或修复应用安装。")
        }
    }
}
/// Fixed stage names and numeric errno only; never persist a route or raw error.
public enum RoutingTransitionStage: String, Codable, Sendable {
    case environment, protection, ipv4Routes, ipv6Routes, verification, resolver, commit
}
public struct DiagnosticEvent: Codable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let code: DiagnosticCode
    public let routingStage: RoutingTransitionStage?
    public let systemError: Int?
    public init(_ code: DiagnosticCode, date: Date = Date(),
                routingStage: RoutingTransitionStage? = nil, systemError: Int? = nil) {
        id = UUID(); self.date = date; self.code = code
        self.routingStage = routingStage; self.systemError = systemError
    }
}
public enum OpenVPNLogClassifier {
    /// Never return the source line: even apparent errors can contain secrets.
    public static func classify(_ line: String) -> DiagnosticCode? {
        let text = line.uppercased()
        // This option is added by our helper, never by an imported profile.
        // Do not blame a valid user configuration for our own hook failure.
        if text.contains("--DNS-UPDOWN SCRIPT FAILS") { return .engineSetup }
        // CRV1 deliberately uses AUTH_FAILED to negotiate the next factor.
        // Malformed/terminal failures are logged by the management callback.
        if text.contains("AUTH_FAILED") && text.contains("CRV1:") { return nil }
        if text.contains("AUTH_FAILED") || text.contains("AUTHENTICATION FAILED") { return .authentication }
        let certificateFailures = [
            "VERIFY ERROR", "CANNOT LOAD PRIVATE KEY", "CERTIFICATE HAS EXPIRED", "CANNOT LOAD CERTIFICATE",
            "CANNOT LOAD INLINE CERTIFICATE", "CANNOT LOAD CA CERTIFICATE", "CA MD TOO WEAK", "EE KEY TOO SMALL",
            "CA KEY TOO SMALL", "ERROR READING INLINE PKCS#12", "ERROR READING PKCS#12", "DECODING PKCS12 FAILED",
            "CANNOT USE CERTIFICATE", "CANNOT USE PRIVATE KEY", "PRIVATE KEY DOES NOT MATCH THE CERTIFICATE",
            "PRIVATE KEY PASSWORD VERIFICATION FAILED", "ALERT CERTIFICATE REQUIRED", "KEY VALUES MISMATCH",
            "INVALID TLS-CRYPT-V2 CLIENT KEY FORMAT", "INSUFFICIENT KEY MATERIAL"
        ]
        if certificateFailures.contains(where: text.contains) { return .certificate }
        if text.contains("OPTIONS ERROR:") || text.contains("UNRECOGNIZED OPTION") || text.contains("ERROR OPENING CONFIGURATION FILE") { return .configuration }
        if text.contains("TLS ERROR") || text.contains("TLS KEY NEGOTIATION FAILED") { return .tls }
        if text.contains("RESOLVE: CANNOT RESOLVE") || text.contains("DNS-UPDOWN FAILED") { return .dns }
        if text.contains("CIPHER NEGOTIATION FAILED") || text.contains("FAILED TO NEGOTIATE CIPHER") { return .cipher }
        if text.contains("CONNECTION REFUSED") || text.contains("NETWORK IS UNREACHABLE") || text.contains("TCP: CONNECT TO") && text.contains("FAILED") { return .transport }
        return nil
    }
}

/// Bounded, private structured log, shared by the app and helper. Never follows
/// a symlink or appends to a file owned by another user.
public final class DiagnosticEventStore: @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()
    public init(file: URL) {
        self.file = file.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(file.lastPathComponent)
    }
    public func events() -> [DiagnosticEvent] {
        lock.lock(); defer { lock.unlock() }
        return read()
    }
    private func read() -> [DiagnosticEvent] {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              ((attrs[.size] as? NSNumber)?.intValue ?? Int.max) <= 200_000,
              let data = try? Data(contentsOf: file),
              let values = try? JSONDecoder().decode([DiagnosticEvent].self, from: data) else { return [] }
        return Array(values.suffix(150))
    }
    public func append(_ code: DiagnosticCode, routingStage: RoutingTransitionStage? = nil, systemError: Int? = nil) {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default, parent = file.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            guard parent.resolvingSymlinksInPath() == parent.standardizedFileURL,
                  let attrs = try? fm.attributesOfItem(atPath: parent.path),
                  (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0,
                  !fm.fileExists(atPath: file.path) || file.resolvingSymlinksInPath() == file.standardizedFileURL else { return }
            var values = read()
            if let last = values.last, last.code == code,
               last.routingStage == routingStage, last.systemError == systemError,
               Date().timeIntervalSince(last.date) < 2 { return }
            values.append(DiagnosticEvent(code, routingStage: routingStage, systemError: systemError)); values = Array(values.suffix(150))
            try JSONEncoder().encode(values).write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { /* A full disk cannot disable session teardown. */ }
    }
}
