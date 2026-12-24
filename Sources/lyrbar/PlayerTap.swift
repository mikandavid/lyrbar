#if compiler(>=6.2)
import AVFoundation
import CoreAudio

/// Reads along with the sound of some processes. They keep playing as usual.
@available(macOS 26.0, *)
final class PlayerTap {
    struct Failure: Error { var status: OSStatus }

    let queue = DispatchQueue(label: "com.lyrbar.tap", qos: .userInitiated)
    /// Called on `queue` with the time of the first frame on the
    /// `systemUptime` clock.
    var onSound: ((AVAudioPCMBuffer, _ time: Double, _ isSilent: Bool) -> Void)?

    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var procedure: AudioDeviceIOProcID?
    private let output: AudioObjectID
    private let format: AVAudioFormat

    private static func defaultOutput() -> AudioObjectID {
        AudioObject.value(AudioObjectID(kAudioObjectSystemObject),
                          kAudioHardwarePropertyDefaultOutputDevice,
                          initial: AudioObjectID(kAudioObjectUnknown)) ?? 0
    }
    var outputChanged: Bool { Self.defaultOutput() != output }

    init(source: PlayerProcess, muted: Bool = false) throws {
        output = Self.defaultOutput()
        let description = CATapDescription(stereoMixdownOfProcesses: source.ids)
        description.name = "Lyrbar auto-sync"
        description.isPrivate = true
        description.muteBehavior = muted ? .muted : .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else { throw Failure(status: status) }
        guard var stream = AudioObject.value(tap, kAudioTapPropertyFormat,
                                             initial: AudioStreamBasicDescription()),
              let format = AVAudioFormat(streamDescription: &stream),
              let outputUID = AudioObject.string(output, kAudioDevicePropertyDeviceUID) else {
            AudioHardwareDestroyProcessTap(tap)
            throw Failure(status: kAudioHardwareUnspecifiedError)
        }
        self.format = format
        self.tap = tap
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Lyrbar auto-sync",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device)
        guard status == noErr else {
            AudioHardwareDestroyProcessTap(tap)
            throw Failure(status: status)
        }
    }

    func start() throws {
        var status = AudioDeviceCreateIOProcIDWithBlock(&procedure, device, queue) {
            [weak self] _, input, inputTime, _, _ in
            guard let self, let buffer = AVAudioPCMBuffer(
                pcmFormat: self.format, bufferListNoCopy: input, deallocator: nil) else { return }
            let time = inputTime.pointee.mFlags.contains(.hostTimeValid)
                ? AVAudioTime.seconds(forHostTime: inputTime.pointee.mHostTime)
                : ProcessInfo.processInfo.systemUptime
            self.onSound?(buffer, time, Self.isSilent(buffer))
        }
        if status == noErr { status = AudioDeviceStart(device, procedure) }
        guard status == noErr else { throw Failure(status: status) }
    }

    private static func isSilent(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard let data = buffer.floatChannelData else { return false }
        return (0..<Int(buffer.frameLength) * (buffer.format.isInterleaved ? buffer.stride : 1))
            .allSatisfy { data[0][$0] == 0 }
    }

    deinit {
        if let procedure {
            AudioDeviceStop(device, procedure)
            AudioDeviceDestroyIOProcID(device, procedure)
        }
        AudioHardwareDestroyAggregateDevice(device)
        AudioHardwareDestroyProcessTap(tap)
    }
}
#endif
