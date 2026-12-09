import Testing
@testable import StudioCore

@Suite struct HLGToSDRTests {
    private func convert(_ pixels: [(Float, Float, Float)]) -> [(Float, Float, Float)] {
        var red = pixels.map(\.0), green = pixels.map(\.1), blue = pixels.map(\.2)
        HLGToSDR.convert(red: &red, green: &green, blue: &blue)
        return pixels.indices.map { (red[$0], green[$0], blue[$0]) }
    }

    /// Values from the independent numpy implementation in spike/scripts/check_hlg_tonemap.py.
    @Test func matchesReferenceImplementation() {
        let cases: [(input: (Float, Float, Float), expected: (Float, Float, Float))] = [
            ((0, 0, 0), (0, 0, 0)),
            ((0.1, 0.1, 0.1), (0.13433, 0.13433, 0.13433)),
            ((0.25, 0.25, 0.25), (0.29798, 0.29798, 0.29798)),
            ((0.38, 0.38, 0.38), (0.42886, 0.42886, 0.42886)),
            ((0.5, 0.5, 0.5), (0.54445, 0.54445, 0.54445)),
            ((0.6, 0.6, 0.6), (0.65613, 0.65613, 0.65613)),
            ((0.75, 0.75, 0.75), (0.90028, 0.90028, 0.90028)),
            ((0.9, 0.9, 0.9), (0.99892, 0.99892, 0.99892)),
            ((1, 1, 1), (1, 1, 1)),
            ((0.7, 0.5, 0.3), (0.92183, 0.50439, 0.31083)),
            ((0.3, 0.6, 0.2), (0, 0.67769, 0.10184)),
            ((0.2, 0.3, 0.8), (0, 0.34729, 1)),
            ((0.95, 0.9, 0.4), (1, 0.97444, 0)),
        ]
        for ((input, expected), output) in zip(cases, convert(cases.map(\.input))) {
            #expect(abs(output.0 - expected.0) < 1e-3 && abs(output.1 - expected.1) < 1e-3
                    && abs(output.2 - expected.2) < 1e-3, "\(input) -> \(output), expected \(expected)")
        }
    }

    /// BT.2408: HDR reference white (75% HLG) to 90% SDR.
    @Test func referenceWhiteMapsTo90Percent() {
        #expect(abs(convert([(0.75, 0.75, 0.75)])[0].0 - 0.9) < 0.002)
    }

    /// Increasing up to the top of the shoulder, where Float saturates at 1 (HLG above ~0.96).
    @Test func grayRampIsMonotonic() {
        let ramp = (1...200).map { Float($0) / 200 }
        let output = convert(ramp.map { ($0, $0, $0) }).map(\.0)
        let steps = Array(zip(ramp, zip(output, output.dropFirst())))
        #expect(steps.allSatisfy { $0.1.0 <= $0.1.1 })
        #expect(steps.filter { $0.0 < 0.96 }.allSatisfy { $0.1.0 < $0.1.1 })
    }
}
