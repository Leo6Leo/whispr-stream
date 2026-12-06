import CoreAudio
import SwiftUI

/// The connected microphones, kept current while Settings is open.
@MainActor
private final class ConnectedMicrophones: ObservableObject {
    @Published private(set) var all = MicrophoneDevices.connected()
    private var observer: AudioSystemObserver?

    init() {
        observer = AudioSystemObserver(
            kAudioHardwarePropertyDevices, queue: .main
        ) { [weak self] in
            MainActor.assumeIsolated { self?.all = MicrophoneDevices.connected() }
        }
    }
}

struct MicrophonePrioritySection: View {
    @ObservedObject var settings: Settings
    @StateObject private var connected = ConnectedMicrophones()

    private var ranked: [Microphone] { settings.microphonePriority }

    private var addable: [Microphone] {
        connected.all.filter { device in !ranked.contains { $0.uid == device.uid } }
    }

    /// The ranked microphone the next dictation would use, if any is connected.
    private var nextUID: String? {
        MicrophonePriority.candidates(
            ranked: ranked.map(\.uid),
            connected: connected.all.map(\.uid)
        ).first ?? nil
    }

    var body: some View {
        Section {
            if ranked.isEmpty {
                LabeledContent("Microphone") {
                    Text("System default").foregroundStyle(.secondary)
                }
            }
            ForEach(Array(ranked.enumerated()), id: \.element.id) { index, microphone in
                row(microphone, at: index)
            }
            Menu("Add Microphone") {
                ForEach(addable) { microphone in
                    Button(microphone.name) { settings.addMicrophone(microphone) }
                }
            }
            .fixedSize()
            .disabled(addable.isEmpty)
        } header: {
            Text("Microphone priority")
        } footer: {
            Text(ranked.isEmpty
                 ? "Add microphones to choose which one dictation uses, whatever the system default is."
                 : "Each dictation uses the highest microphone that is connected, or the system default when none are.")
                .foregroundStyle(.secondary)
                .font(.callout)
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: ranked)
    }

    private func row(_ microphone: Microphone, at index: Int) -> some View {
        LabeledContent {
            HStack(spacing: 10) {
                iconButton("chevron.up", "Move \(microphone.name) up") {
                    settings.moveMicrophone(uid: microphone.uid, by: -1)
                }
                .disabled(index == 0)
                iconButton("chevron.down", "Move \(microphone.name) down") {
                    settings.moveMicrophone(uid: microphone.uid, by: 1)
                }
                .disabled(index == ranked.count - 1)
                iconButton("minus.circle", "Remove \(microphone.name)") {
                    settings.removeMicrophone(uid: microphone.uid)
                }
            }
        } label: {
            Text("\(index + 1). \(microphone.name)")
            Text(status(of: microphone))
        }
    }

    private func status(of microphone: Microphone) -> String {
        if microphone.uid == nextUID { return "Used for the next dictation" }
        return connected.all.contains { $0.uid == microphone.uid } ? "Connected" : "Not connected"
    }

    private func iconButton(
        _ symbol: String,
        _ label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.borderless)
            .help(label)
            .accessibilityLabel(label)
    }
}
