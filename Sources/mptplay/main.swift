import AVFoundation
import Foundation
import OpenMPTKit

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

guard CommandLine.arguments.count == 2 else {
    printError("Usage: mptplay <module-file>")
    exit(1)
}

let url = URL(filePath: CommandLine.arguments[1])
let player: Player
do {
    player = try Player(url: url)
} catch {
    printError("Error: \(error.localizedDescription)")
    exit(1)
}

let info = player.info
print("Playing:  \(info.title.isEmpty ? url.lastPathComponent : info.title)")
print("Format:   \(info.typeLong) (\(info.type)), \(info.numChannels)ch")
print(String(format: "Length:   %.1fs", info.durationSeconds))
print("Press Ctrl-C to stop.")
print("")

let engine = AVAudioEngine()
player.attach(to: engine)
do {
    try engine.start()
} catch {
    printError("Audio engine failed: \(error.localizedDescription)")
    exit(1)
}

// Rows arrive as they become audible; pattern text comes from ModuleInfo,
// which is safe to read from any thread.
for await event in player.events() {
    switch event {
    case let .row(order, pattern, row):
        let cells = info.rowFormatted(pattern: pattern, row: row).joined(separator: " ")
        print(String(format: "%02d/%02d:%03d  ", order, pattern, row) + cells)
    case .ended:
        try? await Task.sleep(for: .milliseconds(200))
        engine.stop()
        exit(0)
    }
}
