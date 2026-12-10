import AppKit
import BarGlideCore
import CoreGraphics
import Foundation
import OSLog
import ScreenCaptureKit

/// Sendable 1:1 Retina icon snapshot captured from `com.apple.MenuBarAgent` via `ScreenCaptureKit`.
struct CapturedIconPayload: Sendable {
    let cgImage: CGImage
    let logicalPointSize: CGSize
    let capturedAt: Date
}

/// Pixel-exact 1:1 Retina capture of the user's actual desktop wallpaper & Liquid Glass menu bar
/// backdrop directly behind BarGlide's inline strip (with `MenuBarAgent` icons excluded).
/// Drawing this image behind the scrolling icons keeps the menu bar 100% visually unchanged.
struct MenuBarBackdropCapture: Sendable {
    let cgImage: CGImage
    let logicalPointSize: CGSize
    let stripCGFrame: CGRect
    let isDark: Bool
    let capturedAt: Date

    func matches(stripCGFrame target: CGRect) -> Bool {
        abs(stripCGFrame.minX - target.minX) <= 2
            && abs(stripCGFrame.minY - target.minY) <= 2
            && abs(stripCGFrame.width - target.width) <= 2
            && abs(stripCGFrame.height - target.height) <= 2
    }
}

/// Combined result returned from a single coalesced ScreenCaptureKit pass.
struct MenuBarCaptureOutput: Sendable {
    let icons: [MenuBarItemID: CapturedIconPayload]
    let backdropCapture: MenuBarBackdropCapture?
}

/// Target descriptor passed into `MenuBarCaptureService` so all capture work stays Sendable.
struct IconCaptureRequest: Sendable {
    let displayCGFrame: CGRect
    let stripCGFrame: CGRect?
    let backingScaleFactor: CGFloat
    let items: [ClassifiedMenuBarItem]
}

/// Captures 1:1 Retina icon slices from macOS 27's `com.apple.MenuBarAgent` window AND captures
/// the pixel-exact desktop wallpaper / Liquid Glass backdrop behind the inline scroll strip.
actor MenuBarCaptureService {
    private let logger = Logger(subsystem: "com.emcooo.barglide", category: "MenuBarCaptureService")
    private var iconCache: [MenuBarItemID: CapturedIconPayload] = [:]
    private var lastBackdropCapture: MenuBarBackdropCapture?
    private var inFlightTask: Task<MenuBarCaptureOutput, Never>?
    private let captureTimeoutSeconds: Double = 2.2

    /// Returns cached captures while executing a single coalesced ScreenCaptureKit pass when permitted.
    func captureIconsAndBackdrop(for request: IconCaptureRequest) async -> MenuBarCaptureOutput {
        guard CGPreflightScreenCaptureAccess() else {
            return MenuBarCaptureOutput(
                icons: cachedIcons(for: request.items),
                backdropCapture: lastBackdropCapture
            )
        }

        if let existing = inFlightTask {
            let latest = await existing.value
            return mergeWithCache(latest, requestedItems: request.items)
        }

        let capturableItems = request.items.filter { $0.isCapturableOnBar }
        let selfBundleID = Bundle.main.bundleIdentifier
        let task = Task<MenuBarCaptureOutput, Never> { [captureTimeoutSeconds, logger] in
            let windowCapture = await Self.captureWindowsWithTimeout(
                displayCGFrame: request.displayCGFrame,
                stripCGFrame: request.stripCGFrame,
                scaleFactor: request.backingScaleFactor,
                needsIcons: !capturableItems.isEmpty,
                selfBundleID: selfBundleID,
                timeoutSeconds: captureTimeoutSeconds,
                logger: logger
            )

            guard let windowCapture else {
                return MenuBarCaptureOutput(icons: [:], backdropCapture: nil)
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
                backdropCapture: windowCapture.backdropCapture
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

    func cachedBackdropCapture() -> MenuBarBackdropCapture? {
        lastBackdropCapture
    }

    func clearCache() {
        iconCache.removeAll()
        lastBackdropCapture = nil
    }

    private func mergeWithCache(
        _ fresh: MenuBarCaptureOutput,
        requestedItems: [ClassifiedMenuBarItem]
    ) -> MenuBarCaptureOutput {
        for (id, payload) in fresh.icons {
            iconCache[id] = payload
        }
        if let backdrop = fresh.backdropCapture {
            lastBackdropCapture = backdrop
        }
        return MenuBarCaptureOutput(
            icons: cachedIcons(for: requestedItems),
            backdropCapture: lastBackdropCapture
        )
    }

    // MARK: - Nonisolated ScreenCaptureKit Capture

    private struct WindowCaptureBundle: Sendable {
        let agentImage: CGImage?
        let agentFrame: CGRect?
        let backdropCapture: MenuBarBackdropCapture?
    }

    private nonisolated static func captureWindowsWithTimeout(
        displayCGFrame: CGRect,
        stripCGFrame: CGRect?,
        scaleFactor: CGFloat,
        needsIcons: Bool,
        selfBundleID: String?,
        timeoutSeconds: Double,
        logger: Logger
    ) async -> WindowCaptureBundle? {
        await withTaskGroup(of: WindowCaptureBundle?.self, returning: WindowCaptureBundle?.self) { group in
            group.addTask {
                do {
                    return try await captureAgentAndWallpaperBackdrop(
                        displayCGFrame: displayCGFrame,
                        stripCGFrame: stripCGFrame,
                        scaleFactor: scaleFactor,
                        needsIcons: needsIcons,
                        selfBundleID: selfBundleID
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

    private nonisolated static func captureAgentAndWallpaperBackdrop(
        displayCGFrame: CGRect,
        stripCGFrame: CGRect?,
        scaleFactor: CGFloat,
        needsIcons: Bool,
        selfBundleID: String?
    ) async throws -> WindowCaptureBundle {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )

        var capturedAgentImage: CGImage?
        var capturedAgentFrame: CGRect?
        let safeScale = max(1.0, scaleFactor)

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

        // Capture the EXACT 1:1 Retina wallpaper & menu bar backdrop strip behind our inline bar
        // (excluding MenuBarAgent icons, BarGlide itself, and normal app windows).
        let backdropCapture: MenuBarBackdropCapture?
        if let stripCGFrame, stripCGFrame.width >= 20, stripCGFrame.height >= 14 {
            backdropCapture = await captureWallpaperBackdropStrip(
                from: content,
                displayCGFrame: displayCGFrame,
                stripCGFrame: stripCGFrame,
                scaleFactor: safeScale,
                selfBundleID: selfBundleID
            )
        } else {
            backdropCapture = nil
        }

        return WindowCaptureBundle(
            agentImage: capturedAgentImage,
            agentFrame: capturedAgentFrame,
            backdropCapture: backdropCapture
        )
    }

    private nonisolated static func captureWallpaperBackdropStrip(
        from content: SCShareableContent,
        displayCGFrame: CGRect,
        stripCGFrame: CGRect,
        scaleFactor: CGFloat,
        selfBundleID: String?
    ) async -> MenuBarBackdropCapture? {
        guard let scDisplay = content.displays.first(where: { display in
            abs(display.frame.minX - displayCGFrame.minX) <= 4
                && abs(display.frame.minY - displayCGFrame.minY) <= 4
        }) ?? content.displays.first(where: { $0.frame.intersects(displayCGFrame) }) else {
            return nil
        }

        let localRect = CGRect(
            x: stripCGFrame.minX - scDisplay.frame.minX,
            y: stripCGFrame.minY - scDisplay.frame.minY,
            width: stripCGFrame.width,
            height: stripCGFrame.height
        ).intersection(CGRect(origin: .zero, size: scDisplay.frame.size))

        guard !localRect.isNull, localRect.width >= 20, localRect.height >= 14 else {
            return nil
        }

        // Keep ONLY desktop wallpaper windows (layer < 0) and Window Server's pure Menubar backdrop.
        // Exclude MenuBarAgent (status icons), BarGlide itself, and all regular app windows/overlays.
        let excludedWindows = content.windows.filter { window in
            let bundleID = window.owningApplication?.bundleIdentifier ?? ""
            if bundleID == MenuBarAXService.menuBarAgentBundleID {
                return true
            }
            if let selfBundleID, bundleID == selfBundleID {
                return true
            }
            if window.windowLayer < 0 {
                return false
            }
            let title = window.title ?? ""
            let appName = window.owningApplication?.applicationName ?? ""
            if title == "Menubar" && appName == "Window Server" {
                return false
            }
            return true
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedWindows)
        let config = SCStreamConfiguration()
        config.sourceRect = localRect
        config.width = max(2, Int((localRect.width * scaleFactor).rounded()))
        config.height = max(2, Int((localRect.height * scaleFactor).rounded()))
        config.showsCursor = false
        config.capturesAudio = false
        config.shouldBeOpaque = true
        config.captureResolution = .best

        guard let image = try? await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        ) else {
            return nil
        }

        let isDark = estimateIsDark(image: image)
        return MenuBarBackdropCapture(
            cgImage: image,
            logicalPointSize: localRect.size,
            stripCGFrame: stripCGFrame,
            isDark: isDark,
            capturedAt: Date()
        )
    }

    private nonisolated static func estimateIsDark(image: CGImage) -> Bool {
        let width = min(image.width, 48)
        let height = min(image.height, 8)
        guard width > 0, height > 0 else { return true }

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
            return true
        }

        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var lumSum: Double = 0
        var count: Double = 0
        for idx in stride(from: 0, to: pixels.count, by: 4) {
            guard pixels[idx + 3] > 180 else { continue }
            let r = Double(pixels[idx]) / 255.0
            let g = Double(pixels[idx + 1]) / 255.0
            let b = Double(pixels[idx + 2]) / 255.0
            lumSum += 0.2126 * r + 0.7152 * g + 0.0722 * b
            count += 1
        }
        guard count > 0 else { return true }
        return (lumSum / count) < 0.55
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

/// Builds crisp `NSImage` visuals on `@MainActor` using 1:1 live `ScreenCaptureKit` captures
/// with clean menu-bar-proportioned fallbacks when an off-screen item hasn't been captured yet.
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
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            let configured = symbolImage.withSymbolConfiguration(config) ?? symbolImage
            configured.isTemplate = true
            return (configured, true, false)
        }

        if classified.item.ownerPID > 0,
           let runningApp = NSRunningApplication(processIdentifier: classified.item.ownerPID),
           let appIcon = runningApp.icon {
            let resized = appIcon.copy() as? NSImage ?? appIcon
            resized.size = NSSize(width: 20, height: 20)
            resized.isTemplate = false
            return (resized, false, false)
        }

        if let bundleID = classified.item.bundleIdentifier,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            icon.size = NSSize(width: 20, height: 20)
            icon.isTemplate = false
            return (icon, false, false)
        }

        let fallback = NSImage(systemSymbolName: "app.dashed", accessibilityDescription: classified.item.displayName)
            ?? NSImage(size: NSSize(width: 18, height: 18))
        fallback.isTemplate = true
        return (fallback, true, false)
    }
}
