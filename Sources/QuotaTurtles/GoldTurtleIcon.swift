import AppKit

/// Full-colour 「大金龟」 menu bar icon (not a template): side view, head out on a neck, four legs with
/// claws, pointed tail, golden domed shell with hexagon scutes and a highlight, dark brown outline that
/// reads on light and dark menu bars. Vector-drawn, so it is crisp at 1x and @2x.
/// Geometry is generated from the design script (icon/geom.py on the dev box); canvas 30×19 pt.
enum GoldTurtleIcon {
    static let canvas = NSSize(width: 30.0, height: 19.0)

    static func make(height: CGFloat = 19.0) -> NSImage {
        let k = height / canvas.height
        let image = NSImage(size: NSSize(width: canvas.width * k, height: height), flipped: false) { _ in
            Painter(k: k).draw()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "QuotaTurtles"
        return image
    }

    private struct Painter {
        let k: CGFloat
        let outline = NSColor(calibratedRed: 0.240, green: 0.130, blue: 0.020, alpha: 1)
        let pattern = NSColor(calibratedRed: 0.55, green: 0.32, blue: 0.02, alpha: 1)

        func path(_ pts: [(CGFloat, CGFloat)]) -> NSBezierPath {
            let p = NSBezierPath()
            for (i, pt) in pts.enumerated() {
                let q = NSPoint(x: pt.0 * k, y: pt.1 * k)
                if i == 0 { p.move(to: q) } else { p.line(to: q) }
            }
            p.close()
            p.lineJoinStyle = .round
            p.lineCapStyle = .round
            return p
        }

        func fillStroke(_ pts: [(CGFloat, CGFloat)], fill: NSColor, lineWidth: CGFloat) {
            let p = path(pts)
            fill.setFill(); p.fill()
            outline.setStroke(); p.lineWidth = lineWidth * k; p.stroke()
        }

        func line(_ pts: [(CGFloat, CGFloat)], color: NSColor, width: CGFloat) {
            let p = NSBezierPath()
            p.move(to: NSPoint(x: pts[0].0 * k, y: pts[0].1 * k))
            p.line(to: NSPoint(x: pts[1].0 * k, y: pts[1].1 * k))
            p.lineWidth = width * k
            p.lineCapStyle = .round
            color.setStroke(); p.stroke()
        }

        func oval(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat, _ color: NSColor) {
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: (cx - r) * k, y: (cy - r) * k, width: 2 * r * k, height: 2 * r * k)).fill()
        }

        func drawDome(_ pts: [(CGFloat, CGFloat)], lineWidth: CGFloat) {
            let dome = path(pts)
            NSGraphicsContext.saveGraphicsState()
            dome.addClip()
            let bounds = dome.bounds
            NSGradient(colorsAndLocations:
                (NSColor(calibratedRed: 1.00, green: 0.90, blue: 0.42, alpha: 1), 0.0),
                (NSColor(calibratedRed: 0.99, green: 0.74, blue: 0.14, alpha: 1), 0.5),
                (NSColor(calibratedRed: 0.82, green: 0.50, blue: 0.04, alpha: 1), 1.0)
            )?.draw(in: bounds, angle: -90)
            let hex = path([(15.198, 14.550), (12.600, 15.900), (10.002, 14.550), (10.002, 11.850), (12.600, 10.500), (15.198, 11.850)])
            NSColor(calibratedRed: 1.0, green: 0.83, blue: 0.30, alpha: 1).setFill(); hex.fill()
            pattern.setStroke(); hex.lineWidth = 0.8 * k; hex.stroke()
            line([(15.198, 14.550), (20.394, 17.200)], color: pattern, width: 0.8)
            line([(12.600, 15.900), (12.600, 21.200)], color: pattern, width: 0.8)
            line([(10.002, 14.550), (4.806, 17.200)], color: pattern, width: 0.8)
            line([(10.002, 11.850), (4.806, 9.200)], color: pattern, width: 0.8)
            line([(12.600, 10.500), (12.600, 5.200)], color: pattern, width: 0.8)
            line([(15.198, 11.850), (20.394, 9.200)], color: pattern, width: 0.8)
            let shine = path([(10.867, 16.911), (10.711, 17.062), (10.452, 17.140), (10.108, 17.141), (9.702, 17.063), (9.261, 16.914), (8.816, 16.702), (8.398, 16.442), (8.034, 16.153), (7.750, 15.852), (7.564, 15.562), (7.490, 15.302), (7.533, 15.089), (7.689, 14.938), (7.948, 14.860), (8.292, 14.859), (8.698, 14.937), (9.139, 15.086), (9.584, 15.298), (10.002, 15.558), (10.366, 15.847), (10.650, 16.148), (10.836, 16.438), (10.910, 16.698)])
            NSColor(calibratedRed: 1.0, green: 0.98, blue: 0.84, alpha: 0.82).setFill(); shine.fill()
            NSGraphicsContext.restoreGraphicsState()
            outline.setStroke(); dome.lineWidth = lineWidth * k; dome.stroke()
        }

        func draw() {
            fillStroke([(7.050, 8.400), (9.350, 8.400), (8.390, 3.600), (6.090, 3.600)], fill: NSColor(calibratedRed: 0.460, green: 0.600, blue: 0.140, alpha: 1), lineWidth: 0.9)
            fillStroke([(8.670, 3.500), (8.586, 3.794), (8.341, 4.058), (7.959, 4.269), (7.478, 4.404), (6.945, 4.450), (6.412, 4.404), (5.931, 4.269), (5.549, 4.058), (5.304, 3.794), (5.220, 3.500), (5.304, 3.206), (5.549, 2.942), (5.931, 2.731), (6.412, 2.596), (6.945, 2.550), (7.478, 2.596), (7.959, 2.731), (8.341, 2.942), (8.586, 3.206)], fill: NSColor(calibratedRed: 0.460, green: 0.600, blue: 0.140, alpha: 1), lineWidth: 0.9)
            fillStroke([(17.250, 8.400), (19.550, 8.400), (20.510, 3.600), (18.210, 3.600)], fill: NSColor(calibratedRed: 0.460, green: 0.600, blue: 0.140, alpha: 1), lineWidth: 0.9)
            fillStroke([(22.070, 3.500), (21.986, 3.794), (21.741, 4.058), (21.359, 4.269), (20.878, 4.404), (20.345, 4.450), (19.812, 4.404), (19.331, 4.269), (18.949, 4.058), (18.704, 3.794), (18.620, 3.500), (18.704, 3.206), (18.949, 2.942), (19.331, 2.731), (19.812, 2.596), (20.345, 2.550), (20.878, 2.596), (21.359, 2.731), (21.741, 2.942), (21.986, 3.206)], fill: NSColor(calibratedRed: 0.460, green: 0.600, blue: 0.140, alpha: 1), lineWidth: 0.9)
            fillStroke([(6.200, 9.600), (0.500, 6.000), (6.800, 7.200)], fill: NSColor(calibratedRed: 0.640, green: 0.780, blue: 0.240, alpha: 1), lineWidth: 0.9)
            fillStroke([(19.000, 7.600), (23.800, 10.400), (24.200, 13.400), (19.400, 11.600)], fill: NSColor(calibratedRed: 0.640, green: 0.780, blue: 0.240, alpha: 1), lineWidth: 0.9)
            fillStroke([(29.365, 13.063), (29.270, 13.437), (29.102, 13.789), (28.865, 14.113), (28.565, 14.399), (28.209, 14.641), (27.805, 14.832), (27.365, 14.969), (26.899, 15.047), (26.418, 15.065), (25.934, 15.022), (25.459, 14.920), (25.005, 14.761), (24.582, 14.548), (24.202, 14.288), (23.874, 13.985), (23.605, 13.649), (23.403, 13.287), (23.272, 12.908), (23.215, 12.521), (23.235, 12.137), (23.330, 11.763), (23.498, 11.411), (23.735, 11.087), (24.035, 10.801), (24.391, 10.559), (24.795, 10.368), (25.235, 10.231), (25.701, 10.153), (26.182, 10.135), (26.666, 10.178), (27.141, 10.280), (27.595, 10.439), (28.018, 10.652), (28.398, 10.912), (28.726, 11.215), (28.995, 11.551), (29.197, 11.913), (29.328, 12.292), (29.385, 12.679)], fill: NSColor(calibratedRed: 0.640, green: 0.780, blue: 0.240, alpha: 1), lineWidth: 0.9)
            fillStroke([(5.250, 8.400), (7.950, 8.400), (6.990, 2.500), (4.290, 2.500)], fill: NSColor(calibratedRed: 0.640, green: 0.780, blue: 0.240, alpha: 1), lineWidth: 0.9)
            fillStroke([(7.430, 2.400), (7.331, 2.694), (7.043, 2.958), (6.595, 3.169), (6.031, 3.304), (5.405, 3.350), (4.779, 3.304), (4.215, 3.169), (3.767, 2.958), (3.479, 2.694), (3.380, 2.400), (3.479, 2.106), (3.767, 1.842), (4.215, 1.631), (4.779, 1.496), (5.405, 1.450), (6.031, 1.496), (6.595, 1.631), (7.043, 1.842), (7.331, 2.106)], fill: NSColor(calibratedRed: 0.640, green: 0.780, blue: 0.240, alpha: 1), lineWidth: 0.9)
            fillStroke([(14.450, 8.400), (17.150, 8.400), (18.230, 2.500), (15.530, 2.500)], fill: NSColor(calibratedRed: 0.640, green: 0.780, blue: 0.240, alpha: 1), lineWidth: 0.9)
            fillStroke([(20.030, 2.400), (19.931, 2.694), (19.643, 2.958), (19.195, 3.169), (18.631, 3.304), (18.005, 3.350), (17.379, 3.304), (16.815, 3.169), (16.367, 2.958), (16.079, 2.694), (15.980, 2.400), (16.079, 2.106), (16.367, 1.842), (16.815, 1.631), (17.379, 1.496), (18.005, 1.450), (18.631, 1.496), (19.195, 1.631), (19.643, 1.842), (19.931, 2.106)], fill: NSColor(calibratedRed: 0.640, green: 0.780, blue: 0.240, alpha: 1), lineWidth: 0.9)
            fillStroke([(4.200, 8.000), (4.249, 7.564), (4.393, 7.244), (4.625, 7.025), (4.941, 6.889), (5.334, 6.819), (5.800, 6.800), (19.400, 6.800), (19.866, 6.827), (20.259, 6.919), (20.575, 7.088), (20.807, 7.348), (20.951, 7.714), (21.000, 8.200), (20.800, 9.400), (4.400, 9.400)], fill: NSColor(calibratedRed: 0.850, green: 0.550, blue: 0.070, alpha: 1), lineWidth: 0.9)
            drawDome([(4.800, 9.000), (4.820, 9.759), (4.877, 10.485), (4.971, 11.180), (5.100, 11.842), (5.262, 12.471), (5.456, 13.069), (5.680, 13.634), (5.933, 14.167), (6.213, 14.667), (6.519, 15.135), (6.848, 15.571), (7.200, 15.975), (7.573, 16.346), (7.965, 16.685), (8.374, 16.992), (8.800, 17.267), (9.240, 17.509), (9.694, 17.719), (10.159, 17.896), (10.633, 18.042), (11.116, 18.155), (11.606, 18.235), (12.101, 18.284), (12.600, 18.300), (13.099, 18.284), (13.594, 18.235), (14.084, 18.155), (14.567, 18.042), (15.041, 17.896), (15.506, 17.719), (15.960, 17.509), (16.400, 17.267), (16.826, 16.992), (17.235, 16.685), (17.627, 16.346), (18.000, 15.975), (18.352, 15.571), (18.681, 15.135), (18.987, 14.667), (19.267, 14.167), (19.520, 13.634), (19.744, 13.069), (19.938, 12.471), (20.100, 11.842), (20.229, 11.180), (20.323, 10.485), (20.380, 9.759), (20.400, 9.000)], lineWidth: 1.0)
            // Claws on every foot.
            fillStroke([(3.987, 3.200), (2.387, 2.150), (4.087, 2.200)], fill: NSColor(calibratedRed: 1.000, green: 0.970, blue: 0.860, alpha: 1), lineWidth: 0.3)
            fillStroke([(3.987, 2.300), (2.387, 1.250), (4.087, 1.300)], fill: NSColor(calibratedRed: 1.000, green: 0.970, blue: 0.860, alpha: 1), lineWidth: 0.3)
            fillStroke([(19.423, 3.200), (21.023, 2.150), (19.323, 2.200)], fill: NSColor(calibratedRed: 1.000, green: 0.970, blue: 0.860, alpha: 1), lineWidth: 0.3)
            fillStroke([(19.423, 2.300), (21.023, 1.250), (19.323, 1.300)], fill: NSColor(calibratedRed: 1.000, green: 0.970, blue: 0.860, alpha: 1), lineWidth: 0.3)
            fillStroke([(5.737, 3.850), (4.137, 2.800), (5.837, 2.850)], fill: NSColor(calibratedRed: 1.000, green: 0.970, blue: 0.860, alpha: 1), lineWidth: 0.3)
            fillStroke([(21.552, 3.850), (23.152, 2.800), (21.452, 2.850)], fill: NSColor(calibratedRed: 1.000, green: 0.970, blue: 0.860, alpha: 1), lineWidth: 0.3)
            // Eye, glint, mouth.
            oval(27.2, 13.3, 0.9, NSColor(calibratedRed: 0.08, green: 0.06, blue: 0.02, alpha: 1))
            oval(27.5, 13.65, 0.34, NSColor(calibratedWhite: 1, alpha: 0.95))
            line([(28.000, 11.400), (29.000, 11.900)], color: outline, width: 0.6)
        }
    }
}
