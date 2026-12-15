import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var store: MeetingStore
    @State private var apiKey = ""
    @State private var saved = false

    private let languages = [
        ("swe", "Svenska"), ("eng", "Engelska"), ("nor", "Norska"),
        ("dan", "Danska"), ("fin", "Finska"), ("", "Identifiera automatiskt"),
    ]

    var body: some View {
        Form {
            Section("ElevenLabs") {
                SecureField("API-nyckel", text: $apiKey)
                    .onSubmit(save)
                HStack {
                    Button("Spara nyckel", action: save)
                    if saved {
                        Label("Sparad i nyckelringen", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                    }
                }
                Text("Nyckeln lagras i din nyckelring, aldrig i klartext på disk.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Samtalsläge") {
                Stepper(value: $store.monitorGainDB, in: 0...48, step: 6) {
                    Text("Max förstärkning i hörlurarna: +\(store.monitorGainDB) dB")
                }
                .onChange(of: store.monitorGainDB) {
                    store.readiness.monitorGainDB = Float(store.monitorGainDB)
                    store.readiness.restartMonitor()
                }
                Text("Medhörningen höjer motparten automatiskt till normal nivå, högst så här mycket. "
                     + "Samtal når BlackHole mycket svagt, macOS dämpar medhörningen när samtalet "
                     + "använder hörlurarnas mikrofon, och volymknapparna styr BlackHole – inte hörlurarna.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Transkribering") {
                Picker("Språk", selection: $store.language) {
                    ForEach(languages, id: \.0) { Text($0.1).tag($0.0) }
                }
                Picker("Antal talare", selection: $store.numSpeakers) {
                    Text("Identifiera automatiskt").tag(0)
                    ForEach(2...8, id: \.self) { Text("\($0)").tag($0) }
                }
                Text("Ett tak för hur många talare som får hittas. Automatiskt "
                     + "fungerar bra för de flesta möten.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .onAppear { apiKey = KeychainStore.load() ?? "" }
    }

    private func save() {
        KeychainStore.save(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
        saved = true
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            saved = false
        }
    }
}
