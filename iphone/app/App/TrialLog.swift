import Foundation

/// 에어드롭 통로의 시험 기록. 앱이 끝나도 남게 파일에 적는다.
/// 사람이 복사해 남에게 보내므로 주소, 기기 이름, 코드, 접속한 곳은 적지 않는다.
struct TrialLog {
    static let limit = 200_000
    /// 넘쳐도 남기는 첫머리. 통로가 처음에 어떻게 열렸는지는 나중에 다시 알아낼 수 없다.
    static let head = 20_000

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

    /// 너무 길어지면 가운데를 버린다. 적지 못해도 앱은 그대로 돌아야 한다.
    func add(_ line: String, at time: Date = Date()) {
        if !exists { try? Data().write(to: file) }
        guard let handle = try? FileHandle(forUpdating: file) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\(clock.string(from: time)) \(line)\n".utf8))
            guard try handle.offset() > Self.limit else { return }
            let all = try Data(contentsOf: file)
            let head = all[..<Self.afterLine(at: Self.head, in: all)], tail = all[Self.afterLine(at: all.count / 2, in: all)...]
            try (head + Data("…… 기록이 길어져 가운데를 지움\n".utf8) + tail).write(to: file, options: .atomic)
        } catch {}
    }

    /// index가 들어 있는 줄이 끝난 바로 다음 자리.
    private static func afterLine(at index: Int, in all: Data) -> Int {
        all[index...].firstIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? all.count
    }
}
