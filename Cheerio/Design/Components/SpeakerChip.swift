import CheerioKit
import SwiftUI

/// The monogram chip: one object carrying identity, provenance and certainty.
///
/// Four states, each redundantly coded so none of them depends on hue alone:
///
/// | State              | Chip                     | Label                        |
/// | ---                | ---                      | ---                          |
/// | `.userSettled`     | filled, no ring          | primary, semibold            |
/// | `.modelMatched`    | filled, hairline ring    | secondary, regular           |
/// | `.diarizerGenerated`| dashed, hollow, numeral | secondary, italic, `?` glyph |
/// | `.channelDefault`  | grey filled              | secondary, `?` glyph         |
public struct SpeakerChip: View {
    private let speaker: Speaker
    private let diameter: CGFloat

    public init(_ speaker: Speaker, diameter: CGFloat = Theme.Layout.chipDiameter) {
        self.speaker = speaker
        self.diameter = diameter
    }

    private var isHollow: Bool {
        speaker.provenance == .diarizerGenerated
    }

    private var fill: Color {
        switch speaker.provenance {
        case .diarizerGenerated: return .clear
        case .channelDefault: return SpeakerSlot.unresolved.color
        case .modelMatched, .userSettled: return speaker.slot.color
        }
    }

    public var body: some View {
        Text(speaker.monogram)
            .font(.system(size: diameter * 0.41, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(isHollow ? speaker.slot.color : speaker.slot.onChip)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(fill))
            .overlay {
                if isHollow {
                    Circle().strokeBorder(
                        speaker.slot.color,
                        style: StrokeStyle(lineWidth: 1.5, dash: [2.5, 2.5])
                    )
                }
            }
            .overlay {
                if speaker.provenance.showsRing {
                    Circle()
                        .strokeBorder(speaker.slot.color, lineWidth: 1)
                        .opacity(0.55)
                        .padding(Theme.Layout.chipRingInset)
                }
            }
            .accessibilityElement()
            .accessibilityLabel(speaker.accessibilityLabel)
    }
}

private extension Speaker {
    var accessibilityLabel: String {
        switch provenance {
        case .userSettled: return name
        case .modelMatched: return "\(name), assigned automatically, not checked"
        case .diarizerGenerated, .channelDefault: return "\(name), not identified"
        }
    }
}

/// Keep the chip outside Menu. Its macOS button reduces a custom SwiftUI
/// label to its title, discarding the monogram and the certainty ring.
public struct SpeakerRailLabel<Actions: View>: View {
    private let speaker: Speaker
    private let actions: () -> Actions

    public init(_ speaker: Speaker, @ViewBuilder actions: @escaping () -> Actions) {
        self.speaker = speaker
        self.actions = actions
    }

    public var body: some View {
        HStack(spacing: Theme.Space.x2) {
            SpeakerChip(speaker)
                .accessibilityHidden(true)
            let title = speaker.provenance.isUnidentified ? "\(speaker.name) ?" : speaker.name
            ViewThatFits(in: .horizontal) {
                menu { Text(title) }
                HStack(spacing: Theme.Space.x1) {
                    Text(title)
                        .chText(.speakerLabel)
                        .fontWeight(speaker.provenance == .userSettled ? .semibold : .regular)
                        .italic(speaker.provenance == .diarizerGenerated)
                        .foregroundStyle(nameColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityHidden(true)
                    menu {
                        Label(speaker.accessibilityLabel, systemImage: "chevron.down")
                            .labelStyle(.iconOnly)
                    }
                    .menuIndicator(.hidden)
                }
            }
        }
        // Give every turn the same flexible column so a different name
        // doesn't move the left edge of the words on the next line.
        .frame(
            minWidth: Theme.Layout.speakerRailMinWidth,
            maxWidth: Theme.Layout.speakerRailMaxWidth,
            alignment: .leading
        )
        .layoutPriority(1)
    }

    // A long name wraps as text beside the menu. Speak the full name and
    // provenance on the control itself in both layouts, once per turn.
    private func menu<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        Menu(content: actions, label: label)
            .menuStyle(.borderlessButton)
            .controlSize(.small)
            .tint(nameColor)
            .fixedSize()
            .accessibilityIdentifier("transcript-speaker")
            .accessibilityLabel(speaker.accessibilityLabel)
            .accessibilityHint("Change the speaker for this line")
            .help("Change speaker for this line (\(speaker.name))")
    }

    /// Two colours, not three. `Text/Tertiary` used to carry the two unidentified
    /// rungs and measures 3.5:1 on the light page — below AA for a label whose whole
    /// job is to be read before you decide to correct it (#162). What separates the
    /// rungs instead is everything that survives greyscale: the chip's ring, dashed
    /// outline or grey fill, the settled name's weight, the diarizer label's italic,
    /// and the question mark above.
    private var nameColor: Color {
        speaker.provenance == .userSettled ? Theme.Colors.textPrimary : Theme.Colors.textSecondary
    }
}
