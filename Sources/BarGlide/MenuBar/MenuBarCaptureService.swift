import AppKit
import BarGlideCore
import CoreGraphics
import Foundation
import OSLog
import ScreenCaptureKit

/// Sendable 1:1 Retina icon snapshot captured from macOS 27's live menu bar via `ScreenCaptureKit`.
struct CapturedIconPayload: Sendable {
    let cgImage: CGImage
    let logicalPointSize: CGSize
    let capturedAt: Date
}

/// Pixel-exact 1:1 Retina capture of the user's actual desktop wallpaper & Liquid Glass menu bar
/// backdrop directly behind BarGlide's inline strip (with `MenuBarAgent` icons excluded).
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
    let menuBarCGFrame: CGRect
    let stripCGFrame: CGRect?
    let backingScaleFactor: CGFloat
    let items: [ClassifiedMenuBarItem]
}

/// Captures BOTH:
/// 1. The pixel-exact 1:1 Retina wallpaper/Liquid-Glass backdrop strip behind BarGlide's inline bar
/// 2. The exact 1:1 Retina menu bar glyphs (e.g. white Cat, `DE`, `41W 73°`, `↑ 37`, OneDrive clouds)
///    using display-compositor `SCContentFilter(display:excludingWindows:)` (immune to macOS 27.2/27.3
///    `desktopIndependentWindow` empty-buffer bugs on `MenuBarAgent`).
actor MenuBarCaptureService {
    private let logger = Logger(subsystem: "com.emcooo.barglide", category: "MenuBarCaptureService")
    private var iconCache: [MenuBarItemID: CapturedIconPayload] = [:]
    private var lastBackdropCapture: MenuBarBackdropCapture?
    private var inFlightTask: Task<MenuBarCaptureOutput, Never>?
    private let captureTimeoutSeconds: Double = 2.4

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
            await Self.captureWithTimeout(
                displayCGFrame: request.displayCGFrame,
                menuBarCGFrame: request.menuBarCGFrame,
                stripCGFrame: request.stripCGFrame,
                scaleFactor: request.backingScaleFactor,
                capturableItems: capturableItems,
                selfBundleID: selfBundleID,
                timeoutSeconds: captureTimeoutSeconds,
                logger: logger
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

    // MARK: - Nonisolated Display-Compositor Capture Pipeline

    private nonisolated static func captureWithTimeout(
        displayCGFrame: CGRect,
        menuBarCGFrame: CGRect,
        stripCGFrame: CGRect?,
        scaleFactor: CGFloat,
        capturableItems: [ClassifiedMenuBarItem],
        selfBundleID: String?,
        timeoutSeconds: Double,
        logger: Logger
    ) async -> MenuBarCaptureOutput {
        await withTaskGroup(of: MenuBarCaptureOutput?.self, returning: MenuBarCaptureOutput.self) { group in
            group.addTask {
                do {
                    return try await performDisplayCompositorCapture(
                        displayCGFrame: displayCGFrame,
                        menuBarCGFrame: menuBarCGFrame,
                        stripCGFrame: stripCGFrame,
                        scaleFactor: scaleFactor,
                        capturableItems: capturableItems,
                        selfBundleID: selfBundleID,
                        logger: logger
                    )
                } catch {
                    logger.debug("ScreenCaptureKit display capture failed: \(error.localizedDescription, privacy: .public)")
                    return nil
                }
            }

            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                return nil
            }

            let firstResult = await group.next() ?? nil
            group.cancelAll()
            return firstResult ?? MenuBarCaptureOutput(icons: [:], backdropCapture: nil)
        }
    }

    private nonisolated static func performDisplayCompositorCapture(
        displayCGFrame: CGRect,
        menuBarCGFrame: CGRect,
        stripCGFrame: CGRect?,
        scaleFactor: CGFloat,
        capturableItems: [ClassifiedMenuBarItem],
        selfBundleID: String?,
        logger: Logger
    ) async throws -> MenuBarCaptureOutput {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )

        guard let scDisplay = content.displays.first(where: { display in
            abs(display.frame.minX - displayCGFrame.minX) <= 4
                && abs(display.frame.minY - displayCGFrame.minY) <= 4
        }) ?? content.displays.first(where: { $0.frame.intersects(displayCGFrame) }) else {
            return MenuBarCaptureOutput(icons: [:], backdropCapture: nil)
        }

        let safeScale = max(1.0, scaleFactor)
        let displayLocalBounds = CGRect(origin: .zero, size: scDisplay.frame.size)
        let localMenuBarRect = CGRect(
            x: menuBarCGFrame.minX - scDisplay.frame.minX,
            y: menuBarCGFrame.minY - scDisplay.frame.minY,
            width: menuBarCGFrame.width,
            height: menuBarCGFrame.height
        ).intersection(displayLocalBounds)

        guard !localMenuBarRect.isNull, localMenuBarRect.width >= 100, localMenuBarRect.height >= 14 else {
            return MenuBarCaptureOutput(icons: [:], backdropCapture: nil)
        }

        let pixelWidth = max(2, Int((localMenuBarRect.width * safeScale).rounded()))
        let pixelHeight = max(2, Int((localMenuBarRect.height * safeScale).rounded()))

        // 1. Capture PURE WALLPAPER + Window Server Menubar backdrop across the full menu bar row
        //    (proven 100% pixel-exact on macOS 27.3 — excludes MenuBarAgent icons, BarGlide, and normal app windows).
        let bgExcluded = content.windows.filter { window in
            let bundleID = window.owningApplication?.bundleIdentifier ?? ""
            if bundleID == MenuBarAXService.menuBarAgentBundleID { return true }
            if let selfBundleID, bundleID == selfBundleID { return true }
            if window.windowLayer < 0 { return false }
            let title = window.title ?? ""
            let appName = window.owningApplication?.applicationName ?? ""
            if title == "Menubar" && appName == "Window Server" { return false }
            return true
        }

        let bgFilter = SCContentFilter(display: scDisplay, excludingWindows: bgExcluded)
        let bgConfig = SCStreamConfiguration()
        bgConfig.sourceRect = localMenuBarRect
        bgConfig.width = pixelWidth
        bgConfig.height = pixelHeight
        bgConfig.showsCursor = false
        bgConfig.capturesAudio = false
        bgConfig.shouldBeOpaque = true
        bgConfig.captureResolution = .best

        let fullBackdropImage = try? await SCScreenshotManager.captureImage(
            contentFilter: bgFilter,
            configuration: bgConfig
        )

        // Derive the exact 1:1 Retina wallpaper slice for `stripCGFrame` directly from `fullBackdropImage`.
        let backdropCapture: MenuBarBackdropCapture?
        let isDarkWallpaper: Bool
        if let fullBackdropImage,
           let stripCGFrame,
           let stripCrop = IconCropCalculator.cropRect(
               itemCGFrame: stripCGFrame,
               windowCGFrame: menuBarCGFrame,
               imagePixelSize: CGSize(width: CGFloat(fullBackdropImage.width), height: CGFloat(fullBackdropImage.height))
           ),
           let stripImage = fullBackdropImage.cropping(to: stripCrop.pixelRect) {
            isDarkWallpaper = estimateIsDark(image: stripImage)
            backdropCapture = MenuBarBackdropCapture(
                cgImage: stripImage,
                logicalPointSize: stripCrop.logicalPointSize,
                stripCGFrame: stripCGFrame,
                isDark: isDarkWallpaper,
                capturedAt: Date()
            )
        } else if let fullBackdropImage {
            isDarkWallpaper = estimateIsDark(image: fullBackdropImage)
            backdropCapture = nil
        } else {
            isDarkWallpaper = true
            backdropCapture = nil
        }

        guard !capturableItems.isEmpty else {
            return MenuBarCaptureOutput(icons: [:], backdropCapture: backdropCapture)
        }

        var extractedIcons: [MenuBarItemID: CapturedIconPayload] = [:]
        let now = Date()

        // 2. TIER 1: Capture ONLY status/menu-bar layer windows (`windowLayer >= 24`, excluding desktop wallpaper & BarGlide)
        //    with `shouldBeOpaque = false` so the compositor renders every native white/colored glyph cleanly.
        let statusLayerExcluded = content.windows.filter { window in
            if let selfBundleID, window.owningApplication?.bundleIdentifier == selfBundleID {
                return true
            }
            // Exclude desktop wallpaper, normal app windows, and Window Server's opaque menubar backdrop.
            if window.windowLayer < 24 {
                return true
            }
            let title = window.title ?? ""
            let appName = window.owningApplication?.applicationName ?? ""
            if title == "Menubar" && appName == "Window Server" {
                return true
            }
            return false
        }

        let statusFilter = SCContentFilter(display: scDisplay, excludingWindows: statusLayerExcluded)
        let statusConfig = SCStreamConfiguration()
        statusConfig.sourceRect = localMenuBarRect
        statusConfig.width = pixelWidth
        statusConfig.height = pixelHeight
        statusConfig.showsCursor = false
        statusConfig.capturesAudio = false
        statusConfig.shouldBeOpaque = false
        statusConfig.captureResolution = .best

        if let statusImage = try? await SCScreenshotManager.captureImage(
            contentFilter: statusFilter,
            configuration: statusConfig
        ) {
            let statusPixelSize = CGSize(width: CGFloat(statusImage.width), height: CGFloat(statusImage.height))
            for classified in capturableItems {
                // Expand vertical crop to full menu bar height so every icon preserves its EXACT vertical baseline!
                let fullHeightItemFrame = CGRect(
                    x: classified.item.cgFrame.minX,
                    y: menuBarCGFrame.minY,
                    width: classified.item.cgFrame.width,
                    height: menuBarCGFrame.height
                )
                guard let crop = IconCropCalculator.cropRect(
                    itemCGFrame: fullHeightItemFrame,
                    windowCGFrame: menuBarCGFrame,
                    imagePixelSize: statusPixelSize
                ),
                let rawCrop = statusImage.cropping(to: crop.pixelRect),
                let cleanIcon = MenuBarIconPixelExtractor.extractFromStatusLayerImage(rawCrop) else {
                    continue
                }
                extractedIcons[classified.id] = CapturedIconPayload(
                    cgImage: cleanIcon,
                    logicalPointSize: crop.logicalPointSize,
                    capturedAt: now
                )
            }
        }

        // 3. TIER 2 (Universal Fallback for any remaining uncaptured on-row icons, including dark icons on light wallpaper):
        //    Capture the live composited menu bar (ONLY BarGlide excluded) and subtract `fullBackdropImage` pixel-by-pixel!
        let missingItems = capturableItems.filter { extractedIcons[$0.id] == nil }
        if !missingItems.isEmpty, let fullBackdropImage {
            let fgExcluded = content.windows.filter { window in
                if let selfBundleID, window.owningApplication?.bundleIdentifier == selfBundleID {
                    return true
                }
                // Keep wallpaper (< 0) and all menu bar / status windows (>= 24); exclude regular app windows (0..<24).
                return window.windowLayer >= 0 && window.windowLayer < 24
            }

            let fgFilter = SCContentFilter(display: scDisplay, excludingWindows: fgExcluded)
            let fgConfig = SCStreamConfiguration()
            fgConfig.sourceRect = localMenuBarRect
            fgConfig.width = pixelWidth
            fgConfig.height = pixelHeight
            fgConfig.showsCursor = false
            fgConfig.capturesAudio = false
            fgConfig.shouldBeOpaque = true
            fgConfig.captureResolution = .best

            if let fullForegroundImage = try? await SCScreenshotManager.captureImage(
                contentFilter: fgFilter,
                configuration: fgConfig
            ) {
                let fgPixelSize = CGSize(
                    width: CGFloat(fullForegroundImage.width),
                    height: CGFloat(fullForegroundImage.height)
                )
                let bgPixelSize = CGSize(
                    width: CGFloat(fullBackdropImage.width),
                    height: CGFloat(fullBackdropImage.height)
                )

                for classified in missingItems {
                    let fullHeightItemFrame = CGRect(
                        x: classified.item.cgFrame.minX,
                        y: menuBarCGFrame.minY,
                        width: classified.item.cgFrame.width,
                        height: menuBarCGFrame.height
                    )
                    guard let fgCropInfo = IconCropCalculator.cropRect(
                        itemCGFrame: fullHeightItemFrame,
                        windowCGFrame: menuBarCGFrame,
                        imagePixelSize: fgPixelSize
                    ),
                    let bgCropInfo = IconCropCalculator.cropRect(
                        itemCGFrame: fullHeightItemFrame,
                        windowCGFrame: menuBarCGFrame,
                        imagePixelSize: bgPixelSize
                    ),
                    let fgTile = fullForegroundImage.cropping(to: fgCropInfo.pixelRect),
                    let bgTile = fullBackdropImage.cropping(to: bgCropInfo.pixelRect),
                    let mattedIcon = MenuBarIconPixelExtractor.extractByWallpaperDifference(
                        foreground: fgTile,
                        background: bgTile,
                        isDarkWallpaper: isDarkWallpaper
                    ) else {
                        continue
                    }

                    extractedIcons[classified.id] = CapturedIconPayload(
                        cgImage: mattedIcon,
                        logicalPointSize: fgCropInfo.logicalPointSize,
                        capturedAt: now
                    )
                }
            }
        }

        logger.debug("Captured \(extractedIcons.count)/\(capturableItems.count) live menu bar icons via display compositor.")
        return MenuBarCaptureOutput(icons: extractedIcons, backdropCapture: backdropCapture)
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
}

/// Builds crisp `NSImage` visuals on `@MainActor` using 1:1 live `ScreenCaptureKit` captures
/// with clean fallbacks only for off-screen items that macOS has not drawn yet.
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
