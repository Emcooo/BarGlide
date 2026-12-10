import AppKit
import BarGlideCore
import CoreGraphics
import Foundation

/// Bridges live `NSScreen` instances (including MacBook notches and external displays)
/// into pure `BarGlideCore` geometry structures.
@MainActor
enum ScreenGeometryProvider {
    /// Returns the height of the primary display (`frame.origin == .zero`), which defines
    /// the global CoreGraphics Y=0 origin across all displays.
    static func primaryDisplayHeight() -> CGFloat {
        let screens = NSScreen.screens
        if let primary = screens.first(where: { abs($0.frame.origin.x) < 0.5 && abs($0.frame.origin.y) < 0.5 }) {
            return primary.frame.height
        }
        return screens.first?.frame.height ?? 0
    }

    static func coordinateConverter() -> ScreenCoordinateConverter {
        ScreenCoordinateConverter(primaryDisplayHeight: primaryDisplayHeight())
    }

    static func displayID(for screen: NSScreen) -> UInt32 {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        if let number = screen.deviceDescription[key] as? NSNumber {
            return number.uint32Value
        }
        return 0
    }

    static func metrics(for screen: NSScreen) -> ScreenMetrics {
        ScreenMetrics(
            displayID: displayID(for: screen),
            localizedName: screen.localizedName,
            appKitFrame: screen.frame,
            appKitVisibleFrame: screen.visibleFrame,
            auxiliaryTopLeftArea: screen.auxiliaryTopLeftArea,
            auxiliaryTopRightArea: screen.auxiliaryTopRightArea,
            safeAreaTopInset: screen.safeAreaInsets.top,
            backingScaleFactor: screen.backingScaleFactor
        )
    }

    static func geometry(for screen: NSScreen) -> ScreenMenuBarGeometry {
        ScreenMenuBarGeometry(metrics: metrics(for: screen), converter: coordinateConverter())
    }

    static func allGeometries() -> [ScreenMenuBarGeometry] {
        let converter = coordinateConverter()
        return NSScreen.screens.map { screen in
            ScreenMenuBarGeometry(metrics: metrics(for: screen), converter: converter)
        }
    }

    static func geometry(forDisplayID targetDisplayID: UInt32) -> ScreenMenuBarGeometry? {
        allGeometries().first(where: { $0.displayID == targetDisplayID })
    }

    static func geometry(containingAppKitPoint point: CGPoint) -> ScreenMenuBarGeometry? {
        let converter = coordinateConverter()
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
            return ScreenMenuBarGeometry(metrics: metrics(for: screen), converter: converter)
        }
        return NSScreen.main.map { ScreenMenuBarGeometry(metrics: metrics(for: $0), converter: converter) }
            ?? NSScreen.screens.first.map { ScreenMenuBarGeometry(metrics: metrics(for: $0), converter: converter) }
    }

    static func geometry(containingCGPoint cgPoint: CGPoint) -> ScreenMenuBarGeometry? {
        let converter = coordinateConverter()
        let appKitPoint = converter.cgToAppKit(point: cgPoint)
        return geometry(containingAppKitPoint: appKitPoint)
    }

    /// Returns geometry for the screen currently under the mouse pointer, falling back to main/first screen.
    static func activeMouseScreenGeometry() -> ScreenMenuBarGeometry? {
        geometry(containingAppKitPoint: NSEvent.mouseLocation)
    }
}
