import AVFoundation
import CheerioKit
import SwiftData
import SwiftUI

func elapsed(_ seconds: Double) -> String {
    let total = max(0, Int(seconds))
    return total >= 3600
        ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        : String(format: "%02d:%02d", total / 60, total % 60)
}

struct ReadyView: View {
    @Environment(CaptureSession.self) private var capture
    @Environment(MeetingSyncController.self) private var sync
    @Query(sort: \EnrolledSpeaker.name) private var everyone: [EnrolledSpeaker]
    private var speakers: [EnrolledSpeaker] { everyone.filter(\.hasSample) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Brand().padding(.top, 76)
                    Text("Ready to record").font(.largeTitle.bold())
                    Text("Tell everyone you’ll record and transcribe this meeting. Ask for their agreement first.")
                        .foregroundStyle(.secondary)
                    Label("iPhone microphone preferred", systemImage: "mic").font(.subheadline)
                    if !speakers.isEmpty {
                        DisclosureGroup("Who’s here?") {
                            Text("Up to four voices, including selected references.").font(.footnote).foregroundStyle(.secondary)
                            ForEach(speakers) { person in
                                let selected = capture.voiceSelection.contains(person.name)
                                Button {
                                    if selected {
                                        capture.voiceSelection.remove(person.name)
                                    } else {
                                        capture.voiceSelection.insert(person.name)
                                    }
                                } label: {
                                    Label(person.name, systemImage: selected ? "checkmark.circle.fill" : "circle")
                                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                }.disabled(!selected && capture.voiceSelection.count >= 4)
                            }
                        }
                    }
                }.multilineTextAlignment(.center).padding(25)
            }
            .navigationTitle("Cheerio").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Library", systemImage: "books.vertical") { capture.page = .library }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { capture.page = .settings }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 12) {
                    Button("Everyone agrees · Record", systemImage: "circle.inset.filled") {
                        if UserDefaults.standard.bool(forKey: "phoneSetup") { capture.start() } else { capture.page = .welcome }
                    }.buttonStyle(PhoneButton())
                    Text(sync.enabled ? "Finished meeting text will upload to your private library." : "Audio stays on this iPhone.")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding()
            }
        }
    }
}

struct Levels: View {
    let values: [Float]
    let running: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Canvas { canvas, size in
            let step = size.width / CGFloat(max(values.count, 1))
            for (i, value) in values.enumerated() {
                let height = max(3, running ? CGFloat(value) * size.height : 3)
                let rect = CGRect(x: CGFloat(i) * step, y: (size.height - height) / 2, width: step * 0.64, height: height)
                canvas.fill(Path(roundedRect: rect, cornerRadius: step / 2), with: .color(running ? .copper : .secondary))
            }
        }
        .mask(LinearGradient(colors: [.clear, .black, .black, .black, .black, .black, .clear], startPoint: .leading, endPoint: .trailing))
        .opacity(reduceMotion ? 0.8 : 1)
        .accessibilityElement().accessibilityLabel("Microphone level")
        .accessibilityValue(!running ? "Stopped" : (values.suffix(12).max() ?? 0) > 0.05 ? "Signal" : "Quiet")
    }
}

struct RecorderView: View {
    @Bindable var meeting: Meeting
    @Environment(CaptureSession.self) private var capture
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var editing: Bool
    @State private var discard = false
    @State private var transcript = false
    @State private var showMarks = false
    private var compact: Bool { editing || typeSize.isAccessibilitySize }
    private var marks: [RoomRecording.Point] { capture.timeline.points.filter { $0.event == .mark } }

    var body: some View {
        VStack(spacing: compact ? 5 : 12) {
            header
            meter
            if let warning = capture.warning {
                Label(warning, systemImage: "exclamationmark.triangle").font(.footnote.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    .background(Color.copper.opacity(0.12), in: .rect(cornerRadius: 14)).padding(.horizontal)
            }
            Picker("Meeting content", selection: $transcript) {
                Text("Notes").tag(false)
                Text("Transcript").tag(true)
            }.pickerStyle(.segmented).padding(.horizontal, 20)
            if transcript {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("Room · Speakers identified after Stop", systemImage: "person.2").font(.footnote).foregroundStyle(.secondary)
                        Text(
                            capture.liveText.isEmpty
                                ? (capture.installed == nil
                                    ? "Speech isn’t installed. Recording continues without live text."
                                    : "Live text appears here when available.") : capture.liveText
                        )
                        .textSelection(.enabled)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20)
                }.frame(maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Meeting title", text: $meeting.title).font(.title2.bold()).focused($editing)
                        .onChange(of: meeting.title) { _, title in meeting.isTitleAutomatic = title.isEmpty }
                    TextEditor(text: $meeting.roughNotes).scrollContentBackground(.hidden).focused($editing)
                        .accessibilityLabel("Rough notes").padding(.horizontal, -4)
                        .overlay(alignment: .topLeading) {
                            if meeting.roughNotes.isEmpty {
                                Text("Add a note…").foregroundStyle(.tertiary).padding(.top, 8).allowsHitTesting(false)
                            }
                        }
                    if !marks.isEmpty && !editing {
                        Button("\(marks.count) marked · \(elapsed(marks.last?.seconds ?? 0))", systemImage: "bookmark") { showMarks = true }
                            .font(.subheadline)
                    }
                }.padding(.horizontal, 22).padding(.top, compact ? 0 : 8)
            }
            actions
        }
        .background(
            RadialGradient(
                colors: [Color.copper.opacity(0.14), Color.clear], center: UnitPoint(x: 0.5, y: 0.3),
                startRadius: 2, endRadius: 220
            ).ignoresSafeArea()
        )
        .onChange(of: transcript) { _, value in
            if value {
                capture.startSpeech()
            } else {
                capture.liveRequested = false
                capture.stopSpeech()
            }
        }
        .onDisappear {
            capture.save()
            capture.liveRequested = false
            capture.stopSpeech()
        }
        .confirmationDialog("Discard this meeting and its recording?", isPresented: $discard, titleVisibility: .visible) {
            Button("Discard meeting", role: .destructive) { Task { await capture.finish(discard: true) } }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showMarks) {
            NavigationStack {
                List(Array(marks.enumerated()), id: \.offset) { index, point in
                    LabeledContent("Moment \(index + 1)", value: elapsed(point.seconds))
                }.navigationTitle("Marked moments")
            }.presentationDetents([.medium, .large])
        }
    }

    private var header: some View {
        HStack {
            Button("Library", systemImage: "chevron.down") {
                capture.save()
                capture.page = .library
            }
            .labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
            Spacer()
            Label(
                capture.state == .recovering ? "Recovered" : capture.state == .saving ? "Saving" : capture.phase.rawValue,
                systemImage: capture.phase.symbol
            ).font(.headline).foregroundStyle(Color.copper)
            Spacer()
            if editing {
                Button("Done") {
                    editing = false
                    capture.save()
                }.buttonStyle(.glass)
            } else {
                Menu {
                    Button("Discard meeting…", systemImage: "trash", role: .destructive) { discard = true }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 32, height: 32)
                }
                .accessibilityLabel("Recording options").buttonStyle(.glass).buttonBorderShape(.circle)
            }
        }.padding(.horizontal, 16).padding(.top, 5)
    }

    private var meter: some View {
        VStack(spacing: compact ? 0 : 6) {
            Text(elapsed(capture.timeline.seconds)).monospacedDigit()
                .font(.system(size: compact ? 32 : 67, weight: .light)).minimumScaleFactor(0.65).lineLimit(1)
                .accessibilityLabel("Saved duration \(elapsed(capture.timeline.seconds))")
            Levels(values: capture.levels, running: capture.state == .recording)
                .frame(minHeight: compact ? 10 : 30, idealHeight: compact ? 20 : 108, maxHeight: compact ? 20 : 108)
            if !editing {
                Label(capture.input, systemImage: "mic").font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            transport("Mark", "bookmark", primary: false) { capture.mark() }
            transport(capture.running ? "Pause" : "Resume", capture.running ? "pause.fill" : "play.fill", primary: true) {
                if capture.running { Task { await capture.interrupt(.paused) } } else { capture.start() }
            }.disabled(capture.state == .starting)
            transport("Stop", "stop.fill", primary: false) { Task { await capture.finish() } }
        }.disabled(capture.state == .saving)
            .padding(.horizontal, 18).padding(.vertical, compact ? 3 : 16)
            .sensoryFeedback(.selection, trigger: marks.count)
    }

    private func transport(_ title: String, _ symbol: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(primary ? .title2 : .title3)
                    .frame(width: compact ? 44 : primary ? 72 : 54, height: compact ? 44 : primary ? 72 : 54)
                    .foregroundStyle(primary ? Color(uiColor: .systemBackground) : .primary)
                    .background(primary ? Color.copper : Color(uiColor: .secondarySystemBackground), in: .circle)
                    .overlay { if primary && !compact { Circle().stroke(Color.copper.opacity(0.45), lineWidth: 1.5).padding(-5) } }
                if !compact { Text(title).font(.subheadline.weight(.medium)) }
            }.frame(maxWidth: .infinity)
        }.buttonStyle(.plain).accessibilityLabel(title)
    }
}
