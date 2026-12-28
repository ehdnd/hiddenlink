import Foundation

/// 에어드롭 통로의 시험 기록. 앱이 끝나도 남게 파일에 적는다.
/// 사람이 복사해 남에게 보내므로 주소, 기기 이름, 코드, 접속한 곳은 적지 않는다.
struct TrialLog {
    static let limit = 200_000

    private let file: URL
    private let clock: DateFormatter = {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm:ss"
        return clock
    }()

    init(file: URL) {
        self.file = file
    }

    var exists: Bool { FileManager.default.fileExists(atPath: file.path) }

    var text: String {
        String(decoding: (try? Data(contentsOf: file)) ?? Data(), as: UTF8.self)
    }

    /// 너무 길어지면 오래된 절반을 버린다. 적지 못해도 앱은 그대로 돌아야 한다.
    func add(_ line: String, at time: Date = Date()) {
        if !exists { try? Data().write(to: file) }
        guard let handle = try? FileHandle(forUpdating: file) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\(clock.string(from: time)) \(line)\n".utf8))
            let length = try handle.offset()
            guard length > Self.limit else { return }
            try handle.seek(toOffset: length - UInt64(Self.limit / 2))
            let half = try handle.readToEnd() ?? Data()
            let cut = half.firstIndex(of: UInt8(ascii: "\n")).map { half.index(after: $0) } ?? half.startIndex
            try half[cut...].write(to: file, options: .atomic)
        } catch {}
    }
}
