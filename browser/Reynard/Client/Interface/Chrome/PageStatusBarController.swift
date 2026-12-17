//
//  PageStatusBarController.swift
//  Reynard
//

import GeckoView
import UIKit
import os.log

/// A color extension of the page; the Gecko viewport stays inside the safe area.
final class PageStatusBarController: NSObject {
    private enum UX {
        static let snapshotPixelWidth: CGFloat = 160
    }

    let view = PageStatusBarView()
    var onColorChanged: ((UIColor?) -> Void)?

    private weak var session: GeckoSession?
    private var colors = PageStatusBarColorState<UIColor>(fallbackColor: .systemBackground)
    private var appliedColor: UIColor?
    private var acceptsSnapshots = true
    private var isSceneDeactivating = false
    private var sampling = PageStatusBarSamplingState()
    private var pendingSample: DispatchWorkItem?
    private var scheduledRequestID = 0
    private var colorRecheckTimer: Timer?
    private var completedCaptures = 0
    private static let performanceLog = OSLog(subsystem: "com.reynard.browser", category: "PageStatusBar")

    var pageTopColor: UIColor? { view.isHidden ? nil : backgroundColor }

    var preferredStatusBarStyle: UIStatusBarStyle {
        return (appliedColor ?? backgroundColor).isLightColor(in: view.traitCollection) ? .darkContent : .lightContent
    }

    private var backgroundColor: UIColor {
        return colors.color
    }

    override init() {
        super.init()
        view.onWindowChanged = { [weak self] in
            self?.isSceneDeactivating = false
            self?.invalidateSample()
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

    func update(
        session: GeckoSession?, backgroundColor: UIColor,
        acceptsSnapshots: Bool = true, invalidateSample: Bool = false
    ) {
        let changesSession = self.session !== session
        let changesPaintReadiness = self.acceptsSnapshots != acceptsSnapshots
        self.acceptsSnapshots = acceptsSnapshots
        colors.update(page: session, fallbackColor: Self.opaqueColor(backgroundColor, in: view.traitCollection))
        let wasHidden = view.isHidden
        view.isHidden = session == nil
        self.session = session
        if changesSession || changesPaintReadiness || invalidateSample {
            self.invalidateSample()
        } else {
            applyColor()
        }
        if changesSession || wasHidden != view.isHidden {
            onColorChanged?(view.isHidden ? nil : colors.color)
        }
        updateSamplingSchedule()
    }

    /// Invalidate even for a reload of the same URL; old snapshot callbacks must be ignored.
    func invalidateSample() {
        sampling.invalidate()
        cancelPendingSample()
        // Invalidating callbacks must not insert the system/canvas color between paints.
        // Session changes restore that session's last valid edge in update().
        applyColor()
        requestSample(immediately: true)
    }

    /// Coalesce scroll updates and allow at most one compositor snapshot in flight.
    func requestSample(immediately: Bool = false) {
        guard session != nil, canSample else { return }
        sampling.request(immediately: immediately)
        if immediately { cancelPendingSample() }
        scheduleRequestedSample()
    }

    private func scheduleRequestedSample() {
        guard canSample, pendingSample == nil,
              let delay = sampling.delay(
                now: CACurrentMediaTime(), lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled
              ) else { return }
        scheduledRequestID += 1
        let requestID = scheduledRequestID
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.scheduledRequestID == requestID else { return }
            self.capturePageTop()
        }
        pendingSample = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private var canSample: Bool {
        return !isSceneDeactivating && !view.isHidden
        && view.window?.windowScene?.activationState == .foregroundActive
    }

    /// In-page theme/SPA changes need not navigate, scroll or change the canvas.
    /// Recheck only the active visible page, avoiding duplicate captures after events.
    private func updateSamplingSchedule() {
        guard session != nil, canSample else {
            colorRecheckTimer?.invalidate()
            colorRecheckTimer = nil
            cancelPendingSample()
            sampling.cancelRequest()
            return
        }
        let interval = sampling.recheckInterval(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        guard colorRecheckTimer?.timeInterval != interval else { return }
        colorRecheckTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.canSample else {
                self.updateSamplingSchedule()
                return
            }
            guard !self.sampling.isCapturing else { return }
            self.requestSample()
        }
        timer.tolerance = Self.timerTolerance(interval)
        colorRecheckTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func timerTolerance(_ interval: TimeInterval) -> TimeInterval {
        return min(0.02, interval * 0.05)
    }

    private func cancelPendingSample() {
        scheduledRequestID += 1
        pendingSample?.cancel()
        pendingSample = nil
    }

    @objc private func sceneDidActivate(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === view.window?.windowScene else { return }
        isSceneDeactivating = false
        invalidateSample()
        updateSamplingSchedule()
    }

    @objc private func sceneWillDeactivate(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === view.window?.windowScene else { return }
        isSceneDeactivating = true
        sampling.invalidate()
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

        guard let capture = sampling.beginCapture(now: CACurrentMediaTime()) else { return }
        let capturesPaintedDocument = acceptsSnapshots
        let capturedSize = engineView.bounds.size
        let scale = min(1, UX.snapshotPixelWidth / (capturedSize.width * engineView.contentScaleFactor))
        session.snapshot(scale: scale) { [weak self, weak session] image in
            guard let self else { return }
            let isCurrent = self.sampling.finishCapture(capture, now: CACurrentMediaTime())
            self.completedCaptures += 1
            let analysisStart = CACurrentMediaTime()
            guard isCurrent, capturesPaintedDocument, self.acceptsSnapshots,
                  self.session === session,
                  session?.engineView?.bounds.size == capturedSize,
                  self.canSample else {
                self.updateSamplingSchedule()
                self.scheduleRequestedSample()
                return
            }

            // Keep the last valid color on capture failure, avoiding a canvas-colored flash.
            if let image {
                self.colors.accept(Self.pageTopColor(in: image))
                self.applyColor()
            }
            if self.completedCaptures % 32 == 0 {
                os_log(
                    "160px capture median=%.2fms, color analysis=%.2fms, recheck=%.0fms",
                    log: Self.performanceLog, type: .info,
                    self.sampling.medianCaptureCost * 1_000,
                    (CACurrentMediaTime() - analysisStart) * 1_000,
                    self.sampling.recheckInterval(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled) * 1_000
                )
            }
            self.updateSamplingSchedule()
            self.scheduleRequestedSample()
        }
    }

    private func applyColor() {
        let color = backgroundColor
        if let appliedColor, Self.colorsMatch(appliedColor, color) { return }
        appliedColor = color
        view.layer.removeAllAnimations()
        UIView.performWithoutAnimation {
            self.view.backgroundColor = color
            // Update the exposed overscroll backing and text in this same transaction.
            self.onColorChanged?(self.view.isHidden ? nil : color)
        }
    }

    private static func colorsMatch(_ lhs: UIColor, _ rhs: UIColor) -> Bool {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        var otherRed: CGFloat = 0, otherGreen: CGFloat = 0, otherBlue: CGFloat = 0, otherAlpha: CGFloat = 0
        guard lhs.getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              rhs.getRed(&otherRed, green: &otherGreen, blue: &otherBlue, alpha: &otherAlpha) else {
            return lhs.isEqual(rhs)
        }
        return max(abs(red - otherRed), abs(green - otherGreen), abs(blue - otherBlue)) < 0.5 / 255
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

    private static func pageTopColor(in image: UIImage) -> UIColor? {
        guard image.size.width > 0, image.size.height > 0,
              let source = image.cgImage else { return nil }
        let width = source.width
        let size = CGSize(width: CGFloat(width), height: 1)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        format.opaque = false
        let strip = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.interpolationQuality = .none
            context.cgContext.setShouldAntialias(false)
            // Honor Gecko's down-mirrored orientation at the snapshot's pixel scale.
            // Keep the first pixel row; do not squeeze six points of header into it.
            image.draw(in: CGRect(
                x: 0, y: 0, width: size.width,
                height: image.size.height * size.width / image.size.width
            ))
        }
        guard let cgImage = strip.cgImage else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: 1,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cgImage, in: CGRect(origin: .zero, size: size))
            return true
        }
        guard rendered, let color = PageStatusBarColorSampler.color(inRGBA: pixels) else { return nil }
        return UIColor(
            red: CGFloat(color.red) / 255,
            green: CGFloat(color.green) / 255,
            blue: CGFloat(color.blue) / 255,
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
        clipsToBounds = true
        backgroundColor = .systemBackground
        // Match modern chrome's lack of extra outlines/shadows (BottomToolbar,
        // PageZoomActionBar). Capsule radii/highlights belong to floating controls;
        // this full-width extension must meet the page without a visible seam.
        layer.cornerCurve = .continuous
        layer.cornerRadius = 0
        layer.borderWidth = 0
        layer.shadowOpacity = 0
        layer.allowsEdgeAntialiasing = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChanged?()
    }
}
