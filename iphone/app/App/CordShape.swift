import Foundation

/// 첫 화면의 줄. 이쪽 끝은 묶여 있고, 태블릿과 이어질수록 태블릿 쪽으로 땋여 간다.
/// 켠 뒤에 막히면 막힌 자리에서 한 가닥이 빠져 내려온다.
enum Cord: CaseIterable {
    /// 풀려 있다.
    case loose
    /// 이쪽은 다 되었고 태블릿을 기다린다.
    case ready
    /// 이 iPhone에서 막혔고 태블릿은 와 있지 않다.
    case stuck
    /// 이 iPhone에서 막혔고 태블릿은 와 있다.
    case stuckWithTablet
    /// 태블릿에 코드를 넣는 일만 남았다.
    case code
    /// 다 이어져 화면 밖으로 나간다.
    case whole
}

/// 줄이 놓인 모습. 움직이는 동안에는 두 모습 사이의 값이다.
struct CordPose {
    /// 묶인 끝에서 어디까지 땋여 있는지. 1보다 크면 화면 밖까지다.
    var front: CGFloat
    /// 땋인 물결이 밀린 정도.
    var phase = CordShape.phase
    /// 한 가닥이 빠져 내려온 정도.
    var fallen: CGFloat = 0
    /// 나머지 두 가닥이 꼬여서 화면 밖의 태블릿까지 간 정도.
    var paired: CGFloat = 0
}

/// 가닥 하나.
struct CordCurve {
    var points: [CGPoint] = []
    /// 다른 가닥과 겹칠 때의 높이. 0 이상이면 위로 지나간다.
    var heights: [CGFloat] = []

    func isOver(_ step: Int) -> Bool { heights[step] >= 0 }
}

/// 가닥의 한 토막. 다른 가닥의 위로만, 또는 아래로만 지나간다.
struct CordPiece {
    let curve: CordCurve
    let range: ClosedRange<Int>
    /// 평균 높이.
    let height: CGFloat

    var line: [CGPoint] { Array(curve.points[range]) }
    /// 앞뒤의 토막과 이어지도록 한 점씩 더 간 것.
    var joined: [CGPoint] { Array(curve.points[max(0, range.lowerBound - 1)...min(curve.points.count - 1, range.upperBound + 1)]) }
    /// 이 토막에 있는 가닥의 끝. 둥글다.
    var ends: [CGPoint] { [0, curve.points.count - 1].filter(range.contains).map { curve.points[$0] } }

    private var layer: Int { height < 0 ? 0 : height < 1.5 ? 1 : 2 }
    private var middle: CGFloat { (curve.points[range.lowerBound].x + curve.points[range.upperBound].x) / 2 }

    /// 그리는 차례대로. 아래로 지나가는 것이 먼저이고 빠져 내려온 것이 마지막이다.
    /// 위로 지나가는 것은 묶인 끝에서 가까운 것부터 그린다. 한 가닥이 다른 가닥을 넘는 자리에서, 밑에 깔린 가닥은 바로 앞까지
    /// 위에 있었다. 그 토막을 나중에 그리면 틈이 메워진다. 높이는 서로 거의 같아서 차례를 정해 주지 못한다.
    static func inOrder(_ curves: [CordCurve]) -> [CordPiece] {
        var pieces: [CordPiece] = []
        for curve in curves {
            var first = 0
            let last = curve.points.count - 1
            for step in 1...last where step == last || curve.isOver(step) != curve.isOver(step - 1) {
                let height = curve.heights[first..<step].reduce(0, +) / CGFloat(step - first)
                pieces.append(CordPiece(curve: curve, range: first...step, height: height))
                first = step
            }
        }
        return pieces.sorted { one, other in
            guard one.layer == other.layer else { return one.layer < other.layer }
            return one.layer == 1 ? one.middle < other.middle : one.height < other.height
        }
    }
}

/// 줄의 모양. width는 화면 끝까지의 폭, middle은 줄이 놓이는 높이, beyond는 풀린 끝이 들어가지 않는 오른쪽 폭이다.
struct CordShape: Equatable {
    static let thickness: CGFloat = 9.5
    /// 겹치는 자리에서 아래 가닥과 떨어진 틈.
    static let gap: CGFloat = 4.5
    /// 가장 벌어진 가닥까지 들어가는 높이.
    static let height: CGFloat = 84
    /// 묶인 끝이 있는 곳.
    static let start: CGFloat = 34

    private static let swing: CGFloat = 12
    private static let wave: CGFloat = 84
    /// 묶은 자리에서 가닥이 모이는 정도.
    private static let tied: CGFloat = 0.66
    private static let turn = CGFloat.pi * 2
    /// 묶인 끝에서 이 iPhone의 일이 막힌 자리까지. 빠진 가닥이 끄기를 지나 할 일 버튼 위로 내려온다.
    /// 폭의 몫으로 두면 가로 화면에서는 그 버튼을 지나 내려온다. 116을 넘으면 묶은 띠 옆에 겹치고 남은 부스러기가 보인다.
    private static let here: CGFloat = 114
    /// 땋인 무늬는 이만큼마다 위아래만 뒤집혀 되풀이된다.
    private static let weave = wave / 6
    /// here에서 가닥이 위, 가운데, 아래 차례로 갈라지는 물결.
    static let phase = 1 / 3 - here / wave
    /// 빠진 가닥은 물결의 가장 낮은 곳까지 나아간 뒤, 둥글게 돌아 곧게 내려온다.
    private static let ahead: CGFloat = 7, bend: CGFloat = 16, fallen = ahead + bend * turn / 4 + 9

    var width: CGFloat
    var middle: CGFloat
    var beyond: CGFloat = 0

    private var natural: CGFloat { max(1, width - beyond - 33 - Self.start) }

    /// 줄 끝을 가로질러 묶은 띠의 가운데 선.
    var band: (from: CGPoint, to: CGPoint) {
        let reach = Self.swing * Self.tied + 1
        return (CGPoint(x: Self.start, y: middle - reach), CGPoint(x: Self.start, y: middle + reach))
    }

    /// 땋인 자리가 화면 밖으로 나가는 front.
    var edge: CGFloat { (width - Self.start) / natural }

    /// 다 움직인 뒤의 모습. 물결은 풀린 가닥이 위, 가운데, 아래 차례로 갈라지는 자리 가운데 phase에서 가장 가까운 곳에 놓는다.
    /// 갈라지는 자리는 here에서 무늬의 간격만큼씩만 옮긴다. 그러면 묶인 끝의 모습이 늘 같다.
    /// 다 이어지면 갈라지는 자리가 없으므로 그 간격마다 놓을 수 있다.
    func pose(_ cord: Cord, near phase: CGFloat) -> CordPose {
        let here = Self.here / natural
        var pose: CordPose
        switch cord {
        case .loose: pose = CordPose(front: here - Self.wave / natural)
        case .ready: pose = CordPose(front: here)
        case .stuck: pose = CordPose(front: here, fallen: 1)
        case .stuckWithTablet: pose = CordPose(front: here, fallen: 1, paired: 1)
        case .code:
            let weave = Self.weave / natural
            pose = CordPose(front: here + ((0.8 - here) / weave).rounded() * weave, fallen: 1, paired: 1)
        case .whole: pose = CordPose(front: 1.25)
        }
        let off = (cord == .whole ? Self.phase : 1 / 3 - pose.front * natural / Self.wave) - phase
        let step = cord == .whole ? Self.weave / Self.wave : 1
        pose.phase = phase + off - (off / step).rounded() * step
        return pose
    }

    func curves(_ pose: CordPose) -> [CordCurve] {
        // 다 이어지면 화면 밖까지 간다.
        let outside = width + 67 - Self.start
        let length = Self.mix(natural, outside, Self.ease((pose.front - 0.8) / 0.4)), split = pose.front * natural
        let shrink = min(1, max(0, (pose.front - 0.9) / 0.2)), ends: [CGFloat] = [0.95, 0.8, 0.88]
        let steps = max(180, Int(length / 2))
        return (0..<3).map { strand in
            func angle(_ distance: CGFloat) -> CGFloat { Self.turn * (CGFloat(strand) / 3 - distance / Self.wave - pose.phase) }
            func wave(_ past: CGFloat) -> CGFloat { Self.swing * sin(angle(split + past)) }
            // 갈라진 자리부터의 길이.
            let loose = max(0, length - split) * Self.mix(ends[strand], 1, shrink)
            let tail = strand == 2 ? Self.mix(loose, Self.fallen, pose.fallen) : Self.mix(loose, max(loose, outside - split), pose.paired)
            var curve = CordCurve()
            for step in 0...steps {
                let distance = (split + tail) * CGFloat(step) / CGFloat(steps), past = distance - split
                var x = distance, y = Self.swing * sin(angle(distance)), height = sin(2 * angle(distance))
                if past > 0 && tail > 0 {
                    // 빠지는 가닥은 풀려 있던 자리의 점이 내려올 자리의 같은 몫의 점으로 옮겨 간다.
                    let before = strand == 2 ? past / tail * loose : past, after = past / tail * Self.fallen
                    let parted = Self.ease(before / 34), leaving = Self.ease(after / 14)
                    let fall = Self.fall(after), twist = Self.twist(strand, past)
                    y = Self.mix(wave(before), Self.fan(strand, before, before / length), parted)
                    if strand == 2 {
                        x = split + Self.mix(before, fall.x, pose.fallen)
                        y = Self.mix(y, Self.mix(wave(after), fall.y, leaving), pose.fallen)
                    } else {
                        y = Self.mix(y, Self.mix(wave(past), twist.y, Self.ease(past / 16)), pose.paired)
                    }
                    if strand == 2 && pose.fallen > 0.3 {
                        if leaving >= 0.5 { height = 3 }
                    } else if strand != 2 && pose.paired > 0.85 {
                        if past >= 1 { height = twist.height }
                    } else if parted >= 0.4 {
                        // 덜 꼬인 동안에는 한 가닥이 늘 위에 있다. 맞닿기만 한 자리에서 위아래를 바꾸면 그 자리가 잘려 보인다.
                        height = before < 70 || pose.paired > 0 ? (strand == 1 ? -1 : 0.5) : -2 - CGFloat(strand) * 0.1
                    }
                }
                let tied = Self.mix(Self.tied, 1, Self.ease(distance / 30))
                curve.points.append(CGPoint(x: Self.start + x, y: middle + y * tied))
                curve.heights.append(height)
            }
            return curve
        }
    }

    /// 빠져 내려온 가닥이 갈라진 자리에서 past만큼 간 곳.
    private static func fall(_ past: CGFloat) -> CGPoint {
        let bent = min(turn / 4, max(0, past - ahead) / bend)
        let straight = max(0, past - ahead - bend * turn / 4)
        return CGPoint(x: min(past, ahead) + bend * sin(bent), y: swing + bend * (1 - cos(bent)) + straight)
    }

    /// 둘만 남은 가닥이 서로 꼬이는 모양.
    private static func twist(_ strand: Int, _ past: CGFloat) -> (y: CGFloat, height: CGFloat) {
        let angle = turn * ((past - 12) / 60 + 0.25), side: CGFloat = strand == 0 ? 1 : -1
        return (y: -side * 8.5 * cos(angle), height: side * sin(angle))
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

/// 줄이 땋이거나 풀리는 동안의 모습.
final class CordMotion {
    static let duration: TimeInterval = 0.56

    private var cord: Cord
    private var from = CordPose(front: 0)
    private var phase = CordPose(front: 0).phase
    private var started = Date.distantPast

    init(_ cord: Cord) {
        self.cord = cord
    }

    func move(to next: Cord, in shape: CordShape, at now: Date) {
        guard cord != next else { return }
        from = pose(in: shape, at: now)
        let goal = shape.pose(next, near: from.phase)
        if from.front >= shape.edge {
            // 화면 밖에 있던 만큼은 기다리지 않는다. 갈라진 자리는 보이지 않으므로 새 모습으로 바꿔서 들여온다.
            from = CordPose(front: shape.edge, phase: from.phase, fallen: goal.fallen, paired: goal.paired)
        }
        phase = goal.phase
        cord = next
        started = now
    }

    func curves(in shape: CordShape, at now: Date) -> [CordCurve] {
        shape.curves(pose(in: shape, at: now))
    }

    private func pose(in shape: CordShape, at now: Date) -> CordPose {
        let share = min(1, max(0, now.timeIntervalSince(started) / Self.duration))
        var goal = shape.pose(cord, near: phase)
        if cord == .whole {
            // 빠진 가닥은 다시 땋이는 자리와 함께 화면 밖으로 밀려난다.
            goal.fallen = from.fallen
            goal.paired = from.paired
        }
        guard share < 1 else { return goal }
        let slowing = 1 - pow(1 - share, 3), pace = goal.front < from.front ? slowing : CordShape.ease(share)
        return CordPose(front: CordShape.mix(from.front, goal.front, pace), phase: CordShape.mix(from.phase, goal.phase, slowing),
                        fallen: CordShape.mix(from.fallen, goal.fallen, slowing), paired: CordShape.mix(from.paired, goal.paired, slowing))
    }
}
