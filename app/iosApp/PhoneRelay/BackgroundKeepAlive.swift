import AVFoundation
import UIKit

/// Keeps PhoneRelay running while it is in the background and the BLE link is
/// down or un-attested. iOS suspends normal timers after a few seconds in the
/// background, which left a pending CoreBluetooth connect with no retry after
/// the overnight disconnects. While this keep-alive is active, the app's
/// existing `audio` background mode keeps the process (and its reconnect
/// timers) alive so the 20 s connect timeout and exponential backoff continue
/// until Digit is reachable again.
///
/// It is only active while the BLE link needs recovery in the background. Once
/// the link is ready and attested it stops, so it does not run all night while
/// the connection is healthy. Call audio takes priority: the keep-alive never
/// touches the audio session while a relay call is active.
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var active = false
    private var needed = false
    private var callAudioActive = false
    private var reason = ""

    private init() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(audioInterrupted(_:)),
                       name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(mediaServicesReset),
                       name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    }

    /// Called by RelayLinkManager whenever the background BLE recovery state
    /// changes (link down, connection attempt pending, or link ready+attested).
    func setNeeded(_ value: Bool, reason: String) {
        needed = value
        if value {
            self.reason = reason
            startIfPossible(reason: reason)
        } else {
            stop(reason: reason)
        }
    }

    /// Relay call audio owns the AVAudioSession; never reconfigure it mid-call.
    func setCallAudioActive(_ value: Bool) {
        callAudioActive = value
        if value {
            stop(reason: "call-audio")
        } else if needed {
            startIfPossible(reason: "call-audio-ended")
        }
    }

    private var isBackground: Bool {
        UIApplication.shared.applicationState == .background
    }

    private func startIfPossible(reason: String) {
        guard needed, !callAudioActive, isBackground else { return }
        if active, player?.isPlaying == true { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let p = try AVAudioPlayer(data: Self.silentWAV())
            p.numberOfLoops = -1
            p.volume = 1.0
            p.prepareToPlay()
            guard p.play() else {
                prbleLog("bg.keepalive start failed reason=\(reason) (play=false)")
                return
            }
            player = p
            active = true
            prbleLog("bg.keepalive start reason=\(reason)")
            startTick()
        } catch {
            prbleLog("bg.keepalive start failed reason=\(reason) \(error.localizedDescription)")
        }
    }

    private func stop(reason: String) {
        let wasActive = active || player != nil || timer != nil
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        active = false
        if wasActive {
            prbleLog("bg.keepalive stop reason=\(reason)")
            if !callAudioActive, AVAudioSession.sharedInstance().category == .playback {
                try? AVAudioSession.sharedInstance().setActive(
                    false, options: [.notifyOthersOnDeactivation]
                )
            }
        }
    }

    private func startTick() {
        timer?.invalidate()
        let t = Timer(timeInterval: 600, repeats: true) { [weak self] _ in
            guard let self, self.active else { return }
            prbleLog("bg.keepalive alive ready=\(RelayLinkManager.shared.isReady) "
                     + "attested=\(RelayLinkManager.shared.isAttested)")
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @objc private func audioInterrupted(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if type == .began {
            if active {
                prbleLog("bg.keepalive interrupted")
            }
        } else if type == .ended, needed, !callAudioActive, isBackground {
            // The system paused/stopped our silent player; rebuild it if the
            // BLE link still needs recovery.
            player = nil
            active = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.startIfPossible(reason: "interruption-ended")
            }
        }
    }

    @objc private func mediaServicesReset() {
        guard active else { return }
        player = nil
        active = false
        if needed, !callAudioActive, isBackground {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.startIfPossible(reason: "audio-reset")
            }
        }
    }

    /// One second of mono 16-bit silence. Played on a loop as an inaudible
    /// keep-alive under the app's `audio` background mode.
    private static func silentWAV(seconds: Double = 1.0, sampleRate: Int = 44100) -> Data {
        let frames = Int(Double(sampleRate) * seconds)
        let dataSize = frames * 2
        var d = Data()
        func appendLE32(_ value: UInt32) {
            var x = value.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        func appendLE16(_ value: UInt16) {
            var x = value.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        d.append(contentsOf: Array("RIFF".utf8))
        appendLE32(UInt32(36 + dataSize))
        d.append(contentsOf: Array("WAVEfmt ".utf8))
        appendLE32(16)
        appendLE16(1)                         // PCM
        appendLE16(1)                         // mono
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(sampleRate * 2))    // byte rate
        appendLE16(2)                         // block align
        appendLE16(16)                        // bits per sample
        d.append(contentsOf: Array("data".utf8))
        appendLE32(UInt32(dataSize))
        d.append(Data(count: dataSize))
        return d
    }
}
