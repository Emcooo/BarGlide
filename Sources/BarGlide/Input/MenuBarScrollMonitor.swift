import AppKit
@preconcurrency import ApplicationServices
import BarGlideCore
import CoreGraphics
import Foundation
import OSLog

/// Status of the global menu bar `CGEventTap`.
enum ScrollMonitorStatus: Equatable, Sendable {
    case inactive
    case active
    case missingPermission
    case failedToCreateTap
}

/// Event delivered to `@MainActor` when the user scrolls in the top menu bar trigger zone.
struct MenuBarScrollTriggerEvent: Sendable {
    let sample: ScrollWheelSample
    let displayID: UInt32
    let cgLocation: CGPoint
}

/// Pass-through notification delivered when the user clicks inside the top menu bar
/// (used to detect toggling of macOS 27's native `menu-bar-overflow-indicator` `«` button).
struct MenuBarClickEvent: Sendable {
    let displayID: UInt32
    let cgLocation: CGPoint
}

/// Thread-safe bridge passed via `userInfo` into the C `CGEventTap` callback.
private final class ScrollTapBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var geometries: [ScreenMenuBarGeometry] = []
    private var settings: BarGlideSettings = BarGlideSettings()
    private var isBarOpen: Bool = false
    private var barCGFrame: CGRect?
    private var machPort: CFMachPort?
    private let onScrollTrigger: @Sendable (MenuBarScrollTriggerEvent) -> Void
    private let onMenuBarClick: @Sendable (MenuBarClickEvent) -> Void

    init(
        onScrollTrigger: @escaping @Sendable (MenuBarScrollTriggerEvent) -> Void,
        onMenuBarClick: @escaping @Sendable (MenuBarClickEvent) -> Void
    ) {
        self.onScrollTrigger = onScrollTrigger
        self.onMenuBarClick = onMenuBarClick
    }

    func setMachPort(_ port: CFMachPort?) {
        lock.lock()
        machPort = port
        lock.unlock()
    }

    func update(
        geometries: [ScreenMenuBarGeometry],
        settings: BarGlideSettings,
        isBarOpen: Bool,
        barCGFrame: CGRect?
    ) {
        lock.lock()
        self.geometries = geometries
        self.settings = settings
        self.isBarOpen = isBarOpen
        self.barCGFrame = barCGFrame
        lock.unlock()
    }

    func handleTapEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let port = machPort
            lock.unlock()
            if let port {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let location = event.location

        lock.lock()
        let activeGeometries = geometries
        let currentSettings = settings
        let currentlyOpen = isBarOpen
        let openBarFrame = barCGFrame
        lock.unlock()

        // 1. Pass-through click observation on the top menu bar row so BarGlide attaches seamlessly
        //    whenever the user clicks Apple's native `«` (`menu-bar-overflow-indicator`) button.
        if type == .leftMouseUp {
            if currentSettings.attachToNativeOverflow {
                if let openBarFrame, currentlyOpen, openBarFrame.contains(location) {
                    return Unmanaged.passUnretained(event)
                }
                if let matched = activeGeometries.first(where: { $0.cgMenuBarRect.contains(location) }) {
                    onMenuBarClick(MenuBarClickEvent(displayID: matched.displayID, cgLocation: location))
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .scrollWheel else {
            return Unmanaged.passUnretained(event)
        }

        // Handle scroll events directly over BarGlide's open strip inside the CGEventTap as well:
        // on multi-display macOS setups, WindowServer does not reliably deliver `NSEvent.scrollWheel`
        // to a non-key `.nonactivatingPanel` sitting on an inactive secondary display.
        if currentlyOpen, let openBarFrame, openBarFrame.insetBy(dx: -4, dy: -4).contains(location) {
            let sample = Self.extractSample(from: event)
            let displayID = activeGeometries.first(where: { $0.cgScreenFrame.contains(location) })?.displayID
                ?? activeGeometries.first?.displayID
                ?? 0
            onScrollTrigger(
                MenuBarScrollTriggerEvent(
                    sample: sample,
                    displayID: displayID,
                    cgLocation: location
                )
            )
            return nil
        }

        guard currentSettings.enableMenuBarScrollTrigger else {
            return Unmanaged.passUnretained(event)
        }

        guard let matchedGeometry = activeGeometries.first(where: { $0.containsScrollTrigger(cgPoint: location) }) else {
            return Unmanaged.passUnretained(event)
        }

        let sample = Self.extractSample(from: event)

        if !currentlyOpen && !ScrollInputMapper.shouldRevealBar(for: sample, settings: currentSettings) {
            return Unmanaged.passUnretained(event)
        }

        onScrollTrigger(
            MenuBarScrollTriggerEvent(
                sample: sample,
                displayID: matchedGeometry.displayID,
                cgLocation: location
            )
        )

        // Consume scroll events inside the menu bar so windows underneath do not scroll unintentionally.
        return nil
    }

    private static func extractSample(from event: CGEvent) -> ScrollWheelSample {
        let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0

        let pointY = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        let pointX = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
        let fixedY = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let fixedX = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
        let lineY = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        let lineX = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))

        var deltaY: CGFloat
        var deltaX: CGFloat
        if isContinuous {
            // Logi Options+ thumb-wheel horizontal scrolling (`CUSTOM_HORIZONTAL_SCROLL`) divides pixel
            // deltas by 10 into `FixedPtDeltaAxis2` and truncates integer `PointDeltaAxis2` to 0 for `< 10px`
            // ticks; scaling `fixed * 10` recovers exact sub-pixel points while preserving 1:1 Trackpad deltas.
            let scaledFixedY = fixedY * 10.0
            let scaledFixedX = fixedX * 10.0
            deltaY = CGFloat(
                abs(scaledFixedY) > abs(pointY) ? scaledFixedY : (abs(pointY) > 0.001 ? pointY : lineY * 10.0)
            )
            deltaX = CGFloat(
                abs(scaledFixedX) > abs(pointX) ? scaledFixedX : (abs(pointX) > 0.001 ? pointX : lineX * 10.0)
            )
        } else {
            deltaY = CGFloat(abs(fixedY) > 0.001 ? fixedY : lineY)
            deltaX = CGFloat(abs(fixedX) > 0.001 ? fixedX : lineX)
        }

        // Support standard macOS `Shift + Vertical Scroll` -> horizontal scrolling.
        if event.flags.contains(.maskShift) && abs(deltaX) < 0.001 && abs(deltaY) > 0.001 {
            deltaX = deltaY
            deltaY = 0
        }

        let rawPhase = UInt(max(0, event.getIntegerValueField(.scrollWheelEventScrollPhase)))
        let rawMomentum = UInt(max(0, event.getIntegerValueField(.scrollWheelEventMomentumPhase)))

        return ScrollWheelSample(
            deltaX: deltaX,
            deltaY: deltaY,
            isContinuous: isContinuous,
            isDirectionInvertedFromDevice: true,
            phase: ScrollGesturePhase(rawEventPhase: rawPhase),
            momentumPhase: ScrollGesturePhase(rawEventPhase: rawMomentum)
        )
    }
}

/// Low-overhead `CGEventTap` monitoring `.scrollWheel` and pass-through `.leftMouseUp` on the menu bar row
/// so BarGlide attaches natively to macOS 27's `«` overflow button AND supports direct menu-bar scrolling.
@MainActor
final class MenuBarScrollMonitor {
    private let logger = Logger(subsystem: "com.emcooo.barglide", category: "MenuBarScrollMonitor")

    private(set) var status: ScrollMonitorStatus = .inactive

    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var retainedBridge: Unmanaged<ScrollTapBridge>?
    private var bridge: ScrollTapBridge?

    private let onScrollTrigger: @MainActor (MenuBarScrollTriggerEvent) -> Void
    private let onMenuBarClick: @MainActor (MenuBarClickEvent) -> Void

    init(
        onScrollTrigger: @escaping @MainActor (MenuBarScrollTriggerEvent) -> Void,
        onMenuBarClick: @escaping @MainActor (MenuBarClickEvent) -> Void
    ) {
        self.onScrollTrigger = onScrollTrigger
        self.onMenuBarClick = onMenuBarClick
    }

    func updateContext(
        geometries: [ScreenMenuBarGeometry],
        settings: BarGlideSettings,
        isBarOpen: Bool,
        barCGFrame: CGRect?
    ) {
        bridge?.update(
            geometries: geometries,
            settings: settings,
            isBarOpen: isBarOpen,
            barCGFrame: barCGFrame
        )
    }

    @discardableResult
    func start(
        geometries: [ScreenMenuBarGeometry],
        settings: BarGlideSettings,
        isBarOpen: Bool,
        barCGFrame: CGRect?
    ) -> ScrollMonitorStatus {
        stop()

        guard AXIsProcessTrusted() else {
            status = .missingPermission
            return status
        }

        let scrollHandler = onScrollTrigger
        let clickHandler = onMenuBarClick

        let tapBridge = ScrollTapBridge(
            onScrollTrigger: { triggerEvent in
                Task { @MainActor in
                    scrollHandler(triggerEvent)
                }
            },
            onMenuBarClick: { clickEvent in
                Task { @MainActor in
                    clickHandler(clickEvent)
                }
            }
        )
        tapBridge.update(
            geometries: geometries,
            settings: settings,
            isBarOpen: isBarOpen,
            barCGFrame: barCGFrame
        )

        let unmanagedBridge = Unmanaged.passRetained(tapBridge)
        let eventMask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
            | CGEventMask(1 << CGEventType.leftMouseUp.rawValue)

        let callback: CGEventTapCallBack = { proxy, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let bridge = Unmanaged<ScrollTapBridge>.fromOpaque(userInfo).takeUnretainedValue()
            return bridge.handleTapEvent(proxy: proxy, type: type, event: event)
        }

        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: unmanagedBridge.toOpaque()
        ) else {
            unmanagedBridge.release()
            status = .failedToCreateTap
            logger.error("Failed to create CGEventTap for menu bar events.")
            return status
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            unmanagedBridge.release()
            status = .failedToCreateTap
            return status
        }

        tapBridge.setMachPort(port)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)

        self.bridge = tapBridge
        self.retainedBridge = unmanagedBridge
        self.machPort = port
        self.runLoopSource = source
        self.status = .active
        return status
    }

    func stop() {
        if let port = machPort {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            machPort = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        bridge?.setMachPort(nil)
        bridge = nil
        if let retained = retainedBridge {
            retained.release()
            retainedBridge = nil
        }
        status = .inactive
    }
}
