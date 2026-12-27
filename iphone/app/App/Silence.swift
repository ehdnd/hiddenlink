import Foundation

/// 소리 없는 1초짜리 WAV 파일. 8 kHz, 모노, 16비트.
enum Silence {
    static let wav: Data = {
        let sampleRate = 8000
        let byteCount = sampleRate * 2
        var file = Data()

        func add(_ tag: String) {
            file.append(contentsOf: tag.utf8)
        }
        func add(_ value: Int, bytes: Int) {
            for index in 0..<bytes { file.append(UInt8(truncatingIfNeeded: value >> (8 * index))) }
        }

        add("RIFF")
        add(36 + byteCount, bytes: 4)
        add("WAVE")
        add("fmt ")
        add(16, bytes: 4)
        add(1, bytes: 2)            // PCM
        add(1, bytes: 2)            // 채널 수
        add(sampleRate, bytes: 4)
        add(byteCount, bytes: 4)    // 초당 바이트
        add(2, bytes: 2)            // 표본당 바이트
        add(16, bytes: 2)           // 표본당 비트
        add("data")
        add(byteCount, bytes: 4)
        file.append(Data(count: byteCount))
        return file
    }()
}
