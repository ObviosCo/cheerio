import SwiftUI

/// The walkthrough's last screen. Ends on starting a recording, not a settings
/// tour — getting to a first meeting fast is the point.
struct OnboardingFinishStepView: View {
    var onBack: () -> Void
    var onFinish: () -> Void

    var body: some View {
        OnboardingScaffold(
            symbol: "flag.checkered",
            title: "Your first recording",
            subtitle:
                "Start now or close this window and record later. The ring in the menu bar starts and stops recordings. Your notes appear in the library."
        ) {
            EmptyView()
        } footer: {
            OnboardingNavBar(showBack: true, onBack: onBack, primaryLabel: "Start recording", onPrimary: onFinish)
        }
    }
}
