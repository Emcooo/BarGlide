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
}
