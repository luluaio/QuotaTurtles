from pathlib import Path
from geom import *
def arr(pts): return "[" + ", ".join(f"({x:.3f}, {y+YOFF:.3f})" for x,y in pts) + "]"
def c(t,a=1): return f"NSColor(calibratedRed: {t[0]:.3f}, green: {t[1]:.3f}, blue: {t[2]:.3f}, alpha: {a})"
L=[]
for kind,pts,fill,sw in shapes:
    if kind=="dome":
        L.append(f"        drawDome({arr(pts)}, lineWidth: {sw})")
    else:
        L.append(f"        fillStroke({arr(pts)}, fill: {c(fill)}, lineWidth: {sw})")
body="\n".join(L)
claws="\n".join(f"        fillStroke({arr(p)}, fill: {c(CLAW)}, lineWidth: 0.3)" for p in clawpolys)
spk="\n".join(f"            line({arr(s_)}, color: pattern, width: 0.8)" for s_ in spokes)
ex,ey,er=eye; gx,gy,gr=glint
swift=f'''import AppKit

/// Full-colour 「大金龟」 menu bar icon (not a template): side view, head out on a neck, four legs with
/// claws, pointed tail, golden domed shell with hexagon scutes and a highlight, dark brown outline that
/// reads on light and dark menu bars. Vector-drawn, so it is crisp at 1x and @2x.
/// Geometry is generated from the design script (icon/geom.py on the dev box); canvas {W:g}×{H:g} pt.
enum GoldTurtleIcon {{
    static let canvas = NSSize(width: {W}, height: {H})

    static func make(height: CGFloat = {H}) -> NSImage {{
        let k = height / canvas.height
        let image = NSImage(size: NSSize(width: canvas.width * k, height: height), flipped: false) {{ _ in
            Painter(k: k).draw()
            return true
        }}
        image.isTemplate = false
        image.accessibilityDescription = "QuotaTurtles"
        return image
    }}

    private struct Painter {{
        let k: CGFloat
        let outline = {c(OUT)}
        let pattern = NSColor(calibratedRed: 0.55, green: 0.32, blue: 0.02, alpha: 1)

        func path(_ pts: [(CGFloat, CGFloat)]) -> NSBezierPath {{
            let p = NSBezierPath()
            for (i, pt) in pts.enumerated() {{
                let q = NSPoint(x: pt.0 * k, y: pt.1 * k)
                if i == 0 {{ p.move(to: q) }} else {{ p.line(to: q) }}
            }}
            p.close()
            p.lineJoinStyle = .round
            p.lineCapStyle = .round
            return p
        }}

        func fillStroke(_ pts: [(CGFloat, CGFloat)], fill: NSColor, lineWidth: CGFloat) {{
            let p = path(pts)
            fill.setFill(); p.fill()
            outline.setStroke(); p.lineWidth = lineWidth * k; p.stroke()
        }}

        func line(_ pts: [(CGFloat, CGFloat)], color: NSColor, width: CGFloat) {{
            let p = NSBezierPath()
            p.move(to: NSPoint(x: pts[0].0 * k, y: pts[0].1 * k))
            p.line(to: NSPoint(x: pts[1].0 * k, y: pts[1].1 * k))
            p.lineWidth = width * k
            p.lineCapStyle = .round
            color.setStroke(); p.stroke()
        }}

        func oval(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat, _ color: NSColor) {{
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: (cx - r) * k, y: (cy - r) * k, width: 2 * r * k, height: 2 * r * k)).fill()
        }}

        func drawDome(_ pts: [(CGFloat, CGFloat)], lineWidth: CGFloat) {{
            let dome = path(pts)
            NSGraphicsContext.saveGraphicsState()
            dome.addClip()
            let bounds = dome.bounds
            NSGradient(colorsAndLocations:
                (NSColor(calibratedRed: 1.00, green: 0.90, blue: 0.42, alpha: 1), 0.0),
                (NSColor(calibratedRed: 0.99, green: 0.74, blue: 0.14, alpha: 1), 0.5),
                (NSColor(calibratedRed: 0.82, green: 0.50, blue: 0.04, alpha: 1), 1.0)
            )?.draw(in: bounds, angle: -90)
            let hex = path({arr(hexagon)})
            NSColor(calibratedRed: 1.0, green: 0.83, blue: 0.30, alpha: 1).setFill(); hex.fill()
            pattern.setStroke(); hex.lineWidth = 0.8 * k; hex.stroke()
{spk}
            let shine = path({arr(highlight)})
            NSColor(calibratedRed: 1.0, green: 0.98, blue: 0.84, alpha: 0.82).setFill(); shine.fill()
            NSGraphicsContext.restoreGraphicsState()
            outline.setStroke(); dome.lineWidth = lineWidth * k; dome.stroke()
        }}

        func draw() {{
{body}
            // Claws on every foot.
{claws}
            // Eye, glint, mouth.
            oval({ex}, {ey+YOFF}, {er}, NSColor(calibratedRed: 0.08, green: 0.06, blue: 0.02, alpha: 1))
            oval({gx}, {gy+YOFF}, {gr}, NSColor(calibratedWhite: 1, alpha: 0.95))
            line({arr(mouth)}, color: outline, width: 0.6)
        }}
    }}
}}
'''
swift=swift.replace("\n        fillStroke","\n            fillStroke").replace("\n        drawDome(","\n            drawDome(")
(Path(__file__).resolve().parents[2] / 'Sources/QuotaTurtles/GoldTurtleIcon.swift').write_text(swift, encoding='utf-8')
