import Foundation

/// 에어드롭 통로로 이을 탭. 탭 앱이 보여 주는 QR 코드에 적힌 것이 전부다.
struct PairedTablet: Equatable {
    private static let prefix = "hiddenlink://tab?k="

    /// 탭이 가진 공개 키의 SHA-256.
    let pin: Data
    /// 이 QR 코드를 본 iPhone이라는 것을 탭에 보여 주는 값.
    let secret: Data

    init?(_ text: String) {
        let base64 = text.dropFirst(Self.prefix.count)
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let key = Data(base64Encoded: base64 + "=="), key.count == 64 else { return nil }
        pin = Data(key.prefix(32))
        secret = Data(key.suffix(32))
        guard self.text == text else { return nil }
    }

    /// QR 코드의 글자. 저장할 때도 이대로 적는다.
    var text: String {
        Self.prefix + (pin + secret).base64EncodedString().dropLast(2)
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }
}
