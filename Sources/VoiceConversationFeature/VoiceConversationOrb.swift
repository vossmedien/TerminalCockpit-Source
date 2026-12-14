import SwiftUI

/// The sphere of voice mode. A liquid mesh-gradient core that breathes: calm when idle, pulsing
/// with the (spring-smoothed) voice level while listening, beating with fine rings while the
/// orchestrator speaks, slowly swirling with two orbiting lights while it thinks. Rendered in one
/// Metal pass without blur filters, so it stays fluid; Reduce Motion freezes it into a still sphere.
public struct VoiceConversationOrb: View {
    let phase: VoiceConversationController.Phase
    let level: Float
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var clock = VoiceOrbClock()

    public init(phase: VoiceConversationController.Phase, level: Float) {
        self.phase = phase
        self.level = level
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || phase == .idle)) { context in
            let motion = advance(to: context.date)
            let time = motion.time
            let smoothed = motion.level
            GeometryReader { proxy in
                let side = min(proxy.size.width, proxy.size.height)
                let base = side * 0.52
                let size = base * pulse(time: time, level: smoothed)
                ZStack {
                    Rings(phase: phase, time: motion.phase, base: base, level: smoothed)
                    Circle()
                        .fill(RadialGradient(
                            colors: [glowColor.opacity(0.28), .clear],
                            center: .center,
                            startRadius: size * 0.3,
                            endRadius: size * 0.85,
                        ))
                        .frame(width: size * 1.7, height: size * 1.7)
                    Core(elapsed: motion.phase)
                        .frame(width: size, height: size)
                    if phase == .thinking || phase == .working || phase == .connecting {
                        Orbiters(time: motion.phase, radius: base * 0.72)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .drawingGroup()
            }
        }
        .accessibilityElement()
        .accessibilityLabel(accessibilityText)
    }

    /// One frame of the orb's own clock; Reduce Motion keeps it still.
    private func advance(to now: Date) -> VoiceOrbMotion {
        guard !reduceMotion else { return VoiceOrbMotion() }
        // The voice only sizes the orb while listening; elsewhere its level would pulse stray echo.
        let voice = phase == .listening ? Double(min(max(level, 0), 1)) : 0
        clock.motion.advance(to: now, targetSpeed: speed, targetLevel: voice)
        return clock.motion
    }

    /// Scale over time: breathing everywhere, the voice on top while listening, a beat while speaking.
    private func pulse(time: Double, level smoothed: Double) -> CGFloat {
        let breath = sin(time * 1.6) * 0.025
        switch phase {
        case .listening: return 1 + breath + smoothed * 0.22
        case .speaking:
            let beat = pow(max(0, sin(time * 5.2)), 3) * 0.07
            return 1 + breath + beat
        case .thinking, .working, .connecting: return 0.86 + sin(time * 2.4) * 0.02
        default: return 0.95 + breath
        }
    }

    /// A fixed pace per state; the voice changes the orb's size, not how fast it turns.
    private var speed: Double {
        switch phase {
        case .listening: 0.8
        case .speaking: 1.1
        case .thinking, .working, .connecting: 1.6
        default: 0.4
        }
    }

    private var glowColor: Color {
        (phase == .thinking || phase == .working) ? Color.blue : Color.pink
    }

    private var accessibilityText: Text {
        switch phase {
        case .listening: Text("Hört zu")
        case .thinking, .working, .connecting: Text("Orchestrator denkt")
        case .speaking: Text("Orchestrator spricht")
        case .idle: Text("Bereit")
        case .muted: Text("Mikrofon stumm")
        case .closing: Text("Gespräch wird beendet")
        case let .failed(message): Text(message)
        }
    }
}

/// Mesh-gradient core with depth: inner control points drift, the whole mesh slowly turns,
/// a dark rim and a soft highlight make it read as a sphere.
private struct Core: View {
    let elapsed: Double

    private static let colors: [Color] = [
        Color(red: 0.12, green: 0.1, blue: 0.35), Color(red: 0.45, green: 0.15, blue: 0.6),
        Color(red: 0.2, green: 0.35, blue: 0.95), Color(red: 0.1, green: 0.12, blue: 0.3),
        Color(red: 0.95, green: 0.3, blue: 0.45), Color.pink,
        Color(red: 0.3, green: 0.55, blue: 1.0), Color(red: 0.55, green: 0.2, blue: 0.7),
        Color(red: 0.15, green: 0.4, blue: 0.9), Color.teal,
        Color(red: 1.0, green: 0.5, blue: 0.4), Color(red: 0.35, green: 0.15, blue: 0.55),
        Color(red: 0.08, green: 0.1, blue: 0.28), Color(red: 0.4, green: 0.2, blue: 0.7),
        Color(red: 0.9, green: 0.35, blue: 0.5), Color(red: 0.1, green: 0.1, blue: 0.3),
    ]

    var body: some View {
        let points = (0 ..< 16).map { index -> SIMD2<Float> in
            let row = index / 4, column = index % 4
            var x = Float(column) / 3, y = Float(row) / 3
            if (1 ... 2).contains(row), (1 ... 2).contains(column) {
                let seed = Double(index) * 1.9
                x += Float(sin(elapsed * 0.9 + seed) * 0.14)
                y += Float(cos(elapsed * 0.7 + seed * 1.3) * 0.14)
            }
            return SIMD2(x, y)
        }
        MeshGradient(width: 4, height: 4, points: points, colors: Self.colors)
            .rotationEffect(.radians(elapsed * 0.35))
            .scaleEffect(1.3)
            .clipShape(Circle())
            .overlay(Circle().fill(RadialGradient(
                colors: [.clear, .black.opacity(0.5)],
                center: .center,
                startRadius: 20,
                endRadius: 150,
            )))
            .overlay(Circle().fill(RadialGradient(
                colors: [.white.opacity(0.35), .clear],
                center: UnitPoint(x: 0.35, y: 0.28),
                startRadius: 0,
                endRadius: 70,
            )))
            .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 1))
    }
}

/// Thin rings: while listening they follow the voice, while speaking they travel outward.
private struct Rings: View {
    let phase: VoiceConversationController.Phase
    let time: Double
    let base: CGFloat
    let level: Double

    var body: some View {
        ZStack {
            switch phase {
            case .speaking:
                ForEach(0 ..< 3, id: \.self) { ring in
                    let progress = (time * 0.55 + Double(ring) / 3).truncatingRemainder(dividingBy: 1)
                    Circle()
                        .stroke(ring == 1 ? Color.blue : Color.pink, lineWidth: 1.2)
                        .frame(width: base * (1.05 + progress * 0.75), height: base * (1.05 + progress * 0.75))
                        .opacity(0.55 * (1 - progress))
                }
            case .listening:
                ForEach(0 ..< 2, id: \.self) { ring in
                    Circle()
                        .stroke(Color.pink.opacity(0.35 - Double(ring) * 0.12), lineWidth: 1)
                        .frame(
                            width: base * (1.12 + level * (0.35 + Double(ring) * 0.25)),
                            height: base * (1.12 + level * (0.35 + Double(ring) * 0.25)),
                        )
                }
            default:
                EmptyView()
            }
        }
    }
}

private struct Orbiters: View {
    let time: Double
    let radius: CGFloat

    var body: some View {
        ZStack {
            ForEach(0 ..< 2, id: \.self) { index in
                let angle = time * 1.4 + Double(index) * .pi
                Circle()
                    .fill(index == 0 ? Color.pink : Color.teal)
                    .frame(width: 8, height: 8)
                    .offset(x: cos(angle) * radius, y: sin(angle) * radius * 0.35)
            }
        }
    }
}
