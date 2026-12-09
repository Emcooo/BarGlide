import AppKit
import BarGlideCore
import CoreGraphics
import Foundation
import OSLog
import ScreenCaptureKit

/// Sendable icon snapshot captured from `com.apple.MenuBarAgent` via `ScreenCaptureKit`.
struct CapturedIconPayload: Sendable {
    let cgImage: CGImage
    let logicalPointSize: CGSize
    let capturedAt: Date
}

/// Target descriptor passed into `MenuBarCaptureService` so all capture work stays Sendable.
struct IconCaptureRequest: Sendable {
    let displayCGFrame: CGRect
    let backingScaleFactor: CGFloat
    let items: [ClassifiedMenuBarItem]
}

/// Captures Retina icon slices from macOS 27's `com.apple.MenuBarAgent` window using
/// `ScreenCaptureKit` (`SCScreenshotManager.captureImage`).
///
/// Key safeguards:
/// - Serialized in-flight capture inside an `actor` so rapid opens never pile up XPC requests to `replayd`.
/// - Hard timeout guard so a stalled ScreenCaptureKit call never blocks the UI.
/// - Preserves last-known good Retina crops in memory so overflowed items still show crisp icons when collapsed.
/// - Skips completely transparent/blank crops and degrades gracefully when Screen Recording is not granted.
actor MenuBarCaptureService {
    private let logger = Logger(subsystem: "com.emcooo.barglide", category: "MenuBarCaptureService")
    private var iconCache: [MenuBarItemID: CapturedIconPayload] = [:]
    private var inFlightTask: Task<[MenuBarItemID: CapturedIconPayload], Never>?
    private let captureTimeoutSeconds: Double = 2.2

    /// Returns cached captures immediately while triggering a single coalesced ScreenCaptureKit capture if permitted.
    func captureIcons(for request: IconCaptureRequest) async -> [MenuBarItemID: CapturedIconPayload] {
        guard CGPreflightScreenCaptureAccess() else {
            return cachedIcons(for: request.items)
        }

        let capturableItems = request.items.filter { $0.isCapturableOnBar }
        guard !capturableItems.isEmpty else {
            return cachedIcons(for: request.items)
        }

        if let existing = inFlightTask {
            let latest = await existing.value
            return mergeWithCache(latest, requestedItems: request.items)
        }

        let task = Task<[MenuBarItemID: CapturedIconPayload], Never> { [captureTimeoutSeconds, logger] in
            let windowCapture = await Self.captureMenuBarWindowWithTimeout(
                displayCGFrame: request.displayCGFrame,
                scaleFactor: request.backingScaleFactor,
                timeoutSeconds: captureTimeoutSeconds,
                logger: logger
            )

            guard let windowCapture else {
                return [:]
            }

            let pixelSize = CGSize(
                width: CGFloat(windowCapture.image.width),
                height: CGFloat(windowCapture.image.height)
            )
            let now = Date()
            var freshlyCaptured: [MenuBarItemID: CapturedIconPayload] = [:]

            for classified in capturableItems {
                guard let crop = IconCropCalculator.cropRect(
                    itemCGFrame: classified.item.cgFrame,
                    windowCGFrame: windowCapture.windowFrame,
                    imagePixelSize: pixelSize
                ) else {
                    continue
                }
                guard let croppedCG = windowCapture.image.cropping(to: crop.pixelRect) else {
                    continue
                }
                if Self.hasVisibleNonTransparentPixels(croppedCG) {
                    freshlyCaptured[classified.id] = CapturedIconPayload(
                        cgImage: croppedCG,
                        logicalPointSize: crop.logicalPointSize,
                        capturedAt: now
                    )
                }
            }
            return freshlyCaptured
        }

        inFlightTask = task
        let fresh = await task.value
        inFlightTask = nil

        for (id, payload) in fresh {
            iconCache[id] = payload
        }
        return cachedIcons(for: request.items)
    }

    func cachedIcons(for items: [ClassifiedMenuBarItem]) -> [MenuBarItemID: CapturedIconPayload] {
        var result: [MenuBarItemID: CapturedIconPayload] = [:]
        for item in items {
            if let cached = iconCache[item.id] {
                result[item.id] = cached
            }
        }
        return result
    }

    func clearCache() {
        iconCache.removeAll()
    }

    private func mergeWithCache(
        _ fresh: [MenuBarItemID: CapturedIconPayload],
        requestedItems: [ClassifiedMenuBarItem]
    ) -> [MenuBarItemID: CapturedIconPayload] {
        for (id, payload) in fresh {
            iconCache[id] = payload
        }
        return cachedIcons(for: requestedItems)
    }

    // MARK: - Nonisolated ScreenCaptureKit Capture

    private struct WindowCaptureOutput: Sendable {
        let image: CGImage
        let windowFrame: CGRect
    }

    private nonisolated static func captureMenuBarWindowWithTimeout(
        displayCGFrame: CGRect,
        scaleFactor: CGFloat,
        timeoutSeconds: Double,
        logger: Logger
    ) async -> WindowCaptureOutput? {
        await withTaskGroup(of: WindowCaptureOutput?.self, returning: WindowCaptureOutput?.self) { group in
            group.addTask {
                do {
                    return try await captureMenuBarAgentWindow(
                        displayCGFrame: displayCGFrame,
                        scaleFactor: scaleFactor
                    )
                } catch {
                    logger.debug("ScreenCaptureKit MenuBarAgent capture failed: \(error.localizedDescription, privacy: .public)")
                    return nil
                }
            }

            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                return nil
            }

            let firstResult = await group.next() ?? nil
            group.cancelAll()
            return firstResult
        }
    }

    private nonisolated static func captureMenuBarAgentWindow(
        displayCGFrame: CGRect,
        scaleFactor: CGFloat
    ) async throws -> WindowCaptureOutput? {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )

        let candidates = content.windows.filter { window in
            guard window.owningApplication?.bundleIdentifier == MenuBarAXService.menuBarAgentBundleID else {
                return false
            }
            let frame = window.frame
            guard frame.width >= 100, frame.height >= 16, frame.height <= 80 else {
                return false
            }
            return frame.intersects(displayCGFrame)
        }

        // Prefer layer 25 (verified on macOS 27.3), then layer 24, then widest matching window.
        let sorted = candidates.sorted { lhs, rhs in
            let lPriority = Self.layerPriority(lhs.windowLayer)
            let rPriority = Self.layerPriority(rhs.windowLayer)
            if lPriority != rPriority {
                return lPriority > rPriority
            }
            return lhs.frame.width > rhs.frame.width
        }

        guard let targetWindow = sorted.first else {
            return nil
        }

        let safeScale = max(1.0, scaleFactor)
        let filter = SCContentFilter(desktopIndependentWindow: targetWindow)
        let config = SCStreamConfiguration()
        config.width = max(2, Int((targetWindow.frame.width * safeScale).rounded()))
        config.height = max(2, Int((targetWindow.frame.height * safeScale).rounded()))
        config.showsCursor = false
        config.capturesAudio = false
        config.shouldBeOpaque = false
        config.ignoreShadowsSingleWindow = true
        config.captureResolution = .best
        config.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 0)

        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )
        return WindowCaptureOutput(image: cgImage, windowFrame: targetWindow.frame)
    }

    private nonisolated static func layerPriority(_ layer: Int) -> Int {
        switch layer {
        case 25: return 3
        case 24: return 2
        default: return 1
        }
    }

    /// Lightweight alpha scan to avoid caching completely invisible/blank slices.
    private nonisolated static func hasVisibleNonTransparentPixels(_ image: CGImage) -> Bool {
        let sampleWidth = min(image.width, 24)
        let sampleHeight = min(image.height, 24)
        guard sampleWidth > 0, sampleHeight > 0 else { return false }

        var pixels = [UInt8](repeating: 0, count: sampleWidth * sampleHeight * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixels,
            width: sampleWidth,
            height: sampleHeight,
            bitsPerComponent: 8,
            bytesPerRow: sampleWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return true
        }

        context.draw(image, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))
        for offset in stride(from: 3, to: pixels.count, by: 4) {
            if pixels[offset] > 12 {
                return true
            }
        }
        return false
    }
}

/// Builds crisp `NSImage` visuals on `@MainActor` using live `ScreenCaptureKit` captures
/// with clean fallbacks to app icons or SF Symbols when uncaptured.
@MainActor
enum MenuBarIconRenderer {
    static func image(
        for classified: ClassifiedMenuBarItem,
        capturedPayloads: [MenuBarItemID: CapturedIconPayload]
    ) -> (image: NSImage, isTemplate: Bool, isLiveCapture: Bool) {
        if let payload = capturedPayloads[classified.id] {
            let liveImage = NSImage(cgImage: payload.cgImage, size: payload.logicalPointSize)
            liveImage.isTemplate = false
            return (liveImage, false, true)
        }

        // Fallback 1: Known Apple system menu extra SF Symbol.
        if let symbolName = SystemItemSymbolMapper.symbolName(forIdentifier: classified.item.axIdentifier),
           let symbolImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: classified.item.displayName) {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            let configured = symbolImage.withSymbolConfiguration(config) ?? symbolImage
            configured.isTemplate = true
            return (configured, true, false)
        }

        // Fallback 2: Owning app's real application icon.
        if classified.item.ownerPID > 0,
           let runningApp = NSRunningApplication(processIdentifier: classified.item.ownerPID),
           let appIcon = runningApp.icon {
            let resized = appIcon.copy() as? NSImage ?? appIcon
            resized.size = NSSize(width: 18, height: 18)
            resized.isTemplate = false
            return (resized, false, false)
        }

        if let bundleID = classified.item.bundleIdentifier,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            icon.size = NSSize(width: 18, height: 18)
            icon.isTemplate = false
            return (icon, false, false)
        }

        // Fallback 3: Generic menu bar item SF Symbol.
        let fallback = NSImage(systemSymbolName: "app.dashed", accessibilityDescription: classified.item.displayName)
            ?? NSImage(size: NSSize(width: 18, height: 18))
        fallback.isTemplate = true
        return (fallback, true, false)
    }
}
