import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MeetingDetailView: View {
    @EnvironmentObject private var store: MeetingStore
    @StateObject private var playback = PlaybackController()
    let meeting: Meeting

    @State private var titleDraft = ""
    @State private var showSpeakers = true

    private var isBusy: Bool { store.busyMeetingIDs.contains(meeting.id) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                transcript
                if showSpeakers {
                    Divider()
                    SpeakerPanel(meeting: meeting)
                        .frame(width: 260)
                }
            }
        }
        .toolbar { toolbarContent }
        .onAppear { load() }
        .onChange(of: meeting.id) { _, _ in load() }
    }

    private func load() {
        titleDraft = meeting.title
        let url = store.audioURL(for: meeting)
        if FileManager.default.fileExists(atPath: url.path) {
            playback.load(url)
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Mötesnamn", text: $titleDraft)
                .textFieldStyle(.plain)
                .font(.title2.weight(.semibold))
                .onSubmit { store.rename(meeting, to: titleDraft) }

            HStack(spacing: 12) {
                Button {
                    playback.toggle()
                } label: {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 22)
                }
                .disabled(playback.duration == 0)

                Text(timecode(playback.position))
                    .monospacedDigit()
                    .font(.caption)

                Slider(
                    value: Binding(get: { playback.position },
                                   set: { playback.seek(to: $0) }),
                    in: 0...max(playback.duration, 0.1)
                )
                .disabled(playback.duration == 0)

                Text(timecode(playback.duration))
                    .monospacedDigit()
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if isBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Transkriberar hos ElevenLabs…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if meeting.state == .failed, let message = meeting.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(16)
    }

    // MARK: - Transcript

    @ViewBuilder private var transcript: some View {
        if meeting.segments.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 36))
                    .foregroundStyle(.tertiary)
                Text(meeting.state == .failed
                     ? "Transkriberingen misslyckades."
                     : "Ingen transkribering ännu.")
                    .foregroundStyle(.secondary)
                if !isBusy {
                    Button("Transkribera med ElevenLabs") {
                        Task { await store.transcribe(meeting) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(meeting.segments) { segment in
                        SegmentRow(meeting: meeting, segment: segment,
                                   isCurrent: playback.position >= segment.start
                                       && playback.position < segment.end) {
                            playback.play(from: segment.start)
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        ToolbarItem {
            Button {
                Task { await store.transcribe(meeting) }
            } label: {
                Label(meeting.segments.isEmpty ? "Transkribera" : "Transkribera igen",
                      systemImage: "waveform.badge.magnifyingglass")
            }
            .disabled(isBusy)
        }
        ToolbarItem {
            Menu {
                Button("Exportera text…") { export(store.exportText(for: meeting), ext: "txt") }
                Button("Exportera SRT…") { export(store.exportSRT(for: meeting), ext: "srt") }
                Divider()
                Button("Visa i Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(
                        [store.audioURL(for: meeting)])
                }
            } label: {
                Label("Exportera", systemImage: "square.and.arrow.up")
            }
            .disabled(meeting.segments.isEmpty)
        }
        ToolbarItem {
            Button {
                showSpeakers.toggle()
            } label: {
                Label("Talare", systemImage: "person.2")
            }
        }
    }

    private func export(_ content: String, ext: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(meeting.title).\(ext)"
        panel.allowedContentTypes = [ext == "srt" ? .plainText : .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? content.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Segment row

private struct SegmentRow: View {
    @EnvironmentObject private var store: MeetingStore
    let meeting: Meeting
    let segment: TranscriptSegment
    let isCurrent: Bool
    let onTap: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(segment.timecode)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 58, alignment: .leading)
                .padding(.top, 2)

            RoundedRectangle(cornerRadius: 2)
                .fill(speakerColor(for: segment.speakerID, in: meeting))
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 2) {
                Text(meeting.displayName(for: segment.speakerID))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(speakerColor(for: segment.speakerID, in: meeting))
                Text(segment.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .background(isCurrent ? Color.accentColor.opacity(0.12) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .contextMenu {
            Menu("Byt talare till") {
                ForEach(store.allSpeakerIDs(in: meeting), id: \.self) { id in
                    Button(meeting.displayName(for: id)) {
                        store.reassign(segment: segment, to: id, in: meeting)
                    }
                    .disabled(id == segment.speakerID)
                }
            }
            Button("Kopiera rad") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(segment.text, forType: .string)
            }
        }
    }
}

// MARK: - Speaker panel

private struct SpeakerPanel: View {
    @EnvironmentObject private var store: MeetingStore
    let meeting: Meeting
    @State private var drafts: [String: String] = [:]
    @FocusState private var focused: String?

    private var ids: [String] { store.allSpeakerIDs(in: meeting) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Talare").font(.headline)
                Spacer()
                Button {
                    store.addSpeaker(to: meeting)
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("Lägg till en talare att kunna flytta repliker till")
            }
            .padding(12)

            Divider()

            if ids.isEmpty {
                Text("Talare visas här när mötet har transkriberats.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(ids, id: \.self) { id in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(speakerColor(for: id, in: meeting))
                                        .frame(width: 9, height: 9)
                                    Text(id)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                TextField(meeting.displayName(for: id),
                                          text: binding(for: id))
                                    .textFieldStyle(.roundedBorder)
                                    .focused($focused, equals: id)
                                    .onSubmit { commit(id) }
                                let time = meeting.speakingTime(for: id)
                                if time > 0 {
                                    Text("\(timecode(time)) taltid · "
                                         + "\(meeting.segments.filter { $0.speakerID == id }.count) repliker")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .padding(12)
                }
                Divider()
                Text("Högerklicka på en replik för att flytta den till en annan talare.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(12)
            }
        }
        .onAppear { seedDrafts() }
        .onChange(of: meeting.id) { _, _ in seedDrafts() }
        // Clicking away from a field should save it, not discard it.
        .onChange(of: focused) { previous, _ in
            if let previous { commit(previous) }
        }
        .onDisappear { if let focused { commit(focused) } }
    }

    private func seedDrafts() {
        drafts = [:]
        for id in ids { drafts[id] = meeting.speakerNames[id] ?? "" }
    }

    private func binding(for id: String) -> Binding<String> {
        Binding(
            get: { drafts[id] ?? meeting.speakerNames[id] ?? "" },
            set: { drafts[id] = $0 }
        )
    }

    private func commit(_ id: String) {
        store.setName(drafts[id] ?? "", forSpeaker: id, in: meeting)
    }
}

// MARK: - Colors

private let palette: [Color] = [.blue, .purple, .teal, .orange, .pink, .indigo, .brown, .mint]

func speakerColor(for speakerID: String, in meeting: Meeting) -> Color {
    let ids = meeting.speakerIDs
    let index = ids.firstIndex(of: speakerID)
        ?? abs(speakerID.hashValue) % palette.count
    return palette[index % palette.count]
}
