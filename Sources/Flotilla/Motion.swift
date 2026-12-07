import SwiftUI

/// Shared motion vocabulary.
///
/// Summoning the overlay and raising a lane by number are keyboard actions taken 100+ times a
/// day, so they are instant — never animated. Motion is spent on feedback the user is waiting on:
/// hover, a dragged card lifting and settling, and the New Status panel. Callers gate on
/// `accessibilityReduceMotion`, keeping opacity changes and dropping movement.
enum Motion {
    /// Strong ease-out, ≈ cubic-bezier(0.23, 1, 0.32, 1): starts fast, so it reads as responsive.
    static func enter(_ duration: Double = 0.18) -> Animation {
        .timingCurve(0.23, 1, 0.32, 1, duration: duration)
    }

    /// Exits run about a third faster than the matching enter.
    static func exit(_ duration: Double = 0.12) -> Animation {
        .timingCurve(0.23, 1, 0.32, 1, duration: duration)
    }

    static let hover: Animation = .easeOut(duration: 0.13)

    static let press: Animation = .easeOut(duration: 0.1)

    /// A card picked up for a drag.
    static let lift: Animation = .spring(response: 0.22, dampingFraction: 0.8)

    /// Cards gliding into new slots after a drop, and a rejected drop gliding home.
    static let settle: Animation = .spring(response: 0.34, dampingFraction: 0.86)
}
