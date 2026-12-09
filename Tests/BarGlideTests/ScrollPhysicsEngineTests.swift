import BarGlideCore
import CoreGraphics
import XCTest

final class ScrollPhysicsEngineTests: XCTestCase {
    func testSmoothStepConvergesToTargetAndSettlesIdle() {
        var engine = ScrollPhysicsEngine(currentOffset: 0, maxOffset: 300)
        engine.apply(.smoothStep(delta: 120))

        XCTAssertEqual(engine.targetOffset, 120, accuracy: 0.001)
        XCTAssertTrue(engine.needsAnimationTick)

        var ticks = 0
        while engine.needsAnimationTick && ticks < 240 {
            engine.step(dt: 1.0 / 120.0)
            ticks += 1
        }

        XCTAssertEqual(engine.currentOffset, 120, accuracy: 0.25)
        XCTAssertFalse(engine.needsAnimationTick)
        XCTAssertEqual(engine.velocity, 0, accuracy: 0.001)
    }

    func testSmoothStepClampsAtBothEnds() {
        var engine = ScrollPhysicsEngine(currentOffset: 50, maxOffset: 200)

        engine.apply(.smoothStep(delta: 900))
        XCTAssertEqual(engine.targetOffset, 200, accuracy: 0.001)

        engine.apply(.smoothStep(delta: -900))
        XCTAssertEqual(engine.targetOffset, 0, accuracy: 0.001)
    }

    func testTrackpadOverscrollRubberBandsAndSnapsBackOnGestureEnd() {
        var engine = ScrollPhysicsEngine(currentOffset: 0, maxOffset: 200, maxOverscroll: 32)
        engine.apply(.continuousDelta(delta: -80, isMomentum: false))

        // Rubber-banded negative offset is strictly bounded by -maxOverscroll
        XCTAssertLessThan(engine.currentOffset, 0)
        XCTAssertGreaterThan(engine.currentOffset, -32)
        XCTAssertTrue(engine.isTrackingGesture)

        engine.apply(.gestureEnded)
        XCTAssertFalse(engine.isTrackingGesture)
        XCTAssertTrue(engine.needsAnimationTick)

        for _ in 0..<180 where engine.needsAnimationTick {
            engine.step(dt: 1.0 / 120.0)
        }

        XCTAssertEqual(engine.currentOffset, 0, accuracy: 0.25)
        XCTAssertFalse(engine.needsAnimationTick)
    }

    func testZeroOverflowRemainsStationary() {
        var engine = ScrollPhysicsEngine(currentOffset: 0, maxOffset: 0)
        engine.apply(.smoothStep(delta: 50))
        engine.apply(.continuousDelta(delta: 20, isMomentum: false))

        XCTAssertEqual(engine.currentOffset, 0)
        XCTAssertEqual(engine.targetOffset, 0)
        XCTAssertFalse(engine.needsAnimationTick)
    }
}
