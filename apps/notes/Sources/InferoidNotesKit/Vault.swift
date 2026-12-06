import AppKit
import Foundation
import LocalAuthentication
import Security
import SwiftUI

/// Encrypted storage for everything private (meetings, transcripts, notes, chats, app state).
///
/// The data lives in an AES-256 encrypted APFS disk image (a sparse bundle) next to the app's support folder. Its
/// random passphrase is kept in the Keychain for this Mac only (see `passphrase()`). The app mounts the image at launch (hidden from
/// Finder and Spotlight) and detaches it on quit, so copies of the image, Time Machine backups and iCloud never hold
/// readable notes. While mounted, programs running as the same user can read it, like any open file.
///
/// Older plaintext data is copied in once and checked; the plaintext originals stay until the user deletes them.
/// Call `Vault.openOrQuit()` at launch, after setting `InferoidPaths.folderName`, before anything reads or writes.
public enum Vault {
    /// Where the vault is mounted while the app runs, or nil before `open()` succeeds.
    public private(set) static var mountPoint: URL?
    /// Top-level support items that are not private and stay outside the vault (e.g. a downloaded runtime).
    public static var keepOutside: Set<String> = []
    /// Plaintext items from before the vault that still exist, for the "delete old copies" prompt.
    public static var legacyItems: [URL] {
        [legacyDocuments, legacySupport].flatMap(privateItems)
    }

    static var image: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("\(InferoidPaths.folderName) Vault.sparsebundle")
    }
    static var mountTarget: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(".\(InferoidPaths.folderName) Vault", isDirectory: true)
    }
    static var legacyDocuments: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(InferoidPaths.folderName)
    }
    static var legacySupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(InferoidPaths.folderName, isDirectory: true)
    }
    static var keychainService: String { "ai.inferoid.vault.\(InferoidPaths.folderName)" }

    public enum VaultError: LocalizedError {
        case keychain(OSStatus), tool(String), copyMismatch(String), needsPermission
        public var errorDescription: String? {
            switch self {
            case .needsPermission:
                return "Your notes are safe. This copy of Inferoid is signed differently from the one that saved them (for "
                    + "example a test or self-built copy), so macOS asks you once before it hands over the key that unlocks "
                    + "them. Click Continue, enter your Mac login password in the macOS window, and choose Always Allow."
            case .keychain(let s): return "The vault key could not be read from the Keychain (error \(s))."
            case .tool(let m): return "The encrypted vault could not be opened: \(m)"
            case .copyMismatch(let m): return "Moving your notes into the vault did not check out (\(m)). Nothing was deleted."
            }
        }
    }

    /// Creates the vault on first use, mounts it, and points InferoidPaths inside it. Throws instead of falling back
    /// to unencrypted storage.
    public static func open() throws {
        if let mountPoint, FileManager.default.fileExists(atPath: mountPoint.path) { return }
        let fm = FileManager.default
        let firstRun = !fm.fileExists(atPath: image.path)
        let pass: String
        if firstRun {
            pass = try newPassphrase()
            try storePassphrase(pass)  // key first: an image must never exist without its key
            try fm.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try hdiutil(["create", "-size", "500g", "-type", "SPARSEBUNDLE", "-fs", "APFS", "-encryption", "AES-256",
                             "-stdinpass", "-volname", "Inferoid Vault", image.path], stdin: pass)
            } catch {
                try? fm.removeItem(at: image)
                throw error
            }
        } else {
            pass = try passphrase()
        }
        detachStale()
        try fm.createDirectory(at: mountTarget, withIntermediateDirectories: true)
        try hdiutil(["attach", image.path, "-stdinpass", "-nobrowse", "-owners", "on", "-noautoopen",
                     "-mountpoint", mountTarget.path], stdin: pass)
        // Keep Spotlight from indexing private text.
        fm.createFile(atPath: mountTarget.appendingPathComponent(".metadata_never_index").path, contents: nil)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mountTarget.path)
        mountPoint = mountTarget
        InferoidPaths.privateRoot = mountTarget
        try fm.createDirectory(at: InferoidPaths.documents, withIntermediateDirectories: true)
        try fm.createDirectory(at: InferoidPaths.support, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: mountTarget.appendingPathComponent(".migrated").path) {
            try migrate()
            fm.createFile(atPath: mountTarget.appendingPathComponent(".migrated").path, contents: nil)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            close()
        }
    }

    /// Work to finish before the vault detaches, e.g. stopping a helper that keeps files open inside it.
    public static var willClose: [() -> Void] = []

    /// Detaches the vault (on quit). Data stays encrypted on disk.
    public static func close() {
        guard let point = mountPoint else { return }
        willClose.forEach { $0() }
        if (try? hdiutil(["detach", point.path])) == nil {
            Thread.sleep(forTimeInterval: 1)  // a helper may still be exiting
            _ = try? hdiutil(["detach", point.path, "-force"])
        }
        mountPoint = nil
    }

    /// Set by Continue on the vault screen: the next read may show macOS's own Keychain window.
    public static var allowKeychainWindow = false

    /// Opens at launch. On failure the app shows `VaultErrorView` instead of its window and never continues without
    /// encryption.
    @MainActor public static func openAtLaunch() {
        do {
            try open(); VaultState.shared.error = nil; VaultState.shared.needsPermission = false
        } catch {
            VaultState.shared.error = error.localizedDescription
            if case VaultError.needsPermission = error { VaultState.shared.needsPermission = true }
        }
        allowKeychainWindow = false
    }

    /// Copies the pre-vault plaintext folders in and checks file counts and sizes. Originals are left in place.
    static func migrate() throws {
        let pairs = [(legacyDocuments, InferoidPaths.documents), (legacySupport, InferoidPaths.support)]
        for (from, to) in pairs {
            for item in privateItems(from) {
                let dest = to.appendingPathComponent(item.lastPathComponent)
                _ = try run("/usr/bin/ditto", [item.path, dest.path], stdin: nil)
                let a = inventory(item), b = inventory(dest)
                for (path, size) in a where b[path] != size {
                    throw VaultError.copyMismatch(item.lastPathComponent + path)
                }
            }
        }
    }

    /// Deletes the plaintext copies left from before the vault (user action only). Moves them to the Trash.
    public static func deleteLegacyCopies() throws {
        for item in legacyItems {
            try FileManager.default.trashItem(at: item, resultingItemURL: nil)
        }
    }

    /// A readable Markdown copy of every meeting, for Obsidian or backup. This copy is NOT encrypted.
    public static func exportMeetings(to folder: URL) throws {
        let dest = folder.appendingPathComponent("\(InferoidPaths.folderName) export")
        _ = try run("/usr/bin/ditto", [InferoidPaths.documents.path, dest.path], stdin: nil)
    }

    // MARK: helpers

    static func privateItems(_ folder: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { !$0.hasPrefix(".") && !keepOutside.contains($0) }.sorted()
            .map { folder.appendingPathComponent($0) }
    }

    /// Relative path -> size for every regular file under `root` (a single file maps "" to its size).
    static func inventory(_ root: URL) -> [String: Int] {
        var out: [String: Int] = [:]
        if let v = try? root.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true {
            return ["": v.fileSize ?? 0]
        }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return out }
        for case let url as URL in walker {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            out[String(url.path.dropFirst(root.path.count))] = v.fileSize ?? 0
        }
        return out
    }

    static func detachStale() {
        if FileManager.default.fileExists(atPath: mountTarget.appendingPathComponent(".metadata_never_index").path) {
            _ = try? hdiutil(["detach", mountTarget.path, "-force"])
        }
    }

    @discardableResult
    static func hdiutil(_ args: [String], stdin: String? = nil) throws -> String {
        try run("/usr/bin/hdiutil", args, stdin: stdin)
    }

    static func run(_ tool: String, _ args: [String], stdin: String?) throws -> String {
        let p = Process(); let out = Pipe(); let input = Pipe()
        p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = out; p.standardError = out; p.standardInput = input
        try p.run()
        if let stdin { input.fileHandleForWriting.write(Data(stdin.utf8)) }
        try? input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard p.terminationStatus == 0 else {
            throw VaultError.tool(text.split(separator: "\n").last.map(String.init) ?? "exit \(p.terminationStatus)")
        }
        return text
    }

    // MARK: Keychain (this Mac only, available after the user logs in)

    static func newPassphrase() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw VaultError.keychain(-1) }
        return Data(bytes).base64EncodedString()
    }

    //
    // Two stores. Release builds signed with Inferoid's provisioning profile use the data protection Keychain: access
    // is by team and app ID, so updates and re-signing never trigger macOS's "enter the login keychain password" window.
    // Other builds (self-built, CI test copies) have no access group and use the older login Keychain, whose items
    // trust the exact app that created them. Reads there never show macOS's window on their own: the vault screen
    // explains first, and only its Continue button allows it. The old item is never deleted: it is the fallback copy.

    /// The data protection Keychain access group (team ID + bundle ID) granted by the provisioning profile.
    static let accessGroup = "D44DQ48C95.ai.inferoid.notes"

    enum KeyRead: Equatable { case found(Data), missing, unavailable }

    static func query(protected: Bool) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService,
                                kSecAttrAccount as String: "vault"]
        if protected {
            q[kSecUseDataProtectionKeychain as String] = true
            q[kSecAttrAccessGroup as String] = accessGroup
        }
        return q
    }

    /// Reads the key without any macOS window unless `allowWindow` (login Keychain only).
    static func read(protected: Bool, allowWindow: Bool = false) throws -> KeyRead {
        var q = query(protected: protected)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        if protected {
            let context = LAContext()
            context.interactionNotAllowed = true
            q[kSecUseAuthenticationContext as String] = context
        }
        var result: AnyObject?
        let status = withKeychainWindow(allowed: protected || allowWindow) { SecItemCopyMatching(q as CFDictionary, &result) }
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, !data.isEmpty else { throw VaultError.keychain(errSecDecode) }
            return .found(data)
        case errSecItemNotFound: return .missing
        case errSecMissingEntitlement where protected: return .unavailable
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled: throw VaultError.needsPermission
        default: throw VaultError.keychain(status)
        }
    }

    /// The vault's key: the data protection copy if there is one, else the login Keychain copy (copied into the data
    /// protection Keychain when this build has access to it). Never creates a key for an existing vault.
    static func passphrase() throws -> String {
        if case .found(let data) = try read(protected: true) { return try text(data) }
        guard case .found(let data) = try read(protected: false, allowWindow: allowKeychainWindow) else {
            throw VaultError.keychain(errSecItemNotFound)
        }
        let pass = try text(data)
        try? add(pass, protected: true)   // migration; the login Keychain copy stays as the fallback
        return pass
    }

    /// Stores a new vault's key (only called when no vault image exists, so an old key there unlocks nothing): in the
    /// data protection Keychain when this build may, else in the login Keychain.
    static func storePassphrase(_ pass: String) throws {
        SecItemDelete(query(protected: true) as CFDictionary)
        do { try add(pass, protected: true) } catch VaultError.keychain(errSecMissingEntitlement) {
            SecItemDelete(query(protected: false) as CFDictionary)
            try add(pass, protected: false)
        }
    }

    static func add(_ pass: String, protected: Bool) throws {
        var item = query(protected: protected)
        item[kSecValueData as String] = Data(pass.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel as String] = "Inferoid vault key"
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess || (protected && status == errSecDuplicateItem) else { throw VaultError.keychain(status) }
        if protected, case .found(let data) = try read(protected: true), data != Data(pass.utf8) {
            throw VaultError.keychain(errSecDecode)   // never trust a copy that does not read back identically
        }
    }

    /// Runs a login Keychain call with macOS's password window allowed or not, then restores the previous setting.
    static func withKeychainWindow(allowed: Bool, _ body: () -> OSStatus) -> OSStatus {
        var previous: DarwinBoolean = true
        guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess else { return body() }
        SecKeychainSetUserInteractionAllowed(allowed)
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return body()
    }

    static func text(_ data: Data) throws -> String {
        guard let pass = String(data: data, encoding: .utf8), !pass.isEmpty else { throw VaultError.keychain(errSecDecode) }
        return pass
    }
}

/// Whether the vault failed to open, for the window to show `VaultErrorView` instead of the app.
@MainActor public final class VaultState: ObservableObject {
    public static let shared = VaultState()
    @Published public var error: String?
    /// The key is there but macOS wants the user's OK first: the screen offers Continue instead of an error.
    @Published public var needsPermission = false
}

/// Shown instead of the app when the encrypted vault cannot be opened.
public struct VaultErrorView: View {
    @ObservedObject private var state = VaultState.shared
    public init() {}
    public var body: some View {
        VStack(spacing: 14) {
            Image(systemName: state.needsPermission ? "lock.shield" : "lock.trianglebadge.exclamationmark")
                .font(.system(size: 40))
            Text(state.needsPermission ? "One step to unlock your notes" : "Inferoid could not open your encrypted notes")
                .font(.title2)
            Text(state.error ?? "").foregroundStyle(.secondary).multilineTextAlignment(.center)
            Text("Inferoid will not save anything unencrypted.").font(.callout)
            HStack {
                if state.needsPermission {
                    Button("Continue") { Vault.allowKeychainWindow = true; Vault.openAtLaunch() }
                        .keyboardShortcut(.defaultAction)
                    Button("Retry") { Vault.openAtLaunch() }
                } else {
                    Button("Retry") { Vault.openAtLaunch() }.keyboardShortcut(.defaultAction)
                }
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(40).frame(minWidth: 560, minHeight: 360)
    }
}
