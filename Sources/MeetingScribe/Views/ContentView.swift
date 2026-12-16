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
    @State private var confirmCancel = false

    var body: some View {
        VStack(spacing: 10) {
            if store.isRecording {
                VStack(spacing: 8) {
                    Text(timecode(store.elapsed))
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    if store.callMode {
                        LabeledMeter(label: "Du", level: store.level)
                        LabeledMeter(label: "Motpart", level: store.callLevel)
                    } else {
                        LevelMeter(level: store.level)
                    }
                    Button {
                        Task { await store.stopRecording() }
                    } label: {
                        Label("Stoppa och transkribera", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)

                    Button(role: .destructive) {
                        confirmCancel = true
                    } label: {
                        Label("Avbryt och radera", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.regular)
                    .help("Avbryter inspelningen och raderar den utan att transkribera.")
                    .confirmationDialog("Avbryta och radera inspelningen?",
                                        isPresented: $confirmCancel,
                                        titleVisibility: .visible) {
                        Button("Radera inspelningen", role: .destructive) {
                            Task { await store.cancelRecording() }
                        }
                        Button("Fortsätt spela in", role: .cancel) {}
                    } message: {
                        Text("Ljudet raderas och ingenting transkriberas. Det går inte att ångra.")
                    }
                }
            } else {
                Button {
                    Task { await store.startRecording() }
                } label: {
                    Label(store.callMode ? "Spela in samtal" : "Spela in möte", systemImage: "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)

                HStack(spacing: 12) {
                    Toggle("Mikrofon", isOn: $store.captureMicrophone)
                    Toggle("Systemljud", isOn: $store.captureSystemAudio)
                        .disabled(store.callMode)
                    Toggle("Samtalsläge", isOn: $store.callMode)
                        .help("Spelar in motparten i ett telefon-/FaceTime-samtal från BlackHole 2ch i stället för systemljud.")
                }
                .toggleStyle(.checkbox)
                .font(.caption)
                .disabled(store.isRecording)
            }

            if store.callMode {
                CallChecklist(readiness: store.readiness, compact: store.isRecording)
            }
        }
        .onAppear { updateReadiness() }
        .onChange(of: store.callMode) { updateReadiness() }
    }

    private func updateReadiness() {
        store.readiness.callDeviceUID = store.callDeviceUID
        store.readiness.monitorGainDB = Float(store.monitorGainDB)
        if store.callMode { store.readiness.start() } else { store.readiness.stop() }
    }
}

// MARK: - Call checklist

/// Shows whether the Mac is routed for recording a call. While recording,
/// only the rows that need attention are shown.
private struct CallChecklist: View {
    @ObservedObject var readiness: CallReadiness
    let compact: Bool

    var body: some View {
        let rows = compact
            ? readiness.checks.filter { ($0.status != .ok || $0.alwaysShow) && !$0.isInfo }
            : readiness.checks
        if !rows.isEmpty || !compact {
            VStack(alignment: .leading, spacing: 6) {
                if !compact {
                    HStack(spacing: 6) {
                        icon(readiness.overall)
                        Text(summary).font(.caption.weight(.semibold))
                    }
                }
                ForEach(rows) { check in
                    HStack(alignment: .top, spacing: 6) {
                        Group {
                            if check.isInfo {
                                Image(systemName: "info.circle").foregroundStyle(.secondary)
                            } else {
                                icon(check.status)
                            }
                        }
                        .font(.caption)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.title).font(.caption)
                            if check.status != .ok || check.isInfo || check.alwaysShow {
                                Text(check.detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                                    .multilineTextAlignment(.leading)
                            }
                            if let fix = check.fix {
                                Button(fixLabel(fix)) { readiness.apply(fix) }
                                    .controlSize(.small)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .help(check.detail)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var summary: String {
        switch readiness.overall {
        case .ok: return "Redo för samtal"
        case .warning: return "Kan spela in – se varning"
        case .problem: return "Inte redo – rätta först"
        }
    }

    private var background: Color {
        switch readiness.overall {
        case .ok: return Color.green.opacity(0.10)
        case .warning: return Color.orange.opacity(0.12)
        case .problem: return Color.red.opacity(0.12)
        }
    }

    @ViewBuilder private func icon(_ status: CallReadiness.Status) -> some View {
        switch status {
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .problem: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }

    private func fixLabel(_ fix: CallReadiness.Fix) -> String {
        switch fix {
        case .setOutputToCallDevice: return "Sätt utgång till BlackHole"
        case .setInput(_, let name): return "Använd \(name)"
        case .raiseInputVolume: return "Höj till \(Int(CallReadiness.fixedInputVolume * 100)) %"
        case .startMonitor: return "Starta medhörning"
        }
    }
}

private struct LabeledMeter: View {
    let label: String
    let level: Float

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)
            LevelMeter(level: level)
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
