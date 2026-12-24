import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main struct CheerioWidgets: WidgetBundle {
    var body: some Widget {
        MeetingActivity()
        RecorderControl()
    }
}

struct RecorderControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "co.obvios.cheerio.ios.open") {
            ControlWidgetButton(action: OpenRecorder()) {
                Label("Open Cheerio", systemImage: "waveform")
            }
        }
        .displayName("Cheerio")
        .description("Open the recorder to confirm consent or return to an active meeting.")
    }
}

private let copper = Color(red: 1, green: 0.68, blue: 0.44)
private typealias Snapshot = ActivityViewContext<RecordingActivity>

private struct Clock: View {
    let context: Snapshot
    var body: some View {
        Group {
            if context.isStale {
                Text("Check app")
            } else if context.state.phase.running {
                Text(timerInterval: context.state.anchor...Date.distantFuture, countsDown: false)
            } else {
                Text(Duration.seconds(context.state.seconds).formatted(.time(pattern: .minuteSecond)))
            }
        }
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
    }
}

private struct StateLabel: View {
    let context: Snapshot
    var body: some View {
        Label(
            context.isStale ? "Check recorder" : context.state.phase.rawValue,
            systemImage: context.isStale ? "questionmark.circle" : context.state.phase.symbol
        )
        .font(.subheadline.weight(.semibold)).foregroundStyle(copper)
    }
}

private struct Actions: View {
    let context: Snapshot
    var body: some View {
        HStack(spacing: 10) {
            if context.state.phase.running && !context.isStale {
                Button(intent: RecorderCommand(token: context.attributes.token, revision: context.state.revision, finish: false)) {
                    Image(systemName: "pause.fill").frame(width: 46, height: 46).background(copper, in: .circle).foregroundStyle(.black)
                }.accessibilityLabel("Pause recording")
            } else {
                Link(destination: RecordingActivity.link) {
                    Image(systemName: "arrow.up.forward.app").frame(width: 46, height: 46).background(copper, in: .circle).foregroundStyle(
                        .black)
                }.accessibilityLabel("Open Cheerio to resume")
            }
            Button(intent: RecorderCommand(token: context.attributes.token, revision: context.state.revision, finish: true)) {
                Image(systemName: "stop.fill").frame(width: 46, height: 46).background(.white.opacity(0.16), in: .circle)
            }.accessibilityLabel("Stop and save meeting")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }
}

private struct MeetingActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivity.self) { context in
            VStack(spacing: 10) {
                HStack {
                    Label("Cheerio", systemImage: "circle").font(.subheadline.bold())
                    Spacer()
                    Image(systemName: "waveform").foregroundStyle(copper)
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        StateLabel(context: context)
                        Clock(context: context).font(.largeTitle.weight(.medium))
                    }
                    Spacer()
                    Actions(context: context)
                }
            }
            .padding(18)
            .foregroundStyle(.white)
            .activityBackgroundTint(Color(white: 0.08))
            .activitySystemActionForegroundColor(.white)
            .widgetURL(RecordingActivity.link)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { StateLabel(context: context) }
                DynamicIslandExpandedRegion(.trailing) { Text("Cheerio").font(.caption.bold()) }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Clock(context: context).font(.title.weight(.medium))
                        Spacer()
                        Actions(context: context)
                    }.padding(.horizontal, 6)
                }
            } compactLeading: {
                Image(systemName: context.isStale ? "questionmark.circle" : context.state.phase.symbol)
                    .foregroundStyle(copper).accessibilityLabel(context.isStale ? "Check recorder" : context.state.phase.rawValue)
            } compactTrailing: {
                Clock(context: context).font(.caption.weight(.semibold)).foregroundStyle(copper)
                    .frame(width: context.state.seconds >= 3600 ? 61 : 43)
            } minimal: {
                Image(systemName: context.isStale ? "questionmark.circle" : context.state.phase.symbol)
                    .foregroundStyle(copper).accessibilityLabel(context.isStale ? "Check recorder" : context.state.phase.rawValue)
            }
            .widgetURL(RecordingActivity.link)
            .keylineTint(copper)
        }
    }
}
