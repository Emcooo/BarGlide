import Foundation

/// Maps Apple system menu extra identifiers (`com.apple.menuextra.*` / Control Center)
/// to SF Symbols and clean German display names for crisp fallbacks when Screen Recording
/// is disabled or an item is currently collapsed in overflow.
public enum SystemItemSymbolMapper {
    public struct Descriptor: Equatable, Sendable {
        public let symbolName: String
        public let localizedName: String

        public init(symbolName: String, localizedName: String) {
            self.symbolName = symbolName
            self.localizedName = localizedName
        }
    }

    public static func descriptor(forIdentifier identifier: String?) -> Descriptor? {
        guard let raw = identifier?.lowercased(), !raw.isEmpty else {
            return nil
        }

        if raw.contains("wifi") || raw.contains("airport") {
            return Descriptor(symbolName: "wifi", localizedName: "WLAN")
        }
        if raw.contains("bluetooth") {
            return Descriptor(symbolName: "dot.radiowaves.left.and.right", localizedName: "Bluetooth")
        }
        if raw.contains("battery") || raw.contains("power") {
            return Descriptor(symbolName: "battery.100percent", localizedName: "Batterie")
        }
        if raw.contains("sound") || raw.contains("volume") || raw.contains("audio") {
            return Descriptor(symbolName: "speaker.wave.2.fill", localizedName: "Ton")
        }
        if raw.contains("controlcenter") || raw.contains("bentobox") {
            return Descriptor(symbolName: "switch.2", localizedName: "Kontrollzentrum")
        }
        if raw.contains("clock") {
            return Descriptor(symbolName: "clock", localizedName: "Uhr")
        }
        if raw.contains("focus") || raw.contains("donotdisturb") || raw.contains("dnd") {
            return Descriptor(symbolName: "moon.fill", localizedName: "Fokus")
        }
        if raw.contains("spotlight") || raw.contains("search") {
            return Descriptor(symbolName: "magnifyingglass", localizedName: "Spotlight")
        }
        if raw.contains("siri") {
            return Descriptor(symbolName: "sparkles", localizedName: "Siri")
        }
        if raw.contains("display") || raw.contains("screenmirroring") || raw.contains("airplay") {
            return Descriptor(symbolName: "rectangle.on.rectangle", localizedName: "Bildschirmsynchronisierung")
        }
        if raw.contains("timemachine") {
            return Descriptor(symbolName: "clock.arrow.circlepath", localizedName: "Time Machine")
        }
        if raw.contains("vpn") {
            return Descriptor(symbolName: "network.badge.shield.half.filled", localizedName: "VPN")
        }
        if raw.contains("textinput") || raw.contains("keyboard") {
            return Descriptor(symbolName: "keyboard", localizedName: "Eingabequellen")
        }
        if raw.contains("nowplaying") || raw.contains("music") {
            return Descriptor(symbolName: "play.circle.fill", localizedName: "Aktuelle Wiedergabe")
        }
        if raw.contains("weather") {
            return Descriptor(symbolName: "cloud.sun.fill", localizedName: "Wetter")
        }
        if raw.contains("accessibility") {
            return Descriptor(symbolName: "accessibility", localizedName: "Bedienungshilfen")
        }
        if raw.contains("user") || raw.contains("fastuserswitch") {
            return Descriptor(symbolName: "person.crop.circle", localizedName: "Benutzerwechsel")
        }
        if raw.contains("hearing") {
            return Descriptor(symbolName: "ear", localizedName: "Hörhilfen")
        }
        if raw.contains("airdrop") {
            return Descriptor(symbolName: "airplayaudio", localizedName: "AirDrop")
        }

        return nil
    }

    public static func symbolName(forIdentifier identifier: String?) -> String? {
        descriptor(forIdentifier: identifier)?.symbolName
    }

    public static func localizedName(forIdentifier identifier: String?) -> String? {
        descriptor(forIdentifier: identifier)?.localizedName
    }
}
