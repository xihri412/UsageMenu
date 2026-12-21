import Foundation
import Security
import Darwin

/// The CLI and menu must use the same Apple-signed writer. Native SecItemUpdate
/// can replace the partition ACL with this ad-hoc app's changing CDHash.
/// Only this credential's metadata is inspected; no background authorization UI.
enum ClaudeSecurityPolicy {
    static func partitions(_ hex: String) -> [String]? {
        guard hex.count % 2 == 0, hex.count < 65536 else { return nil }
        var bytes = Data(); var index = hex.startIndex
        while index < hex.endIndex {
            let end = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<end], radix: 16) else { return nil }
            bytes.append(byte); index = end
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any] else { return nil }
        return plist["Partitions"] as? [String]
    }
    static func permits(partitions: [String]?, trustedSecurity: Bool, unlocked: Bool) -> Bool {
        unlocked && trustedSecurity && (partitions?.contains("apple-tool:") == true)
    }
    /// Returns false only for a missing item. All unknown/locked/unauthorized states fail closed.
    static func preflight(service: String, account: String = NSUserName()) throws -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecReturnRef as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess, let value else { throw AFPError.keychain(status) }
        let item = value as! SecKeychainItem
        var keychain: SecKeychain?; var keychainStatus: SecKeychainStatus = 0
        guard SecKeychainItemCopyKeychain(item, &keychain) == errSecSuccess, let keychain,
              SecKeychainGetStatus(keychain, &keychainStatus) == errSecSuccess,
              keychainStatus & kSecUnlockStateStatus != 0 else { throw AFPError.keychain(errSecInteractionNotAllowed) }
        var access: SecAccess?; var list: CFArray?
        guard SecKeychainItemCopyAccess(item, &access) == errSecSuccess, let access,
              SecAccessCopyACLList(access, &list) == errSecSuccess,
              let entries = list as? [SecACL] else { throw AFPError.keychain(errSecInteractionNotAllowed) }
        var partitionList: [String]?; var trusted = false
        for acl in entries {
            let rights = SecACLCopyAuthorizations(acl) as? [String] ?? []
            var apps: CFArray?; var description: CFString?; var prompt = SecKeychainPromptSelector()
            guard SecACLCopyContents(acl, &apps, &description, &prompt) == errSecSuccess else { continue }
            if rights.contains("ACLAuthorizationPartitionID"), let description {
                partitionList = partitions(description as String)
            }
            if rights.contains("ACLAuthorizationDecrypt"), prompt.rawValue == 0 {
                // Never accept an unrestricted application list as our repair policy.
                trusted = trusted || (apps as? [SecTrustedApplication] ?? []).contains { app in
                    var data: CFData?
                    guard SecTrustedApplicationCopyData(app, &data) == errSecSuccess, let data,
                          String(decoding: (data as Data).prefix(while: { $0 != 0 }), as: UTF8.self) == "/usr/bin/security" else { return false }
                    return true
                }
            }
        }
        guard permits(partitions: partitionList, trustedSecurity: trusted, unlocked: true) else {
            throw AFPError.keychain(errSecInteractionNotAllowed)
        }
        return true
    }
    /// security -i parses commands itself, not with a shell. Hex avoids quoting secrets.
    static func writeCommand(service: String, account: String, data: Data) throws -> Data {
        func quoted(_ value: String) throws -> String {
            guard !value.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) else { throw AFPError.malformed }
            return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let hex = data.map { String(format: "%02x", $0) }.joined()
        let command = try "add-generic-password -U -a " + quoted(account) + " -s " + quoted(service) + " -X " + hex + "\n"
        // Apple's interactive parser has a 4096-byte line buffer. Never truncate JSON.
        guard command.utf8.count < 4096 else { throw AFPError.malformed }
        return Data(command.utf8)
    }
}

actor ClaudeSecurityCLI {
    static let shared = ClaudeSecurityCLI()
    private var blocked = Set<String>()
    func load(service: String) throws -> ClaudeCredential? {
        guard !blocked.contains(service) else { throw AFPError.keychain(errSecInteractionNotAllowed) }
        guard try ClaudeSecurityPolicy.preflight(service: service) else { return nil }
        do {
            var data = try run(["find-generic-password", "-a", NSUserName(), "-s", service, "-w"])
            // security prints one output newline in addition to the stored bytes.
            if data.last == 10 { data.removeLast() }
            return try ClaudeCredential(data: data)
        } catch {
            // A race with locking/ACL changes must not start a prompt every refresh.
            blocked.insert(service); throw error
        }
    }
    /// Read-only access to another tool's item written by the same Apple `security` writer
    /// (Antigravity uses go-keyring, which shells out to it). Never written back.
    func loadRaw(service: String, account: String) throws -> Data? {
        let key = service + "\u{0}" + account
        guard !blocked.contains(key) else { throw AFPError.keychain(errSecInteractionNotAllowed) }
        guard try ClaudeSecurityPolicy.preflight(service: service, account: account) else { return nil }
        do {
            var data = try run(["find-generic-password", "-a", account, "-s", service, "-w"])
            if data.last == 10 { data.removeLast() }
            return data
        } catch { blocked.insert(key); throw error }
    }
    func reset(service: String, account: String) { blocked.remove(service + "\u{0}" + account) }
    func reset(service: String) { blocked.remove(service) }
    func replace(_ credential: ClaudeCredential, expecting previous: ClaudeCredential, service: String) throws -> ClaudeCredential {
        guard let latest = try load(service: service) else { throw AFPError.notConfigured }
        if latest != previous { return latest }
        let command = try ClaudeSecurityPolicy.writeCommand(service: service, account: NSUserName(), data: credential.raw)
        do { _ = try run(["-i", "-q"], input: command) }
        catch { blocked.insert(service); throw error }
        // This also verifies the system writer left an ACL compatible with Claude Code.
        guard let saved = try load(service: service) else { throw AFPError.notConfigured }
        return saved
    }
    func create(_ credential: ClaudeCredential, service: String) throws {
        if try load(service: service) != nil { return }
        // No -U for migration: never overwrite a concurrently-created CLI login.
        let command = try ClaudeSecurityPolicy.writeCommand(service: service, account: NSUserName(), data: credential.raw)
        let noUpdate = Data(String(decoding: command, as: UTF8.self).replacingOccurrences(of: "add-generic-password -U ", with: "add-generic-password ").utf8)
        _ = try run(["-i", "-q"], input: noUpdate)
    }
    private func run(_ arguments: [String], input: Data? = nil) throws -> Data {
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        // Credentials never enter argv, environment, temporary files or logs.
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path]
        let out = Pipe(), pipe = Pipe()
        process.standardOutput = out; process.standardError = FileHandle.nullDevice
        process.standardInput = input == nil ? FileHandle.nullDevice : pipe.fileHandleForReading
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        let fd = out.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) != -1 else { throw AFPError.offline }
        defer { try? out.fileHandleForReading.close(); try? out.fileHandleForWriting.close(); try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
        try process.run()
        try? out.fileHandleForWriting.close(); try? pipe.fileHandleForReading.close()
        if let input { try pipe.fileHandleForWriting.write(contentsOf: input) }
        try? pipe.fileHandleForWriting.close()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() } }
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        var result = Data()
        func drain() throws {
            var bytes = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = Darwin.read(fd, &bytes, bytes.count)
                if count > 0 {
                    guard result.count + count <= 65536 else { throw AFPError.malformed }
                    result.append(contentsOf: bytes.prefix(count))
                } else if count == 0 || errno == EAGAIN { return }
                else if errno != EINTR { throw AFPError.offline }
            }
        }
        while done.wait(timeout: .now() + 0.02) == .timedOut {
            try drain()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw AFPError.keychain(errSecInteractionNotAllowed) }
        }
        try drain()
        guard process.terminationStatus == 0 else { throw AFPError.keychain(errSecAuthFailed) }
        return result
    }
}
