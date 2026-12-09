import BarGlideCore
import Foundation

/// Reads macOS 27 `TrailingItemPreferredPositions` safely from `com.apple.MenuBarAgent`
/// (and falls back cleanly to `com.apple.MenuBar` group preferences if readable).
/// Never crashes or triggers unexpected TCC prompts when restricted.
final class MenuBarPositionPreferencesService: Sendable {
    func readPreferredPositions() -> [String: Double] {
        // 1. Direct CFPreferences lookup on `com.apple.MenuBarAgent` (verified on macOS 27.3).
        if let raw = CFPreferencesCopyAppValue(
            TrailingItemPositionsParser.preferenceKey as CFString,
            MenuBarAXService.menuBarAgentBundleID as CFString
        ) {
            let parsed = TrailingItemPositionsParser.parse(rawValue: raw)
            if !parsed.isEmpty {
                return parsed
            }
        }

        // 2. UserDefaults suite fallback for `com.apple.MenuBarAgent`.
        if let suite = UserDefaults(suiteName: MenuBarAXService.menuBarAgentBundleID),
           let raw = suite.object(forKey: TrailingItemPositionsParser.preferenceKey) {
            let parsed = TrailingItemPositionsParser.parse(rawValue: raw)
            if !parsed.isEmpty {
                return parsed
            }
        }

        // 3. Optional read-only check of the macOS 27 `com.apple.MenuBar` group container plist.
        let homeURL = FileManager.default.homeDirectoryForCurrentUser
        let groupPlistURL = homeURL
            .appendingPathComponent("Library/Group Containers/com.apple.MenuBar/Library/Preferences/com.apple.MenuBar.plist")
        if FileManager.default.isReadableFile(atPath: groupPlistURL.path),
           let data = try? Data(contentsOf: groupPlistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let raw = plist[TrailingItemPositionsParser.preferenceKey] {
            return TrailingItemPositionsParser.parse(rawValue: raw)
        }

        return [:]
    }
}
