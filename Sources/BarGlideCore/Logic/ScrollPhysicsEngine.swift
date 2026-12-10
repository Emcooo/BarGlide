import CoreGraphics
import Foundation

/// Framerate-independent horizontal scroll physics engine supporting:
/// - Critically-damped smooth target easing for stepped mouse wheel scrolling
/// - 1:1 direct tracking with subtle rubber-banding at edges for trackpad swipes AND click-and-drag mouse panning
/// - Natural inertial flick coasting on mouse drag release
/// - Smooth spring snap-back on edge overscroll and deterministic 0% idle settlement
public struct ScrollPhysicsEngine: Equatable, Sendable {
    public private(set) var currentOffset: CGFloat
    public private(set) var targetOffset: CGFloat
    public private(set) var maxOffset: CGFloat
    public private(set) var velocity: CGFloat
    public private(set) var isTrackingGesture: Bool
    public private(set) var isCoastingInertia: Bool

    /// Maximum visual rubber-band travel beyond `[0, maxOffset]` during active drag.
    public var maxOverscroll: CGFloat
    /// Exponential smoothing speed for mouse wheel steps and edge snap-back (higher = snappier).
    public var smoothingResponsiveness: CGFloat
    /// Exponential decay rate for free-coasting inertial drag velocity (points/sec per second).
    public var inertiaDecelerationRate: CGFloat
    /// Threshold below which animations settle to exact target and stop ticking.
    public var settleEpsilon: CGFloat

    public init(
        currentOffset: CGFloat = 0,
        maxOffset: CGFloat = 0,
        maxOverscroll: CGFloat = 36,
        smoothingResponsiveness: CGFloat = 16.0,
        inertiaDecelerationRate: CGFloat = 6.2,
        settleEpsilon: CGFloat = 0.2
    ) {
        let clampedMax = max(0, maxOffset)
        let clampedCurrent = min(max(0, currentOffset), clampedMax)
        self.currentOffset = clampedCurrent
        self.targetOffset = clampedCurrent
        self.maxOffset = clampedMax
        self.velocity = 0
        self.isTrackingGesture = false
        self.isCoastingInertia = false
        self.maxOverscroll = max(0, maxOverscroll)
        self.smoothingResponsiveness = max(1, smoothingResponsiveness)
        self.inertiaDecelerationRate = max(1, inertiaDecelerationRate)
        self.settleEpsilon = max(0.01, settleEpsilon)
    }

    /// `true` while the strip still needs per-frame `step(dt:)` updates.
    public var needsAnimationTick: Bool {
        if isTrackingGesture {
            return false
        }
        let distance = abs(targetOffset - currentOffset)
        let outOfBounds = currentOffset < -settleEpsilon || currentOffset > maxOffset + settleEpsilon
        return isCoastingInertia || distance > settleEpsilon || abs(velocity) > 6.0 || outOfBounds
    }

    /// Normalized scroll progress in `0...1` (clamped).
    public var normalizedProgress: CGFloat {
        guard maxOffset > 0.5 else { return 0 }
        return min(max(currentOffset / maxOffset, 0), 1)
    }

    /// Updates the maximum scroll range (e.g. after items refresh or display change).
    public mutating func updateMaxOffset(_ newMaxOffset: CGFloat) {
        maxOffset = max(0, newMaxOffset)
        targetOffset = clamp(targetOffset, min: 0, max: maxOffset)
        if !isTrackingGesture {
            currentOffset = clamp(currentOffset, min: 0, max: maxOffset)
        }
        if maxOffset <= 0 {
            velocity = 0
            isCoastingInertia = false
        }
    }

    /// Jumps immediately to a clamped offset (for example when opening or resetting).
    public mutating func jump(to offset: CGFloat) {
        let clamped = clamp(offset, min: 0, max: maxOffset)
        currentOffset = clamped
        targetOffset = clamped
        velocity = 0
        isTrackingGesture = false
        isCoastingInertia = false
    }

    /// Smoothly scrolls so a given tile range `[minX, maxX]` becomes visible inside `viewportWidth`.
    public mutating func revealRange(minX: CGFloat, maxX: CGFloat, viewportWidth: CGFloat, padding: CGFloat = 12) {
        guard maxOffset > 0 else { return }
        isCoastingInertia = false
        if minX - padding < targetOffset {
            targetOffset = clamp(minX - padding, min: 0, max: maxOffset)
            isTrackingGesture = false
        } else if maxX + padding > targetOffset + viewportWidth {
            targetOffset = clamp(maxX + padding - viewportWidth, min: 0, max: maxOffset)
            isTrackingGesture = false
        }
    }

    /// Applies direct horizontal click-and-drag movement (`delta > 0` scrolls content right / forward).
    public mutating func applyDragDelta(_ delta: CGFloat) {
        isCoastingInertia = false
        velocity = 0
        apply(.continuousDelta(delta: delta, isMomentum: false))
    }

    /// Ends a mouse click-and-drag gesture and starts smooth inertial coasting when released with velocity.
    public mutating func applyDragRelease(velocity releaseVelocity: CGFloat) {
        isTrackingGesture = false
        guard maxOffset > 0 else {
            jump(to: 0)
            return
        }

        // If already pulled past an edge, snap straight back without coasting further out.
        if currentOffset < 0 || currentOffset > maxOffset {
            velocity = 0
            isCoastingInertia = false
            targetOffset = clamp(currentOffset, min: 0, max: maxOffset)
            return
        }

        let clampedVelocity = clamp(releaseVelocity, min: -2800, max: 2800)
        if abs(clampedVelocity) >= 45 {
            velocity = clampedVelocity
            isCoastingInertia = true
            targetOffset = clamp(currentOffset, min: 0, max: maxOffset)
        } else {
            velocity = 0
            isCoastingInertia = false
            targetOffset = clamp(currentOffset, min: 0, max: maxOffset)
        }
    }

    /// Applies a mapped horizontal scroll command.
    public mutating func apply(_ command: HorizontalScrollCommand) {
        switch command {
        case .none:
            break

        case .smoothStep(let delta):
            isTrackingGesture = false
            isCoastingInertia = false
            guard maxOffset > 0 else {
                targetOffset = 0
                return
            }
            let unclamped = targetOffset + delta
            targetOffset = clamp(unclamped, min: 0, max: maxOffset)

            // Provide immediate elastic edge feedback when a mouse wheel pushes against an active boundary
            // so the strip visibly responds instead of appearing frozen at `0` or `maxOffset`.
            if unclamped > maxOffset && currentOffset >= maxOffset - 1.0 && maxOverscroll > 0 {
                let bounceCap = min(maxOverscroll * 0.45, 14.0)
                let nudge = min(11.0, (unclamped - maxOffset) * 0.28)
                currentOffset = min(maxOffset + bounceCap, currentOffset + nudge)
            } else if unclamped < 0 && currentOffset <= 1.0 && maxOverscroll > 0 {
                let bounceCap = min(maxOverscroll * 0.45, 14.0)
                let nudge = max(-11.0, unclamped * 0.28)
                currentOffset = max(-bounceCap, currentOffset + nudge)
            }

        case .continuousDelta(let delta, let isMomentum):
            isCoastingInertia = false
            guard maxOffset > 0 else {
                targetOffset = 0
                currentOffset = 0
                velocity = 0
                return
            }

            if isMomentum {
                isTrackingGesture = false
                let proposed = currentOffset + delta
                if proposed < 0 || proposed > maxOffset {
                    let clamped = clamp(proposed, min: 0, max: maxOffset)
                    let excess = proposed - clamped
                    currentOffset = clamped + dampenedOverscroll(excess * 0.35)
                    targetOffset = clamped
                } else {
                    currentOffset = proposed
                    targetOffset = proposed
                }
            } else {
                isTrackingGesture = true
                let proposed = currentOffset + delta
                if proposed < 0 {
                    currentOffset = -dampenedOverscroll(-proposed)
                    targetOffset = 0
                } else if proposed > maxOffset {
                    currentOffset = maxOffset + dampenedOverscroll(proposed - maxOffset)
                    targetOffset = maxOffset
                } else {
                    currentOffset = proposed
                    targetOffset = proposed
                }
            }

        case .gestureEnded:
            isTrackingGesture = false
            isCoastingInertia = false
            targetOffset = clamp(currentOffset, min: 0, max: maxOffset)
        }
    }

    /// Advances smooth mouse-wheel easing, inertial drag coasting, or overscroll snap-back by `dt` seconds.
    @discardableResult
    public mutating func step(dt rawDeltaTime: TimeInterval) -> Bool {
        guard !isTrackingGesture else { return false }

        let dt = CGFloat(min(max(rawDeltaTime, 1.0 / 240.0), 1.0 / 15.0))
        let previous = currentOffset

        if isCoastingInertia {
            let decay = exp(-inertiaDecelerationRate * dt)
            let displacement = velocity * dt
            let proposed = currentOffset + displacement
            velocity *= decay

            if proposed < 0 || proposed > maxOffset {
                // Softly arrest inertia at the boundary and transition into spring snap-back.
                let clamped = clamp(proposed, min: 0, max: maxOffset)
                let excess = proposed - clamped
                currentOffset = clamped + dampenedOverscroll(excess * 0.5)
                targetOffset = clamped
                velocity = 0
                isCoastingInertia = false
            } else {
                currentOffset = proposed
                targetOffset = proposed
                if abs(velocity) < 12.0 {
                    velocity = 0
                    isCoastingInertia = false
                    targetOffset = clamp(currentOffset, min: 0, max: maxOffset)
                }
            }
            return abs(currentOffset - previous) > 0.001
        }

        targetOffset = clamp(targetOffset, min: 0, max: maxOffset)
        let diff = targetOffset - currentOffset

        if abs(diff) <= settleEpsilon && abs(velocity) <= 6.0 {
            currentOffset = targetOffset
            velocity = 0
            return abs(currentOffset - previous) > 0.001
        }

        let factor = 1.0 - exp(-smoothingResponsiveness * dt)
        let nextOffset = currentOffset + diff * factor
        velocity = (nextOffset - currentOffset) / dt
        currentOffset = nextOffset

        if abs(targetOffset - currentOffset) <= settleEpsilon {
            currentOffset = targetOffset
            velocity = 0
        }

        return abs(currentOffset - previous) > 0.001
    }

    private func dampenedOverscroll(_ rawOverscroll: CGFloat) -> CGFloat {
        guard maxOverscroll > 0 else { return 0 }
        let positive = max(0, rawOverscroll)
        return maxOverscroll * (1.0 - exp(-positive / (maxOverscroll * 1.4)))
    }

    private func clamp(_ value: CGFloat, min minValue: CGFloat, max maxValue: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value, minValue), maxValue)
    }
}
