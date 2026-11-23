import AppKit

/// The menu bar glyph: the app icon's paper plane and speed lines as a template image, which macOS
/// tints for light, dark and highlighted menu bars.
enum StatusIcon {
    /// The plane's outline in the 1024-pixel app icon (y down); windows/TrayIcon.cs uses the same points.
    static let body: [CGPoint] = [(205, 531), (806, 228), (697, 686), (468, 617), (667, 375), (390, 593)].map(
        CGPoint.init)
    static let tail: [CGPoint] = [(469, 669), (539, 692), (467, 800)].map(CGPoint.init)
    /// The three speed lines behind the plane, as in icon/contrail.svg.
    static let speedLines: [(CGPoint, CGPoint)] = [
        ((150, 702), (300, 626)), ((190, 796), (400, 690)), ((300, 858), (420, 797)),
    ]
    .map { (CGPoint($0.0), CGPoint($0.1)) }

    static func make() -> NSImage {
        let size: CGFloat = 18
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
            // The artwork's bounds, including the speed lines' round ends.
            let minX: CGFloat = 140
            let maxX: CGFloat = 806
            let minY: CGFloat = 228
            let maxY: CGFloat = 868
            let scale = 16.5 / max(maxX - minX, maxY - minY)
            let dx = (size - (maxX - minX) * scale) / 2 - minX * scale
            let dy = (size - (maxY - minY) * scale) / 2 - minY * scale
            NSColor.black.setFill()
            for shape in [body, tail] {
                let path = NSBezierPath()
                for (i, p) in shape.enumerated() {
                    let q = NSPoint(x: p.x * scale + dx, y: p.y * scale + dy)
                    if i == 0 { path.move(to: q) } else { path.line(to: q) }
                }
                path.close()
                path.fill()
            }
            NSColor.black.setStroke()
            for (a, b) in speedLines {
                let path = NSBezierPath()
                path.move(to: NSPoint(x: a.x * scale + dx, y: a.y * scale + dy))
                path.line(to: NSPoint(x: b.x * scale + dx, y: b.y * scale + dy))
                path.lineWidth = 1.1
                path.lineCapStyle = .round
                path.stroke()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Contrail"
        return image
    }
}

extension CGPoint {
    fileprivate init(_ p: (CGFloat, CGFloat)) { self.init(x: p.0, y: p.1) }
}
