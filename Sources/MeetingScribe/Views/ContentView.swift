import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: MeetingStore

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            if let meeting = store.meeting(store.selection) {
                MeetingDetailView(meeting: meeting)
            } else {
                EmptyStateView()
            }
        }
        .alert("Något gick fel",
               isPresented: Binding(get: { store.errorMessage != nil },
                                    set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }
}

// MARK: - Sidebar

private struct SidebarView: View {
    @EnvironmentObject private var store: MeetingStore

    var body: some View {
        VStack(spacing: 0) {
            RecordControls()
                .padding(12)
            Divider()
            List(selection: $store.selection) {
                ForEach(store.meetings) { meeting in
                    MeetingRow(meeting: meeting)
                        .tag(meeting.id)
                        .contextMenu {
                            Button("Radera", role: .destructive) { store.delete(meeting) }
                        }
                }
            }
            .listStyle(.sidebar)
        }
    }
}

private struct MeetingRow: View {
    @EnvironmentObject private var store: MeetingStore
    let meeting: Meeting

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(meeting.title)
                .lineLimit(1)
            HStack(spacing: 6) {
                Text(meeting.createdAt, format: .dateTime.day().month().hour().minute())
                if meeting.duration > 0 {
                    Text("·  \(timecode(meeting.duration))")
                }
                statusBadge
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var statusBadge: some View {
        if store.busyMeetingIDs.contains(meeting.id) {
            ProgressView().controlSize(.mini)
        } else {
            switch meeting.state {
            case .done: Image(systemName: "text.badge.checkmark").foregroundStyle(.green)
            case .failed: Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            case .running: ProgressView().controlSize(.mini)
            case .none: EmptyView()
            }
        }
    }
}

// MARK: - Record controls

private struct RecordControls: View {
    @EnvironmentObject private var store: MeetingStore

    var body: some View {
        VStack(spacing: 10) {
            if store.isRecording {
                VStack(spacing: 8) {
                    Text(timecode(store.elapsed))
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    LevelMeter(level: store.level)
                    Button {
                        Task { await store.stopRecording() }
                    } label: {
                        Label("Stoppa och transkribera", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            } else {
                Button {
                    Task { await store.startRecording() }
                } label: {
                    Label("Spela in möte", systemImage: "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)

                HStack(spacing: 12) {
                    Toggle("Mikrofon", isOn: $store.captureMicrophone)
                    Toggle("Systemljud", isOn: $store.captureSystemAudio)
                }
                .toggleStyle(.checkbox)
                .font(.caption)
            }
        }
    }
}

private struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(level > 0.9 ? Color.orange : Color.accentColor)
                    .frame(width: geo.size.width * CGFloat(level))
                    .animation(.linear(duration: 0.1), value: level)
            }
        }
        .frame(height: 6)
    }
}

private struct EmptyStateView: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 44))
                .foregroundStyle(.tertiary)
            Text("Inget möte valt")
                .font(.title3)
            Text("Tryck på Spela in möte för att börja.")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
