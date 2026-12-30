import Testing
@testable import OpenMPTKit

@Test func waitsForTheWholeTimeUnlessInterrupted() async {
    let interrupter = Interrupter()
    #expect(await interrupter.wait(for: .milliseconds(1)))

    let wait = Task { await interrupter.wait(for: .seconds(60)) }
    try? await Task.sleep(for: .milliseconds(20))
    interrupter.interrupt()
    #expect(await wait.value == false)
}

@Test func anInterruptionBeforeTheWaitCounts() async {
    let interrupter = Interrupter()
    interrupter.interrupt()
    #expect(await interrupter.wait(for: .seconds(60)) == false)
    interrupter.reset()
    #expect(await interrupter.wait(for: .milliseconds(1)))
}

@Test func finishingInterruptsForGood() async {
    let interrupter = Interrupter()
    interrupter.finish()
    interrupter.reset()
    #expect(await interrupter.wait(for: .seconds(60)) == false)
}
