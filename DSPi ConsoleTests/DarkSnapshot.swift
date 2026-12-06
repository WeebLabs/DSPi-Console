import AppKit
import SwiftUI
import XCTest

/// Renders a view in forced dark appearance to a PNG outside the repo, for
/// review by eye. Not a pixel-diff test: it only fails if rendering fails.
enum DarkSnapshot {
    /// DSPI_SNAPSHOT_DIR overrides the default under the system temp directory.
    static let directory: URL = {
        if let dir = ProcessInfo.processInfo.environment["DSPI_SNAPSHOT_DIR"] { return URL(fileURLWithPath: dir) }
        return FileManager.default.temporaryDirectory.appendingPathComponent("dspi-console-snapshots")
    }()

    @MainActor
    static func write<V: View>(_ view: V, name: String, size: CGSize, settle: TimeInterval = 0.15,
                               file: StaticString = #filePath, line: UInt = #line) {
        let host = NSHostingView(rootView: view.preferredColorScheme(.dark)
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // Let SwiftUI settle one runloop turn so async layout lands.
        RunLoop.current.run(until: Date().addingTimeInterval(settle))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return XCTFail("no bitmap for \(name)", file: file, line: line)
        }
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            host.cacheDisplay(in: host.bounds, to: rep)
        }
        guard let png = rep.representation(using: .png, properties: [:]) else {
            return XCTFail("no png for \(name)", file: file, line: line)
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do { try png.write(to: directory.appendingPathComponent("\(name).png")) }
        catch { XCTFail("write \(name): \(error)", file: file, line: line) }
    }
}
