import Foundation

/// SOCKS5 응답 코드 (RFC 1928 6절).
enum SocksReply: UInt8 {
    case succeeded = 0
    case generalFailure = 1
    case notAllowed = 2
    case networkUnreachable = 3
    case hostUnreachable = 4
    case refused = 5
    case timedOut = 6
    case badCommand = 7
    case badAddressType = 8

    init(_ code: POSIXErrorCode) {
        switch code {
        case .ECONNREFUSED:
            self = .refused
        case .ETIMEDOUT:
            self = .timedOut
        case .ENETDOWN, .ENETUNREACH, .EADDRNOTAVAIL:
            self = .networkUnreachable
        case .EHOSTDOWN, .EHOSTUNREACH:
            self = .hostUnreachable
        default:
            self = .generalFailure
        }
    }

    var message: Data {
        Data([5, rawValue, 0, 1, 0, 0, 0, 0, 0, 0])
    }
}

/// 서버 쪽 SOCKS5 협상: 인사말, 사용자 이름과 코드 확인 (RFC 1929), 요청.
struct SocksHandshake {
    /// 딸린 Data는 그대로 보낼 응답이다.
    enum Action: Equatable {
        case send(Data)
        case rejectCode(Data)
        case close(Data)
        /// inFrames면 성공 응답 뒤로 FrameCodec의 꼴로 주고받는다.
        case connect(Destination, inFrames: Bool)
    }

    private enum Stage {
        case greeting, credentials, request, finished
    }

    private typealias Step = (action: Action, next: Stage)

    static let username = "tab"

    /// 인사말까지만 주고받았다. 코드를 아직 모르는 탭은 여기서 끊고 간다.
    var isWaitingForCode: Bool { stage == .credentials }

    private let isTrusted: Bool
    private let judge: ([UInt8]) -> CodeGuard.Verdict
    private var stage = Stage.greeting
    private var input = ByteBuffer()

    /// isTrusted면 이미 서로를 확인한 탭이다. 탭이 바라면 코드를 묻지 않는다.
    init(isTrusted: Bool = false, judge: @escaping ([UInt8]) -> CodeGuard.Verdict) {
        self.isTrusted = isTrusted
        self.judge = judge
    }

    mutating func feed(_ data: Data) -> [Action] {
        input.append(data)
        var actions: [Action] = []
        while let step = nextStep() {
            stage = step.next
            actions.append(step.action)
        }
        return actions
    }

    /// 요청 뒤에 응답을 기다리지 않고 미리 보내온 바이트.
    mutating func takeRemainder() -> Data {
        input.readAll()
    }

    private mutating func nextStep() -> Step? {
        switch stage {
        case .greeting:
            let isTrusted = isTrusted
            return input.attempt { Self.readGreeting(from: &$0, isTrusted: isTrusted) }
        case .credentials:
            let judge = judge
            return input.attempt { Self.readCredentials(from: &$0, judge: judge) }
        case .request:
            return input.attempt(Self.readRequest)
        case .finished:
            return nil
        }
    }

    private static func readGreeting(from input: inout ByteBuffer, isTrusted: Bool) -> Step? {
        guard let version = input.readByte() else { return nil }
        guard version == 5 else { return (.close(Data()), .finished) }
        guard let count = input.readByte(), let methods = input.readBytes(Int(count)) else { return nil }
        if isTrusted && methods.contains(0) { return (.send(Data([5, 0])), .request) }
        return methods.contains(2)
            ? (.send(Data([5, 2])), .credentials)
            : (.close(Data([5, 0xff])), .finished)
    }

    private static func readCredentials(from input: inout ByteBuffer,
                                        judge: ([UInt8]) -> CodeGuard.Verdict) -> Step? {
        guard let version = input.readByte() else { return nil }
        guard version == 1 else { return (.close(Data()), .finished) }
        guard let nameLength = input.readByte(), let name = input.readBytes(Int(nameLength)),
              let codeLength = input.readByte(), let password = input.readBytes(Int(codeLength))
        else { return nil }
        switch judge(name.elementsEqual(username.utf8) ? Array(password) : []) {
        case .right: return (.send(Data([1, 0])), .request)
        case .wrong: return (.rejectCode(Data([1, 1])), .finished)
        case .refused: return (.close(Data()), .finished)
        }
    }

    private static func readRequest(from input: inout ByteBuffer) -> Step? {
        guard let version = input.readByte() else { return nil }
        guard version == 5 else { return (.close(Data()), .finished) }
        guard let command = input.readByte(), input.readByte() != nil else { return nil }
        guard command == 1 || command == 0x81 else { return (.close(SocksReply.badCommand.message), .finished) }
        do {
            guard let destination = try AddressFormat.socks.read(from: &input) else { return nil }
            return (.connect(destination, inFrames: command == 0x81), .finished)
        } catch AddressFormat.ReadError.unknownType {
            return (.close(SocksReply.badAddressType.message), .finished)
        } catch {
            return (.close(SocksReply.generalFailure.message), .finished)
        }
    }
}
