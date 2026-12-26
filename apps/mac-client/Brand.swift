import AppKit

// Master vector mark, shared by the sidebar, application bundle and host icon.
enum Brand {
    static func mark(_ n: CGFloat, inset: CGFloat = 0) -> NSImage {
        let size = NSSize(width:n,height:n)
        return NSImage(size:size,flipped:false) { _ in
            NSGraphicsContext.saveGraphicsState()
            defer {NSGraphicsContext.restoreGraphicsState()}
            let t = NSAffineTransform()
            t.translateX(by:inset,yBy:inset)
            t.scale(by:(n-2*inset)/100)
            t.concat()
            let background = NSBezierPath(roundedRect:NSRect(x:0,y:0,width:100,height:100),xRadius:23,yRadius:23)
            let gradient = NSGradient(starting:NSColor(srgbRed:0.29,green:0.66,blue:1,alpha:1),
                                      ending:NSColor(srgbRed:0.19,green:0.19,blue:0.89,alpha:1))!
            gradient.draw(in:background,angle:-65)
            let rear = NSBezierPath(roundedRect:NSRect(x:32,y:36,width:51,height:41),xRadius:8,yRadius:8)
            NSColor.white.withAlphaComponent(0.50).setStroke()
            rear.lineWidth = 6
            rear.stroke()
            let front = NSBezierPath(roundedRect:NSRect(x:17,y:22,width:51,height:41),xRadius:8,yRadius:8)
            gradient.draw(in:front,angle:-65)
            NSColor.white.setStroke()
            front.lineWidth = 6
            front.stroke()
            let arrow = NSBezierPath()
            arrow.move(to:NSPoint(x:34,y:34))
            arrow.line(to:NSPoint(x:51,y:51))
            arrow.move(to:NSPoint(x:37,y:51))
            arrow.line(to:NSPoint(x:51,y:51))
            arrow.line(to:NSPoint(x:51,y:37))
            arrow.lineCapStyle = .round
            arrow.lineJoinStyle = .round
            arrow.lineWidth = 5
            arrow.stroke()
            return true
        }
    }
    static let logo = mark(42)
}
