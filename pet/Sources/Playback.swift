import AppKit
import CoreAudio

/// A player window, system sounds and even an open audio stream do not prove playback.
/// Keep only a short-lived state transition and the process that sent it.
struct PlaybackSignal {
    private var pid: pid_t?
    private var started = Date.distantPast

    mutating func update(state: String?, pid: pid_t?, now: Date) {
        self.pid = state == "Playing" ? pid : nil
        started = now
    }

    func confirmed(pid: pid_t, now: Date, hasOutput: () -> Bool) -> Bool {
        self.pid == pid && (0..<600).contains(now.timeIntervalSince(started)) && hasOutput()
    }
}

final class PlayerActivity {
    private static let players = [
        "com.apple.Music": "com.apple.Music.playerInfo",
        "com.spotify.client": "com.spotify.client.PlaybackStateChanged"
    ]
    private var signals: [String: PlaybackSignal] = [:]
    private var observers: [NSObjectProtocol] = []

    init() {
        for (id, name) in Self.players {
            let token = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] event in
                let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first
                self?.signals[id, default: PlaybackSignal()].update(
                    state: event.userInfo?["Player State"] as? String, pid: app?.processIdentifier, now: Date())
            }
            observers.append(token)
        }
    }

    deinit {
        for token in observers { DistributedNotificationCenter.default().removeObserver(token) }
    }

    func reset() { signals.removeAll() }

    func confirmed(_ app: NSRunningApplication?) -> Bool {
        guard let app, let id = app.bundleIdentifier, let signal = signals[id], !app.isTerminated else { return false }
        return signal.confirmed(pid: app.processIdentifier, now: Date()) {
            guard #available(macOS 14.2, *) else { return false }
            var pid = app.processIdentifier
            var process = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process) == noErr,
                  process != kAudioObjectUnknown else { return false }
            var running: UInt32 = 0
            address.mSelector = kAudioProcessPropertyIsRunningOutput
            return AudioObjectGetPropertyData(process, &address, 0, nil, &size, &running) == noErr && running == 1
        }
    }

    /// Autonomous replies can be assembled from multiple tokens or a stored routine.
    static func mentionsPlayback(_ text: String) -> Bool {
        let compact = text.filter { !$0.isWhitespace && !$0.isPunctuation }
        if compact.contains("歌"), ["听", "放", "播", "首", "歌声", "歌曲", "这歌"].contains(where: compact.contains) {
            return true
        }
        return ["音乐", "旋律", "跟着节奏", "打拍子", "耳机里", "这首", "听见了曲", "听到了曲"].contains(where: compact.contains)
    }
}
