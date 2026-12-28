import UIKit

/// 작은 파일을 보내려는 것처럼 시스템의 공유 창을 연다. 거기서 AirDrop을 고르면 iPhone이 가까운 기기와 잇는 무선을 켠다.
@MainActor
final class AirDropWindow {
    private static let file = FileManager.default.temporaryDirectory.appendingPathComponent("히든링크.txt")

    /// 창을 띄운 화면.
    private weak var presenter: UIViewController?

    var isOpen: Bool { presenter?.presentedViewController is UIActivityViewController }

    /// 시스템이 창을 띄우기까지 몇 초가 걸리기도 한다. 정말 떴을 때와 닫혔을 때 알려 준다.
    func open(onOpen: @escaping @MainActor () -> Void, onClose: @escaping @MainActor () -> Void) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard !isOpen, var top = scenes.compactMap(\.keyWindow).first?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        try? Data("탭과 연결하려고 연 창에서 보낸 파일입니다. 지워도 됩니다.\n".utf8).write(to: Self.file)
        presenter = top
        top.present(UIActivityViewController(activityItems: [Self.file], applicationActivities: nil), animated: true) { [weak self] in
            onOpen()
            // 시스템은 창이 닫힐 때를 빠짐없이 알려 주지 않고, 닫히지 않았는데 알려 주기도 한다. 그래서 1초마다 본다.
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
                MainActor.assumeIsolated {
                    if self?.isOpen == true { return }
                    timer.invalidate()
                    onClose()
                }
            }
        }
    }

    /// AirDrop을 골라 그 위에 뜬 창까지 함께 닫고 나서 next를 부른다.
    func close(then next: @escaping () -> Void = {}) {
        guard let presenter, isOpen else { return next() }
        presenter.dismiss(animated: true, completion: next)
    }
}
