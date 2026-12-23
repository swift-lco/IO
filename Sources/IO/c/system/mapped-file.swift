import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A regular file's bytes, mapped rather than read: pages are loaded when
/// touched and the system may drop them again, since the file backs them.
///
/// For large files that are written once and then only replaced by rename or
/// removed, both of which leave a mapping intact. Never map a file that is
/// changed in place: truncating it makes a later touch of the lost pages end
/// the process (SIGBUS).
///
/// Costs `open` + `fstat` + `mmap` + `close`; the descriptor isn't kept. The
/// mapping lasts as long as this value or any `Data` made from it.
public final class MappedFile: @unchecked Sendable {
    public let metadata: FileMetadataSnapshot
    public let byteCount: Int

    // private and never written through, so shared reads need no lock
    private let base: UnsafeMutableRawPointer?

    public init(
        _ url: URL
    ) throws {
        // O_NONBLOCK: opening a FIFO returns, to be refused below
        var source = try SystemFileSource(
            path: url.path,
            openNonblocking: true
        )
        let metadata = try source.inspect(
            url: url
        )

        guard metadata.kind == .file else {
            throw SystemFileSourceError.map(
                path: url.path,
                code: metadata.kind == .directory ? EISDIR : EINVAL
            )
        }

        let byteCount = metadata.byteCount ?? 0
        self.metadata = metadata
        self.byteCount = byteCount
        self.base = try source.map(
            byteCount: byteCount
        )
        try source.close()
    }

    deinit {
        if let base {
            munmap(base, byteCount)
        }
    }

    /// The bytes in `range`, without copying them; the mapping lives as long
    /// as the result. nil when the file doesn't hold the whole range.
    public func data(
        in range: Range<Int>
    ) -> Data? {
        guard range.lowerBound >= 0, range.upperBound <= byteCount else {
            return nil
        }
        guard let base, !range.isEmpty else {
            return Data()
        }

        return Data(
            bytesNoCopy: base + range.lowerBound,
            count: range.count,
            deallocator: .custom { _, _ in
                withExtendedLifetime(self) {}
            }
        )
    }
}
