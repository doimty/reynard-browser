// Run with:
// swiftc browser/Reynard/Client/Interface/Chrome/PageStatusBarSamplingState.swift \
//   tools/development/test-statusbar-sampling.swift -o /tmp/reynard-sampling-tests
// /tmp/reynard-sampling-tests

import Foundation

@main
struct PageStatusBarSamplingTests {
    static func main() {
        navigationWhileCapturing()
        hideAndResumeWhileCapturing()
        coalescedScrollEvents()
        captureBudgetAndRecovery()
        print("PASS: 4 status-bar sampling scenarios")
    }

    static func navigationWhileCapturing() {
        var state = PageStatusBarSamplingState()
        state.request(immediately: true)
        let oldPage = state.beginCapture(now: 10)!

        // Several navigations can arrive before the old compositor responds.
        for _ in 0..<3 {
            state.invalidate()
            state.request(immediately: true)
            precondition(state.delay(now: 10.01, lowPower: false) == nil)
            precondition(state.beginCapture(now: 10.01) == nil)
        }
        precondition(!state.finishCapture(oldPage, now: 10.02))
        precondition(state.delay(now: 10.02, lowPower: false) == 0)
        let newPage = state.beginCapture(now: 10.02)!
        precondition(state.finishCapture(newPage, now: 10.03))
        precondition(state.delay(now: 10.03, lowPower: false) == nil)
    }

    static func hideAndResumeWhileCapturing() {
        var state = PageStatusBarSamplingState()
        state.request(immediately: true)
        let oldCapture = state.beginCapture(now: 20)!
        state.invalidate()
        state.cancelRequest()
        precondition(state.delay(now: 21, lowPower: false) == nil)

        // Returning to the page must wait for ownership, then sample immediately.
        state.request(immediately: true)
        precondition(state.beginCapture(now: 21) == nil)
        precondition(!state.finishCapture(oldCapture, now: 21.01))
        precondition(state.delay(now: 21.01, lowPower: true) == 0)
        let resumed = state.beginCapture(now: 21.01)!
        precondition(state.finishCapture(resumed, now: 21.02))
        state.request(immediately: false)
        state.cancelRequest()
        precondition(state.beginCapture(now: 22) == nil)
    }

    static func coalescedScrollEvents() {
        var state = PageStatusBarSamplingState()
        state.request(immediately: false)
        let capture = state.beginCapture(now: 30)!
        for _ in 0..<100 {
            state.request(immediately: false)
            precondition(state.beginCapture(now: 30.01) == nil)
        }
        precondition(state.finishCapture(capture, now: 30.01))
        precondition(state.delay(now: 30.01, lowPower: false)! > 0)
        precondition(state.delay(now: 30.01, lowPower: true)!
                     > state.delay(now: 30.01, lowPower: false)!)
        precondition(state.delay(now: 30.5, lowPower: false) == 0)
        let next = state.beginCapture(now: 30.5)!
        precondition(state.finishCapture(next, now: 30.51))
        precondition(state.delay(now: 31, lowPower: false) == nil)
    }

    static func captureBudgetAndRecovery() {
        var state = PageStatusBarSamplingState()
        precondition(state.recheckInterval(lowPower: false) == 0.5)
        precondition(state.recheckInterval(lowPower: true) == 1)
        var now: TimeInterval = 40
        func record(_ cost: TimeInterval) {
            state.request(immediately: true)
            let capture = state.beginCapture(now: now)!
            precondition(state.finishCapture(capture, now: now + cost))
            now += 1
        }

        // One cold start must not make every later theme change slow.
        record(0.2)
        for _ in 0..<4 { record(0.005) }
        precondition(state.recheckInterval(lowPower: false) == 0.5)
        for _ in 0..<8 { record(0.08) }
        precondition(state.recheckInterval(lowPower: false) >= 1.6)
        for _ in 0..<8 { record(0.005) }
        precondition(state.recheckInterval(lowPower: false) == 0.5)
        precondition(state.captureCosts.count == 8)
    }
}
