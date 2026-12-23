import SwiftUI

/// The animated backdrop shared by the welcome page and AI mode's empty states.
/// Reads `welcomeReduceMotion` (system Reduce Motion or Umbra's "Disable animation"
/// preference, set by the parent) and holds still while the window isn't active.
struct IDEWelcomeBackdrop: View {
    let kind: IDEWelcomeBackground
    let parallax: IDEWelcomeParallax
    let animationDisabled: Bool
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    var body: some View {
        backdrop
            .environment(\.welcomeReduceMotion, systemReduceMotion || animationDisabled)
    }

    @ViewBuilder private var backdrop: some View {
        switch kind {
        case .starfield:
            IDEWelcomeStarfield(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .deepSpace:
            IDEWelcomeDeepSpace(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .gradientWaves:
            IDEWelcomeGradientWaves(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .moltenMetal:
            IDEWelcomeMoltenMetal(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .galaxy:
            IDEWelcomeGalaxy(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .liquidChrome:
            IDEWelcomeLiquidChrome(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .evilEye:
            IDEWelcomeEvilEye(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .pixelSnow:
            IDEWelcomePixelSnow(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .particles:
            IDEWelcomeParticles(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .dotField:
            IDEWelcomeDotField(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .aeroShards:
            IDEWelcomeAeroShards(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .balatro:
            IDEWelcomeBalatro(parallax: parallax)
                .background(IDEWelcomePalette.surface)
        case .none:
            IDEWelcomePalette.surface
        }
    }
}
