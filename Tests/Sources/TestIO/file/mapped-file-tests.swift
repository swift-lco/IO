import Foundation
import IO

extension TestIO {
    static func testMappedFile() throws {
        let url = temporaryURL(
            name: "mapped-file"
        )
        let empty = temporaryURL(
            name: "mapped-file-empty"
        )
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: empty)
        }

        let payload = transferMatrixPayload(
            byteCount: 100_003
        )
        try Data(payload).write(to: url)
        try Data().write(to: empty)

        // the bytes outlive the MappedFile and the file's name
        var middle: Data?
        do {
            let file = try MappedFile(url)
            try expectEqual(file.byteCount, payload.count, "mapped byte count")
            try expectEqual(file.data(in: 0..<payload.count).map(Array.init), payload, "mapped payload")
            try expectEqual(file.data(in: 0..<(payload.count + 1)) == nil, true, "mapped range past the end")
            middle = file.data(in: 50_001..<70_000)
        }
        try FileManager.default.removeItem(at: url)
        try expectEqual(middle.map(Array.init), Array(payload[50_001..<70_000]), "mapped after removal")
        try expectEqual(middle?.startIndex, 0, "mapped data starts at 0")

        // a mutated copy is its own
        try Data(payload).write(to: url)
        var changed = try MappedFile(url).data(in: 0..<1_000)
        changed?[0] ^= 0xff
        try expectEqual(changed?.first, payload[0] ^ 0xff, "mapped data mutated")
        try expectEqual(Array(try Data(contentsOf: url)), payload, "file after mutating mapped data")

        try expectEqual(try MappedFile(empty).data(in: 0..<0), Data(), "mapped empty file")

        do {
            _ = try MappedFile(FileManager.default.temporaryDirectory)
            throw NSError(domain: "a directory was mapped", code: 1)
        } catch SystemFileSourceError.map(_, let code) {
            try expectEqual(code, EISDIR, "mapped directory")
        }
    }
}
