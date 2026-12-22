import Foundation
import Testing
@testable import StudioCore

/// A COLMAP install laid out as Homebrew's keg: `Cellar/colmap/<version>/bin/colmap`, a launcher
/// printing `versionLine`, with the code in `lib/libcolmap*.dylib`, and `bin/colmap` linking to it.
private struct FakeColmap {
    let link: URL
    let lib: URL

    init(in folder: URL, versionLine: String = "COLMAP 9.9 (Commit Unknown on Unknown without GPU support)") throws {
        let keg = folder.appending(path: "Cellar/colmap/9.9")
        lib = keg.appending(path: "lib")
        try FileManager.default.createDirectory(at: keg.appending(path: "bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        let executable = keg.appending(path: "bin/colmap")
        try write("#!/bin/sh\necho '\(versionLine)'\necho 'Usage:'\n", to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path(percentEncoded: false))
        try write("sfm code", to: lib.appending(path: "libcolmap_sfm.dylib"))
        try write("another formula", to: lib.appending(path: "libother.dylib"))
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

        // Libraries of other formulae can upgrade without rerunning SfM; COLMAP's own cannot.
        try write("upgraded", to: colmap.lib.appending(path: "libother.dylib"))
        #expect(try await ToolIdentity.colmap(colmap.link) == identity)
        try write("sfm code, rebuilt", to: colmap.lib.appending(path: "libcolmap_sfm.dylib"))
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

/// The identity of the COLMAP installed on this Mac, as the SfM and undistort steps record it.
///
///     STUDIOCORE_COLMAP_IDENTITY=1 swift test --filter RealColmapIdentityCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_COLMAP_IDENTITY"] != nil))
struct RealColmapIdentityCheck {
    @Test func installedColmap() async throws {
        let identity = try await ToolIdentity.colmap(ToolRunner.locate("colmap"))
        print("colmap: \(identity.version) sha256 \(identity.sha256)")
        #expect(identity.version.hasPrefix("COLMAP "))
    }
}
