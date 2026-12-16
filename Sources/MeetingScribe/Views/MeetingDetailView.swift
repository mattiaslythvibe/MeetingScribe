import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MeetingDetailView: View {
    @EnvironmentObject private var store: MeetingStore
    @StateObject private var playback = PlaybackController()
    let meeting: Meeting

    @State private var titleDraft = ""
    @State private var showSpeakers = true
    @State private var tab: Tab = .transcript

    private enum Tab: Hashable { case transcript, summary }

    private var isBusy: Bool { store.busyMeetingIDs.contains(meeting.id) }
    private var isSummarizing: Bool { store.summarizingMeetingIDs.contains(meeting.id) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                switch tab {
                case .transcript: transcript
                case .summary: SummaryPane(meeting: meeting)
                }
                if showSpeakers && tab == .transcript {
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

            Picker("", selection: $tab) {
                Text("Transkript").tag(Tab.transcript)
                Text("Sammanfattning").tag(Tab.summary)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 320)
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
            Button {
                tab = .summary
                Task { await store.summarize(meeting) }
            } label: {
                Label(meeting.summary == nil ? "Sammanfatta" : "Sammanfatta igen",
                      systemImage: "sparkles")
            }
            .help("Sammanfatta mötet med Kimi K3")
            .disabled(meeting.segments.isEmpty || isSummarizing || isBusy)
        }
        ToolbarItem {
            Menu {
                Button("Exportera text…") { export(store.exportText(for: meeting), ext: "txt") }
                Button("Exportera SRT…") { export(store.exportSRT(for: meeting), ext: "srt") }
                Button("Exportera sammanfattning…") {
                    export(store.exportSummary(for: meeting), ext: "md")
                }
                .disabled(meeting.summary == nil)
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
        panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? content.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Summary

private struct SummaryPane: View {
    @EnvironmentObject private var store: MeetingStore
    let meeting: Meeting
    @State private var copied = false

    private var isSummarizing: Bool { store.summarizingMeetingIDs.contains(meeting.id) }

    var body: some View {
        if isSummarizing && meeting.summary == nil {
            VStack(spacing: 12) {
                ProgressView()
                Text("Sammanfattar med Kimi K3… det kan ta en minut.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let summary = meeting.summary {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.exportSummary(for: meeting),
                                                       forType: .string)
                        copied = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copied = false
                        }
                    } label: {
                        Label(copied ? "Kopierad" : "Kopiera sammanfattning",
                              systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .help("Kopiera sammanfattningen som Markdown (⇧⌘C)")

                    if isSummarizing {
                        ProgressView().controlSize(.small)
                        Text("Gör en ny sammanfattning…").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                if let error = meeting.summaryError {
                    errorLabel(error).padding(.horizontal, 16).padding(.bottom, 8)
                }
                Divider()
                ScrollView {
                    MarkdownText(markdown: summary)
                        .textSelection(.enabled)
                        .frame(maxWidth: 720, alignment: .leading)
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.system(size: 36))
                    .foregroundStyle(.tertiary)
                Text(meeting.segments.isEmpty
                     ? "Transkribera mötet först, sedan kan det sammanfattas."
                     : "Ingen sammanfattning ännu.")
                    .foregroundStyle(.secondary)
                if let error = meeting.summaryError {
                    errorLabel(error).frame(maxWidth: 480)
                }
                if !meeting.segments.isEmpty {
                    Button("Sammanfatta med Kimi K3") {
                        Task { await store.summarize(meeting) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var caption: String {
        var parts: [String] = []
        if let model = meeting.summaryModel {
            parts.append(model.contains("kimi") ? "Kimi K3" : model.contains("nova") ? "Nova 2 Lite" : model)
        }
        if let date = meeting.summarizedAt {
            parts.append(date.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }

    private func errorLabel(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Renders the block structure the summary uses (headings, bullets,
/// paragraphs); inline Markdown such as **bold** is handled by Text.
struct MarkdownText: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Self.blocks(markdown).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let text):
                    Text(inline(text))
                        .font(level <= 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                        .padding(.top, 10)
                case .bullet(let indent, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(.secondary)
                        Text(inline(text)).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(indent) * 16)
                case .paragraph(let text):
                    Text(inline(text)).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    enum Block: Equatable {
        case heading(Int, String)
        case bullet(Int, String)
        case paragraph(String)
    }

    nonisolated static func blocks(_ markdown: String) -> [Block] {
        var result: [Block] = []
        for raw in markdown.components(separatedBy: .newlines) {
            let leading = raw.prefix { $0 == " " }.count
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                let level = line.prefix { $0 == "#" }.count
                result.append(.heading(level, line.dropFirst(level).trimmingCharacters(in: .whitespaces)))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                result.append(.bullet(leading / 2, String(line.dropFirst(2))))
            } else if let match = line.firstMatch(of: #/^(\d+)[.)]\s+(.*)$/#) {
                result.append(.bullet(leading / 2, "\(match.1). \(match.2)"))
            } else {
                result.append(.paragraph(line))
            }
        }
        return result
    }

    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text,
                               options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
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
