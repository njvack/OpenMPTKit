import Foundation
import Testing
@testable import OpenMPTKit

@Test func rawMessageIsEmptyWithoutAMessage() throws {
    let mod = try ModuleInfo(data: Fixtures.modData)
    #expect(mod.message.contains("square"))  // libopenmpt fills in the sample names
    #expect(mod.rawMessage.isEmpty)

    let xm = try ModuleInfo(url: Fixtures.vendoredModule("test.xm"))
    #expect(xm.rawMessage.hasPrefix("OpenMPT Module Loader Test Suite"))
}

@Test func warningsAreSplitIntoLines() throws {
    #expect(try ModuleInfo(data: Fixtures.modData).warnings.isEmpty)
    let warnings = try ModuleInfo(url: Fixtures.vendoredModule("test.mptm")).warnings
    #expect(warnings.count == 2)
    #expect(warnings.contains { $0.contains("Plugin not found: Echo") })
}

@Test func plainModulesHaveNoOriginalTypeOrContainer() throws {
    let info = try ModuleInfo(data: Fixtures.modData)
    #expect(info.originalType.isEmpty && info.originalTypeLong.isEmpty)
    #expect(info.container.isEmpty && info.containerLong.isEmpty)
}

@Test func channelAndOrderNamesHaveOneEntryEach() throws {
    let info = try ModuleInfo(url: Fixtures.vendoredModule("test.xm"))
    #expect(info.channelNames == ["First Channel", "Second Channel"])
    #expect(info.orderNames.count == info.orders.count)
}

@Test func orderEntriesTellMarkersFromPatterns() throws {
    let info = try ModuleInfo(url: Fixtures.vendoredModule("test.s3m"))
    #expect(info.orderEntries.count == info.orders.count)
    #expect(info.orderEntries.contains(.skip))
    for (entry, pattern) in zip(info.orderEntries, info.orders) {
        if case .pattern(let index) = entry {
            #expect(index == pattern)
        } else {
            #expect(!(0..<info.numPatterns).contains(pattern))
        }
    }
}

// MARK: - Loading

@Test func canLoadGoesByContent() throws {
    #expect(Module.canLoad(data: Fixtures.modData))
    #expect(!Module.canLoad(data: Data()))
    #expect(!Module.canLoad(data: Data("Just some text, not a song.".utf8)))
    for name in ["test.mod", "test.s3m", "test.xm", "test.mptm"] {
        #expect(try Module.canLoad(url: Fixtures.vendoredModule(name)))
    }
    #expect(try !Module.canLoad(url: Fixtures.vendoredModule("test.cpp")))
    #expect(throws: (any Error).self) {
        try Module.canLoad(url: Fixtures.vendoredModule("no such file"))
    }
}

@Test func skippingSamplesKeepsTheRest() throws {
    let full = try Module(data: Fixtures.modData)
    let quick = try Module(data: Fixtures.modData, skipping: [.samples, .plugins])
    #expect(quick.title == full.title)
    #expect(quick.sampleNames == full.sampleNames)
    #expect(quick.durationSeconds == full.durationSeconds)
    #expect(quick.sampleData(1) == nil)

    let noPatterns = try Module(data: Fixtures.modData, skipping: .patterns)
    #expect(noPatterns.cell(pattern: 0, row: 0, channel: 0).isEmpty)
}

// MARK: - Controls

private func render(_ data: Data, controls: [Module.Control]) throws -> [Float] {
    let module = try Module(data: data)
    for control in controls {
        module.setControl(control)
    }
    var left = [Float](repeating: 0, count: 9600)
    var right = left
    _ = module.renderStereo(sampleRate: 48_000, frameCount: left.count, left: &left, right: &right)
    return left
}

@Test func amigaModelChangesTheSound() throws {
    let a500 = try render(Fixtures.modData, controls: [.emulateAmiga(true), .amigaModel(.a500)])
    let unfiltered = try render(Fixtures.modData, controls: [.emulateAmiga(true), .amigaModel(.unfiltered)])
    let a1200 = try render(Fixtures.modData, controls: [.amigaModel(.a1200), .emulateAmiga(true)])
    #expect(a500 != unfiltered)
    #expect(a500 != a1200)
    #expect(a1200 != unfiltered)
}

/// libopenmpt ignores a misspelled control silently, so check that each one
/// exists.
@Test func controlsAreKnownToLibopenmpt() throws {
    let module = try Module(data: Fixtures.modData)
    let controls: [Module.Control] = [
        .emulateAmiga(true), .tempoFactor(1.5), .pitchFactor(1.5), .oplVolumeFactor(0.5), .syncsSamplesOnSeek(false),
    ] + Module.AmigaModel.allCases.map { .amigaModel($0) }
    for control in controls {
        #expect(module.setControl(control), "\(control)")
    }
}

@Test func libraryDescribesItself() {
    #expect(LibOpenMPT.version.hasPrefix("0."))
    #expect(LibOpenMPT.license.contains("Redistribution and use"))
    #expect(!LibOpenMPT.credits.isEmpty)
    #expect(LibOpenMPT.websiteURL.hasPrefix("https://"))
}
