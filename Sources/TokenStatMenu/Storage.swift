import Foundation
import CryptoKit
import Darwin
#if SWIFT_PACKAGE
import TokenStatCore
#endif

enum AppPaths {
    static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("TokenStatMenu")
    static var configURL: URL {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--config"), args.indices.contains(i + 1) { return URL(fileURLWithPath: args[i + 1]) }
        return support.appendingPathComponent("config.plist")
    }
    static var logs: URL { configURL.deletingLastPathComponent().appendingPathComponent("Logs") }
}

enum ConfigStore {
    private static let maximumPreferenceBytes = 1_048_576

    static func loadPreferences(at url: URL) throws -> Data? {
        // Open the target once: this follows ordinary-file symlinks (including
        // explicit --config paths) while avoiding a check-then-open race.
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw POSIXError(.EIO) }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw POSIXError(.EINVAL)
        }
        guard info.st_size >= 0, info.st_size <= off_t(maximumPreferenceBytes) else {
            throw POSIXError(.EFBIG)
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        while let chunk = try file.read(upToCount: min(64 * 1024, maximumPreferenceBytes - data.count + 1)),
              !chunk.isEmpty {
            guard chunk.count <= maximumPreferenceBytes - data.count else { throw POSIXError(.EFBIG) }
            data.append(chunk)
        }
        return data
    }

    static func savePreferences(_ preferences: SeasunPreferences, at url: URL) throws {
        let normalized = preferences.normalized
        let value: [String: Any] = [
            "refreshSeconds": normalized.refreshSeconds,
            "tokenHubCompatibilityReadEnabled": normalized.tokenHubCompatibilityReadEnabled
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    static func savePreferences(_ preferences: SeasunPreferences) throws {
        try savePreferences(preferences, at: AppPaths.configURL)
    }
}

/// 为旧回归测试保留的身份辅助工具，不访问 Keychain。
enum KeychainStore {
    static func accountName(_ purpose: String, validatedURL: String) throws -> String {
        guard ["upstream", "usage"].contains(purpose),
              let url = URL(string: validatedURL), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil,
              ["https", "http"].contains(url.scheme ?? "") else { throw StatError.message("无效密钥绑定 URL") }
        let digest = SHA256.hash(data: Data(validatedURL.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(purpose)-\(digest)"
    }
}
