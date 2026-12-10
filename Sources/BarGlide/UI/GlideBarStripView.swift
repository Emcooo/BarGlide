import AppKit
import BarGlideCore
import CoreGraphics
import Foundation
import QuartzCore

/// Renderable tile data combining a classified menu bar item with its resolved Retina `NSImage`.
@MainActor
struct GlideBarTileModel {
    let classified: ClassifiedMenuBarItem
    let image: NSImage
    let isTemplate: Bool
    let isLiveCapture: Bool

    var id: MenuBarItemID { classified.id }
    var displayName: String { classified.item.displayName }
    var isPinned: Bool { classified.isPinnedRightOfNotch }
}

/// Content state displayed inside `GlideBarStripView`.
@MainActor
enum GlideBarContentState {
    case missingAccessibility
    case empty(totalVisibleCount: Int)
    case items([GlideBarTileModel])
}

/// Weak proxy breaking retain cycles between `CADisplayLink` and `GlideBarStripView`.
@MainActor
private final class StripDisplayLinkProxy: NSObject {
    weak var owner: GlideBarStripView?

    @objc
    func tick(_ link: CADisplayLink) {
        owner?.handleDisplayLinkTick(link)
    }
}

/// High-FPS horizontal scrollable icon strip backed by `ScrollPhysicsEngine` and `CADisplayLink`.
///
/// Interactions:
/// - Vertical mouse wheel (up/down) smoothly glides horizontally (left/right).
/// - Trackpad two-finger horizontal swipe tracks 1:1 with natural OS momentum and edge rubber-banding.
/// - Click-and-drag with the mouse pans horizontally 1:1 and coasts smoothly with inertia on release.
/// - Short click opens the icon's native app menu (`AXPress` / `AXShowMenu`).
/// - No scrollbar rendered by default; clean subtle edge fade when additional icons lie off-screen.
@MainActor
final class GlideBarStripView: NSView {
    var onSelectItem: ((ClassifiedMenuBarItem) -> Void)?
    var onSecondarySelectItem: ((ClassifiedMenuBarItem) -> Void)?
    var onTogglePinItem: ((ClassifiedMenuBarItem) -> Void)?
    var onActivateApp: ((DiscoveredMenuBarItem) -> Void)?
    var onHoverItemChanged: ((GlideBarTileModel?, CGRect?) -> Void)?
    var onRequestAccessibility: (() -> Void)?
    var onShowAllItems: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onQuitApp: (() -> Void)?
    var onRequestDismiss: (() -> Void)?

    private let metrics: BarLayoutMetrics
    private var settings: BarGlideSettings = BarGlideSettings()
    private var contentState: GlideBarContentState = .empty(totalVisibleCount: 0)
    private var tiles: [GlideBarTileModel] = []
    private var isInlineInMenuBar: Bool = true
    private var backdropColor: NSColor?

    private var physics = ScrollPhysicsEngine()
    private var displayLink: CADisplayLink?
    private let displayLinkProxy = StripDisplayLinkProxy()
    private var lastDisplayTimestamp: CFTimeInterval = 0

    private var trackingAreaRef: NSTrackingArea?
    private var hoveredIndex: Int?
    private var pressedIndex: Int?
    private var keyboardFocusedIndex: Int?

    // Click-and-drag horizontal panning state
    private let dragThresholdPoints: CGFloat = 4.0
    private var isPointerDown: Bool = false
    private var isDraggingStrip: Bool = false
    private var dragStartX: CGFloat = 0
    private var lastDragX: CGFloat = 0
    private var lastDragTimestamp: TimeInterval = 0
    private var smoothedDragVelocity: CGFloat = 0

    private var emptyActionButtonRect: CGRect = .zero
    private var isActionButtonHovered: Bool = false

    init(frame frameRect: NSRect, metrics: BarLayoutMetrics = .default) {
        self.metrics = metrics
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        displayLinkProxy.owner = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopDisplayLink()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        recalculateMaxScrollOffset()
    }

    // MARK: - Public Updates

    func configure(
        state: GlideBarContentState,
        settings: BarGlideSettings,
        isInlineInMenuBar: Bool,
        backdropColor: NSColor?,
        resetScroll: Bool
    ) {
        self.contentState = state
        self.settings = settings
        self.isInlineInMenuBar = isInlineInMenuBar
        self.backdropColor = backdropColor

        switch state {
        case .items(let newTiles):
            self.tiles = newTiles
        case .empty, .missingAccessibility:
            self.tiles = []
        }

        recalculateMaxScrollOffset()
        if resetScroll {
            // In inline left-of-notch mode when scrollable, start at the rightmost icons closest to the notch
            // (or offset 0 so the user naturally glides leftward/rightward — offset 0 puts the primary overflow items right in view).
            physics.jump(to: 0)
            hoveredIndex = nil
            pressedIndex = nil
            keyboardFocusedIndex = nil
            resetDragState()
            onHoverItemChanged?(nil, nil)
        } else {
            if let focused = keyboardFocusedIndex, focused >= tiles.count {
                keyboardFocusedIndex = tiles.isEmpty ? nil : tiles.count - 1
            }
            if let hovered = hoveredIndex, hovered >= tiles.count {
                hoveredIndex = nil
                onHoverItemChanged?(nil, nil)
            }
        }

        needsDisplay = true
    }

    /// Feeds a `ScrollWheelSample` (from local `NSEvent` or global `CGEventTap`) into the physics engine.
    func applyScrollSample(_ sample: ScrollWheelSample) {
        guard case .items = contentState else { return }
        let command = ScrollInputMapper.map(sample: sample, settings: settings)
        guard command != .none else { return }

        physics.apply(command)
        needsDisplay = true
        refreshHoverForCurrentMouseLocation()

        if physics.needsAnimationTick {
            startDisplayLinkIfNeeded()
        } else {
            stopDisplayLink()
        }
    }

    func stopAnimations() {
        stopDisplayLink()
        resetDragState()
        pressedIndex = nil
        hoveredIndex = nil
        isActionButtonHovered = false
    }

    // MARK: - Scroll, Click & Mouse-Drag Panning Events

    override func scrollWheel(with event: NSEvent) {
        let sample = ScrollWheelSample(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            isContinuous: event.hasPreciseScrollingDeltas,
            isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
            phase: ScrollGesturePhase(rawEventPhase: event.phase.rawValue),
            momentumPhase: ScrollGesturePhase(rawEventPhase: event.momentumPhase.rawValue)
        )
        applyScrollSample(sample)
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isDraggingStrip else { return }
        let point = convert(event.locationInWindow, from: nil)
        updateHover(at: point)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isDraggingStrip else { return }
        if hoveredIndex != nil || isActionButtonHovered {
            hoveredIndex = nil
            isActionButtonHovered = false
            onHoverItemChanged?(nil, nil)
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        switch contentState {
        case .missingAccessibility:
            if emptyActionButtonRect.contains(point) {
                onRequestAccessibility?()
            }
            return
        case .empty:
            if emptyActionButtonRect.contains(point) {
                onShowAllItems?()
            }
            return
        case .items:
            if event.modifierFlags.contains(.control) {
                let tile = tileIndex(at: point).map { tiles[$0] }
                presentContextMenu(for: tile, event: event)
                return
            }

            isPointerDown = true
            isDraggingStrip = false
            dragStartX = point.x
            lastDragX = point.x
            lastDragTimestamp = event.timestamp
            smoothedDragVelocity = 0
            pressedIndex = tileIndex(at: point)
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isPointerDown,
              case .items = contentState,
              settings.enableClickAndDragPanning,
              physics.maxOffset > 0.5 else {
            return
        }

        let point = convert(event.locationInWindow, from: nil)
        let totalDx = abs(point.x - dragStartX)

        if !isDraggingStrip && totalDx >= dragThresholdPoints {
            isDraggingStrip = true
            pressedIndex = nil
            hoveredIndex = nil
            onHoverItemChanged?(nil, nil)
            NSCursor.closedHand.push()
        }

        guard isDraggingStrip else { return }

        let dx = point.x - lastDragX
        let dt = max(0.004, event.timestamp - lastDragTimestamp)
        lastDragX = point.x
        lastDragTimestamp = event.timestamp

        // Dragging right (dx > 0) pulls icons rightward -> decreases scroll offset (`scrollDelta = -dx`).
        let scrollDelta = -dx
        let instantVelocity = scrollDelta / CGFloat(dt)
        smoothedDragVelocity = smoothedDragVelocity * 0.65 + instantVelocity * 0.35

        physics.applyDragDelta(scrollDelta)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let wasDragging = isDraggingStrip
        let releaseVelocity = smoothedDragVelocity
        let startedIndex = pressedIndex

        resetDragState()
        pressedIndex = nil
        needsDisplay = true

        guard case .items = contentState else { return }

        if wasDragging {
            physics.applyDragRelease(velocity: releaseVelocity)
            if physics.needsAnimationTick {
                startDisplayLinkIfNeeded()
            }
            updateHover(at: point)
            return
        }

        let releasedIndex = tileIndex(at: point)
        guard let startedIndex,
              let releasedIndex,
              startedIndex == releasedIndex,
              tiles.indices.contains(releasedIndex) else {
            return
        }

        if event.modifierFlags.contains(.option) {
            onSecondarySelectItem?(tiles[releasedIndex].classified)
        } else {
            onSelectItem?(tiles[releasedIndex].classified)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let tile: GlideBarTileModel?
        if case .items = contentState, let index = tileIndex(at: point), tiles.indices.contains(index) {
            tile = tiles[index]
        } else {
            tile = nil
        }
        presentContextMenu(for: tile, event: event)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Escape
            onRequestDismiss?()
        case 123: // Left arrow
            moveKeyboardFocus(delta: -1)
        case 124: // Right arrow
            moveKeyboardFocus(delta: 1)
        case 36, 49: // Return / Space
            if let index = keyboardFocusedIndex ?? hoveredIndex, tiles.indices.contains(index) {
                onSelectItem?(tiles[index].classified)
            }
        default:
            super.keyDown(with: event)
        }
    }

    private func resetDragState() {
        if isDraggingStrip {
            NSCursor.pop()
        }
        isPointerDown = false
        isDraggingStrip = false
        smoothedDragVelocity = 0
    }

    // MARK: - Context Menu

    private func presentContextMenu(for tile: GlideBarTileModel?, event: NSEvent) {
        let menu = NSMenu(title: tile?.displayName ?? "BarGlide")

        if let tile {
            let titleItem = NSMenuItem(title: tile.displayName, action: nil, keyEquivalent: "")
            titleItem.isEnabled = false
            menu.addItem(titleItem)
            menu.addItem(.separator())

            let openItem = NSMenuItem(title: "Menü öffnen", action: #selector(contextOpenPrimary(_:)), keyEquivalent: "")
            openItem.target = self
            openItem.representedObject = tile.classified
            menu.addItem(openItem)

            let secondaryItem = NSMenuItem(title: "Sekundärmenü öffnen (Rechtsklick)", action: #selector(contextOpenSecondary(_:)), keyEquivalent: "")
            secondaryItem.target = self
            secondaryItem.representedObject = tile.classified
            menu.addItem(secondaryItem)

            let pinTitle = tile.isPinned
                ? "Markierung (rechts von der Notch) entfernen"
                : "Als wichtig markieren"
            let pinItem = NSMenuItem(title: pinTitle, action: #selector(contextTogglePin(_:)), keyEquivalent: "")
            pinItem.target = self
            pinItem.representedObject = tile.classified
            menu.addItem(pinItem)

            if !tile.classified.item.isSystemItem && tile.classified.item.ownerPID > 0 {
                let activateItem = NSMenuItem(title: "App in den Vordergrund", action: #selector(contextActivateApp(_:)), keyEquivalent: "")
                activateItem.target = self
                activateItem.representedObject = tile.classified.item
                menu.addItem(activateItem)
            }

            menu.addItem(.separator())
        }

        let settingsItem = NSMenuItem(title: "BarGlide Einstellungen …", action: #selector(contextOpenSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "BarGlide beenden", action: #selector(contextQuitApp), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func contextOpenPrimary(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? ClassifiedMenuBarItem else { return }
        onSelectItem?(item)
    }

    @objc private func contextOpenSecondary(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? ClassifiedMenuBarItem else { return }
        onSecondarySelectItem?(item)
    }

    @objc private func contextTogglePin(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? ClassifiedMenuBarItem else { return }
        onTogglePinItem?(item)
    }

    @objc private func contextActivateApp(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? DiscoveredMenuBarItem else { return }
        onActivateApp?(item)
    }

    @objc private func contextOpenSettings() {
        onOpenSettings?()
    }

    @objc private func contextQuitApp() {
        onQuitApp?()
    }

    // MARK: - CADisplayLink Physics

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil else { return }
        lastDisplayTimestamp = 0
        let link = self.displayLink(target: displayLinkProxy, selector: #selector(StripDisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastDisplayTimestamp = 0
    }

    func handleDisplayLinkTick(_ link: CADisplayLink) {
        let dt: TimeInterval
        if lastDisplayTimestamp > 0 {
            dt = max(1.0 / 240.0, min(link.timestamp - lastDisplayTimestamp, 1.0 / 20.0))
        } else {
            dt = max(1.0 / 240.0, min(link.targetTimestamp - link.timestamp, 1.0 / 30.0))
        }
        lastDisplayTimestamp = link.timestamp

        let changed = physics.step(dt: dt)
        if changed {
            needsDisplay = true
            if !isDraggingStrip {
                refreshHoverForCurrentMouseLocation()
            }
        }

        if !physics.needsAnimationTick {
            stopDisplayLink()
            needsDisplay = true
        }
    }

    // MARK: - Layout & Hit Testing

    private func recalculateMaxScrollOffset() {
        let contentWidth = metrics.contentWidth(forItemCount: tiles.count)
        let maxOffset = max(0, contentWidth - bounds.width)
        physics.updateMaxOffset(maxOffset)
    }

    /// Leading offset used when all icons fit inside the inline left-of-notch strip:
    /// aligns icons cleanly toward the notch on the right (matching macOS 27's native overflow feel).
    private var nonScrollableLeadingInset: CGFloat {
        guard isInlineInMenuBar, physics.maxOffset <= 0.5 else { return 0 }
        let contentWidth = metrics.contentWidth(forItemCount: tiles.count)
        return max(0, (bounds.width - contentWidth).rounded())
    }

    private func tileFrame(at index: Int) -> CGRect {
        let x = nonScrollableLeadingInset
            + metrics.horizontalPadding
            + CGFloat(index) * (metrics.tileWidth + metrics.tileSpacing)
            - physics.currentOffset
        let effectiveTileHeight = min(metrics.tileHeight, max(20, bounds.height - 4))
        let y = ((bounds.height - effectiveTileHeight) * 0.5).rounded()
        return CGRect(x: x, y: y, width: metrics.tileWidth, height: effectiveTileHeight)
    }

    private func tileIndex(at point: CGPoint) -> Int? {
        guard !tiles.isEmpty else { return nil }
        for index in tiles.indices {
            let rect = tileFrame(at: index)
            if rect.maxX < 0 { continue }
            if rect.minX > bounds.width { break }
            if rect.contains(point) {
                return index
            }
        }
        return nil
    }

    private func updateHover(at point: CGPoint) {
        switch contentState {
        case .missingAccessibility, .empty:
            let buttonHovered = emptyActionButtonRect.contains(point)
            if buttonHovered != isActionButtonHovered {
                isActionButtonHovered = buttonHovered
                needsDisplay = true
            }
            if hoveredIndex != nil {
                hoveredIndex = nil
                onHoverItemChanged?(nil, nil)
            }

        case .items:
            let nextIndex = tileIndex(at: point)
            if nextIndex != hoveredIndex {
                hoveredIndex = nextIndex
                needsDisplay = true
                if let nextIndex, tiles.indices.contains(nextIndex) {
                    let localRect = tileFrame(at: nextIndex)
                    onHoverItemChanged?(tiles[nextIndex], localRect)
                } else {
                    onHoverItemChanged?(nil, nil)
                }
            }
        }
    }

    private func refreshHoverForCurrentMouseLocation() {
        guard let window else { return }
        let windowPoint = window.mouseLocationOutsideOfEventStream
        let localPoint = convert(windowPoint, from: nil)
        if bounds.contains(localPoint) {
            updateHover(at: localPoint)
        }
    }

    private func moveKeyboardFocus(delta: Int) {
        guard case .items = contentState, !tiles.isEmpty else { return }
        let current = keyboardFocusedIndex ?? hoveredIndex ?? (delta > 0 ? -1 : tiles.count)
        let next = max(0, min(tiles.count - 1, current + delta))
        keyboardFocusedIndex = next

        let contentX = metrics.horizontalPadding + CGFloat(next) * (metrics.tileWidth + metrics.tileSpacing)
        physics.revealRange(minX: contentX, maxX: contentX + metrics.tileWidth, viewportWidth: bounds.width)
        if physics.needsAnimationTick {
            startDisplayLinkIfNeeded()
        }
        onHoverItemChanged?(tiles[next], tileFrame(at: next))
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // Seamless opaque menu bar backdrop in inline mode prevents underlying clipped MenuBarAgent icons from ghosting through.
        if isInlineInMenuBar {
            let fillColor = backdropColor ?? NSColor.windowBackgroundColor.withAlphaComponent(0.96)
            fillColor.setFill()
            dirtyRect.fill()
        }

        switch contentState {
        case .missingAccessibility:
            drawInlineStatus(
                symbol: "hand.raised.fill",
                message: "Bedienungshilfen erforderlich",
                buttonTitle: "Freigeben …"
            )
        case .empty(let visibleCount):
            let message = visibleCount > 0
                ? "Alle \(visibleCount) Icons sind rechts sichtbar"
                : "Keine verborgenen Icons"
            drawInlineStatus(
                symbol: "checkmark.circle",
                message: message,
                buttonTitle: "Alle anzeigen"
            )
        case .items:
            drawItemsStrip()
        }
    }

    private func drawItemsStrip() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        emptyActionButtonRect = .zero

        for index in tiles.indices {
            let rect = tileFrame(at: index)
            if rect.maxX < -4 { continue }
            if rect.minX > bounds.width + 4 { break }

            let tile = tiles[index]
            let isHovered = hoveredIndex == index && !isDraggingStrip
            let isPressed = pressedIndex == index && !isDraggingStrip
            let isFocused = keyboardFocusedIndex == index

            if isPressed || isHovered || isFocused {
                let highlightPath = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5)
                if isPressed {
                    NSColor.labelColor.withAlphaComponent(0.18).setFill()
                } else if isFocused {
                    NSColor.controlAccentColor.withAlphaComponent(0.20).setFill()
                } else {
                    NSColor.labelColor.withAlphaComponent(0.10).setFill()
                }
                highlightPath.fill()
            }

            let maxIconSide: CGFloat = tile.isLiveCapture ? 22 : 17
            let sourceSize = tile.image.size
            let drawSize: CGSize
            if sourceSize.width > 0 && sourceSize.height > 0 {
                let scale = min(maxIconSide / sourceSize.width, (rect.height - 4) / sourceSize.height, 1.0)
                drawSize = CGSize(
                    width: max(12, (sourceSize.width * scale).rounded()),
                    height: max(12, (sourceSize.height * scale).rounded())
                )
            } else {
                drawSize = CGSize(width: 17, height: 17)
            }

            let iconRect = CGRect(
                x: rect.midX - drawSize.width * 0.5,
                y: rect.midY - drawSize.height * 0.5,
                width: drawSize.width,
                height: drawSize.height
            ).integral

            if tile.isTemplate {
                drawTintedTemplateImage(
                    tile.image,
                    in: iconRect,
                    color: NSColor.labelColor.withAlphaComponent(isPressed ? 0.78 : 0.95),
                    context: context
                )
            } else {
                tile.image.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: isPressed ? 0.8 : 1.0)
            }
        }

        // Subtle edge fades (no scrollbar unless user explicitly turns it on in Settings).
        if physics.maxOffset > 0.5 {
            drawSubtleEdgeFades(in: context)
            if settings.showScrollIndicator {
                drawScrollIndicatorThumb()
            }
        }
    }

    private func drawSubtleEdgeFades(in context: CGContext) {
        let baseColor = backdropColor ?? NSColor.windowBackgroundColor
        let edgeWidth: CGFloat = 18

        if physics.currentOffset > 1.0 {
            drawEdgeGradient(
                in: context,
                rect: CGRect(x: 0, y: 0, width: edgeWidth, height: bounds.height),
                baseColor: baseColor,
                leadingToTrailing: true
            )
        }
        if physics.currentOffset < physics.maxOffset - 1.0 {
            drawEdgeGradient(
                in: context,
                rect: CGRect(x: bounds.width - edgeWidth, y: 0, width: edgeWidth, height: bounds.height),
                baseColor: baseColor,
                leadingToTrailing: false
            )
        }
    }

    private func drawEdgeGradient(
        in context: CGContext,
        rect: CGRect,
        baseColor: NSColor,
        leadingToTrailing: Bool
    ) {
        let solid = baseColor.withAlphaComponent(0.92).cgColor
        let clear = baseColor.withAlphaComponent(0.0).cgColor
        let colors = (leadingToTrailing ? [solid, clear] : [clear, solid]) as CFArray
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0, 1]
        ) else {
            return
        }
        context.saveGState()
        context.clip(to: rect)
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.minX, y: rect.midY),
            end: CGPoint(x: rect.maxX, y: rect.midY),
            options: []
        )
        context.restoreGState()
    }

    private func drawScrollIndicatorThumb() {
        let trackInset: CGFloat = 14
        let trackWidth = max(24, bounds.width - trackInset * 2)
        let contentWidth = max(bounds.width, metrics.contentWidth(forItemCount: tiles.count))
        let thumbWidth = max(22, trackWidth * (bounds.width / contentWidth))
        let travel = max(0, trackWidth - thumbWidth)
        let thumbX = trackInset + travel * physics.normalizedProgress
        let thumbRect = CGRect(x: thumbX, y: bounds.height - 3.0, width: thumbWidth, height: 1.8)

        NSColor.labelColor.withAlphaComponent(0.24).setFill()
        NSBezierPath(roundedRect: thumbRect, xRadius: 1, yRadius: 1).fill()
    }

    private func drawInlineStatus(symbol: String, message: String, buttonTitle: String) {
        let padding: CGFloat = 12
        let iconSize: CGFloat = 14

        if let context = NSGraphicsContext.current?.cgContext,
           let symbolImage = NSImage(systemSymbolName: symbol, accessibilityDescription: message) {
            let iconRect = CGRect(x: padding, y: bounds.midY - iconSize * 0.5, width: iconSize, height: iconSize)
            drawTintedTemplateImage(symbolImage, in: iconRect, color: .secondaryLabelColor, context: context)
        }

        let buttonFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let buttonAttrs: [NSAttributedString.Key: Any] = [
            .font: buttonFont,
            .foregroundColor: NSColor.controlAccentColor
        ]
        let buttonText = buttonTitle as NSString
        let buttonTextSize = buttonText.size(withAttributes: buttonAttrs)
        let buttonWidth = ceil(buttonTextSize.width) + 14
        let buttonHeight: CGFloat = 20
        let buttonRect = CGRect(
            x: bounds.width - padding - buttonWidth,
            y: bounds.midY - buttonHeight * 0.5,
            width: buttonWidth,
            height: buttonHeight
        )
        emptyActionButtonRect = buttonRect

        let buttonPath = NSBezierPath(roundedRect: buttonRect, xRadius: 5, yRadius: 5)
        NSColor.controlAccentColor.withAlphaComponent(isActionButtonHovered ? 0.22 : 0.13).setFill()
        buttonPath.fill()

        buttonText.draw(
            at: CGPoint(
                x: buttonRect.midX - buttonTextSize.width * 0.5,
                y: buttonRect.midY - buttonTextSize.height * 0.5
            ),
            withAttributes: buttonAttrs
        )

        let textX = padding + iconSize + 7
        let maxTextWidth = max(40, buttonRect.minX - textX - 8)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph
        ]
        let attributedMessage = NSAttributedString(string: message, attributes: textAttrs)
        let textHeight = attributedMessage.size().height
        let textRect = CGRect(
            x: textX,
            y: bounds.midY - textHeight * 0.5,
            width: maxTextWidth,
            height: textHeight + 2
        )
        attributedMessage.draw(in: textRect)
    }

    private func drawTintedTemplateImage(
        _ image: NSImage,
        in rect: CGRect,
        color: NSColor,
        context: CGContext
    ) {
        var proposedRect = NSRect(origin: .zero, size: rect.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return
        }

        context.saveGState()
        context.translateBy(x: 0, y: rect.minY + rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.clip(to: rect, mask: cgImage)
        context.setFillColor(color.cgColor)
        context.fill(rect)
        context.restoreGState()
    }
}
