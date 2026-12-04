import AVFoundation
import Foundation

/// Keeps Orion running while a batch moves with the iPhone locked or another app open.
///
/// iOS suspends an app about 30 seconds after it leaves the screen. An app that is playing audio
/// keeps running, so while files are moving Orion plays silence (nothing is heard, and it mixes
/// with other audio, so your music, Reels or calls are not interrupted). It stops by itself when
/// the batch is done. If iOS still stops the app (e.g. it's force-closed), the saved queue
/// continues where it was the next time Orion is opened.
final class TransferKeepAlive {
    static let shared = TransferKeepAlive()

    private var engine: AVAudioEngine?
    private var ownsSession = false
    private var observers: [NSObjectProtocol] = []

    /// `streaming`: a desktop session is open (its audio already keeps the app alive and owns the
    /// audio session, so only the silent engine is added).
    func start(streaming: Bool) {
        guard engine == nil else { return }
        let session = AVAudioSession.sharedInstance()
        if !streaming {
            do {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
                ownsSession = true
            } catch {
                Log.warn("transfer keep-alive: audio session: \(error.localizedDescription)")
            }
        }
        guard startEngine() else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self?.restart()
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            self?.restart()
        })
        Log.info("transfer: keep-alive on (continues with the screen locked)")
    }

    /// The app is leaving the screen while files move. The desktop stream's audio setting doesn't mix
    /// with other apps (opening Reels or YouTube would pause Orion and with it the transfer), so the
    /// session is switched to mixable playback and the silent engine is made sure to run.
    func secureForBackground() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            ownsSession = true
        } catch {
            Log.warn("transfer keep-alive: background audio session: \(error.localizedDescription)")
        }
        if let e = engine, e.isRunning { return }
        engine?.stop()
        engine = nil
        if startEngine() { Log.info("transfer: keep-alive restarted for the background") }
    }

    /// `streaming`: a desktop session started meanwhile; its audio keeps the session.
    func stop(streaming: Bool) {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        guard let e = engine else { return }
        e.stop()
        engine = nil
        if ownsSession && !streaming {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
        ownsSession = false
        Log.info("transfer: keep-alive off")
    }

    private func restart() {
        guard let old = engine else { return }
        old.stop()
        engine = nil
        if ownsSession { try? AVAudioSession.sharedInstance().setActive(true) }
        _ = startEngine()
    }

    private func startEngine() -> Bool {
        let e = AVAudioEngine()
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2) else { return false }
        // Writes zeros: real (silent) output, which is what keeps the app running.
        let node = AVAudioSourceNode(format: fmt) { _, _, _, abl -> OSStatus in
            for buf in UnsafeMutableAudioBufferListPointer(abl) {
                if let p = buf.mData { memset(p, 0, Int(buf.mDataByteSize)) }
            }
            return noErr
        }
        e.attach(node)
        e.connect(node, to: e.mainMixerNode, format: fmt)
        e.prepare()
        do {
            try e.start()
        } catch {
            Log.warn("transfer keep-alive: \(error.localizedDescription)")
            return false
        }
        engine = e
        return true
    }
}
