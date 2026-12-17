// Run with:
// swiftc browser/Reynard/Client/Interface/Chrome/PageStatusBarColorState.swift \
//   tools/development/test-statusbar-colors.swift -o /tmp/reynard-color-tests
// /tmp/reynard-color-tests

import Foundation

@main
struct PageStatusBarColorTests {
    static func main() {
        themeAndDocumentPaints()
        switchTabsAndResume()
        releasedPageCannotLeakColor()
        sampleSolidEdgeWithIcons()
        rejectMixedAndTransparentEdges()
        print("PASS: 5 status-bar color scenarios")
    }

    static func themeAndDocumentPaints() {
        let page = NSObject()
        var state = PageStatusBarColorState(fallbackColor: "system-black")
        state.update(page: page, fallbackColor: "white-canvas")
        state.accept("white-header")
        // Gecko can send its black system canvas before a new theme/document paints.
        state.update(page: page, fallbackColor: "system-black")
        precondition(state.color == "white-header")
        state.accept(nil)
        precondition(state.color == "white-header")
        state.accept("navy-header")
        precondition(state.color == "navy-header")
    }

    static func switchTabsAndResume() {
        let light = NSObject(), dark = NSObject()
        var state = PageStatusBarColorState(fallbackColor: "system-black")
        state.update(page: light, fallbackColor: "system-black")
        state.accept("white")
        state.update(page: dark, fallbackColor: "navy-canvas")
        precondition(state.color == "navy-canvas")
        state.accept("navy-header")
        state.update(page: light, fallbackColor: "system-black")
        precondition(state.color == "white")
        state.update(page: nil, fallbackColor: "system-black")
        state.update(page: dark, fallbackColor: "system-black")
        precondition(state.color == "navy-header")
    }

    static func releasedPageCannotLeakColor() {
        var page: NSObject? = NSObject()
        weak let released = page
        var state = PageStatusBarColorState(fallbackColor: "canvas")
        state.update(page: page, fallbackColor: "canvas")
        state.accept("private-color")
        page = nil
        precondition(released == nil)
        state.update(page: nil, fallbackColor: "no-page-canvas")
        precondition(state.color == "no-page-canvas")
        state.update(page: NSObject(), fallbackColor: "new-canvas")
        precondition(state.color == "new-canvas")
    }

    static func rgba(_ red: UInt8, _ green: UInt8, _ blue: UInt8, count: Int, alpha: UInt8 = 255) -> [UInt8] {
        Array(repeating: [red, green, blue, alpha], count: count).flatMap { $0 }
    }

    static func sampleSolidEdgeWithIcons() {
        let navy = PageStatusBarColorSampler.RGB(red: 15, green: 23, blue: 42)
        let pixels = rgba(15, 23, 42, count: 120) + rgba(255, 255, 255, count: 40)
        precondition(PageStatusBarColorSampler.color(inRGBA: pixels) == navy)
        precondition(PageStatusBarColorSampler.color(inRGBA: rgba(249, 250, 251, count: 160))
                     == .init(red: 249, green: 250, blue: 251))
    }

    static func rejectMixedAndTransparentEdges() {
        // The old channel-wise median + 40 tolerance would accept unrelated shades.
        let mixed = rgba(15, 23, 42, count: 80) + rgba(45, 53, 72, count: 80)
        precondition(PageStatusBarColorSampler.color(inRGBA: mixed) == nil)
        let translucent = rgba(0, 0, 0, count: 100, alpha: 0) + rgba(249, 250, 251, count: 60)
        precondition(PageStatusBarColorSampler.color(inRGBA: translucent) == nil)
        precondition(PageStatusBarColorSampler.color(inRGBA: []) == nil)
        precondition(PageStatusBarColorSampler.color(inRGBA: [1, 2, 3]) == nil)
    }
}
