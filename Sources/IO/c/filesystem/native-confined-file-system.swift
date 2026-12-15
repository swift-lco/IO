import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `FileSystemConfinement`'s operations. Each acts through a parent directory
/// opened with `O_NOFOLLOW_ANY` at a canonical path that the confinement
/// allowed, and on the final component with `*at` calls that never follow it.
///
/// Not benchmark-selected: this path runs only while a confinement is active
/// (workspace mutations) and costs one `realpath` and one directory open per
/// path on top of the operation itself.
enum NativeConfinedFileSystem {
    static let symlinkLimit = 40

    /// `realpath(3)`: the canonical physical path, or nil when it does not exist.
    static func realPath(
        _ path: String
    ) -> String? {
        guard let resolved = path.withCString({ realpath($0, nil) }) else {
            return nil
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Without `O_NOFOLLOW_ANY` (Linux): containment is checked before the
    /// operation, which then runs as usual. The race stays open there.
    static func precheck(
        _ url: URL,
        _ confinement: FileSystemConfinement
    ) throws {
        let standardized = url.standardizedFileURL
        var directory = standardized.deletingLastPathComponent()
        var tail = [standardized.lastPathComponent]

        while realPath(directory.path) == nil, directory.path != "/" {
            tail.insert(directory.lastPathComponent, at: 0)
            directory = directory.deletingLastPathComponent()
        }

        let physical = (realPath(directory.path) ?? directory.path) + "/" + tail.joined(separator: "/")
        try confinement.require(physical, .write)
    }

    /// A parent directory held open, and the final component to act on.
    final class Parent {
        let descriptor: Int32
        let directoryPath: String
        let leaf: String

        var physicalPath: String {
            directoryPath == "/" ? "/" + leaf : directoryPath + "/" + leaf
        }

        init(descriptor: Int32, directoryPath: String, leaf: String) {
            self.descriptor = descriptor
            self.directoryPath = directoryPath
            self.leaf = leaf
        }

        deinit {
            close(descriptor)
        }
    }

    /// Opens a directory by canonical path; any symlink in it fails with ELOOP.
    static func openDirectory(
        _ physicalPath: String,
        operation: FileSystemError.Operation,
        url: URL
    ) throws -> Int32 {
        #if canImport(Darwin)
        let descriptor = physicalPath.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        }

        guard descriptor >= 0 else {
            throw FileSystemError(operation: operation, url: url, errno: errno)
        }

        return descriptor
        #else
        // No O_NOFOLLOW_ANY: walk from `/`, one component at a time, never
        // following a link. Same guarantee, one open per component.
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw FileSystemError(operation: operation, url: url, errno: errno)
        }

        for component in physicalPath.split(separator: "/") {
            let next = openat(
                descriptor,
                String(component),
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
            let code = errno
            close(descriptor)

            guard next >= 0 else {
                throw FileSystemError(operation: operation, url: url, errno: code)
            }
            descriptor = next
        }

        return descriptor
        #endif
    }

    /// Renames without replacing an existing entry. Darwin: one
    /// `renameatx_np(RENAME_EXCL)`. Linux: `linkat` + `unlinkat` for a file
    /// (atomic no-replace); a directory is checked, then renamed, inside the
    /// directories already held, so the gap cannot leave them.
    static func renameNoReplace(
        _ fromDirectory: Int32,
        _ fromName: String,
        _ toDirectory: Int32,
        _ toName: String
    ) -> Int32 {
        #if canImport(Darwin)
        return renameatx_np(fromDirectory, fromName, toDirectory, toName, UInt32(RENAME_EXCL))
        #else
        var info = stat()
        guard fstatat(fromDirectory, fromName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return -1
        }

        if info.st_mode & mode_t(S_IFMT) != mode_t(S_IFDIR) {
            guard linkat(fromDirectory, fromName, toDirectory, toName, 0) == 0 else {
                return -1
            }
            return unlinkat(fromDirectory, fromName, 0)
        }

        var existing = stat()
        if fstatat(toDirectory, toName, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            errno = EEXIST
            return -1
        }
        return renameat(fromDirectory, fromName, toDirectory, toName)
        #endif
    }

    /// The parent of `url`, canonical, checked and open; `url`'s own final
    /// component is not followed. The parent must exist.
    static func parent(
        of url: URL,
        _ confinement: FileSystemConfinement,
        operation: FileSystemError.Operation,
        access: FileSystemConfinement.Access
    ) throws -> Parent {
        let standardized = url.standardizedFileURL
        let leaf = standardized.lastPathComponent

        guard !leaf.isEmpty, leaf != "/", leaf != ".", leaf != ".." else {
            throw FileSystemError(operation: operation, url: url, errno: EINVAL)
        }

        let directory = standardized.deletingLastPathComponent().path

        guard let physicalDirectory = realPath(directory) else {
            throw FileSystemError(operation: operation, url: url, errno: errno == 0 ? ENOENT : errno)
        }

        let parent = Parent(
            descriptor: try openDirectory(physicalDirectory, operation: operation, url: url),
            directoryPath: physicalDirectory,
            leaf: leaf
        )

        try confinement.require(parent.physicalPath, access)
        return parent
    }

    /// The parent of `url` after following a final symlink, one checked hop
    /// at a time, until the final component is not a link (or does not exist).
    /// The parent comes back open: the operation acts on exactly the
    /// directory that was checked.
    static func followedParent(
        _ url: URL,
        _ confinement: FileSystemConfinement,
        operation: FileSystemError.Operation,
        access: FileSystemConfinement.Access
    ) throws -> Parent {
        var current = url

        for _ in 0..<symlinkLimit {
            let parent = try parent(of: current, confinement, operation: operation, access: access)
            var info = stat()

            guard fstatat(parent.descriptor, parent.leaf, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK)
            else {
                return parent
            }

            guard confinement.followsLinks else {
                throw FileSystemConfinementError.symlinkNotFollowed(current)
            }

            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let count = readlinkat(parent.descriptor, parent.leaf, &buffer, Int(PATH_MAX))

            guard count >= 0 else {
                throw FileSystemError(operation: operation, url: current, errno: errno)
            }

            let target = String(
                decoding: buffer[0..<count].map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )

            current = target.hasPrefix("/")
                ? URL(fileURLWithPath: target)
                : URL(fileURLWithPath: parent.directoryPath).appendingPathComponent(target)
        }

        throw FileSystemConfinementError.symlinkLimit(url)
    }

    /// The physical URL `url` leads to, a final link followed.
    static func followed(
        _ url: URL,
        _ confinement: FileSystemConfinement,
        operation: FileSystemError.Operation
    ) throws -> URL {
        URL(
            fileURLWithPath: try followedParent(url, confinement, operation: operation, access: .inspect).physicalPath
        )
    }

    // MARK: - inspection

    static func inspect(
        _ url: URL,
        followingSymlinks: Bool,
        _ confinement: FileSystemConfinement
    ) throws -> FileMetadataSnapshot {
        let missing = FileMetadataSnapshot(
            url: url.standardizedFileURL,
            existed: false,
            byteCount: nil,
            modifiedAt: nil,
            identity: nil,
            kind: nil
        )

        do {
            let parent = followingSymlinks
                ? try followedParent(url, confinement, operation: .inspect, access: .inspect)
                : try parent(of: url, confinement, operation: .inspect, access: .inspect)
            var info = stat()

            guard fstatat(parent.descriptor, parent.leaf, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                let code = errno
                if code == ENOENT || code == ENOTDIR {
                    return missing
                }
                throw FileSystemError(operation: .inspect, url: url, errno: code)
            }

            return NativeFileSystem.snapshot(
                url: url.standardizedFileURL,
                info: info
            )
        } catch let error as FileSystemError
            where error.errno == ENOENT || error.errno == ENOTDIR
        {
            return missing
        }
    }

    static func exists(
        _ url: URL,
        _ confinement: FileSystemConfinement
    ) -> Bool {
        (try? inspect(url, followingSymlinks: true, confinement).existed) ?? false
    }

    // MARK: - files

    /// Opens a file for writing. `.create` never follows a final link (and
    /// fails on one, as `O_EXCL` does); `.truncate` and `.append` write through
    /// it, as an unconfined open does.
    static func openForWriting(
        _ path: String,
        flags: Int32,
        followsFinalLink: Bool,
        permissions: mode_t,
        _ confinement: FileSystemConfinement
    ) throws -> Int32 {
        let url = URL(fileURLWithPath: path)
        let parent = followsFinalLink
            ? try followedParent(url, confinement, operation: .open, access: .write)
            : try parent(of: url, confinement, operation: .open, access: .write)

        while true {
            let descriptor = openat(parent.descriptor, parent.leaf, flags | O_NOFOLLOW, permissions)
            if descriptor >= 0 {
                return descriptor
            }
            if errno == EINTR {
                continue
            }
            throw FileSystemError(operation: .open, url: url, errno: errno)
        }
    }

    /// Opens a file for reading, through a final link one checked hop at a
    /// time, as an unconfined open follows it.
    static func openForReading(
        _ path: String,
        flags: Int32,
        _ confinement: FileSystemConfinement
    ) throws -> Int32 {
        let url = URL(fileURLWithPath: path)
        let parent = try followedParent(url, confinement, operation: .open, access: .read)

        while true {
            let descriptor = openat(parent.descriptor, parent.leaf, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | flags)
            if descriptor >= 0 {
                return descriptor
            }
            if errno == EINTR {
                continue
            }
            throw FileSystemError(operation: .open, url: url, errno: errno)
        }
    }

    static func setPermissions(
        _ url: URL,
        _ mode: mode_t,
        _ confinement: FileSystemConfinement
    ) throws {
        let parent = try followedParent(url, confinement, operation: .set_permissions, access: .write)

        #if canImport(Darwin)
        guard fchmodat(parent.descriptor, parent.leaf, mode, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw FileSystemError(operation: .set_permissions, url: url, errno: errno)
        }
        #else
        // Linux fchmodat has no working AT_SYMLINK_NOFOLLOW: open the entry
        // without following it and change the descriptor.
        let descriptor = openat(parent.descriptor, parent.leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw FileSystemError(operation: .set_permissions, url: url, errno: errno)
        }
        defer { close(descriptor) }
        guard fchmod(descriptor, mode) == 0 else {
            throw FileSystemError(operation: .set_permissions, url: url, errno: errno)
        }
        #endif
    }

    // MARK: - namespace

    static func move(
        _ source: URL,
        to destination: URL,
        _ confinement: FileSystemConfinement
    ) throws {
        let from = try parent(of: source, confinement, operation: .move, access: .write)
        let to = try parent(of: destination, confinement, operation: .move, access: .write)

        guard from.physicalPath != to.physicalPath else {
            var info = stat()
            guard fstatat(from.descriptor, from.leaf, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw FileSystemError(operation: .move, url: source, errno: errno)
            }
            return
        }

        if renameNoReplace(from.descriptor, from.leaf, to.descriptor, to.leaf) == 0 {
            return
        }

        let code = errno
        guard code == EXDEV else {
            throw FileSystemError(operation: .move, url: source, errno: code)
        }

        try copy(source, to: destination, confinement)
        do {
            try remove(source, confinement)
        } catch let failure as FileSystemError {
            try? remove(destination, confinement)
            throw FileSystemError(operation: .move, url: source, errno: failure.errno)
        }
    }

    /// Replaces a regular file atomically (`RENAME_SWAP`), after giving the
    /// replacement the original's mode, ACL and birth time.
    static func replace(
        _ original: URL,
        with replacement: URL,
        followingSymlinks: Bool,
        _ confinement: FileSystemConfinement
    ) throws {
        let into = followingSymlinks
            ? try followedParent(original, confinement, operation: .replace, access: .write)
            : try parent(of: original, confinement, operation: .replace, access: .write)
        let from = try parent(of: replacement, confinement, operation: .replace, access: .write)

        let originalDescriptor = openat(into.descriptor, into.leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard originalDescriptor >= 0 else {
            throw FileSystemError(operation: .replace, url: original, errno: errno)
        }
        defer { close(originalDescriptor) }

        var info = stat()
        guard fstat(originalDescriptor, &info) == 0 else {
            throw FileSystemError(operation: .replace, url: original, errno: errno)
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw FileSystemConfinementError.unsupported("replace of a non-regular file", original)
        }

        let replacementDescriptor = openat(from.descriptor, from.leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard replacementDescriptor >= 0 else {
            throw FileSystemError(operation: .replace, url: replacement, errno: errno)
        }
        defer { close(replacementDescriptor) }

        guard fchmod(replacementDescriptor, info.st_mode & 0o7777) == 0 else {
            throw FileSystemError(operation: .replace, url: replacement, errno: errno)
        }

        #if canImport(Darwin)
        if let acl = acl_get_fd_np(originalDescriptor, ACL_TYPE_EXTENDED) {
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            _ = acl_set_fd_np(replacementDescriptor, acl, ACL_TYPE_EXTENDED)
        }

        copyBirthTime(from: originalDescriptor, to: replacementDescriptor)

        guard renameatx_np(from.descriptor, from.leaf, into.descriptor, into.leaf, UInt32(RENAME_SWAP)) == 0 else {
            throw FileSystemError(operation: .replace, url: original, errno: errno)
        }

        // The replacement's name now holds the original's old bytes.
        _ = unlinkat(from.descriptor, from.leaf, 0)
        #else
        // `renameat` replaces atomically; the original's bytes go with it.
        guard renameat(from.descriptor, from.leaf, into.descriptor, into.leaf) == 0 else {
            throw FileSystemError(operation: .replace, url: original, errno: errno)
        }
        #endif
    }

    #if canImport(Darwin)
    private static func copyBirthTime(
        from source: Int32,
        to destination: Int32
    ) {
        var attributes = attrlist()
        attributes.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_CRTIME)

        struct Buffer {
            var length: UInt32 = 0
            var time = timespec()
        }

        var buffer = Buffer()
        guard fgetattrlist(source, &attributes, &buffer, MemoryLayout<Buffer>.size, 0) == 0 else {
            return
        }

        var time = buffer.time
        _ = fsetattrlist(destination, &attributes, &time, MemoryLayout<timespec>.size, 0)
    }
    #endif

    static func remove(
        _ url: URL,
        _ confinement: FileSystemConfinement
    ) throws {
        let parent = try parent(of: url, confinement, operation: .remove, access: .write)
        try removeEntry(parent.descriptor, parent.leaf, url: url)
    }

    private static func removeEntry(
        _ directory: Int32,
        _ name: String,
        url: URL
    ) throws {
        if unlinkat(directory, name, 0) == 0 {
            return
        }

        let code = errno
        guard code == EISDIR || code == EPERM else {
            throw FileSystemError(operation: .remove, url: url, errno: code)
        }

        if unlinkat(directory, name, AT_REMOVEDIR) == 0 {
            return
        }

        let directoryCode = errno
        guard directoryCode == ENOTEMPTY || directoryCode == EEXIST else {
            throw FileSystemError(
                operation: .remove,
                url: url,
                errno: directoryCode == ENOTDIR ? code : directoryCode
            )
        }

        let child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else {
            throw FileSystemError(operation: .remove, url: url, errno: errno)
        }

        let names: [String]
        do {
            names = try entryNames(child, url: url)
        } catch {
            close(child)
            throw error
        }

        do {
            for entry in names {
                try removeEntry(child, entry, url: url.appendingPathComponent(entry))
            }
        } catch {
            close(child)
            throw error
        }

        close(child)

        guard unlinkat(directory, name, AT_REMOVEDIR) == 0 else {
            throw FileSystemError(operation: .remove, url: url, errno: errno)
        }
    }

    /// The names in a directory descriptor, `.` and `..` left out. Does not
    /// consume `descriptor`.
    private static func entryNames(
        _ descriptor: Int32,
        url: URL
    ) throws -> [String] {
        let duplicate = dup(descriptor)
        guard duplicate >= 0, let stream = fdopendir(duplicate) else {
            if duplicate >= 0 { close(duplicate) }
            throw FileSystemError(operation: .enumerate_directory, url: url, errno: errno)
        }
        defer { closedir(stream) }

        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(
                    to: CChar.self,
                    capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)
                ) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." {
                names.append(name)
            }
        }
        return names
    }

    static func copy(
        _ source: URL,
        to destination: URL,
        _ confinement: FileSystemConfinement
    ) throws {
        let from = try parent(of: source, confinement, operation: .copy, access: .read)
        let to = try parent(of: destination, confinement, operation: .copy, access: .write)

        do {
            try copyEntry(from.descriptor, from.leaf, to.descriptor, to.leaf, url: destination)
        } catch let error as FileSystemError where error.errno == EEXIST {
            throw error
        } catch {
            // Copy never replaces: whatever stands at the destination now was
            // made by this copy.
            try? removeEntry(to.descriptor, to.leaf, url: destination)
            throw error
        }
    }

    private static func copyEntry(
        _ sourceDirectory: Int32,
        _ sourceName: String,
        _ destinationDirectory: Int32,
        _ destinationName: String,
        url: URL
    ) throws {
        var info = stat()
        guard fstatat(sourceDirectory, sourceName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw FileSystemError(operation: .copy, url: url, errno: errno)
        }

        switch info.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFREG):
            #if canImport(Darwin)
            if clonefileat(
                sourceDirectory, sourceName, destinationDirectory, destinationName,
                UInt32(CLONE_ACL) | UInt32(CLONE_NOFOLLOW)
            ) == 0 {
                return
            }

            let code = errno
            guard code != EEXIST, !FileSystemError.isCapacity(code) else {
                throw FileSystemError(operation: .copy, url: url, errno: code)
            }
            #endif

            try copyFileContents(
                sourceDirectory, sourceName, destinationDirectory, destinationName,
                mode: info.st_mode & 0o7777, url: url
            )

        case mode_t(S_IFLNK):
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let count = readlinkat(sourceDirectory, sourceName, &buffer, Int(PATH_MAX))
            guard count >= 0 else {
                throw FileSystemError(operation: .copy, url: url, errno: errno)
            }
            buffer[count] = 0
            guard symlinkat(buffer, destinationDirectory, destinationName) == 0 else {
                throw FileSystemError(operation: .copy, url: url, errno: errno)
            }

        case mode_t(S_IFDIR):
            guard mkdirat(destinationDirectory, destinationName, info.st_mode & 0o7777) == 0 else {
                throw FileSystemError(operation: .copy, url: url, errno: errno)
            }

            let source = openat(sourceDirectory, sourceName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard source >= 0 else {
                throw FileSystemError(operation: .copy, url: url, errno: errno)
            }
            defer { close(source) }

            let destination = openat(
                destinationDirectory, destinationName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            guard destination >= 0 else {
                throw FileSystemError(operation: .copy, url: url, errno: errno)
            }
            defer { close(destination) }

            for name in try entryNames(source, url: url) {
                try copyEntry(source, name, destination, name, url: url.appendingPathComponent(name))
            }

        default:
            throw FileSystemConfinementError.unsupported("copy of a special file", url)
        }
    }

    private static func copyFileContents(
        _ sourceDirectory: Int32,
        _ sourceName: String,
        _ destinationDirectory: Int32,
        _ destinationName: String,
        mode: mode_t,
        url: URL
    ) throws {
        let input = openat(sourceDirectory, sourceName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else {
            throw FileSystemError(operation: .copy, url: url, errno: errno)
        }
        defer { close(input) }

        let output = openat(
            destinationDirectory, destinationName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode
        )
        guard output >= 0 else {
            throw FileSystemError(operation: .copy, url: url, errno: errno)
        }
        defer { close(output) }

        #if canImport(Darwin)
        guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else {
            throw FileSystemError(operation: .copy, url: url, errno: errno)
        }
        #else
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(input, &buffer, buffer.count)
            if count == 0 {
                break
            }
            guard count > 0 else {
                if errno == EINTR { continue }
                throw FileSystemError(operation: .copy, url: url, errno: errno)
            }
            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes {
                    write(output, $0.baseAddress?.advanced(by: offset), count - offset)
                }
                guard written > 0 else {
                    if written < 0, errno == EINTR { continue }
                    throw FileSystemError(operation: .copy, url: url, errno: errno)
                }
                offset += written
            }
        }
        #endif
    }

    // MARK: - directories

    /// `mkdir -p` (or one level) from the deepest existing ancestor, each new
    /// level made and entered through descriptors.
    static func createDirectory(
        _ url: URL,
        intermediates: Bool,
        _ confinement: FileSystemConfinement
    ) throws {
        var existing = url.standardizedFileURL
        var missing: [String] = []

        while realPath(existing.path) == nil {
            guard existing.path != "/" else {
                throw FileSystemError(operation: .create_directory, url: url, errno: ENOENT)
            }
            missing.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }

        guard let physical = realPath(existing.path) else {
            throw FileSystemError(operation: .create_directory, url: url, errno: ENOENT)
        }

        if missing.isEmpty {
            try confinement.require(physical, .write)
            let descriptor = try openDirectory(physical, operation: .create_directory, url: url)
            close(descriptor)
            return
        }

        guard intermediates || missing.count == 1 else {
            throw FileSystemError(operation: .create_directory, url: url, errno: ENOENT)
        }

        var path = physical
        var descriptor = try openDirectory(physical, operation: .create_directory, url: url)
        defer { close(descriptor) }

        for name in missing {
            path = path == "/" ? "/" + name : path + "/" + name
            try confinement.require(path, .write)

            if mkdirat(descriptor, name, 0o777) != 0, errno != EEXIST {
                throw FileSystemError(operation: .create_directory, url: url, errno: errno)
            }

            let next = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                throw FileSystemError(operation: .create_directory, url: url, errno: errno)
            }
            close(descriptor)
            descriptor = next
        }
    }

    /// The entries of a directory, as URLs under `url` as given.
    static func entries(
        _ url: URL,
        recursive: Bool,
        skipsHidden: Bool,
        _ confinement: FileSystemConfinement
    ) throws -> [FileSystemEntry] {
        guard let physical = realPath(url.standardizedFileURL.path) else {
            throw FileSystemError(operation: .enumerate_directory, url: url, errno: ENOENT)
        }
        try confinement.require(physical, .inspect)

        let descriptor = try openDirectory(physical, operation: .enumerate_directory, url: url)
        defer { close(descriptor) }

        var result: [FileSystemEntry] = []
        try collect(descriptor, url: url.standardizedFileURL, recursive: recursive, skipsHidden: skipsHidden, into: &result)
        return result
    }

    private static func entryKind(
        _ mode: mode_t
    ) -> FileKind {
        switch mode & mode_t(S_IFMT) {
        case mode_t(S_IFREG): return .file
        case mode_t(S_IFDIR): return .directory
        case mode_t(S_IFLNK): return .symlink
        default: return .other
        }
    }

    private static func collect(
        _ descriptor: Int32,
        url: URL,
        recursive: Bool,
        skipsHidden: Bool,
        into result: inout [FileSystemEntry]
    ) throws {
        for name in try entryNames(descriptor, url: url) {
            if skipsHidden, name.hasPrefix(".") {
                continue
            }

            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw FileSystemError(operation: .inspect_directory_entry, url: url, errno: errno)
            }

            let child = url.appendingPathComponent(name)
            let kind = entryKind(info.st_mode)
            result.append(FileSystemEntry(url: child, kind: kind))

            if recursive, kind == .directory {
                let next = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else {
                    throw FileSystemError(operation: .enumerate_directory, url: child, errno: errno)
                }
                defer { close(next) }
                try collect(next, url: child, recursive: true, skipsHidden: skipsHidden, into: &result)
            }
        }
    }

}
