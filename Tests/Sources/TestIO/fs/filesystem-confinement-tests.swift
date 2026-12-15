import Foundation
@_spi(Testing) import IO

/// Security scan 2026-12-12, F7 race: a link planted between authorization and
/// the operation. Under a confinement the kernel refuses it.
/// plans/code/io/issues/security/2026-12-12-batch-authorized-up-front.md
extension TestIO {
    static func testFileSystemConfinement() throws {
        let base = temporaryURL(name: "filesystem-confinement")
        let root = base.appendingPathComponent("root")
        let outside = base.appendingPathComponent("outside")
        try FileSystem.default.directory.create(root.appendingPathComponent("a"))
        try FileSystem.default.directory.create(outside)
        defer { try? FileSystem.default.remove(base) }

        func write(_ text: String, to url: URL, mode: SystemFileDestinationMode = .create) throws {
            var destination = Destination(try SystemFileDestination(path: url.path, mode: mode))
            _ = try Data(text.utf8).withUnsafeBytes { try destination.write($0) }
            try destination.close()
        }

        func outsideNames() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: outside.path).sorted()
        }

        let plain = FileSystemConfinement(roots: [root])

        // Ordinary operations work inside the root.
        try FileSystem.confined(plain) {
            try FileSystem.default.directory.create(root.appendingPathComponent("a/b/c"))
            try write("one\n", to: root.appendingPathComponent("a/b/c/f.txt"))
            try write("two\n", to: root.appendingPathComponent("a/b/c/g.txt"))
            try FileSystem.default.replace(
                root.appendingPathComponent("a/b/c/f.txt"),
                with: root.appendingPathComponent("a/b/c/g.txt")
            )
            try FileSystem.default.copy(root.appendingPathComponent("a/b"), to: root.appendingPathComponent("copy"))
            try FileSystem.default.move(root.appendingPathComponent("copy"), to: root.appendingPathComponent("moved"))
            try FileSystem.default.setPermissions(root.appendingPathComponent("moved/c/f.txt"), 0o600)
            try expectEqual(
                try FileSystem.default.directory.entries(root.appendingPathComponent("moved"), recursive: true).count,
                2,
                "confined.entries"
            )
            try FileSystem.default.remove(root.appendingPathComponent("moved"))
        }

        try expectEqual(
            try String(contentsOf: root.appendingPathComponent("a/b/c/f.txt"), encoding: .utf8),
            "two\n",
            "confined.replace"
        )
        try expectEqual(
            FileSystem.default.exists(root.appendingPathComponent("moved")),
            false,
            "confined.remove"
        )

        // A link to outside, already in place: refused before anything happens.
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("out"), withDestinationURL: outside)
        for attempt in [
            { try write("x\n", to: root.appendingPathComponent("out/x.txt")) },
            { try FileSystem.default.directory.create(root.appendingPathComponent("out/d")) },
            { try FileSystem.default.copy(root.appendingPathComponent("a/b/c/f.txt"), to: root.appendingPathComponent("out/f.txt")) },
            { try write("x\n", to: root.appendingPathComponent("out"), mode: .truncate) },
        ] as [() throws -> Void] {
            do {
                try FileSystem.confined(plain, attempt)
                throw TestFailure(message: "an operation through a link to outside must be refused")
            } catch is FileSystemConfinementError {
            }
        }
        try expectEqual(try outsideNames(), [], "confined.static-link.outside-empty")

        // The link itself can still be removed: the final component is never followed.
        try FileSystem.confined(plain) {
            try FileSystem.default.remove(root.appendingPathComponent("out"))
        }

        // The race: the parent is swapped for a link to outside after it was
        // checked. The write lands in the directory that was checked.
        let swapping = FileSystemConfinement(roots: [root]) { physical, _, _ in
            guard physical.lastPathComponent == "raced.txt",
                  !FileManager.default.fileExists(atPath: root.appendingPathComponent("a-old").path)
            else { return }
            try FileManager.default.moveItem(at: root.appendingPathComponent("a"), to: root.appendingPathComponent("a-old"))
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("a"), withDestinationURL: outside)
        }

        try FileSystem.confined(swapping) {
            try write("raced\n", to: root.appendingPathComponent("a/raced.txt"))
        }
        try expectEqual(try outsideNames(), [], "confined.race.outside-empty")
        try expectEqual(
            FileManager.default.fileExists(atPath: root.appendingPathComponent("a-old/raced.txt").path),
            true,
            "confined.race.written-where-checked"
        )

        // The final component swapped for a link after the check: refused.
        try FileManager.default.removeItem(at: root.appendingPathComponent("a"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("a-old"), to: root.appendingPathComponent("a"))
        let leafSwap = FileSystemConfinement(roots: [root]) { physical, _, _ in
            guard physical.lastPathComponent == "leaf.txt",
                  !FileManager.default.fileExists(atPath: root.appendingPathComponent("a/leaf.txt").path)
            else { return }
            try FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("a/leaf.txt"),
                withDestinationURL: outside.appendingPathComponent("leaf.txt")
            )
        }
        do {
            try FileSystem.confined(leafSwap) {
                try write("leaf\n", to: root.appendingPathComponent("a/leaf.txt"))
            }
            throw TestFailure(message: "a final link planted after the check must be refused")
        } catch is FileSystemError {
        }
        try expectEqual(try outsideNames(), [], "confined.leaf-race.outside-empty")

        // Reads and writes are told apart: a read-only area can be copied
        // from but not written.
        try FileSystem.default.directory.create(root.appendingPathComponent("ro"))
        try write("ro\n", to: root.appendingPathComponent("ro/r.txt"))
        let readOnly = FileSystemConfinement(roots: [root]) { _, logical, access in
            if access == .write, logical.path.contains("/ro/") || logical.lastPathComponent == "ro" {
                throw TestFailure(message: "read-only")
            }
        }
        try FileSystem.confined(readOnly) {
            try FileSystem.default.copy(root.appendingPathComponent("ro/r.txt"), to: root.appendingPathComponent("a/r.txt"))
        }
        do {
            try FileSystem.confined(readOnly) {
                try write("no\n", to: root.appendingPathComponent("ro/w.txt"))
            }
            throw TestFailure(message: "a write into the read-only area must be refused")
        } catch let failure as TestFailure where failure.message == "read-only" {
        }

        // Reads: through the source a reader opens, a link to outside is
        // refused, a link inside is followed, and the parent swap is bypassed.
        try write("secret\n", to: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("a/leak"),
            withDestinationURL: outside.appendingPathComponent("secret.txt")
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("a/inside"),
            withDestinationURL: root.appendingPathComponent("a/b/c/f.txt")
        )

        func read(_ url: URL) throws -> String {
            var source = Source(try SystemFileSource(path: url.path))
            var data = Data()
            while true {
                switch try source.prepare() {
                case .bytes:
                    let count = source.bufferedByteCount
                    source.withReadableRegions { first, second in
                        first.withUnsafeBytes { data.append(contentsOf: $0) }
                        second.withUnsafeBytes { data.append(contentsOf: $0) }
                    }
                    try source.consume(count)
                case .end:
                    return String(decoding: data, as: UTF8.self)
                case .unavailable, .buffer_full:
                    throw TestFailure(message: "source stalled")
                }
            }
        }

        do {
            _ = try FileSystem.confined(plain) { try read(root.appendingPathComponent("a/leak")) }
            throw TestFailure(message: "a read through a link to outside must be refused")
        } catch is FileSystemConfinementError {
        }
        try expectEqual(
            try FileSystem.confined(plain) { try read(root.appendingPathComponent("a/inside")) },
            "two\n",
            "confined.read.inside-link"
        )

        try write("kept\n", to: root.appendingPathComponent("a/kept.txt"))
        let readSwap = FileSystemConfinement(roots: [root]) { physical, _, access in
            guard access == .read,
                  physical.lastPathComponent == "kept.txt",
                  !FileManager.default.fileExists(atPath: root.appendingPathComponent("a-moved").path)
            else { return }
            try FileManager.default.moveItem(at: root.appendingPathComponent("a"), to: root.appendingPathComponent("a-moved"))
            try FileManager.default.createDirectory(at: root.appendingPathComponent("a"), withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("a/kept.txt"),
                withDestinationURL: outside.appendingPathComponent("secret.txt")
            )
        }
        try expectEqual(
            try FileSystem.confined(readSwap) { try read(root.appendingPathComponent("a/kept.txt")) },
            "kept\n",
            "confined.read.race-reads-what-was-checked"
        )
        try FileManager.default.removeItem(at: root.appendingPathComponent("a"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("a-moved"), to: root.appendingPathComponent("a"))

        // A confinement that follows no links refuses even one inside the root.
        let noLinks = FileSystemConfinement(roots: [root], followsLinks: false)
        do {
            _ = try FileSystem.confined(noLinks) { try read(root.appendingPathComponent("a/inside")) }
            throw TestFailure(message: "followsLinks false must refuse a link inside the root")
        } catch is FileSystemConfinementError {
        }
        try expectEqual(
            try FileSystem.confined(noLinks) { try read(root.appendingPathComponent("a/b/c/f.txt")) },
            "two\n",
            "confined.no-links.plain-file"
        )

        // A validator refusal stops the operation.
        let denying = FileSystemConfinement(roots: [root]) { _, logical, _ in
            if logical.lastPathComponent == "denied.txt" {
                throw TestFailure(message: "denied")
            }
        }
        do {
            try FileSystem.confined(denying) {
                try write("no\n", to: root.appendingPathComponent("a/denied.txt"))
            }
            throw TestFailure(message: "the validator must be able to refuse")
        } catch is TestFailure {
        }
        try expectEqual(
            FileSystem.default.exists(root.appendingPathComponent("a/denied.txt")),
            false,
            "confined.validator"
        )
    }
}
