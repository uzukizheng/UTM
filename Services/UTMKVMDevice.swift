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

/// Keyboard and pointer of a target computer, which a USB KVM plays through its serial port.
///
/// Methods may be called from any thread. Reports are written in the order they are asked for, except that a pointer
/// move which is still waiting to be written takes the position of a later move instead of queueing behind it.
final class UTMKVMDevice {
    /// A pointer position waiting to be written, which later moves update in place.
    private final class PendingMove {
        var x: UInt16
        var y: UInt16

        init(x: UInt16, y: UInt16) {
            self.x = x
            self.y = y
        }
    }

    private let port: UTMKVMSerialPort

    /// The following are only accessed on `queue`
    private var parser = UTMKVMPacketParser()
    private var keyboard = UTMKVMKeyboardReport()
    private var pointer = UTMKVMPointerReport()
    private var infoRequests: [UUID: CheckedContinuation<UTMKVMDeviceInfo?, Never>] = [:]
    private var isClosed = false
    private var onDisconnect: (@Sendable (Error) -> Void)?

    /// Guarded by `pendingMoveLock`
    private var pendingMove: PendingMove?
    private let pendingMoveLock = NSLock()

    /// Path of the serial port.
    var path: String {
        port.path
    }

    private var queue: DispatchQueue {
        port.queue
    }

    /// Opens the serial port of a KVM.
    /// - Parameters:
    ///   - path: Path of the serial port
    ///   - baudRate: Speed of the serial port
    ///   - onDisconnect: Called once, on an arbitrary thread, if the serial port goes away before `close()`
    convenience init(path: String, baudRate: Int, onDisconnect: @escaping @Sendable (Error) -> Void) throws {
        self.init(port: try UTMKVMSerialPort(path: path, baudRate: baudRate), onDisconnect: onDisconnect)
    }

    /// Uses the serial port of a KVM.
    /// - Parameters:
    ///   - port: The serial port, which this closes when done
    ///   - onDisconnect: Called once, on an arbitrary thread, if the serial port goes away before `close()`
    init(port: UTMKVMSerialPort, onDisconnect: @escaping @Sendable (Error) -> Void) {
        self.port = port
        self.onDisconnect = onDisconnect
        port.startReading { [weak self] bytes in
            self?.didRead(bytes)
        } onClose: { [weak self] error in
            self?.didClose(with: error)
        }
    }

    deinit {
        // the port stops reading when it is released
        for request in infoRequests.values {
            request.resume(returning: nil)
        }
    }

    // MARK: - Keyboard

    /// Presses or releases a key by its USB usage.
    func setKey(_ usage: UInt8, isPressed: Bool) {
        enqueue { [self] in
            let isChanged = isPressed ? keyboard.press(usage) : keyboard.release(usage)
            if isChanged {
                send(.keyboard(keyboard))
            }
        }
    }

    /// Presses keys in order and then releases them in reverse, such as for a keyboard shortcut.
    func pressAndRelease(_ usages: [UInt8]) {
        enqueue { [self] in
            for usage in usages where keyboard.press(usage) {
                send(.keyboard(keyboard))
            }
            for usage in usages.reversed() where keyboard.release(usage) {
                send(.keyboard(keyboard))
            }
        }
    }

    /// Releases every key that is not a modifier.
    func releaseKeys() {
        enqueue { [self] in
            if keyboard.releaseKeys() {
                send(.keyboard(keyboard))
            }
        }
    }

    // MARK: - Pointer

    /// Moves the pointer.
    /// - Parameters:
    ///   - x: Fraction of the width of the target's screen, from the left
    ///   - y: Fraction of the height of the target's screen, from the top
    func movePointer(x: Double, y: Double) {
        let x = UTMKVMPointerReport.coordinate(x)
        let y = UTMKVMPointerReport.coordinate(y)
        pendingMoveLock.lock()
        if let pendingMove = pendingMove {
            pendingMove.x = x
            pendingMove.y = y
            pendingMoveLock.unlock()
            return
        }
        let move = PendingMove(x: x, y: y)
        pendingMove = move
        pendingMoveLock.unlock()
        queue.async { [self] in
            pendingMoveLock.lock()
            if pendingMove === move {
                pendingMove = nil
            }
            let (x, y) = (move.x, move.y)
            pendingMoveLock.unlock()
            guard pointer.x != x || pointer.y != y else {
                return
            }
            pointer.x = x
            pointer.y = y
            pointer.wheel = 0
            send(.pointer(pointer))
        }
    }

    /// Presses or releases a mouse button by its number, as `NSEvent.buttonNumber` counts them.
    func setButton(_ buttonNumber: Int, isPressed: Bool) {
        guard let bit = UTMKVMPointerReport.buttonBit(for: buttonNumber) else {
            return
        }
        enqueue { [self] in
            let buttons = isPressed ? pointer.buttons | bit : pointer.buttons & ~bit
            guard buttons != pointer.buttons else {
                return
            }
            pointer.buttons = buttons
            pointer.wheel = 0
            send(.pointer(pointer))
        }
    }

    /// Turns the wheel.
    /// - Parameter steps: Steps to turn, positive away from the user
    func scroll(by steps: Int) {
        guard steps != 0 else {
            return
        }
        enqueue { [self] in
            var remaining = steps
            while remaining != 0 {
                let step = max(min(remaining, Int(Int8.max)), -Int(Int8.max))
                pointer.wheel = Int8(step)
                send(.pointer(pointer))
                remaining -= step
            }
            pointer.wheel = 0
        }
    }

    // MARK: - State

    /// Releases every key and button, such as when the window loses focus.
    func releaseAll() {
        enqueue { [self] in
            sendReleaseAll()
        }
    }

    /// Releases every key and button and waits for the reports to be written, such as before UTM quits.
    ///
    /// This must not be called on the device's queue.
    func releaseAllAndWait() {
        dispatchPrecondition(condition: .notOnQueue(queue))
        pendingMoveLock.lock()
        pendingMove = nil
        pendingMoveLock.unlock()
        queue.sync { [self] in
            sendReleaseAll()
            if !isClosed {
                port.drain()
            }
        }
    }

    /// Asks the device for its state.
    /// - Parameter timeout: Seconds to wait for the answer
    /// - Returns: The state, or nil if the device did not answer in time
    func info(timeout: TimeInterval) async -> UTMKVMDeviceInfo? {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            enqueue { [self] in
                guard !isClosed else {
                    continuation.resume(returning: nil)
                    return
                }
                infoRequests[id] = continuation
                send(.getInfo)
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.infoRequests.removeValue(forKey: id)?.resume(returning: nil)
                }
            }
        }
    }

    /// Releases every key and button on the target and closes the serial port.
    ///
    /// This waits for the reports to be written. It must not be called on the device's queue.
    func close() {
        dispatchPrecondition(condition: .notOnQueue(queue))
        pendingMoveLock.lock()
        pendingMove = nil
        pendingMoveLock.unlock()
        queue.sync { [self] in
            guard !isClosed else {
                return
            }
            onDisconnect = nil
            sendReleaseAll()
            if !isClosed {
                port.drain()
            }
            didClose(with: nil)
        }
    }

    // MARK: - Private

    /// Queues work after any pending move, which later moves will then queue behind.
    private func enqueue(_ work: @escaping () -> Void) {
        pendingMoveLock.lock()
        pendingMove = nil
        pendingMoveLock.unlock()
        queue.async(execute: work)
    }

    private func sendReleaseAll() {
        if keyboard.releaseAll() {
            send(.keyboard(keyboard))
        }
        if pointer.buttons != 0 || pointer.wheel != 0 {
            pointer.buttons = 0
            pointer.wheel = 0
            send(.pointer(pointer))
        }
    }

    private func send(_ packet: UTMKVMPacket) {
        guard !isClosed else {
            return
        }
        do {
            try port.write(packet.bytes)
        } catch {
            didClose(with: error)
        }
    }

    private func didRead(_ bytes: [UInt8]) {
        for packet in parser.append(bytes) {
            if packet.isReply(to: .getInfo) {
                let info = UTMKVMDeviceInfo(payload: packet.payload)
                let requests = infoRequests.values
                infoRequests.removeAll()
                for request in requests {
                    request.resume(returning: info)
                }
            } else if packet.command & 0xc0 == 0xc0, let status = packet.payload.first {
                logger.debug("KVM device failed command \(String(format: "0x%02x", packet.command & 0x3f)) with status \(String(format: "0x%02x", status))")
            }
        }
    }

    private func didClose(with error: Error?) {
        guard !isClosed else {
            return
        }
        isClosed = true
        port.close()
        let requests = infoRequests.values
        infoRequests.removeAll()
        for request in requests {
            request.resume(returning: nil)
        }
        if let error = error, let onDisconnect = onDisconnect {
            self.onDisconnect = nil
            onDisconnect(error)
        }
    }
}
