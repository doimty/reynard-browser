//
//  ContentView.swift
//  Reynard
//
//  Created by Minh Ton on 10/6/26.
//

import GeckoView
import UIKit

final class ContentView: UIView {
    struct ThumbnailGeometry {
        let fullFrame: CGRect
        let cropRect: CGRect
    }
    
    struct ThumbnailCaptureGeometry {
        let size: CGSize
        let visibleRect: CGRect
    }
    
    private enum UX {
        static let phoneSearchFocusedBottomInset: CGFloat = 94
        static let focusedInputBottomClearance: CGFloat = 12
        static let focusedInputOffsetThreshold: CGFloat = 0.5
        // Focused element this close to the page bottom is treated as part
        // of a bottom-anchored composer (text area + button row).
        static let focusedInputComposerProximity: CGFloat = 120
    }
    
    struct State: Equatable {
        let webVisibility: WebContentView.VisibilityState
        let overlayPresentation: OverlayContentView.PresentationState
        
        static let browsing = State(
            webVisibility: .visible,
            overlayPresentation: .hidden
        )
    }
    
    struct LayoutState: Equatable {
        enum Mode: Equatable {
            case standard
            case searchFocused
            case fullscreen
        }
        
        let mode: Mode
    }
    
    private(set) var state: State = .browsing {
        didSet {
            onAppearanceChanged?()
        }
    }
    private var layoutState = LayoutState(mode: .standard)
    private var session: GeckoSession?
    private var dynamicToolbarMaxHeight: CGFloat = 0
    private var dynamicToolbarMinHeight: CGFloat = 0
    private var contentBottomOffset: CGFloat = 0
    private var toolbarTopOffset: CGFloat = 0
    private var contentTopInset: CGFloat = 0
    private var scrollTopInset: CGFloat = 0
    private var contentBottomInset: CGFloat = 0
    private var webContentBottomOffset: CGFloat = 0
    private var focusedInputOffset: CGFloat = 0
    private var focusedInputElementOffset: CGFloat = 0
    // Full keyboard overlap: how far the page bottom must move up to sit
    // above the keyboard. Applied as transform translation only (see
    // updateFocusedInputRelocation), never as an engine resize.
    private var keyboardViewportInset: CGFloat = 0
    private var keyboardOffsetTracksViewport = false
    private var focusedInputKeyboardFrame: CGRect?
    private var focusedInputKeyboardBottomInset: CGFloat = 0
    private var isUpdatingKeyboardViewport = false
    private var transitionTransform: CGAffineTransform = .identity
    private var keyboardLayoutTask: Task<Void, Never>?
    
    private var canGoBack = false
    private var canGoForward = false
    private var backPreviewImage: UIImage?
    private var forwardPreviewImage: UIImage?
    private var backRequiresToolbar = false
    private var forwardRequiresToolbar = false
    private var isNavigationGestureEnabled = false
    private var returnsToOpenerOnBack = false
    private var returnsToOpenerWhenSwipeEnds = false
    private var compositionPausedSession: GeckoSession?
    private var webContentSize: CGSize?
    
    private let transitionClipView = TransitionClipView()
    private let webContentView = WebContentView()
    private let overlayContentView = OverlayContentView()
    private lazy var navigationGestureController = NavigationGestureController(
        gestureRecognizerView: self,
        liveSwipeView: webContentView
    )
    
    var onBack: (() -> Void)?
    var onForward: (() -> Void)?
    var onNavigationGestureBegan: (() -> Void)?
    var onNavigationGestureWillEnd: ((_ cancelled: Bool, _ destinationRequiresToolbar: Bool) -> Void)?
    var onNavigationGestureEnded: (() -> Void)?
    var onScrollMetricsChange: ((WebContentView.ScrollMetrics) -> Void)?
    var onScrollEnd: (() -> Void)?
    var shouldScrollToTop: (() -> Bool)?
    var onAppearanceChanged: (() -> Void)?
    
    private var topConstraint: NSLayoutConstraint?
    private var bottomConstraint: NSLayoutConstraint?
    private var webContentTopConstraint: NSLayoutConstraint?
    private var webContentBottomConstraint: NSLayoutConstraint?
    
    // MARK: - Lifecycle
    
    override init(frame: CGRect) {
        super.init(frame: frame)
        configureAppearance()
        configureHierarchy()
        configureConstraints()
        configureNavigationGestures()
        configureObservers()
        applyState()
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    deinit {
        keyboardLayoutTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }
    
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard !super.point(inside: point, with: event) else {
            return true
        }
        guard !webContentView.isHidden,
              webContentView.isUserInteractionEnabled else {
            return false
        }
        return webContentView.point(
            inside: webContentView.convert(point, from: self),
            with: event
        )
    }
    
    // MARK: - Configuration
    
    private func configureAppearance() {
        translatesAutoresizingMaskIntoConstraints = false
        transitionClipView.backgroundColor = .systemBackground
        transitionClipView.layer.cornerCurve = .continuous
    }
    
    private func configureHierarchy() {
        webContentView.translatesAutoresizingMaskIntoConstraints = false
        overlayContentView.translatesAutoresizingMaskIntoConstraints = false
        transitionClipView.frame = bounds
        transitionClipView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(transitionClipView)
        transitionClipView.addSubview(webContentView)
        transitionClipView.addSubview(overlayContentView)
    }
    
    private func configureConstraints() {
        let topConstraint = webContentView.topAnchor.constraint(equalTo: topAnchor)
        webContentTopConstraint = topConstraint
        NSLayoutConstraint.activate([
            topConstraint,
            webContentView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webContentView.trailingAnchor.constraint(equalTo: trailingAnchor),
            overlayContentView.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlayContentView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
    
    private func configureNavigationGestures() {
        navigationGestureController.delegate = self
        
        webContentView.onScrollMetricsChange = { [weak self] metrics in
            self?.onScrollMetricsChange?(metrics)
        }
        webContentView.onScrollEnd = { [weak self] in
            self?.onScrollEnd?()
        }
        webContentView.shouldScrollToTop = { [weak self] in
            return self?.shouldScrollToTop?() ?? true
        }
    }
    
    private func configureObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appearanceGestureSettingsDidChange),
            name: .appearanceGestureSettingsDidChange,
            object: nil
        )
    }
    
    // MARK: - Layout
    
    func applyLayout(
        _ layoutState: LayoutState,
        topAnchor: NSLayoutYAxisAnchor,
        bottomAnchor: NSLayoutYAxisAnchor
    ) {
        self.layoutState = layoutState
        webContentView.setFullscreen(layoutState.mode == .fullscreen)
        applyLayoutState(topAnchor: topAnchor, bottomAnchor: bottomAnchor)
    }
    
    func updateWebContentSize() -> Bool {
        let size = webContentView.bounds.size
        guard size.width > 1, size.height > 1 else {
            return false
        }
        defer { webContentSize = size }
        
        guard let previousSize = webContentSize else {
            return false
        }
        
        return previousSize != size
    }
    
    func setToolbarLimits(
        maxHeight: CGFloat,
        minHeight: CGFloat,
        contentTopInset: CGFloat,
        scrollTopInset: CGFloat,
        contentBottomInset: CGFloat,
        webContentBottomOffset: CGFloat,
        anchor: GeckoDynamicToolbarAnchor
    ) {
        defer { updateToolbarLayout(anchor: anchor) }
        
        dynamicToolbarMaxHeight = maxHeight
        dynamicToolbarMinHeight = minHeight
        self.scrollTopInset = scrollTopInset
        self.contentBottomInset = contentBottomInset
        guard abs(contentTopInset - self.contentTopInset) > 0.5
                || abs(webContentBottomOffset - self.webContentBottomOffset) > 0.5 else {
            return
        }
        self.contentTopInset = contentTopInset
        webContentTopConstraint?.constant = -contentTopInset
        self.webContentBottomOffset = webContentBottomOffset
        updateContentBottomInset()
        superview?.layoutIfNeeded()
        refreshKeyboardViewport()
    }
    
    func applyToolbarOffsets(
        top: CGFloat,
        bottom: CGFloat,
        scrollBottomInset: CGFloat,
        anchor: GeckoDynamicToolbarAnchor,
        refresh: Bool = false,
        isAnimating: Bool = false
    ) {
        let contentBottomOffset = -bottom
        let offsetsChanged = top != toolbarTopOffset
        || contentBottomOffset != self.contentBottomOffset
        || scrollBottomInset != contentBottomInset
        guard refresh || offsetsChanged else {
            return
        }
        let bottomInsetGrowth = scrollBottomInset - contentBottomInset
        let anchorsBottom = anchor == .bottom
        || bottomInsetGrowth > 0 && webContentView.reduceBottomBounce(by: bottomInsetGrowth)
        toolbarTopOffset = top
        self.contentBottomOffset = contentBottomOffset
        contentBottomInset = scrollBottomInset
        updateToolbarLayout(anchor: anchorsBottom ? .bottom : anchor, isAnimating: isAnimating)
        refreshKeyboardViewport()
    }
    
    func configureLayout(
        topAnchor: NSLayoutYAxisAnchor,
        bottomAnchor: NSLayoutYAxisAnchor
    ) {
        let bottomConstraint = webContentView.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottomConstraint.isActive = true
        webContentBottomConstraint = bottomConstraint
        webContentView.extendPageBackground(from: topAnchor, to: bottomAnchor)
        webContentView.positionErrorView(from: topAnchor, to: bottomAnchor, viewport: self)
        webContentView.positionRefreshControl(below: self.topAnchor)
        overlayContentView.topAnchor.constraint(equalTo: topAnchor).isActive = true
        overlayContentView.bottomAnchor.constraint(equalTo: bottomAnchor).isActive = true
        overlayContentView.configureContentLayout(
            topAnchor: safeAreaLayoutGuide.topAnchor,
            bottomAnchor: self.bottomAnchor
        )
    }
    
    private func updateToolbarLayout(
        anchor: GeckoDynamicToolbarAnchor = .topWhenAtTop,
        isAnimating: Bool = false
    ) {
        webContentView.setHiddenTopBarHeight(toolbarTopOffset)
        session?.setDynamicToolbarMaxHeight(dynamicToolbarMaxHeight, minHeight: dynamicToolbarMinHeight)
        session?.setContentOffsets(
            top: -toolbarTopOffset,
            bottom: contentBottomOffset,
            topInset: contentTopInset,
            scrollTopInset: scrollTopInset,
            bottomInset: contentBottomInset,
            contentTranslationY: transform.ty,
            anchor: anchor,
            isAnimating: isAnimating
        )
    }
    
    private func applyLayoutState(
        topAnchor: NSLayoutYAxisAnchor,
        bottomAnchor: NSLayoutYAxisAnchor
    ) {
        let usesSameAnchors = topConstraint?.secondAnchor === topAnchor
        && bottomConstraint?.secondAnchor === bottomAnchor
        if !usesSameAnchors {
            let nextTopConstraint = self.topAnchor.constraint(equalTo: topAnchor)
            let nextBottomConstraint = self.bottomAnchor.constraint(equalTo: bottomAnchor)
            guard canActivateConstraints([nextTopConstraint, nextBottomConstraint]) else {
                return
            }

            topConstraint?.isActive = false
            bottomConstraint?.isActive = false

            NSLayoutConstraint.activate([nextTopConstraint, nextBottomConstraint])
            topConstraint = nextTopConstraint
            bottomConstraint = nextBottomConstraint
        }
        
        updateLayoutOffsets()
        transform = contentTransform
        updateToolbarLayout(anchor: .none)
        updatePullToRefreshAvailability()
    }
    
    private func canActivateConstraints(_ constraints: [NSLayoutConstraint]) -> Bool {
        constraints.allSatisfy { constraint in
            guard let firstView = owningView(for: constraint.firstItem),
                  let secondView = owningView(for: constraint.secondItem) else {
                return true
            }
            
            return firstView.hasCommonAncestor(with: secondView)
        }
    }
    
    private func owningView(for item: Any?) -> UIView? {
        if let view = item as? UIView {
            return view
        }
        
        if let layoutGuide = item as? UILayoutGuide {
            return layoutGuide.owningView
        }
        
        return nil
    }
    
    private func updateLayoutOffsets() {
        let constraintOffset = layoutState.mode == .standard ? 0 : focusedInputOffset
        topConstraint?.constant = layoutState.mode == .fullscreen ? 0 : -constraintOffset
        switch layoutState.mode {
        case .standard:
            bottomConstraint?.constant = 0
        case .searchFocused:
            bottomConstraint?.constant = -UX.phoneSearchFocusedBottomInset
        case .fullscreen:
            bottomConstraint?.constant = 0
        }
        updateContentBottomInset()
    }
    
    private func updateContentBottomInset() {
        let constraintOffset = layoutState.mode == .standard ? 0 : focusedInputOffset
        // The keyboard overlap is handled by transform translation, not by
        // shrinking this constraint: animating the engine view's height
        // makes Gecko resize/reflow on every keyboard animation frame,
        // which is what made the keyboard feel stiff.
        webContentBottomConstraint?.constant = webContentBottomOffset - constraintOffset
    }
    
    private var focusedInputTransform: CGAffineTransform {
        guard layoutState.mode == .standard else {
            return .identity
        }
        return CGAffineTransform(translationX: 0, y: -focusedInputOffset)
    }
    
    private var contentTransform: CGAffineTransform {
        return focusedInputTransform.concatenating(transitionTransform)
    }
    
    // MARK: - Focused Input Relocation

    private var viewportInsets: UIEdgeInsets {
        UIEdgeInsets(
            top: max(0, contentTopInset - toolbarTopOffset),
            left: 0,
            bottom: max(0, dynamicToolbarMaxHeight - contentTopInset + contentBottomOffset),
            right: 0
        )
    }

    private func refreshKeyboardViewport() {
        guard !isUpdatingKeyboardViewport, let focusedInputKeyboardFrame else { return }
        updateFocusedInputRelocation(
            above: focusedInputKeyboardFrame,
            bottomInset: focusedInputKeyboardBottomInset,
            animationDuration: 0,
            animationOptions: []
        )
    }
    
    func updateFocusedInputRelocation(
        above keyboardFrame: CGRect?,
        bottomInset: CGFloat = 0,
        animationDuration: TimeInterval,
        animationOptions: UIView.AnimationOptions
    ) {
        guard let keyboardFrame, let session, isDisplaying(session: session) else {
            resetFocusedInputRelocation(
                animationDuration: animationDuration,
                animationOptions: animationOptions
            )
            return
        }

        focusedInputKeyboardFrame = keyboardFrame
        focusedInputKeyboardBottomInset = bottomInset
        isUpdatingKeyboardViewport = true
        defer { isUpdatingKeyboardViewport = false }
        superview?.layoutIfNeeded()
        if layoutState.mode == .standard, let engineView = session.engineView {
            let engineFrame = engineView.convert(engineView.bounds, to: self)
            let keyboardTop = keyboardFrame.minY - bottomInset - frame.minY - focusedInputOffset
            // How far the page bottom must move up to clear the keyboard.
            // This used to shrink the Gecko viewport (bottom constraint),
            // animated with the keyboard: the engine view's height then
            // changed on every animation frame and Gecko reflowed/repainted
            // per frame, so the page could not track the keyboard smoothly
            // (stiff). Native app UI does not have this problem because
            // UIKit layout is same-frame; a web page is laid out by Gecko
            // asynchronously. Before 0.25.0.8 the page was only translated
            // by transform, which Core Animation composites without any
            // Gecko resize, and it tracked the keyboard. Keep that: store
            // the overlap and let the metrics pass fold it into the
            // transform offset for bottom-anchored composers.
            let nextInset = calculateKeyboardViewportInset(
                engineBottom: engineFrame.maxY,
                toolbarBottomInset: viewportInsets.bottom,
                keyboardTop: keyboardTop
            )
            let insetChanged = abs(nextInset - keyboardViewportInset) > UX.focusedInputOffsetThreshold
            keyboardViewportInset = nextInset
            if insetChanged {
                applyFocusedInputOffset()
                animateLayout(duration: animationDuration, options: animationOptions)
            }
            guard insetChanged || keyboardLayoutTask == nil else { return }
        }
        
        // Metrics arrive asynchronously; animate over whatever is left of
        // the keyboard animation so the offset lands when the keyboard
        // does instead of starting a second full-length animation late.
        let animationStart = CACurrentMediaTime()
        let remainingDuration = {
            max(0, animationDuration - (CACurrentMediaTime() - animationStart))
        }
        keyboardLayoutTask?.cancel()
        keyboardLayoutTask = Task { @MainActor [weak self] in
            let metrics = await session.focusedInputMetrics()
            guard !Task.isCancelled, let self else { return }
            keyboardLayoutTask = nil
            guard session === self.session, isDisplaying(session: session) else { return }
            guard let metrics, let engineView = session.engineView else {
                focusedInputElementOffset = 0
                keyboardOffsetTracksViewport = false
                applyFocusedInputOffset()
                animateLayout(duration: remainingDuration(), options: animationOptions)
                return
            }

            superview?.layoutIfNeeded()
            let engineFrame = engineView.convert(engineView.bounds, to: self)
            let viewportFrame = engineFrame.inset(by: viewportInsets)
            let focusedInputBottom = viewportFrame.minY + viewportFrame.height * metrics.bottomRatio
            focusedInputElementOffset = calculateFocusedInputOffset(
                focusedInputBottom: focusedInputBottom,
                webContentBottom: viewportFrame.maxY,
                caretTop: metrics.caretTop.map { engineFrame.minY + $0 },
                keyboardTop: keyboardFrame.minY - bottomInset - frame.minY - focusedInputOffset
            )
            // DOM metrics measure only the focused element. A fixed
            // composer's button row sits below the text area, so when the
            // element is near the page bottom, translate by the full
            // keyboard overlap instead: the whole page bottom (composer
            // included) lands above the keyboard, with no engine resize.
            // This is what the viewport shrink achieved, minus the
            // per-frame Gecko reflow.
            keyboardOffsetTracksViewport =
                viewportFrame.maxY - focusedInputBottom <= UX.focusedInputComposerProximity
            let previousOffset = focusedInputOffset
            applyFocusedInputOffset()
            guard abs(focusedInputOffset - previousOffset) > UX.focusedInputOffsetThreshold else {
                return
            }
            animateLayout(duration: remainingDuration(), options: animationOptions)
        }
    }

    private func calculateKeyboardViewportInset(
        engineBottom: CGFloat,
        toolbarBottomInset: CGFloat,
        keyboardTop: CGFloat
    ) -> CGFloat {
        // The engine is no longer shrunk, so its bottom is already the
        // untranslated page bottom; do not add the inset back.
        let unobscuredBottom = engineBottom - toolbarBottomInset
        return max(0, unobscuredBottom - keyboardTop + UX.focusedInputBottomClearance)
    }
    
    private func calculateFocusedInputOffset(
        focusedInputBottom: CGFloat,
        webContentBottom: CGFloat,
        caretTop: CGFloat?,
        keyboardTop: CGFloat
    ) -> CGFloat {
        let maximumViewOffset = max(0, webContentBottom - keyboardTop)
        let visibleBottom = max(0, keyboardTop - UX.focusedInputBottomClearance)
        let elementOffset = max(0, focusedInputBottom - visibleBottom)
        let caretLimit = caretTop.map { max(0, $0 - UX.focusedInputBottomClearance) }
        return min(elementOffset, maximumViewOffset, caretLimit ?? maximumViewOffset)
    }
    
    private func applyFocusedInputOffset() {
        focusedInputOffset = max(
            focusedInputElementOffset,
            keyboardOffsetTracksViewport ? keyboardViewportInset : 0
        )
        updateLayoutOffsets()
    }

    func resetFocusedInputRelocation(
        animationDuration: TimeInterval = 0,
        animationOptions: UIView.AnimationOptions = []
    ) {
        keyboardLayoutTask?.cancel()
        keyboardLayoutTask = nil
        focusedInputKeyboardFrame = nil
        focusedInputKeyboardBottomInset = 0
        guard focusedInputOffset != 0 || keyboardViewportInset != 0 else { return }

        focusedInputOffset = 0
        focusedInputElementOffset = 0
        keyboardViewportInset = 0
        keyboardOffsetTracksViewport = false
        updateLayoutOffsets()
        animateLayout(duration: animationDuration, options: animationOptions)
    }
    
    private func animateLayout(duration: TimeInterval, options: UIView.AnimationOptions) {
        guard duration > 0 else {
            transform = contentTransform
            updateToolbarLayout(anchor: .none)
            superview?.layoutIfNeeded()
            return
        }
        
        UIView.animate(
            withDuration: duration,
            delay: 0,
            options: [options, .beginFromCurrentState, .allowUserInteraction]
        ) {
            self.transform = self.contentTransform
            // Gecko also uses this translation to undo safe-area movement for fixed layers.
            self.updateToolbarLayout(anchor: .none)
            self.superview?.layoutIfNeeded()
        }
    }
    
    // MARK: - State
    
    func setState(_ state: State) {
        guard self.state != state else {
            return
        }
        
        self.state = state
        applyState()
    }
    
    func setWebVisibility(_ visibility: WebContentView.VisibilityState) {
        setState(State(
            webVisibility: visibility,
            overlayPresentation: state.overlayPresentation
        ))
    }
    
    func setOverlayPresentation(
        _ presentation: OverlayContentView.PresentationState,
        animated: Bool,
        completion: (() -> Void)? = nil
    ) {
        self.state = State(
            webVisibility: state.webVisibility,
            overlayPresentation: presentation
        )
        webContentView.setVisibility(state.webVisibility)
        overlayContentView.setPresentation(presentation, animated: animated, completion: completion)
        updatePullToRefreshAvailability()
    }
    
    private func applyState() {
        webContentView.setVisibility(state.webVisibility)
        overlayContentView.setPresentation(state.overlayPresentation, animated: false)
        updatePullToRefreshAvailability()
    }
    
    // MARK: - Session
    
    func setTab(_ tab: Tab?, pageBackgroundColor: UIColor? = nil) {
        navigationGestureController.reset()
        self.session = tab?.session
        resetFocusedInputRelocation()
        webContentView.setTab(tab, pageBackgroundColor: pageBackgroundColor)
        onAppearanceChanged?()
        updateToolbarLayout()
        updatePullToRefreshAvailability()
    }
    
    func setPageBackgroundColor(_ color: UIColor) {
        webContentView.setPageBackgroundColor(color)
        onAppearanceChanged?()
    }
    
    func updateRestorationThumbnail(for tab: Tab) {
        webContentView.updateRestorationThumbnail(for: tab, animated: true)
    }
    
    func isDisplaying(session: GeckoSession) -> Bool {
        webContentView.isDisplaying(session: session)
    }
    
    func restoreInteraction(for session: GeckoSession) {
        webContentView.restoreInteraction(for: session)
    }
    
    // MARK: - Error Pages
    
    var onErrorAction: ((WebContentErrorView.Action) -> Void)? {
        get { return webContentView.onErrorAction }
        set { webContentView.onErrorAction = newValue }
    }
    
    func updateLoadError(for tab: Tab?) {
        webContentView.updateLoadError(for: tab)
        updatePullToRefreshAvailability()
    }
    
    // MARK: - Interaction
    
    var keyCommandDelegate: GeckoViewKeyCommandDelegate? {
        get { return webContentView.keyCommandDelegate }
        set { webContentView.keyCommandDelegate = newValue }
    }
    
    func addWebViewInteraction(_ interaction: UIInteraction) {
        webContentView.addWebViewInteraction(interaction)
    }
    
    func addWebViewGestureRecognizer(_ recognizer: UIGestureRecognizer) {
        webContentView.addWebViewGestureRecognizer(recognizer)
    }
    
    var isTouchingPage: Bool {
        return webContentView.isTouchingPage
    }
    
    var touchHandling: GeckoInputHandling? {
        return webContentView.touchHandling
    }
    
    var isTouchHeldByPage: Bool {
        return webContentView.isTouchHeldByPage
    }
    
    var isPageFirstResponder: Bool {
        return session?.engineView?.isFirstResponder == true
    }
    
    func resignPageFirstResponder() {
        _ = session?.engineView?.resignFirstResponder()
    }
    
    // MARK: - History Navigation
    
    func setHistoryNavigation(
        canGoBack: Bool,
        canGoForward: Bool,
        returnsToOpenerOnBack: Bool,
        backPreviewImage: UIImage?,
        forwardPreviewImage: UIImage?,
        backRequiresToolbar: Bool,
        forwardRequiresToolbar: Bool,
        isNavigationGestureEnabled: Bool
    ) {
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.returnsToOpenerOnBack = returnsToOpenerOnBack
        self.backPreviewImage = backPreviewImage
        self.forwardPreviewImage = forwardPreviewImage
        self.backRequiresToolbar = backRequiresToolbar
        self.forwardRequiresToolbar = forwardRequiresToolbar
        self.isNavigationGestureEnabled = isNavigationGestureEnabled
    }
    
    private func navigate(in direction: NavigationGestureController.Direction) {
        switch direction {
        case .back:
            onBack?()
        case .forward:
            onForward?()
        }
    }
    
    private func updatePullToRefreshAvailability() {
        let isEnabled = session != nil &&
        state == .browsing &&
        webContentView.visibility == .visible &&
        layoutState.mode != .fullscreen &&
        Prefs.AppearanceSettings.pullToRefreshEnabled &&
        !navigationGestureController.isActive
        webContentView.setPullToRefreshEnabled(isEnabled)
    }
    
    @objc private func appearanceGestureSettingsDidChange() {
        updatePullToRefreshAvailability()
    }
    
    func finishHistoryLoad() {
        navigationGestureController.navigationDidRender()
    }
    
    func noteHistoryLocationChange(isLoading: Bool) {
        guard !isLoading else {
            return
        }
        
        DispatchQueue.main.async { [weak self] in
            self?.navigationGestureController.navigationDidRender()
        }
    }
    
    private var canBeginNavigationGesture: Bool {
        guard !navigationGestureController.isActive else {
            return false
        }
        
        return isNavigationGestureEnabled &&
        state == .browsing &&
        webContentView.visibility == .visible
    }
    
    // MARK: - Presentation
    
    func setTransitionTransform(_ transform: CGAffineTransform) {
        transitionTransform = transform
        self.transform = contentTransform
    }
    
    func setTransitionHidden(_ hidden: Bool) {
        isHidden = hidden
    }
    
    func setTransitionClip(_ clipRect: CGRect?, cornerRadius: CGFloat) {
        let isClipping = clipRect != nil
        let frame = clipRect ?? bounds
        transitionClipView.layer.cornerRadius = isClipping ? cornerRadius : 0
        guard transitionClipView.frame != frame || transitionClipView.clipsToBounds != isClipping else {
            return
        }

        transitionClipView.frame = frame
        transitionClipView.clipsToBounds = isClipping
        transitionClipView.setNeedsLayout()
        transitionClipView.layoutIfNeeded()
    }

    func setTransitionInteractionEnabled(_ enabled: Bool) {
        guard isUserInteractionEnabled != enabled else {
            return
        }

        if !enabled {
            endEditing(true)
        }

        isUserInteractionEnabled = enabled
    }

    func frame(in view: UIView) -> CGRect {
        convert(bounds, to: view)
    }
    
    // MARK: - Thumbnail
    
    func thumbnailGeometry(in view: UIView) -> ThumbnailGeometry? {
        let fullFrame = webContentView.thumbnailFrame(in: view)
        let visibleFrame = fullFrame.intersection(frame(in: view))
        guard fullFrame.width > 1,
              fullFrame.height > 1,
              visibleFrame.width > 1,
              visibleFrame.height > 1 else {
            return nil
        }
        
        return ThumbnailGeometry(
            fullFrame: fullFrame,
            cropRect: CGRect(
                x: (visibleFrame.minX - fullFrame.minX) / fullFrame.width,
                y: (visibleFrame.minY - fullFrame.minY) / fullFrame.height,
                width: visibleFrame.width / fullFrame.width,
                height: visibleFrame.height / fullFrame.height
            )
        )
    }
    
    var thumbnailCaptureGeometry: ThumbnailCaptureGeometry? {
        guard let geometry = thumbnailGeometry(in: self) else {
            return nil
        }
        
        let size = geometry.fullFrame.size
        return ThumbnailCaptureGeometry(
            size: size,
            visibleRect: CGRect(
                x: geometry.cropRect.minX * size.width,
                y: geometry.cropRect.minY * size.height,
                width: geometry.cropRect.width * size.width,
                height: geometry.cropRect.height * size.height
            )
        )
    }
    
    func makeWebThumbnail(completion: @escaping (UIImage?) -> Void) {
        webContentView.makeThumbnail(completion: completion)
    }
    
    // MARK: - Overlay Hosting
    
    func setOverlayController(
        _ viewController: UIViewController,
        for page: OverlayContentView.Page,
        in parentViewController: UIViewController
    ) {
        overlayContentView.setController(viewController, for: page, in: parentViewController)
    }
    
    func setOverlayControllerDisappeared(for page: OverlayContentView.Page) {
        overlayContentView.setAppearance(false, for: page)
    }
    
    func layoutOverlayIfNeeded() {
        overlayContentView.layoutIfNeeded()
    }
    
    func removeOverlayController(for page: OverlayContentView.Page) {
        overlayContentView.removeController(for: page)
    }
}

// MARK: - NavigationGestureControllerDelegate

extension ContentView: NavigationGestureControllerDelegate {
    func navigationGestureController(
        _ controller: NavigationGestureController,
        canSwipeIn direction: NavigationGestureController.Direction
    ) -> Bool {
        guard canBeginNavigationGesture else {
            return false
        }
        
        return direction == .back ? canGoBack : canGoForward
    }
    
    func navigationGestureController(
        _ controller: NavigationGestureController,
        snapshotFor direction: NavigationGestureController.Direction
    ) -> UIImage? {
        return direction == .back ? backPreviewImage : forwardPreviewImage
    }
    
    func navigationGestureControllerDidBeginNavigationGesture(_ controller: NavigationGestureController) {
        onNavigationGestureBegan?()
        updatePullToRefreshAvailability()
    }
    
    func navigationGestureController(
        _ controller: NavigationGestureController,
        willEndNavigationGestureIn direction: NavigationGestureController.Direction,
        cancelled: Bool
    ) {
        let destinationRequiresToolbar = direction == .back ? backRequiresToolbar : forwardRequiresToolbar
        onNavigationGestureWillEnd?(cancelled, !cancelled && destinationRequiresToolbar)
    }
    
    func navigationGestureController(
        _ controller: NavigationGestureController,
        willEndNavigationGestureNavigatingIn direction: NavigationGestureController.Direction
    ) {
        compositionPausedSession = session
        session?.pauseComposition()
        
        returnsToOpenerWhenSwipeEnds = direction == .back && returnsToOpenerOnBack
        guard !returnsToOpenerWhenSwipeEnds else {
            return
        }
        
        navigate(in: direction)
    }
    
    func navigationGestureController(
        _ controller: NavigationGestureController,
        didEndNavigationGestureNavigatingIn direction: NavigationGestureController.Direction
    ) {
        resumeComposition()
        guard returnsToOpenerWhenSwipeEnds else {
            return
        }
        
        returnsToOpenerWhenSwipeEnds = false
        onBack?()
    }
    
    func navigationGestureControllerDidRemoveSnapshot(_ controller: NavigationGestureController) {
        resumeComposition()
        updatePullToRefreshAvailability()
        onNavigationGestureEnded?()
    }
    
    private func resumeComposition() {
        guard let session = compositionPausedSession else {
            return
        }
        
        compositionPausedSession = nil
        session.resumeComposition { [weak self] in
            self?.navigationGestureController.didRepaintAfterNavigation()
        }
    }
}

private final class TransitionClipView: UIView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        return true
    }
}
