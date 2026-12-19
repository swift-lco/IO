import Foundation
@_spi(Testing) import IO

extension TestIO {
    static func testFileSystemLink() throws {
        let root = temporaryURL(name: "filesystem-link")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let link = FileSystem.default.link
        let current = root.appendingPathComponent("current")
        let one = root.appendingPathComponent("1.0.0", isDirectory: true)
        let two = root.appendingPathComponent("2.0.0", isDirectory: true)
        for directory in [one, two] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(directory.lastPathComponent.utf8).write(to: directory.appendingPathComponent("tool"))
        }

        // create, then read back exactly what was stored
        try link.create(current, pointingTo: "1.0.0")
        try expectEqual(try link.destination(current), "1.0.0", "relative destination read back as stored")
        try expectEqual(
            try String(contentsOf: current.appendingPathComponent("tool"), encoding: .utf8),
            "1.0.0",
            "a relative destination resolves against the link's directory"
        )

        // create refuses anything already there
        do {
            try link.create(current, pointingTo: "2.0.0")
            throw TestFailure(message: "create over an existing link must fail")
        } catch let error as FileSystemError {
            try expectEqual(error.operation, .create_symbolic_link, "create operation")
            try expectEqual(error.reason, .already_exists, "create over a link")
        }

        // point replaces a link in one rename
        try link.point(current, to: two.path)
        try expectEqual(try link.destination(current), two.path, "point to an absolute destination")
        try expectEqual(
            try String(contentsOf: current.appendingPathComponent("tool"), encoding: .utf8),
            "2.0.0",
            "the link follows its new destination"
        )

        // point also creates a missing link, and replaces a regular file
        let fresh = root.appendingPathComponent("fresh")
        try link.point(fresh, to: "1.0.0")
        try expectEqual(try link.destination(fresh), "1.0.0", "point creates a missing link")
        let file = root.appendingPathComponent("file")
        try Data("plain".utf8).write(to: file)
        try link.point(file, to: "2.0.0")
        try expectEqual(try link.destination(file), "2.0.0", "point replaces a regular file")

        // a directory is refused, and no temporary link is left beside it
        do {
            try link.point(one, to: "2.0.0")
            throw TestFailure(message: "point over a directory must fail")
        } catch let error as FileSystemError {
            try expectEqual(error.operation, .create_symbolic_link, "point operation")
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains(".link-") }
        try expectEqual(leftovers, [], "no temporary link left after a failed point")

        // destination of something that isn't a link
        do {
            _ = try link.destination(file.deletingLastPathComponent().appendingPathComponent("1.0.0/tool"))
            throw TestFailure(message: "destination of a regular file must fail")
        } catch let error as FileSystemError {
            try expectEqual(error.operation, .read_symbolic_link, "destination operation")
            try expectEqual(error.reason, .invalid_argument, "not a link")
        }

        // dangling links are links too; a destination up to PATH_MAX - 1 reads
        // back whole, a longer one is refused by the system
        let long = String(repeating: "segment/", count: 127) + "end"
        let dangling = root.appendingPathComponent("dangling")
        try link.create(dangling, pointingTo: long)
        try expectEqual(try link.destination(dangling), long, "a destination near PATH_MAX")
        do {
            try link.create(root.appendingPathComponent("too-long"), pointingTo: String(repeating: "x/", count: 2_100))
            throw TestFailure(message: "a destination past PATH_MAX must fail")
        } catch let error as FileSystemError {
            try expectEqual(error.reason, .name_too_long, "destination past PATH_MAX")
        }

        // empty destinations are refused before any syscall
        do {
            try link.create(root.appendingPathComponent("empty"), pointingTo: "")
            throw TestFailure(message: "an empty destination must fail")
        } catch let error as FileSystemError {
            try expectEqual(error.reason, .invalid_argument, "empty destination")
        }
    }
}
