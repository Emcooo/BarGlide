import AppKit
@preconcurrency import ApplicationServices
import BarGlideCore
import CoreGraphics
import Foundation
import OSLog

/// Status of the global menu bar scroll `CGEventTap`.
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

/// Thread-safe bridge passed via `userInfo` into the C `CGEventTap` callback.
/// Uses `NSLock` to avoid any AppKit calls or Swift concurrency violations inside the event tap callback.
private final class ScrollTapBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var geometries: [ScreenMenuBarGeometry] = []
    private var settings: BarGlideSettings = BarGlideSettings()
    private var isBarOpen: Bool = false
    private var barCGFrame: CGRect?
    private var machPort: CFMachPort?
    private let onScrollTrigger: @Sendable (MenuBarScrollTriggerEvent) -> Void

    init(onScrollTrigger: @escaping @Sendable (MenuBarScrollTriggerEvent) -> Void) {
        self.onScrollTrigger = onScrollTrigger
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

        guard type == .scrollWheel else {
            return Unmanaged.passUnretained(event)
        }

        let location = event.location

        lock.lock()
        let activeGeometries = geometries
        let currentSettings = settings
        let currentlyOpen = isBarOpen
        let openBarFrame = barCGFrame
        lock.unlock()

        // If the pointer is directly over the open BarGlide strip, let `GlideBarStripView.scrollWheel(with:)` handle it natively.
        if currentlyOpen, let openBarFrame, openBarFrame.contains(location) {
            return Unmanaged.passUnretained(event)
        }

        guard currentSettings.enableMenuBarScrollTrigger else {
            return Unmanaged.passUnretained(event)
        }

        guard let matchedGeometry = activeGeometries.first(where: { $0.containsScrollTrigger(cgPoint: location) }) else {
            return Unmanaged.passUnretained(event)
        }

        let sample = Self.extractSample(from: event)

        // When closed, require an intentional scroll impulse (never residual momentum from an app window below).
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

        // Swallow the scroll event so scrolling in the menu bar does not accidentally scroll windows underneath.
        return nil
    }

    private static func extractSample(from event: CGEvent) -> ScrollWheelSample {
        let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0

        let deltaY: CGFloat
        let deltaX: CGFloat
        if isContinuous {
            deltaY = CGFloat(event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1))
            deltaX = CGFloat(event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2))
        } else {
            let fixedY = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
            let fixedX = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
            let lineY = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
            let lineX = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
            deltaY = CGFloat(abs(fixedY) > 0.001 ? fixedY : lineY)
            deltaX = CGFloat(abs(fixedX) > 0.001 ? fixedX : lineX)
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

/// Low-overhead `CGEventTap` monitoring ONLY `.scrollWheel` events in the top menu bar zone
/// so users can reveal and horizontally glide through hidden icons directly from the menu bar.
@MainActor
final class MenuBarScrollMonitor {
    private let logger = Logger(subsystem: "com.emcooo.barglide", category: "MenuBarScrollMonitor")

    private(set) var status: ScrollMonitorStatus = .inactive

    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var retainedBridge: Unmanaged<ScrollTapBridge>?
    private var bridge: ScrollTapBridge?

    private let onScrollTrigger: @MainActor (MenuBarScrollTriggerEvent) -> Void

    init(onScrollTrigger: @escaping @MainActor (MenuBarScrollTriggerEvent) -> Void) {
        self.onScrollTrigger = onScrollTrigger
    }

    deinit {
        // Explicit stop() should be called on @MainActor during teardown;
        // defensive cleanup in case deinit runs while stopped.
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

        let callbackHandler = onScrollTrigger
        let tapBridge = ScrollTapBridge { triggerEvent in
            Task { @MainActor in
                callbackHandler(triggerEvent)
            }
        }
        tapBridge.update(
            geometries: geometries,
            settings: settings,
            isBarOpen: isBarOpen,
            barCGFrame: barCGFrame
        )

        let unmanagedBridge = Unmanaged.passRetained(tapBridge)
        let eventMask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)

        let callback: CGEventTapCallBack = { proxy, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let bridge = Unmanaged<ScrollTapBridge>.fromOpaque(userInfo).takeUnretainedValue()
            return bridge.handleTapEvent(proxy: proxy, type: type, event: event)
        }

        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: unmanagedBridge.toOpaque()
        ) else {
            unmanagedBridge.release()
            status = .failedToCreateTap
            logger.error("Failed to create CGEventTap for menu bar scroll events.")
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
