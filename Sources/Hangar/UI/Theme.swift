import SwiftUI

enum HG {
    static let bg = Color(red: 0.043, green: 0.047, blue: 0.055)
    static let panel = Color(red: 0.082, green: 0.089, blue: 0.102)
    static let panelHi = Color(red: 0.106, green: 0.114, blue: 0.129)
    static let well = Color.black.opacity(0.32)
    static let stroke = Color.white.opacity(0.07)
    static let strokeHi = Color.white.opacity(0.14)
    static let text = Color(red: 0.94, green: 0.93, blue: 0.90)
    static let dim = Color.white.opacity(0.52)
    static let faint = Color.white.opacity(0.28)
    static let amber = Color(red: 1.0, green: 0.71, blue: 0.17)
    static let green = Color(red: 0.32, green: 0.88, blue: 0.56)
    static let red = Color(red: 1.0, green: 0.38, blue: 0.34)
    static let blue = Color(red: 0.42, green: 0.69, blue: 1.0)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font { .system(size: size, weight: weight, design: .monospaced) }
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
}

extension RunnerSlot.State {
    var color: Color {
        switch self {
        case .busy: HG.amber
        case .idle: HG.green
        case .starting, .installing: HG.blue
        case .stopped: HG.faint
        case .error, .offline: HG.red
        }
    }
    var label: String {
        switch self {
        case .busy: "RUNNING"
        case .idle: "READY"
        case .starting: "STARTING"
        case .installing: "INSTALLING"
        case .stopped: "STOPPED"
        case .offline: "OFFLINE"
        case .error: "NOT RUNNING"
        }
    }
    var headline: String {
        switch self {
        case .busy: "Running a job"
        case .idle: "Ready for jobs"
        case .starting: "Connecting to GitHub"
        case .installing: "Installing"
        case .stopped: "Stopped"
        case .offline: "Offline on GitHub"
        case .error: "The runner does not run"
        }
    }
}

// MARK: - Building blocks

struct Stencil: View {
    let text: String
    var color: Color = HG.dim
    var size: CGFloat = 10
    init(_ text: String, color: Color = HG.dim, size: CGFloat = 10) {
        self.text = text; self.color = color; self.size = size
    }
    var body: some View {
        Text(text.uppercased()).font(HG.mono(size, .semibold)).tracking(size * 0.2).foregroundStyle(color)
    }
}

struct Panel<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(HG.panel))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(HG.stroke))
    }
}

/// The pulse comes from a clock, not from a repeatForever animation: such an animation also animates
/// the layout around it (content that flies in again and again in the menu bar window).
struct PulseDot: View {
    let color: Color
    var pulsing = false
    var size: CGFloat = 7
    var body: some View {
        ZStack {
            if pulsing {
                TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in
                    let phase = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.5) / 1.5
                    let eased = 1 - pow(1 - phase, 2)
                    Circle().fill(color.opacity(0.4))
                        .frame(width: size * 2.6, height: size * 2.6)
                        .scaleEffect(0.35 + 0.65 * eased)
                        .opacity(0.9 * (1 - eased))
                }
            }
            Circle().fill(color).frame(width: size, height: size)
                .shadow(color: color.opacity(pulsing ? 0.9 : 0), radius: 4)
        }
        .frame(width: size * 2.6, height: size * 2.6)
    }
}

struct StatusPill: View {
    let state: RunnerSlot.State
    var body: some View {
        HStack(spacing: 3) {
            PulseDot(color: state.color, pulsing: state == .busy || state == .starting || state == .installing, size: 6)
            Text(state.label).font(HG.mono(9.5, .bold)).tracking(1.3)
        }
        .foregroundStyle(state.color)
        .padding(.leading, 2).padding(.trailing, 9).padding(.vertical, 2)
        .background(Capsule().fill(state.color.opacity(0.11)))
        .overlay(Capsule().strokeBorder(state.color.opacity(0.22)))
    }
}

/// The signature element: a strip of approach lights. A light chases along it while a bay runs a job.
struct RunwayLights: View {
    let color: Color
    let active: Bool
    var dimmed = false
    var count = 18
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !active)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let head = (t * 11).truncatingRemainder(dividingBy: Double(count + 7))
            HStack(spacing: 4) {
                ForEach(0..<count, id: \.self) { i in
                    let d = head - Double(i)
                    let b = active ? ((d >= 0 && d < 6) ? 1 - d / 6 : 0) : 0
                    Capsule()
                        .fill(color.opacity(dimmed ? 0.12 : (active ? 0.16 + 0.84 * b : 0.38)))
                        .frame(height: 3)
                        .shadow(color: color.opacity(0.85 * b), radius: 4 * b)
                }
            }
        }
        .frame(height: 6)
    }
}

struct Ring: View {
    let value: Double
    let color: Color
    var line: CGFloat = 4
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.08), lineWidth: line)
            Circle()
                .trim(from: 0, to: max(0.002, min(1, value)))
                .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: color.opacity(0.5), radius: 3)
                .animation(.easeOut(duration: 0.6), value: value)
        }
    }
}

struct Sparkline: View {
    let values: [Double]
    let color: Color
    var body: some View {
        GeometryReader { g in
            let pts = values.enumerated().map { i, v in
                CGPoint(x: g.size.width * Double(i) / Double(max(1, values.count - 1)), y: g.size.height * (1 - min(1, max(0, v))))
            }
            ZStack {
                Path { p in
                    guard let f = pts.first else { return }
                    p.move(to: CGPoint(x: f.x, y: g.size.height))
                    pts.forEach { p.addLine(to: $0) }
                    p.addLine(to: CGPoint(x: g.size.width, y: g.size.height))
                    p.closeSubpath()
                }
                .fill(LinearGradient(colors: [color.opacity(0.3), color.opacity(0)], startPoint: .top, endPoint: .bottom))
                Path { p in
                    guard let f = pts.first else { return }
                    p.move(to: f)
                    pts.dropFirst().forEach { p.addLine(to: $0) }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
            }
        }
    }
}

struct HangarMark: View {
    var color: Color = HG.amber
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height, lw = max(1.6, w * 0.085)
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: lw / 2, y: h))
                    p.addLine(to: CGPoint(x: lw / 2, y: h * 0.5))
                    p.addArc(center: CGPoint(x: w / 2, y: h * 0.5), radius: w / 2 - lw / 2, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
                    p.addLine(to: CGPoint(x: w - lw / 2, y: h))
                }
                .stroke(color, style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round))
                Path { p in
                    for i in 0..<3 {
                        let y = h * (0.62 + Double(i) * 0.15)
                        p.move(to: CGPoint(x: w * 0.3, y: y))
                        p.addLine(to: CGPoint(x: w * 0.7, y: y))
                    }
                }
                .stroke(color.opacity(0.55), style: StrokeStyle(lineWidth: lw * 0.6, lineCap: .round))
            }
        }
    }
}

struct HangarBackground: View {
    var body: some View {
        ZStack {
            HG.bg
            Canvas { ctx, size in
                let step: CGFloat = 22
                var y: CGFloat = 0
                while y < size.height {
                    var x: CGFloat = 0
                    while x < size.width {
                        ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.2, height: 1.2)), with: .color(.white.opacity(0.045)))
                        x += step
                    }
                    y += step
                }
            }
            RadialGradient(colors: [HG.amber.opacity(0.07), .clear], center: .topTrailing, startRadius: 10, endRadius: 700)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Buttons and fields

struct AmberButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { AmberBody(configuration: configuration) }
    private struct AmberBody: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .font(HG.ui(13, .semibold))
                .foregroundStyle(Color.black.opacity(0.88))
                .padding(.horizontal, 18).padding(.vertical, 9)
                .background(Capsule().fill(HG.amber.opacity(configuration.isPressed ? 0.75 : 1)))
                .shadow(color: HG.amber.opacity(enabled ? 0.35 : 0), radius: 12, y: 2)
                .opacity(enabled ? 1 : 0.35)
                .contentShape(Capsule())
        }
    }
}

struct GhostButtonStyle: ButtonStyle {
    var tint: Color = HG.text
    func makeBody(configuration: Configuration) -> some View { GhostBody(configuration: configuration, tint: tint) }
    private struct GhostBody: View {
        let configuration: Configuration
        let tint: Color
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false
        var body: some View {
            configuration.label
                .font(HG.ui(12, .medium))
                .foregroundStyle(tint)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Capsule().fill(Color.white.opacity(configuration.isPressed ? 0.12 : (hover ? 0.08 : 0.04))))
                .overlay(Capsule().strokeBorder(HG.strokeHi))
                .opacity(enabled ? 1 : 0.35)
                .contentShape(Capsule())
                .onHover { hover = $0 }
        }
    }
}

struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { IconBody(configuration: configuration) }
    private struct IconBody: View {
        let configuration: Configuration
        @State private var hover = false
        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(hover ? HG.text : HG.dim)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.white.opacity(hover ? 0.08 : 0.0)))
                .contentShape(Circle())
                .onHover { hover = $0 }
        }
    }
}

struct HGField: View {
    let title: String
    @Binding var text: String
    var placeholder = ""
    var secure = false
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Stencil(title)
            Group {
                if secure { SecureField(placeholder, text: $text) } else { TextField(placeholder, text: $text) }
            }
            .textFieldStyle(.plain)
            .font(HG.mono(14))
            .foregroundStyle(HG.text)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(HG.well))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(HG.strokeHi))
        }
    }
}

struct Chip: View {
    let text: String
    var color: Color = HG.dim
    var body: some View {
        Text(text).font(HG.mono(11, .medium)).foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.1)))
            .overlay(Capsule().strokeBorder(color.opacity(0.2)))
    }
}

struct FlowRow: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > width, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
        return CGSize(width: width, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
    }
}

struct Stepper2: View {
    @Binding var value: Int
    var range: ClosedRange<Int>
    var body: some View {
        HStack(spacing: 0) {
            Button { value = max(range.lowerBound, value - 1) } label: { Image(systemName: "minus").frame(width: 34, height: 30) }
                .disabled(value <= range.lowerBound)
            Rectangle().fill(HG.strokeHi).frame(width: 1, height: 16)
            Button { value = min(range.upperBound, value + 1) } label: { Image(systemName: "plus").frame(width: 34, height: 30) }
                .disabled(value >= range.upperBound)
        }
        .buttonStyle(.plain)
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(HG.text)
        .background(Capsule().fill(Color.white.opacity(0.05)))
        .overlay(Capsule().strokeBorder(HG.strokeHi))
    }
}
