import AppKit
import ScreenCaptureKit

/// A frozen full-screen image of one display, taken when the hotkey fires.
struct ScreenShot {
    let screen: NSScreen
    let image: CGImage
    let scale: CGFloat
    /// The windows on this display at that moment, front to back.
    let windows: [FrozenWindow]

    /// Part of the frozen image; `rect` in points from the screen's bottom-left corner.
    func crop(_ rect: NSRect) -> CGImage? {
        // CGImage origin is top-left.
        image.cropping(to: CGRect(x: rect.minX * scale, y: (screen.frame.height - rect.maxY) * scale,
                                  width: rect.width * scale, height: rect.height * scale).integral)
    }
}

/// A window you can click in the overlay.
struct FrozenWindow {
    let window: SCWindow
    /// In points from the screen's bottom-left corner.
    let frame: NSRect
    /// Partly behind another window, the Dock or the screen edge, so the frozen image doesn't show all of it.
    let covered: Bool
}

/// The selected area or window, at the display's native pixel resolution.
final class Capture {
    let image: CGImage
    let scale: CGFloat
    lazy var analysis = CaptureAnalysis(image: image, scale: scale)
    /// A window with its own rounded corners: the top-left pixel is transparent. Read from the image, so it
    /// survives Reopen Last Screenshot and Upscale.
    lazy var isWindow: Bool = {
        guard let corner = image.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)),
              let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(corner, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return ctx.data?.load(fromByteOffset: 3, as: UInt8.self) == 0
    }()

    init(image: CGImage, scale: CGFloat) {
        self.image = image
        self.scale = scale
    }

    var pointSize: CGSize { CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale) }
}

enum ScreenGrabber {
    /// Freezes every screen up front, so the overlay, menus and hover states are captured
    /// exactly as they looked when the hotkey was pressed.
    @MainActor
    static func grabAllScreens() async throws -> [ScreenShot] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let windows = frontToBack(content.windows)
        // Start every display's capture at once, then collect: with several screens this keeps the
        // hotkey-to-overlay delay at one capture instead of one per screen.
        let pending = NSScreen.screens.compactMap { screen -> (NSScreen, CGFloat, Task<CGImage, Error>)? in
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            guard let id = screen.deviceDescription[key] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == id }) else { return nil }

            let scale = screen.backingScaleFactor
            let config = SCStreamConfiguration()
            config.width = Int(screen.frame.width * scale)
            config.height = Int(screen.frame.height * scale)
            config.captureResolution = .best
            config.showsCursor = false
            config.colorSpaceName = CGColorSpace.sRGB

            let filter = SCContentFilter(display: display, excludingWindows: [])
            return (screen, scale, Task { try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) })
        }
        var shots: [ScreenShot] = []
        for (screen, scale, task) in pending {
            shots.append(ScreenShot(screen: screen, image: try await task.value, scale: scale, windows: frozen(windows, on: screen)))
        }
        return shots
    }

    /// One window with transparent corners and without its shadow. Only runs on a click, so aiming costs nothing extra.
    @MainActor
    static func capture(_ target: FrozenWindow, from shot: ScreenShot) async -> Capture? {
        let config = SCStreamConfiguration()
        config.width = Int((target.frame.width * shot.scale).rounded())
        config.height = Int((target.frame.height * shot.scale).rounded())
        config.captureResolution = .best
        config.showsCursor = false
        config.colorSpaceName = CGColorSpace.sRGB
        config.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false } // they'd change the size
        let filter = SCContentFilter(desktopIndependentWindow: target.window)
        let frozen = shot.crop(target.frame)
        guard let live = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
            return frozen.map { Capture(image: $0, scale: shot.scale) } // e.g. the window closed in the meantime
        }
        // The live image has the window's shape, but Snap is in front now, so its buttons are gray and hover states
        // are gone. Fill that shape with the frozen pixels, unless something was covering them.
        guard !target.covered, let frozen,
              let ctx = CGContext(data: nil, width: live.width, height: live.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return Capture(image: live, scale: shot.scale)
        }
        let all = CGRect(x: 0, y: 0, width: live.width, height: live.height)
        ctx.draw(live, in: all)
        ctx.setBlendMode(.sourceAtop)
        ctx.draw(frozen, in: all)
        return Capture(image: ctx.makeImage() ?? live, scale: shot.scale)
    }

    /// Visible app windows, front to back: ScreenCaptureKit doesn't promise an order, the window server's list does.
    /// Leaves out the desktop, the Dock, menus and the menu bar (other layers) and tiny helper windows.
    private static func frontToBack(_ windows: [SCWindow]) -> [SCWindow] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard info[kCGWindowAlpha as String] as? Double != 0, let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let window = windows.first(where: { $0.windowID == id }),
                  (0..<Int(CGWindowLevelForKey(.dockWindow))).contains(window.windowLayer),
                  min(window.frame.width, window.frame.height) >= 40 else { return nil }
            return window
        }
    }

    @MainActor
    private static func frozen(_ windows: [SCWindow], on screen: NSScreen) -> [FrozenWindow] {
        // Window frames count down from the top of the primary screen, AppKit counts up from its bottom.
        let top = NSScreen.screens[0].frame.maxY, origin = screen.frame.origin
        let visible = screen.visibleFrame.offsetBy(dx: -origin.x, dy: -origin.y)
        let frames = windows.map {
            NSRect(x: $0.frame.minX - origin.x, y: top - $0.frame.maxY - origin.y, width: $0.frame.width, height: $0.frame.height)
        }
        return windows.indices.filter { frames[$0].intersects(NSRect(origin: .zero, size: screen.frame.size)) }.map { i in
            // A sheet or dialog inside the window belongs in the picture; anything else in front covers it.
            let covered = !visible.contains(frames[i]) || (0..<i).contains {
                frames[$0].intersects(frames[i]) && !(frames[i].contains(frames[$0])
                    && windows[$0].owningApplication?.processID == windows[i].owningApplication?.processID)
            }
            return FrozenWindow(window: windows[i], frame: frames[i], covered: covered)
        }
    }
}
