import MediaPlayer
import UIKit

/// Drives the iPhone's real output volume (the hardware volume bar).
///
/// iOS has no public audio-session "set volume" API. The supported workaround
/// is to place an `MPVolumeView` in the view hierarchy and set its private
/// slider, which moves the system volume bar exactly like the side buttons.
/// The app uses this once per call so the call starts at the user's saved
/// earpiece/speaker level; after that the user adjusts normally.
final class SystemVolume {
    static let shared = SystemVolume()

    private var volumeView: MPVolumeView?

    /// Add the hidden slider to the key window. Safe to call repeatedly.
    func attach() {
        if volumeView != nil { return }
        let v = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        v.showsVolumeSlider = true
        v.showsRouteButton = false
        // Must stay in the hierarchy and not be `isHidden`; near-invisible.
        v.alpha = 0.01
        guard let window = Self.keyWindow() else { return }
        window.addSubview(v)
        volumeView = v
    }

    /// Set the system output volume (0.0...1.0).
    func set(_ value: Float) {
        attach()
        guard let v = volumeView, let slider = Self.slider(in: v) else { return }
        let target = min(max(value, 0), 1)
        slider.value = target
        slider.sendActions(for: .touchUpInside)
        slider.sendActions(for: .valueChanged)
    }

    /// Current system output volume (0.0...1.0), or nil if unavailable.
    func current() -> Float? {
        attach()
        guard let v = volumeView, let slider = Self.slider(in: v) else { return nil }
        return slider.value
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let key = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) { return key }
        return scenes.flatMap({ $0.windows }).first
    }

    private static func slider(in view: UIView) -> UISlider? {
        if let s = view as? UISlider { return s }
        for sub in view.subviews {
            if let s = slider(in: sub) { return s }
        }
        return nil
    }
}
