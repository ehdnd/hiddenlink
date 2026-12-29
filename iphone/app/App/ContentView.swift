import SwiftUI

/// 첫 화면. 상태와 지금 할 일만 있다. 나머지는 설정에 있다.
/// 상태가 바뀌어도 글, 줄, 버튼의 자리는 그대로다.
struct ContentView: View {
    @ObservedObject var model: AppModel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 34
    @State private var showsSettings = false

    private static let margin: CGFloat = 28

    var body: some View {
        let glance = model.glance
        GeometryReader { geometry in
            // 가로로 눕혀도 줄은 안전 영역을 지나 화면 끝까지 간다. 글과 버튼은 안에 둔다.
            let sides = EdgeInsets(top: 0, leading: geometry.safeAreaInsets.leading + Self.margin,
                                   bottom: 0, trailing: geometry.safeAreaInsets.trailing + Self.margin)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    text(glance)
                        .padding(sides)
                        .padding(.top, 48)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height * 0.37, alignment: .bottomLeading)
                    CordView(cord: glance.cord, beyond: geometry.safeAreaInsets.trailing)
                        .padding(.leading, geometry.safeAreaInsets.leading)
                    buttons(glance)
                        .padding(sides)
                        .padding(.bottom, 24)
                }
                .animation(.easeOut(duration: 0.2), value: glance)
            }
            .ignoresSafeArea(edges: .horizontal)
        }
        .foregroundStyle(ink)
        .overlay(alignment: .topTrailing) { settingsButton }
        .background(Tone.ground(colorScheme).color.ignoresSafeArea())
        .sheet(isPresented: $showsSettings) { SettingsView(model: model) }
        .onAppear {
            model.restore()
            showsSettings = model.isChecking || model.showsSettingsFirst
        }
    }

    private func text(_ glance: Glance) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if glance.showsCode {
                Text(verbatim: "\(model.code.prefix(3)) \(model.code.suffix(3))")
                    .font(.system(size: codeSize, weight: .medium))
                    .monospacedDigit()
                    .kerning(0.7)
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                    .accessibilityLabel(model.code.map { String($0) }.joined(separator: " "))
            } else {
                Text(glance.title)
                    .font(.title3.weight(.semibold))
            }
            if let detail = glance.detail {
                Text(detail)
                    .foregroundStyle(quiet)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func buttons(_ glance: Glance) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { buttonList(glance) }
            VStack(alignment: .leading, spacing: 8) { buttonList(glance) }
        }
    }

    private func buttonList(_ glance: Glance) -> some View {
        ForEach(glance.actions, id: \.self) { action in
            Button(action.title) { perform(action) }
                .buttonStyle(CordButton(rank: rank(of: action)))
        }
    }

    private func rank(of action: Glance.Action) -> CordButton.Rank {
        switch action {
        case .turnOff: return .quiet
        case .useCable, .useWifiOnly: return .text
        case .turnOn, .openSettings, .makeNewCode, .check: return .main
        }
    }

    private var settingsButton: some View {
        Button { showsSettings = true } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 19))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .foregroundStyle(ink)
        .accessibilityLabel("설정")
        .padding(.horizontal, 14)
    }

    private func perform(_ action: Glance.Action) {
        switch action {
        case .turnOn: model.isSwitchedOn = true
        case .turnOff: model.isSwitchedOn = false
        case .openSettings:
            if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
        case .makeNewCode: model.makeNewCode()
        case .check:
            showsSettings = true
            model.check()
        case .useCable: model.acceptsTethering = true
        case .useWifiOnly: model.acceptsTethering = false
        }
    }

    private var ink: Color { Tone.ink(colorScheme).color }
    /// 바탕과의 대비가 5:1을 넘는 가장 옅은 글자색.
    private var quiet: Color { Tone.ground(colorScheme).mixed(with: Tone.ink(colorScheme), 0.72).color }
}

/// 둥근 버튼.
private struct CordButton: ButtonStyle {
    enum Rank {
        /// 지금 할 일.
        case main
        /// 끄기처럼 늘 있는 것.
        case quiet
        /// 다른 길.
        case text
    }

    let rank: Rank

    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        let ground = Tone.ground(colorScheme), ink = Tone.ink(colorScheme)
        configuration.label
            .font(.callout.weight(.medium))
            .underline(rank == .text, color: ground.mixed(with: ink, 0.3).color)
            .multilineTextAlignment(.leading)
            .foregroundStyle(rank == .main ? ground.color : ink.color)
            .padding(.horizontal, rank == .text ? 12 : 22)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(background(ground, ink), in: Capsule())
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }

    private func background(_ ground: Tone, _ ink: Tone) -> Color {
        switch rank {
        case .main: return ink.color
        case .quiet: return ground.mixed(with: ink, 0.08).color
        case .text: return .clear
        }
    }
}
