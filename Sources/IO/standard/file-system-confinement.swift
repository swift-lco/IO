import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Roots that every filesystem operation must stay inside, checked by the
/// kernel at the moment of the operation rather than beforehand.
///
/// While a confinement is active (`FileSystem.confined`), `FileSystem`,
/// `FileInspector` and `SystemFileDestination` act on a path this way:
///
/// 1. the parent directory is resolved to its canonical physical path;
/// 2. that path plus the final component must lie inside a root and pass
///    `validate`;
/// 3. the parent is opened with `O_NOFOLLOW_ANY`, so a symlink anywhere in it,
///    including one swapped in after step 1, fails with `ELOOP`;
/// 4. the operation acts on the final component through that descriptor
///    (`openat`, `renameatx_np`, `unlinkat`, `mkdirat`, `clonefileat`), never
///    following a link there. Operations that follow a final link
///    (writing through it, `exists`) follow it one validated hop at a time.
///
/// So a link planted between authorization and the operation cannot send the
/// operation outside the roots: the kernel refuses it.
///
/// Darwin opens the parent with `O_NOFOLLOW_ANY`; Linux walks to it one
/// component at a time with `O_NOFOLLOW` (one open per component), and renames
/// a file without replacing through `linkat`. Other platforms check
/// containment before the operation only.
public struct FileSystemConfinement: Sendable {
    public struct Root: Sendable, Hashable {
        /// The root as configured (may pass through links, e.g. `/var`).
        public let url: URL
        /// Its canonical physical path.
        public let physicalPath: String
    }

    /// What an operation does at a path.
    public enum Access: Sendable, Hashable {
        /// Metadata and directory listings.
        case inspect
        /// File contents: opening for reading, or the source of a copy.
        case read
        /// Anything that creates, changes or removes.
        case write
    }

    /// Called with each physical path an operation will act on, the same path
    /// as seen under its configured root, and what the operation does there.
    /// Throw to refuse it (a deny rule, a read-only root). Runs without the
    /// confinement.
    public typealias Validation = @Sendable (_ physical: URL, _ logical: URL, _ access: Access) throws -> Void

    public let roots: [Root]
    public let validate: Validation?
    /// False: a final symlink is never followed, even one inside the roots
    /// (a workspace with `symlinks: .never`). Links in parents always fail.
    public let followsLinks: Bool

    public init(
        roots: [URL],
        followsLinks: Bool = true,
        validate: Validation? = nil
    ) {
        self.followsLinks = followsLinks
        self.roots = roots.map {
            Root(
                url: $0.standardizedFileURL,
                physicalPath: NativeConfinedFileSystem.realPath(
                    $0.standardizedFileURL.path
                ) ?? $0.standardizedFileURL.path
            )
        }
        self.validate = validate
    }

    /// The configured-root form of a physical path, or nil when no root holds it.
    public func logical(
        _ physicalPath: String
    ) -> URL? {
        for root in roots.sorted(by: { $0.physicalPath.count > $1.physicalPath.count }) {
            if physicalPath == root.physicalPath {
                return root.url
            }

            let prefix = root.physicalPath == "/" ? "/" : root.physicalPath + "/"
            if physicalPath.hasPrefix(prefix) {
                return root.url.appendingPathComponent(
                    String(physicalPath.dropFirst(prefix.count))
                )
            }
        }

        return nil
    }

    /// Refuses `physicalPath` unless a root holds it and `validate` allows it.
    func require(
        _ physicalPath: String,
        _ access: Access
    ) throws {
        guard let logical = logical(physicalPath) else {
            throw FileSystemConfinementError.outsideRoots(
                URL(fileURLWithPath: physicalPath)
            )
        }

        if let validate {
            try FileSystem.unconfined {
                try validate(
                    URL(fileURLWithPath: physicalPath),
                    logical,
                    access
                )
            }
        }
    }
}

public enum FileSystemConfinementError: Error, Sendable, Hashable, LocalizedError {
    /// The path resolves outside every confinement root.
    case outsideRoots(URL)
    /// A final component led through more than 40 links.
    case symlinkLimit(URL)
    /// A final component is a link and the confinement follows none.
    case symlinkNotFollowed(URL)
    /// The operation has no confined form (a non-regular replace, say).
    case unsupported(String, URL)

    public var errorDescription: String? {
        switch self {
        case .outsideRoots(let url):
            return "Path resolves outside the confined roots: \(url.path)"
        case .symlinkLimit(let url):
            return "Too many symbolic links at: \(url.path)"
        case .symlinkNotFollowed(let url):
            return "Symbolic links are not followed: \(url.path)"
        case .unsupported(let operation, let url):
            return "\(operation) has no confined form for: \(url.path)"
        }
    }
}

public extension FileSystem {
    /// The confinement active for this task, if any.
    static var confinement: FileSystemConfinement? {
        activeConfinement
    }

    /// Runs `body` with every `FileSystem` operation confined to `confinement`
    /// (nil runs it as is).
    static func confined<T>(
        _ confinement: FileSystemConfinement?,
        _ body: () throws -> T
    ) rethrows -> T {
        guard let confinement else {
            return try body()
        }

        return try $activeConfinement.withValue(
            confinement,
            operation: body
        )
    }

    /// `confined` for async work: every operation in `body` and the tasks it
    /// awaits is confined (task-local).
    nonisolated(nonsending) static func confined<T>(
        _ confinement: FileSystemConfinement?,
        _ body: nonisolated(nonsending) () async throws -> T
    ) async rethrows -> T {
        guard let confinement else {
            return try await body()
        }

        return try await $activeConfinement.withValue(
            confinement,
            operation: body
        )
    }

    /// Runs `body` without any confinement: for trusted locations outside the
    /// roots, such as a host's record or backup store.
    static func unconfined<T>(
        _ body: () throws -> T
    ) rethrows -> T {
        guard activeConfinement != nil else {
            return try body()
        }

        return try $activeConfinement.withValue(
            nil,
            operation: body
        )
    }
}
