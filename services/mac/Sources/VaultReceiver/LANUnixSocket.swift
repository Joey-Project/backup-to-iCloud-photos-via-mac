import Darwin
import Foundation

enum LANUnixSocketPath {
    static func isSafeAndUnused(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count < 104,
              !path.hasSuffix("/") else { return false }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        let components = parent.split(separator: "/").map(String.init)
        var existing = stat()
        guard !components.isEmpty,
              components.allSatisfy({ $0 != "." && $0 != ".." }),
              url.path == path,
              parent == "/" + components.joined(separator: "/"),
              url.lastPathComponent != ".", url.lastPathComponent != "..",
              lstat(path, &existing) != 0, errno == ENOENT else { return false }

        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { _ = close(descriptor) }
        for (index, component) in components.enumerated() {
            let next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { return false }
            _ = close(descriptor)
            descriptor = next
            var info = stat()
            guard fstat(descriptor, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == 0 || info.st_uid == getuid() else { return false }
            if index == components.count - 1 {
                guard info.st_uid == getuid(), (info.st_mode & 0o077) == 0 else { return false }
            } else {
                let stickyRootDirectory = info.st_uid == 0 && (info.st_mode & S_ISVTX) != 0
                guard stickyRootDirectory || (info.st_mode & 0o022) == 0 else { return false }
            }
        }
        return true
    }

    static func isPrivateSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
            && (info.st_mode & S_IFMT) == S_IFSOCK
            && info.st_uid == getuid()
            && (info.st_mode & 0o077) == 0
    }
}
