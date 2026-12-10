import AppKit
import BarGlideCore
import Foundation

/// Resolves authentic monochrome Apple menu bar template glyphs (`isTemplate = true`) for status items
/// that have not yet been live-captured via `ScreenCaptureKit` (e.g., collapsed behind `<` on startup
/// or extending beyond macOS 27's native left-of-notch expanded width).
///
/// Guarantees every icon in BarGlide's left-of-notch strip matches Apple's native menu bar aesthetic
/// instead of falling back to colorful square Dock icons.
@MainActor
enum MenuBarTemplateIconResolver {
    private static var bundleAssetCache: [String: NSImage?] = [:]

    /// Preferred status-bar asset names checked inside `Bundle(url:)` (`Assets.car` & `Contents/Resources`).
    private static let preferredResourceNames: [String] = [
        "StatusTemplate",
        "StatusBarIcon",
        "StatusBarMenuImage",
        "StatusIcon",
        "MenuBarIcon",
        "MenuBarTemplate",
        "MenuIcon",
        "TrayIcon",
        "status_icon",
        "menubar_icon",
        "ollamaDark"
    ]

    static func resolve(for classified: ClassifiedMenuBarItem) -> (image: NSImage, isTemplate: Bool) {
        let item = classified.item

        // 1. Apple system extras (`com.apple.menuextra.*`, Control Center, Live Activities).
        if let symbolName = SystemItemSymbolMapper.symbolName(forIdentifier: item.axIdentifier),
           let symbolImage = configuredSymbol(symbolName, description: item.displayName, pointSize: 15) {
            return (symbolImage, true)
        }
        if let axID = item.axIdentifier, axID.hasPrefix("live-activity-pill-") {
            if let symbol = configuredSymbol("dot.radiowaves.left.and.right", description: item.displayName, pointSize: 14) {
                return (symbol, true)
            }
        }

        // 2. Dynamic text / metric status items rendered in crisp native Apple menu bar style.
        if let dynamicGlyph = renderDynamicStatusGlyph(for: item) {
            return (dynamicGlyph, true)
        }

        // 3. Real monochrome status-bar template image extracted from the owning app's bundle.
        if let bundleGlyph = resolveBundleStatusImage(for: item) {
            return (bundleGlyph, true)
        }

        // 4. Clean monochrome SF Symbol fallbacks for known utilities without extractable monochrome assets.
        if let heuristicSymbol = heuristicSymbolName(for: item),
           let symbolImage = configuredSymbol(heuristicSymbol, description: item.displayName, pointSize: 14.5) {
            return (symbolImage, true)
        }

        // 5. Final clean monochrome fallback (never a colorful 20×20 Dock icon).
        let fallback = configuredSymbol("menubar.rectangle", description: item.displayName, pointSize: 14.5)
            ?? NSImage(size: NSSize(width: 18, height: 18))
        fallback.isTemplate = true
        return (fallback, true)
    }

    // MARK: - Dynamic Native Menu Bar Readouts

    private static func renderDynamicStatusGlyph(for item: DiscoveredMenuBarItem) -> NSImage? {
        let bundleID = item.bundleIdentifier?.lowercased() ?? ""
        let axID = item.axIdentifier?.lowercased() ?? ""

        // Input source badge (`com.apple.TextInputMenuAgent`, e.g. "Deutsch" -> `[DE]`).
        if bundleID == "com.apple.textinputmenuagent" {
            let code = inputSourceCode(from: item.axDescription ?? item.title ?? item.displayName)
            return drawInputSourceBadge(code: code)
        }

        // Updatest (`app.updatest.Updatest`, e.g. "Updatest, 37 updates available" -> `↑ 37`).
        if bundleID == "app.updatest.updatest" {
            let count = firstIntegerString(in: item.title ?? item.axDescription)
            return drawSymbolWithLabel(symbolName: "arrow.up.circle", text: count)
        }

        // Google Drive monochrome triangle outline matching Google Drive's real menu bar icon.
        if bundleID == "com.google.drivefs" {
            return drawGoogleDriveTemplateGlyph()
        }

        // CodexBar (`com.steipete.codexbar`, e.g. "Sitzung 66%, Zeile 2, Wöchentlich 45%").
        if bundleID == "com.steipete.codexbar" {
            let percentages = allPercentages(in: item.title ?? item.axDescription)
            return drawDualMeterGlyph(
                topFraction: percentages.first ?? 0.65,
                bottomFraction: percentages.dropFirst().first ?? 0.45
            )
        }

        // iStat Menus (`com.bjango.istatmenus.*`).
        if bundleID.contains("istatmenus") || axID.contains("istatmenus") {
            return renderIStatGlyph(axID: axID, title: item.title ?? item.axDescription ?? "")
        }

        return nil
    }

    private static func renderIStatGlyph(axID: String, title: String) -> NSImage? {
        if axID.contains("sensors") {
            // e.g. "Gesamtleistung 34 W, CPU 71°"
            let watts = firstRegexMatch(in: title, pattern: #"(\d+)\s*W"#).map { "\($0)W" }
            let temp = firstRegexMatch(in: title, pattern: #"(\d+\s*°)"#)?.replacingOccurrences(of: " ", with: "")
            if let watts, let temp {
                return drawTwoLineCompactReadout(top: watts, bottom: temp)
            }
            if let temp {
                return drawCompactSingleLineText(temp)
            }
            return configuredSymbol("thermometer.medium", description: "Sensoren", pointSize: 14)
        }

        if axID.contains("cpu") {
            if let pct = firstRegexMatch(in: title, pattern: #"(\d+\s*%)"#)?.replacingOccurrences(of: " ", with: "") {
                return drawTwoLineCompactReadout(top: "CPU", bottom: pct)
            }
            return configuredSymbol("cpu", description: "CPU", pointSize: 14)
        }

        if axID.contains("memory") {
            if let pct = firstRegexMatch(in: title, pattern: #"(\d+\s*%)"#)?.replacingOccurrences(of: " ", with: "") {
                return drawTwoLineCompactReadout(top: "MEM", bottom: pct)
            }
            return configuredSymbol("memorychip", description: "Speicher", pointSize: 14)
        }

        if axID.contains("disks") {
            return configuredSymbol("internaldrive", description: "Festplatte", pointSize: 14)
        }

        if axID.contains("network") {
            return configuredSymbol("arrow.up.arrow.down", description: "Netzwerk", pointSize: 13.5)
        }

        if axID.contains("time") {
            if let hhmm = firstRegexMatch(in: title, pattern: #"(\d{1,2}:\d{2})"#) {
                return drawCompactSingleLineText(hhmm)
            }
            return configuredSymbol("clock", description: "Zeit", pointSize: 14)
        }

        return nil
    }

    // MARK: - Bundle Status-Bar Asset Extraction

    private static func resolveBundleStatusImage(for item: DiscoveredMenuBarItem) -> NSImage? {
        guard let bundleURL = resolveAppBundleURL(for: item) else { return nil }
        let cacheKey = bundleURL.path
        if let cached = bundleAssetCache[cacheKey] {
            return cached
        }

        let loaded = loadStatusImage(from: bundleURL)
        bundleAssetCache[cacheKey] = loaded
        return loaded
    }

    private static func resolveAppBundleURL(for item: DiscoveredMenuBarItem) -> URL? {
        if item.ownerPID > 0, let running = NSRunningApplication(processIdentifier: item.ownerPID), let url = running.bundleURL {
            return url
        }
        if let bundleID = item.bundleIdentifier, !bundleID.isEmpty {
            return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        }
        return nil
    }

    private static func loadStatusImage(from bundleURL: URL) -> NSImage? {
        guard let bundle = Bundle(url: bundleURL) else { return nil }

        // 1. Direct lookup in Assets.car and Contents/Resources for standard status-bar icon names.
        for name in preferredResourceNames {
            if let img = bundle.image(forResource: NSImage.Name(name)),
               isUsableStatusAsset(img) {
                return normalizeToMenuBarTemplate(img)
            }
        }

        // 2. Heuristic scan of Contents/Resources for monochrome status/menubar/template images.
        let resourcesURL = bundleURL.appendingPathComponent("Contents/Resources")
        guard let filenames = try? FileManager.default.contentsOfDirectory(atPath: resourcesURL.path) else {
            return nil
        }

        let blockedTokens = ["appicon", "alert", "error", "paused", "syncing", "offline", "windows", "intro", "background", "preview"]
        let wantedTokens = ["statusicon", "statustemplate", "menubar", "status_icon", "tray"]
        let validExts = Set(["pdf", "tiff", "tif", "png", "icns"])

        let sortedCandidates = filenames.sorted().filter { name in
            let lower = name.lowercased()
            let ext = (name as NSString).pathExtension.lowercased()
            guard validExts.contains(ext) else { return false }
            if blockedTokens.contains(where: { lower.contains($0) }) { return false }
            return wantedTokens.contains(where: { lower.contains($0) })
        }

        for candidate in sortedCandidates {
            let fileURL = resourcesURL.appendingPathComponent(candidate)
            if let img = NSImage(contentsOf: fileURL), isUsableStatusAsset(img) {
                return normalizeToMenuBarTemplate(img)
            }
        }

        return nil
    }

    private static func isUsableStatusAsset(_ image: NSImage) -> Bool {
        let size = image.size
        guard size.width >= 8, size.height >= 8 else { return false }
        let aspect = max(size.width / size.height, size.height / size.width)
        guard aspect <= 3.0 else { return false }

        // Reject opaque square non-template app icons that would turn into solid white rectangles
        // when masked as monochrome menu bar templates.
        if !image.isTemplate {
            let sampleSize = 24
            var proposed = NSRect(origin: .zero, size: size)
            if let cgImage = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) {
                var pixels = [UInt8](repeating: 0, count: sampleSize * sampleSize * 4)
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                if let ctx = CGContext(
                    data: &pixels,
                    width: sampleSize,
                    height: sampleSize,
                    bitsPerComponent: 8,
                    bytesPerRow: sampleSize * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) {
                    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))
                    var opaqueCount = 0
                    for idx in stride(from: 3, to: pixels.count, by: 4) where pixels[idx] > 200 {
                        opaqueCount += 1
                    }
                    let opaqueRatio = Double(opaqueCount) / Double(sampleSize * sampleSize)
                    if opaqueRatio > 0.72 {
                        return false
                    }
                }
            }
        }
        return true
    }

    private static func normalizeToMenuBarTemplate(_ source: NSImage) -> NSImage {
        let maxHeight: CGFloat = 17.5
        let maxWidth: CGFloat = 24.0
        let srcSize = source.size
        let scale = min(maxHeight / max(1, srcSize.height), maxWidth / max(1, srcSize.width))
        let targetSize = NSSize(
            width: max(12, (srcSize.width * scale).rounded()),
            height: max(12, (srcSize.height * scale).rounded())
        )

        let normalized = NSImage(size: targetSize, flipped: false) { rect in
            source.draw(
                in: rect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )
            return true
        }
        normalized.isTemplate = true
        return normalized
    }

    // MARK: - Clean Vector / Text Menu Bar Renderers

    private static func configuredSymbol(_ name: String, description: String, pointSize: CGFloat) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: description) else {
            return nil
        }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        let configured = symbol.withSymbolConfiguration(config) ?? symbol
        configured.isTemplate = true
        return configured
    }

    private static func inputSourceCode(from label: String) -> String {
        let lower = label.lowercased()
        if lower.contains("deutsch") || lower.contains("german") { return "DE" }
        if lower.contains("englisch") || lower.contains("english") || lower.contains("u.s.") { return "EN" }
        if lower.contains("bosn") || lower.contains("kroat") || lower.contains("croat") { return "BA" }
        if lower.contains("arab") { return "AR" }
        if lower.contains("franz") || lower.contains("french") { return "FR" }
        if lower.contains("türk") || lower.contains("turk") { return "TR" }
        let letters = label.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        let prefix = String(String.UnicodeScalarView(letters).prefix(2)).uppercased()
        return prefix.isEmpty ? "DE" : prefix
    }

    private static func drawInputSourceBadge(code: String) -> NSImage {
        let size = NSSize(width: 24, height: 17)
        let image = NSImage(size: size, flipped: false) { rect in
            let pillRect = rect.insetBy(dx: 1.0, dy: 1.0)
            let path = NSBezierPath(roundedRect: pillRect, xRadius: 3.5, yRadius: 3.5)
            NSColor.black.setStroke()
            path.lineWidth = 1.25
            path.stroke()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
                .foregroundColor: NSColor.black
            ]
            let attrStr = NSAttributedString(string: code, attributes: attrs)
            let textSize = attrStr.size()
            let drawPoint = NSPoint(
                x: (rect.width - textSize.width) * 0.5,
                y: (rect.height - textSize.height) * 0.5 + 0.3
            )
            attrStr.draw(at: drawPoint)
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func drawSymbolWithLabel(symbolName: String, text: String?) -> NSImage {
        let symbol = configuredSymbol(symbolName, description: text ?? "", pointSize: 13)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black
        ]
        let labelString = text.map { NSAttributedString(string: $0, attributes: attrs) }
        let symbolWidth = symbol?.size.width ?? 14
        let symbolHeight = symbol?.size.height ?? 14
        let textSize = labelString?.size() ?? .zero
        let gap: CGFloat = (labelString != nil) ? 3.5 : 0
        let totalWidth = ceil(symbolWidth + gap + textSize.width + 2)
        let totalHeight: CGFloat = 18

        let image = NSImage(size: NSSize(width: totalWidth, height: totalHeight), flipped: false) { rect in
            let symRect = NSRect(
                x: 1,
                y: (rect.height - symbolHeight) * 0.5,
                width: symbolWidth,
                height: symbolHeight
            )
            symbol?.draw(in: symRect)
            if let labelString {
                let textPoint = NSPoint(
                    x: 1 + symbolWidth + gap,
                    y: (rect.height - textSize.height) * 0.5 + 0.5
                )
                labelString.draw(at: textPoint)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func drawTwoLineCompactReadout(top: String, bottom: String) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black
        ]
        let topStr = NSAttributedString(string: top, attributes: attrs)
        let botStr = NSAttributedString(string: bottom, attributes: attrs)
        let topSize = topStr.size()
        let botSize = botStr.size()
        let width = ceil(max(topSize.width, botSize.width) + 2)
        let height: CGFloat = 20

        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            topStr.draw(at: NSPoint(x: (rect.width - topSize.width) * 0.5, y: rect.height - topSize.height))
            botStr.draw(at: NSPoint(x: (rect.width - botSize.width) * 0.5, y: 0))
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func drawCompactSingleLineText(_ text: String) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let textSize = attrStr.size()
        let size = NSSize(width: ceil(textSize.width + 2), height: 18)

        let image = NSImage(size: size, flipped: false) { rect in
            attrStr.draw(at: NSPoint(x: (rect.width - textSize.width) * 0.5, y: (rect.height - textSize.height) * 0.5))
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func drawDualMeterGlyph(topFraction: CGFloat, bottomFraction: CGFloat) -> NSImage {
        let size = NSSize(width: 24, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            let barWidth = rect.width - 2
            let barHeight: CGFloat = 4.5
            let topRect = NSRect(x: 1, y: rect.height - barHeight - 2, width: barWidth, height: barHeight)
            let botRect = NSRect(x: 1, y: 2, width: barWidth, height: barHeight)

            NSColor.black.withAlphaComponent(0.35).setStroke()
            let topOutline = NSBezierPath(roundedRect: topRect, xRadius: 2, yRadius: 2)
            topOutline.lineWidth = 1.0
            topOutline.stroke()
            let botOutline = NSBezierPath(roundedRect: botRect, xRadius: 2, yRadius: 2)
            botOutline.lineWidth = 1.0
            botOutline.stroke()

            NSColor.black.setFill()
            let clampedTop = min(1, max(0.12, topFraction))
            let clampedBot = min(1, max(0.12, bottomFraction))
            NSBezierPath(
                roundedRect: NSRect(x: topRect.minX, y: topRect.minY, width: topRect.width * clampedTop, height: topRect.height),
                xRadius: 2,
                yRadius: 2
            ).fill()
            NSBezierPath(
                roundedRect: NSRect(x: botRect.minX, y: botRect.minY, width: botRect.width * clampedBot, height: botRect.height),
                xRadius: 2,
                yRadius: 2
            ).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func drawGoogleDriveTemplateGlyph() -> NSImage {
        let size = NSSize(width: 18, height: 16)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()
            let path = NSBezierPath()
            path.lineWidth = 1.45
            path.lineJoinStyle = .round
            path.lineCapStyle = .round

            // Outer rounded Google Drive triangle silhouette
            path.move(to: NSPoint(x: 6.4, y: 14.4))
            path.line(to: NSPoint(x: 11.6, y: 14.4))
            path.line(to: NSPoint(x: 16.6, y: 5.5))
            path.line(to: NSPoint(x: 14.0, y: 1.5))
            path.line(to: NSPoint(x: 4.0, y: 1.5))
            path.line(to: NSPoint(x: 1.4, y: 5.5))
            path.close()
            path.stroke()

            // Inner triangle cutout
            let inner = NSBezierPath()
            inner.lineWidth = 1.25
            inner.lineJoinStyle = .round
            inner.move(to: NSPoint(x: 9.0, y: 10.4))
            inner.line(to: NSPoint(x: 12.1, y: 5.2))
            inner.line(to: NSPoint(x: 5.9, y: 5.2))
            inner.close()
            inner.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func heuristicSymbolName(for item: DiscoveredMenuBarItem) -> String? {
        let key = "\(item.bundleIdentifier ?? "") \(item.ownerName)".lowercased()
        if key.contains("mouse-jiggler") || key.contains("mouse jiggler") { return "computermouse" }
        if key.contains("onedrive") { return "cloud" }
        if key.contains("rectangle") { return "rectangle.split.2x1" }
        if key.contains("tailscale") || key.contains("wireguard") { return "network" }
        if key.contains("shottr") { return "camera.viewfinder" }
        if key.contains("deepl") { return "character.book.closed" }
        if key.contains("docker") { return "shippingbox" }
        if key.contains("cleanmymac") { return "sparkles" }
        if key.contains("maccy") { return "clipboard" }
        if key.contains("muro") { return "photo.on.rectangle" }
        if key.contains("weather") { return "cloud.sun" }
        return nil
    }

    // MARK: - String Parsing Helpers

    private static func firstIntegerString(in text: String?) -> String? {
        guard let text else { return nil }
        return firstRegexMatch(in: text, pattern: #"(\d+)"#)
    }

    private static func allPercentages(in text: String?) -> [CGFloat] {
        guard let text, let regex = try? NSRegularExpression(pattern: #"(\d+)\s*%"#) else {
            return []
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        return matches.compactMap { match in
            guard match.numberOfRanges >= 2 else { return nil }
            let raw = nsText.substring(with: match.range(at: 1))
            guard let val = Double(raw) else { return nil }
            return CGFloat(val / 100.0)
        }
    }

    private static func firstRegexMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsText = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)),
              match.numberOfRanges >= 2 else {
            return nil
        }
        return nsText.substring(with: match.range(at: 1))
    }
}
