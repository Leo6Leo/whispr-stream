import AudioToolbox
import CoreAudio
import Foundation

/// Captures the preferred microphone, or the default input when none is
/// connected, and delivers mono 16 kHz Int16 buffers.
///
/// Built on AudioQueue rather than AVAudioEngine. With AirPods as the input,
/// `AVAudioEngine.inputNode` blocks for ~3.4 s negotiating a Bluetooth format
/// before the first sample; AudioQueue delivers its first buffer in ~0.5 s
/// and converts to the sidecar's 16 kHz Int16 format itself.
final class AudioCapture {
    private static let recoveryDelay: TimeInterval = 0.25
    private static let maximumRecoveryAttempts = 20
    /// 40 ms per buffer at 16 kHz Int16 mono. The HUD waveform advances one
    /// bar per delivered buffer, so this cadence (25 Hz, close to the old
    /// AVAudioEngine tap) is what keeps it fluid; 100 ms buffers made it step.
    private static let bufferBytes: UInt32 = 1_280
    private static let bufferCount = 4

    private static let format = AudioStreamBasicDescription(
        mSampleRate: 16_000,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        mBytesPerPacket: 2,
        mFramesPerPacket: 1,
        mBytesPerFrame: 2,
        mChannelsPerFrame: 1,
        mBitsPerChannel: 16,
        mReserved: 0
    )

    /// Owns every queue operation so the hotkey handler never waits on the
    /// audio device. Serial, so a stop always runs after its start.
    private let controlQueue = DispatchQueue(
        label: "com.whisprstream.microphone",
        qos: .userInitiated
    )
    private let bufferQueue = DispatchQueue(
        label: "com.whisprstream.microphone.buffers",
        qos: .userInitiated
    )
    private var queue: AudioQueueRef?
    private var isCapturing = false
    private var recoveryWork: DispatchWorkItem?
    /// Ranked device UIDs for the current dictation, best first.
    private var rankedUIDs: [String] = []
    /// The ranked device being captured; nil while following the default input.
    private var activeUID: String?
    /// What `activeUID` referred to when its queue started.
    private var activeDevice: AudioDeviceID?
    private var observers: [AudioSystemObserver] = []

    /// Called on an audio thread with converted PCM and a 0...1 level estimate.
    var onBuffer: ((Data, Float) -> Void)?

    /// Called on the main queue when the input cannot start or be recovered.
    var onFailure: ((Error) -> Void)?

    init() {
        // An AudioQueue stays bound to the device it was created on, so a new
        // default input (AirPods connecting or leaving) needs a new queue.
        observers = [
            AudioSystemObserver(
                kAudioHardwarePropertyDefaultInputDevice, queue: controlQueue
            ) { [weak self] in self?.handleDefaultInputChange() },
            AudioSystemObserver(
                kAudioHardwarePropertyDevices, queue: controlQueue
            ) { [weak self] in self?.handleDeviceListChange() },
        ]
    }

    deinit {
        recoveryWork?.cancel()
        if let queue {
            AudioQueueStop(queue, true)
            AudioQueueDispose(queue, true)
        }
    }

    /// Uses the first of `rankedUIDs` that is connected, else the default input.
    /// Returns immediately; failures arrive through `onFailure`.
    func start(rankedUIDs: [String] = []) {
        let requestedAt = Date()
        controlQueue.async { [self] in
            recoveryWork?.cancel()
            isCapturing = true
            self.rankedUIDs = rankedUIDs
            do {
                try startFreshQueue()
                let waited = Date().timeIntervalSince(requestedAt)
                if waited > 0.3 {
                    Log.write("microphone took \(Int(waited * 1000))ms to start")
                }
            } catch {
                isCapturing = false
                stopCurrentQueue()
                Log.write("microphone failed to start: \(error.localizedDescription)")
                DispatchQueue.main.async { self.onFailure?(error) }
            }
        }
    }

    func stop() {
        controlQueue.async { [self] in
            isCapturing = false
            recoveryWork?.cancel()
            recoveryWork = nil
            stopCurrentQueue()
        }
    }

    /// Tries each candidate in turn, so a connected microphone that refuses to
    /// start does not cost the dictation.
    private func startFreshQueue() throws {
        stopCurrentQueue()
        let candidates = MicrophonePriority.candidates(
            ranked: rankedUIDs,
            connected: rankedUIDs.isEmpty ? [] : MicrophoneDevices.connected().map(\.uid)
        )
        for uid in candidates {
            do {
                // Looked up before the queue binds, so a reconnect in between
                // shows as a change rather than going unnoticed.
                let device = uid.flatMap(MicrophoneDevices.deviceID(forUID:))
                try startQueue(on: uid)
                activeUID = uid
                activeDevice = device
                return
            } catch {
                guard uid != nil else { throw error }
                Log.write("preferred microphone failed, trying the next: \(error.localizedDescription)")
            }
        }
    }

    /// Passing nil binds the queue to the default input.
    private func startQueue(on uid: String?) throws {
        var format = Self.format
        var created: AudioQueueRef?
        var status = AudioQueueNewInputWithDispatchQueue(
            &created,
            &format,
            0,
            bufferQueue
        ) { [weak self] queue, buffer, _, _, _ in
            self?.handle(buffer.pointee)
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }
        guard status == noErr, let created else {
            throw CaptureError.queueFailed("create", status)
        }
        if let uid {
            // Set before the queue starts, so the default input is never
            // opened: opening a Bluetooth one switches it to its call profile.
            var device = uid as CFString
            status = withUnsafePointer(to: &device) {
                AudioQueueSetProperty(
                    created,
                    kAudioQueueProperty_CurrentDevice,
                    $0,
                    UInt32(MemoryLayout<CFString>.size)
                )
            }
            guard status == noErr else {
                AudioQueueDispose(created, true)
                throw CaptureError.queueFailed("select a device for", status)
            }
        }
        for _ in 0..<Self.bufferCount {
            var buffer: AudioQueueBufferRef?
            status = AudioQueueAllocateBuffer(created, Self.bufferBytes, &buffer)
            if status == noErr, let buffer {
                status = AudioQueueEnqueueBuffer(created, buffer, 0, nil)
            }
            guard status == noErr else {
                AudioQueueDispose(created, true)
                throw CaptureError.queueFailed("allocate", status)
            }
        }
        status = AudioQueueStart(created, nil)
        guard status == noErr else {
            AudioQueueDispose(created, true)
            throw CaptureError.queueFailed("start", status)
        }
        queue = created
    }

    private func stopCurrentQueue() {
        guard let queue else { return }
        self.queue = nil
        AudioQueueStop(queue, true)
        // Let callbacks already dispatched finish re-enqueueing before the
        // queue they reference is freed.
        bufferQueue.sync {}
        AudioQueueDispose(queue, true)
    }

    private func handleDefaultInputChange() {
        // A ranked microphone stays in use whatever the default becomes.
        guard isCapturing, activeUID == nil else { return }
        Log.write("default audio input changed; rebuilding capture queue")
        stopCurrentQueue()
        scheduleRecovery(attempt: 1)
    }

    /// Moves on when the ranked microphone in use disconnects, even if it is
    /// already back: the queue stays bound to the device that left. Another one
    /// that connects mid-dictation waits for the next, so no words are lost.
    private func handleDeviceListChange() {
        guard isCapturing, let activeUID else { return }
        let device = MicrophoneDevices.deviceID(forUID: activeUID)
        guard device == nil || device != activeDevice else { return }
        Log.write("preferred microphone disconnected; rebuilding capture queue")
        self.activeUID = nil
        activeDevice = nil
        stopCurrentQueue()
        scheduleRecovery(attempt: 1)
    }

    private func scheduleRecovery(attempt: Int) {
        recoveryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.recover(attempt: attempt)
        }
        recoveryWork = work
        controlQueue.asyncAfter(
            deadline: .now() + Self.recoveryDelay,
            execute: work
        )
    }

    private func recover(attempt: Int) {
        guard isCapturing else { return }
        do {
            try startFreshQueue()
            recoveryWork = nil
            Log.write("audio input recovered after device change")
        } catch {
            guard attempt < Self.maximumRecoveryAttempts else {
                isCapturing = false
                recoveryWork = nil
                Log.write("audio input recovery failed: \(error.localizedDescription)")
                DispatchQueue.main.async { self.onFailure?(error) }
                return
            }
            scheduleRecovery(attempt: attempt + 1)
        }
    }

    private func handle(_ buffer: AudioQueueBuffer) {
        let byteCount = Int(buffer.mAudioDataByteSize)
        guard byteCount > 0 else { return }
        let data = Data(bytes: buffer.mAudioData, count: byteCount)
        let level = data.withUnsafeBytes { raw in
            Self.level(of: raw.bindMemory(to: Int16.self))
        }
        onBuffer?(data, level)
    }

    /// RMS on converted samples, mapped to a perceptually useful 0...1.
    static func level(of samples: UnsafeBufferPointer<Int16>) -> Float {
        var sum: Double = 0
        for s in samples { let v = Double(s) / 32768.0; sum += v * v }
        let rms = (sum / Double(max(samples.count, 1))).squareRoot()
        return Float(min(1.0, max(0.0, (rms * 12).squareRoot())))
    }

    private enum CaptureError: LocalizedError {
        case queueFailed(String, OSStatus)

        var errorDescription: String? {
            switch self {
            case let .queueFailed(step, status):
                return "The microphone could not \(step) its audio queue (status \(status))"
            }
        }
    }
}
