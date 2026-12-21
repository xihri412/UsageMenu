import Foundation
import Darwin

/// Run once, on the main thread, before constructing providers or spawning children.
public enum StartupEnvironment {
    public static var privateDirectory: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/com.usagemenu.personal/tmp").path
    }
    public static let keys = ["TMPDIR", "TMP", "TEMP"]
    public enum Failure: Error { case noWritableDirectory, environmentUpdate }

    public static func isUsable(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            && directory.boolValue && access(path, W_OK | X_OK) == 0
    }

    public static func preparePrivateDirectory(_ path: String) -> Bool {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == geteuid(), chmod(path, 0o700) == 0 else { return false }
            return isUsable(path)
        } catch { return false }
    }

    /// Valid inherited values are preserved, including differing values. A repair normalizes all three.
    @discardableResult public static func repair(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        privateDirectory: String = StartupEnvironment.privateDirectory,
        isUsable: (String) -> Bool = StartupEnvironment.isUsable,
        preparePrivate: (String) -> Bool = StartupEnvironment.preparePrivateDirectory,
        write: (String, String) -> Bool = { setenv($0, $1, 1) == 0 }
    ) throws -> String? {
        guard !keys.allSatisfy({ environment[$0].map(isUsable) == true }) else { return nil }
        let path: String
        if preparePrivate(privateDirectory) && isUsable(privateDirectory) { path = privateDirectory }
        else if isUsable("/tmp") { path = "/tmp" }
        else { throw Failure.noWritableDirectory }
        for key in keys {
            guard write(key, path) else { throw Failure.environmentUpdate }
        }
        return path
    }
    /// Launch commands may delete a directory after startup passed. Revalidate each child's snapshot.
    /// Do not mutate the process-wide environment from concurrent provider queues.
    public static func childEnvironment(_ environment: [String: String],
                                        privateDirectory: String = StartupEnvironment.privateDirectory) throws -> [String: String] {
        var result = environment
        try repair(environment: environment, privateDirectory: privateDirectory,
                   write: { result[$0] = $1; return true })
        return result
    }

}
