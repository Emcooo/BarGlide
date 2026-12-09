import Foundation

/// Parses macOS 27 `TrailingItemPreferredPositions` preference payloads from
/// `com.apple.MenuBarAgent` / `com.apple.MenuBar` so BarGlide can preserve
/// the user's preferred icon ordering.
public enum TrailingItemPositionsParser {
    public static let preferenceKey = "TrailingItemPreferredPositions"

    /// Extracts a normalized `[String: Double]` ranking dictionary from a raw plist/UserDefaults value.
    ///
    /// Supports both:
    /// - Dictionary format (`[String: NSNumber]`, classic preferred-position floats)
    /// - Ordered array format (`[String]`, where earlier/later index represents trailing order)
    public static func parse(rawValue: Any?) -> [String: Double] {
        guard let rawValue else { return [:] }

        if let dict = rawValue as? [String: Any] {
            var parsed: [String: Double] = [:]
            for (key, value) in dict {
                if let number = value as? Double {
                    parsed[key] = number
                } else if let number = value as? Float {
                    parsed[key] = Double(number)
                } else if let number = value as? Int {
                    parsed[key] = Double(number)
                } else if let number = value as? NSNumber {
                    parsed[key] = number.doubleValue
                }
            }
            return parsed
        }

        if let orderedKeys = rawValue as? [String] {
            var parsed: [String: Double] = [:]
            let count = orderedKeys.count
            for (index, key) in orderedKeys.enumerated() {
                // Convert ordered array into descending ranks so higher rank = further left.
                parsed[key] = Double(count - index)
            }
            return parsed
        }

        return [:]
    }

    /// Resolves the best matching preferred position rank for a discovered status item.
    public static func rank(for item: DiscoveredMenuBarItem, in positions: [String: Double]) -> Double? {
        guard !positions.isEmpty else { return nil }

        // 1. Direct candidate key matches.
        for key in item.preferredPositionKeys {
            if let value = positions[key] {
                return value
            }
        }

        // 2. Prefix match on `status:<bundleID>::` when the app uses a custom autosave name.
        if let bundleID = item.bundleIdentifier, !bundleID.isEmpty {
            let prefix = "status:\(bundleID)::"
            if let matched = positions.first(where: { $0.key.hasPrefix(prefix) }) {
                return matched.value
            }
        }

        // 3. Fallback match on `status:<ownerName>::`.
        if !item.ownerName.isEmpty {
            let prefix = "status:\(item.ownerName)::"
            if let matched = positions.first(where: { $0.key.hasPrefix(prefix) }) {
                return matched.value
            }
        }

        return nil
    }
}
