import AVFAudio
import UIKit

/// 화면이 꺼지거나 다른 앱을 쓰는 동안에도 iOS가 서버를 멈추지 않도록 소리 없는 오디오를 계속 재생한다.
/// 다른 앱의 소리와 섞이는 방식이라 음악이나 영상은 끊기지 않는다.
@MainActor
final class KeepAlive {
    /// 재생되면 true, 통화 같은 이유로 막히면 false.
    var onChange: ((Bool) -> Void)?

    private var player: AVAudioPlayer?
    private var watchdog: Timer?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    init() {
        observe(AVAudioSession.interruptionNotification) { $0.keepPlaying() }
        observe(AVAudioSession.routeChangeNotification) { $0.keepPlaying() }
        observe(AVAudioSession.mediaServicesWereResetNotification) {
            // 이때 만들어져 있던 플레이어는 더는 쓸 수 없다.
            $0.player = nil
            $0.keepPlaying()
        }
    }

    func start() {
        // 재생이 멈췄다는 알림이 오지 않는 경우도 있으므로 주기적으로 확인한다.
        watchdog = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.keepPlaying() }
        }
        keepPlaying()
    }

    func stop() {
        watchdog?.invalidate()
        watchdog = nil
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false)
        endBackgroundTask()
        Notice.suspended.withdraw()
    }

    private func observe(_ name: Notification.Name, _ action: @escaping @MainActor (KeepAlive) -> Void) {
        _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { action(self) }
            }
        }
    }

    private func keepPlaying() {
        guard watchdog != nil, player?.isPlaying != true else { return }
        let isPlaying = resume()
        if isPlaying {
            endBackgroundTask()
            Notice.suspended.withdraw()
        } else {
            beginBackgroundTask()
        }
        onChange?(isPlaying)
    }

    private func resume() -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
            // 전화가 울리는 동안에는 끊기지 않게 한다. 실패해도 재생에는 지장이 없다.
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
            try session.setActive(true)
            let player = try self.player ?? AVAudioPlayer(data: Silence.wav)
            player.numberOfLoops = -1
            // 재생하지 못하는 플레이어는 버리고 다음에 새로 만든다.
            self.player = player.play() ? player : nil
            return self.player != nil
        } catch {
            return false
        }
    }

    /// 재생이 막히면 iOS가 곧 앱을 멈춘다. 그때까지 시간을 벌며 다시 시도한다.
    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "KeepAlive") { [weak self] in
            Notice.suspended.post(after: 1)
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
