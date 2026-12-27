import Foundation
import Darwin

/// Prevents two SingAR `.app` bundles (e.g. `/Applications/SingAR.app` and a local
/// build copy) from running simultaneously and competing for hotkeys, mic, and logs.
/// Uses an advisory POSIX `flock` held for the lifetime of the process (automatically
/// released by the kernel even after SIGKILL/crash).
final class SingleInstanceGuard {

    static let shared = SingleInstanceGuard()

    private let lockFileURL: URL
    private let stateLock = NSLock()
    private var fileDescriptor: Int32 = -1

    init(lockFileURL: URL? = nil) {
        if let lockFileURL {
            self.lockFileURL = lockFileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let dir = appSupport.appendingPathComponent("SingAR", isDirectory: true)
            self.lockFileURL = dir.appendingPathComponent(".singar.lock")
        }
    }

    deinit {
        release()
    }

    /// Attempts to acquire the exclusive process lock without blocking.
    /// Returns `true` if this process is the sole owner, `false` if another live
    /// instance already holds the lock.
    @discardableResult
    func acquire() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if fileDescriptor >= 0 {
            return true
        }

        let dir = lockFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fd = open(lockFileURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            // Fail-open if the lockfile itself cannot be opened (e.g. read-only FS).
            return true
        }

        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            // Write current PID for diagnostics.
            let pidLine = "\(getpid())\n"
            ftruncate(fd, 0)
            lseek(fd, 0, SEEK_SET)
            _ = pidLine.withCString { ptr in
                write(fd, ptr, strlen(ptr))
            }
            fileDescriptor = fd
            return true
        } else {
            close(fd)
            return false
        }
    }

    func release() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard fileDescriptor >= 0 else { return }
        _ = flock(fileDescriptor, LOCK_UN)
        close(fileDescriptor)
        fileDescriptor = -1
    }
}
