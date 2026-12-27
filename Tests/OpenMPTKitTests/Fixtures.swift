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

extension Fixtures {
    /// A pattern effect on channel 1 of a generated MOD.
    struct Effect {
        let pattern: Int
        let row: Int
        /// ProTracker effect number, 0x0–0xF (e.g. 0xB jump, 0xD break, 0xE extended).
        let command: UInt8
        let parameter: UInt8
    }

    /// A 4-channel MOD with the given order list, `patternCount` empty
    /// patterns, a note on channel 2 every 16 rows, and `effects` on
    /// channel 1. Default speed 6, tempo 125, so a row lasts 0.12 s.
    static func mod(orders: [Int], patternCount: Int, effects: [Effect] = []) -> Data {
        var d = Data()
        func ascii(_ s: String, _ n: Int) {
            var bytes = Array(s.utf8.prefix(n))
            bytes += [UInt8](repeating: 0, count: n - bytes.count)
            d.append(contentsOf: bytes)
        }
        func be16(_ v: Int) { d.append(contentsOf: [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }

        let sample: [UInt8] = (0..<32).map { $0 < 16 ? 0x40 : 0xC0 }
        ascii("OpenMPTKit flow", 20)
        for i in 0..<31 {
            ascii(i == 0 ? "square" : "", 22)
            be16(i == 0 ? sample.count / 2 : 0)
            d.append(0)
            d.append(i == 0 ? 64 : 0)
            be16(0)
            be16(i == 0 ? sample.count / 2 : 1)
        }
        d.append(UInt8(orders.count))
        d.append(127)
        var orderBytes = [UInt8](repeating: 0, count: 128)
        for (i, p) in orders.enumerated() { orderBytes[i] = UInt8(p) }
        d.append(contentsOf: orderBytes)
        ascii("M.K.", 4)

        for pattern in 0..<patternCount {
            for row in 0..<64 {
                let effect = effects.first { $0.pattern == pattern && $0.row == row }
                d.append(contentsOf: [0, 0, effect?.command ?? 0, effect?.parameter ?? 0])
                if row % 16 == 0 {
                    d.append(contentsOf: [0x01, 0xAC, 0x10, 0x00])  // C-2, sample 1
                } else {
                    d.append(contentsOf: [0, 0, 0, 0])
                }
                d.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0])
            }
        }
        d.append(contentsOf: sample)
        return d
    }
}

extension Fixtures {
    /// One of the BSD-licensed test modules libopenmpt ships: `test.mod`,
    /// `test.s3m`, `test.xm` or `test.mptm`.
    static func vendoredModule(_ name: String) -> URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/Clibopenmpt/test/\(name)")
    }
}

extension Fixtures {
    /// An effect on channel 1 of a generated S3M.
    struct S3MEffect {
        let row: Int
        /// The letter Scream Tracker shows, A–Z.
        let command: Character
        let parameter: UInt8
    }

    /// A 2-channel Scream Tracker 3 module with one 64-row pattern, played
    /// twice, no samples, and `effects` on channel 1. Default speed 6,
    /// tempo 125.
    static func s3m(effects: [S3MEffect]) -> Data {
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        func pad(_ d: inout Data) { d.append(Data(count: (16 - d.count % 16) % 16)) }

        var d = Data("OpenMPTKit S3M".utf8)
        d.append(Data(count: 28 - d.count))
        d.append(contentsOf: [0x1A, 16, 0, 0])
        d.append(contentsOf: le16(4) + le16(0) + le16(1))        // orders, instruments, patterns
        d.append(contentsOf: le16(0) + le16(0x1320) + le16(2))   // flags, ST3.20, unsigned samples
        d.append(contentsOf: Array("SCRM".utf8))
        d.append(contentsOf: [64, 6, 125, 0xB0, 0, 0])           // volume, speed, tempo, mix, clicks, pan
        d.append(Data(count: 10))
        d.append(contentsOf: [0, 8] + [UInt8](repeating: 0xFF, count: 30))  // channel settings: one left, one right
        d.append(contentsOf: [0, 0, 0xFF, 0xFF])                 // order list
        let pointerOffset = d.count
        d.append(contentsOf: [0, 0])
        pad(&d)
        let paragraph = le16(d.count / 16)
        d[pointerOffset] = paragraph[0]
        d[pointerOffset + 1] = paragraph[1]

        var rows: [UInt8] = []
        for row in 0..<64 {
            for effect in effects where effect.row == row {
                rows += [0x80, effect.command.asciiValue! - 0x40, effect.parameter]  // channel 1, effect only
            }
            rows.append(0)
        }
        d.append(contentsOf: le16(rows.count + 2) + rows)
        pad(&d)
        return d
    }
}
