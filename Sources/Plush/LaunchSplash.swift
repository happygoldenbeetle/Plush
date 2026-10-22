import AudioToolbox
import SwiftUI
import UIKit

/// Opening animation, after the Switch's Joy-Con snap: "plush" slides in from the left and the face
/// from the right, they nearly bump, squish with a click and wobble back, then the face blinks and
/// the screen fades into the app. Tapping skips it.
///
/// Built from Core Animation layers rather than SwiftUI animations: once handed over, iOS runs them
/// outside the app, so the work of starting up the rest of the app can't make them stutter.
struct LaunchSplash: UIViewRepresentable {
    var onFinished: () -> Void

    /// The icon's pink, drawn on black as on the icon.
    static let pink = UIColor(red: 1, green: 0.42, blue: 0.53, alpha: 1)

    func makeUIView(context: Context) -> SplashView {
        SplashView(onFinished: onFinished)
    }

    func updateUIView(_ view: SplashView, context: Context) {}
}

final class SplashView: UIView {
    private let onFinished: () -> Void
    private var started = false
    private var finished = false

    /// Seconds from setting off until the pieces meet, and the pause before they set off.
    private let meet = 0.36
    private let delay = 0.12

    init(onFinished: @escaping () -> Void) {
        self.onFinished = onFinished
        super.init(frame: .zero)
        backgroundColor = .black
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(skip)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !started, bounds.width > 0, window != nil else { return }
        started = true
        play()
    }

    private func play() {
        let xHeightRatio = PlushWordmark.baseline - PlushWordmark.xHeightTop
        // Word height; the word plus the face span about 70% of the screen, as on the icon.
        let wordHeight = min(bounds.width * 0.7, 330) / (PlushWordmark.aspect + 1.8 * xHeightRatio)
        let x = xHeightRatio * wordHeight
        let wordWidth = PlushWordmark.aspect * wordHeight
        let total = wordWidth + 1.8 * x
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let faceCenter = CGPoint(
            x: center.x - total / 2 + wordWidth + 1.05 * x,
            y: center.y + (PlushWordmark.xHeightTop + xHeightRatio / 2 - 0.5) * wordHeight + 0.04 * x)
        // How far each piece overshoots into the gap before springing back.
        let push = 0.12 * x

        // Each piece squishes against the gap, so it's anchored on the side facing the other.
        let word = CAShapeLayer()
        word.bounds = CGRect(x: 0, y: 0, width: wordWidth, height: wordHeight)
        word.anchorPoint = CGPoint(x: 1, y: 0.5)
        word.position = CGPoint(x: center.x - total / 2 + wordWidth, y: center.y)
        word.path = PlushWordmark().path(in: word.bounds).cgPath
        word.fillColor = LaunchSplash.pink.cgColor

        let face = CALayer()
        face.bounds = CGRect(x: 0, y: 0, width: 1.5 * x, height: 1.5 * x)
        face.anchorPoint = CGPoint(x: 0, y: 0.5)
        face.position = CGPoint(x: faceCenter.x - 0.75 * x, y: faceCenter.y)
        let mid = CGPoint(x: 0.75 * x, y: 0.75 * x)

        let eye = CAShapeLayer()
        eye.bounds = CGRect(x: 0, y: 0, width: 0.36 * x, height: 0.36 * x)
        eye.position = CGPoint(x: mid.x - 0.46 * x, y: mid.y - 0.23 * x)
        eye.path = UIBezierPath(ovalIn: eye.bounds).cgPath
        eye.fillColor = LaunchSplash.pink.cgColor
        face.addSublayer(eye)

        let lines = UIBezierPath()
        lines.addArc(withCenter: CGPoint(x: mid.x + 0.46 * x, y: mid.y - 0.13 * x), radius: 0.22 * x,
                     startAngle: .pi * 200 / 180, endAngle: .pi * 340 / 180, clockwise: true)
        lines.move(to: CGPoint(x: mid.x + 0.35 * x * cos(.pi * 35 / 180), y: mid.y - 0.03 * x + 0.35 * x * sin(.pi * 35 / 180)))
        lines.addArc(withCenter: CGPoint(x: mid.x, y: mid.y - 0.03 * x), radius: 0.35 * x,
                     startAngle: .pi * 35 / 180, endAngle: .pi * 145 / 180, clockwise: true)
        let strokes = CAShapeLayer()
        strokes.frame = face.bounds
        strokes.path = lines.cgPath
        strokes.fillColor = nil
        strokes.strokeColor = LaunchSplash.pink.cgColor
        strokes.lineWidth = 0.19 * x
        strokes.lineCap = .round
        face.addSublayer(strokes)

        let logo = CALayer()
        logo.frame = bounds
        logo.addSublayer(word)
        logo.addSublayer(face)
        layer.addSublayer(logo)

        let start = CACurrentMediaTime() + delay
        slide(word, from: -bounds.width, push: push, at: start)
        slide(face, from: bounds.width, push: -push, at: start)

        let blinkAt = start + meet + 0.52
        let blink = CAKeyframeAnimation(keyPath: "transform.scale.y")
        blink.values = [1, 0.12, 1]
        blink.keyTimes = [0, 0.37, 1]
        blink.duration = 0.19
        blink.beginTime = blinkAt
        eye.add(blink, forKey: "blink")

        let leaveAt = blinkAt + 0.19 + 0.36
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 1
        grow.toValue = 1.12
        grow.duration = 0.3
        grow.beginTime = leaveAt
        grow.fillMode = .forwards
        grow.isRemovedOnCompletion = false
        grow.timingFunction = CAMediaTimingFunction(name: .easeIn)
        logo.add(grow, forKey: "grow")
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.3
        fade.beginTime = leaveAt
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        layer.add(fade, forKey: "fade")

        let now = CACurrentMediaTime()
        DispatchQueue.main.asyncAfter(deadline: .now() + (start + meet - now)) { [weak self] in
            guard self?.finished == false else { return }
            Self.click()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (leaveAt + 0.3 - now)) { [weak self] in
            self?.finish()
        }
    }

    /// Speeds in from `start`, overshoots by `push` toward the other piece, then wobbles back to
    /// rest, squishing flat against the gap as it lands.
    private func slide(_ piece: CALayer, from start: CGFloat, push: CGFloat, at begin: CFTimeInterval) {
        let total = meet + 0.5
        func times(_ seconds: [Double]) -> [NSNumber] { seconds.map { NSNumber(value: $0 / total) } }
        let ease = CAMediaTimingFunction(name: .easeInEaseOut)

        let move = CAKeyframeAnimation(keyPath: "transform.translation.x")
        move.values = [start, push, -0.45 * push, 0.18 * push, -0.06 * push, 0]
        move.keyTimes = times([0, meet, meet + 0.12, meet + 0.24, meet + 0.36, meet + 0.5])
        move.timingFunctions = [CAMediaTimingFunction(name: .easeIn), ease, ease, ease, ease]

        let squashTimes = times([0, meet - 0.04, meet + 0.03, meet + 0.15, meet + 0.27, meet + 0.39, meet + 0.5])
        let squashX = CAKeyframeAnimation(keyPath: "transform.scale.x")
        squashX.values = [1, 1, 0.8, 1.08, 0.96, 1.02, 1]
        squashX.keyTimes = squashTimes
        let squashY = CAKeyframeAnimation(keyPath: "transform.scale.y")
        squashY.values = [1, 1, 1.14, 0.94, 1.04, 0.99, 1]
        squashY.keyTimes = squashTimes
        for wobble in [squashX, squashY] { wobble.timingFunction = ease }

        let group = CAAnimationGroup()
        group.animations = [move, squashX, squashY]
        group.duration = total
        group.beginTime = begin
        // Off screen during the pause before setting off.
        group.fillMode = .backwards
        piece.add(group, forKey: "slide")
    }

    private static func click() {
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        // The keyboard's click; quiet when the phone is on silent.
        AudioServicesPlaySystemSound(1104)
    }

    @objc private func skip() {
        guard !finished else { return }
        UIView.animate(withDuration: 0.25, animations: { self.alpha = 0 }, completion: { _ in self.finish() })
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        onFinished()
    }
}
