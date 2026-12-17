//
//  PageStatusBarColorState.swift
//  Reynard
//

import Foundation

/// Keep a painted edge until its replacement arrives, including canvas/theme updates.
/// Cached colors belong to live sessions only and never leave memory.
struct PageStatusBarColorState<Color> {
    private struct CachedColor {
        weak var page: AnyObject?
        let color: Color
    }

    private weak var page: AnyObject?
    private var cache: [ObjectIdentifier: CachedColor] = [:]
    private var sampledColor: Color?
    private var fallbackColor: Color

    init(fallbackColor: Color) {
        self.fallbackColor = fallbackColor
    }

    var color: Color { sampledColor ?? fallbackColor }

    mutating func update(page: AnyObject?, fallbackColor: Color) {
        cache = cache.filter { $0.value.page != nil }
        if self.page !== page || page == nil {
            sampledColor = page.flatMap { newPage in
                guard let cached = cache[ObjectIdentifier(newPage)], cached.page === newPage else { return nil }
                return cached.color
            }
            self.page = page
        }
        self.fallbackColor = fallbackColor
    }

    mutating func accept(_ color: Color?) {
        // A failed/multicolored snapshot is not evidence of a new canvas-colored edge.
        guard let color, let page else { return }
        sampledColor = color
        cache[ObjectIdentifier(page)] = CachedColor(page: page, color: color)
    }
}

/// Analyze actual sRGB edge pixels, without inventing a color from unrelated channels.
enum PageStatusBarColorSampler {
    struct RGB: Equatable {
        let red: UInt8
        let green: UInt8
        let blue: UInt8

        func distance(to other: RGB) -> Int {
            max(abs(Int(red) - Int(other.red)), abs(Int(green) - Int(other.green)),
                abs(Int(blue) - Int(other.blue)))
        }
    }

    static func color(inRGBA pixels: [UInt8]) -> RGB? {
        guard !pixels.isEmpty, pixels.count.isMultiple(of: 4) else { return nil }
        let count = pixels.count / 4
        let colors = (0..<count).compactMap { index -> RGB? in
            let offset = index * 4
            // Do not composite transparent/unpainted pixels over a possibly stale canvas.
            guard pixels[offset + 3] >= 250 else { return nil }
            return RGB(red: pixels[offset], green: pixels[offset + 1], blue: pixels[offset + 2])
        }
        guard colors.count * 3 >= count * 2 else { return nil }
        var dominant: [RGB] = []
        for candidate in Set(colors.map { Int($0.red) << 16 | Int($0.green) << 8 | Int($0.blue) }).sorted() {
            let color = RGB(
                red: UInt8(candidate >> 16), green: UInt8((candidate >> 8) & 255), blue: UInt8(candidate & 255)
            )
            let matches = colors.filter { $0.distance(to: color) <= 10 }
            if matches.count > dominant.count { dominant = matches }
        }
        guard dominant.count * 3 >= count * 2 else { return nil }
        let median = RGB(
            red: dominant.map(\.red).sorted()[dominant.count / 2],
            green: dominant.map(\.green).sorted()[dominant.count / 2],
            blue: dominant.map(\.blue).sorted()[dominant.count / 2]
        )
        return dominant.min { $0.distance(to: median) < $1.distance(to: median) }
    }
}
