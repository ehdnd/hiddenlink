import UIKit

/// 작은 파일을 보내려는 것처럼 시스템의 공유 창을 연다. 거기서 AirDrop을 고르면 iPhone이 가까운 기기와 잇는 무선을 켠다.
@MainActor
final class AirDropWindow {
    private static let file = FileManager.default.temporaryDirectory.appendingPathComponent("히든링크.txt")

    private weak var sheet: UIActivityViewController?
    private var onClose: (() -> Void)?

    var isOpen: Bool { sheet?.presentingViewController != nil }

    /// 창을 띄울 수 없거나 이미 떠 있으면 false.
    func open(onClose: @escaping () -> Void) -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard !isOpen, var top = scenes.compactMap(\.keyWindow).first?.rootViewController else { return false }
        while let next = top.presentedViewController { top = next }
        try? Data("탭과 연결하려고 연 창에서 보낸 파일입니다. 지워도 됩니다.\n".utf8).write(to: Self.file)
        let sheet = UIActivityViewController(activityItems: [Self.file], applicationActivities: nil)
        sheet.completionWithItemsHandler = { [weak self] _, _, _, _ in self?.didClose() }
        self.sheet = sheet
        self.onClose = onClose
        top.present(sheet, animated: true)
        return true
    }

    /// AirDrop을 골라 그 위에 뜬 창까지 함께 닫고 나서 next를 부른다.
    func close(then next: @escaping () -> Void = {}) {
        guard let presenter = sheet?.presentingViewController else { return next() }
        presenter.dismiss(animated: true) { [weak self] in
            self?.didClose()
            next()
        }
    }

    private func didClose() {
        onClose?()
        onClose = nil
    }
}
