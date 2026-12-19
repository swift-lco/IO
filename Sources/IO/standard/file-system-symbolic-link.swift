import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public extension FileSystem {
    var link: Link {
        .init()
    }

    /// Symbolic links: create one, read where it points, and point it
    /// elsewhere atomically. Native on every implementation (`symlink(2)`,
    /// `readlink(2)`, `rename(2)`); Foundation adds nothing here.
    ///
    /// The destination is stored as given: a relative destination resolves
    /// against the link's directory when followed, an absolute one does not
    /// depend on where the link is.
    struct Link: Sendable {
        public init() {}
    }
}

public extension FileSystem.Link {
    /// Creates `link` pointing at `destination`. One `symlink(2)`. Fails with
    /// `.already_exists` when anything is at `link`, a dangling link included.
    func create(
        _ link: URL,
        pointingTo destination: String
    ) throws {
        try Self.confine(link: link, destination: destination)
        let url = link.standardizedFileURL
        try Self.validate(destination, link: url, operation: .create_symbolic_link)
        guard url.withUnsafeFileSystemRepresentation({ path in
            path.map { symlink(destination, $0) == 0 } ?? false
        }) else {
            throw FileSystemError(operation: .create_symbolic_link, url: url, errno: errno)
        }
    }

    /// Where `link` points, exactly as stored. One `readlink(2)`. Fails with
    /// `.invalid_argument` when `link` is not a symbolic link.
    func destination(
        _ link: URL
    ) throws -> String {
        if let confinement = FileSystem.activeConfinement {
            try NativeConfinedFileSystem.precheck(link, confinement)
        }
        let url = link.standardizedFileURL
        // PATH_MAX bounds what symlink(2) stores, so this is one readlink(2);
        // the loop only guards systems that store more
        var capacity = Int(PATH_MAX) + 1
        while true {
            var buffer = [CChar](repeating: 0, count: capacity)
            let count = url.withUnsafeFileSystemRepresentation { path -> Int in
                guard let path else { errno = EINVAL; return -1 }
                return readlink(path, &buffer, capacity)
            }
            guard count >= 0 else {
                throw FileSystemError(operation: .read_symbolic_link, url: url, errno: errno)
            }
            if count < capacity {
                return String(decoding: buffer[..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            capacity *= 4
        }
    }

    /// Points `link` at `destination`, atomically: a new link beside it
    /// (`symlink(2)`), then `rename(2)` over `link`. Whoever follows `link`
    /// sees the old destination or the new one, never neither. `link` may be
    /// missing, a link or a file; a directory is refused (`rename` fails), and
    /// on any failure the temporary link is removed (`unlink(2)`), so
    /// `link` is as it was. Two syscalls on success.
    func point(
        _ link: URL,
        to destination: String
    ) throws {
        try Self.confine(link: link, destination: destination)
        let url = link.standardizedFileURL
        try Self.validate(destination, link: url, operation: .create_symbolic_link)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).link-\(UUID().uuidString)")

        guard temporary.withUnsafeFileSystemRepresentation({ path in
            path.map { symlink(destination, $0) == 0 } ?? false
        }) else {
            throw FileSystemError(operation: .create_symbolic_link, url: url, errno: errno)
        }

        let renamed = temporary.withUnsafeFileSystemRepresentation { from in
            url.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { errno = EINVAL; return false }
                return rename(from, to) == 0
            }
        }
        guard renamed else {
            let code = errno
            _ = temporary.withUnsafeFileSystemRepresentation { path in path.map { unlink($0) } }
            throw FileSystemError(operation: .create_symbolic_link, url: url, errno: code)
        }
    }

    private static func validate(
        _ destination: String,
        link: URL,
        operation: FileSystemError.Operation
    ) throws {
        guard !destination.isEmpty, !destination.utf8.contains(0) else {
            throw FileSystemError(operation: operation, url: link, errno: EINVAL)
        }
    }

    /// Under a confinement both the link and what it points at must lie inside.
    private static func confine(
        link: URL,
        destination: String
    ) throws {
        guard let confinement = FileSystem.activeConfinement else { return }
        try NativeConfinedFileSystem.precheck(link, confinement)
        let target = destination.hasPrefix("/")
            ? URL(fileURLWithPath: destination)
            : link.standardizedFileURL.deletingLastPathComponent().appendingPathComponent(destination)
        try NativeConfinedFileSystem.precheck(target, confinement)
    }
}
