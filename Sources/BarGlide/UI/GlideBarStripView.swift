import AppKit
import BarGlideCore
import CoreGraphics
import Foundation
import QuartzCore

/// Renderable tile data combining a classified menu bar item with its resolved 1:1 Retina `NSImage`.
@MainActor
struct GlideBarTileModel {
    let classified: ClassifiedMenuBarItem
    let image: NSImage
    let isTemplate: Bool
    let isLiveCapture: Bool

    var id: MenuBarItemID { classified.id }
    var displayName: String { classified.item.displayName }
    var isPinned: Bool { classified.isPinnedRightOfNotch }

    /// Native horizontal width of this tile in points (preserves true macOS menu bar icon widths like `41W 73°`, `↑ 37`, `DE`).
    var naturalTileWidth: CGFloat {
        if isLiveCapture && image.size.width >= 10 {
            return min(180, max(18, ceil(image.size.width)))
        }
        let slotWidth = classified.item.cgFrame.width
        let naturalSlot: CGFloat = (slotWidth >= 14 && slotWidth <= 96) ? ceil(slotWidth) : 32
        let imageNeed = ceil(image.size.width + 12)
        return min(96, max(26, max(naturalSlot, imageNeed)))
    }
}

/// Content state displayed inside `GlideBarStripView`.
@MainActor
enum GlideBarContentState {
    case missingAccessibility
    case empty(totalVisibleCount: Int)
    case items([GlideBarTileModel])

    static func totalContentWidth(for tiles: [GlideBarTileModel], metrics: BarLayoutMetrics = .default) -> CGFloat {
        guard !tiles.isEmpty else { return metrics.emptyStateWidth }
        let tilesSum = tiles.reduce(CGFloat(0)) { $0 + $1.naturalTileWidth }
        return tilesSum + metrics.horizontalPadding * 2
    }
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

/// Pixel-exact, zero-chrome horizontal scrollable icon strip backed by `ScrollPhysicsEngine` and `CADisplayLink`.
///
/// Visual design:
/// - Draws the exact 1:1 Retina wallpaper/menu-bar backdrop image captured behind the strip (NEVER an opaque white bar).
/// - Renders live-captured menu bar icons at their exact 1:1 native Retina dimensions and spacing (NEVER shrunk).
/// - No scrollbar by default; icons dissolve seamlessly into the wallpaper via an alpha mask at scroll edges.
///
/// Interactions:
/// - Vertical mouse wheel (up/down) smoothly glides horizontally (left/right).
/// - Trackpad two-finger horizontal swipe tracks 1:1 with natural OS momentum and edge rubber-banding.
/// - Click-and-drag with the mouse pans horizontally 1:1 and coasts smoothly with inertia on release.
/// - Short click opens the icon's native app menu (`AXPress` / `AXShowMenu`).
@MainActor
final class GlideBarStripView: NSView {
    var onSelectItem: ((ClassifiedMenuBarItem, CGRect) -> Void)?
    var onSecondarySelectItem: ((ClassifiedMenuBarItem, CGRect) -> Void)?
    var onTogglePinItem: ((ClassifiedMenuBarItem) -> Void)?
    var onActivateApp: ((DiscoveredMenuBarItem) -> Void)?
    var onHoverItemChanged: ((GlideBarTileModel?, CGRect?) -> Void)?
    var onRequestAccessibility: (() -> Void)?
    var onShowAllItems: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onQuitApp: (() -> Void)?
    var onRequestDismiss: (() -> Void)?
    var onPromoteToExpanded: (() -> Void)?

    private let metrics: BarLayoutMetrics
    private let inlineTileSpacing: CGFloat = 0
    private var settings: BarGlideSettings = BarGlideSettings()
    private var contentState: GlideBarContentState = .empty(totalVisibleCount: 0)
    private var tiles: [GlideBarTileModel] = []
    private var tileOffsetsX: [CGFloat] = []
    private var cachedContentWidth: CGFloat = 0
    private var isInlineInMenuBar: Bool = true
    private var backdropImage: NSImage?
    private var backdropIsDark: Bool = true

    private var physics = ScrollPhysicsEngine()
    private var displayLink: CADisplayLink?
    private let displayLinkProxy = StripDisplayLinkProxy()
    private var lastDisplayTimestamp: CFTimeInterval = 0
    private var continuousGestureIdleTask: Task<Void, Never>?

    private var trackingAreaRef: NSTrackingArea?
    private var hoveredIndex: Int?
    private var pressedIndex: Int?
    private var selectedItemID: MenuBarItemID?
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
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        backdropCapture: MenuBarBackdropCapture?,
        resetScroll: Bool
    ) {
        self.contentState = state
        self.settings = settings
        self.isInlineInMenuBar = isInlineInMenuBar
        if let backdropCapture {
            self.backdropImage = NSImage(cgImage: backdropCapture.cgImage, size: backdropCapture.logicalPointSize)
            self.backdropIsDark = backdropCapture.isDark
        } else {
            self.backdropImage = nil
            self.backdropIsDark = true
        }

        switch state {
        case .items(let newTiles):
            self.tiles = newTiles
        case .empty, .missingAccessibility:
            self.tiles = []
        }

        rebuildTilePositions()
        recalculateMaxScrollOffset()

        if resetScroll {
            // Start aligned to the right-most icons (closest to the notch, matching macOS 27's native layout)
            // when scrollable so the user immediately sees the exact same icons they expect and can scroll left/right.
            let initialOffset = isInlineInMenuBar ? physics.maxOffset : 0
            physics.jump(to: initialOffset)
            hoveredIndex = nil
            pressedIndex = nil
            selectedItemID = nil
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

        if physics.isTrackingGesture {
            scheduleContinuousGestureIdleEnd()
        } else {
            continuousGestureIdleTask?.cancel()
            continuousGestureIdleTask = nil
        }

        if physics.needsAnimationTick {
            startDisplayLinkIfNeeded()
        } else {
            stopDisplayLink()
        }
    }

    private func scheduleContinuousGestureIdleEnd() {
        continuousGestureIdleTask?.cancel()
        continuousGestureIdleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self else { return }
            guard self.physics.isTrackingGesture else { return }
            self.physics.apply(.gestureEnded)
            self.needsDisplay = true
            if self.physics.needsAnimationTick {
                self.startDisplayLinkIfNeeded()
            }
        }
    }

    func setSelectedItemID(_ id: MenuBarItemID?) {
        guard selectedItemID != id else { return }
        selectedItemID = id
        needsDisplay = true
    }

    func stopAnimations() {
        continuousGestureIdleTask?.cancel()
        continuousGestureIdleTask = nil
        stopDisplayLink()
        resetDragState()
        pressedIndex = nil
        selectedItemID = nil
        hoveredIndex = nil
        isActionButtonHovered = false
    }

    // MARK: - Scroll, Click & Mouse-Drag Panning Events

    override func scrollWheel(with event: NSEvent) {
        var deltaX = event.scrollingDeltaX
        var deltaY = event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas {
            let scaledFixedX = event.deltaX * 10.0
            let scaledFixedY = event.deltaY * 10.0
            if abs(scaledFixedX) > abs(deltaX) {
                deltaX = scaledFixedX
            }
            if abs(scaledFixedY) > abs(deltaY) {
                deltaY = scaledFixedY
            }
        }
        if event.modifierFlags.contains(.shift) && abs(deltaX) < 0.001 && abs(deltaY) > 0.001 {
            deltaX = deltaY
            deltaY = 0
        }

        let sample = ScrollWheelSample(
            deltaX: deltaX,
            deltaY: deltaY,
            isContinuous: event.hasPreciseScrollingDeltas,
            isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
            phase: ScrollGesturePhase(rawEventPhase: event.phase.rawValue),
            momentumPhase: ScrollGesturePhase(rawEventPhase: event.momentumPhase.rawValue)
        )
        if ScrollInputMapper.shouldRevealBar(for: sample, settings: settings) {
            onPromoteToExpanded?()
        }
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
            onPromoteToExpanded?()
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

        let clickedTileRect = tileFrame(at: releasedIndex)
        if event.modifierFlags.contains(.option) {
            onSecondarySelectItem?(tiles[releasedIndex].classified, clickedTileRect)
        } else {
            onSelectItem?(tiles[releasedIndex].classified, clickedTileRect)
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
                onSelectItem?(tiles[index].classified, tileFrame(at: index))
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
        onSelectItem?(item, resolvedTileFrame(for: item.id))
    }

    @objc private func contextOpenSecondary(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? ClassifiedMenuBarItem else { return }
        onSecondarySelectItem?(item, resolvedTileFrame(for: item.id))
    }

    private func resolvedTileFrame(for id: MenuBarItemID) -> CGRect {
        if let index = tiles.firstIndex(where: { $0.id == id }) {
            return tileFrame(at: index)
        }
        return CGRect(x: bounds.midX - 16, y: 0, width: 32, height: bounds.height)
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

    // MARK: - Variable-Width Native Layout & Hit Testing

    private func rebuildTilePositions() {
        var origins: [CGFloat] = []
        origins.reserveCapacity(tiles.count)
        var cursor = metrics.horizontalPadding
        for (idx, tile) in tiles.enumerated() {
            origins.append(cursor)
            cursor += tile.naturalTileWidth
            if idx + 1 < tiles.count {
                cursor += inlineTileSpacing
            }
        }
        tileOffsetsX = origins
        cachedContentWidth = tiles.isEmpty ? metrics.emptyStateWidth : (cursor + metrics.horizontalPadding)
    }

    private func recalculateMaxScrollOffset() {
        let maxOffset = max(0, cachedContentWidth - bounds.width)
        physics.updateMaxOffset(maxOffset)
    }

    /// Aligns non-scrollable inline icons flush toward the notch on the right (matching macOS 27's native layout).
    private var nonScrollableLeadingInset: CGFloat {
        guard isInlineInMenuBar, physics.maxOffset <= 0.5 else { return 0 }
        return max(0, (bounds.width - cachedContentWidth).rounded())
    }

    private func tileFrame(at index: Int) -> CGRect {
        guard tiles.indices.contains(index), tileOffsetsX.indices.contains(index) else {
            return .zero
        }
        let tile = tiles[index]
        let x = nonScrollableLeadingInset + tileOffsetsX[index] - physics.currentOffset
        let tileHeight = isInlineInMenuBar ? bounds.height : min(metrics.tileHeight, max(20, bounds.height - 4))
        let y = ((bounds.height - tileHeight) * 0.5).rounded()
        return CGRect(x: x, y: y, width: tile.naturalTileWidth, height: tileHeight)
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

        let contentX = tileOffsetsX[next]
        physics.revealRange(minX: contentX, maxX: contentX + tiles[next].naturalTileWidth, viewportWidth: bounds.width)
        if physics.needsAnimationTick {
            startDisplayLinkIfNeeded()
        }
        onHoverItemChanged?(tiles[next], tileFrame(at: next))
        needsDisplay = true
    }

    // MARK: - Pixel-Exact Drawing

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // Draw the pixel-exact 1:1 Retina wallpaper/menubar backdrop strip behind our scrolling icons.
        // Never draw an opaque solid white rectangle!
        if isInlineInMenuBar, let backdropImage {
            backdropImage.draw(
                in: bounds,
                from: .zero,
                operation: .copy,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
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

        let needsLeadingFade = physics.maxOffset > 0.5 && physics.currentOffset > 1.0
        let needsTrailingFade = physics.maxOffset > 0.5 && physics.currentOffset < physics.maxOffset - 1.0
        let usesEdgeMask = needsLeadingFade || needsTrailingFade

        if usesEdgeMask {
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }

        let highlightBaseColor: NSColor = backdropIsDark ? .white : .black
        let templateTintColor: NSColor = backdropIsDark ? .white : .black

        for index in tiles.indices {
            let rect = tileFrame(at: index)
            if rect.maxX < -4 { continue }
            if rect.minX > bounds.width + 4 { break }

            let tile = tiles[index]
            let isHovered = hoveredIndex == index && !isDraggingStrip
            let isPressed = pressedIndex == index && !isDraggingStrip
            let isSelected = selectedItemID == tile.id
            let isFocused = keyboardFocusedIndex == index

            if isPressed || isSelected || isHovered || isFocused {
                let highlightInsetY: CGFloat = isInlineInMenuBar ? 4 : 1
                let highlightPath = NSBezierPath(
                    roundedRect: rect.insetBy(dx: 1, dy: highlightInsetY),
                    xRadius: 5,
                    yRadius: 5
                )
                if isPressed || isSelected {
                    highlightBaseColor.withAlphaComponent(0.22).setFill()
                } else if isFocused {
                    NSColor.controlAccentColor.withAlphaComponent(0.28).setFill()
                } else {
                    highlightBaseColor.withAlphaComponent(0.12).setFill()
                }
                highlightPath.fill()
            }

            let sourceSize = tile.image.size
            let drawSize: CGSize
            if tile.isLiveCapture && sourceSize.width > 0 && sourceSize.height > 0 {
                // Draw live-captured MenuBarAgent Retina icons at their EXACT 1:1 native size (never artificially shrunk!).
                let heightLimit = bounds.height
                let scale = sourceSize.height > heightLimit ? (heightLimit / sourceSize.height) : 1.0
                drawSize = CGSize(
                    width: (sourceSize.width * scale).rounded(),
                    height: (sourceSize.height * scale).rounded()
                )
            } else if tile.isTemplate && sourceSize.width > 0 && sourceSize.height > 0 {
                // Render authentic monochrome menu bar template badges (e.g. `[DE]`, `↑ 37`, `34W/71°`, bundle status glyphs)
                // at their natural 1:1 width without clamping wide text readouts down to 20pt.
                let maxWidth = max(22, rect.width - 4)
                let maxHeight = min(22, max(14, bounds.height - 6))
                let scale = min(maxWidth / sourceSize.width, maxHeight / sourceSize.height, 1.0)
                drawSize = CGSize(
                    width: max(12, (sourceSize.width * scale).rounded()),
                    height: max(12, (sourceSize.height * scale).rounded())
                )
            } else if sourceSize.width > 0 && sourceSize.height > 0 {
                let maxSide: CGFloat = 20
                let scale = min(maxSide / sourceSize.width, (bounds.height - 6) / sourceSize.height, 1.0)
                drawSize = CGSize(
                    width: max(14, (sourceSize.width * scale).rounded()),
                    height: max(14, (sourceSize.height * scale).rounded())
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
                    color: templateTintColor.withAlphaComponent(isPressed ? 0.78 : 0.96),
                    context: context
                )
            } else {
                context.saveGState()
                context.interpolationQuality = .high
                tile.image.draw(
                    in: iconRect,
                    from: .zero,
                    operation: .sourceOver,
                    fraction: isPressed ? 0.80 : 1.0,
                    respectFlipped: true,
                    hints: nil
                )
                context.restoreGState()
            }
        }

        // Dissolve icons seamlessly into the real wallpaper at the edges using alpha masking (zero solid-color smear).
        if usesEdgeMask {
            let fadeWidth: CGFloat = 16
            if needsLeadingFade {
                applyEdgeAlphaMask(
                    in: context,
                    rect: CGRect(x: 0, y: 0, width: fadeWidth, height: bounds.height),
                    transparentAtStart: true
                )
            }
            if needsTrailingFade {
                applyEdgeAlphaMask(
                    in: context,
                    rect: CGRect(x: bounds.width - fadeWidth, y: 0, width: fadeWidth, height: bounds.height),
                    transparentAtStart: false
                )
            }
            context.endTransparencyLayer()
        }

        // Scrollbar remains off by default; only drawn if user explicitly enables it in Settings.
        if physics.maxOffset > 0.5 && settings.showScrollIndicator {
            drawScrollIndicatorThumb()
        }
    }

    private func applyEdgeAlphaMask(
        in context: CGContext,
        rect: CGRect,
        transparentAtStart: Bool
    ) {
        let clear = CGColor(red: 0, green: 0, blue: 0, alpha: 0)
        let opaque = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        let colors = (transparentAtStart ? [clear, opaque] : [opaque, clear]) as CFArray
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0, 1]
        ) else {
            return
        }

        context.saveGState()
        context.clip(to: rect)
        context.setBlendMode(.destinationIn)
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.minX, y: rect.midY),
            end: CGPoint(x: rect.maxX, y: rect.midY),
            options: []
        )
        context.restoreGState()
    }

    private func drawScrollIndicatorThumb() {
        let trackInset: CGFloat = 12
        let trackWidth = max(24, bounds.width - trackInset * 2)
        let contentWidth = max(bounds.width, cachedContentWidth)
        let thumbWidth = max(22, trackWidth * (bounds.width / contentWidth))
        let travel = max(0, trackWidth - thumbWidth)
        let thumbX = trackInset + travel * physics.normalizedProgress
        let thumbRect = CGRect(x: thumbX, y: bounds.height - 3.0, width: thumbWidth, height: 1.8)

        let thumbColor: NSColor = backdropIsDark ? .white : .black
        thumbColor.withAlphaComponent(0.32).setFill()
        NSBezierPath(roundedRect: thumbRect, xRadius: 1, yRadius: 1).fill()
    }

    private func drawInlineStatus(symbol: String, message: String, buttonTitle: String) {
        let padding: CGFloat = 10
        let iconSize: CGFloat = 14
        let fgColor: NSColor = backdropIsDark ? .white.withAlphaComponent(0.88) : .labelColor

        if let context = NSGraphicsContext.current?.cgContext,
           let symbolImage = NSImage(systemSymbolName: symbol, accessibilityDescription: message) {
            let iconRect = CGRect(x: padding, y: bounds.midY - iconSize * 0.5, width: iconSize, height: iconSize)
            drawTintedTemplateImage(symbolImage, in: iconRect, color: fgColor, context: context)
        }

        let buttonFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let buttonAttrs: [NSAttributedString.Key: Any] = [
            .font: buttonFont,
            .foregroundColor: fgColor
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

        let pillBase: NSColor = backdropIsDark ? .white : .black
        let buttonPath = NSBezierPath(roundedRect: buttonRect, xRadius: 5, yRadius: 5)
        pillBase.withAlphaComponent(isActionButtonHovered ? 0.24 : 0.14).setFill()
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
            .foregroundColor: fgColor,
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
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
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
