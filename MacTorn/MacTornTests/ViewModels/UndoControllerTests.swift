import SwiftUI
import XCTest
@testable import MacTorn

@MainActor
final class UndoControllerTests: XCTestCase {

    func testDefaultWindowIsSixSeconds() {
        XCTAssertEqual(UndoController<String>.window, .seconds(6))
    }

    func testScheduleRunsActionSetsPendingAndPostsAnnouncement() {
        var announcements: [String] = []
        let controller = UndoController<String>(window: .seconds(60)) { message in
            announcements.append(message)
        }
        var actionExecuted = false

        controller.schedule(
            "Xanax",
            reduceMotion: true,
            announcement: "Xanax removed. Undo available."
        ) {
            actionExecuted = true
        }

        XCTAssertTrue(actionExecuted)
        XCTAssertEqual(controller.pending, "Xanax")
        XCTAssertEqual(announcements, ["Xanax removed. Undo available."])

        controller.reset()
    }

    func testUndoRestoresPendingClearsStateAndPostsAnnouncement() {
        var announcements: [String] = []
        let controller = UndoController<String>(window: .seconds(60)) { message in
            announcements.append(message)
        }
        var restored: [String] = []

        controller.schedule(
            "Hospital",
            reduceMotion: true,
            announcement: "Hospital removed. Undo available."
        ) {}

        controller.undo(
            reduceMotion: true,
            announcement: { "\($0) restored." }
        ) { item in
            restored.append(item)
        }

        XCTAssertEqual(restored, ["Hospital"])
        XCTAssertNil(controller.pending)
        XCTAssertEqual(announcements, [
            "Hospital removed. Undo available.",
            "Hospital restored."
        ])
    }

    func testUndoWhenNothingPendingIsNoOpAndDoesNotAnnounce() {
        var announcements: [String] = []
        let controller = UndoController<String>(window: .seconds(60)) { message in
            announcements.append(message)
        }
        var restoreCalled = false

        controller.undo(
            reduceMotion: true,
            announcement: { "\($0) restored." }
        ) { _ in
            restoreCalled = true
        }

        XCTAssertFalse(restoreCalled)
        XCTAssertNil(controller.pending)
        XCTAssertTrue(announcements.isEmpty)
    }

    func testResetCancelsPendingWithoutAnnouncement() {
        var announcements: [String] = []
        let controller = UndoController<String>(window: .seconds(60)) { message in
            announcements.append(message)
        }

        controller.schedule(
            "Target A",
            reduceMotion: true,
            announcement: "Target A removed. Undo available."
        ) {}

        controller.reset()

        XCTAssertNil(controller.pending)
        XCTAssertEqual(announcements, ["Target A removed. Undo available."])

        var restoreCalled = false
        controller.undo(reduceMotion: true, announcement: { "\($0) restored." }) { _ in
            restoreCalled = true
        }
        XCTAssertFalse(restoreCalled)
        XCTAssertEqual(announcements, ["Target A removed. Undo available."])
    }

    func testAutoDismissClearsPendingAfterWindowWithoutAnnouncement() async {
        var announcements: [String] = []
        let controller = UndoController<String>(window: .milliseconds(40)) { message in
            announcements.append(message)
        }

        controller.schedule(
            "Thread 1",
            reduceMotion: true,
            announcement: "Thread 1 removed. Undo available."
        ) {}

        XCTAssertEqual(controller.pending, "Thread 1")

        for _ in 0..<40 where controller.pending != nil {
            try? await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertNil(controller.pending)
        XCTAssertEqual(announcements, ["Thread 1 removed. Undo available."])
    }

    func testSchedulingSecondItemCancelsFirstTimeoutAndReplacesPending() async {
        var announcements: [String] = []
        let controller = UndoController<String>(window: .milliseconds(500)) { message in
            announcements.append(message)
        }

        controller.schedule(
            "Item A",
            reduceMotion: true,
            announcement: "Item A removed. Undo available."
        ) {}

        try? await Task.sleep(for: .milliseconds(200))

        controller.schedule(
            "Item B",
            reduceMotion: true,
            announcement: "Item B removed. Undo available."
        ) {}

        // Past Item A's 500ms window (~550ms total), still within Item B's 500ms window (~350ms).
        try? await Task.sleep(for: .milliseconds(350))

        XCTAssertEqual(controller.pending, "Item B")

        var restored: [String] = []
        controller.undo(reduceMotion: true, announcement: { "\($0) restored." }) { item in
            restored.append(item)
        }

        XCTAssertEqual(restored, ["Item B"])
        XCTAssertNil(controller.pending)
        XCTAssertEqual(announcements, [
            "Item A removed. Undo available.",
            "Item B removed. Undo available.",
            "Item B restored."
        ])
    }

    func testEmptyOrNilAnnouncementDoesNotDispatchHook() {
        var announcements: [String] = []
        let controller = UndoController<String>(window: .seconds(60)) { message in
            announcements.append(message)
        }

        controller.schedule("Silent 1", reduceMotion: true, announcement: nil) {}
        controller.undo(reduceMotion: true, announcement: nil) { _ in }

        controller.schedule("Silent 2", reduceMotion: true, announcement: "") {}
        controller.undo(reduceMotion: true, announcement: { _ in "" }) { _ in }

        XCTAssertTrue(announcements.isEmpty)
    }

    func testBoardMotionAnimationRespectsReduceMotion() {
        let tokens = [
            Board.Motion.snappy,
            Board.Motion.disclosure,
            Board.Motion.overlay,
            Board.Motion.banner,
        ]
        for token in tokens {
            XCTAssertEqual(Board.Motion.animation(token, reduceMotion: false), token)
            XCTAssertNil(Board.Motion.animation(token, reduceMotion: true))
        }
    }

    func testBoardMotionPerformExecutesAndReturnsUnderBothMotionSettings() {
        let standardResult = Board.Motion.perform(Board.Motion.disclosure, reduceMotion: false) {
            "standard"
        }
        let reducedResult = Board.Motion.perform(Board.Motion.snappy, reduceMotion: true) {
            "reduced"
        }

        XCTAssertEqual(standardResult, "standard")
        XCTAssertEqual(reducedResult, "reduced")
    }
}
