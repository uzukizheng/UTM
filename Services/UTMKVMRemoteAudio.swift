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

/// The sound of a computer behind a USB KVM for its remote display: the KVM's audio input, encoded as AAC.
///
/// The Mac stops playing the computer's sound while it is sent, as it does an Apple VM's.
final class UTMKVMRemoteAudio: UTMRemoteAudioSource {
    /// Sample rates AAC takes: the device's sound is converted to the highest one it reaches.
    private static let aacSampleRates: [Double] = [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000]

    /// Called on the sound's queue with encoded packets and the encoder's magic cookie.
    var onPackets: (([Data], Data) -> Void)?
    let sampleRate: Double
    let channels: Int

    private let setSoundHandler: ((@Sendable (CMSampleBuffer) -> Void)?) -> Void
    private let bitrate: Int
    private let encodedFormat: AVAudioFormat

    /// The following are only used on the sound's queue
    private var encoder: AVAudioConverter?
    private var input: [AVAudioPCMBuffer] = []
    /// Frames of silence in a row: past half a second of it, nothing is encoded, so nothing is sent.
    private var silentFrames = 0

    /// Guarded by `lock`
    private var framesRecorded = 0
    private var framesSkipped = 0
    private var packetsEncoded = 0
    private var peak: Float = 0
    private var inputDescription = "none"
    private let lock = NSLock()

    /// - Parameters:
    ///   - deviceSampleRate: Sample rate of the device's sound
    ///   - deviceChannels: Channels of the device's sound
    ///   - bitrate: Bitrate of a stereo sound, of which mono gets half
    ///   - setSoundHandler: Starts or stops handing out the device's sound, which the Mac does not play meanwhile
    init(sampleRate deviceSampleRate: Double, channels deviceChannels: Int, bitrate: Int, setSoundHandler: @escaping ((@Sendable (CMSampleBuffer) -> Void)?) -> Void) throws {
        sampleRate = Self.aacSampleRates.last(where: { $0 <= deviceSampleRate }) ?? Self.aacSampleRates[0]
        channels = min(max(deviceChannels, 1), 2)
        guard let encodedFormat = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                                                           AVSampleRateKey: sampleRate,
                                                           AVNumberOfChannelsKey: channels]) else {
            throw UTMRemoteAudioError.unsupportedFormat
        }
        self.encodedFormat = encodedFormat
        self.bitrate = channels == 1 ? bitrate / 2 : bitrate
        self.setSoundHandler = setSoundHandler
    }

    deinit {
        stop()
    }

    func start() throws {
        setSoundHandler { [weak self] sampleBuffer in
            self?.record(sampleBuffer)
        }
    }

    func stop() {
        setSoundHandler(nil)
    }

    var diagnostics: [String: Any] {
        lock.lock()
        defer {
            lock.unlock()
        }
        return ["source": "USB KVM",
                "framesRecorded": framesRecorded,
                "framesSkippedAsSilent": framesSkipped,
                "packetsEncoded": packetsEncoded,
                "peak": Double(peak),
                "format": inputDescription]
    }

    /// Copies the device's sound, which may be in any linear format, and encodes it.
    private func record(_ sampleBuffer: CMSampleBuffer) {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: stream) else {
            return
        }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            return
        }
        buffer.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList) == noErr else {
            return
        }
        if encoder?.inputFormat != format {
            // the device's sound changed format, or this is its first sound
            encoder = AVAudioConverter(from: format, to: encodedFormat)
            encoder?.bitRate = bitrate
            input.removeAll()
            lock.lock()
            inputDescription = "\(format.sampleRate) Hz, \(format.channelCount) channels, \(Self.describe(format.commonFormat))"
            lock.unlock()
        }
        let level = Self.peak(of: buffer)
        lock.lock()
        framesRecorded += Int(frames)
        peak = max(peak, level)
        lock.unlock()
        if level < 0.0001 {
            silentFrames += Int(frames)
            if silentFrames > Int(format.sampleRate / 2) {
                lock.lock()
                framesSkipped += Int(frames)
                lock.unlock()
                return
            }
        } else {
            silentFrames = 0
        }
        input.append(buffer)
        encode()
    }

    private func encode() {
        guard let encoder = encoder else {
            return
        }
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
                lock.lock()
                packetsEncoded += packets.count
                lock.unlock()
                onPackets?(packets, encoder.magicCookie ?? Data())
            }
            if status != .haveData {
                if status == .error {
                    logger.debug("remote sound of a KVM could not be encoded: \(error?.localizedDescription ?? "")")
                }
                return
            }
        }
    }

    /// The loudest sample, or 1 for a format this does not read, which then never counts as silent.
    static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        let isInterleaved = buffer.format.isInterleaved
        let samples = Int(buffer.frameLength) * (isInterleaved ? Int(buffer.format.channelCount) : 1)
        let count = isInterleaved ? 1 : Int(buffer.format.channelCount)
        var peak: Float = 0
        if let channels = buffer.floatChannelData {
            for channel in 0..<count {
                for index in 0..<samples {
                    peak = max(peak, abs(channels[channel][index]))
                }
            }
        } else if let channels = buffer.int16ChannelData {
            for channel in 0..<count {
                for index in 0..<samples {
                    peak = max(peak, abs(Float(channels[channel][index])) / Float(Int16.max))
                }
            }
        } else {
            return 1
        }
        return peak
    }

    private static func describe(_ format: AVAudioCommonFormat) -> String {
        switch format {
        case .pcmFormatFloat32: return "float"
        case .pcmFormatFloat64: return "double"
        case .pcmFormatInt16: return "16-bit"
        case .pcmFormatInt32: return "32-bit"
        default: return "other"
        }
    }
}
