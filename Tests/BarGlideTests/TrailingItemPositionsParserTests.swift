import BarGlideCore
import CoreGraphics
import XCTest

final class TrailingItemPositionsParserTests: XCTestCase {
    func testParsesDictionaryPayloadAndMatchesItemByPrefix() {
        let raw: [String: Any] = [
            "status:com.example.vpn::VPNStatus": NSNumber(value: 412.5),
            "module:com.apple.menuextra.wifi": 98.0,
            "status:Docker::docker.tray": 310
        ]

        let parsed = TrailingItemPositionsParser.parse(rawValue: raw)
        XCTAssertEqual(parsed["status:com.example.vpn::VPNStatus"] ?? -1, 412.5, accuracy: 0.001)
        XCTAssertEqual(parsed["module:com.apple.menuextra.wifi"] ?? -1, 98.0, accuracy: 0.001)
        XCTAssertEqual(parsed["status:Docker::docker.tray"] ?? -1, 310.0, accuracy: 0.001)

        let vpnItem = DiscoveredMenuBarItem(
            id: MenuBarItemID(bundleIdentifier: "com.example.vpn", ownerName: "VPN", axIdentifier: nil, title: "VPN"),
            ownerPID: 10,
            bundleIdentifier: "com.example.vpn",
            ownerName: "VPN",
            title: "VPN",
            axDescription: nil,
            axIdentifier: nil,
            cgFrame: .zero,
            isSystemItem: false,
            supportsPress: true,
            supportsShowMenu: false,
            discoverySource: .extrasMenuBar
        )

        XCTAssertEqual(TrailingItemPositionsParser.rank(for: vpnItem, in: parsed) ?? -1, 412.5, accuracy: 0.001)
    }

    func testParsesOrderedArrayPayload() {
        let raw = ["status:com.a::Item-0", "status:com.b::Item-0", "status:com.c::Item-0"]
        let parsed = TrailingItemPositionsParser.parse(rawValue: raw)

        XCTAssertGreaterThan(parsed["status:com.a::Item-0"] ?? 0, parsed["status:com.b::Item-0"] ?? 0)
        XCTAssertGreaterThan(parsed["status:com.b::Item-0"] ?? 0, parsed["status:com.c::Item-0"] ?? 0)
    }

    func testHandlesNilOrMalformedPayloadSafely() {
        XCTAssertTrue(TrailingItemPositionsParser.parse(rawValue: nil).isEmpty)
        XCTAssertTrue(TrailingItemPositionsParser.parse(rawValue: 12345).isEmpty)
    }
}
