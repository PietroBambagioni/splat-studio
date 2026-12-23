import CoreGraphics
import Foundation
import ImageIO
import InstantGS
import UniformTypeIdentifiers

let usage = """
usage: igs DATASET OUTPUT [options]
Trains on DATASET (images/ and sparse/0) and writes to OUTPUT, a folder without another training:
  export_<step>.ply   the splats at the last step, and before it with --export-every
  renders/            the held-out photos as the splats show them, with --save-renders
  report.json         times, memory and scores
On a terminal it shows its progress. SIGTERM stops it; a file that it was writing is not left behind under its name.
  --standard          train for the filter of 3DGS, which Brush and other viewers use, instead of InstantGS's
  --longer N          N times the steps between the same events (1): long videos need more
  --max-splats N      no more splits beyond N splats (3000000 with --standard)
  --export-every N    an export every N steps too
  --test-every N      hold out one photo in N (8); 0 holds out none
  --seed N            (42)
  --save-renders
  --dssim X, --l2 X, --box-scale X, --box-outside X    see Recipe.swift
"""
let arguments = Array(CommandLine.arguments.dropFirst())
func value(_ name: String) -> String? { arguments.firstIndex(of: name).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil } }
func number<T: LosslessStringConvertible>(_ name: String) -> T? {
    guard let text = value(name) else { return nil }
    guard let number = T(text) else { fail("\(name) \(text) is not a number") }
    return number
}
func fail(_ message: String) -> Never { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }
guard arguments.count >= 2 else { fail(usage) }

@MainActor func run() throws {
    let launched = ContinuousClock.now
    func elapsed() -> Double { let d = (ContinuousClock.now - launched).components; return Double(d.seconds) + Double(d.attoseconds) * 1e-18 }
    setvbuf(stdout, nil, _IOLBF, 0)
    let terminal = isatty(STDOUT_FILENO) == 1
    var recipe = arguments.contains("--standard") ? Recipe.viewers : .qualityTanksAndTemples
    if let v: Double = number("--box-scale") { recipe.boxScale = v }
    if let v: Double = number("--dssim") { recipe.dssim = v }
    if let v: Double = number("--l2") { recipe.l2 = v }
    if let v: Double = number("--box-outside") { recipe.boxOutside = v }
    if let v: Int = number("--max-splats") { recipe.maximumSplats = v }
    if let v: Int = number("--longer") { recipe = recipe.stretched(by: v) }
    let every: Int? = number("--export-every")
    guard recipe.iterations > 1, recipe.maximumSplats > 0, every ?? 1 > 0 else { fail("--longer, --max-splats and --export-every need at least 1") }

    let testEvery: Int = number("--test-every") ?? 8, seed: UInt64 = number("--seed") ?? 42
    print("[igs] Loading dataset")
    let dataset = try Dataset(URL(filePath: arguments[0]), testEvery: testEvery)
    let output = URL(filePath: arguments[1]), renders = output.appending(path: "renders"), files = FileManager.default
    let savesRenders = arguments.contains("--save-renders")
    if files.fileExists(atPath: output.path) {
        guard try !files.contentsOfDirectory(atPath: output.path).contains(where: { $0.hasPrefix("export_") || $0 == "report.json" }) else { fail("\(output.path) has a training already") }
    }
    try files.createDirectory(at: output, withIntermediateDirectories: true)
    print("\(dataset.training.count) photos to train on, \(dataset.test.count) held out, \(dataset.points.count) points, extent \(dataset.extent)")
    let trainer = try Trainer(dataset: dataset, recipe: recipe, seed: seed), last = trainer.lastStep
    print(String(format: "ready after %.1f s", elapsed()))
    func export(_ step: Int) throws {
        let digits = String(step), name = String(repeating: "0", count: String(last).count - digits.count) + digits
        try trainer.export(output.appending(path: "export_\(name).ply"))
    }
    if terminal { trainer.log = { print("\r\($0)") } }
    try trainer.train(snapshotEvery: every, snapshot: { try export($0) }) { step in
        guard terminal && (step % 10 == 0 || step == last) else { return }
        print("\r\(step)/\(last) Steps", terminator: step == last ? "\n" : "")
        // The app that opened the terminal is gone: nobody waits for the splats.
        if fflush(stdout) != 0 || ferror(stdout) != 0 { fail("igs: the terminal was closed") }
    }
    try export(last)
    let total = elapsed()
    if savesRenders { try files.createDirectory(at: renders, withIntermediateDirectories: true) }
    var psnr = 0.0, ssim = 0.0
    for camera in dataset.test {
        let photo = try trainer.render(camera), score = Score(photo, try dataset.photo(camera))
        psnr += score.psnr / Double(dataset.test.count)
        ssim += score.ssim / Double(dataset.test.count)
        guard savesRenders else { continue }
        let data = photo.pixels.withUnsafeBytes { Data($0) }
        let image = CGImage(
            width: photo.width, height: photo.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4 * photo.width, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: data as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)!
        let url = renders.appending(path: ((camera.name as NSString).lastPathComponent as NSString).deletingPathExtension + ".png")
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
    var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(trainer.report)) as! [String: Any]
    fields["launch_to_export"] = total
    if !dataset.test.isEmpty {
        (fields["psnr"], fields["ssim"]) = (psnr, ssim)
        print(String(format: "Eval iter %d: PSNR %.4f, ssim %.4f", last, psnr, ssim))
    }
    let json = try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys])
    try json.write(to: output.appending(path: "report.json"))
    print(String(decoding: json, as: UTF8.self))
}

do { try run() } catch { fail("igs: \((error as NSError).domain == NSCocoaErrorDomain ? error.localizedDescription : String(describing: error))") }
