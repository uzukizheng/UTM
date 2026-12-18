//
// Copyright © 2026 UTM contributors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

import AVFoundation
import CoreAudio
import Foundation
import SwiftConnect

enum UTMRemoteAudioError: LocalizedError {
    case unsupportedSystem
    case noSound
    case coreAudio(OSStatus)
    case unsupportedFormat

    var errorDescription: String? {
        switch self {
        case .unsupportedSystem:
            return NSLocalizedString("Sound needs macOS 14.2 or later on the Mac.", comment: "UTMRemoteAudioSession")
        case .noSound:
            return NSLocalizedString("The virtual machine plays no sound on the Mac: it needs a sound device.", comment: "UTMRemoteAudioSession")
        case .coreAudio(let status):
            return String.localizedStringWithFormat(NSLocalizedString("UTM could not record the virtual machine's sound (error %d). Allow UTM to record system audio in System Settings, Privacy & Security.", comment: "UTMRemoteAudioSession"), status)
        case .unsupportedFormat:
            return NSLocalizedString("The virtual machine's sound is in a format UTM cannot send.", comment: "UTMRemoteAudioSession")
        }
    }
}

/// Where the sound of a remote display comes from, already encoded as AAC.
protocol UTMRemoteAudioSource: AnyObject {
    /// Called on the source's own queue with encoded packets and the encoder's magic cookie.
    var onPackets: (([Data], Data) -> Void)? { get set }
    var sampleRate: Double { get }
    var channels: Int { get }
    /// What the source has done so far, for the display's diagnostics.
    var diagnostics: [String: Any] { get }
    func start() throws
    func stop()
}

/// Streams the sound of an open display to its UTM Remote client.
///
/// Virtualization plays a virtual machine's sound on the Mac from its own process, so the sound is
/// recorded from that process, encoded as AAC and sent in `DisplayAudio` messages; the Mac stays
/// silent meanwhile. The client's reply to a message acknowledges it, and while too many wait for
/// one, sound is dropped instead of queued, so it never falls far behind the picture.
@MainActor
final class UTMRemoteAudioSession {
    typealias Client = UTMRemoteMessageClient

    /// AAC packets in a message: two are about 43 ms of sound.
    private static let packetsPerMessage = 2
    /// Messages that may wait for their reply before sound is dropped: about half a second.
    private static let maximumUnacknowledged = 12
    /// How long any audio message may remain unacknowledged before recording stops so a backgrounded or vanished
    /// client does not leave the Mac muted indefinitely, even if the virtual machine later falls silent.
    private static let stallTimeout: UInt64 = 12_000_000_000
    static let bitrate = 128_000

    private let vmID: UUID
    private let peer: UTMRemotePeer<UTMRemoteMessageServer>
    private var stopCapture: (() -> Void)?
    private var pending: [Data] = []
    private var sequence: UInt32 = 0
    private var unacknowledged = 0
    private var unacknowledgedTimes: [UInt32: UInt64] = [:]
    private var messagesDropped = 0
    private var failure: String?
    private var captureDiagnostics: (() -> [String: Any])?

    /// Sends the sound Virtualization's processes play, which is where Apple VMs play theirs.
    convenience init(vmID: UUID, peer: UTMRemotePeer<UTMRemoteMessageServer>) throws {
        guard #available(macOS 14.2, *) else {
            throw UTMRemoteAudioError.unsupportedSystem
        }
        try self.init(vmID: vmID, peer: peer, source: try UTMRemoteAudioCapture(bitrate: Self.bitrate))
    }

    /// Sends the sound of a source.
    init(vmID: UUID, peer: UTMRemotePeer<UTMRemoteMessageServer>, source: UTMRemoteAudioSource) throws {
        self.vmID = vmID
        self.peer = peer
        let sampleRate = source.sampleRate
        let channels = source.channels
        source.onPackets = { [weak self] packets, magicCookie in
            Task { @MainActor in
                self?.enqueue(packets, sampleRate: sampleRate, channels: channels, magicCookie: magicCookie)
            }
        }
        try source.start()
        stopCapture = {
            source.stop()
        }
        captureDiagnostics = {
            source.diagnostics
        }
        logger.debug("remote sound of \(vmID): AAC at \(sampleRate) Hz, \(channels) channels")
    }

    func stop() {
        unacknowledgedTimes.removeAll()
        stopCapture?()
        stopCapture = nil
    }

    /// Stops recording if an audio packet has gone unacknowledged past `stallTimeout`, restoring the Mac's sound,
    /// and notifies the client with an empty `DisplayAudio` message so an active foreground client can ask for
    /// sound again once the link recovers.
    func checkStalled(now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) {
        guard stopCapture != nil,
              let oldest = unacknowledgedTimes.values.min(),
              now &- oldest > Self.stallTimeout else {
            return
        }
        failure = NSLocalizedString("The client stopped acknowledging sound.", comment: "UTMRemoteAudioSession")
        stop()
        notifyStopped()
    }

    private func notifyStopped() {
        let notice = Client.DisplayAudio.Request(
            id: vmID,
            sequence: sequence,
            sampleRate: 0,
            channels: 0,
            magicCookie: Data(),
            packets: []
        )
        guard let encoded = try? notice.encode() else {
            return
        }
        sequence &+= 1
        _ = peer.enqueuePreencoded(id: Client.DisplayAudio.id.rawValue, data: encoded)
    }

    var isRunning: Bool {
        stopCapture != nil
    }

    /// What the sound has done so far, for the display's diagnostics.
    var diagnostics: [String: Any] {
        var info = captureDiagnostics?() ?? [:]
        info["isRunning"] = isRunning
        info["messagesSent"] = Int(sequence)
        info["messagesDropped"] = messagesDropped
        info["unacknowledged"] = unacknowledged
        if let failure = failure {
            info["failure"] = failure
        }
        return info
    }

    private func enqueue(_ packets: [Data], sampleRate: Double, channels: Int, magicCookie: Data) {
        guard stopCapture != nil else {
            return
        }
        pending.append(contentsOf: packets)
        while pending.count >= Self.packetsPerMessage {
            let batch = Array(pending.prefix(Self.packetsPerMessage))
            pending.removeFirst(batch.count)
            guard unacknowledged < Self.maximumUnacknowledged else {
                messagesDropped += 1
                checkStalled()
                if stopCapture == nil {
                    return
                }
                continue
            }
            let packetSequence = sequence
            let request = Client.DisplayAudio.Request(id: vmID, sequence: packetSequence, sampleRate: sampleRate, channels: channels, magicCookie: magicCookie, packets: batch)
            let encoded: Data
            do {
                encoded = try request.encode()
            } catch {
                failure = error.localizedDescription
                stop()
                return
            }
            sequence &+= 1
            unacknowledged += 1
            unacknowledgedTimes[packetSequence] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let reply = peer.enqueuePreencoded(id: Client.DisplayAudio.id.rawValue, data: encoded)
            Task {
                do {
                    _ = try await reply.wait()
                } catch {
                    // the client cannot take sound: stop recording, which also gives the Mac its sound back
                    self.failure = error.localizedDescription
                    self.stop()
                }
                self.unacknowledgedTimes.removeValue(forKey: packetSequence)
                self.unacknowledged = max(0, self.unacknowledged - 1)
            }
        }
    }
}

/// Records the sound Virtualization's processes play, which is where virtual machines play theirs,
/// and encodes it as AAC. Several Apple virtual machines running at once are recorded together.
@available(macOS 14.2, *)
private final class UTMRemoteAudioCapture: UTMRemoteAudioSource {
    private static let virtualMachineBundleID = "com.apple.Virtualization.VirtualMachine"

    /// Called on the capture's queue with encoded packets and the encoder's magic cookie.
    var onPackets: (([Data], Data) -> Void)?
    let sampleRate: Double
    let channels: Int

    private let queue = DispatchQueue(label: "UTM Remote Audio")
    private let inputFormat: AVAudioFormat
    private let encodedFormat: AVAudioFormat
    private let encoder: AVAudioConverter
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var input: [AVAudioPCMBuffer] = []
    /// Frames of silence in a row: past half a second of it, nothing is encoded, so nothing is sent.
    private var silentFrames = 0
    // counters, on `queue`
    private var callbacks = 0
    private var framesRecorded = 0
    private var framesSkipped = 0
    private var packetsEncoded = 0
    private var peak: Float = 0

    init(bitrate: Int) throws {
        let processes = Self.virtualMachineProcesses()
        guard !processes.isEmpty else {
            throw UTMRemoteAudioError.noSound
        }
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.name = "UTM Remote"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        var tapID = AudioObjectID(kAudioObjectUnknown)
        try Self.check(AudioHardwareCreateProcessTap(description, &tapID))
        self.tapID = tapID
        do {
            var stream = AudioStreamBasicDescription()
            try Self.check(Self.read(tapID, kAudioTapPropertyFormat, into: &stream))
            guard let inputFormat = AVAudioFormat(streamDescription: &stream),
                  let encodedFormat = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                                                               AVSampleRateKey: inputFormat.sampleRate,
                                                               AVNumberOfChannelsKey: inputFormat.channelCount]),
                  let encoder = AVAudioConverter(from: inputFormat, to: encodedFormat) else {
                throw UTMRemoteAudioError.unsupportedFormat
            }
            encoder.bitRate = bitrate
            self.inputFormat = inputFormat
            self.encodedFormat = encodedFormat
            self.encoder = encoder
            sampleRate = inputFormat.sampleRate
            channels = Int(inputFormat.channelCount)
            var aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "UTM Remote",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                                   kAudioSubTapDriftCompensationKey: true]],
            ]
            // the Mac's output device clocks the recording
            if let output = Self.defaultOutputDeviceUID() {
                aggregate[kAudioAggregateDeviceMainSubDeviceKey] = output
                aggregate[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: output]]
            }
            var deviceID = AudioObjectID(kAudioObjectUnknown)
            try Self.check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &deviceID))
            self.deviceID = deviceID
        } catch {
            AudioHardwareDestroyProcessTap(tapID)
            throw error
        }
    }

    deinit {
        stop()
    }

    func start() throws {
        var procID: AudioDeviceIOProcID?
        try Self.check(AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, queue) { [weak self] _, inputData, _, _, _ in
            self?.record(inputData)
        })
        self.procID = procID
        try Self.check(AudioDeviceStart(deviceID, procID))
    }

    func stop() {
        if let procID = procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
            self.procID = nil
        }
        if deviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(deviceID)
            deviceID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    /// Copies what the tap gave, which is only valid during the call, and encodes it.
    private func record(_ bufferList: UnsafePointer<AudioBufferList>) {
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        let bytesPerFrame = inputFormat.streamDescription.pointee.mBytesPerFrame
        guard let first = source.first, bytesPerFrame > 0 else {
            return
        }
        let frames = AVAudioFrameCount(first.mDataByteSize / bytesPerFrame)
        guard frames > 0, let copy = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frames) else {
            return
        }
        copy.frameLength = frames
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, destination) {
            if let fromData = from.mData, let toData = to.mData {
                memcpy(toData, fromData, Int(min(from.mDataByteSize, to.mDataByteSize)))
            }
        }
        callbacks += 1
        framesRecorded += Int(frames)
        let level = Self.peak(of: copy)
        peak = max(peak, level)
        if level < 0.0001 {
            silentFrames += Int(frames)
            if silentFrames > Int(sampleRate / 2) {
                framesSkipped += Int(frames)
                return
            }
        } else {
            silentFrames = 0
        }
        input.append(copy)
        encode()
    }

    var diagnostics: [String: Any] {
        queue.sync {
            ["callbacks": callbacks,
             "framesRecorded": framesRecorded,
             "framesSkippedAsSilent": framesSkipped,
             "packetsEncoded": packetsEncoded,
             "peak": Double(peak),
             "format": "\(sampleRate) Hz, \(channels) channels, \(inputFormat.commonFormat == .pcmFormatFloat32 ? "float" : "other")"]
        }
    }

    /// The loudest sample, or 1 for a format this does not read, which then never counts as silent.
    private static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData else {
            return 1
        }
        let samples = Int(buffer.frameLength) * (buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1)
        let count = buffer.format.isInterleaved ? 1 : Int(buffer.format.channelCount)
        var peak: Float = 0
        for channel in 0..<count {
            for index in 0..<samples {
                peak = max(peak, abs(channels[channel][index]))
            }
        }
        return peak
    }

    private func encode() {
        while true {
            let output = AVAudioCompressedBuffer(format: encodedFormat, packetCapacity: 8, maximumPacketSize: max(encoder.maximumOutputPacketSize, 1))
            var error: NSError?
            let status = encoder.convert(to: output, error: &error) { [weak self] _, inputStatus in
                guard let self = self, !self.input.isEmpty else {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                inputStatus.pointee = .haveData
                return self.input.removeFirst()
            }
            if output.packetCount > 0, let descriptions = output.packetDescriptions {
                let packets = (0..<Int(output.packetCount)).map { index -> Data in
                    let description = descriptions[index]
                    return Data(bytes: output.data.advanced(by: Int(description.mStartOffset)), count: Int(description.mDataByteSize))
                }
                packetsEncoded += packets.count
                onPackets?(packets, encoder.magicCookie ?? Data())
            }
            if status != .haveData {
                if status == .error {
                    logger.debug("remote sound could not be encoded: \(error?.localizedDescription ?? "")")
                }
                return
            }
        }
    }

    private static func defaultOutputDeviceUID() -> String? {
        var device = AudioObjectID(kAudioObjectUnknown)
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, into: &device) == noErr, device != kAudioObjectUnknown else {
            return nil
        }
        var uid: Unmanaged<CFString>?
        guard read(device, kAudioDevicePropertyDeviceUID, into: &uid) == noErr, let uid = uid else {
            return nil
        }
        return uid.takeRetainedValue() as String
    }

    /// The audio objects of Virtualization's processes.
    private static func virtualMachineProcesses() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        var processes = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else {
            return []
        }
        return processes.filter { process in
            var bundleID: Unmanaged<CFString>?
            guard read(process, kAudioProcessPropertyBundleID, into: &bundleID) == noErr, let bundleID = bundleID?.takeRetainedValue() else {
                return false
            }
            return bundleID as String == virtualMachineBundleID
        }
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, into value: inout T) -> OSStatus {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer)
        }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else {
            throw UTMRemoteAudioError.coreAudio(status)
        }
    }
}
