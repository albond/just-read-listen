#if DEBUG && os(iOS)
import Foundation
import QuartzCore

/// For a measured test run (`-uiTesting YES -uiTestFrameMeter YES`, debug builds on iOS): every frame the screen
/// shows is timed, and once a second a line goes to `frame-meter.txt` in the app's temporary folder: the second (Unix
/// time), the frames shown, the frames late (more than one and a half refreshes), the longest frame and the time lost
/// to late frames, both in milliseconds. A test reads the lines of the seconds it measured.
@MainActor
final class FrameMeter: NSObject {
    private static var shared: FrameMeter?

    static func startIfAsked() {
        guard UITestMode.isOn, CommandLine.value(after: "-uiTestFrameMeter") == "YES", shared == nil else { return }
        let meter = FrameMeter()
        shared = meter
        meter.start()
    }

    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var second = 0
    private var frames = 0
    private var late = 0
    private var longest: Double = 0
    private var lost: Double = 0
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("frame-meter.txt")

    private func start() {
        try? Data().write(to: url)
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let expected = max(link.targetTimestamp - link.timestamp, 1.0 / 120)
        let wall = Int(Date().timeIntervalSince1970)
        if wall != second {
            flush()
            second = wall
        }
        if last > 0 {
            let interval = now - last
            frames += 1
            longest = max(longest, interval * 1000)
            if interval > expected * 1.5 {
                late += 1
                lost += (interval - expected) * 1000
            }
        }
        last = now
    }

    private func flush() {
        guard second > 0, frames > 0 else { return }
        let line = String(format: "%d %d %d %.1f %.1f\n", second, frames, late, longest, lost)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        }
        frames = 0
        late = 0
        longest = 0
        lost = 0
    }
}
#endif
