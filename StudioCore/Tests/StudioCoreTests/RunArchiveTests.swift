import Foundation
import Testing
@testable import StudioCore

/// The columns of a PLY of floats.
private struct Columns {
    let count: Int
    let names: [String]
    let rows: [Float]

    init(_ data: Data) throws {
        let end = try #require(data.firstRange(of: Data("end_header\n".utf8))).upperBound
        let lines = String(decoding: data[..<end], as: UTF8.self).split(separator: "\n")
        names = lines.filter { $0.hasPrefix("property float ") }.map { String($0.split(separator: " ")[2]) }
        count = try #require(lines.first { $0.hasPrefix("element vertex ") }.flatMap { Int($0.split(separator: " ")[2]) })
        rows = Data(data[end...]).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        try #require(rows.count == count * names.count)
    }

    subscript(_ name: String) -> [Float] {
        let column = names.firstIndex(of: name)!
        return (0..<count).map { rows[$0 * names.count + column] }
    }
}

/// A PLY as our trainer writes it, normals included, with the splats about 1 apart. The same count gives the same splats.
private func trainedPLY(count: Int, shDegree: Int = 3, comment: String? = nil, change: (inout [Float], [String]) -> Void = { _, _ in }) -> Data {
    let rest = [0, 9, 24, 45][shDegree]
    let names = ["x", "y", "z", "nx", "ny", "nz"] + (0..<3).map { "f_dc_\($0)" } + (0..<rest).map { "f_rest_\($0)" }
        + ["opacity"] + (0..<3).map { "scale_\($0)" } + (0..<4).map { "rot_\($0)" }
    var state: UInt64 = 7
    func random(_ low: Float, _ high: Float) -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return low + (high - low) * Float(state >> 40) / Float(1 << 24)
    }
    var rows: [Float] = []
    for i in 0..<count {
        let far: Float = i % 100 == 99 ? 20 : 1  // A few splats are far from the scene, as in a real one.
        rows += [i % 9, i / 9 % 9, i / 81].map { far * (Float($0) - 4 + random(-0.1, 0.1)) } + [0, 0, 0] + (0..<3).map { _ in random(-2, 2) } + (0..<rest).map { _ in random(-1, 1) }
        rows += [random(-6, 8)] + (0..<3).map { _ in random(-9, 1) } + (0..<4).map { _ in random(-1, 1) }
    }
    change(&rows, names)
    let header = "ply\nformat binary_little_endian 1.0\n" + (comment.map { "comment \($0)\n" } ?? "") + "element vertex \(count)\n"
        + names.map { "property float \($0)\n" }.joined() + "end_header\n"
    return Data(header.utf8) + rows.withUnsafeBytes { Data($0) }
}

struct CompressedPLYTests {
    private let fixtures = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/splats")

    /// Written by splat-transform 3.13.1, the library of SuperSplat, from 300 random splats, and turned back into a PLY by it.
    @Test func whatSuperSplatWritesIsReadAsItReadsIt() throws {
        let ours = try Columns(CompressedPLY.decode(Data(contentsOf: fixtures.appending(path: "splat-transform.compressed.ply"))))
        let theirs = try Columns(Data(contentsOf: fixtures.appending(path: "splat-transform.ply")))
        #expect(ours.count == 300 && Set(ours.names) == Set(theirs.names))
        for name in theirs.names {
            for (a, b) in zip(ours[name], theirs[name]) where b.isFinite { #expect(abs(a - b) <= 1e-4 * max(1, abs(b)), "\(name)") }
        }
        #expect(ours["opacity"].allSatisfy { $0.isFinite })  // Theirs is infinite for an opaque splat.
    }

    /// The same splats in the same places of the file: SuperSplat reads ours too.
    @Test func whatWeWriteIsWhatSuperSplatWrites() throws {
        let theirs = try Data(contentsOf: fixtures.appending(path: "splat-transform.compressed.ply"))
        let ours = try CompressedPLY.encode(CompressedPLY.decode(theirs))
        func header(_ data: Data) throws -> [Substring] {
            String(decoding: data[..<(try #require(data.firstRange(of: Data("end_header\n".utf8))).upperBound)], as: UTF8.self)
                .split(separator: "\n").filter { !$0.hasPrefix("comment") }
        }
        #expect(try header(ours) == header(theirs))
        let a = try Columns(CompressedPLY.decode(ours)), b = try Columns(CompressedPLY.decode(theirs))
        for name in ["x", "scale_1", "f_dc_2", "f_rest_4", "opacity"] {
            for (x, y) in zip(a[name].sorted(), b[name].sorted()) { #expect(abs(x - y) < 0.05, "\(name)") }
        }
    }

    /// 1 and 700 splats end in the middle of a group of 256.
    @Test(arguments: [1, 256, 700], [0, 1, 2, 3]) func splatsComeBackCloseToWhatTheyWere(count: Int, shDegree: Int) throws {
        let data = trainedPLY(count: count, shDegree: shDegree), packed = try CompressedPLY.encode(data)
        let before = try Columns(data), after = try Columns(CompressedPLY.decode(packed))
        #expect(after.count == count && after.names.filter { $0.hasPrefix("f_rest_") }.count == [0, 9, 24, 45][shDegree])
        let from = (0..<3).map { before[["x", "y", "z"][$0]] }, to = (0..<3).map { after[["x", "y", "z"][$0]] }
        let match = (0..<count).map { i in
            (0..<count).min { a, b in
                func distance(_ j: Int) -> Float { (0..<3).reduce(0) { $0 + (from[$1][i] - to[$1][j]) * (from[$1][i] - to[$1][j]) } }
                return distance(a) < distance(b)
            }!
        }
        #expect(Set(match).count == count)
        func worst(_ name: String, _ value: (Float) -> Float = { $0 }) -> Float {
            let a = before[name], b = after[name]
            return (0..<count).map { abs(value(a[$0]) - value(b[match[$0]])) }.max()!
        }
        for name in ["x", "y", "z"] { #expect(worst(name) < 0.12) }  // 1/1023 of a group that may reach 200 units.
        for name in ["scale_0", "scale_1", "scale_2"] { #expect(worst(name) < 0.006) }
        for name in ["f_dc_0", "f_dc_1", "f_dc_2"] { #expect(worst(name) < 0.01) }
        for i in 0..<[0, 9, 24, 45][shDegree] { #expect(worst("f_rest_\(i)") < 0.017) }
        #expect(worst("opacity") { 1 / (1 + exp(-$0)) } < 0.003)
        for i in 0..<count {
            func rotation(_ columns: Columns, _ i: Int) -> SIMD4<Float> {
                let row = i * columns.names.count + columns.names.firstIndex(of: "rot_0")!
                let q = SIMD4(columns.rows[row], columns.rows[row + 1], columns.rows[row + 2], columns.rows[row + 3])
                return q / (q * q).sum().squareRoot()
            }
            #expect(abs((rotation(before, i) * rotation(after, match[i])).sum()) > 0.9999)  // q and -q are the same.
        }
    }

    @Test func theCommentsStay() throws {
        let packed = try CompressedPLY.encode(trainedPLY(count: 3, comment: "Vertical axis: y"))
        let header = String(decoding: try CompressedPLY.decode(packed).prefix(200), as: UTF8.self)
        #expect(header.contains("\ncomment Vertical axis: y\n"))
    }

    @Test func filesThatAreNotOfATrainerAreRefused() throws {
        let good = trainedPLY(count: 10)
        let text = Data("ply\nformat ascii 1.0\nelement vertex 0\nend_header\n".utf8)
        for data in [Data(), text, good.dropLast(1), good + [0], trainedPLY(count: 10, change: { rows, _ in rows[1] = .nan })] {
            #expect(throws: RunArchiveError.unsupportedPLY) { try CompressedPLY.encode(Data(data)) }
        }
        let packed = try CompressedPLY.encode(good)
        for data in [Data(), good, packed.dropLast(1)] { #expect(throws: RunArchiveError.damaged) { try CompressedPLY.decode(Data(data)) } }
    }
}

struct RunArchiveTests {
    /// A finished run with two snapshots.
    private func makeRun(in sandbox: borrowing Sandbox, status: TrainingRun.Status = .done, last: Data = trainedPLY(count: 700)) throws -> URL {
        let folder = sandbox.folder.appending(path: "runs/20261223-180028")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let run = TrainingRun(status: status, startedAt: Date(timeIntervalSince1970: 0), trainerSHA256: "", parameters: TrainingParameters(), dataset: "", evaluations: [])
        try ProjectStore.encoder().encode(run).write(to: folder.appending(path: "run.json"))
        try write("a log", to: folder.appending(path: "train.log"))
        try trainedPLY(count: 5).write(to: folder.appending(path: "export_0480.ply"))
        try last.write(to: folder.appending(path: "export_4799.ply"))
        return folder
    }

    private func names(_ folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted() }

    @Test func archivingLeavesOneSmallFileInPlaceOfTheSplats() async throws {
        let sandbox = try Sandbox(), folder = try makeRun(in: sandbox)
        #expect(TrainingRun.archive(in: folder) == nil)

        try await TrainingRun.archive(folder)

        #expect(try names(folder) == ["20261223-180028.aar", "run.json", "train.log"])
        let archive = try #require(TrainingRun.archive(in: folder))
        #expect(try Data(contentsOf: archive).count < trainedPLY(count: 700).count / 3)
    }

    /// It can be read without the app.
    @Test func theArchiveOpensWithTheToolOfMacOS() async throws {
        let sandbox = try Sandbox(), folder = try makeRun(in: sandbox), out = sandbox.folder.appending(path: "out")
        try await TrainingRun.archive(folder)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let aa = try Process.run(URL(filePath: "/usr/bin/aa"), arguments: ["extract", "-d", out.path(percentEncoded: false), "-i", TrainingRun.archive(in: folder)!.path(percentEncoded: false)])
        aa.waitUntilExit()
        #expect(aa.terminationStatus == 0)
        #expect(try names(out) == ["20261223-180028"])
        #expect(try names(out.appending(path: "20261223-180028")) == ["export_4799.compressed.ply", "run.json", "train.log"])
    }

    @Test func restoringBringsTheLastSplatsBack() async throws {
        let sandbox = try Sandbox(), folder = try makeRun(in: sandbox)
        let expected = try CompressedPLY.decode(CompressedPLY.encode(trainedPLY(count: 700)))
        try await TrainingRun.archive(folder)

        try await TrainingRun.restore(folder)

        #expect(try names(folder) == ["export_4799.ply", "run.json", "train.log"])
        #expect(try TrainingRun.exports(in: folder).map(\.step) == [4799])
        #expect(try Data(contentsOf: folder.appending(path: "export_4799.ply")) == expected)
        #expect(TrainingRun.archive(in: folder) == nil)
    }

    @Test func splatsThatCannotBeArchivedStay() async throws {
        let sandbox = try Sandbox(), folder = try makeRun(in: sandbox, last: trainedPLY(count: 700).dropLast(9))
        let before = try names(folder)
        await #expect(throws: RunArchiveError.unsupportedPLY) { try await TrainingRun.archive(folder) }
        #expect(try names(folder) == before)
    }

    @Test func aRunThatTrainsIsNotArchived() async throws {
        let sandbox = try Sandbox(), folder = try makeRun(in: sandbox, status: .running), before = try names(folder)
        await #expect(throws: RunArchiveError.running) { try await TrainingRun.archive(folder) }
        #expect(try names(folder) == before)
    }

    @Test func thereMustBeSomethingToArchiveOrRestore() async throws {
        let sandbox = try Sandbox(), folder = try makeRun(in: sandbox)
        await #expect(throws: RunArchiveError.noArchive) { try await TrainingRun.restore(folder) }
        for export in try TrainingRun.exports(in: folder) { try FileManager.default.removeItem(at: export.url) }
        await #expect(throws: RunArchiveError.noSplats) { try await TrainingRun.archive(folder) }
    }

    @Test func aDamagedArchiveStays() async throws {
        let sandbox = try Sandbox(), folder = try makeRun(in: sandbox)
        try await TrainingRun.archive(folder)
        let archive = try #require(TrainingRun.archive(in: folder)), data = try Data(contentsOf: archive)
        try data.prefix(data.count / 2).write(to: archive)
        await #expect(throws: RunArchiveError.damaged) { try await TrainingRun.restore(folder) }
        #expect(try names(folder) == ["20261223-180028.aar", "run.json", "train.log"])
    }

    /// The app stopped after writing the archive and before deleting the splats: they still count, and can be archived again.
    @Test func splatsNextToAnArchiveCount() async throws {
        let sandbox = try Sandbox(), folder = try makeRun(in: sandbox), splats = trainedPLY(count: 300)
        try await TrainingRun.archive(folder)
        try splats.write(to: folder.appending(path: "export_4799.ply"))
        #expect(TrainingRun.archive(in: folder) == nil)
        try await TrainingRun.archive(folder)
        try await TrainingRun.restore(folder)
        #expect(try Data(contentsOf: folder.appending(path: "export_4799.ply")) == CompressedPLY.decode(CompressedPLY.encode(splats)))
    }
}

/// Archives and restores a copy of a trained run, and leaves the archive and the restored PLY in a folder to be scored.
///
///     STUDIOCORE_ARCHIVE_RUN=/path/to/project/runs/<id> STUDIOCORE_ARCHIVE_OUT=/path/to/folder swift test --filter RealArchiveCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_ARCHIVE_RUN"] != nil))
struct RealArchiveCheck {
    @Test func aTrainedRunIsArchivedAndRestored() async throws {
        let environment = ProcessInfo.processInfo.environment, files = FileManager.default, clock = ContinuousClock()
        let run = URL(filePath: try #require(environment["STUDIOCORE_ARCHIVE_RUN"])), out = URL(filePath: try #require(environment["STUDIOCORE_ARCHIVE_OUT"]))
        let folder = out.appending(path: run.lastPathComponent)
        try files.createDirectory(at: out, withIntermediateDirectories: true)
        try files.copyItem(at: run, to: folder)
        func size(_ url: URL) throws -> Double { Double(try files.attributesOfItem(atPath: url.path(percentEncoded: false))[.size] as? Int ?? 0) / 1e6 }
        let before = try size(#require(try TrainingRun.exports(in: folder).last).url)

        let packing = try await clock.measure { try await TrainingRun.archive(folder) }
        let archive = try #require(TrainingRun.archive(in: folder)), after = try size(archive)
        try files.copyItem(at: archive, to: out.appending(path: "\(run.lastPathComponent).aar"))
        let restoring = try await clock.measure { try await TrainingRun.restore(folder) }

        print("archive \(run.lastPathComponent): \(before) MB -> \(after) MB in \(packing), restored in \(restoring)")
        #expect(after < before / 5)
        #expect(try TrainingRun.exports(in: folder).count == 1)
    }
}
