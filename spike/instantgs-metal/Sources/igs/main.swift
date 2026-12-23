import CoreGraphics
import Foundation
import ImageIO
import InstantGS
import UniformTypeIdentifiers

// Usage: igs DATASET OUTPUT [--standard] [--seed N] [--box-scale X] [--dssim X] [--l2 X] [--max-splats N] [--longer N] [--exposures FILE] [--fast] [--test-every N]
// Trains on DATASET (images/ and sparse/0) and writes OUTPUT/final.ply, OUTPUT/renders/ with the held-out views, and OUTPUT/report.json.
let arguments = Array(CommandLine.arguments.dropFirst())
func value(_ name: String) -> String? { arguments.firstIndex(of: name).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil } }
guard arguments.count >= 2 else { print("usage: igs DATASET OUTPUT [--seed N] [--box-scale X] [--dssim X] [--l2 X] [--fast] [--test-every N]"); exit(2) }
let output = URL(filePath: arguments[1]), renders = output.appending(path: "renders")
guard !FileManager.default.fileExists(atPath: output.path) else { print("\(output.path) exists"); exit(2) }

let launched = ContinuousClock.now
func elapsed() -> Double { let d = (ContinuousClock.now - launched).components; return Double(d.seconds) + Double(d.attoseconds) * 1e-18 }
setvbuf(stdout, nil, _IOLBF, 0)
var recipe = arguments.contains("--fast") ? Recipe() : .qualityTanksAndTemples
if arguments.contains("--fast") { (recipe.dssim, recipe.boxScale) = (1, 0.7) }
if arguments.contains("--standard") { (recipe.standardFilter, recipe.boxScale) = (true, 1) }  // For Brush and other viewers.
if let v = value("--box-scale") { recipe.boxScale = Double(v)! }
if let v = value("--max-splats") { recipe.maximumSplats = Int(v)! }
if let v = value("--dssim") { recipe.dssim = Double(v)! }
if let v = value("--l2") { recipe.l2 = Double(v)! }
if let v = value("--longer") { recipe = recipe.stretched(by: Int(v)!) }
// Lines of a file: red, green, blue, name of the photo.
var gains: [String: SIMD3<Float>] = [:]
if let path = value("--exposures") {
    for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") where !line.hasPrefix("#") {
        let words = line.split(separator: " ", maxSplits: 3), colors = words.prefix(3).map { Float($0)! }
        gains[String(words[3])] = SIMD3(colors[0], colors[1], colors[2])
    }
}
let dataset = try Dataset(URL(filePath: arguments[0]), testEvery: value("--test-every").map { Int($0)! } ?? 8, gains: gains)
if !gains.isEmpty { print("\((dataset.training + dataset.test).count { gains[$0.name] != nil }) photos with their exposure") }
print("\(dataset.training.count) photos to train on, \(dataset.test.count) held out, \(dataset.points.count) points, extent \(dataset.extent)")
let trainer = try Trainer(dataset: dataset, recipe: recipe, seed: value("--seed").map { UInt64($0)! } ?? 42)
print(String(format: "ready after %.1f s", elapsed()))
try trainer.train()
try FileManager.default.createDirectory(at: renders, withIntermediateDirectories: true)
try trainer.export(output.appending(path: "final.ply"))
let total = elapsed()
var sum = 0.0
for camera in dataset.test {
    let photo = try trainer.render(camera), truth = try dataset.photo(camera)
    var error = 0.0
    for i in photo.pixels.indices { for k in 0..<3 { let d = Double(photo.pixels[i][k]) - Double(truth.pixels[i][k]); error += d * d } }
    sum += -10 * log10(error / Double(3 * photo.pixels.count) / 65025)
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
if !dataset.test.isEmpty { fields["psnr"] = sum / Double(dataset.test.count) }
let json = try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys])
try json.write(to: output.appending(path: "report.json"))
print(String(decoding: json, as: UTF8.self))
