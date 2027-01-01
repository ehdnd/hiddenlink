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
        let radius = CordShape.thickness / 2
        for piece in CordPiece.inOrder(curves) {
            if piece.height > 0 {
                context.stroke(Path { $0.addLines(piece.line) }, with: ground,
                               style: StrokeStyle(lineWidth: CordShape.thickness + CordShape.gap, lineJoin: .round))
            }
            context.stroke(Path { $0.addLines(piece.joined) }, with: ink,
                           style: StrokeStyle(lineWidth: CordShape.thickness, lineJoin: .round))
            for end in piece.ends {
                context.fill(Path(ellipseIn: CGRect(x: end.x - radius, y: end.y - radius, width: radius * 2, height: radius * 2)),
                             with: ink)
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
