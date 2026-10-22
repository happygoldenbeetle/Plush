import AudioToolbox
import SwiftUI

/// Opening animation, after the Switch's Joy-Con snap: "plush" slides in from the left and the face
/// from the right, they nearly bump, squish with a click and wobble back, then the face blinks and
/// the screen fades into the app. Tapping skips it.
struct LaunchSplash: View {
    var onFinished: () -> Void

    @State private var started = false
    @State private var blinking = false
    @State private var leaving = false

    /// The icon's pink, drawn on black as on the icon.
    static let pink = Color(red: 1, green: 0.42, blue: 0.53)
    /// Seconds from setting off until the pieces meet.
    private static let meet = 0.36

    var body: some View {
        GeometryReader { geo in
            // Word height; the word plus the face span about 70% of the screen, as on the icon.
            let wordHeight = min(geo.size.width * 0.7, 330) / (PlushWordmark.aspect + 1.8 * xHeightRatio)
            let x = xHeightRatio * wordHeight
            let wordWidth = PlushWordmark.aspect * wordHeight
            let total = wordWidth + 1.8 * x
            // Face center, measured from the middle of the word box.
            let faceX = -total / 2 + wordWidth + 0.3 * x + 0.75 * x
            let faceY = (PlushWordmark.xHeightTop + xHeightRatio / 2 - 0.5) * wordHeight + 0.04 * x
            // How far each piece overshoots into the gap before springing back.
            let push = 0.12 * x

            ZStack {
                Color.black
                ZStack {
                    PlushWordmark()
                        .fill(Self.pink)
                        .frame(width: wordWidth, height: wordHeight)
                        .keyframeAnimator(initialValue: Motion(), trigger: started) { view, motion in
                            view
                                .scaleEffect(x: motion.squashX, y: motion.squashY, anchor: .trailing)
                                .offset(x: motion.x)
                        } keyframes: { _ in
                            Self.slide(from: -geo.size.width, push: push)
                        }
                        .offset(x: -total / 2 + wordWidth / 2)
                    WinkFace(x: x, blinking: blinking)
                        .keyframeAnimator(initialValue: Motion(), trigger: started) { view, motion in
                            view
                                .scaleEffect(x: motion.squashX, y: motion.squashY, anchor: .leading)
                                .offset(x: motion.x)
                        } keyframes: { _ in
                            Self.slide(from: geo.size.width, push: -push)
                        }
                        .offset(x: faceX, y: faceY)
                }
                // Hidden until the slide starts; at rest the pieces sit in their final places.
                .opacity(started ? 1 : 0)
                .scaleEffect(leaving ? 1.12 : 1)
            }
            .ignoresSafeArea()
        }
        .opacity(leaving ? 0 : 1)
        .contentShape(.rect)
        .onTapGesture { leave() }
        .task { await play() }
    }

    private var xHeightRatio: CGFloat { PlushWordmark.baseline - PlushWordmark.xHeightTop }

    private func play() async {
        try? await Task.sleep(for: .milliseconds(120))
        started = true
        try? await Task.sleep(for: .seconds(Self.meet))
        click()
        try? await Task.sleep(for: .milliseconds(520))
        withAnimation(.easeIn(duration: 0.07)) { blinking = true }
        try? await Task.sleep(for: .milliseconds(90))
        withAnimation(.easeOut(duration: 0.12)) { blinking = false }
        try? await Task.sleep(for: .milliseconds(360))
        leave()
    }

    private struct Motion {
        var x: CGFloat = 0
        var squashX: CGFloat = 1
        var squashY: CGFloat = 1
    }

    /// Speeds in from `start`, overshoots by `push` toward the other piece, then springs back to
    /// rest, squishing flat against the gap and wobbling as it goes.
    @KeyframesBuilder<Motion>
    private static func slide(from start: CGFloat, push: CGFloat) -> some Keyframes<Motion> {
        KeyframeTrack(\.x) {
            MoveKeyframe(start)
            LinearKeyframe(push, duration: meet, timingCurve: .easeIn)
            SpringKeyframe(0, duration: 0.5, spring: Spring(response: 0.32, dampingRatio: 0.45))
        }
        KeyframeTrack(\.squashX) {
            LinearKeyframe(1, duration: meet - 0.04)
            LinearKeyframe(0.8, duration: 0.07, timingCurve: .easeOut)
            SpringKeyframe(1, duration: 0.6, spring: Spring(response: 0.3, dampingRatio: 0.3))
        }
        KeyframeTrack(\.squashY) {
            LinearKeyframe(1, duration: meet - 0.04)
            LinearKeyframe(1.14, duration: 0.07, timingCurve: .easeOut)
            SpringKeyframe(1, duration: 0.6, spring: Spring(response: 0.3, dampingRatio: 0.3))
        }
    }

    private func click() {
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        // The keyboard's click; quiet when the phone is on silent.
        AudioServicesPlaySystemSound(1104)
    }

    private func leave() {
        guard !leaving else { return }
        withAnimation(.easeIn(duration: 0.3)) { leaving = true } completion: { onFinished() }
    }
}

/// The icon's face: an open eye that can blink, a winking eye and a smile, sized from the
/// word's x-height `x`.
private struct WinkFace: View {
    var x: CGFloat
    var blinking: Bool

    var body: some View {
        let line = StrokeStyle(lineWidth: 0.19 * x, lineCap: .round)
        ZStack {
            Circle()
                .fill(LaunchSplash.pink)
                .frame(width: 0.36 * x, height: 0.36 * x)
                .scaleEffect(x: 1, y: blinking ? 0.12 : 1)
                .offset(x: -0.46 * x, y: -0.23 * x)
            Arc(from: 200, to: 340)
                .stroke(LaunchSplash.pink, style: line)
                .frame(width: 0.44 * x, height: 0.44 * x)
                .offset(x: 0.46 * x, y: -0.13 * x)
            Arc(from: 35, to: 145)
                .stroke(LaunchSplash.pink, style: line)
                .frame(width: 0.7 * x, height: 0.7 * x)
                .offset(y: -0.03 * x)
        }
        .frame(width: 1.5 * x, height: 1.5 * x)
    }
}

/// Part of a circle, angles in degrees clockwise from 3 o'clock.
private struct Arc: Shape {
    var from: Double
    var to: Double

    func path(in rect: CGRect) -> Path {
        Path { path in
            path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2,
                        startAngle: .degrees(from), endAngle: .degrees(to), clockwise: false)
        }
    }
}
