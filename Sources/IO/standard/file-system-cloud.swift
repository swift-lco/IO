import Foundation

#if canImport(Darwin)
import Darwin
#endif

public extension FileSystem {
    var cloud: Cloud {
        .init()
    }

    /// Files a cloud provider keeps elsewhere, such as iCloud Drive with
    /// "Optimise Mac Storage": they have a name, a size and tags here, but
    /// reading one can fail until its contents are downloaded.
    struct Cloud: Sendable {
        public init() {}
    }
}

public extension FileSystem.Cloud {
    /// Whether the contents are on this machine. One `lstat(2)`.
    func isLocal(
        _ url: URL
    ) -> Bool {
        #if canImport(Darwin)
        var status = stat()
        guard lstat(url.standardizedFileURL.path, &status) == 0 else { return false }
        return status.st_flags & UInt32(SF_DATALESS) == 0
        #else
        return FileSystem.default.exists(url)
        #endif
    }

    /// Asks for the contents and waits until they are here. Returns at once
    /// for a file that is local.
    func download(
        _ url: URL,
        timeout: Duration = .seconds(120)
    ) async throws {
        guard !isLocal(url) else { return }
        #if canImport(Darwin)
        let url = url.standardizedFileURL
        guard FileSystem.default.exists(url) else {
            throw FileSystemError(operation: .download, url: url, errno: ENOENT)
        }
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
        let end = ContinuousClock.now + timeout
        while !isLocal(url) {
            guard ContinuousClock.now < end else {
                throw FileSystemError(operation: .download, url: url, errno: ETIMEDOUT)
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        #endif
    }

    /// Frees the local copy of an uploaded file; it stays in the cloud and
    /// can be downloaded again. Fails for a file that is not in the cloud or
    /// has changes that are not uploaded yet.
    func evict(
        _ url: URL
    ) throws {
        #if canImport(Darwin)
        guard isLocal(url) else { return }
        try FileManager.default.evictUbiquitousItem(at: url.standardizedFileURL)
        #endif
    }
}
