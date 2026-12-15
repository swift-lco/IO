import Foundation

public struct FileSystem: Sendable {
    enum Implementation: Sendable {
        case foundation
        case c
    }

    /// Foundation-backed implementation retained as an explicit
    /// compatibility and performance-reference path.
    public static let foundation = Self(
        implementation: .foundation
    )

    /// C/POSIX-backed filesystem implementation. Metadata,
    /// enumeration, existence, emptiness probes, canonical symlink
    /// resolution, namespace mutation, and the characterized Darwin
    /// regular-file replace path use native C/POSIX interfaces.
    /// Copy and non-regular replacement compatibility paths remain
    /// Foundation-backed until their dedicated convergence passes.
    public static let c = Self(
        implementation: .c
    )

    /// Default implementation selected after semantic-equivalence
    /// and crossover benchmarking against the Foundation reference.
    public static let `default` = c

    let implementation: Implementation

    /// See `FileSystemConfinement`. Read once per operation; unset costs no
    /// syscall.
    @TaskLocal static var activeConfinement: FileSystemConfinement?

    public init() {
        self.implementation = .c
    }

    private init(
        implementation: Implementation
    ) {
        self.implementation = implementation
    }

    public var directory: Directory {
        .init(
            implementation: implementation
        )
    }

    public func exists(
        _ url: URL
    ) -> Bool {
        if let confinement = Self.activeConfinement {
            #if canImport(Darwin) || canImport(Glibc)
            return NativeConfinedFileSystem.exists(url, confinement)
            #else
            guard (try? NativeConfinedFileSystem.precheck(url, confinement)) != nil else { return false }
            #endif
        }

        switch implementation {
        case .foundation:
            return FileManager.default.fileExists(
                atPath: url.standardizedFileURL.path
            )

        case .c:
            return NativeFileSystem.exists(
                url
            )
        }
    }

    /// Whether `url` is a regular file this process may execute, following
    /// symlinks: a dangling link, a directory or a file without execute
    /// permission is not.
    public func isExecutable(
        _ url: URL
    ) -> Bool {
        switch implementation {
        case .foundation:
            var isDirectory: ObjCBool = false
            let path = url.standardizedFileURL.path
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                && !isDirectory.boolValue
                && FileManager.default.isExecutableFile(atPath: path)

        case .c:
            return NativeFileSystem.isExecutable(
                url
            )
        }
    }

    /// Sets the POSIX permission bits of `url` (e.g. `0o600`), following symlinks.
    /// One `chmod` on the native path.
    public func setPermissions(
        _ url: URL,
        _ mode: mode_t
    ) throws {
        if let confinement = Self.activeConfinement {
            #if canImport(Darwin) || canImport(Glibc)
            return try NativeConfinedFileSystem.setPermissions(url, mode, confinement)
            #else
            try NativeConfinedFileSystem.precheck(url, confinement)
            #endif
        }

        switch implementation {
        case .foundation:
            try FileManager.default.setAttributes(
                [
                    .posixPermissions: NSNumber(
                        value: mode
                    ),
                ],
                ofItemAtPath: url.standardizedFileURL.path
            )

        case .c:
            try NativeFileSystemMutation.setPermissions(
                url,
                mode
            )
        }
    }

    public func copy(
        _ source: URL,
        to destination: URL
    ) throws {
        if let confinement = Self.activeConfinement {
            #if canImport(Darwin) || canImport(Glibc)
            return try NativeConfinedFileSystem.copy(source, to: destination, confinement)
            #else
            try NativeConfinedFileSystem.precheck(source, confinement)
            try NativeConfinedFileSystem.precheck(destination, confinement)
            #endif
        }

        switch implementation {
        case .foundation:
            try FileManager.default.copyItem(
                at: source.standardizedFileURL,
                to: destination.standardizedFileURL
            )

        case .c:
            try NativeFileSystemMutation.copy(
                source,
                to: destination
            )
        }
    }

    public func move(
        _ source: URL,
        to destination: URL
    ) throws {
        if let confinement = Self.activeConfinement {
            #if canImport(Darwin) || canImport(Glibc)
            return try NativeConfinedFileSystem.move(source, to: destination, confinement)
            #else
            try NativeConfinedFileSystem.precheck(source, confinement)
            try NativeConfinedFileSystem.precheck(destination, confinement)
            #endif
        }

        switch implementation {
        case .foundation:
            try FileManager.default.moveItem(
                at: source.standardizedFileURL,
                to: destination.standardizedFileURL
            )

        case .c:
            try NativeFileSystemMutation.move(
                source,
                to: destination
            )
        }
    }

    /// Atomically replaces `original` with `replacement`, consuming the
    /// replacement path. With `followingSymlinks`, a symlink at `original` is
    /// kept and the file it points to is replaced; the `.c` implementation pays
    /// for that check only when its regular-file fast path declines.
    public func replace(
        _ original: URL,
        with replacement: URL,
        followingSymlinks: Bool = false
    ) throws {
        if let confinement = Self.activeConfinement {
            #if canImport(Darwin) || canImport(Glibc)
            return try NativeConfinedFileSystem.replace(original, with: replacement, followingSymlinks: followingSymlinks, confinement)
            #else
            try NativeConfinedFileSystem.precheck(original, confinement)
            try NativeConfinedFileSystem.precheck(replacement, confinement)
            #endif
        }

        switch implementation {
        case .foundation:
            let target = followingSymlinks
                ? original.resolvingSymlinksInPath()
                : original

            _ = try FileManager.default.replaceItemAt(
                target.standardizedFileURL,
                withItemAt:
                    replacement.standardizedFileURL
            )

        case .c:
            try NativeFileSystemMutation.replace(
                original,
                with: replacement,
                followingSymlinks: followingSymlinks
            )
        }
    }

    public func remove(
        _ url: URL
    ) throws {
        if let confinement = Self.activeConfinement {
            #if canImport(Darwin) || canImport(Glibc)
            return try NativeConfinedFileSystem.remove(url, confinement)
            #else
            try NativeConfinedFileSystem.precheck(url, confinement)
            #endif
        }

        switch implementation {
        case .foundation:
            try FileManager.default.removeItem(
                at: url.standardizedFileURL
            )

        case .c:
            try NativeFileSystemMutation.remove(
                url
            )
        }
    }

    public func resolve(
        _ url: URL
    ) -> URL {
        if let confinement = Self.activeConfinement {
            #if canImport(Darwin) || canImport(Glibc)
            if let followed = try? NativeConfinedFileSystem.followed(url, confinement, operation: .inspect) {
                return followed
            }
            #else
            _ = confinement
            #endif
        }

        switch implementation {
        case .foundation:
            return url
                .resolvingSymlinksInPath()
                .standardizedFileURL

        case .c:
            return NativeFileSystem.resolve(
                url
            )
        }
    }

    /// The first symbolic link among `url`'s components below `base`
    /// (`base` and its ancestors are not checked). `nil` when the path has
    /// none, including when a missing component ends it. Always native: one
    /// `fstatat` on Darwin when there is no link.
    public func firstSymlink(
        in url: URL,
        below base: URL
    ) throws -> FileSymlink? {
        try NativeSymlinkScan.first(
            in: url,
            below: base
        )
    }
}

public extension FileSystem {
    struct Directory: Sendable {
        let implementation: Implementation

        public init() {
            self.implementation = .c
        }

        fileprivate init(
            implementation: Implementation
        ) {
            self.implementation = implementation
        }

        public func create(
            _ url: URL,
            intermediates: Bool = true,
            attributes: [FileAttributeKey: Any]? = nil
        ) throws {
            if let confinement = FileSystem.activeConfinement {
            #if canImport(Darwin) || canImport(Glibc)
            return try NativeConfinedFileSystem.createDirectory(url, intermediates: intermediates, confinement)
            #else
            try NativeConfinedFileSystem.precheck(url, confinement)
            #endif
        }

        switch implementation {
            case .foundation:
                try FileManager.default.createDirectory(
                    at: url.standardizedFileURL,
                    withIntermediateDirectories: intermediates,
                    attributes: attributes
                )

            case .c:
                try NativeFileSystemMutation.createDirectory(
                    url,
                    intermediates: intermediates,
                    attributes: attributes
                )
            }
        }

        public func contents(
            _ url: URL,
            properties: [URLResourceKey]? = nil,
            options: FileManager.DirectoryEnumerationOptions = []
        ) throws -> [URL] {
            #if canImport(Darwin) || canImport(Glibc)
            if let confinement = FileSystem.activeConfinement {
                return try NativeConfinedFileSystem.entries(
                    url,
                    recursive: false,
                    skipsHidden: options.contains(.skipsHiddenFiles),
                    confinement
                ).map(\.url)
            }
            #else
            if let confinement = FileSystem.activeConfinement {
                try NativeConfinedFileSystem.precheck(url, confinement)
            }
            #endif

            let url = url.standardizedFileURL

            do {
                return try FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: properties,
                    options: options
                )
            } catch {
                if let error = FileSystemError.wrapping(
                    error,
                    operation: .enumerate_directory,
                    url: url
                ) {
                    throw error
                }

                throw error
            }
        }

        public func entries(
            _ url: URL,
            recursive: Bool = false,
            options:
                FileManager.DirectoryEnumerationOptions = []
        ) throws -> [FileSystemEntry] {
            #if canImport(Darwin) || canImport(Glibc)
            if let confinement = FileSystem.activeConfinement {
                return try NativeConfinedFileSystem.entries(
                    url,
                    recursive: recursive,
                    skipsHidden: options.contains(.skipsHiddenFiles),
                    confinement
                )
            }
            #else
            if let confinement = FileSystem.activeConfinement {
                try NativeConfinedFileSystem.precheck(url, confinement)
            }
            #endif

            switch implementation {
            case .foundation:
                let keys: Set<URLResourceKey> = [
                    .isRegularFileKey,
                    .isDirectoryKey,
                    .isSymbolicLinkKey,
                ]

                let urls = try contents(
                    url,
                    properties: Array(
                        keys
                    ),
                    options: options
                )

                let direct = try urls.compactMap {
                    child in

                    try entry(
                        for: child,
                        keys: keys
                    )
                }

                guard recursive else {
                    return direct
                }

                var result = direct

                for child in direct
                where child.kind == .directory
                {
                    result.append(
                        contentsOf: try entries(
                            child.url,
                            recursive: true,
                            options: options
                        )
                    )
                }

                return result

            case .c:
                guard recursive else {
                    return try NativeFileSystem.entries(
                        url,
                        options: options
                    )
                }

                return try NativeFileSystem.recursiveEntries(
                    url,
                    options: options
                )
            }
        }

        func isEmpty(
            _ url: URL
        ) throws -> Bool {
            if FileSystem.activeConfinement != nil {
                return try entries(url).isEmpty
            }

            switch implementation {
            case .foundation:
                let url = url.standardizedFileURL

                do {
                    return try FileManager.default.contentsOfDirectory(
                        at: url,
                        includingPropertiesForKeys: nil
                    ).isEmpty
                } catch {
                    if let error = FileSystemError.wrapping(
                        error,
                        operation: .probe_directory_empty,
                        url: url
                    ) {
                        throw error
                    }

                    throw error
                }

            case .c:
                return try NativeFileSystem.isEmpty(
                    url
                )
            }
        }

        private func entry(
            for child: URL,
            keys: Set<URLResourceKey>
        ) throws -> FileSystemEntry? {
            let values: URLResourceValues

            do {
                values = try child.resourceValues(
                    forKeys: keys
                )
            } catch {
                if isMissingFileError(
                    error
                ) {
                    return nil
                }

                if let error = FileSystemError.wrapping(
                    error,
                    operation: .inspect_directory_entry,
                    url: child
                ) {
                    throw error
                }

                throw error
            }

            let kind: FileKind

            if values.isSymbolicLink == true {
                kind = .symlink
            } else if values.isDirectory == true {
                kind = .directory
            } else if values.isRegularFile == true {
                kind = .file
            } else {
                kind = .other
            }

            return .init(
                url: child,
                kind: kind
            )
        }

        private func isMissingFileError(
            _ error: Error
        ) -> Bool {
            let error =
                error as NSError

            guard error.domain
                    == NSCocoaErrorDomain
            else {
                return false
            }

            return error.code
                == CocoaError
                .Code
                .fileNoSuchFile
                .rawValue
                || error.code
                    == CocoaError
                    .Code
                    .fileReadNoSuchFile
                    .rawValue
        }
    }
}
