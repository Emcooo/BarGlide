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

/// Sampled opaque background color of macOS's menu bar backdrop window so the inline
/// left-of-notch scrollable strip blends seamlessly with zero icon ghosting underneath.
struct MenuBarBackdropSample: Equatable, Sendable {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat
    let isDark: Bool

    @MainActor
    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1.0)
    }
}

/// Combined result returned from a single coalesced ScreenCaptureKit pass.
struct MenuBarCaptureOutput: Sendable {
    let icons: [MenuBarItemID: CapturedIconPayload]
    let backdropSample: MenuBarBackdropSample?
}

/// Target descriptor passed into `MenuBarCaptureService` so all capture work stays Sendable.
struct IconCaptureRequest: Sendable {
    let displayCGFrame: CGRect
    let backingScaleFactor: CGFloat
    let items: [ClassifiedMenuBarItem]
}

/// Captures Retina icon slices from macOS 27's `com.apple.MenuBarAgent` window AND samples
/// the Window Server's menu bar backdrop RGB via `ScreenCaptureKit`.
actor MenuBarCaptureService {
    private let logger = Logger(subsystem: "com.emcooo.barglide", category: "MenuBarCaptureService")
    private var iconCache: [MenuBarItemID: CapturedIconPayload] = [:]
    private var lastBackdropSample: MenuBarBackdropSample?
    private var inFlightTask: Task<MenuBarCaptureOutput, Never>?
    private let captureTimeoutSeconds: Double = 2.2

    /// Returns cached captures immediately while triggering a single coalesced ScreenCaptureKit capture if permitted.
    func captureIconsAndBackdrop(for request: IconCaptureRequest) async -> MenuBarCaptureOutput {
        guard CGPreflightScreenCaptureAccess() else {
            return MenuBarCaptureOutput(
                icons: cachedIcons(for: request.items),
                backdropSample: lastBackdropSample
            )
        }

        if let existing = inFlightTask {
            let latest = await existing.value
            return mergeWithCache(latest, requestedItems: request.items)
        }

        let capturableItems = request.items.filter { $0.isCapturableOnBar }
        let task = Task<MenuBarCaptureOutput, Never> { [captureTimeoutSeconds, logger] in
            let windowCapture = await Self.captureWindowsWithTimeout(
                displayCGFrame: request.displayCGFrame,
                scaleFactor: request.backingScaleFactor,
                needsIcons: !capturableItems.isEmpty,
                timeoutSeconds: captureTimeoutSeconds,
                logger: logger
            )

            guard let windowCapture else {
                return MenuBarCaptureOutput(icons: [:], backdropSample: nil)
            }

            var freshlyCaptured: [MenuBarItemID: CapturedIconPayload] = [:]
            if let agentImage = windowCapture.agentImage, let agentFrame = windowCapture.agentFrame {
                let pixelSize = CGSize(
                    width: CGFloat(agentImage.width),
                    height: CGFloat(agentImage.height)
                )
                let now = Date()

                for classified in capturableItems {
                    guard let crop = IconCropCalculator.cropRect(
                        itemCGFrame: classified.item.cgFrame,
                        windowCGFrame: agentFrame,
                        imagePixelSize: pixelSize
                    ) else {
                        continue
                    }
                    guard let croppedCG = agentImage.cropping(to: crop.pixelRect) else {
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
            }

            return MenuBarCaptureOutput(
                icons: freshlyCaptured,
                backdropSample: windowCapture.backdropSample
            )
        }

        inFlightTask = task
        let fresh = await task.value
        inFlightTask = nil

        return mergeWithCache(fresh, requestedItems: request.items)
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

    func cachedBackdropSample() -> MenuBarBackdropSample? {
        lastBackdropSample
    }

    func clearCache() {
        iconCache.removeAll()
        lastBackdropSample = nil
    }

    private func mergeWithCache(
        _ fresh: MenuBarCaptureOutput,
        requestedItems: [ClassifiedMenuBarItem]
    ) -> MenuBarCaptureOutput {
        for (id, payload) in fresh.icons {
            iconCache[id] = payload
        }
        if let sample = fresh.backdropSample {
            lastBackdropSample = sample
        }
        return MenuBarCaptureOutput(
            icons: cachedIcons(for: requestedItems),
            backdropSample: lastBackdropSample
        )
    }

    // MARK: - Nonisolated ScreenCaptureKit Capture

    private struct WindowCaptureBundle: Sendable {
        let agentImage: CGImage?
        let agentFrame: CGRect?
        let backdropSample: MenuBarBackdropSample?
    }

    private nonisolated static func captureWindowsWithTimeout(
        displayCGFrame: CGRect,
        scaleFactor: CGFloat,
        needsIcons: Bool,
        timeoutSeconds: Double,
        logger: Logger
    ) async -> WindowCaptureBundle? {
        await withTaskGroup(of: WindowCaptureBundle?.self, returning: WindowCaptureBundle?.self) { group in
            group.addTask {
                do {
                    return try await captureAgentAndBackdrop(
                        displayCGFrame: displayCGFrame,
                        scaleFactor: scaleFactor,
                        needsIcons: needsIcons
                    )
                } catch {
                    logger.debug("ScreenCaptureKit capture failed: \(error.localizedDescription, privacy: .public)")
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

    private nonisolated static func captureAgentAndBackdrop(
        displayCGFrame: CGRect,
        scaleFactor: CGFloat,
        needsIcons: Bool
    ) async throws -> WindowCaptureBundle {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )

        var capturedAgentImage: CGImage?
        var capturedAgentFrame: CGRect?

        if needsIcons {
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

            let sorted = candidates.sorted { lhs, rhs in
                let lPriority = Self.layerPriority(lhs.windowLayer)
                let rPriority = Self.layerPriority(rhs.windowLayer)
                if lPriority != rPriority {
                    return lPriority > rPriority
                }
                return lhs.frame.width > rhs.frame.width
            }

            if let targetWindow = sorted.first {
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

                capturedAgentImage = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: config
                )
                capturedAgentFrame = targetWindow.frame
            }
        }

        // Sample the Window Server's Menubar backdrop window (no icons drawn on it) for a seamless opaque match.
        let backdropSample = await sampleMenubarBackdrop(from: content.windows, displayCGFrame: displayCGFrame)

        return WindowCaptureBundle(
            agentImage: capturedAgentImage,
            agentFrame: capturedAgentFrame,
            backdropSample: backdropSample
        )
    }

    private nonisolated static func sampleMenubarBackdrop(
        from windows: [SCWindow],
        displayCGFrame: CGRect
    ) async -> MenuBarBackdropSample? {
        let backdropWindow = windows.first { window in
            let frame = window.frame
            guard frame.width >= 200, frame.height >= 16, frame.height <= 64 else {
                return false
            }
            guard frame.intersects(displayCGFrame) else {
                return false
            }
            let title = window.title ?? ""
            let appName = window.owningApplication?.applicationName ?? ""
            return title == "Menubar" || (appName == "Window Server" && window.windowLayer == 24)
        }

        guard let backdropWindow else {
            return nil
        }

        let filter = SCContentFilter(desktopIndependentWindow: backdropWindow)
        let config = SCStreamConfiguration()
        config.width = 64
        config.height = 16
        config.showsCursor = false
        config.capturesAudio = false
        config.shouldBeOpaque = true
        config.ignoreShadowsSingleWindow = true

        guard let image = try? await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        ) else {
            return nil
        }

        return averageColorSample(from: image)
    }

    private nonisolated static func averageColorSample(from image: CGImage) -> MenuBarBackdropSample? {
        let width = min(image.width, 32)
        let height = min(image.height, 8)
        guard width > 0, height > 0 else { return nil }

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var rSum: Double = 0
        var gSum: Double = 0
        var bSum: Double = 0
        var count: Double = 0

        for idx in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = pixels[idx + 3]
            guard alpha > 200 else { continue }
            rSum += Double(pixels[idx]) / 255.0
            gSum += Double(pixels[idx + 1]) / 255.0
            bSum += Double(pixels[idx + 2]) / 255.0
            count += 1
        }

        guard count > 0 else { return nil }
        let r = CGFloat(rSum / count)
        let g = CGFloat(gSum / count)
        let b = CGFloat(bSum / count)
        // Rec. 709 relative luminance
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return MenuBarBackdropSample(red: r, green: g, blue: b, isDark: luminance < 0.5)
    }

    private nonisolated static func layerPriority(_ layer: Int) -> Int {
        switch layer {
        case 25: return 3
        case 24: return 2
        default: return 1
        }
    }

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

        if let symbolName = SystemItemSymbolMapper.symbolName(forIdentifier: classified.item.axIdentifier),
           let symbolImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: classified.item.displayName) {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            let configured = symbolImage.withSymbolConfiguration(config) ?? symbolImage
            configured.isTemplate = true
            return (configured, true, false)
        }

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

        let fallback = NSImage(systemSymbolName: "app.dashed", accessibilityDescription: classified.item.displayName)
            ?? NSImage(size: NSSize(width: 18, height: 18))
        fallback.isTemplate = true
        return (fallback, true, false)
    }
}
