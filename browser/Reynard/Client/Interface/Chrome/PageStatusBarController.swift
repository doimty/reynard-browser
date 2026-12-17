//
//  PageStatusBarController.swift
//  Reynard
//

import GeckoView
import UIKit

/// A color extension of the page; the Gecko viewport stays inside the safe area.
final class PageStatusBarController {
    private enum UX {
        static let sampleInterval: TimeInterval = 0.4
        static let snapshotPixelWidth: CGFloat = 64
        static let sampleHeight: CGFloat = 6
        static let sampleCount = 32
        static let maximumChannelDifference = 40
    }

    let view = PageStatusBarView()
    var onColorChanged: (() -> Void)?

    private weak var session: GeckoSession?
    private var fallbackColor: UIColor = .systemBackground
    private var sampledColor: UIColor?
    private var allowsSampling = true
    private var generation = 0
    private var pendingSample: DispatchWorkItem?
    private var isCapturing = false
    private var needsSample = false
    private var lastSampleTime: TimeInterval = 0

    var preferredStatusBarStyle: UIStatusBarStyle {
        return backgroundColor.isLightColor(in: view.traitCollection) ? .darkContent : .lightContent
    }

    private var backgroundColor: UIColor {
        return sampledColor ?? fallbackColor
    }

    deinit {
        pendingSample?.cancel()
    }

    func update(session: GeckoSession?, backgroundColor: UIColor, allowsSampling: Bool = true) {
        let changesSession = self.session !== session
        self.allowsSampling = allowsSampling
        fallbackColor = Self.opaqueColor(backgroundColor, in: view.traitCollection)
        view.isHidden = session == nil
        if changesSession {
            self.session = session
            invalidateSample()
        } else {
            applyColor()
        }
    }

    /// Invalidate even for a reload of the same URL; old snapshot callbacks must be ignored.
    func invalidateSample() {
        generation += 1
        pendingSample?.cancel()
        pendingSample = nil
        sampledColor = nil
        needsSample = false
        applyColor()
        requestSample()
    }

    /// Coalesce scroll updates and allow at most one compositor snapshot in flight.
    func requestSample() {
        guard session != nil, canSample else { return }
        needsSample = true
        guard pendingSample == nil, !isCapturing else { return }

        let delay = max(0, UX.sampleInterval - (CACurrentMediaTime() - lastSampleTime))
        let work = DispatchWorkItem { [weak self] in
            self?.capturePageTop()
        }
        pendingSample = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private var canSample: Bool {
        return allowsSampling && !view.isHidden && view.window?.windowScene?.activationState == .foregroundActive
    }

    private func capturePageTop() {
        pendingSample = nil
        guard canSample, let session, let engineView = session.engineView,
              engineView.window != nil,
              engineView.bounds.width > 1, engineView.bounds.height > 1 else { return }
        // A failed snapshot keeps the canvas fallback until the next page/scroll event.

        needsSample = false
        isCapturing = true
        lastSampleTime = CACurrentMediaTime()
        let capturedGeneration = generation
        let capturedSize = engineView.bounds.size
        let scale = min(1, UX.snapshotPixelWidth / (capturedSize.width * engineView.contentScaleFactor))
        session.snapshot(scale: scale) { [weak self, weak session] image in
            guard let self else { return }
            self.isCapturing = false
            guard capturedGeneration == self.generation,
                  self.session === session,
                  session?.engineView?.bounds.size == capturedSize,
                  self.canSample else {
                self.requestSample()
                return
            }

            self.sampledColor = image.flatMap { Self.pageTopColor(in: $0, over: self.fallbackColor) }
            self.applyColor()
            if self.needsSample {
                self.requestSample()
            }
        }
    }

    private func applyColor() {
        guard view.dimmingTintColor?.isEqual(backgroundColor) != true else { return }
        view.dimmingTintColor = backgroundColor
        onColorChanged?()
    }

    private static func opaqueColor(_ color: UIColor, in traits: UITraitCollection) -> UIColor {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        var baseRed: CGFloat = 0, baseGreen: CGFloat = 0, baseBlue: CGFloat = 0, baseAlpha: CGFloat = 0
        let base = UIColor.systemBackground.resolvedColor(with: traits)
        guard color.resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              base.getRed(&baseRed, green: &baseGreen, blue: &baseBlue, alpha: &baseAlpha) else {
            return base
        }
        return UIColor(
            red: red * alpha + baseRed * (1 - alpha),
            green: green * alpha + baseGreen * (1 - alpha),
            blue: blue * alpha + baseBlue * (1 - alpha),
            alpha: 1
        )
    }

    private static func pageTopColor(in image: UIImage, over background: UIColor) -> UIColor? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let size = CGSize(width: CGFloat(UX.sampleCount), height: 1)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        format.opaque = true
        let strip = UIGraphicsImageRenderer(size: size, format: format).image { context in
            background.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            // UIImage.draw honors Gecko's down-mirrored snapshot orientation.
            image.draw(in: CGRect(
                x: 0, y: 0, width: size.width,
                height: image.size.height / min(UX.sampleHeight, image.size.height)
            ))
        }
        guard let cgImage = strip.cgImage else { return nil }
        var pixels = [UInt8](repeating: 0, count: UX.sampleCount * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: UX.sampleCount, height: 1,
                bitsPerComponent: 8, bytesPerRow: UX.sampleCount * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cgImage, in: CGRect(origin: .zero, size: size))
            return true
        }
        guard rendered else { return nil }

        // Median channels reduce the influence of text/icons on a mostly solid header.
        func median(_ channel: Int) -> Int {
            let values = (0..<UX.sampleCount).map { pixels[$0 * 4 + channel] }.sorted()
            return Int(values[UX.sampleCount / 2])
        }
        let channels = (0..<3).map(median)
        let matchingSamples = (0..<UX.sampleCount).filter { sample in
            (0..<3).allSatisfy { channel in
                abs(Int(pixels[sample * 4 + channel]) - channels[channel]) <= UX.maximumChannelDifference
            }
        }.count
        // Photos and multicolored headers have no single useful extension color.
        guard matchingSamples * 3 >= UX.sampleCount * 2 else { return nil }
        return UIColor(
            red: CGFloat(channels[0]) / 255,
            green: CGFloat(channels[1]) / 255,
            blue: CGFloat(channels[2]) / 255,
            alpha: 1
        )
    }
}

final class PageStatusBarView: VariableBlurView {
    static let fadeHeight: CGFloat = 16

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        direction = .down
        maximumBlurRadius = 12
        dimmingAlpha = .constant(alpha: 1)
        dimmingClearExtension = nil
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        let inset = GradientSizing.absolute(position: max(0, bounds.height - Self.fadeHeight))
        if dimmingFullColorInset != inset {
            dimmingFullColorInset = inset
            blurMaximumRadiusInset = inset
        }
        super.layoutSubviews()
    }
}
