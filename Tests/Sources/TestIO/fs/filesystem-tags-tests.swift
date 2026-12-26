import Foundation
import IO

extension TestIO {
    static func testFileSystemTags() throws {
        let file = temporaryURL(name: "filesystem-tags")
        try Data("a".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        try expectEqual(try FileSystem.default.tags(file), [], "a new file has no tags")
        #if os(macOS)
        try FileSystem.default.setTags(["Canines", "To Print"], of: file)
        try expectEqual(try FileSystem.default.tags(file), ["Canines", "To Print"], "tags read back")

        // a read-only file refuses an attribute; its mode survives the change
        try FileSystem.default.setPermissions(file, 0o400)
        try FileSystem.default.setTags(["Reading"], of: file)
        try expectEqual(try FileSystem.default.tags(file), ["Reading"], "a read-only file is tagged")
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        try expectEqual(mode, 0o400, "and stays read-only")
        #endif
        try expectEqual(FileSystem.default.cloud.isLocal(file), true, "an ordinary file is local")
        do {
            try FileSystem.default.cloud.evict(file)
            try expectEqual(true, false, "an ordinary file must not be evicted")
        } catch is CocoaError {}
        try expectEqual(FileSystem.default.cloud.isLocal(file), true, "and it is still there")
    }
}
