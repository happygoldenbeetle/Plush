import SwiftUI
import UIKit

/// One orientation owner for the lifetime of the presented player. The application mask stays
/// permissive until dismissal finishes; manual rotation changes scene geometry, not that mask.
@MainActor enum PlayerOrientation {
    static let landscapeKey = "PlushPlayerLandscape"
    private(set) static var mask: UIInterfaceOrientationMask = .portrait
    private static weak var owner: PlayerOrientationController?
    private static var pending: UIInterfaceOrientationMask?
    private static var requested = false
    private static var transitioning = false
    private static var settling = false
    private static var watchdog: Task<Void, Never>?
    private static var dismissPlayer: (@MainActor () -> Void)?

    static func appeared(_ controller: PlayerOrientationController) {
        guard owner !== controller else { return }
        watchdog?.cancel()
        owner = controller
        pending = nil; requested = false; transitioning = false; settling = false
        dismissPlayer = nil
        mask = .allButUpsideDown
        controller.orientationHost.setNeedsUpdateOfSupportedInterfaceOrientations()
        RemoteLog.info("rotation", "Player presented; orientation enabled after presentation")
        if !UIDevice.current.orientation.isLandscape {
            pending = controller.opensLandscape ? .landscape : .portrait
        }
        Task { @MainActor in
            await Task.yield()
            guard owner === controller else { return }
            drain()
        }
    }

    static func force(_ orientation: UIInterfaceOrientationMask, for id: UUID) {
        guard owner?.id == id, dismissPlayer == nil else { return }
        pending = orientation
        drain()
    }

    static func close(for id: UUID, dismiss: @escaping @MainActor () -> Void) {
        guard owner?.id == id else { dismiss(); return }
        guard dismissPlayer == nil else { return }
        dismissPlayer = dismiss
        pending = .portrait
        drain()
    }

    static func began(_ controller: PlayerOrientationController) {
        guard owner === controller else { return }
        transitioning = true
        controller.rotating(true)
        RemoteLog.info("rotation", "Player geometry transition began")
        SessionTrail.layers("rotation began")
    }

    static func ended(_ controller: PlayerOrientationController) {
        guard owner === controller else { return }
        watchdog?.cancel(); watchdog = nil
        transitioning = false; requested = false
        controller.rotating(false)
        RemoteLog.info("rotation", "Player geometry transition finished")
        SessionTrail.layers("rotation finished")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            SessionTrail.layers("0.25 s after rotation")
        }
        // Leave UIKit's completion callback before issuing another scene request or dismissing.
        Task { @MainActor in
            await Task.yield()
            guard owner === controller else { return }
            drain()
        }
    }

    static func disappeared(_ controller: PlayerOrientationController) {
        guard owner === controller else { return }
        watchdog?.cancel(); watchdog = nil
        owner = nil; pending = nil; dismissPlayer = nil
        requested = false; transitioning = false; settling = false
        controller.rotating(false)
        mask = .portrait
        // This runs after the presented controller disappears, rather than from SwiftUI's
        // earlier onDisappear callback while the presentation may still be transitioning.
        controller.presentationScene?.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        RemoteLog.info("rotation", "Player dismissed; portrait browsing restored")
    }

    private static func drain() {
        guard let controller = owner, controller.viewIfLoaded?.window != nil,
              let scene = controller.view.window?.windowScene, scene.activationState == .foregroundActive,
              !requested, !transitioning, !settling else { return }
        // Presentation, dismissal and system-driven rotation can all supply a coordinator.
        if let coordinator = controller.transitionCoordinator {
            settling = true
            if coordinator.animate(alongsideTransition: nil, completion: { _ in
                Task { @MainActor in
                    guard owner === controller else { return }
                    settling = false
                    await Task.yield()
                    drain()
                }
            }) { return }
            settling = false
        }
        guard let orientation = pending else { finishClosing(); return }
        pending = nil
        let current = scene.effectiveGeometry.interfaceOrientation
        let currentMask = UIInterfaceOrientationMask(rawValue: 1 << current.rawValue)
        guard current == .unknown || !orientation.contains(currentMask) else { finishClosing(); return }
        requested = true
        controller.rotating(true)
        RemoteLog.info("rotation", "Requesting \(orientation == .portrait ? "portrait" : "landscape")")
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation)) { error in
            let message = error.localizedDescription
            Task { @MainActor in
                guard owner === controller else { return }
                RemoteLog.warning("rotation", "Geometry request rejected", details: message)
                requested = false
                if !transitioning { controller.rotating(false); drain() }
            }
        }
        watchdog?.cancel()
        watchdog = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard owner === controller, requested, !transitioning else { return }
            // A rejected/no-op request need not produce viewWillTransition. This releases the
            // queue only when no actual UIKit transition is active; it does not time dismissal.
            requested = false
            controller.rotating(false)
            drain()
        }
    }

    private static func finishClosing() {
        guard !requested, !transitioning, !settling, let dismiss = dismissPlayer else { return }
        dismissPlayer = nil
        dismiss()
    }
}

/// UIKit lifecycle callbacks let the player distinguish a finished presentation/rotation from
/// the first SwiftUI layout pass. This controller draws nothing and does not change player UI.
struct PlayerOrientationObserver: UIViewControllerRepresentable {
    let id: UUID
    let opensLandscape: Bool
    @Binding var rotating: Bool

    func makeUIViewController(context: Context) -> PlayerOrientationController {
        PlayerOrientationController(id: id, opensLandscape: opensLandscape) { rotating = $0 }
    }
    func updateUIViewController(_ controller: PlayerOrientationController, context: Context) {}
}

@MainActor final class PlayerOrientationController: UIViewController {
    let id: UUID
    let opensLandscape: Bool
    let rotating: @MainActor (Bool) -> Void
    weak var presentationScene: UIWindowScene?

    var orientationHost: UIViewController {
        var controller: UIViewController = self
        while let parent = controller.parent { controller = parent }
        return controller
    }

    init(id: UUID, opensLandscape: Bool, rotating: @escaping @MainActor (Bool) -> Void) {
        self.id = id; self.opensLandscape = opensLandscape; self.rotating = rotating
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentationScene = view.window?.windowScene
        PlayerOrientation.appeared(self)
    }
    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        PlayerOrientation.began(self)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            PlayerOrientation.ended(self)
        }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        PlayerOrientation.disappeared(self)
    }
}
