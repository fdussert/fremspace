import XCTest
@testable import FremspaceCore

final class WholeAppMoveTests: XCTestCase {
    private let frame = CGRect(x: 0, y: 0, width: 800, height: 600)

    private func window(_ id: UInt32, _ spaces: [UInt64]) -> AppWindow {
        AppWindow(id: id, spaces: spaces, frame: frame)
    }

    func testAnAppMovesWhenNoOtherWindowIsCarriedAlong() {
        XCTAssertTrue(canMoveWholeApp([window(1, [4])], to: 5, sending: [1]))
        XCTAssertTrue(canMoveWholeApp([window(1, [4]), window(2, [5])], to: 5, sending: [1]))
        XCTAssertTrue(canMoveWholeApp([window(1, [4]), window(2, [3])], to: 5, sending: [1, 2]))
    }

    func testAnAppWithAWindowThatStaysElsewhereDoesNotMove() {
        XCTAssertFalse(canMoveWholeApp([window(1, [4]), window(2, [4])], to: 5, sending: [1]))
        // On every desktop, the one asked for included.
        XCTAssertFalse(canMoveWholeApp([window(1, [4]), window(2, [4, 5])], to: 5, sending: [1]))
    }

    func testWindowsNobodySeesDoNotHoldAnAppBack() {
        let tiny = AppWindow(id: 2, spaces: [4], frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        let clear = AppWindow(id: 3, spaces: [4], frame: frame, alpha: 0)
        XCTAssertTrue(canMoveWholeApp([window(1, [4]), tiny, clear, window(4, [])], to: 5, sending: [1]))
    }
}
