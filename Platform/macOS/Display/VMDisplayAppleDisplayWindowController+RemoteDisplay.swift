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

import AppKit
import CoreVideo
import IOSurface
import QuartzCore
import Virtualization

/// What the display window keeps for remote display clients.
final class VMAppleRemoteDisplayState {
    /// Pointer buttons held by remote clients (bit 0 left, bit 1 right, bit 2 middle).
    var buttons = 0
    /// Where remote clients last put the pointer, from 0 to 1 from the top left.
    var pointer = CGPoint(x: 0.5, y: 0.5)
    /// Pixel buffer wrapping the surface last captured, reused while the surface stays the same.
    var surfaceBuffer: (surface: IOSurfaceRef, buffer: CVPixelBuffer)?
    /// The seed each surface that could hold the picture had when last looked at: the one drawn into changes.
    var surfaceSeeds: [IOSurfaceID: UInt32] = [:]
    /// The surface the picture was last taken from.
    var pictureSurfaceID: IOSurfaceID?
    var redrawPool: CVPixelBufferPool?
    /// The picture last redrawn and the buffer it went into: an identical redraw reuses them.
    var lastRedrawn: (picture: NSBitmapImageRep, buffer: CVPixelBuffer)?
    /// Changes only when a redraw gives a different picture.
    var redrawGeneration: UInt64 = 0
}

extension VMDisplayAppleDisplayWindowController: UTMAppleRemoteDisplayProvider {
    func remoteDisplayFrame(source: UTMAppleRemoteDisplaySource) -> UTMAppleRemoteDisplayFrame? {
        guard let view = appleView, view.virtualMachine != nil, !view.isHidden else {
            return nil
        }
        if source != .redraw, let frame = surfaceFrame(of: view) {
            return frame
        }
        if source == .surface {
            return nil
        }
        return redrawFrame(of: view)
    }

    func remoteDisplayDiagnostics() -> [String: Any] {
        var info: [String: Any] = ["appIsHidden": NSApp.isHidden]
        guard let view = appleView else {
            info["view"] = "none"
            return info
        }
        info["view"] = ["class": String(describing: type(of: view)),
                        "bounds": [Int(view.bounds.width), Int(view.bounds.height)],
                        "isHidden": view.isHidden,
                        "hasLayer": view.layer != nil,
                        "hasVirtualMachine": view.virtualMachine != nil]
        if let window = window {
            info["window"] = ["isVisible": window.isVisible,
                              "isMiniaturized": window.isMiniaturized,
                              "isOccluded": !window.occlusionState.contains(.visible),
                              "isOnActiveSpace": window.isOnActiveSpace,
                              "backingScaleFactor": window.backingScaleFactor]
        }
        var layers: [[String: Any]] = []
        forEachLayer(in: view.layer) { layer, depth in
            var entry: [String: Any] = ["depth": depth,
                                        "class": String(describing: type(of: layer)),
                                        "size": [Int(layer.bounds.width), Int(layer.bounds.height)],
                                        "contentsScale": layer.contentsScale]
            if let contents = layer.contents {
                let object = contents as AnyObject
                entry["contents"] = String(describing: type(of: object))
                if let surface = Self.surface(of: object) {
                    entry["surface"] = ["id": IOSurfaceGetID(surface),
                                        "seed": IOSurfaceGetSeed(surface),
                                        "size": [IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface)],
                                        "format": Self.fourCC(IOSurfaceGetPixelFormat(surface))]
                }
            }
            layers.append(entry)
        }
        info["layers"] = layers
        if let id = remoteDisplay.pictureSurfaceID {
            info["pictureSurface"] = id
        }
        return info
    }

    func sendRemotePointer(at point: CGPoint, buttons: Int) -> Bool {
        guard let view = appleView, view.virtualMachine != nil, let window = window else {
            return false
        }
        let point = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
        let bounds = view.bounds
        let fromTop = point.y * max(bounds.height - 1, 0)
        let local = CGPoint(x: point.x * max(bounds.width - 1, 0), y: view.isFlipped ? fromTop : max(bounds.height - 1, 0) - fromTop)
        let location = view.convert(local, to: nil)
        let held = remoteDisplay.buttons
        func event(_ type: NSEvent.EventType, pressure: Float) -> NSEvent? {
            NSEvent.mouseEvent(with: type,
                               location: location,
                               modifierFlags: scriptedModifiers,
                               timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber,
                               context: nil,
                               eventNumber: 0,
                               clickCount: 1,
                               pressure: pressure)
        }
        // move with the buttons held so far, then press and release the ones that changed
        if held & 1 != 0, let moved = event(.leftMouseDragged, pressure: 1) {
            view.mouseDragged(with: moved)
        } else if held & 2 != 0, let moved = event(.rightMouseDragged, pressure: 1) {
            view.rightMouseDragged(with: moved)
        } else if held & 4 != 0, let moved = event(.otherMouseDragged, pressure: 1) {
            view.otherMouseDragged(with: moved)
        } else if held == 0, let moved = event(.mouseMoved, pressure: 0) {
            view.mouseMoved(with: moved)
        }
        let changes: [(bit: Int, down: NSEvent.EventType, up: NSEvent.EventType)] = [
            (1, .leftMouseDown, .leftMouseUp),
            (2, .rightMouseDown, .rightMouseUp),
            (4, .otherMouseDown, .otherMouseUp),
        ]
        for change in changes where (held ^ buttons) & change.bit != 0 {
            let isDown = buttons & change.bit != 0
            guard let event = event(isDown ? change.down : change.up, pressure: isDown ? 1 : 0) else {
                continue
            }
            switch event.type {
            case .leftMouseDown: view.mouseDown(with: event)
            case .leftMouseUp: view.mouseUp(with: event)
            case .rightMouseDown: view.rightMouseDown(with: event)
            case .rightMouseUp: view.rightMouseUp(with: event)
            case .otherMouseDown: view.otherMouseDown(with: event)
            default: view.otherMouseUp(with: event)
            }
        }
        remoteDisplay.buttons = buttons & 7
        remoteDisplay.pointer = point
        return true
    }

    func sendRemoteScroll(deltaX: Double, deltaY: Double, isLines: Bool) -> Bool {
        guard let view = appleView, view.virtualMachine != nil else {
            return false
        }
        guard let scroll = CGEvent(scrollWheelEvent2Source: nil,
                                   units: isLines ? .line : .pixel,
                                   wheelCount: 2,
                                   wheel1: Int32(clamping: Int(deltaY.rounded())),
                                   wheel2: Int32(clamping: Int(deltaX.rounded())),
                                   wheel3: 0),
              let event = NSEvent(cgEvent: scroll) else {
            return false
        }
        view.scrollWheel(with: event)
        return true
    }

    // MARK: - Frame sources

    /// The surface that Virtualization's view shows.
    private func surfaceFrame(of view: NSView) -> UTMAppleRemoteDisplayFrame? {
        guard let surface = pictureSurface(of: view) else {
            return nil
        }
        remoteDisplay.lastRedrawn = nil
        let buffer: CVPixelBuffer
        if let cached = remoteDisplay.surfaceBuffer, cached.surface === surface {
            buffer = cached.buffer
        } else {
            var created: Unmanaged<CVPixelBuffer>?
            guard CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, nil, &created) == kCVReturnSuccess,
                  let wrapped = created?.takeRetainedValue() else {
                return nil
            }
            remoteDisplay.surfaceBuffer = (surface, wrapped)
            buffer = wrapped
        }
        let generation = UInt64(IOSurfaceGetID(surface)) << 32 | UInt64(IOSurfaceGetSeed(surface))
        return UTMAppleRemoteDisplayFrame(pixelBuffer: buffer, source: .surface, generation: generation)
    }

    /// The surface of the picture among those the view's layers show. Virtualization can leave one it no longer draws
    /// into, as when the virtual machine has started over: under the picture, or larger than it, and never changing.
    /// The picture is the one that changes, or else the one on top; one much smaller, such as a pointer's, is not.
    private func pictureSurface(of view: NSView) -> IOSurfaceRef? {
        var surfaces: [(surface: IOSurfaceRef, id: IOSurfaceID, seed: UInt32, area: Int)] = []
        forEachShownLayer(in: view.layer) { layer in
            guard !layer.bounds.isEmpty, let contents = layer.contents, let surface = Self.surface(of: contents as AnyObject) else {
                return
            }
            surfaces.append((surface, IOSurfaceGetID(surface), IOSurfaceGetSeed(surface), IOSurfaceGetWidth(surface) * IOSurfaceGetHeight(surface)))
        }
        let largest = surfaces.map(\.area).max() ?? 0
        let pictures = surfaces.filter { $0.area > 0 && $0.area * 16 >= largest }
        var seeds = remoteDisplay.surfaceSeeds
        let picture = pictures.last(where: { seeds[$0.id] != nil && seeds[$0.id] != $0.seed })
            ?? pictures.last(where: { $0.id == remoteDisplay.pictureSurfaceID })
            ?? pictures.last
        // kept across looks: a picture drawn into two surfaces in turn shows only one of them each time
        if seeds.count > 32 {
            seeds.removeAll()
        }
        for candidate in pictures {
            seeds[candidate.id] = candidate.seed
        }
        remoteDisplay.surfaceSeeds = seeds
        remoteDisplay.pictureSurfaceID = picture?.id
        return picture?.surface
    }

    /// The view drawn into a buffer, as `cachedDisplayImage()` does for screenshots.
    private func redrawFrame(of view: NSView) -> UTMAppleRemoteDisplayFrame? {
        let bounds = view.bounds
        guard bounds.width >= 1, bounds.height >= 1, let representation = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            return nil
        }
        view.cacheDisplay(in: bounds, to: representation)
        // an unchanged picture keeps its generation, so a still display (a sleeping one is all black) is not sent every frame
        if let last = remoteDisplay.lastRedrawn, Self.isSamePicture(representation, as: last.picture) {
            return UTMAppleRemoteDisplayFrame(pixelBuffer: last.buffer, source: .redraw, generation: remoteDisplay.redrawGeneration)
        }
        guard let image = representation.cgImage else {
            return nil
        }
        let width = image.width, height = image.height
        if let pool = remoteDisplay.redrawPool,
           let attributes = CVPixelBufferPoolGetPixelBufferAttributes(pool) as? [CFString: Any],
           attributes[kCVPixelBufferWidthKey] as? Int != width || attributes[kCVPixelBufferHeightKey] as? Int != height {
            remoteDisplay.redrawPool = nil
        }
        if remoteDisplay.redrawPool == nil {
            let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                               kCVPixelBufferWidthKey: width,
                                               kCVPixelBufferHeightKey: height,
                                               kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
            remoteDisplay.redrawPool = pool
        }
        var created: CVPixelBuffer?
        guard let pool = remoteDisplay.redrawPool,
              CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &created) == kCVReturnSuccess,
              let buffer = created else {
            return nil
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer {
            CVPixelBufferUnlockBaseAddress(buffer, [])
        }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        remoteDisplay.redrawGeneration += 1
        remoteDisplay.lastRedrawn = (representation, buffer)
        return UTMAppleRemoteDisplayFrame(pixelBuffer: buffer, source: .redraw, generation: remoteDisplay.redrawGeneration)
    }

    // MARK: - Helpers

    /// The layers that can be seen, from the bottom up as they are drawn: a hidden or transparent layer hides its
    /// sublayers too.
    private func forEachShownLayer(in root: CALayer?, _ body: (CALayer) -> Void) {
        var stack: [CALayer] = root.map { [$0] } ?? []
        var visited = 0
        while let layer = stack.popLast(), visited < 256 {
            visited += 1
            guard !layer.isHidden, layer.opacity > 0 else {
                continue
            }
            body(layer)
            // the first sublayer is drawn first, under the others
            stack.append(contentsOf: (layer.sublayers ?? []).reversed())
        }
    }

    private func forEachLayer(in root: CALayer?, _ body: (CALayer, Int) -> Void) {
        var queue: [(CALayer, Int)] = root.map { [($0, 0)] } ?? []
        var index = 0
        while index < queue.count && index < 256 {
            let (layer, depth) = queue[index]
            index += 1
            body(layer, depth)
            queue.append(contentsOf: (layer.sublayers ?? []).map { ($0, depth + 1) })
        }
    }

    /// Whether two redraws hold the same pixels.
    private static func isSamePicture(_ picture: NSBitmapImageRep, as other: NSBitmapImageRep) -> Bool {
        guard picture.pixelsWide == other.pixelsWide,
              picture.pixelsHigh == other.pixelsHigh,
              picture.bytesPerRow == other.bytesPerRow,
              picture.bitsPerPixel == other.bitsPerPixel,
              picture.bitmapFormat == other.bitmapFormat,
              !picture.isPlanar, !other.isPlanar,
              let bytes = picture.bitmapData, let otherBytes = other.bitmapData else {
            return false
        }
        // rows can end in padding that drawing never touches: compare only the pixels
        let rowLength = (picture.pixelsWide * picture.bitsPerPixel + 7) / 8
        for row in 0..<picture.pixelsHigh {
            let offset = row * picture.bytesPerRow
            if memcmp(bytes + offset, otherBytes + offset, rowLength) != 0 {
                return false
            }
        }
        return true
    }

    private static func surface(of object: AnyObject) -> IOSurfaceRef? {
        guard CFGetTypeID(object) == IOSurfaceGetTypeID() else {
            return nil
        }
        return unsafeBitCast(object, to: IOSurfaceRef.self)
    }

    private static func fourCC(_ code: OSType) -> String {
        String([24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((code >> $0) & 0xFF))) })
    }
}
