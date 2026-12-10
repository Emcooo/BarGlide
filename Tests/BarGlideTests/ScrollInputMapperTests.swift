import BarGlideCore
import CoreGraphics
import XCTest

final class ScrollInputMapperTests: XCTestCase {
    func testDiscreteVerticalMouseWheelMapsToHorizontalSmoothStep() {
        let settings = BarGlideSettings(
            mapVerticalWheelToHorizontal: true,
            invertMouseWheelDirection: false,
            scrollSensitivity: 1.0
        )

        // Wheel down (negative deltaY) glides right (+delta)
        let downSample = ScrollWheelSample(deltaX: 0, deltaY: -1, isContinuous: false)
        XCTAssertEqual(
            ScrollInputMapper.map(sample: downSample, settings: settings),
            .smoothStep(delta: ScrollInputMapper.defaultDiscretePointsPerUnit)
        )

        // Wheel up (positive deltaY) glides left (-delta)
        let upSample = ScrollWheelSample(deltaX: 0, deltaY: 1, isContinuous: false)
        XCTAssertEqual(
            ScrollInputMapper.map(sample: upSample, settings: settings),
            .smoothStep(delta: -ScrollInputMapper.defaultDiscretePointsPerUnit)
        )
    }

    func testDiscreteMouseWheelInversionAndSensitivity() {
        let settings = BarGlideSettings(
            mapVerticalWheelToHorizontal: true,
            invertMouseWheelDirection: true,
            scrollSensitivity: 1.5
        )
        let downSample = ScrollWheelSample(deltaX: 0, deltaY: -1, isContinuous: false)
        XCTAssertEqual(
            ScrollInputMapper.map(sample: downSample, settings: settings),
            .smoothStep(delta: -ScrollInputMapper.defaultDiscretePointsPerUnit * 1.5)
        )
    }

    func testContinuousTrackpadHorizontalSwipeMapsDirectly() {
        let settings = BarGlideSettings(scrollSensitivity: 1.0)
        let swipe = ScrollWheelSample(
            deltaX: -14.5,
            deltaY: 1.2,
            isContinuous: true,
            phase: .changed,
            momentumPhase: .none
        )

        XCTAssertEqual(
            ScrollInputMapper.map(sample: swipe, settings: settings),
            .continuousDelta(delta: 14.5, isMomentum: false)
        )
    }

    func testContinuousTrackpadMomentumAndGestureEnd() {
        let settings = BarGlideSettings(scrollSensitivity: 1.0)
        let momentum = ScrollWheelSample(
            deltaX: -6.0,
            deltaY: 0,
            isContinuous: true,
            phase: .none,
            momentumPhase: .changed
        )
        XCTAssertEqual(
            ScrollInputMapper.map(sample: momentum, settings: settings),
            .continuousDelta(delta: 6.0, isMomentum: true)
        )

        let ended = ScrollWheelSample(
            deltaX: 0,
            deltaY: 0,
            isContinuous: true,
            phase: .ended,
            momentumPhase: .none
        )
        XCTAssertEqual(
            ScrollInputMapper.map(sample: ended, settings: settings),
            .gestureEnded
        )
    }

    func testMenuBarRevealRejectsMomentumAndTinyAccidentalBrushes() {
        let settings = BarGlideSettings(enableMenuBarScrollTrigger: true)

        let momentumEvent = ScrollWheelSample(
            deltaX: -20,
            deltaY: 0,
            isContinuous: true,
            phase: .none,
            momentumPhase: .changed
        )
        XCTAssertFalse(ScrollInputMapper.shouldRevealBar(for: momentumEvent, settings: settings))

        let microBrush = ScrollWheelSample(deltaX: 0.4, deltaY: 0.2, isContinuous: true, phase: .changed)
        XCTAssertFalse(ScrollInputMapper.shouldRevealBar(for: microBrush, settings: settings))

        let intentionalSwipe = ScrollWheelSample(deltaX: -4.0, deltaY: 0, isContinuous: true, phase: .changed)
        XCTAssertTrue(ScrollInputMapper.shouldRevealBar(for: intentionalSwipe, settings: settings))

        let mouseWheelTick = ScrollWheelSample(deltaX: 0, deltaY: -1, isContinuous: false)
        XCTAssertTrue(ScrollInputMapper.shouldRevealBar(for: mouseWheelTick, settings: settings))
    }

    func testSmoothContinuousMouseWheelWithoutPhaseMapsToSmoothStepAndNeverLocksGestureTracking() {
        let settings = BarGlideSettings(
            mapVerticalWheelToHorizontal: true,
            invertMouseWheelDirection: false,
            scrollSensitivity: 1.0
        )
        // Emulates Logi Options+ / smooth mouse wheel: continuous pixel deltas with phase == .none & momentumPhase == .none
        let smoothWheelDown = ScrollWheelSample(
            deltaX: 0,
            deltaY: -4.0,
            isContinuous: true,
            phase: .none,
            momentumPhase: .none
        )

        let command = ScrollInputMapper.map(sample: smoothWheelDown, settings: settings)
        guard case .smoothStep(let delta) = command else {
            return XCTFail("Expected .smoothStep for phaseless continuous mouse wheel, got \(command)")
        }
        XCTAssertGreaterThanOrEqual(delta, 18.0)

        var physics = ScrollPhysicsEngine(currentOffset: 0, maxOffset: 400)
        physics.apply(command)
        XCTAssertFalse(physics.isTrackingGesture)
        XCTAssertTrue(physics.needsAnimationTick)
    }

    func testLogitechThumbWheelHorizontalSubPixelContinuousEventsRevealAndScroll() {
        let settings = BarGlideSettings(
            enableMenuBarScrollTrigger: true,
            mapVerticalWheelToHorizontal: true,
            invertMouseWheelDirection: false,
            scrollSensitivity: 1.0
        )

        // Sub-pixel horizontal tick recovered from FixedPtDeltaAxis2 * 10.0 (phase: .changed, no .ended)
        let smallHorizontalTick = ScrollWheelSample(
            deltaX: 0.6,
            deltaY: 0,
            isContinuous: true,
            phase: .changed,
            momentumPhase: .none
        )
        XCTAssertTrue(ScrollInputMapper.shouldRevealBar(for: smallHorizontalTick, settings: settings))

        let thumbWheelScroll = ScrollWheelSample(
            deltaX: 4.5,
            deltaY: 0,
            isContinuous: true,
            phase: .changed,
            momentumPhase: .none
        )
        XCTAssertEqual(
            ScrollInputMapper.map(sample: thumbWheelScroll, settings: settings),
            .continuousDelta(delta: -4.5, isMomentum: false)
        )

        let thumbWheelRight = ScrollWheelSample(
            deltaX: -4.5,
            deltaY: 0,
            isContinuous: true,
            phase: .changed,
            momentumPhase: .none
        )
        XCTAssertEqual(
            ScrollInputMapper.map(sample: thumbWheelRight, settings: settings),
            .continuousDelta(delta: 4.5, isMomentum: false)
        )
    }
}
