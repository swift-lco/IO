import Foundation
@_spi(Testing) import IO

extension TestIO {
    static func testFileSystemSetPermissions() throws {
        let root = temporaryURL(
            name: "filesystem-permissions"
        )
        try FileSystem.default.directory.create(root)
        defer { try? FileSystem.default.remove(root) }

        let file = root.appendingPathComponent("secret.json")
        try Data("{}".utf8).write(to: file)

        for system in [FileSystem.c, FileSystem.foundation] {
            try system.setPermissions(file, 0o600)

            var status = stat()
            guard stat(file.path, &status) == 0 else {
                throw TestFailure(message: "stat after setPermissions failed")
            }

            try expectEqual(
                status.st_mode & 0o777,
                0o600,
                "setPermissions sets 0600"
            )

            try system.setPermissions(file, 0o644)
        }

        do {
            try FileSystem.c.setPermissions(root.appendingPathComponent("missing"), 0o600)
            throw TestFailure(message: "setPermissions on a missing path must fail")
        } catch let error as FileSystemError {
            try expectEqual(error.reason, .not_found, "missing path reason")
            try expectEqual(error.operation, .set_permissions, "operation")
        }
    }
}
