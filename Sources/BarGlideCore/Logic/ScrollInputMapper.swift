import CoreGraphics
import Foundation

/// Phase of a continuous trackpad / Magic Mouse scroll gesture.
public enum ScrollGesturePhase: UInt, Equatable, Sendable {
    case none = 0
    case began = 1
    case stationary = 2
    case changed = 4
    case ended = 8
    case cancelled = 16
    case mayBegin = 32

    public init(rawEventPhase: UInt) {
        if let exact = ScrollGesturePhase(rawValue: rawEventPhase) {
            self = exact
        } else if rawEventPhase & Self.cancelled.rawValue != 0 {
            self = .cancelled
        } else if rawEventPhase & Self.ended.rawValue != 0 {
            self = .ended
        } else if rawEventPhase & Self.changed.rawValue != 0 {
            self = .changed
        } else if rawEventPhase & Self.began.rawValue != 0 {
            self = .began
        } else if rawEventPhase & Self.mayBegin.rawValue != 0 {
            self = .mayBegin
        } else {
            self = .none
        }
    }
}

/// Platform-independent scroll wheel sample extracted from either `NSEvent` or `CGEvent`.
public struct ScrollWheelSample: Equatable, Sendable {
    /// Horizontal scroll delta (trackpad left/right or tilt wheel).
    public let deltaX: CGFloat
    /// Vertical scroll delta (mouse wheel up/down or trackpad up/down).
    public let deltaY: CGFloat
    /// `true` for trackpad / Magic Mouse pixel-precise gestures; `false` for discrete notched mouse wheels.
    public let isContinuous: Bool
    /// System "Natural Scrolling" flag (`NSEvent.isDirectionInvertedFromDevice`).
    public let isDirectionInvertedFromDevice: Bool
    /// Direct finger-contact phase.
    public let phase: ScrollGesturePhase
    /// System inertia / momentum phase after lifting fingers from the trackpad.
    public let momentumPhase: ScrollGesturePhase

    public init(
        deltaX: CGFloat,
        deltaY: CGFloat,
        isContinuous: Bool,
        isDirectionInvertedFromDevice: Bool = true,
        phase: ScrollGesturePhase = .none,
        momentumPhase: ScrollGesturePhase = .none
    ) {
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.isContinuous = isContinuous
        self.isDirectionInvertedFromDevice = isDirectionInvertedFromDevice
        self.phase = phase
        self.momentumPhase = momentumPhase
    }
}

/// Normalized horizontal scrolling command fed into `ScrollPhysicsEngine`.
public enum HorizontalScrollCommand: Equatable, Sendable {
    /// Ignore (below dead-zone or neutral gesture phase).
    case none
    /// Smoothly animate target scroll offset by `delta` points (discrete mouse wheel).
    case smoothStep(delta: CGFloat)
    /// Apply direct continuous trackpad offset change `delta` points (`isMomentum` indicates OS inertia).
    case continuousDelta(delta: CGFloat, isMomentum: Bool)
    /// Finger lifted or gesture cancelled; trigger edge snap-back if currently overscrolled.
    case gestureEnded
}

/// Maps both discrete mouse wheel (vertical up/down -> horizontal left/right) and
/// continuous trackpad (horizontal left/right swipe, with optional vertical fallback)
/// into smooth horizontal scroll commands.
public enum ScrollInputMapper {
    /// Default horizontal distance moved per discrete mouse wheel unit at `sensitivity = 1.0`.
    public static let defaultDiscretePointsPerUnit: CGFloat = 44
    /// Minimum point delta required before a vertical continuous menu bar scroll opens BarGlide.
    public static let menuBarRevealThreshold: CGFloat = 1.5
    /// Lower threshold for explicit horizontal continuous scrolling (e.g. Logitech thumb wheel / Trackpad horizontal swipe).
    public static let horizontalMenuBarRevealThreshold: CGFloat = 0.5

    public static func map(
        sample: ScrollWheelSample,
        settings: BarGlideSettings,
        discretePointsPerUnit: CGFloat = defaultDiscretePointsPerUnit
    ) -> HorizontalScrollCommand {
        let sensitivity = CGFloat(BarGlideSettings.clampedSensitivity(settings.scrollSensitivity))

        if sample.isContinuous {
            if sample.phase == .ended || sample.phase == .cancelled || sample.momentumPhase == .ended || sample.momentumPhase == .cancelled {
                if abs(sample.deltaX) < 0.05 && abs(sample.deltaY) < 0.05 {
                    return .gestureEnded
                }
            }

            let isTrackpadGesture = sample.phase != .none || sample.momentumPhase != .none

            // Smooth mouse-wheel utilities (e.g., Logi Options+ / Mos) emit `isContinuous == true`
            // with `phase == .none` and `momentumPhase == .none`, and never emit `.ended`.
            // Route them through `.smoothStep` so scroll physics glides briskly and never locks `isTrackingGesture`.
            if !isTrackpadGesture {
                let isVertical = abs(sample.deltaY) > abs(sample.deltaX)
                let primaryDelta: CGFloat
                if !isVertical || !settings.mapVerticalWheelToHorizontal {
                    primaryDelta = -sample.deltaX
                } else {
                    let directionSign: CGFloat = settings.invertMouseWheelDirection ? -1 : 1
                    primaryDelta = -sample.deltaY * directionSign
                }

                guard abs(primaryDelta) >= 0.2 else {
                    return .none
                }

                let boosted = primaryDelta * sensitivity * 2.2
                let minStep: CGFloat = 18.0 * sensitivity
                let step = abs(boosted) < minStep ? (boosted >= 0 ? minStep : -minStep) : boosted
                return .smoothStep(delta: step)
            }

            let isMomentum = sample.momentumPhase == .changed || sample.momentumPhase == .began
            let primaryDelta: CGFloat
            if abs(sample.deltaX) >= abs(sample.deltaY) || !settings.mapVerticalWheelToHorizontal {
                // Trackpad horizontal swipe: in AppKit/CG, swiping content left produces negative deltaX
                // when natural scrolling is active, so moving scrollOffset forward is `-deltaX`.
                primaryDelta = -sample.deltaX
            } else {
                // Vertical trackpad scroll inside the horizontal bar also glides horizontally.
                primaryDelta = -sample.deltaY
            }

            let scaled = primaryDelta * sensitivity
            guard abs(scaled) >= 0.05 else {
                return (sample.phase == .ended || sample.phase == .cancelled) ? .gestureEnded : .none
            }
            return .continuousDelta(delta: scaled, isMomentum: isMomentum)
        } else {
            // Discrete mouse wheel: map vertical wheel (up/down) to horizontal glide (left/right),
            // while also respecting mice that have a dedicated horizontal tilt wheel.
            let rawDelta: CGFloat
            if abs(sample.deltaX) > abs(sample.deltaY) {
                rawDelta = -sample.deltaX
            } else if settings.mapVerticalWheelToHorizontal {
                // Wheel down (negative deltaY in standard mouse wheel) -> glide right (+offset).
                rawDelta = -sample.deltaY
            } else {
                rawDelta = -sample.deltaX
            }

            guard abs(rawDelta) >= 0.01 else {
                return .none
            }

            let directionSign: CGFloat = settings.invertMouseWheelDirection ? -1 : 1
            let step = rawDelta * discretePointsPerUnit * sensitivity * directionSign
            return .smoothStep(delta: step)
        }
    }

    /// Returns whether a scroll sample in the top menu bar zone is strong enough to reveal the bar.
    public static func shouldRevealBar(
        for sample: ScrollWheelSample,
        settings: BarGlideSettings
    ) -> Bool {
        guard settings.enableMenuBarScrollTrigger else { return false }

        // Never pop open the bar on residual momentum events after the user scrolled another window.
        if sample.momentumPhase != .none {
            return false
        }

        if !sample.isContinuous {
            let magnitude = settings.mapVerticalWheelToHorizontal
                ? max(abs(sample.deltaX), abs(sample.deltaY))
                : abs(sample.deltaX)
            return magnitude >= 0.1
        }

        if abs(sample.deltaX) > abs(sample.deltaY) {
            return abs(sample.deltaX) >= horizontalMenuBarRevealThreshold
        }

        let magnitude = settings.mapVerticalWheelToHorizontal
            ? max(abs(sample.deltaX), abs(sample.deltaY))
            : abs(sample.deltaX)
        return magnitude >= menuBarRevealThreshold
    }
}
