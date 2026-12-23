import SwiftUI

/// The walkthrough's opening screen: what Cheerio does, before asking for anything.
struct OnboardingWelcomeStepView: View {
    var onAdvance: () -> Void

    var body: some View {
        OnboardingScaffold(
            symbol: "waveform",
            title: "Welcome to Cheerio",
            subtitle:
                "Your notes stay on this Mac by default. You can connect a server later in Settings → Sync."
        ) {
            VStack(alignment: .leading, spacing: Theme.Space.x4) {
                OnboardingHighlightRow(symbol: "mic.fill", text: "Record both sides of a call")
                OnboardingHighlightRow(symbol: "text.bubble.fill", text: "Follow a live transcript on this Mac")
                OnboardingHighlightRow(symbol: "sparkles", text: "Turn rough notes and the transcript into a summary")
            }
            .frame(maxWidth: 380, alignment: .leading)
        } footer: {
            OnboardingNavBar(primaryLabel: "Get Started", onPrimary: onAdvance)
        }
    }
}
