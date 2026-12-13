import AppKit
import CoreGraphics
@preconcurrency import ScreenCaptureKit

/// One selectable on-screen window, in AppKit's global bottom-left screen
/// coordinate space so overlays can hit-test and draw it directly.
struct ScreenWindowSelectionCandidate: Equatable {
    let windowID: CGWindowID
    let frameInScreen: CGRect
    let applicationName: String
    let title: String
    /// The display showing most of the window; multi-window selections are
    /// limited to one display because they are captured as one display image.
    var displayID: CGDirectDisplayID = 0

    var label: String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, trimmedTitle != applicationName else {
            return applicationName
        }
        return "\(applicationName) — \(trimmedTitle)"
    }
}

enum ScreenWindowSelectionError: LocalizedError, Equatable {
    case alreadyPresented
    case cancelled
    case noSelectableWindows
    case windowUnavailable
    case displayUnavailable

    var errorDescription: String? {
        switch self {
        case .alreadyPresented:
            return "已有一个窗口选择器正在等待操作"
        case .cancelled:
            return "已取消选择窗口"
        case .noSelectableWindows:
            return "当前没有可录制的窗口"
        case .windowUnavailable:
            return "所选窗口已关闭或不可录制"
        case .displayUnavailable:
            return "找不到所选窗口所在的显示器"
        }
    }
}

/// Pure geometry helpers, kept free of AppKit state so they can be tested.
enum ScreenWindowSelectionGeometry {
    /// Converts a ScreenCaptureKit / Quartz global rectangle (top-left origin
    /// at the primary display) into AppKit's global bottom-left coordinates.
    static func appKitRect(
        fromQuartzRect rect: CGRect,
        primaryScreenHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Returns the front-most candidate containing `point`. `candidates` must
    /// be ordered front to back.
    static func frontmostCandidate(
        at point: CGPoint,
        in candidates: [ScreenWindowSelectionCandidate]
    ) -> ScreenWindowSelectionCandidate? {
        candidates.first { $0.frameInScreen.contains(point) }
    }

    /// Applies one click in multi-window mode: toggles the clicked window,
    /// or starts a new selection when it is on a different display.
    static func toggledSelection(
        _ selection: [ScreenWindowSelectionCandidate],
        clicking candidate: ScreenWindowSelectionCandidate
    ) -> [ScreenWindowSelectionCandidate] {
        if selection.contains(where: { $0.windowID == candidate.windowID }) {
            return selection.filter { $0.windowID != candidate.windowID }
        }
        if let first = selection.first, first.displayID != candidate.displayID {
            return [candidate]
        }
        return selection + [candidate]
    }

    /// The union of `windowFrames` clipped to `displayFrame`, expressed in
    /// display-local top-left points. All inputs use Quartz global coordinates.
    static func displayLocalUnion(
        of windowFrames: [CGRect],
        in displayFrame: CGRect
    ) -> CGRect? {
        let union = windowFrames.reduce(CGRect.null) { $0.union($1) }
            .intersection(displayFrame)
        guard !union.isNull, !union.isEmpty else { return nil }
        return union.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY)
    }

    /// Orders window IDs front to back using a Quartz on-screen window list,
    /// which is front to back by definition. Unknown IDs keep their relative
    /// order and go last.
    static func frontToBack(
        _ windowIDs: [CGWindowID],
        quartzOrder: [CGWindowID]
    ) -> [CGWindowID] {
        var rank = [CGWindowID: Int]()
        for (index, windowID) in quartzOrder.enumerated() where rank[windowID] == nil {
            rank[windowID] = index
        }
        return windowIDs.enumerated().sorted { lhs, rhs in
            let lhsRank = rank[lhs.element] ?? Int.max
            let rhsRank = rank[rhs.element] ?? Int.max
            return lhsRank == rhsRank ? lhs.offset < rhs.offset : lhsRank < rhsRank
        }.map(\.element)
    }
}

/// A multi-window selection resolved into one display capture.
struct ScreenMultipleWindowSelection {
    /// A display filter that includes only the chosen windows.
    let filter: SCContentFilter
    /// The chosen windows' union in display-local, top-left points.
    let cropRect: CGRect
}

/// Lets the user click windows to record or capture, without macOS' shared
/// content picker.
///
/// `SCContentSharingPicker` stops delivering selections to this process after
/// the app has used the picker once and then called `SCShareableContent` or
/// `SCScreenshotManager` (e.g. for an ordinary screenshot): replayd records
/// the choice but never forwards it, leaving the caller waiting forever.
/// Building the window list ourselves avoids that system path entirely.
@MainActor
final class ScreenWindowSelectionCoordinator: NSObject, NSWindowDelegate {
    static let shared = ScreenWindowSelectionCoordinator()

    fileprivate enum Mode {
        case single
        case multiple

        var actionHint: String {
            switch self {
            case .single:
                return "点击窗口任意位置开始录制"
            case .multiple:
                return "点击选择  ·  再次点击取消"
            }
        }

        var instruction: String {
            switch self {
            case .single:
                return "点击选择要录制的窗口  ·  Esc 或右键取消"
            case .multiple:
                return "点击选择窗口（可多选，限同一屏幕）  ·  回车完成  ·  Esc 或右键取消"
            }
        }
    }

    private static let minimumWindowLength: CGFloat = 40

    private var isSelecting = false
    private var mode = Mode.single
    private var continuation: CheckedContinuation<[CGWindowID], Error>?
    private var candidates = [ScreenWindowSelectionCandidate]()
    private var overlayWindows = [ScreenRegionSelectionWindow]()
    private var overlayViews = [ScreenWindowSelectionView]()
    private var hoveredCandidate: ScreenWindowSelectionCandidate?
    private var selectedCandidates = [ScreenWindowSelectionCandidate]()

    private override init() {
        super.init()
    }

    /// Presents a hover-to-highlight chooser on every display and returns a
    /// capture filter for the clicked window. Escape and right-click cancel
    /// with `ScreenWindowSelectionError.cancelled`.
    func selectWindowFilter() async throws -> SCContentFilter {
        let (content, windowIDs) = try await select(mode: .single)
        guard let windowID = windowIDs.first,
              let window = content.windows.first(where: { $0.windowID == windowID }) else {
            throw ScreenWindowSelectionError.windowUnavailable
        }
        // The overlay activated OnePaw; hand focus to the chosen app so the
        // user can keep working in the window being recorded.
        if let processID = window.owningApplication?.processID {
            NSRunningApplication(processIdentifier: processID)?.activate()
        }
        return SCContentFilter(desktopIndependentWindow: window)
    }

    /// Lets the user toggle several windows on one display, confirmed with
    /// Return. The result captures only those windows, cropped to their union.
    func selectMultipleWindows() async throws -> ScreenMultipleWindowSelection {
        let (content, windowIDs) = try await select(mode: .multiple)
        let selectedIDs = Set(windowIDs)
        let windows = content.windows.filter { selectedIDs.contains($0.windowID) }
        guard !windows.isEmpty else {
            throw ScreenWindowSelectionError.windowUnavailable
        }
        guard let display = Self.display(for: windows, in: content.displays),
              let cropRect = ScreenWindowSelectionGeometry.displayLocalUnion(
                  of: windows.map(\.frame),
                  in: display.frame
              ) else {
            throw ScreenWindowSelectionError.displayUnavailable
        }
        return ScreenMultipleWindowSelection(
            filter: SCContentFilter(display: display, including: windows),
            cropRect: cropRect
        )
    }

    private func select(
        mode: Mode
    ) async throws -> (SCShareableContent, [CGWindowID]) {
        guard !isSelecting else {
            throw ScreenWindowSelectionError.alreadyPresented
        }
        isSelecting = true
        defer { isSelecting = false }

        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(
            true,
            onScreenWindowsOnly: true
        )
        try Task.checkCancellation()

        let candidates = Self.candidates(for: Self.selectableWindows(in: content))
        guard !candidates.isEmpty else {
            throw ScreenWindowSelectionError.noSelectableWindows
        }

        let windowIDs = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                beginSelection(
                    mode: mode,
                    candidates: candidates,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(with: .failure(CancellationError()))
            }
        }
        return (content, windowIDs)
    }

    private func beginSelection(
        mode: Mode,
        candidates: [ScreenWindowSelectionCandidate],
        continuation: CheckedContinuation<[CGWindowID], Error>
    ) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            continuation.resume(throwing: ScreenWindowSelectionError.noSelectableWindows)
            return
        }

        self.mode = mode
        self.continuation = continuation
        self.candidates = candidates
        selectedCandidates = []
        hoveredCandidate = ScreenWindowSelectionGeometry.frontmostCandidate(
            at: NSEvent.mouseLocation,
            in: candidates
        )
        NSApp.activate(ignoringOtherApps: true)

        let mouseLocation = NSEvent.mouseLocation
        var keyIndex = 0
        for (index, screen) in screens.enumerated() {
            let view = ScreenWindowSelectionView(frame: NSRect(
                origin: .zero,
                size: screen.frame.size
            ))
            view.screenFrame = screen.frame
            view.instruction = mode.instruction
            view.actionHint = mode.actionHint
            view.highlighted = hoveredCandidate
            view.onPointerMoved = { [weak self] in self?.updateHover() }
            view.onClick = { [weak self] in self?.handleClick() }
            view.onConfirm = { [weak self] in self?.confirmMultipleSelection() }
            view.onCancel = { [weak self] in
                self?.finish(with: .failure(ScreenWindowSelectionError.cancelled))
            }

            let window = ScreenRegionSelectionWindow.makeOverlayWindow(for: screen.frame)
            window.acceptsMouseMovedEvents = true
            window.delegate = self
            window.contentView = view
            window.onCancel = { [weak self] in
                self?.finish(with: .failure(ScreenWindowSelectionError.cancelled))
            }
            overlayWindows.append(window)
            overlayViews.append(view)
            if NSMouseInRect(mouseLocation, screen.frame, false) {
                keyIndex = index
            }
        }

        for index in overlayWindows.indices where index != keyIndex {
            overlayWindows[index].orderFrontRegardless()
        }
        overlayWindows[keyIndex].makeKeyAndOrderFront(nil)
        overlayWindows[keyIndex].makeFirstResponder(overlayViews[keyIndex])
    }

    private func updateHover() {
        let candidate = ScreenWindowSelectionGeometry.frontmostCandidate(
            at: NSEvent.mouseLocation,
            in: candidates
        )
        guard candidate != hoveredCandidate else { return }
        hoveredCandidate = candidate
        for view in overlayViews {
            view.highlighted = candidate
        }
    }

    private func handleClick() {
        // Hit-test at click time: the hover state may be stale if the pointer
        // moved onto another display without a mouse-moved event.
        guard let candidate = ScreenWindowSelectionGeometry.frontmostCandidate(
            at: NSEvent.mouseLocation,
            in: candidates
        ) else {
            return
        }
        switch mode {
        case .single:
            finish(with: .success([candidate.windowID]))
        case .multiple:
            selectedCandidates = ScreenWindowSelectionGeometry.toggledSelection(
                selectedCandidates,
                clicking: candidate
            )
            for view in overlayViews {
                view.selected = selectedCandidates
            }
        }
    }

    private func confirmMultipleSelection() {
        guard mode == .multiple, !selectedCandidates.isEmpty else { return }
        finish(with: .success(selectedCandidates.map(\.windowID)))
    }

    private func finish(with result: Result<[CGWindowID], Error>) {
        guard let continuation else { return }
        self.continuation = nil

        for window in overlayWindows {
            window.delegate = nil
            window.onCancel = nil
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        overlayWindows.removeAll()
        overlayViews.removeAll()
        candidates.removeAll()
        selectedCandidates.removeAll()
        hoveredCandidate = nil
        continuation.resume(with: result)
    }

    func windowWillClose(_ notification: Notification) {
        finish(with: .failure(ScreenWindowSelectionError.cancelled))
    }

    private static func selectableWindows(in content: SCShareableContent) -> [SCWindow] {
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        let ownBundleIdentifier = Bundle.main.bundleIdentifier
        return content.windows.filter { window in
            guard window.isOnScreen,
                  window.windowLayer == 0,
                  window.frame.width >= minimumWindowLength,
                  window.frame.height >= minimumWindowLength,
                  let application = window.owningApplication else {
                return false
            }
            if application.processID == ownProcessID { return false }
            if let ownBundleIdentifier, !ownBundleIdentifier.isEmpty,
               application.bundleIdentifier == ownBundleIdentifier {
                return false
            }
            return true
        }
    }

    private static func candidates(for windows: [SCWindow]) -> [ScreenWindowSelectionCandidate] {
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 0
        let windowsByID = Dictionary(
            windows.map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let orderedIDs = ScreenWindowSelectionGeometry.frontToBack(
            windows.map(\.windowID),
            quartzOrder: quartzFrontToBackWindowIDs()
        )
        return orderedIDs.compactMap { windowID in
            guard let window = windowsByID[windowID] else { return nil }
            return ScreenWindowSelectionCandidate(
                windowID: windowID,
                frameInScreen: ScreenWindowSelectionGeometry.appKitRect(
                    fromQuartzRect: window.frame,
                    primaryScreenHeight: primaryScreenHeight
                ),
                applicationName: window.owningApplication?.applicationName ?? "",
                title: window.title ?? "",
                displayID: displayID(forQuartzFrame: window.frame)
            )
        }
    }

    /// The display with the largest overlap with a Quartz-global frame.
    private static func displayID(forQuartzFrame frame: CGRect) -> CGDirectDisplayID {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return 0
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else {
            return 0
        }
        return displays.max { lhs, rhs in
            overlapArea(frame, CGDisplayBounds(lhs)) < overlapArea(frame, CGDisplayBounds(rhs))
        } ?? 0
    }

    private static func display(
        for windows: [SCWindow],
        in displays: [SCDisplay]
    ) -> SCDisplay? {
        let union = windows.reduce(CGRect.null) { $0.union($1.frame) }
        return displays
            .filter { overlapArea(union, $0.frame) > 0 }
            .max { overlapArea(union, $0.frame) < overlapArea(union, $1.frame) }
    }

    private static func overlapArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull else { return 0 }
        return intersection.width * intersection.height
    }

    private static func quartzFrontToBackWindowIDs() -> [CGWindowID] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        return list.compactMap { info in
            (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        }
    }
}

@MainActor
private final class ScreenWindowSelectionView: NSView {
    var onPointerMoved: (() -> Void)?
    var onClick: (() -> Void)?
    var onConfirm: (() -> Void)?
    var onCancel: (() -> Void)?
    var screenFrame = CGRect.zero
    var instruction = ""
    var actionHint = ""
    var highlighted: ScreenWindowSelectionCandidate? {
        didSet {
            if highlighted != oldValue { needsDisplay = true }
        }
    }
    var selected = [ScreenWindowSelectionCandidate]() {
        didSet {
            if selected != oldValue { needsDisplay = true }
        }
    }

    private var pointerTrackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTrackingArea {
            removeTrackingArea(pointerTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        pointerTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        if let window, !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(self)
        }
        onPointerMoved?()
    }

    override func mouseMoved(with event: NSEvent) {
        onPointerMoved?()
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53:
            onCancel?()
        case 36, 76:
            onConfirm?()
        default:
            if event.charactersIgnoringModifiers == "\u{1B}" {
                onCancel?()
            } else {
                super.keyDown(with: event)
            }
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        NSColor.black.withAlphaComponent(0.42).setFill()
        bounds.fill()

        for candidate in selected {
            drawWindow(candidate, lineWidth: 4, maskAlpha: 0.34, showsLabel: false)
        }
        if let highlighted {
            let isSelected = selected.contains { $0.windowID == highlighted.windowID }
            drawWindow(
                highlighted,
                lineWidth: isSelected ? 4 : 3,
                maskAlpha: isSelected ? 0.34 : 0.24,
                showsLabel: true
            )
        }
        drawInstruction()
    }

    private func drawWindow(
        _ candidate: ScreenWindowSelectionCandidate,
        lineWidth: CGFloat,
        maskAlpha: CGFloat,
        showsLabel: Bool
    ) {
        let localRect = candidate.frameInScreen
            .offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
        let visibleRect = localRect.intersection(bounds)
        guard !visibleRect.isNull, !visibleRect.isEmpty,
              let context = NSGraphicsContext.current?.cgContext else {
            return
        }
        // Replace the dim layer with a tinted mask over the whole window. The
        // mask must stay non-transparent: WindowServer passes clicks on fully
        // transparent overlay pixels through to the app underneath, which
        // left only the opaque label clickable.
        context.saveGState()
        context.setBlendMode(.copy)
        context.setFillColor(
            NSColor.controlAccentColor.withAlphaComponent(maskAlpha).cgColor
        )
        context.fill(visibleRect)
        context.restoreGState()

        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(rect: visibleRect.insetBy(
            dx: lineWidth / 2,
            dy: lineWidth / 2
        ))
        border.lineWidth = lineWidth
        border.stroke()

        if showsLabel {
            drawLabel(for: candidate, in: visibleRect)
        }
    }

    private func drawInstruction() {
        var text = instruction
        if !selected.isEmpty {
            text = "已选 \(selected.count) 个窗口  ·  " + text
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white,
            .backgroundColor: NSColor.black.withAlphaComponent(0.58)
        ]
        let attributedText = NSAttributedString(string: text, attributes: attributes)
        let size = attributedText.size()
        attributedText.draw(at: CGPoint(
            x: bounds.midX - size.width / 2,
            y: bounds.maxY - size.height - 32
        ))
    }

    private func drawLabel(for candidate: ScreenWindowSelectionCandidate, in rect: CGRect) {
        let dimensions = "\(Int(candidate.frameInScreen.width.rounded())) × \(Int(candidate.frameInScreen.height.rounded())) pt"
        let hint = NSAttributedString(
            string: actionHint,
            attributes: [
                .font: NSFont.systemFont(ofSize: 20, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
        )
        let detail = NSAttributedString(
            string: "\(candidate.label)  ·  \(dimensions)",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.82)
            ]
        )
        let hintSize = hint.size()
        let detailSize = detail.size()
        let spacing: CGFloat = 6
        let padding = CGSize(width: 20, height: 14)
        let maximumWidth = max(rect.width - 24, 120)
        let contentWidth = min(max(hintSize.width, detailSize.width), maximumWidth)
        let badgeSize = CGSize(
            width: contentWidth + padding.width * 2,
            height: hintSize.height + spacing + detailSize.height + padding.height * 2
        )
        let badgeOrigin = CGPoint(
            x: min(max(rect.midX - badgeSize.width / 2, bounds.minX + 8), bounds.maxX - badgeSize.width - 8),
            y: min(max(rect.midY - badgeSize.height / 2, bounds.minY + 8), bounds.maxY - badgeSize.height - 8)
        )
        let badgeRect = CGRect(origin: badgeOrigin, size: badgeSize)
        NSColor.black.withAlphaComponent(0.66).setFill()
        NSBezierPath(roundedRect: badgeRect, xRadius: 12, yRadius: 12).fill()

        let textOptions: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        detail.draw(
            with: CGRect(
                x: badgeRect.minX + padding.width + max(0, (contentWidth - detailSize.width) / 2),
                y: badgeRect.minY + padding.height,
                width: min(detailSize.width, contentWidth),
                height: detailSize.height
            ),
            options: textOptions
        )
        hint.draw(
            with: CGRect(
                x: badgeRect.minX + padding.width + max(0, (contentWidth - hintSize.width) / 2),
                y: badgeRect.minY + padding.height + detailSize.height + spacing,
                width: min(hintSize.width, contentWidth),
                height: hintSize.height
            ),
            options: textOptions
        )
    }
}
