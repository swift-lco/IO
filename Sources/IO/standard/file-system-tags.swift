import Foundation

#if canImport(Darwin)
import Darwin
#endif

public extension FileSystem {
    /// Finder tags of `url`, in Finder's order. Empty off macOS.
    func tags(
        _ url: URL
    ) throws -> [String] {
        #if os(macOS)
        var url = url.standardizedFileURL
        url.removeAllCachedResourceValues()
        return try url.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
        #else
        return []
        #endif
    }

    /// Replaces the Finder tags of `url`. A file without owner write
    /// permission refuses them: it is made writable for the change and set
    /// back, two `chmod` on that failure only. A no-op off macOS.
    func setTags(
        _ tags: [String],
        of url: URL
    ) throws {
        #if os(macOS)
        let url = url.standardizedFileURL
        func write() throws {
            // URLResourceValues.tagNames has no setter before macOS 26
            try (url as NSURL).setResourceValue(tags as NSArray, forKey: .tagNamesKey)
        }
        do {
            try write()
        } catch {
            var status = stat()
            guard lstat(url.path, &status) == 0 else {
                throw FileSystemError(operation: .set_tags, url: url, errno: errno)
            }
            let mode = status.st_mode & 0o7777
            guard mode & S_IWUSR == 0 else { throw error }
            try setPermissions(url, mode | S_IWUSR)
            defer { try? setPermissions(url, mode) }
            try write()
        }
        #endif
    }
}
