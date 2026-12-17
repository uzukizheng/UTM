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
import CoreImage

/// Picture of a target computer from a USB KVM's video capture device, and its sound when the device has an audio
/// input of the same name.
final class UTMKVMCapture: NSObject {
    /// A video capture device of the host, for a user to pick.
    struct DeviceInfo: Hashable, Identifiable {
        let id: String
        let name: String
    }

    /// Size of a picture in pixels.
    struct Resolution: Codable, Hashable, CustomStringConvertible {
        var width: Int
        var height: Int

        enum CodingKeys: String, CodingKey {
            case width = "Width"
            case height = "Height"
        }

        var description: String {
            "\(width) × \(height)"
        }
    }

    /// Picked when the configuration has no resolution and the device has it, as the usual output of a computer.
    static let preferredResolution = Resolution(width: 1920, height: 1080)

    private static let uncompressedPixelFormats: Set<OSType> = [
        kCVPixelFormatType_422YpCbCr8,
        kCVPixelFormatType_422YpCbCr8_yuvs,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_32BGRA,
    ]

    let session = AVCaptureSession()
    let videoDevice: AVCaptureDevice
    /// Size of the picture as the device was asked for it.
    let resolution: Resolution

    private let videoOutput = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "UTM KVM video", qos: .userInteractive)
    private let soundOutput = AVCaptureAudioDataOutput()
    private let soundQueue = DispatchQueue(label: "UTM KVM sound", qos: .userInteractive)
    /// Plays the computer's sound on the Mac, if the device has sound.
    private var soundPreview: AVCaptureAudioPreviewOutput?

    /// Sample rate and channels of the computer's sound, if the device has sound.
    private(set) var soundFormat: (sampleRate: Double, channels: Int)?
    private let activeFormat: AVCaptureDevice.Format
    private let activeFrameDuration: CMTime
    private var observers: [NSObjectProtocol] = []

    /// After the last picture is asked for a remote display, new frames are compared with the one before
    /// for this long, to tell a still picture from a changing one.
    private static let comparisonTime: UInt64 = 2_000_000_000

    /// Guarded by `frameLock`
    private static let defaultSoundHandlerID = UUID()
    private var _soundHandlers: [UUID: @Sendable (CMSampleBuffer) -> Void] = [:]
    private var _frameHandler: (@Sendable (CMSampleBuffer) -> Void)?
    private var _lastImageBuffer: CVImageBuffer?
    private var _generation: UInt64 = 0
    private var _comparesUntil: UInt64 = 0
    private var _framesReceived = 0
    private var _unchangedFrames = 0
    private let frameLock = NSLock()

    /// Called on an arbitrary thread with every picture.
    var frameHandler: (@Sendable (CMSampleBuffer) -> Void)? {
        get {
            frameLock.lock()
            defer {
                frameLock.unlock()
            }
            return _frameHandler
        }

        set {
            frameLock.lock()
            _frameHandler = newValue
            frameLock.unlock()
        }
    }

    /// Called on an arbitrary thread with the computer's sound while set, which the Mac stops playing meanwhile.
    var soundHandler: (@Sendable (CMSampleBuffer) -> Void)? {
        get {
            frameLock.lock()
            defer {
                frameLock.unlock()
            }
            return _soundHandlers[Self.defaultSoundHandlerID]
        }

        set {
            setSoundHandler(newValue, for: Self.defaultSoundHandlerID)
        }
    }

    /// Registers or removes a sound handler for one remote display session so multiple clients can listen at once
    /// without cutting each other off.
    func setSoundHandler(_ handler: (@Sendable (CMSampleBuffer) -> Void)?, for id: UUID) {
        let hasListeners: Bool
        frameLock.lock()
        if let handler = handler {
            _soundHandlers[id] = handler
        } else {
            _soundHandlers.removeValue(forKey: id)
        }
        hasListeners = !_soundHandlers.isEmpty
        frameLock.unlock()
        soundPreview?.volume = hasListeners ? 0 : 1
    }

    private func clearAllSoundHandlers() {
        frameLock.lock()
        _soundHandlers.removeAll()
        frameLock.unlock()
        soundPreview?.volume = 1
    }

    /// Called once on the main thread if the device goes away or stops while running.
    var onDisconnect: ((Error) -> Void)?

    /// Sets up the capture of a device.
    /// - Parameters:
    ///   - videoDevice: Video capture device of the KVM
    ///   - resolution: Picture size to ask the device for, or nil to choose one
    ///   - audioDevice: Audio input to play, if any
    init(videoDevice: AVCaptureDevice, resolution: Resolution?, audioDevice: AVCaptureDevice?) throws {
        guard let (format, frameDuration) = Self.bestFormat(of: videoDevice, resolution: resolution) else {
            throw UTMKVMCaptureError.noVideoFormat(videoDevice.localizedName)
        }
        self.videoDevice = videoDevice
        self.activeFormat = format
        self.activeFrameDuration = frameDuration
        self.resolution = Self.resolution(of: format)
        super.init()
        session.beginConfiguration()
        defer {
            session.commitConfiguration()
        }
        let videoInput = try AVCaptureDeviceInput(device: videoDevice)
        guard session.canAddInput(videoInput) else {
            throw UTMKVMCaptureError.deviceUnavailable(videoDevice.localizedName)
        }
        session.addInput(videoInput)
        try applyActiveFormat()
        videoOutput.alwaysDiscardsLateVideoFrames = true
        // a compressed format is decoded by the output
        let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        let pixelFormat = Self.uncompressedPixelFormats.contains(subtype) ? subtype : kCVPixelFormatType_422YpCbCr8
        if videoOutput.availableVideoPixelFormatTypes.contains(pixelFormat) {
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
        } else {
            videoOutput.videoSettings = nil
        }
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        guard session.canAddOutput(videoOutput) else {
            throw UTMKVMCaptureError.deviceUnavailable(videoDevice.localizedName)
        }
        session.addOutput(videoOutput)
        if let audioDevice = audioDevice {
            addSound(from: audioDevice)
        }
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Plays the sound of the device, if the input can be opened.
    private func addSound(from audioDevice: AVCaptureDevice) {
        do {
            let audioInput = try AVCaptureDeviceInput(device: audioDevice)
            let audioOutput = AVCaptureAudioPreviewOutput()
            audioOutput.volume = 1
            guard session.canAddInput(audioInput), session.canAddOutput(audioOutput) else {
                logger.debug("Cannot play the sound of KVM audio input \(audioDevice.localizedName)")
                return
            }
            session.addInput(audioInput)
            session.addOutput(audioOutput)
            soundPreview = audioOutput
            // also handed out for a remote display, in the device's own format
            soundOutput.setSampleBufferDelegate(self, queue: soundQueue)
            if session.canAddOutput(soundOutput) {
                session.addOutput(soundOutput)
                if let stream = CMAudioFormatDescriptionGetStreamBasicDescription(audioDevice.activeFormat.formatDescription)?.pointee,
                   stream.mSampleRate > 0, stream.mChannelsPerFrame > 0 {
                    soundFormat = (stream.mSampleRate, Int(stream.mChannelsPerFrame))
                }
            }
        } catch {
            logger.debug("Cannot open KVM audio input \(audioDevice.localizedName): \(error.localizedDescription)")
        }
    }

    private func applyActiveFormat() throws {
        try videoDevice.lockForConfiguration()
        videoDevice.activeFormat = activeFormat
        videoDevice.activeVideoMinFrameDuration = activeFrameDuration
        videoDevice.unlockForConfiguration()
    }

    /// Starts the capture, which takes a moment.
    @MainActor func start() async throws {
        let session = session
        observers.append(NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: videoDevice, queue: .main) { [weak self] _ in
            guard let self = self else {
                return
            }
            self.disconnect(with: UTMKVMCaptureError.deviceDisconnected(self.videoDevice.localizedName))
        })
        observers.append(NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] notification in
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.disconnect(with: error ?? UTMKVMCaptureError.deviceUnavailable(self?.videoDevice.localizedName ?? ""))
        })
        await Task.detached(priority: .userInitiated) {
            session.startRunning()
        }.value
        guard session.isRunning else {
            throw UTMKVMCaptureError.deviceUnavailable(videoDevice.localizedName)
        }
        // the session may choose another format when it starts
        if videoDevice.activeFormat != activeFormat {
            try? applyActiveFormat()
        }
    }

    /// Stops the capture.
    @MainActor func stop() {
        onDisconnect = nil
        frameHandler = nil
        videoOutput.setSampleBufferDelegate(nil, queue: nil)
        clearAllSoundHandlers()
        soundOutput.setSampleBufferDelegate(nil, queue: nil)
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        let session = session
        Task.detached(priority: .userInitiated) {
            session.stopRunning()
        }
    }

    private func disconnect(with error: Error) {
        guard let onDisconnect = onDisconnect else {
            return
        }
        self.onDisconnect = nil
        onDisconnect(error)
    }

    /// The last picture and a number that changes whenever the picture does, for a remote display.
    func latestPicture() -> (buffer: CVPixelBuffer, generation: UInt64)? {
        frameLock.lock()
        defer {
            frameLock.unlock()
        }
        _comparesUntil = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + Self.comparisonTime
        guard let imageBuffer = _lastImageBuffer else {
            return nil
        }
        return (imageBuffer, _generation)
    }

    /// What the capture has received, for diagnosing a remote display.
    func diagnostics() -> [String: Any] {
        frameLock.lock()
        defer {
            frameLock.unlock()
        }
        return ["resolution": [resolution.width, resolution.height],
                "framesReceived": _framesReceived,
                "unchangedFrames": _unchangedFrames,
                "generation": _generation]
    }

    /// The last picture, for a screenshot.
    func lastPicture() -> CGImage? {
        frameLock.lock()
        let imageBuffer = _lastImageBuffer
        frameLock.unlock()
        guard let imageBuffer = imageBuffer else {
            return nil
        }
        let image = CIImage(cvImageBuffer: imageBuffer)
        return CIContext(options: [.cacheIntermediates: false]).createCGImage(image, from: image.extent)
    }
}

extension UTMKVMCapture: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === soundOutput {
            frameLock.lock()
            let handlers = Array(_soundHandlers.values)
            frameLock.unlock()
            for handler in handlers {
                handler(sampleBuffer)
            }
            return
        }
        let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        frameLock.lock()
        let previous = _lastImageBuffer
        let isComparing = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < _comparesUntil
        frameLock.unlock()
        // only this queue replaces the last buffer, so it can be compared without the lock
        var isUnchanged = false
        if isComparing, let imageBuffer = imageBuffer, let previous = previous {
            isUnchanged = Self.isSamePicture(imageBuffer, previous)
        }
        frameLock.lock()
        _lastImageBuffer = imageBuffer
        _framesReceived += 1
        if isUnchanged {
            _unchangedFrames += 1
        } else {
            _generation &+= 1
        }
        let frameHandler = _frameHandler
        frameLock.unlock()
        frameHandler?(sampleBuffer)
    }

    /// Whether two frames hold the same pixels, leaving out the padding at the end of their rows.
    static func isSamePicture(_ picture: CVPixelBuffer, _ other: CVPixelBuffer) -> Bool {
        let format = CVPixelBufferGetPixelFormatType(picture)
        guard format == CVPixelBufferGetPixelFormatType(other),
              CVPixelBufferGetWidth(picture) == CVPixelBufferGetWidth(other),
              CVPixelBufferGetHeight(picture) == CVPixelBufferGetHeight(other),
              CVPixelBufferGetPlaneCount(picture) == CVPixelBufferGetPlaneCount(other) else {
            return false
        }
        guard CVPixelBufferLockBaseAddress(picture, .readOnly) == kCVReturnSuccess else {
            return false
        }
        defer {
            CVPixelBufferUnlockBaseAddress(picture, .readOnly)
        }
        guard CVPixelBufferLockBaseAddress(other, .readOnly) == kCVReturnSuccess else {
            return false
        }
        defer {
            CVPixelBufferUnlockBaseAddress(other, .readOnly)
        }
        let isPlanar = CVPixelBufferIsPlanar(picture)
        for plane in 0..<max(CVPixelBufferGetPlaneCount(picture), 1) {
            let bytes = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(picture, plane) : CVPixelBufferGetBaseAddress(picture)
            let otherBytes = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(other, plane) : CVPixelBufferGetBaseAddress(other)
            let bytesPerRow = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(picture, plane) : CVPixelBufferGetBytesPerRow(picture)
            let otherBytesPerRow = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(other, plane) : CVPixelBufferGetBytesPerRow(other)
            let width = isPlanar ? CVPixelBufferGetWidthOfPlane(picture, plane) : CVPixelBufferGetWidth(picture)
            let height = isPlanar ? CVPixelBufferGetHeightOfPlane(picture, plane) : CVPixelBufferGetHeight(picture)
            guard let bytes = bytes, let otherBytes = otherBytes else {
                return false
            }
            let rowLength = min(Self.rowLength(of: format, plane: plane, width: width) ?? bytesPerRow, bytesPerRow, otherBytesPerRow)
            for row in 0..<height {
                if memcmp(bytes + row * bytesPerRow, otherBytes + row * otherBytesPerRow, rowLength) != 0 {
                    return false
                }
            }
        }
        return true
    }

    /// Bytes of the pixels in a row of a plane, or nil for a format this does not know.
    private static func rowLength(of format: OSType, plane: Int, width: Int) -> Int? {
        switch format {
        case kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs:
            return width * 2
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return plane == 0 ? width : width * 2
        case kCVPixelFormatType_32BGRA:
            return width * 4
        default:
            return nil
        }
    }
}

// MARK: - Finding devices

extension UTMKVMCapture {
    private static var videoDeviceTypes: [AVCaptureDevice.DeviceType] {
        if #available(macOS 14, *) {
            return [.external]
        } else {
            return [.externalUnknown]
        }
    }

    private static var audioDeviceTypes: [AVCaptureDevice.DeviceType] {
        if #available(macOS 14, *) {
            return [.microphone]
        } else {
            return [.builtInMicrophone, .externalUnknown]
        }
    }

    /// Video capture devices plugged into the host.
    static func availableVideoDevices() -> [DeviceInfo] {
        AVCaptureDevice.DiscoverySession(deviceTypes: videoDeviceTypes, mediaType: .video, position: .unspecified).devices.map { device in
            DeviceInfo(id: device.uniqueID, name: device.localizedName)
        }
    }

    /// The video capture device with an identifier, if it is plugged in.
    static func videoDevice(withID id: String) -> AVCaptureDevice? {
        guard let device = AVCaptureDevice(uniqueID: id), device.hasMediaType(.video) else {
            return nil
        }
        return device
    }

    /// The audio input that comes with a video capture device, which has its name.
    static func audioDevice(of videoDevice: AVCaptureDevice) -> AVCaptureDevice? {
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: audioDeviceTypes, mediaType: .audio, position: .unspecified).devices
        return devices.first { $0.localizedName == videoDevice.localizedName }
    }

    /// Picture sizes of a device, largest first.
    static func resolutions(of device: AVCaptureDevice) -> [Resolution] {
        let resolutions = Set(device.formats.filter({ $0.mediaType == .video }).map(resolution(of:)))
        return resolutions.sorted { ($0.width * $0.height, $0.width) > ($1.width * $1.height, $1.width) }
    }

    private static func resolution(of format: AVCaptureDevice.Format) -> Resolution {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return Resolution(width: Int(dimensions.width), height: Int(dimensions.height))
    }

    /// The format of a resolution with the highest frame rate, uncompressed if that does not lower the frame rate.
    ///
    /// Without a resolution, or if the device does not have it, the preferred resolution is chosen if the device has
    /// it, or else the largest that is not larger than that, or else the smallest.
    /// - Returns: The format and its shortest frame duration
    static func bestFormat(of device: AVCaptureDevice, resolution: Resolution?) -> (AVCaptureDevice.Format, CMTime)? {
        let formats = device.formats.filter { $0.mediaType == .video && !$0.videoSupportedFrameRateRanges.isEmpty }
        let resolutions = Set(formats.map(Self.resolution(of:)))
        let chosen: Resolution
        if let resolution = resolution, resolutions.contains(resolution) {
            chosen = resolution
        } else if resolutions.contains(preferredResolution) {
            chosen = preferredResolution
        } else {
            let area = { (resolution: Resolution) in resolution.width * resolution.height }
            let smaller = resolutions.filter { $0.width <= preferredResolution.width && $0.height <= preferredResolution.height }
            if let largest = smaller.max(by: { area($0) < area($1) }) {
                chosen = largest
            } else if let smallest = resolutions.min(by: { area($0) < area($1) }) {
                chosen = smallest
            } else {
                return nil
            }
        }
        // frame rates such as 59.94 and 60 count as the same
        let frameRate = { (format: AVCaptureDevice.Format) -> Int in
            Int(((format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0) * 10).rounded())
        }
        let isCompressed = { (format: AVCaptureDevice.Format) -> Bool in
            !uncompressedPixelFormats.contains(CMFormatDescriptionGetMediaSubType(format.formatDescription))
        }
        let best = formats.filter { Self.resolution(of: $0) == chosen }.max { a, b in
            if frameRate(a) != frameRate(b) {
                return frameRate(a) < frameRate(b)
            }
            return isCompressed(a) && !isCompressed(b)
        }
        guard let best = best, let range = best.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) else {
            return nil
        }
        return (best, range.minFrameDuration)
    }
}

// MARK: - Errors

enum UTMKVMCaptureError: Error {
    case noVideoFormat(String)
    case deviceUnavailable(String)
    case deviceDisconnected(String)
}

extension UTMKVMCaptureError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .noVideoFormat(let name):
            return String.localizedStringWithFormat(NSLocalizedString("The video capture device %@ has no picture format that can be used.", comment: "UTMKVMCapture"), name)
        case .deviceUnavailable(let name):
            return String.localizedStringWithFormat(NSLocalizedString("The video capture device %@ cannot be started. It may be in use by another app.", comment: "UTMKVMCapture"), name)
        case .deviceDisconnected(let name):
            return String.localizedStringWithFormat(NSLocalizedString("The video capture device %@ was disconnected.", comment: "UTMKVMCapture"), name)
        }
    }
}
