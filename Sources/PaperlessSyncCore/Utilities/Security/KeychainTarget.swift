// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared
import Security

/// Which Keychain a `KeychainManager` operates on: `nil` means the user's default search list
/// (production); a test process gets a throwaway file keychain so no macOS access prompt appears.
///
/// The file-keychain APIs (`SecKeychainCreate` and friends) are deprecated with no replacement for
/// file-based keychains, so they are resolved through `dlsym` here instead of being suppressed
/// with a blanket pragma; every other file in the module stays free of deprecated symbols.
struct KeychainTarget: @unchecked Sendable {
    let keychain: SecKeychain

    /// The target production code uses: none, so Security falls back to the default search list.
    static func ambient(isRunningTests: Bool) -> KeychainTarget? {
        isRunningTests ? TestKeychain.shared : nil
    }

    /// The target `KeychainManager.init` uses unless a caller injects another.
    static var ambient: KeychainTarget? { ambient(isRunningTests: SettingsStore.isRunningTests) }

    /// Query entries that restrict a lookup, update or delete to this keychain.
    var searchAttributes: [String: Any] { [kSecMatchSearchList as String: [keychain]] }

    /// Query entry that makes `SecItemAdd` file the item in this keychain.
    var addAttributes: [String: Any] {
        guard let key = Self.useKeychainKey else { return [:] }
        return [key: keychain]
    }

    private static let useKeychainKey: String? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "kSecUseKeychain") else { return nil }
        return symbol.assumingMemoryBound(to: CFString?.self).pointee as String?
    }()

    /// Creates an unlocked file keychain (default idle lock, far longer than a test run) in a fresh temp directory.
    /// Returns `nil` when creation fails, which leaves callers on the default search list.
    static func makeFileKeychain(at url: URL, password: String) -> KeychainTarget? {
        typealias Create = @convention(c) (
            UnsafePointer<CChar>, UInt32, UnsafeRawPointer?, UInt8, SecAccess?, UnsafeMutablePointer<SecKeychain?>
        ) -> OSStatus
        guard let createSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SecKeychainCreate") else { return nil }
        let create = unsafeBitCast(createSymbol, to: Create.self)
        var created: SecKeychain?
        let bytes = Array(password.utf8)
        let status = bytes.withUnsafeBytes { buffer in
            create(url.path, UInt32(bytes.count), buffer.baseAddress, 0, nil, &created)
        }
        guard status == errSecSuccess, let keychain = created else { return nil }

        return KeychainTarget(keychain: keychain)
    }

    /// Deletes the keychain file; used when the owning test process exits.
    func deleteFile() {
        typealias Delete = @convention(c) (SecKeychain?) -> OSStatus
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SecKeychainDelete") else { return }
        _ = unsafeBitCast(symbol, to: Delete.self)(keychain)
    }
}

/// The one throwaway keychain a test process shares, created on first use and deleted at exit.
enum TestKeychain {
    static let shared: KeychainTarget? = {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("PaperlessSyncKeychain-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("test.keychain-db")
        guard let target = KeychainTarget.makeFileKeychain(at: file, password: UUID().uuidString) else { return nil }
        atexitTarget = target
        atexitDirectory = directory
        atexit {
            TestKeychain.atexitTarget?.deleteFile()
            if let directory = TestKeychain.atexitDirectory { try? FileManager.default.removeItem(at: directory) }
        }
        return target
    }()

    nonisolated(unsafe) fileprivate static var atexitTarget: KeychainTarget?
    nonisolated(unsafe) fileprivate static var atexitDirectory: URL?
}
