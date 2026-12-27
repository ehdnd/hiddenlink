import Foundation

/// 탭에 입력하는 여섯 자리 숫자.
enum PairingCode {
    static func generate() -> String {
        String(format: "%06d", Int.random(in: 0...999_999))
    }

    static func isValid(_ code: String) -> Bool {
        code.utf8.count == 6 && code.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
    }
}
