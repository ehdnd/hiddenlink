import SwiftUI

struct CordView: View {
    let cord: Cord
    /// 오른쪽 안전 영역의 폭. 이어진 줄만 이곳을 지나간다.
    let beyond: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var motion: CordMotion
    @State private var isMoving = false
    /// motion은 참조라서 속이 바뀌어도 다시 그리지 않는다. 바뀔 때마다 이것을 올려 알린다.
    @State private var changes = 0

    init(cord: Cord, beyond: CGFloat) {
        self.cord = cord
        self.beyond = beyond
        _motion = State(initialValue: CordMotion(cord))
    }

    var body: some View {
        GeometryReader { geometry in
            let shape = CordShape(width: geometry.size.width, middle: geometry.size.height / 2, beyond: beyond)
            // 바뀔 때만 움직인다. 화면을 켜 두고 쓰는 동안 배터리를 쓰지 않는다.
            TimelineView(.animation(paused: !isMoving)) { timeline in
                Canvas { [changes] context, _ in
                    _ = changes
                    draw(motion.curves(in: shape, at: isMoving ? timeline.date : .distantFuture), shape, in: &context)
                }
            }
            .onChange(of: cord) { next in
                motion.move(to: next, in: shape, at: reducesMotion ? .distantPast : Date())
                isMoving = !reducesMotion
                changes += 1
            }
        }
        .frame(height: CordShape.height)
        .task(id: cord) {
            try? await Task.sleep(nanoseconds: UInt64((CordMotion.duration + 0.05) * 1e9))
            if !Task.isCancelled { isMoving = false }
        }
        .accessibilityHidden(true)
    }

    private func draw(_ curves: [CordCurve], _ shape: CordShape, in context: inout GraphicsContext) {
        let ground = GraphicsContext.Shading.color(Tone.ground(colorScheme).color)
        let ink = GraphicsContext.Shading.color(Tone.ink(colorScheme).color)
        // 가닥마다 위로 가는 토막과 아래로 가는 토막으로 나누어, 아래에 있는 것부터 그린다.
        var pieces: [(curve: CordCurve, range: ClosedRange<Int>, height: CGFloat)] = []
        for curve in curves {
            var first = 0
            let last = curve.points.count - 1
            for step in 1...last where step == last || curve.isOver(step) != curve.isOver(step - 1) {
                let height = curve.heights[first..<step].reduce(0, +) / CGFloat(step - first)
                pieces.append((curve, first...step, height))
                first = step
            }
        }
        for piece in pieces.sorted(by: { $0.height < $1.height }) {
            let points = piece.curve.points, last = points.count - 1
            func line(_ range: ClosedRange<Int>) -> Path { Path { $0.addLines(Array(points[range])) } }
            if piece.height > 0 {
                context.stroke(line(piece.range), with: ground,
                               style: StrokeStyle(lineWidth: CordShape.thickness + CordShape.gap, lineJoin: .round))
            }
            context.stroke(line(max(0, piece.range.lowerBound - 1)...min(last, piece.range.upperBound + 1)), with: ink,
                           style: StrokeStyle(lineWidth: CordShape.thickness, lineJoin: .round))
            for end in [0, last] where piece.range.contains(end) {
                let radius = CordShape.thickness / 2
                context.fill(Path(ellipseIn: CGRect(x: points[end].x - radius, y: points[end].y - radius,
                                                    width: CordShape.thickness, height: CordShape.thickness)), with: ink)
            }
        }
        let band = Path { $0.move(to: shape.band.from); $0.addLine(to: shape.band.to) }
        context.stroke(band, with: ground, style: StrokeStyle(lineWidth: CordShape.thickness + CordShape.gap * 2, lineCap: .round))
        context.stroke(band, with: ink, style: StrokeStyle(lineWidth: CordShape.thickness, lineCap: .round))
    }
}

/// 첫 화면의 색. 바탕과 먹색 둘뿐이고 나머지는 둘을 섞는다.
struct Tone {
    var red: CGFloat, green: CGFloat, blue: CGFloat

    static func ground(_ scheme: ColorScheme) -> Tone {
        scheme == .dark ? Tone(red: 15, green: 19, blue: 20) : Tone(red: 244, green: 246, blue: 246)
    }

    static func ink(_ scheme: ColorScheme) -> Tone {
        scheme == .dark ? Tone(red: 233, green: 237, blue: 235) : Tone(red: 28, green: 39, blue: 44)
    }

    func mixed(with other: Tone, _ share: CGFloat) -> Tone {
        Tone(red: CordShape.mix(red, other.red, share), green: CordShape.mix(green, other.green, share),
             blue: CordShape.mix(blue, other.blue, share))
    }

    var color: Color { Color(.sRGB, red: red / 255, green: green / 255, blue: blue / 255) }
}
