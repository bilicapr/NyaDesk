import Foundation
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
    func testVideoHeaderReadsUnalignedLittleEndianFields() throws {
        let bytes: [UInt8] = [
            0x34, 0x12, 0, 0, 0, 0, 0, 0,
            0x78, 0x56, 0, 0, 0, 0, 0, 0,
            0x0c, 2, 0x80, 0x07, 0x38, 0x04,
            0xff, 0x01, 0, 0, 0, 0, 0, 0,
            0x65,
        ]
        let header = try XCTUnwrap(bytes.withUnsafeBytes { IOSFrameHeader($0) })
        XCTAssertEqual(header.session, 0x1234)
        XCTAssertEqual(header.sequence, 0x5678)
        XCTAssertEqual(header.codec, 1)
        XCTAssertTrue(header.changedScreen)
        XCTAssertEqual(header.screen, 2)
        XCTAssertEqual(header.width, 1920)
        XCTAssertEqual(header.height, 1080)
        XCTAssertEqual(header.pts, 0x01ff)
        XCTAssertNil(Data(bytes.dropLast()).withUnsafeBytes { IOSFrameHeader($0) })
    }

    func testAnnexBAccessUnitPreservesNALUnitsAndWritesBigEndianLengths() {
        let packet = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0x10, 0, 0, 0, 1, 0x65, 0x32])
        let units = AnnexB.units(packet)
        XCTAssertEqual(units, [Data([0x67, 0x42]), Data([0x68, 0x10]), Data([0x65, 0x32])])
        XCTAssertEqual(AnnexB.lengthPrefixed(units), Data([0, 0, 0, 2, 0x67, 0x42, 0, 0, 0, 2, 0x68, 0x10, 0, 0, 0, 2, 0x65, 0x32]))
    }

    func testPairingCodePreservesCaseAndDeviceIDNormalizesSeparators() {
        XCTAssertEqual(IOSTarget.parse(" aBc123 "), IOSTarget(value: "aBc123", isCode: true))
        XCTAssertEqual(IOSTarget.parse("ab2-cd3-ef4"), IOSTarget(value: "AB2CD3EF4", isCode: false))
        XCTAssertNil(IOSTarget.parse("ab2-cd3-ef0"))
    }

    func testBackgroundDisconnectEndsOnlyAnActiveSessionVisibly() {
        // Dart's SessionRouter keeps the remote page (and Reconnect button)
        // for terminal phases; "idle" would remove it. A backgrounded app
        // with no session must stay idle so the home screen has no stale card.
        XCTAssertEqual(IOSClient.backgroundPhase(session: "42"), "closed")
        XCTAssertEqual(IOSClient.backgroundPhase(session: ""), "idle")
    }
}
