import AudioToolbox
import SwiftUI

/// Opening animation, after the Switch's Joy-Con snap: "plush" drops in, the face pops up beside
/// it, each landing with a click, then the face blinks and the screen fades into the app.
/// Tapping skips it.
struct LaunchSplash: View {
    var onFinished: () -> Void

    @State private var wordLanded = false
    @State private var faceLanded = false
    @State private var wordPressed = false
    @State private var facePressed = false
    @State private var blinking = false
    @State private var leaving = false

    /// The icon's background.
    static let pink = Color(red: 1, green: 0.42, blue: 0.53)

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

            ZStack {
                Self.pink
                ZStack {
                    PlushWordmark()
                        .fill(.white)
                        .frame(width: wordWidth, height: wordHeight)
                        .scaleEffect(wordPressed ? 1 : 1.08)
                        .offset(x: -total / 2 + wordWidth / 2, y: wordLanded ? 0 : -90)
                        .opacity(wordLanded ? 1 : 0)
                    WinkFace(x: x, blinking: blinking)
                        .scaleEffect(facePressed ? 1 : 1.12)
                        .offset(x: faceX, y: faceY + (faceLanded ? 0 : 90))
                        .opacity(faceLanded ? 1 : 0)
                }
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
        try? await Task.sleep(for: .milliseconds(150))
        // Each piece speeds up into place, clicks, and settles from slightly big to its size.
        withAnimation(.easeIn(duration: 0.16)) { wordLanded = true }
        try? await Task.sleep(for: .milliseconds(160))
        click()
        withAnimation(.spring(response: 0.26, dampingFraction: 0.5)) { wordPressed = true }
        try? await Task.sleep(for: .milliseconds(140))
        withAnimation(.easeIn(duration: 0.16)) { faceLanded = true }
        try? await Task.sleep(for: .milliseconds(160))
        click()
        withAnimation(.spring(response: 0.26, dampingFraction: 0.5)) { facePressed = true }
        try? await Task.sleep(for: .milliseconds(380))
        withAnimation(.easeIn(duration: 0.07)) { blinking = true }
        try? await Task.sleep(for: .milliseconds(90))
        withAnimation(.easeOut(duration: 0.12)) { blinking = false }
        try? await Task.sleep(for: .milliseconds(380))
        leave()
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
                .fill(.white)
                .frame(width: 0.36 * x, height: 0.36 * x)
                .scaleEffect(x: 1, y: blinking ? 0.12 : 1)
                .offset(x: -0.46 * x, y: -0.23 * x)
            Arc(from: 200, to: 340)
                .stroke(.white, style: line)
                .frame(width: 0.44 * x, height: 0.44 * x)
                .offset(x: 0.46 * x, y: -0.13 * x)
            Arc(from: 35, to: 145)
                .stroke(.white, style: line)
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
