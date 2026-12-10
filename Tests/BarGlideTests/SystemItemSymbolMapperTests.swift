import BarGlideCore
import XCTest

final class SystemItemSymbolMapperTests: XCTestCase {
    func testMapsCommonAppleMenuExtraIdentifiers() {
        XCTAssertEqual(SystemItemSymbolMapper.symbolName(forIdentifier: "com.apple.menuextra.wifi"), "wifi")
        XCTAssertEqual(SystemItemSymbolMapper.localizedName(forIdentifier: "com.apple.menuextra.wifi"), "Wi-Fi")

        XCTAssertEqual(SystemItemSymbolMapper.symbolName(forIdentifier: "com.apple.menuextra.battery"), "battery.100percent")
        XCTAssertEqual(SystemItemSymbolMapper.localizedName(forIdentifier: "com.apple.menuextra.controlcenter"), "Control Center")
        XCTAssertEqual(SystemItemSymbolMapper.localizedName(forIdentifier: "com.apple.menuextra.clock"), "Clock")
    }

    func testUnknownIdentifierReturnsNil() {
        XCTAssertNil(SystemItemSymbolMapper.descriptor(forIdentifier: nil))
        XCTAssertNil(SystemItemSymbolMapper.descriptor(forIdentifier: ""))
        XCTAssertNil(SystemItemSymbolMapper.descriptor(forIdentifier: "com.thirdparty.customstatus"))
    }
}
