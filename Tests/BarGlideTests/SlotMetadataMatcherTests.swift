import BarGlideCore
import CoreGraphics
import XCTest

final class SlotMetadataMatcherTests: XCTestCase {
    func testMatchesDistinctPIDInstancesOfSameApp() {
        let targets: [SlotTargetDescriptor] = [
            SlotTargetDescriptor(slotIndex: 0, ownerPID: 7001, slotWidth: 36, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 1, ownerPID: 7002, slotWidth: 36, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 2, ownerPID: 7003, slotWidth: 36, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 5, ownerPID: 812, slotWidth: 50, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 8, ownerPID: 955, slotWidth: 44, hasDetailedMetadata: false)
        ]

        let donors: [SlotDonorMetadata] = [
            SlotDonorMetadata(ownerPID: 7001, slotWidth: 36, axIdentifier: "Cloud Personal", title: "Cloud Personal", axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 7002, slotWidth: 36, axIdentifier: "Cloud Studio", title: "Cloud Studio", axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 7003, slotWidth: 36, axIdentifier: "Cloud Backup", title: "Cloud Backup", axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 812, slotWidth: 50, axIdentifier: nil, title: "Updater, 37 updates available", axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 955, slotWidth: 44, axIdentifier: nil, title: "Deutsch", axDescription: nil, valueString: nil)
        ]

        let matched = SlotMetadataMatcher.match(targets: targets, donors: donors)

        XCTAssertEqual(matched[0]?.axIdentifier, "Cloud Personal")
        XCTAssertEqual(matched[1]?.axIdentifier, "Cloud Studio")
        XCTAssertEqual(matched[2]?.axIdentifier, "Cloud Backup")
        XCTAssertEqual(matched[5]?.title, "Updater, 37 updates available")
        XCTAssertEqual(matched[8]?.title, "Deutsch")
    }

    func testMatchesMultiItemSinglePIDIncludingIdenticalWidthsInOrder() {
        let targets: [SlotTargetDescriptor] = [
            SlotTargetDescriptor(slotIndex: 9, ownerPID: 929, slotWidth: 37, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 11, ownerPID: 929, slotWidth: 25, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 12, ownerPID: 929, slotWidth: 25, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 13, ownerPID: 929, slotWidth: 39, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 21, ownerPID: 929, slotWidth: 78, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 23, ownerPID: 929, slotWidth: 85, hasDetailedMetadata: false)
        ]

        let donors: [SlotDonorMetadata] = [
            SlotDonorMetadata(ownerPID: 929, slotWidth: 37, axIdentifier: "com.example.stats.sensors", title: "34 W, 71°", axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 929, slotWidth: 25, axIdentifier: "com.example.stats.disks", title: nil, axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 929, slotWidth: 25, axIdentifier: "com.example.stats.memory", title: nil, axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 929, slotWidth: 39, axIdentifier: "com.example.stats.cpu", title: "18%", axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 929, slotWidth: 78, axIdentifier: "com.example.stats.network", title: nil, axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 929, slotWidth: 85, axIdentifier: "com.example.stats.time", title: "14:30", axDescription: nil, valueString: nil)
        ]

        let matched = SlotMetadataMatcher.match(targets: targets, donors: donors)

        XCTAssertEqual(matched[9]?.axIdentifier, "com.example.stats.sensors")
        XCTAssertEqual(matched[11]?.axIdentifier, "com.example.stats.disks")
        XCTAssertEqual(matched[12]?.axIdentifier, "com.example.stats.memory")
        XCTAssertEqual(matched[13]?.axIdentifier, "com.example.stats.cpu")
        XCTAssertEqual(matched[21]?.axIdentifier, "com.example.stats.network")
        XCTAssertEqual(matched[23]?.axIdentifier, "com.example.stats.time")
    }

    func testMatchesMismatchedCountsByWidthAndOrderWithoutOverwritingDetailedTargets() {
        let targets: [SlotTargetDescriptor] = [
            SlotTargetDescriptor(slotIndex: 9, ownerPID: 929, slotWidth: 37, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 11, ownerPID: 929, slotWidth: 25, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 12, ownerPID: 929, slotWidth: 25, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 13, ownerPID: 929, slotWidth: 39, hasDetailedMetadata: false),
            SlotTargetDescriptor(slotIndex: 23, ownerPID: 929, slotWidth: 85, hasDetailedMetadata: true)
        ]

        let donors: [SlotDonorMetadata] = [
            SlotDonorMetadata(ownerPID: 929, slotWidth: 37, axIdentifier: "com.example.stats.sensors", title: nil, axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 929, slotWidth: 25, axIdentifier: "com.example.stats.disks", title: nil, axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 929, slotWidth: 25, axIdentifier: "com.example.stats.memory", title: nil, axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 929, slotWidth: 39, axIdentifier: "com.example.stats.cpu", title: nil, axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 929, slotWidth: 78, axIdentifier: "com.example.stats.network", title: nil, axDescription: nil, valueString: nil),
            SlotDonorMetadata(ownerPID: 929, slotWidth: 85, axIdentifier: "com.example.stats.time", title: nil, axDescription: nil, valueString: nil)
        ]

        let matched = SlotMetadataMatcher.match(targets: targets, donors: donors)

        XCTAssertEqual(matched[9]?.axIdentifier, "com.example.stats.sensors")
        XCTAssertEqual(matched[11]?.axIdentifier, "com.example.stats.disks")
        XCTAssertEqual(matched[12]?.axIdentifier, "com.example.stats.memory")
        XCTAssertEqual(matched[13]?.axIdentifier, "com.example.stats.cpu")
        XCTAssertNil(matched[23], "Already-detailed target should not be overwritten")
    }

    func testCulledItemMatcherFindsLeftmostMissingThirdPartyItemsAndPartialMultiItemPIDs() {
        func makeItem(pid: Int32, name: String, axID: String? = nil, x: CGFloat, isSystem: Bool = false) -> DiscoveredMenuBarItem {
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.example.\(name.lowercased()):\(pid)", ownerName: name, axIdentifier: axID, title: name),
                ownerPID: pid,
                bundleIdentifier: "com.example.\(name.lowercased())",
                ownerName: name,
                title: name,
                axDescription: nil,
                axIdentifier: axID,
                cgFrame: CGRect(x: x, y: 0, width: 36, height: 30),
                isSystemItem: isSystem,
                supportsPress: true,
                supportsShowMenu: false,
                discoverySource: .menuBarAgent
            )
        }

        // Wide display has 13 leftmost culled apps + 2 visible/collapsed apps + 6 multi-item stats + 1 system extra
        let siblingItems: [DiscoveredMenuBarItem] = [
            makeItem(pid: 101, name: "Chat", x: 1926),
            makeItem(pid: 102, name: "Mail", x: 1962),
            makeItem(pid: 103, name: "Editor", x: 2000),
            makeItem(pid: 104, name: "Translate", x: 2038),
            makeItem(pid: 105, name: "Assistant", x: 2076),
            makeItem(pid: 106, name: "Drive", x: 2114),
            makeItem(pid: 107, name: "CloudPersonal", x: 2146),
            makeItem(pid: 108, name: "CloudTeam", x: 2182),
            makeItem(pid: 109, name: "CloudBackup", x: 2218),
            makeItem(pid: 110, name: "VPN", x: 2254),
            makeItem(pid: 111, name: "Updater", x: 2292),
            makeItem(pid: 112, name: "Windows", x: 2350),
            makeItem(pid: 113, name: "Capture", x: 2388),
            // Multi-item PID 929: 2 leftmost culled (sensors, disks), 2 present on narrow display (cpu, time)
            makeItem(pid: 929, name: "Stats", axID: "sensors", x: 2450),
            makeItem(pid: 929, name: "Stats", axID: "disks", x: 2490),
            makeItem(pid: 929, name: "Stats", axID: "cpu", x: 2530),
            makeItem(pid: 929, name: "Stats", axID: "time", x: 2570),
            // Present on narrow display
            makeItem(pid: 200, name: "Clipboard", x: 2620),
            // System item on wide display (must never be supplemented as culled third-party item)
            makeItem(pid: 661, name: "SystemExtra", axID: "com.apple.menuextra.wifi", x: 3128, isSystem: true)
        ]

        let targetItems: [DiscoveredMenuBarItem] = [
            makeItem(pid: 929, name: "Stats", axID: "cpu", x: 4483),
            makeItem(pid: 929, name: "Stats", axID: "time", x: 4740),
            makeItem(pid: 200, name: "Clipboard", x: 4522)
        ]

        let culled = CulledItemMatcher.findCulledItems(targetItems: targetItems, siblingItems: siblingItems)

        XCTAssertEqual(culled.count, 15)
        XCTAssertEqual(
            culled.prefix(13).map(\.ownerName),
            ["Chat", "Mail", "Editor", "Translate", "Assistant", "Drive", "CloudPersonal", "CloudTeam", "CloudBackup", "VPN", "Updater", "Windows", "Capture"]
        )
        XCTAssertEqual(culled.suffix(2).compactMap(\.axIdentifier), ["sensors", "disks"])
        XCTAssertFalse(culled.contains(where: { $0.isSystemItem }))
        XCTAssertFalse(culled.contains(where: { $0.ownerPID == 200 }))
    }
}
