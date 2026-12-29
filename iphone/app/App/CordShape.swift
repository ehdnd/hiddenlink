import Foundation

/// 첫 화면의 줄. 이쪽 끝은 묶여 있고, 태블릿과 이어질수록 태블릿 쪽으로 땋여 간다.
enum Cord: CaseIterable {
    /// 풀려 있다.
    case loose
    /// 이쪽은 다 되었고 태블릿을 기다린다.
    case half
    /// 거의 다 되었는데 하나가 남았다.
    case most
    /// 다 이어져 화면 밖으로 나간다.
    case whole

    /// 묶인 끝에서 어디까지 땋여 있는지. 1보다 크면 화면 밖까지다.
    var front: CGFloat {
        switch self {
        case .loose: return 0.1
        case .half: return 0.6
        case .most: return 0.8
        case .whole: return 1.25
        }
    }
}

/// 가닥 하나.
struct CordCurve: Equatable {
    /// 겹칠 때 놓이는 자리. 뒤의 것이 위에 온다.
    enum Layer: Int, Comparable {
        case under, over, knot
        static func < (left: Layer, right: Layer) -> Bool { left.rawValue < right.rawValue }
    }

    var points: [CGPoint] = []
    /// 0보다 크면 다른 가닥의 위로 지나간다.
    var heights: [CGFloat] = []

    func layer(_ step: Int) -> Layer {
        heights[step] > 5 ? .knot : heights[step] >= 0 ? .over : .under
    }
}

/// 줄의 모양. width는 화면의 폭, middle은 줄이 놓이는 높이다.
struct CordShape: Equatable {
    static let thickness: CGFloat = 9.5
    /// 겹치는 자리에서 아래 가닥과 떨어진 틈.
    static let gap: CGFloat = 4.5
    /// 가장 벌어진 가닥까지 들어가는 높이.
    static let height: CGFloat = 78
    /// 묶인 끝이 있는 곳.
    static let start: CGFloat = 34

    private static let swing: CGFloat = 12
    private static let wave: CGFloat = 84
    private static let turn = CGFloat.pi * 2

    var width: CGFloat
    var middle: CGFloat

    private var natural: CGFloat { max(1, width - 33 - Self.start) }

    /// 매듭의 가운데 선.
    var knot: (from: CGPoint, to: CGPoint) {
        (CGPoint(x: Self.start + 10, y: middle), CGPoint(x: Self.start + 15, y: middle))
    }

    /// front까지 땋았을 때 풀린 가닥이 위, 가운데, 아래 차례로 갈라지는 위상. 그런 것 가운데 phase에 가장 가깝다.
    func phase(front: CGFloat, near phase: CGFloat) -> CGFloat {
        guard front <= 1 else { return phase }
        let off = 1 / 3 + front * natural / Self.wave - phase
        return phase + off - off.rounded()
    }

    func curves(front: CGFloat, phase: CGFloat) -> [CordCurve] {
        // 다 이어지면 화면 밖까지 간다.
        let length = Self.mix(natural, width + 67 - Self.start, Self.ease((front - 0.8) / 0.4))
        let split = front * natural / length
        let shrink = min(1, max(0, (front - 0.9) / 0.2)), ends: [CGFloat] = [0.95, 0.8, 0.88]
        let steps = max(180, Int(length / 2))
        return (0..<3).map { strand in
            var curve = CordCurve()
            for step in 0...steps {
                let at = CGFloat(step) / CGFloat(steps)
                let along = at > split ? split + (at - split) * Self.mix(ends[strand], 1, shrink) : at
                let distance = along * length, past = max(0, along - split)
                let parted = Self.ease(past * length / 34), tied = Self.ease(distance / 24)
                let angle = Self.turn * (distance / Self.wave - phase + CGFloat(strand) / 3)
                let y = Self.mix(Self.swing * sin(angle), Self.fan(strand, past * length, past), parted)
                curve.points.append(CGPoint(x: Self.start + distance, y: middle + y * tied))
                if distance < 15 {
                    curve.heights.append(9)
                } else if parted < 0.4 {
                    curve.heights.append(sin(2 * angle))
                } else {
                    curve.heights.append(past * length < 70 ? (strand == 1 ? -1 : 0.5) : -2 - CGFloat(strand) * 0.1)
                }
            }
            return curve
        }
    }

    /// 풀린 가닥이 벌어진 정도.
    private static func fan(_ strand: Int, _ distance: CGFloat, _ share: CGFloat) -> CGFloat {
        if strand == 1 { return 2.5 * sin(share * 7) * ease(distance / 40) }
        return CGFloat(strand - 1) * (11 + 6 * ease(distance / 64) + 13 * ease(share / 0.62) - 6 * sin(share * 5) * share)
    }

    static func mix(_ from: CGFloat, _ to: CGFloat, _ share: CGFloat) -> CGFloat { from + (to - from) * share }

    /// 0과 1 사이를 부드럽게 잇는다.
    static func ease(_ share: CGFloat) -> CGFloat {
        let share = min(1, max(0, share))
        return share * share * (3 - 2 * share)
    }
}

/// 줄이 땋이거나 풀리는 동안의 모양.
final class CordMotion {
    static let duration: TimeInterval = 0.56

    private var cord: Cord
    private var from: (front: CGFloat, phase: CGFloat)
    private var phase: CGFloat = 0.35
    private var started = Date.distantPast

    init(_ cord: Cord) {
        self.cord = cord
        from = (front: cord.front, phase: 0.35)
    }

    func move(to next: Cord, in shape: CordShape, at now: Date) {
        guard cord != next else { return }
        let old = state(in: shape, at: now)
        // 화면 밖에 있던 만큼은 기다리지 않고 바로 풀리기 시작한다.
        from = next.front < old.front ? (front: min(1.02, old.front), phase: old.phase) : old
        phase = shape.phase(front: next.front, near: old.phase)
        cord = next
        started = now
    }

    func curves(in shape: CordShape, at now: Date) -> [CordCurve] {
        let state = state(in: shape, at: now)
        return shape.curves(front: state.front, phase: state.phase)
    }

    private func state(in shape: CordShape, at now: Date) -> (front: CGFloat, phase: CGFloat) {
        let share = min(1, max(0, now.timeIntervalSince(started) / Self.duration))
        let goal = shape.phase(front: cord.front, near: phase)
        guard share < 1 else { return (front: cord.front, phase: goal) }
        let slowing = 1 - pow(1 - share, 3)
        let pace = cord.front < from.front ? slowing : CordShape.ease(share)
        return (front: CordShape.mix(from.front, cord.front, pace), phase: CordShape.mix(from.phase, goal, slowing))
    }
}
