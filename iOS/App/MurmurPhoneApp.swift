import AVFAudio
import SwiftUI

@main
struct MurmurPhoneApp: App {
    var body: some Scene {
        WindowGroup { SetupView() }
    }
}

/// The keyboard can't show a permission prompt or a download, so this does both
/// once and gives a field to try the result in.
struct SetupView: View {
    @State private var microphone = AVAudioApplication.shared.recordPermission
    @State private var model = "Not checked"
    @State private var modelReady = false
    @State private var draft = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("1. Microphone and speech model") {
                    row("Microphone", microphone == .granted ? "Allowed" : microphone == .denied ? "Denied in Settings" : "Not asked",
                        done: microphone == .granted)
                    row("Apple speech model", model, done: modelReady)
                    Button("Get ready") { Task { await prepare() } }
                }
                Section("2. Turn on the keyboard") {
                    Text("Settings, General, Keyboard, Keyboards, Add New Keyboard, Murmur. Then tap Murmur and turn on Allow Full Access.")
                    Button("Open Settings") {
                        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                    }
                }
                Section("3. Try it") {
                    TextField("Tap here, hold the globe key, pick Murmur", text: $draft, axis: .vertical)
                        .lineLimit(4...8)
                }
            }
            .navigationTitle("Murmur")
        }
    }

    private func row(_ title: String, _ value: String, done: Bool) -> some View {
        LabeledContent {
            Text(value)
        } label: {
            Label(title, systemImage: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? .green : .primary)
        }
    }

    private func prepare() async {
        _ = await AVAudioApplication.requestRecordPermission()
        microphone = AVAudioApplication.shared.recordPermission
        model = "Downloading…"
        do {
            try await LiveTranscriber.installModel()
            model = "Ready"
            modelReady = true
        } catch {
            model = error.localizedDescription
        }
    }
}
