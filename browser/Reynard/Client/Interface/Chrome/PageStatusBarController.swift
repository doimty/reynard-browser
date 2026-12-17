//
//  PageStatusBarController.swift
//  Reynard
//

import GeckoView
import UIKit

/// A color extension of the page; the Gecko viewport stays inside the safe area.
final class PageStatusBarController: NSObject {
    private enum UX {
        static let sampleInterval: TimeInterval = 0.4
        static let colorRecheckInterval: TimeInterval = 2
        static let lowPowerColorRecheckInterval: TimeInterval = 5
        // Match ToolbarController's 0.2s snap; this is a color transition, not an edge fade.
        static let colorTransitionDuration: TimeInterval = 0.2
        static let colorChangeThreshold: CGFloat = 2 / 255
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
    private var appliedColor: UIColor?
    private var allowsSampling = true
    private var isSceneDeactivating = false
    private var generation = 0
    private var pendingSample: DispatchWorkItem?
    private var isCapturing = false
    private var needsSample = false
    private var lastSampleTime: TimeInterval = 0
    private var colorRecheckTimer: Timer?

    var preferredStatusBarStyle: UIStatusBarStyle {
        return (appliedColor ?? backgroundColor).isLightColor(in: view.traitCollection) ? .darkContent : .lightContent
    }

    private var backgroundColor: UIColor {
        return sampledColor ?? fallbackColor
    }

    override init() {
        super.init()
        view.onWindowChanged = { [weak self] in
            self?.isSceneDeactivating = false
            self?.updateSamplingSchedule()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(sceneDidActivate(_:)),
            name: UIScene.didActivateNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(sceneWillDeactivate(_:)),
            name: UIScene.willDeactivateNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(powerStateDidChange),
            name: .NSProcessInfoPowerStateDidChange, object: nil
        )
    }

    deinit {
        pendingSample?.cancel()
        colorRecheckTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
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
        updateSamplingSchedule()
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
        return allowsSampling && !isSceneDeactivating && !view.isHidden
        && view.window?.windowScene?.activationState == .foregroundActive
    }

    /// In-page theme/SPA changes need not navigate, scroll or change the canvas.
    /// Recheck only the active visible page, avoiding duplicate captures after events.
    private func updateSamplingSchedule() {
        guard session != nil, canSample else {
            colorRecheckTimer?.invalidate()
            colorRecheckTimer = nil
            pendingSample?.cancel()
            pendingSample = nil
            needsSample = false
            return
        }
        let interval = ProcessInfo.processInfo.isLowPowerModeEnabled
        ? UX.lowPowerColorRecheckInterval : UX.colorRecheckInterval
        guard colorRecheckTimer?.timeInterval != interval else { return }
        colorRecheckTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.canSample else {
                self.updateSamplingSchedule()
                return
            }
            guard !self.isCapturing,
                  CACurrentMediaTime() - self.lastSampleTime >= UX.sampleInterval else { return }
            self.requestSample()
        }
        timer.tolerance = interval * 0.2
        colorRecheckTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        requestSample()
    }

    @objc private func sceneDidActivate(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === view.window?.windowScene else { return }
        isSceneDeactivating = false
        updateSamplingSchedule()
    }

    @objc private func sceneWillDeactivate(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === view.window?.windowScene else { return }
        isSceneDeactivating = true
        generation += 1
        updateSamplingSchedule()
    }

    @objc private func powerStateDidChange() {
        // ProcessInfo can post this notification off the main thread.
        DispatchQueue.main.async { [weak self] in
            self?.updateSamplingSchedule()
        }
    }

    private func capturePageTop() {
        pendingSample = nil
        guard canSample, let session, let engineView = session.engineView,
              engineView.window != nil,
              engineView.bounds.width > 1, engineView.bounds.height > 1 else { return }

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

            // Keep the last valid color on capture failure, avoiding a canvas-colored flash.
            if let image {
                self.sampledColor = Self.pageTopColor(in: image, over: self.fallbackColor)
                self.applyColor(animated: true)
            }
            if self.needsSample {
                self.requestSample()
            }
        }
    }

    private func applyColor(animated: Bool = false) {
        let color = backgroundColor
        if let appliedColor, Self.colorsMatch(appliedColor, color) { return }
        let animates = animated && appliedColor != nil && !view.isHidden && view.window != nil
        && !UIAccessibility.isReduceMotionEnabled
        appliedColor = color
        let changes = {
            self.view.backgroundColor = color
            // Change text contrast in the same animation as its actual opaque background.
            self.onColorChanged?()
        }
        if animates {
            UIView.animate(
                withDuration: UX.colorTransitionDuration, delay: 0,
                options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut],
                animations: changes
            )
        } else {
            view.layer.removeAllAnimations()
            changes()
        }
    }

    private static func colorsMatch(_ lhs: UIColor, _ rhs: UIColor) -> Bool {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        var otherRed: CGFloat = 0, otherGreen: CGFloat = 0, otherBlue: CGFloat = 0, otherAlpha: CGFloat = 0
        guard lhs.getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              rhs.getRed(&otherRed, green: &otherGreen, blue: &otherBlue, alpha: &otherAlpha) else {
            return lhs.isEqual(rhs)
        }
        return max(abs(red - otherRed), abs(green - otherGreen), abs(blue - otherBlue)) <= UX.colorChangeThreshold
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

final class PageStatusBarView: UIView {
    var onWindowChanged: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        isOpaque = true
        backgroundColor = .systemBackground
        // Match modern chrome's lack of extra outlines/shadows (BottomToolbar,
        // PageZoomActionBar). Capsule radii/highlights belong to floating controls;
        // this full-width extension must meet the page without a visible seam.
        layer.cornerCurve = .continuous
        layer.cornerRadius = 0
        layer.borderWidth = 0
        layer.shadowOpacity = 0
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChanged?()
    }
}
