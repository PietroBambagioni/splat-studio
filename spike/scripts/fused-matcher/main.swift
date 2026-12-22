import Foundation

// Times FusedMatcher against the app's GPUMatcher on real features and checks that the matches are the
// same. Pairs come from a file of COLMAP pair ids, one per line (`preemptive_recall.py --write-pairs`);
// only the partners of every n-th image are matched, to keep the run short. Pass a copy of the database.
//
//     swiftc -O -swift-version 5 spike/scripts/fused-matcher/*.swift \
//         StudioCore/Sources/StudioCore/Matching/{GPUMatcher,ColmapDatabase}.swift -o /tmp/fused-matcher
//     /tmp/fused-matcher copy.db pairs.txt 13

let arguments = CommandLine.arguments
guard arguments.count == 4, let everyNth = Int(arguments[3]), everyNth > 0 else {
    fatalError("usage: fused-matcher <database> <pair ids> <n>")
}
let images = try ColmapDatabase(at: URL(filePath: arguments[1])).descriptors()
let index = Dictionary(uniqueKeysWithValues: images.enumerated().map { ($1.imageID, $0) })
var partners = Array(repeating: [Int](), count: images.count)
for pair in try String(contentsOfFile: arguments[2], encoding: .utf8).split(separator: "\n").compactMap({ Int64($0) }) {
    let b = pair % ColmapDatabase.maxImageID, a = (pair - b) / ColmapDatabase.maxImageID
    let (i, j) = (index[a]!, index[b]!)
    if min(i, j) % everyNth == 0 { partners[min(i, j)].append(max(i, j)) }
}
partners = partners.map { $0.sorted() }
let pairs = partners.reduce(0) { $0 + $1.count }

func timed(_ name: String, _ run: () throws -> [GPUMatcher.PairMatches]) rethrows -> [String: [SIMD2<UInt32>]] {
    let clock = ContinuousClock()
    let start = clock.now
    let result = try run()
    let elapsed = clock.now - start
    print("\(name): \(pairs) pairs, \(result.count) kept, \(result.reduce(0) { $0 + $1.matches.count }) matches, "
        + "\(elapsed), \(elapsed / pairs) per pair")
    return Dictionary(uniqueKeysWithValues: result.map { ("\($0.a)-\($0.b)", $0.matches) })
}

let current = try timed("GPUMatcher") { try GPUMatcher().match(images, partners: partners) }
let fused = try timed("FusedMatcher") { try FusedMatcher().match(images, partners: partners) }
print("same matches: \(current == fused)")
