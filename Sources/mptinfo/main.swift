import OpenMPTKit
import Foundation

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

guard CommandLine.arguments.count > 1 else {
    printError("Usage: mptinfo <file> [file...]")
    exit(1)
}

for path in CommandLine.arguments.dropFirst() {
    let url = URL(filePath: path)
    let mod: Module
    do {
        mod = try Module(url: url)
    } catch {
        printError("Error loading \(path): \(error.localizedDescription)")
        continue
    }

    print("File:       \(url.lastPathComponent)")
    print("Title:      \(mod.title.isEmpty ? "(none)" : mod.title)")
    if !mod.artist.isEmpty { print("Artist:     \(mod.artist)") }
    if !mod.date.isEmpty   { print("Date:       \(mod.date)") }
    print("Format:     \(mod.typeLong) (\(mod.type))")
    if !mod.originalTypeLong.isEmpty { print("Original:   \(mod.originalTypeLong)") }
    if !mod.containerLong.isEmpty { print("Container:  \(mod.containerLong)") }
    if !mod.tracker.isEmpty { print("Tracker:    \(mod.tracker)") }
    print("Channels:   \(mod.numChannels)")
    print("Orders:     \(mod.numOrders)")
    print("Patterns:   \(mod.numPatterns)")

    if mod.numInstruments > 0 {
        print("Instruments: \(mod.numInstruments)")
        for (i, name) in mod.instrumentNames.enumerated() where !name.isEmpty {
            print("  \(String(format: "%02d", i + 1)): \(name)")
        }
    }

    if mod.numSamples > 0 {
        print("Samples:    \(mod.numSamples)")
        for (i, name) in mod.sampleNames.enumerated() where !name.isEmpty {
            print("  \(String(format: "%02d", i + 1)): \(name)")
        }
    }

    if !mod.warnings.isEmpty {
        print("Warnings:")
        for warning in mod.warnings {
            print("  \(warning)")
        }
    }

    if !mod.rawMessage.isEmpty {
        print("Message:")
        for line in mod.rawMessage.split(separator: "\n", omittingEmptySubsequences: false) {
            print("  \(line)")
        }
    }

    print("")
}
