import Foundation

/// Builds a small, valid ProTracker MOD in memory so the tests don't depend
/// on files outside the repository.
///
/// Layout: 4 channels, one looped square-wave sample, one pattern played
/// twice. Each channel starts a note every 16 rows, offset by its index.
enum Fixtures {
    static let modData: Data = {
        var d = Data()

        func ascii(_ s: String, _ n: Int) {
            var bytes = Array(s.utf8.prefix(n))
            bytes += [UInt8](repeating: 0, count: n - bytes.count)
            d.append(contentsOf: bytes)
        }
        func be16(_ v: Int) { d.append(contentsOf: [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }

        let sample: [UInt8] = (0..<32).map { $0 < 16 ? 0x40 : 0xC0 }  // signed 8-bit square

        ascii("OpenMPTKit test", 20)
        for i in 0..<31 {
            if i == 0 {
                ascii("square", 22)
                be16(sample.count / 2)   // length in words
                d.append(0)              // finetune
                d.append(64)             // volume
                be16(0)                  // loop start (words)
                be16(sample.count / 2)   // loop length (words)
            } else {
                ascii("", 22); be16(0); d.append(0); d.append(0); be16(0); be16(1)
            }
        }
        d.append(2)                      // song length
        d.append(127)                    // restart byte
        var orders = [UInt8](repeating: 0, count: 128)
        orders[0] = 0; orders[1] = 0
        d.append(contentsOf: orders)
        ascii("M.K.", 4)

        let periods = [428, 381, 339, 320]  // C, D, E, F (ProTracker octave 2)
        for row in 0..<64 {
            for ch in 0..<4 {
                if row % 16 == ch {
                    let period = periods[(row / 16 + ch) % 4]
                    let smp = 1
                    d.append(UInt8((smp & 0xF0) | (period >> 8 & 0x0F)))
                    d.append(UInt8(period & 0xFF))
                    d.append(UInt8((smp & 0x0F) << 4))  // no effect
                    d.append(0)
                } else {
                    d.append(contentsOf: [0, 0, 0, 0])
                }
            }
        }
        d.append(contentsOf: sample)
        return d
    }()

    /// The MOD written to a temporary file once per test process.
    static let modURL: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("openmptkit-fixture-\(ProcessInfo.processInfo.processIdentifier).mod")
        try! modData.write(to: url)
        return url
    }()
}
