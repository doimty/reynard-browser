//
//  PageStatusBarSamplingState.swift
//  Reynard
//

import Foundation

/// Scheduling and capture ownership, independent of UIKit/compositor callbacks.
struct PageStatusBarSamplingState {
    struct Capture {
        let generation: Int
        let startedAt: TimeInterval
    }

    private(set) var generation = 0
    private(set) var isCapturing = false
    private(set) var needsSample = false
    private(set) var needsImmediateSample = false
    private(set) var lastSampleTime: TimeInterval = -.infinity
    private(set) var captureCosts: [TimeInterval] = []

    /// Retain ownership of any outstanding capture until its callback arrives.
    mutating func invalidate() {
        generation += 1
        needsSample = false
        needsImmediateSample = false
    }

    mutating func cancelRequest() {
        needsSample = false
        needsImmediateSample = false
    }

    mutating func request(immediately: Bool) {
        needsSample = true
        needsImmediateSample = needsImmediateSample || immediately
    }

    var medianCaptureCost: TimeInterval {
        guard !captureCosts.isEmpty else { return 0 }
        return captureCosts.sorted()[captureCosts.count / 2]
    }

    /// Async latency is a conservative budget proxy, not measured GPU/CPU time.
    /// Use 500ms while cheap; select the next interval keeping it within 5%.
    func recheckInterval(lowPower: Bool) -> TimeInterval {
        let minimum: TimeInterval = lowPower ? 1 : 0.5
        // Ignore a single cold compositor/IPC startup when choosing a cadence.
        let budget = captureCosts.count >= 4 ? medianCaptureCost * 20 : 0
        return [minimum, 1, 2, 5].first { $0 >= max(minimum, budget) } ?? max(5, budget)
    }

    func delay(now: TimeInterval, lowPower: Bool) -> TimeInterval? {
        guard needsSample, !isCapturing else { return nil }
        if needsImmediateSample { return 0 }
        let minimum: TimeInterval = lowPower ? 0.25 : 0.12
        let interval = max(minimum, captureCosts.count >= 4 ? medianCaptureCost * 20 : 0)
        return max(0, interval - (now - lastSampleTime))
    }

    mutating func beginCapture(now: TimeInterval) -> Capture? {
        guard needsSample, !isCapturing else { return nil }
        isCapturing = true
        needsSample = false
        needsImmediateSample = false
        lastSampleTime = now
        return Capture(generation: generation, startedAt: now)
    }

    /// False means navigation/visibility changed while the compositor was busy.
    mutating func finishCapture(_ capture: Capture, now: TimeInterval) -> Bool {
        isCapturing = false
        captureCosts.append(max(0, now - capture.startedAt))
        if captureCosts.count > 8 { captureCosts.removeFirst() }
        return capture.generation == generation
    }
}
