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

import Foundation
import IOKit
import IOKit.serial

/// A serial port of the host, opened as a raw 8N1 line without flow control.
final class UTMKVMSerialPort {
    /// A serial port the host has, for a user to pick.
    struct Info: Hashable, Identifiable {
        /// Path of the callout device, such as `/dev/cu.usbserial-1420`.
        let path: String
        /// Name of the USB device it belongs to, if any.
        let deviceName: String?

        var id: String {
            path
        }

        var name: String {
            let portName = (path as NSString).lastPathComponent.replacingOccurrences(of: "cu.", with: "", options: .anchored)
            if let deviceName = deviceName {
                return "\(deviceName) (\(portName))"
            } else {
                return portName
            }
        }
    }

    /// `TIOCEXCL` from `<sys/ttycom.h>`, which Swift does not import
    private static let ioctlExclusive: UInt = 0x2000740d

    /// `TIOCOUTQ` from `<sys/ttycom.h>`, which Swift does not import
    private static let ioctlOutputQueueCount: UInt = 0x40047473

    /// Gives up on a write the device does not take within this many milliseconds.
    private static let writeTimeout: Int32 = 1000

    let path: String
    /// Reads happen on this queue, and `write(_:)` and `close()` must be called on it.
    let queue = DispatchQueue(label: "UTM KVM serial port", qos: .userInteractive)
    private let fileDescriptor: Int32
    private var readSource: DispatchSourceRead?

    /// Opens a serial port.
    /// - Parameters:
    ///   - path: Path of the callout device
    ///   - baudRate: Speed of the line
    convenience init(path: String, baudRate: Int) throws {
        let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            throw UTMKVMSerialPortError.openFailed(path, errno)
        }
        // nobody else may write packets in between ours
        guard ioctl(fd, Self.ioctlExclusive) != -1 else {
            let code = errno
            Darwin.close(fd)
            throw UTMKVMSerialPortError.openFailed(path, code)
        }
        try self.init(fileDescriptor: fd, path: path, baudRate: baudRate)
    }

    /// Sets up a serial port that is already open, which is closed when done, even if this fails.
    /// - Parameters:
    ///   - fileDescriptor: File descriptor of the port
    ///   - path: Path of the port, to name it in errors
    ///   - baudRate: Speed of the line
    init(fileDescriptor fd: Int32, path: String, baudRate: Int) throws {
        self.path = path
        var options = termios()
        guard tcgetattr(fd, &options) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw UTMKVMSerialPortError.configureFailed(path, code)
        }
        cfmakeraw(&options)
        options.c_cflag |= tcflag_t(CLOCAL | CREAD)
        options.c_cflag &= ~tcflag_t(CRTSCTS | CSTOPB | PARENB | CSIZE)
        options.c_cflag |= tcflag_t(CS8)
        guard cfsetspeed(&options, speed_t(baudRate)) == 0, tcsetattr(fd, TCSANOW, &options) == 0,
              fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) != -1 else {
            let code = errno
            Darwin.close(fd)
            throw UTMKVMSerialPortError.configureFailed(path, code)
        }
        tcflush(fd, TCIOFLUSH)
        self.fileDescriptor = fd
    }

    deinit {
        if let readSource = readSource {
            readSource.cancel()
        } else {
            Darwin.close(fileDescriptor)
        }
    }

    /// Starts reading. The handlers are called on `queue`.
    /// - Parameters:
    ///   - onData: Called with the bytes read
    ///   - onClose: Called once when the port is gone, such as when the device is unplugged
    func startReading(onData: @escaping ([UInt8]) -> Void, onClose: @escaping (Error) -> Void) {
        guard readSource == nil else {
            return
        }
        let fd = fileDescriptor
        let path = path
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak source] in
            guard let source = source, !source.isCancelled else {
                return
            }
            var buffer = [UInt8](repeating: 0, count: max(Int(source.data), 256))
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                onData(Array(buffer[0..<count]))
            } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                let error = UTMKVMSerialPortError.disconnected(path, count == 0 ? ENXIO : errno)
                source.cancel()
                onClose(error)
            }
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        readSource = source
        source.resume()
    }

    /// Writes every byte, waiting for the line when its buffer is full. Call this on `queue`.
    func write(_ bytes: [UInt8]) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !(readSource?.isCancelled ?? false) else {
            throw UTMKVMSerialPortError.disconnected(path, ENXIO)
        }
        var offset = 0
        while offset < bytes.count {
            let count = bytes[offset...].withUnsafeBytes { buffer in
                Darwin.write(fileDescriptor, buffer.baseAddress, buffer.count)
            }
            if count > 0 {
                offset += count
            } else if count < 0 && errno == EINTR {
                continue
            } else if count < 0 && errno == EAGAIN {
                var pollRequest = pollfd(fd: fileDescriptor, events: Int16(POLLOUT), revents: 0)
                guard poll(&pollRequest, 1, Self.writeTimeout) > 0 else {
                    throw UTMKVMSerialPortError.writeFailed(path, ETIMEDOUT)
                }
            } else {
                throw UTMKVMSerialPortError.writeFailed(path, count < 0 ? errno : EIO)
            }
        }
    }

    /// Waits until the line has taken every byte written, for at most a moment.
    ///
    /// Closing a non-blocking port, or quitting, throws away what the line has not sent yet. Call this on `queue`.
    func drain(timeout: TimeInterval = 0.25) {
        dispatchPrecondition(condition: .onQueue(queue))
        let deadline = Date(timeIntervalSinceNow: timeout)
        var count: Int32 = 0
        while ioctl(fileDescriptor, Self.ioctlOutputQueueCount, &count) == 0, count > 0, Date() < deadline {
            usleep(1000)
        }
    }

    /// Stops reading and closes the port. Call this on `queue`.
    func close() {
        if let readSource = readSource {
            readSource.cancel()
        }
    }
}

// MARK: - Finding serial ports

extension UTMKVMSerialPort {
    /// Serial ports of USB devices on the host.
    ///
    /// Ports that do not belong to a USB device, such as the Bluetooth one, cannot be a KVM's.
    static func availablePorts() -> [Info] {
        guard let matching = IOServiceMatching(kIOSerialBSDServiceValue) else {
            return []
        }
        (matching as NSMutableDictionary)[kIOSerialBSDTypeKey] = kIOSerialBSDAllTypes
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer {
            IOObjectRelease(iterator)
        }
        var ports: [Info] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer {
                IOObjectRelease(service)
            }
            guard let path = IORegistryEntryCreateCFProperty(service, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String else {
                continue
            }
            let searchOptions = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
            guard IORegistryEntrySearchCFProperty(service, kIOServicePlane, "idVendor" as CFString, kCFAllocatorDefault, searchOptions) != nil else {
                continue
            }
            let deviceName = IORegistryEntrySearchCFProperty(service, kIOServicePlane, "USB Product Name" as CFString, kCFAllocatorDefault, searchOptions) as? String
            ports.append(Info(path: path, deviceName: deviceName))
        }
        return ports.sorted { $0.path < $1.path }
    }
}

// MARK: - Errors

enum UTMKVMSerialPortError: Error {
    case openFailed(String, Int32)
    case configureFailed(String, Int32)
    case writeFailed(String, Int32)
    case disconnected(String, Int32)
}

extension UTMKVMSerialPortError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .openFailed(let path, let code):
            if code == EBUSY {
                return String.localizedStringWithFormat(NSLocalizedString("The serial port %@ is in use by another app.", comment: "UTMKVMSerialPort"), path)
            } else {
                return String.localizedStringWithFormat(NSLocalizedString("Cannot open the serial port %@: %@", comment: "UTMKVMSerialPort"), path, String(cString: strerror(code)))
            }
        case .configureFailed(let path, let code):
            return String.localizedStringWithFormat(NSLocalizedString("Cannot set up the serial port %@: %@", comment: "UTMKVMSerialPort"), path, String(cString: strerror(code)))
        case .writeFailed(let path, let code):
            return String.localizedStringWithFormat(NSLocalizedString("Cannot send to the serial port %@: %@", comment: "UTMKVMSerialPort"), path, String(cString: strerror(code)))
        case .disconnected(let path, _):
            return String.localizedStringWithFormat(NSLocalizedString("The serial port %@ was disconnected.", comment: "UTMKVMSerialPort"), path)
        }
    }
}
