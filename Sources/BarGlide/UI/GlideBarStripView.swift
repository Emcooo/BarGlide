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
/// Features:
/// - Vertical mouse wheel (up/down) smoothly glides horizontally (left/right) with critically-damped easing.
/// - Trackpad horizontal swipe tracks 1:1 with finger movement, natural OS momentum, and subtle edge rubber-banding.
/// - Transient `CADisplayLink` runs ONLY while animating and stops completely once settled (0% idle CPU).
/// - Crisp edge fade indicators, slim bottom scroll thumb, hover highlight, keyboard navigation, and inline empty/permission states.
@MainActor
final class GlideBarStripView: NSView {
    var onSelectItem: ((ClassifiedMenuBarItem) -> Void)?
    var onSecondarySelectItem: ((ClassifiedMenuBarItem) -> Void)?
    var onTogglePinItem: ((ClassifiedMenuBarItem) -> Void)?
    var onActivateApp: ((DiscoveredMenuBarItem) -> Void)?
    var onHoverItemChanged: ((GlideBarTileModel?, CGRect?) -> Void)?
    var onRequestAccessibility: (() -> Void)?
    var onShowAllItems: (() -> Void)?
    var onRequestDismiss: (() -> Void)?

    private let metrics: BarLayoutMetrics
    private var settings: BarGlideSettings = BarGlideSettings()
    private var contentState: GlideBarContentState = .empty(totalVisibleCount: 0)
    private var tiles: [GlideBarTileModel] = []

    private var physics = ScrollPhysicsEngine()
    private var displayLink: CADisplayLink?
    private let displayLinkProxy = StripDisplayLinkProxy()
    private var lastDisplayTimestamp: CFTimeInterval = 0

    private var trackingAreaRef: NSTrackingArea?
    private var hoveredIndex: Int?
    private var pressedIndex: Int?
    private var keyboardFocusedIndex: Int?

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
        resetScroll: Bool
    ) {
        self.contentState = state
        self.settings = settings

        switch state {
        case .items(let newTiles):
            self.tiles = newTiles
        case .empty, .missingAccessibility:
            self.tiles = []
        }

        recalculateMaxScrollOffset()
        if resetScroll {
            physics.jump(to: 0)
            hoveredIndex = nil
            pressedIndex = nil
            keyboardFocusedIndex = nil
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

    /// Feeds a `ScrollWheelSample` (either from local `NSEvent` or from `CGEventTap` in the menu bar)
    /// directly into the horizontal physics engine.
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
        pressedIndex = nil
        hoveredIndex = nil
        isActionButtonHovered = false
    }

    // MARK: - Scroll & Mouse Events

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
        let point = convert(event.locationInWindow, from: nil)
        updateHover(at: point)
    }

    override func mouseExited(with event: NSEvent) {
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
                if let index = tileIndex(at: point) {
                    presentContextMenu(for: tiles[index], event: event)
                }
                return
            }
            pressedIndex = tileIndex(at: point)
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let releasedIndex = tileIndex(at: point)
        let startedIndex = pressedIndex
        pressedIndex = nil
        needsDisplay = true

        guard case .items = contentState,
              let startedIndex,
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
        guard case .items = contentState,
              let index = tileIndex(at: point),
              tiles.indices.contains(index) else {
            return
        }
        presentContextMenu(for: tiles[index], event: event)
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

    // MARK: - Context Menu

    private func presentContextMenu(for tile: GlideBarTileModel, event: NSEvent) {
        let menu = NSMenu(title: tile.displayName)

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
            ? "Anpinnen (rechts von der Notch) aufheben"
            : "Als wichtig markieren (rechts von der Notch)"
        let pinItem = NSMenuItem(title: pinTitle, action: #selector(contextTogglePin(_:)), keyEquivalent: "")
        pinItem.target = self
        pinItem.representedObject = tile.classified
        menu.addItem(pinItem)

        if !tile.classified.item.isSystemItem && tile.classified.item.ownerPID > 0 {
            menu.addItem(.separator())
            let activateItem = NSMenuItem(title: "App in den Vordergrund", action: #selector(contextActivateApp(_:)), keyEquivalent: "")
            activateItem.target = self
            activateItem.representedObject = tile.classified.item
            menu.addItem(activateItem)
        }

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
            refreshHoverForCurrentMouseLocation()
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

    private func tileFrame(at index: Int) -> CGRect {
        let x = metrics.horizontalPadding + CGFloat(index) * (metrics.tileWidth + metrics.tileSpacing) - physics.currentOffset
        let y = ((bounds.height - metrics.tileHeight) * 0.5).rounded()
        return CGRect(x: x, y: y, width: metrics.tileWidth, height: metrics.tileHeight)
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

        switch contentState {
        case .missingAccessibility:
            drawInlineStatus(
                symbol: "hand.raised.fill",
                message: "Bedienungshilfen erforderlich",
                buttonTitle: "Freigeben …"
            )
        case .empty(let visibleCount):
            let message = visibleCount > 0
                ? "Alle \(visibleCount) Icons passen rechts neben die Notch"
                : "Keine verborgenen Icons gefunden"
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

        // Draw visible tiles only (fast O(visible) rendering even with 40+ icons).
        for index in tiles.indices {
            let rect = tileFrame(at: index)
            if rect.maxX < -4 { continue }
            if rect.minX > bounds.width + 4 { break }

            let tile = tiles[index]
            let isHovered = hoveredIndex == index
            let isPressed = pressedIndex == index
            let isFocused = keyboardFocusedIndex == index

            if isPressed || isHovered || isFocused {
                let highlightPath = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)
                if isPressed {
                    NSColor.controlAccentColor.withAlphaComponent(0.28).setFill()
                } else if isFocused {
                    NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
                } else {
                    NSColor.labelColor.withAlphaComponent(0.11).setFill()
                }
                highlightPath.fill()

                if isFocused {
                    NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
                    highlightPath.lineWidth = 1.0
                    highlightPath.stroke()
                }
            }

            // Fit icon smoothly inside tile while preserving aspect ratio.
            let maxIconSide: CGFloat = tile.isLiveCapture ? 24 : 18
            let sourceSize = tile.image.size
            let drawSize: CGSize
            if sourceSize.width > 0 && sourceSize.height > 0 {
                let scale = min(maxIconSide / sourceSize.width, (metrics.tileHeight - 6) / sourceSize.height, 1.0)
                drawSize = CGSize(
                    width: max(12, (sourceSize.width * scale).rounded()),
                    height: max(12, (sourceSize.height * scale).rounded())
                )
            } else {
                drawSize = CGSize(width: 18, height: 18)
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
                    color: NSColor.labelColor.withAlphaComponent(isPressed ? 0.8 : 0.96),
                    context: context
                )
            } else {
                tile.image.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: isPressed ? 0.82 : 1.0)
            }

            // Subtle accent dot at top-right if user pinned this item.
            if tile.isPinned {
                let dotRect = CGRect(x: rect.maxX - 7, y: rect.minY + 3, width: 4, height: 4)
                NSColor.controlAccentColor.withAlphaComponent(0.85).setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            }
        }

        // Edge scroll indicators & slim bottom thumb when horizontally scrollable.
        if physics.maxOffset > 0.5 {
            drawEdgeOverflowHints(in: context)
            drawScrollIndicatorThumb()
        }
    }

    private func drawEdgeOverflowHints(in context: CGContext) {
        let canScrollLeft = physics.currentOffset > 1.0
        let canScrollRight = physics.currentOffset < physics.maxOffset - 1.0

        let chevronAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor.withAlphaComponent(0.85)
        ]

        if canScrollLeft {
            let fadeRect = CGRect(x: 0, y: 0, width: 18, height: bounds.height)
            drawEdgeShadow(in: context, rect: fadeRect, leadingToTrailing: true)
            let glyph = "‹" as NSString
            let size = glyph.size(withAttributes: chevronAttributes)
            glyph.draw(at: CGPoint(x: 3, y: bounds.midY - size.height * 0.5 - 1), withAttributes: chevronAttributes)
        }

        if canScrollRight {
            let fadeRect = CGRect(x: bounds.width - 18, y: 0, width: 18, height: bounds.height)
            drawEdgeShadow(in: context, rect: fadeRect, leadingToTrailing: false)
            let glyph = "›" as NSString
            let size = glyph.size(withAttributes: chevronAttributes)
            glyph.draw(at: CGPoint(x: bounds.width - size.width - 3, y: bounds.midY - size.height * 0.5 - 1), withAttributes: chevronAttributes)
        }
    }

    private func drawEdgeShadow(in context: CGContext, rect: CGRect, leadingToTrailing: Bool) {
        let edgeColor = NSColor.windowBackgroundColor.withAlphaComponent(0.55).cgColor
        let clearColor = NSColor.windowBackgroundColor.withAlphaComponent(0.0).cgColor
        let colors = (leadingToTrailing ? [edgeColor, clearColor] : [clearColor, edgeColor]) as CFArray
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
        let thumbRect = CGRect(x: thumbX, y: bounds.height - 3.5, width: thumbWidth, height: 2.0)

        NSColor.labelColor.withAlphaComponent(0.28).setFill()
        NSBezierPath(roundedRect: thumbRect, xRadius: 1, yRadius: 1).fill()
    }

    private func drawInlineStatus(symbol: String, message: String, buttonTitle: String) {
        let padding: CGFloat = 12
        let iconSize: CGFloat = 15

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
        let buttonWidth = ceil(buttonTextSize.width) + 16
        let buttonHeight: CGFloat = 22
        let buttonRect = CGRect(
            x: bounds.width - padding - buttonWidth,
            y: bounds.midY - buttonHeight * 0.5,
            width: buttonWidth,
            height: buttonHeight
        )
        emptyActionButtonRect = buttonRect

        let buttonPath = NSBezierPath(roundedRect: buttonRect, xRadius: 6, yRadius: 6)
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
        // Flip locally around `rect` because `GlideBarStripView.isFlipped` is true while CGContext mask drawing is bottom-up.
        context.translateBy(x: 0, y: rect.minY + rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.clip(to: rect, mask: cgImage)
        context.setFillColor(color.cgColor)
        context.fill(rect)
        context.restoreGState()
    }
}
