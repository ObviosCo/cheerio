import SwiftUI

/// The walkthrough's opening screen: what Cheerio does, before asking for anything.
struct OnboardingWelcomeStepView: View {
    var onAdvance: () -> Void

    var body: some View {
        OnboardingScaffold(
            symbol: "waveform",
            title: "Welcome to Cheerio",
            subtitle:
                "Meeting notes stay on this Mac by default. To find your notes on another device, connect a Cheerio server in Settings → Sync."
        ) {
            VStack(alignment: .leading, spacing: 14) {
                OnboardingHighlightRow(symbol: "mic.fill", text: "Records both sides of the call — you and everyone else")
                OnboardingHighlightRow(symbol: "text.bubble.fill", text: "Transcribes live, entirely on-device")
                OnboardingHighlightRow(symbol: "sparkles", text: "Turns rough notes into a real summary when you're done")
            }
            .frame(maxWidth: 380, alignment: .leading)
        } footer: {
            OnboardingNavBar(primaryLabel: "Get Started", onPrimary: onAdvance)
        }
    }
}
