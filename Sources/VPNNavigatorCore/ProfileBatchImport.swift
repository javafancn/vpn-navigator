import Foundation

public struct ProfileImportResult: Identifiable, Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case waiting, importing, imported(UUID), needsMaterials(ProfileMaterialPrompt), failed(ProfileImportFailure), cancelled
    }
    public let id = UUID()
    public let filename: String
    public var status: Status
    public init(filename: String, status: Status = .waiting) {
        self.filename = String(filename.filter { !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }.prefix(180))
        self.status = status
    }
}
public enum ProfileInputError: Error, Equatable, LocalizedError, Sendable {
    case fileType, empty, invalidUTF8
    public var errorDescription: String? {
        switch self {
        case .fileType: return L10n.text("请选择 .ovpn 配置文件。")
        case .empty: return L10n.text("配置文件为空。")
        case .invalidUTF8: return L10n.text("不是有效的 UTF-8 OpenVPN 配置")
        }
    }

    static func read(_ url: URL) throws -> (Data, String) {
        guard url.pathExtension.lowercased() == "ovpn" else { throw Self.fileType }
        let data = try ProfileFileIO.read(url, followSymlinks: true)
        guard !data.isEmpty else { throw Self.empty }
        guard let text = String(data: data, encoding: .utf8) else { throw Self.invalidUTF8 }
        return (data, text)
    }
}

public enum ProfileImportFailure: Equatable, Sendable {
    case input(ProfileInputError), configuration(ProfileValidationError), material(String), tooLarge, storage
    public var summary: String {
        switch self {
        case .input(let error): return error.localizedDescription
        case .configuration(let error): return error.localizedDescription
        case .material(let message): return message
        case .tooLarge: return L10n.text("配置超过 2 MB 限制")
        case .storage: return L10n.text("读取或保存失败，请检查文件和目录权限")
        }
    }
    public static func classify(_ error: Error) -> Self {
        if let failure = error as? ProfileInputError { return .input(failure) }
        if let failure = error as? ProfileValidationError {
            return failure == .tooLarge ? .tooLarge : .configuration(failure)
        }
        if let failure = error as? ProfileMaterialError { return .material(failure.localizedDescription) }
        if let failure = error as? ProfileFileIO.Failure, case .tooLarge = failure { return .tooLarge }
        return .storage
    }
}
public final class ProfileImportCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}
public struct ProfileBatchImporter: Sendable {
    public static let maximumFiles = 100
    private let store: ProfileStore
    public init(store: ProfileStore) { self.store = store }
    public func run(_ urls: [URL], cancellation: ProfileImportCancellation,
                    progress: @escaping @Sendable ([ProfileImportResult]) async -> Void = { _ in }) async throws -> [ProfileImportResult] {
        guard !urls.isEmpty, urls.count <= Self.maximumFiles else { throw Failure.fileCount }
        var results = urls.map { ProfileImportResult(filename: $0.lastPathComponent) }
        await progress(results)
        for index in urls.indices {
            if cancellation.isCancelled || Task.isCancelled {
                for remaining in index..<urls.count { results[remaining].status = .cancelled }
                await progress(results)
                break
            }
            results[index].status = .importing
            await progress(results)
            let granted = urls[index].startAccessingSecurityScopedResource()
            defer { if granted { urls[index].stopAccessingSecurityScopedResource() } }
            do { results[index].status = .imported(try await store.importProfile(from: urls[index]).id) }
            catch let prompt as ProfileMaterialPrompt { results[index].status = .needsMaterials(prompt) }
            catch { results[index].status = .failed(.classify(error)) }
            await progress(results)
        }
        return results
    }
    public enum Failure: Error, LocalizedError {
        case fileCount
        public var errorDescription: String? { L10n.text("一次请选择 1–100 个配置文件。") }
    }
}
