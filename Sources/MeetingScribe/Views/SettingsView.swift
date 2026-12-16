import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var store: MeetingStore
    @State private var apiKey = ""
    @State private var saved = false
    @State private var bedrockKey = ""
    @State private var bedrockSaved = false
    @State private var testState: TestState = .idle
    @State private var contextDraft = ""
    @State private var contextSaved = false

    private enum TestState: Equatable {
        case idle, running, ok(String), failed(String)
    }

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

            Section("Sammanfattning (Kimi K3 på Amazon Bedrock)") {
                SecureField("Bedrock API-nyckel", text: $bedrockKey)
                    .onSubmit(saveBedrock)
                HStack {
                    Button("Spara nyckel", action: saveBedrock)
                    Button("Testa anslutning", action: testBedrock)
                        .disabled(bedrockKey.isEmpty || testState == .running)
                    if bedrockSaved {
                        Label("Sparad", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                    }
                }
                switch testState {
                case .idle:
                    EmptyView()
                case .running:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Frågar Kimi K3…").font(.caption)
                    }
                case .ok(let answer):
                    Label("Anslutningen fungerar – svar: \(answer)", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Toggle("Sammanfatta automatiskt efter transkribering", isOn: $store.autoSummarize)
                Text("Bedrock-nyckeln (bearer token, region us-east-1) lagras i nyckelringen. "
                     + "Kimi K3 används i första hand; vid fel eller mycket långa möten "
                     + "används Amazon Nova 2 Lite.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Kontext för sammanfattningar") {
                TextEditor(text: $contextDraft)
                    .font(.system(.callout, design: .monospaced))
                    .frame(minHeight: 220)
                HStack {
                    Button("Spara kontext") {
                        store.saveContext(contextDraft)
                        flash($contextSaved)
                    }
                    .disabled(contextDraft == store.summaryContext)
                    Button("Återställ standard") { contextDraft = DefaultContext.text }
                    if contextSaved {
                        Label("Sparad", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                    }
                    Spacer()
                    Text("\(contextDraft.split(whereSeparator: \.isWhitespace).count) ord")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("Skickas med varje sammanfattning: bolag, projekt, personer och roller, "
                     + "ordlista. Hjälper modellen att stava namn rätt och förstå jargong.")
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
        .frame(width: 560)
        .frame(minHeight: 600)
        .onAppear {
            apiKey = KeychainStore.load() ?? ""
            bedrockKey = KeychainStore.load(.bedrock) ?? ""
            contextDraft = store.summaryContext
        }
    }

    private func saveBedrock() {
        KeychainStore.save(bedrockKey.trimmingCharacters(in: .whitespacesAndNewlines), for: .bedrock)
        flash($bedrockSaved)
    }

    private func testBedrock() {
        saveBedrock()
        testState = .running
        let key = bedrockKey.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let answer = try await BedrockClient(apiKey: key).ping()
                testState = .ok(String(answer.prefix(40)))
            } catch {
                testState = .failed(error.localizedDescription)
            }
        }
    }

    private func flash(_ flag: Binding<Bool>) {
        flag.wrappedValue = true
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            flag.wrappedValue = false
        }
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
