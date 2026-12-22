import Foundation
import SQLite3
import Testing
@testable import StudioCore

/// Features written over the empty rows COLMAP's `feature_importer` makes.
struct ColmapFeatureRowsTests {
    /// A database with the tables features touch, as COLMAP 4.2.1 defines them, and an empty row per image.
    private func importedDatabase(at url: URL, names: [String]) throws -> ColmapDatabase {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        try #require(sqlite3_open(url.path(percentEncoded: false), &handle) == SQLITE_OK)
        let schema = """
            CREATE TABLE images (image_id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, name TEXT NOT NULL UNIQUE, camera_id INTEGER NOT NULL);
            CREATE TABLE keypoints (image_id INTEGER PRIMARY KEY NOT NULL, rows INTEGER NOT NULL, cols INTEGER NOT NULL, data BLOB);
            CREATE TABLE descriptors (image_id INTEGER PRIMARY KEY NOT NULL, rows INTEGER NOT NULL, cols INTEGER NOT NULL, data BLOB, type INTEGER NOT NULL);
            """
        try #require(sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK)
        for (index, name) in names.enumerated() {
            let rows = """
                INSERT INTO images VALUES (\(index + 1), '\(name)', 1);
                INSERT INTO keypoints VALUES (\(index + 1), 0, 6, NULL);
                INSERT INTO descriptors VALUES (\(index + 1), 0, 128, NULL, 0);
                """
            try #require(sqlite3_exec(handle, rows, nil, nil, nil) == SQLITE_OK)
        }
        return try ColmapDatabase(at: url)
    }

    private func features(_ count: Int, seed: UInt8) -> SIFTExtractor.Features {
        .init(
            keypoints: (0..<count).map {
                .init(x: Float($0) + 0.25, y: Float(seed) + 0.5, scale: 1.5 + Float($0), orientation: 0.3 * Float($0))
            },
            descriptors: (0..<count * 128).map { UInt8(truncatingIfNeeded: $0) &+ seed })
    }

    @Test func featuresReplaceTheEmptyRows() throws {
        let sandbox = try Sandbox()
        let url = sandbox.folder.appending(path: "database.db")
        let database = try importedDatabase(at: url, names: ["v.mov/a.jpg", "v.mov/b.jpg", "v.mov/plain.jpg"])
        let a = features(3, seed: 7), b = features(5, seed: 90)

        try database.writeFeatures([("v.mov/b.jpg", b), ("v.mov/a.jpg", a), ("v.mov/plain.jpg", .init())])

        let stored = try colmapFeatures(at: url)
        for (name, expected) in [("v.mov/a.jpg", a), ("v.mov/b.jpg", b), ("v.mov/plain.jpg", .init())] {
            let features = try #require(stored[name])
            #expect(features.descriptors == expected.descriptors)
            try #require(features.keypoints.count == expected.keypoints.count)
            for (k, e) in zip(features.keypoints, expected.keypoints) {
                #expect(k.x == e.x && k.y == e.y && abs(k.scale - e.scale) < 1e-5 && turn(k.orientation, e.orientation) < 1e-5)
            }
        }
        #expect(try database.descriptors().map(\.count) == [3, 5, 0])
        #expect(try database.keypointScales()[2]?.count == 5)
    }

    @Test func namesMatchWhateverTheirUnicodeForm() throws {
        // The file system may give COLMAP "e" and a combining accent where the frame index has "é".
        let sandbox = try Sandbox()
        let url = sandbox.folder.appending(path: "database.db")
        let database = try importedDatabase(at: url, names: ["cafe\u{301}.mov/a.jpg"])

        try database.writeFeatures([("caf\u{e9}.mov/a.jpg", features(2, seed: 1))])

        #expect(try database.descriptors().map(\.count) == [2])
    }

    @Test func anImageCOLMAPDidNotImportIsAnError() throws {
        let sandbox = try Sandbox()
        let database = try importedDatabase(at: sandbox.folder.appending(path: "database.db"), names: ["a.jpg"])

        #expect(throws: ColmapDatabaseError.missingImage(name: "b.jpg")) {
            try database.writeFeatures([("a.jpg", features(1, seed: 1)), ("b.jpg", features(1, seed: 2))])
        }
        #expect(try database.descriptors().map(\.count) == [0], "nothing is written")
    }
}
