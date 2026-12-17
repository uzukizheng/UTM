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

/// Plays the sound of an open display: AAC packets from the Mac, decoded in order and queued a
/// little ahead, so that a late message does not break the sound up, but never so far that it lags
/// the picture.
final class UTMRemoteAudioPlayer {
    /// Sound queued before playback starts, in seconds.
    private static let startQueued = 0.08
    /// Past this much queued sound, after a stall, the queue is dropped to catch up with the picture.
    private static let maximumQueued = 0.4
    /// Messages held while an earlier one is missing.
    private static let maximumHeld = 4

    private struct Sound {
        let packets: [Data]
        let sampleRate: Double
        let channels: Int
        let magicCookie: Data
    }

    private let queue = DispatchQueue(label: "UTM Remote Audio")
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var decoder: AVAudioConverter?
    private var encodedFormat: AVAudioFormat?
    private var decodedFormat: AVAudioFormat?
    private var magicCookie = Data()
    /// Sound that comes while off, as it can just after turning it off, is not played.
    private var isEnabled = false
    private var isPlaying = false
    /// Seconds of sound scheduled and not yet played, in the current run of the player.
    private var queued = 0.0
    /// Counts the player's runs: a buffer of an earlier run, which a stop dropped, does not count.
    private var run = 0
    private var nextSequence: UInt32?
    private var held: [UInt32: Sound] = [:]
    private var needsEngineReconnect = false
    private var observers: [NSObjectProtocol] = []

    init() {
        engine.attach(player)
        observers.append(NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.queue.async {
                self?.needsEngineReconnect = true
                self?.reset()
            }
        })
        #if !os(macOS)
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: nil) { [weak self] _ in
            self?.queue.async {
                self?.reset()
            }
        })
        #endif
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func play(packets: [Data], sequence: UInt32, sampleRate: Double, channels: Int, magicCookie: Data) {
        let sound = Sound(packets: packets, sampleRate: sampleRate, channels: channels, magicCookie: magicCookie)
        queue.async {
            if self.isEnabled {
                self.receive(sound, sequence: sequence)
            }
        }
    }

    func enable() {
        queue.async {
            self.isEnabled = true
            // the Mac counts a new stream of sound from 0
            self.nextSequence = nil
            self.held.removeAll()
        }
    }

    func stop() {
        queue.async {
            self.isEnabled = false
            self.reset()
            self.engine.stop()
            self.nextSequence = nil
            self.held.removeAll()
            #if !os(macOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
    }

    /// Plays sound in the order the Mac sent it: messages can arrive out of order.
    private func receive(_ sound: Sound, sequence: UInt32) {
        var expected = nextSequence ?? sequence
        if sequence &- expected >= UInt32.max / 2 {
            guard expected &- sequence > 50 else {
                return // late
            }
            // far behind: the Mac started counting again, for a new stream of sound
            expected = sequence
            held.removeAll()
        }
        held[sequence] = sound
        if held.count > Self.maximumHeld, held[expected] == nil, let next = held.keys.min(by: { $0 &- expected < $1 &- expected }) {
            // a message is missing: carry on without it
            nextSequence = next
        } else {
            nextSequence = expected
        }
        while let next = nextSequence, let sound = held.removeValue(forKey: next) {
            nextSequence = next &+ 1
            decode(sound)
        }
    }

    private func decode(_ sound: Sound) {
        guard !sound.packets.isEmpty else {
            return
        }
        let isNewFormat = encodedFormat?.sampleRate != sound.sampleRate || encodedFormat?.channelCount != AVAudioChannelCount(sound.channels)
        if isNewFormat || needsEngineReconnect || (!sound.magicCookie.isEmpty && sound.magicCookie != magicCookie) {
            needsEngineReconnect = false
            setUp(sampleRate: sound.sampleRate, channels: sound.channels, magicCookie: sound.magicCookie)
        }
        guard let decoder = decoder, let encodedFormat = encodedFormat, let decodedFormat = decodedFormat else {
            return
        }
        if isPlaying && !engine.isRunning {
            // An audio interruption or route change stopped the engine: drop stale buffers and restart playback.
            reset()
        }
        if queued > Self.maximumQueued {
            // the sound stalled and then came in a burst: drop what is queued to catch up with the picture
            reset()
        }
        let input = AVAudioCompressedBuffer(format: encodedFormat, packetCapacity: AVAudioPacketCount(sound.packets.count), maximumPacketSize: sound.packets.map(\.count).max() ?? 0)
        var offset = 0
        for (index, packet) in sound.packets.enumerated() {
            packet.withUnsafeBytes { bytes in
                if let base = bytes.baseAddress {
                    input.data.advanced(by: offset).copyMemory(from: base, byteCount: packet.count)
                }
            }
            input.packetDescriptions?[index] = AudioStreamPacketDescription(mStartOffset: Int64(offset), mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
            offset += packet.count
        }
        input.packetCount = AVAudioPacketCount(sound.packets.count)
        input.byteLength = UInt32(offset)
        guard let output = AVAudioPCMBuffer(pcmFormat: decodedFormat, frameCapacity: AVAudioFrameCount(1024 * sound.packets.count)) else {
            return
        }
        var isConsumed = false
        var error: NSError?
        _ = decoder.convert(to: output, error: &error) { _, status in
            guard !isConsumed else {
                status.pointee = .noDataNow
                return nil
            }
            isConsumed = true
            status.pointee = .haveData
            return input
        }
        guard output.frameLength > 0 else {
            return
        }
        let seconds = Double(output.frameLength) / decodedFormat.sampleRate
        let run = run
        queued += seconds
        player.scheduleBuffer(output) { [weak self] in
            self?.queue.async {
                if self?.run == run {
                    self?.queued -= seconds
                }
            }
        }
        if !isPlaying && queued >= Self.startQueued {
            start()
        }
    }

    /// Drops what is queued; playback starts again once enough is queued.
    private func reset() {
        player.stop()
        run += 1
        queued = 0
        isPlaying = false
    }

    private func setUp(sampleRate: Double, channels: Int, magicCookie: Data) {
        reset()
        engine.stop()
        var stream = AudioStreamBasicDescription(mSampleRate: sampleRate,
                                                 mFormatID: kAudioFormatMPEG4AAC,
                                                 mFormatFlags: 0,
                                                 mBytesPerPacket: 0,
                                                 mFramesPerPacket: 1024,
                                                 mBytesPerFrame: 0,
                                                 mChannelsPerFrame: UInt32(channels),
                                                 mBitsPerChannel: 0,
                                                 mReserved: 0)
        guard let encoded = AVAudioFormat(streamDescription: &stream),
              let decoded = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels)),
              let decoder = AVAudioConverter(from: encoded, to: decoded) else {
            logger.debug("remote sound in an unsupported format: \(sampleRate) Hz, \(channels) channels")
            self.decoder = nil
            return
        }
        if !magicCookie.isEmpty {
            decoder.magicCookie = magicCookie
        }
        engine.connect(player, to: engine.mainMixerNode, format: decoded)
        self.decoder = decoder
        self.encodedFormat = encoded
        self.decodedFormat = decoded
        self.magicCookie = magicCookie
    }

    private func start() {
        #if !os(macOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        #endif
        do {
            if !engine.isRunning {
                try engine.start()
            }
            player.play()
            isPlaying = true
        } catch {
            logger.debug("remote sound could not play: \(error.localizedDescription)")
        }
    }
}
