import AppKit

@MainActor
enum AppBranding {
    static let icon: NSImage = load("AppIcon", "png") ?? NSImage(systemSymbolName: "location.north.circle.fill", accessibilityDescription: "VPN Navigator")!
    enum Mark: Equatable { case idle, connecting(Int), connected }
    private static var cachedStatus: (mark: Mark, download: String, upload: String, showsTraffic: Bool, image: NSImage)?
    private static func load(_ name: String, _ ext: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Branding") else { return nil }
        return NSImage(contentsOf: url)
    }
    /// A single template image keeps the icon and rates aligned on all supported
    /// macOS versions. Fixed bounds prevent the item from jumping.
    static func statusLabel(mark: Mark, download: String = "", upload: String = "", showsTraffic: Bool = false) -> NSImage {
        let showsTraffic = showsTraffic && mark == .connected
        if let cachedStatus, cachedStatus.mark == mark, cachedStatus.showsTraffic == showsTraffic,
           !showsTraffic || (cachedStatus.download == download && cachedStatus.upload == upload) {
            return cachedStatus.image
        }
        let image = NSImage(size: NSSize(width: showsTraffic ? 76 : 16, height: 22), flipped: false) { _ in
            NSColor.black.set()
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: 8, y: 16.5))
            arrow.line(to: NSPoint(x: 8 + (mark == .connected ? 4.6 : 4), y: 7))
            arrow.line(to: NSPoint(x: 8, y: 9.3))
            arrow.line(to: NSPoint(x: 8 - (mark == .connected ? 4.6 : 4), y: 7))
            arrow.close()
            if mark == .connected {
                arrow.appendOval(in: NSRect(x: 0.45, y: 3.45, width: 15.1, height: 15.1))
                arrow.windingRule = .evenOdd
            } else {
                let ring = NSBezierPath()
                let start: CGFloat
                let sweep: CGFloat
                if case let .connecting(frame) = mark {
                    start = 125 - CGFloat(frame) * 15
                    sweep = 242
                } else {
                    start = 125
                    sweep = 180
                }
                ring.appendArc(withCenter: NSPoint(x: 8, y: 11), radius: 6.7, startAngle: start, endAngle: start + sweep)
                ring.lineWidth = 1.7
                ring.lineCapStyle = .round
                ring.stroke()
            }
            arrow.fill()
            guard showsTraffic else { return true }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
                .foregroundColor: NSColor.black
            ]
            // Point drawing avoids NSString's line-fragment clipping inside
            // a rectangle shorter than the font's actual line height.
            ("↓ " + download.replacingOccurrences(of: " ", with: "") as NSString)
                .draw(at: NSPoint(x: 18, y: 10.5), withAttributes: attributes)
            ("↑ " + upload.replacingOccurrences(of: " ", with: "") as NSString)
                .draw(at: NSPoint(x: 18, y: 0), withAttributes: attributes)
            return true
        }
        image.isTemplate = true
        cachedStatus = (mark, download, upload, showsTraffic, image)
        return image
    }
}
