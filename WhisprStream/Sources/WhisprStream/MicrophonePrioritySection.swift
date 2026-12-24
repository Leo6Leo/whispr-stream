import CoreAudio
import SwiftUI
import UniformTypeIdentifiers

/// The connected microphones and the system default, kept current while
/// Settings is open.
@MainActor
private final class ConnectedMicrophones: ObservableObject {
    @Published private(set) var all = MicrophoneDevices.connected()
    @Published private(set) var defaultInput = MicrophoneDevices.defaultInput()
    /// How each connected microphone is attached, by UID.
    private(set) var transports: [String: UInt32] = [:]
    private var observers: [AudioSystemObserver] = []

    init() {
        transports = Self.transports(of: all)
        observers = [
            kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice,
        ].map { selector in
            AudioSystemObserver(selector, queue: .main) { [weak self] in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    /// A rename does not change the device list, so nothing announces it.
    func refresh() {
        let current = MicrophoneDevices.connected()
        if current != all {
            transports = Self.transports(of: current)
            all = current
        }
        let currentDefault = MicrophoneDevices.defaultInput()
        if currentDefault != defaultInput { defaultInput = currentDefault }
    }

    private static func transports(of microphones: [Microphone]) -> [String: UInt32] {
        var result: [String: UInt32] = [:]
        for microphone in microphones {
            result[microphone.uid] = MicrophoneDevices.transport(ofUID: microphone.uid)
        }
        return result
    }
}

extension MicrophonePriority {
    enum Status: Equatable {
        case next, connected, disconnected

        var label: String {
            switch self {
            case .next: return "Used for the next dictation"
            case .connected: return "Connected"
            case .disconnected: return "Not connected"
            }
        }
    }

    /// What a ranked microphone's row says. None is next while dictation
    /// listens to system audio, because no microphone is captured then.
    static func status(
        of uid: String,
        ranked: [String],
        connected: [String],
        source: AudioSource
    ) -> Status {
        guard connected.contains(uid) else { return .disconnected }
        let next = candidates(ranked: ranked, connected: connected).first ?? nil
        return source == .microphone && uid == next ? .next : .connected
    }

    /// Whether the next dictation falls through to the system default input.
    static func fallbackIsNext(
        ranked: [String],
        connected: [String],
        source: AudioSource
    ) -> Bool {
        let next = candidates(ranked: ranked, connected: connected).first ?? nil
        return source == .microphone && next == nil
    }

    /// The SF Symbol for a microphone. The name comes first because it is all
    /// that is known about one that is unplugged.
    static func symbol(name: String, transport: UInt32?) -> String {
        let name = name.lowercased()
        if name.contains("airpods max") { return "airpodsmax" }
        if name.contains("airpods pro") { return "airpodspro" }
        if name.contains("airpods") { return "airpods" }
        if name.contains("macbook") { return "laptopcomputer" }
        if name.contains("webcam") || name.contains("camera") { return "web.camera" }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:
            return "desktopcomputer"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless:
            return "iphone"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "headphones"
        default:
            return name.contains("iphone") ? "iphone" : "mic"
        }
    }
}

/// Every microphone the Mac offers, in the order dictation tries them. The
/// system default is a row like the others: microphones dragged above it are
/// preferred, and it starts on top, so nothing changes until the user drags.
struct MicrophonePrioritySection: View {
    @ObservedObject var settings: Settings
    @StateObject private var connected = ConnectedMicrophones()
    /// The row being dragged, so the rows it passes over can make room.
    @State private var dragging: MicrophonePriority.Row?

    private typealias Row = MicrophonePriority.Row

    private var ranked: [Microphone] { settings.microphonePriority }

    private var rows: [Row] {
        MicrophonePriority.rows(
            ranked: ranked.map(\.uid),
            connected: connected.all.map(\.uid)
        )
    }

    private var fallbackIsNext: Bool {
        MicrophonePriority.fallbackIsNext(
            ranked: ranked.map(\.uid),
            connected: connected.all.map(\.uid),
            source: settings.audioSource
        )
    }

    private var footer: String {
        let rule = "Each dictation uses the first connected microphone in this list. Drag one above System default to prefer it."
        switch settings.audioSource {
        case .microphone: return rule
        case .systemAudio: return "Not used while listening to system audio. " + rule
        }
    }

    var body: some View {
        Section {
            ForEach(rows, id: \.self) { row in
                switch row {
                case .microphone(let uid):
                    if let microphone = microphone(uid) {
                        microphoneRow(microphone)
                    }
                case .systemDefault:
                    systemDefaultRow
                }
            }
        } header: {
            Text("Microphone priority")
        } footer: {
            Text(footer)
                .foregroundStyle(.secondary)
                .font(.callout)
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: rows)
        .onChange(of: connected.all, initial: true) { _, microphones in
            settings.updateMicrophoneNames(from: microphones)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in connected.refresh() }
    }

    private func microphoneRow(_ microphone: Microphone) -> some View {
        let rank = ranked.firstIndex { $0.uid == microphone.uid }
        let status = status(of: microphone)
        let isNext = rank != nil && status == .next
        return rowLayout(
            number: rank.map { $0 + 1 },
            symbol: symbol(of: microphone),
            isNext: isNext,
            title: microphone.name,
            // Below the system default a microphone is only used by being it.
            subtitle: rank == nil ? "Not preferred" : status.label,
            dimmed: rank == nil || status == .disconnected
        ) {
            // A connected microphone is always listed, so only one that is
            // unplugged can be taken off the list.
            if status == .disconnected {
                Button {
                    settings.removeMicrophone(uid: microphone.uid)
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.tertiary)
                .help("Forget \(microphone.name)")
                .accessibilityLabel("Forget \(microphone.name)")
            }
        }
        .reorderable(.microphone(microphone.uid), dragging: $dragging, move: move)
        .contextMenu {
            Button("Move Up") { moveUp(microphone, from: rank) }
                .disabled(rank == 0)
            Button("Move Down") { moveDown(microphone, from: rank) }
                .disabled(rank == nil)
            if status == .disconnected {
                Divider()
                Button("Forget", role: .destructive) {
                    settings.removeMicrophone(uid: microphone.uid)
                }
            }
        }
        // Dragging has no keyboard or VoiceOver equivalent.
        .accessibilityAction(named: "Move Up") { moveUp(microphone, from: rank) }
        .accessibilityAction(named: "Move Down") { moveDown(microphone, from: rank) }
    }

    private var systemDefaultRow: some View {
        rowLayout(
            number: ranked.count + 1,
            symbol: "gearshape",
            isNext: fallbackIsNext,
            title: "System default",
            subtitle: fallbackIsNext
                ? MicrophonePriority.Status.next.label
                : ranked.isEmpty
                    ? "The input chosen in System Settings"
                    : "If none above is connected",
            dimmed: false
        ) {
            if let name = connected.defaultInput?.name {
                Text(name)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help("The Mac's current input")
            }
        }
        .reorderable(.systemDefault, dragging: $dragging, move: move)
    }

    private func rowLayout<Trailing: View>(
        number: Int?,
        symbol: String,
        isNext: Bool,
        title: String,
        subtitle: String,
        dimmed: Bool,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 10) {
            Text(number.map(String.init) ?? "")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 14)
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isNext ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                .frame(width: 28, height: 28)
                .overlay {
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isNext ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .foregroundStyle(dimmed ? .secondary : .primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(isNext ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            // The words that say what happens outrank the detail beside them.
            .layoutPriority(1)
            Spacer(minLength: 8)
            trailing()
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .help("Drag to reorder")
                .accessibilityHidden(true)
        }
        .padding(.vertical, 2)
        .opacity(dimmed ? 0.7 : 1)
    }

    /// Applies a drag: whatever ends up above the system default is ranked.
    private func move(_ row: Row, onto target: Row) {
        let uids = MicrophonePriority.ranking(afterMoving: row, onto: target, in: rows)
        settings.setMicrophonePriority(uids.compactMap(microphone))
    }

    /// From below the system default, up means becoming the last preferred.
    private func moveUp(_ microphone: Microphone, from rank: Int?) {
        if rank == nil {
            settings.addMicrophone(microphone)
        } else {
            settings.moveMicrophone(uid: microphone.uid, by: -1)
        }
    }

    /// From the last preferred place, down means below the system default.
    private func moveDown(_ microphone: Microphone, from rank: Int?) {
        guard let rank else { return }
        if rank == ranked.count - 1 {
            settings.removeMicrophone(uid: microphone.uid)
        } else {
            settings.moveMicrophone(uid: microphone.uid, by: 1)
        }
    }

    private func microphone(_ uid: String) -> Microphone? {
        ranked.first { $0.uid == uid } ?? connected.all.first { $0.uid == uid }
    }

    private func symbol(of microphone: Microphone) -> String {
        MicrophonePriority.symbol(
            name: microphone.name,
            transport: connected.transports[microphone.uid]
        )
    }

    private func status(of microphone: Microphone) -> MicrophonePriority.Status {
        MicrophonePriority.status(
            of: microphone.uid,
            ranked: ranked.map(\.uid),
            connected: connected.all.map(\.uid),
            source: settings.audioSource
        )
    }
}

private extension View {
    /// Lets the row be dragged onto another, and makes room for one dragged
    /// onto it.
    func reorderable(
        _ row: MicrophonePriority.Row,
        dragging: Binding<MicrophonePriority.Row?>,
        move: @escaping (MicrophonePriority.Row, MicrophonePriority.Row) -> Void
    ) -> some View {
        contentShape(Rectangle())
            .onDrag {
                dragging.wrappedValue = row
                // Private to this app: the row is not text to drop elsewhere.
                let provider = NSItemProvider()
                provider.registerDataRepresentation(
                    forTypeIdentifier: UTType.data.identifier, visibility: .ownProcess
                ) { completion in
                    completion(Data(), nil)
                    return nil
                }
                return provider
            }
            .onDrop(
                of: [.data],
                delegate: RowDropDelegate(target: row, dragging: dragging, move: move)
            )
    }
}

/// Reorders while the drag is still in the air, so the list shows where the
/// row will land.
private struct RowDropDelegate: DropDelegate {
    let target: MicrophonePriority.Row
    @Binding var dragging: MicrophonePriority.Row?
    let move: (MicrophonePriority.Row, MicrophonePriority.Row) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != target else { return }
        move(dragging, target)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}
