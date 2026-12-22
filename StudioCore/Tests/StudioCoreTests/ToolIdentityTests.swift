import Foundation
import Testing
@testable import StudioCore

/// A COLMAP with its libraries, `<folder>/colmap/bin/colmap` printing `versionLine` and
/// `<folder>/colmap/lib/*.dylib`, and `<folder>/bin/colmap` linking to it.
private struct FakeColmap {
    let link: URL
    let lib: URL

    init(in folder: URL, versionLine: String = "COLMAP 9.9 (Commit Unknown on Unknown without GPU support)") throws {
        let keg = folder.appending(path: "colmap")
        lib = keg.appending(path: "lib")
        try FileManager.default.createDirectory(at: keg.appending(path: "bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        let executable = keg.appending(path: "bin/colmap")
        try write("#!/bin/sh\necho '\(versionLine)'\necho 'Usage:'\n", to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path(percentEncoded: false))
        try write("decoder", to: lib.appending(path: "libjpeg.8.dylib"))
        link = folder.appending(path: "bin/colmap")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: executable)
    }
}

struct ToolIdentityTests {
    @Test func colmapIdentityIsItsVersionLineAndItsCode() async throws {
        let sandbox = try Sandbox()
        let colmap = try FakeColmap(in: sandbox.folder)
        let identity = try await ToolIdentity.colmap(colmap.link)
        #expect(identity.version == "COLMAP 9.9 (Commit Unknown on Unknown without GPU support)")

        #expect(try await ToolIdentity.colmap(colmap.link) == identity)

        // Another version of a library can change the output as much as another COLMAP.
        try write("decoder, upgraded", to: colmap.lib.appending(path: "libjpeg.8.dylib"))
        let rebuilt = try await ToolIdentity.colmap(colmap.link)
        #expect(rebuilt.version == identity.version)
        #expect(rebuilt.sha256 != identity.sha256)
    }

    @Test func colmapWithoutAVersionLineIsRefused() async throws {
        let sandbox = try Sandbox()
        let colmap = try FakeColmap(in: sandbox.folder, versionLine: "something else")
        await #expect(throws: ToolError.unknownVersion(tool: "colmap")) { try await ToolIdentity.colmap(colmap.link) }
    }
}

/// The identity of the app's COLMAP, as the SfM and undistort steps record it.
///
///     STUDIOCORE_COLMAP=<repo>/spike/tools/colmap-4.2.1-splat/colmap/bin/colmap \
///         STUDIOCORE_COLMAP_IDENTITY=1 swift test --filter RealColmapIdentityCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_COLMAP_IDENTITY"] != nil))
struct RealColmapIdentityCheck {
    @Test func shippedColmap() async throws {
        let identity = try await ToolIdentity.colmap(ToolRunner.colmap())
        print("colmap: \(identity.version) sha256 \(identity.sha256)")
        #expect(identity.version.hasPrefix("COLMAP "))
    }
}
