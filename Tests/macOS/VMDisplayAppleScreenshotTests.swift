//
// Copyright © 2026 Turing Software, LLC. All rights reserved.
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

import CoreVideo
import IOSurface
import XCTest
@testable import UTM

/// An Apple virtual machine's screenshot is a capture of its display window's content view,
/// taken every minute while it runs and when it pauses. AppleScript can shrink that window
/// until the view has no area (#7650), and the capture then has nothing to draw into.
@MainActor
final class VMDisplayAppleScreenshotTests: XCTestCase {
    private var packageDirectory: URL!
    private var vm: UTMAppleVirtualMachine?

    override func setUpWithError() throws {
        try super.setUpWithError()
        packageDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("VMDisplayAppleScreenshotTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let vm = vm {
            UTMRegistry.shared.remove(entry: vm.registryEntry)
            UTMRegistry.shared.sync()
        }
        vm = nil
        if let packageDirectory = packageDirectory {
            try? FileManager.default.removeItem(at: packageDirectory)
        }
        try super.tearDownWithError()
    }

    func testImageOfEmptyViewIsNil() {
        let view = NSView(frame: .zero)
        XCTAssertNil(view.cachedDisplayImage())
    }

    func testImageOfViewWithNoHeightIsNil() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 0))
        XCTAssertNil(view.cachedDisplayImage())
    }

    /// `set bounds of window … to {0, 0, 0, 0}` sets the window's frame to an empty rectangle.
    func testImageOfWindowShrunkToNothingIsNil() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered,
                              defer: true)
        window.isReleasedWhenClosed = false
        defer {
            window.close()
        }
        window.setFrame(.zero, display: false)
        XCTAssertNil(window.contentView!.cachedDisplayImage())
    }

    func testImageOfViewHasItsSize() throws {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 48))
        let image = try XCTUnwrap(view.cachedDisplayImage())
        XCTAssertEqual(image.size, NSSize(width: 64, height: 48))
    }

    /// When the window is shrunk to nothing, the VM keeps the screenshot it took before, so
    /// its thumbnail and paused view are not cleared.
    func testVirtualMachineKeepsScreenshotWhenWindowIsEmpty() async throws {
        let config = UTMAppleConfiguration()
        config.information.name = "screenshot"
        let package = packageDirectory.appendingPathComponent("screenshot.utm", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let vm = try UTMAppleVirtualMachine(packageUrl: package, configuration: config)
        self.vm = vm
        let window = ViewScreenshotProvider(view: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 48)))
        vm.screenshotDelegate = window
        await vm.takeScreenshot()
        let screenshot = try XCTUnwrap(vm.screenshot, "the window was not captured")
        window.view.frame = .zero
        await vm.takeScreenshot()
        XCTAssertTrue(vm.screenshot?.image === screenshot.image, "the screenshot was replaced by an empty capture")
    }
}

/// Stands in for the display window: captures a view the way `VMDisplayAppleWindowController` does.
private final class ViewScreenshotProvider: UTMScreenshotProvider {
    let view: NSView

    init(view: NSView) {
        self.view = view
    }

    var screenshot: UTMVirtualMachineScreenshot? {
        view.cachedDisplayImage().map { UTMVirtualMachineScreenshot(wrapping: $0) }
    }
}

/// A display can keep the old layer when the guest replaces its display at the same resolution.
@MainActor
final class VMAppleRemoteFrameTests: XCTestCase {
    private final class DisplayView: NSView {
        var redraws = 0
        var color = NSColor.systemGreen

        override func cacheDisplay(in rect: NSRect, to bitmapImageRep: NSBitmapImageRep) {
            redraws += 1
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmapImageRep)
            color.setFill()
            rect.fill()
        }
    }

    private let view = DisplayView(frame: NSRect(x: 0, y: 0, width: 64, height: 48))
    private let controller = VMDisplayAppleDisplayWindowController(window: nil)

    private func addSurface(value: UInt8 = 0, width: Int = 64, height: Int = 48, hdr: Bool = false) throws -> CALayer {
        view.wantsLayer = true
        let properties: [CFString: Any] = [kIOSurfaceWidth: width,
                                           kIOSurfaceHeight: height,
                                           kIOSurfaceBytesPerElement: hdr ? 8 : 4,
                                           kIOSurfacePixelFormat: hdr ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA]
        let surface = try XCTUnwrap(IOSurfaceCreate(properties as CFDictionary))
        IOSurfaceLock(surface, [], nil)
        let base = IOSurfaceGetBaseAddress(surface)
        memset(base, Int32(value), IOSurfaceGetAllocSize(surface))
        if hdr {
            for y in 0..<height {
                let row = base.advanced(by: y * IOSurfaceGetBytesPerRow(surface))
                for x in 0..<width {
                    // Opaque black, with a negative zero component.
                    row.storeBytes(of: UInt64(0x3c00_0000_0000_8000), toByteOffset: x * 8, as: UInt64.self)
                }
            }
        }
        IOSurfaceUnlock(surface, [], nil)
        let layer = CALayer()
        layer.frame = CGRect(x: 0, y: 0, width: width, height: height)
        layer.contents = surface
        view.layer?.addSublayer(layer)
        return layer
    }

    private func capture(_ time: Double, source: UTMAppleRemoteDisplaySource = .automatic) throws -> UTMAppleRemoteDisplayFrame {
        try XCTUnwrap(controller.captureFrame(of: view, source: source, at: time))
    }

    func testNewFrontLayerReplacesIdleSurfaceEvenBeforeItsSeedChanges() throws {
        let old = try addSurface()
        let first = try capture(0)
        _ = try addSurface(value: 255)
        let second = try capture(0.1)
        XCTAssertNotEqual(first.generation, second.generation)
        XCTAssertEqual(second.source, .surface)
        XCTAssertEqual(try capture(0.2).generation, second.generation)
        XCTAssertNotNil(old.superlayer)
    }

    func testFrozenBlackSurfaceRecoversFromViewAndReturnsToLiveSurface() throws {
        let old = try addSurface()
        let first = try capture(0)
        XCTAssertEqual(first.source, .surface)
        let recovered = try capture(1.1)
        XCTAssertEqual(recovered.source, .redraw)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(recovered.pixelBuffer, .readOnly), kCVReturnSuccess)
        let pixel = CVPixelBufferGetBaseAddress(recovered.pixelBuffer)?.loadUnaligned(as: UInt32.self)
        CVPixelBufferUnlockBaseAddress(recovered.pixelBuffer, .readOnly)
        XCTAssertNotEqual(try XCTUnwrap(pixel) & 0x00ff_ffff, 0)
        XCTAssertNotEqual(recovered.generation, first.generation)
        XCTAssertEqual(try capture(1.2, source: .surface).source, .surface)
        XCTAssertEqual(try capture(1.3).generation, recovered.generation)
        view.color = .systemRed
        XCTAssertNotEqual(try capture(1.4).generation, recovered.generation)
        old.removeFromSuperlayer()
        _ = try addSurface(value: 255)
        XCTAssertEqual(try capture(1.5).source, .surface)
    }

    func testStaticPictureDoesNotContinuouslyRedraw() throws {
        _ = try addSurface(value: 255)
        let first = try capture(0)
        for tick in 1...180 {
            let frame = try capture(Double(tick) / 60)
            XCTAssertEqual(frame.generation, first.generation)
            XCTAssertEqual(frame.source, .surface)
        }
        XCTAssertEqual(view.redraws, 0)
    }

    func testSleepingDisplayIsProbedAtMostOncePerSecond() throws {
        _ = try addSurface()
        view.color = .black
        let first = try capture(0)
        for tick in 1...180 {
            XCTAssertEqual(try capture(Double(tick) / 60).generation, first.generation)
        }
        XCTAssertLessThanOrEqual(view.redraws, 3)
        view.color = .systemBlue
        XCTAssertEqual(try capture(4.1).source, .redraw)
        view.color = .black
        XCTAssertEqual(try capture(4.2).source, .surface)
        let count = view.redraws
        XCTAssertEqual(try capture(4.3).source, .surface)
        XCTAssertEqual(view.redraws, count)
    }

    func testClientsShareRecoveryUntilTheSameHDRSurfaceResumes() throws {
        _ = try addSurface(hdr: true)
        let first = try capture(0)
        let surface = try XCTUnwrap(CVPixelBufferGetIOSurface(first.pixelBuffer)?.takeUnretainedValue())
        let phone = try capture(1.1)
        let mac = try capture(1.2)
        XCTAssertEqual(phone.source, .redraw)
        XCTAssertEqual(mac.source, .redraw)
        XCTAssertEqual(phone.generation, mac.generation)
        XCTAssertTrue(phone.pixelBuffer === mac.pixelBuffer)
        XCTAssertTrue(controller.remoteDisplay.isRecoveringSurface)

        IOSurfaceLock(surface, [], nil)
        IOSurfaceGetBaseAddress(surface).storeBytes(of: UInt64(0x3c00_0000_3c00_0000), as: UInt64.self)
        IOSurfaceUnlock(surface, [], nil)
        let resumed = try capture(1.3)
        XCTAssertEqual(resumed.source, .surface)
        XCTAssertNotEqual(resumed.generation, first.generation)
        XCTAssertEqual(try capture(1.4).generation, resumed.generation)
        XCTAssertEqual(try capture(3).source, .surface)
        XCTAssertFalse(controller.remoteDisplay.isRecoveringSurface)
    }

    func testHiddenLayersAndCursorCannotTakeOver() throws {
        _ = try addSurface(value: 255)
        let first = try capture(0)
        let hidden = try addSurface()
        hidden.isHidden = true
        let transparent = try addSurface()
        transparent.opacity = 0
        _ = try addSurface(width: 4, height: 4)
        XCTAssertEqual(try capture(0.1).generation, first.generation)
        XCTAssertEqual(try capture(0.2, source: .redraw).source, .redraw)
        XCTAssertEqual(try capture(0.3).generation, first.generation)
    }

    func testLosingTheSurfaceClearsSelectionAndDoesNotReuseAFrame() throws {
        let old = try addSurface(value: 255)
        let first = try capture(0)
        old.removeFromSuperlayer()
        XCTAssertNil(controller.captureFrame(of: view, source: .surface, at: 0.1))
        XCTAssertNil(controller.remoteDisplay.pictureSurfaceID)
        XCTAssertNil(controller.remoteDisplay.surfaceBuffer)
        XCTAssertTrue(controller.remoteDisplay.surfaceSeeds.isEmpty)
        XCTAssertEqual(try capture(0.2).source, .redraw)
        _ = try addSurface(value: 255)
        let next = try capture(0.3)
        XCTAssertEqual(next.source, .surface)
        XCTAssertNotEqual(next.generation, first.generation)
    }

    func testNewFrontLayerCanHaveAnEarlierSiblingIndex() throws {
        let old = try addSurface()
        old.zPosition = 2
        let first = try capture(0)
        let replacement = try addSurface(value: 255)
        XCTAssertEqual(try capture(0.1).generation, first.generation)
        replacement.zPosition = 3
        XCTAssertNotEqual(try capture(0.2).generation, first.generation)
    }

    func testUpdatingSurfaceWinsOverStaticOverlayAndThenStaysSelected() throws {
        _ = try addSurface(value: 255)
        let first = try capture(0)
        let surface = try XCTUnwrap(CVPixelBufferGetIOSurface(first.pixelBuffer)?.takeUnretainedValue())
        _ = try addSurface()
        IOSurfaceLock(surface, [], nil)
        IOSurfaceGetBaseAddress(surface).storeBytes(of: UInt32(0xff00ff00), as: UInt32.self)
        IOSurfaceUnlock(surface, [], nil)
        let active = try capture(0.1)
        XCTAssertNotEqual(active.generation, first.generation)
        XCTAssertTrue(active.pixelBuffer === first.pixelBuffer)
        XCTAssertEqual(try capture(0.2).generation, active.generation)
    }

    func testForcedSurfaceNeverProbesEvenWhileTheViewChanges() throws {
        _ = try addSurface()
        let first = try capture(0, source: .surface)
        XCTAssertEqual(try capture(2, source: .surface).generation, first.generation)
        XCTAssertEqual(view.redraws, 0)
    }
}
