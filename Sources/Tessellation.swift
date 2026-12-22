import SwiftUI

/// The field and the controls share one set of visual states.
enum Phase { case idle, dragging, selected, converting, complete, error }

/// A fixed mesh of narrow pentagons. Only the light on each face changes.
private struct Tile {
    let path: Path
    let center: CGPoint
    let shade: Double

    /// Three pentagons meet at a right angle and two 135° angles. Mirror the trio to fill a strip.
    static let field: [Tile] = {
        typealias Point = SIMD2<Double>
        let h = sqrt(3.0) / 2, rise = 1 + 2 * h, width = 3 + 3 * h
        let a = Point(0, -1), b = Point(1, 0), c = Point(-rise / 2, rise / 2)
        let faces = [
            [Point.zero, a, Point(-2 * h, 0), Point(-0.5 - 2 * h, h), c],
            [Point.zero, b, Point(1.5, -1 - h), Point(1, -rise), a],
            [Point.zero, c, Point(-h, 0.5 + 2 * h), Point(0, 2 * h), b]
        ]
        var tiles = [Tile]()
        for column in 0...9 {
            let y = column.isMultiple(of: 2) ? 1.0 : -1.0
            for row in -1...14 {
                let base = Point(Double(column) * width, Double(row) * rise + (y - 1) / 4)
                for x in [1.0, -1.0] {
                    let origin = x > 0 ? base : base + Point(2.5, y * h)
                    for face in faces {
                        tiles.append(Tile(face.map { (origin + $0 * Point(x, x * y)) * 12 }))
                    }
                }
            }
        }
        return tiles
    }()

    /// Find faces around a pointer or a walking cluster without testing polygon paths.
    static func near(_ point: CGPoint, radius: Double) -> [Int] {
        field.indices.filter { i in
            let dx = field[i].center.x - point.x, dy = field[i].center.y - point.y
            return dx * dx + dy * dy < radius * radius
        }
    }

    /// Keep a consistent shade for each face across state changes.
    private init(_ vertices: [SIMD2<Double>]) {
        let c = vertices.reduce(.zero, +) / Double(vertices.count)
        center = CGPoint(x: c.x, y: c.y)
        shade = abs(sin(c.x * 12.9898 + c.y * 78.233) * 43758.5453).truncatingRemainder(dividingBy: 1)
        var face = Path()
        face.addLines(vertices.map { CGPoint(x: $0.x, y: $0.y) })
        face.closeSubpath()
        path = face
    }

    /// Modulate the inside of the face, leaving the narrow seams black.
    func paint(in context: GraphicsContext, light: Double, amber: Bool = false) {
        let color = amber ? Color(red: 1, green: 0.64, blue: 0.14) : Color(red: 0, green: 0.8, blue: 1)
        let tint = color.opacity(min(1, light * (0.5 + 0.5 * shade)))
        let gradient = Gradient(colors: [tint, tint.opacity(0.42)])
        context.fill(path, with: .radialGradient(gradient, center: center, startRadius: 1, endRadius: 19))
        context.stroke(path, with: .color(.black), lineWidth: 1.25)
    }
}

/// Keep the wandering clusters more compact than the pointer trail.
private struct Trail: View {
    var decayRate = 0.3
    var lights: [Int: Double] = [:]

    /// Start newly lit faces at the requested brightness, then accumulate and fade over time.
    mutating func advance(_ active: [Int], seconds: Double, initial: Double = 0) {
        let decay = decayRate * seconds
        lights = lights.compactMapValues { $0 > decay ? $0 - decay : nil }
        for i in active { lights[i] = min(1, (lights[i] ?? initial) + 3 * seconds) }
    }

    /// Draw just the live faces, reducing contrast behind labels and controls.
    var body: some View {
        Canvas { context, _ in
            for (i, level) in lights {
                let tile = Tile.field[i], p = tile.center
                let behindText = abs(p.x - 320) < 180 && (90...201).contains(p.y)
                let behindMenus = (250...320).contains(p.y) && abs(p.x - 320) < 290
                let behindFooter = (334...394).contains(p.y) && (30...320).contains(p.x)
                    || (p.x > 525 && p.y > 386)
                tile.paint(in: context, light: level * (behindText || behindMenus || behindFooter ? 0.45 : 1.25))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Keep three clusters moving independently of the pointer while the window is active.
private struct Wander: View {
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var trail = Trail(decayRate: 0.4)
    @ViewState private var groups: [[Int]] = []
    let bounds: CGRect

    /// Extend the leading edge into a dark neighbor and release the oldest tile.
    private func step(_ group: [Int]) -> [Int] {
        let anchor = group.last!
        let choices = Tile.near(Tile.field[anchor].center, radius: 26).filter { i in
            let p = Tile.field[i].center
            return !group.contains(i) && p.y >= 46 && bounds.contains(p)
        }
        let next = choices.filter { trail.lights[$0] == nil }.randomElement() ?? choices.randomElement()
        return Array(group.suffix(3)) + [next ?? group[0]]
    }

    /// Move five times per second, keeping the same fade per step so clusters stay compact.
    var body: some View {
        let moving = scene == .active && !reduceMotion
        trail.opacity(0.82).task(id: moving) {
            if groups.isEmpty {
                groups = [CGPoint(x: 76, y: 188), CGPoint(x: 400, y: bounds.maxY - 42), CGPoint(x: 562, y: 96)]
                    .map { Array(Tile.near($0, radius: 24).shuffled().prefix(4)) }
                trail.advance(groups.flatMap { $0 }, seconds: 0.28)
            }
            guard moving else { return }
            while !Task.isCancelled {
                groups = groups.map(step)
                for _ in 0..<2 {
                    try? await Task.sleep(for: .milliseconds(100))
                    if Task.isCancelled { return }
                    trail.advance(groups.flatMap { $0 }, seconds: 1.0 / 12)
                }
            }
        }
    }
}

/// Let the last four pointer hits build a separate, brighter trail.
struct MouseTrail: ViewModifier {
    let enabled: Bool
    let topInset: CGFloat
    @ViewState private var target: CGPoint?
    @ViewState private var trail = Trail()

    /// Track the pointer above the full canvas without intercepting controls or drops.
    func body(content: Content) -> some View {
        content.background {
            trail.blendMode(.plusLighter).ignoresSafeArea()
        }
        .onContinuousHover { hover in
            if enabled, case .active(let point) = hover {
                target = CGPoint(x: point.x, y: point.y + topInset)
            }
        }
        .onChange(of: enabled) { target = nil; trail = Trail() }
        .task(id: target != nil) { await follow() }
    }

    /// Track at 60 Hz with a bright first hit, then halve the refresh rate during fade-out.
    private func follow() async {
        guard var head = target else { return }
        var recent = Tile.near(head, radius: 9)
        while let point = target, !Task.isCancelled {
            let dx = point.x - head.x, dy = point.y - head.y
            head.x += dx * 0.75
            head.y += dy * 0.75
            if hypot(dx, dy) > 0.6 {
                recent.append(contentsOf: Tile.near(head, radius: 9))
                recent = Array(recent.suffix(4))
            } else if !trail.lights.isEmpty {
                recent.removeAll()
            }
            let interval = recent.isEmpty ? 1.0 / 30 : 1.0 / 60
            trail.advance(recent, seconds: interval, initial: 0.25)
            if recent.isEmpty && trail.lights.isEmpty { target = nil; return }
            try? await Task.sleep(for: .seconds(interval))
        }
    }
}

/// Animate the idle and selected fields, then hand the pattern over to conversion progress.
struct Tessellation: View, Animatable {
    let phase: Phase
    var progress: Double
    var cursor: CGPoint

    nonisolated var animatableData: AnimatablePair<Double, CGPoint.AnimatableData> {
        get { .init(progress, cursor.animatableData) }
        set { progress = newValue.first; cursor.animatableData = newValue.second }
    }

    /// The final arrangement stays still when conversion stops.
    var body: some View {
        if phase == .idle || phase == .selected {
            GeometryReader { geometry in
                Wander(bounds: geometry.frame(in: .local).insetBy(dx: 8, dy: 8))
            }
        } else {
            Canvas { context, _ in
                for tile in Tile.field {
                    let light = intensity(at: tile.center, shade: tile.shade)
                    guard light > 0.012 else { continue }
                    tile.paint(in: context, light: light, amber: phase == .error && tile.center.x > 480)
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }

    /// Shape the illuminated regions around the drop point or the conversion state.
    private func intensity(at p: CGPoint, shade: Double) -> Double {
        /// Fall off to zero outside a cluster.
        func spot(_ x: Double, _ y: Double, _ radius: Double) -> Double {
            max(0, 1 - hypot(p.x - x, p.y - y) / radius)
        }
        let light: Double
        switch phase {
        case .dragging:
            light = spot(cursor.x, cursor.y, 53) * (abs(p.x - 320) > 170 ? 1 : 0.48)
        case .converting:
            let left = spot(52, 80 + 112 * progress, 68) * (1 - 0.7 * progress)
            let right = spot(585, 176 - 105 * progress, 72) * (0.3 + progress)
            light = max(left, right)
        case .complete:
            light = max(spot(110, 79, 54), spot(574, 152, 73))
        case .error:
            light = max(spot(592, 130, 59), spot(44, 141, 62) * 0.38)
        default: return 0
        }
        let fade = max(0, min(1, (light - 0.16 - 0.26 * shade) * 7))
        return fade * min(1, light * light * 1.65)
    }
}
