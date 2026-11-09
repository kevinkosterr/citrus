import Foundation

/// One Citrus at a time: the first launch holds an exclusive lock on a file in Application Support,
/// so a bundled app and a `swift run` build exclude each other too. The lock goes with the process.
enum SingleInstance {
    private static var lockFD: Int32 = -1

    /// `false` when another Citrus already holds the lock.
    static func claim() -> Bool {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("Citrus")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent("Citrus.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        // A lock file we cannot open should not keep Citrus from starting.
        guard fd >= 0 else { return true }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return false
        }
        lockFD = fd
        return true
    }
}
