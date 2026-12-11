import Foundation
import HarborCore
import Observation
import UIKit

/// The guests that are running beside Harbor, each in its own process.
///
/// Harbor's interface stays alive underneath. One guest at a time fills the
/// screen; the others keep running out of sight, and so does the one on
/// screen when the user goes back to Harbor.
@MainActor
@Observable
final class GuestSessions {
    struct Session: Identifiable, Equatable {
        /// The data container the guest runs with. One guest per container.
        let id: String
        let guest: GuestApp
    }

    private(set) var running: [Session] = []
    /// The session on screen, or `nil` when Harbor's own interface is.
    private(set) var visible: String?

    /// A guest could not start, or stopped with an error while starting.
    @ObservationIgnored var onFailure: ((GuestApp, String) -> Void)?
    /// A guest came on screen.
    @ObservationIgnored var onShown: ((Session) -> Void)?

    @ObservationIgnored private var controllers: [String: HarborGuestSceneController] = [:]
    /// The most recent start, which the next one waits for.
    @ObservationIgnored private var starting: Task<Void, Never>?
    /// How long one guest is given to start before the next is begun.
    ///
    /// The extension is told which guest to run through its own settings,
    /// which every copy of it shares: it writes them, the engine reads them
    /// and clears them. Two copies started together overwrite each other and
    /// one of them finds nothing to run. That exchange takes a few
    /// thousandths of a second; this leaves a wide margin.
    private static let startSpacing = Duration.milliseconds(1500)
    @ObservationIgnored private let stage = GuestStage()
    @ObservationIgnored private let pictureInPicture = HarborPictureInPicture.shared
    /// Checks, while a guest is on screen, whether it plays sound.
    @ObservationIgnored private var listening: Timer?
    /// The guest Picture in Picture took off the screen.
    @ObservationIgnored private var inPictureInPicture: String?

    /// Whether this copy of Harbor can run guests beside itself at all.
    static var isAvailable: Bool { HarborGuestSceneController.isAvailable }

    init() {
        stage.onReturn = { [weak self] in self?.showHarbor() }
        stage.menu = { [weak self] in self?.handleMenu() ?? [] }

        // Picture in Picture holds the guest's view: Harbor's own interface
        // shows meanwhile.
        pictureInPicture.onStarted = { [weak self] guest in
            guard let self, let id = self.id(of: guest), self.visible == id else { return }
            self.inPictureInPicture = id
            self.visible = nil
            self.followVisibleGuest()
            self.stage.show(nil, animated: false)
        }
        pictureInPicture.onRestore = { [weak self] guest in
            guard let self, let id = self.id(of: guest) else { return }
            self.show(id)
        }
        // Closed, or it never started: the guest is where it was, as a video
        // app is after its own Picture in Picture is closed.
        pictureInPicture.onStopped = { [weak self] _ in
            guard let self else { return }
            let id = self.inPictureInPicture
            self.inPictureInPicture = nil
            if let id, self.visible == nil, self.controllers[id] != nil {
                self.show(id, quietly: true)
            } else {
                self.preparePictureInPicture()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cameBack() }
        }
    }

    private func id(of controller: HarborGuestSceneController) -> String? {
        controllers.first { $0.value === controller }?.key
    }

    /// Back in Harbor. A Picture in Picture that started when Harbor left
    /// ends, and its app is on screen again, as a video app's own does.
    private func cameBack() {
        if pictureInPicture.startedAutomatically, let guest = pictureInPicture.guest, let id = id(of: guest) {
            show(id)
        }
        preparePictureInPicture()
    }

    /// The guest on screen goes into Picture in Picture by itself when Harbor
    /// leaves the screen, while it plays, as a video app's own would. It says
    /// whether it plays (`GuestFixes/PlayingReport.m`): Harbor's own audio
    /// session counts its sound as Harbor's. Checked every second and a half
    /// while a guest is on screen.
    private func preparePictureInPicture() {
        guard HarborPictureInPicture.isSupported else { return }
        let controller = visible.flatMap { controllers[$0] }
        pictureInPicture.prepare(for: controller, automatically: controller?.guestIsPlaying ?? false)
        if controller == nil {
            listening?.invalidate()
            listening = nil
        } else if listening == nil {
            listening = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, UIApplication.shared.applicationState == .active else { return }
                    self.preparePictureInPicture()
                }
            }
        }
    }

    func isRunning(_ guest: GuestApp) -> Bool {
        running.contains { $0.guest.folderName == guest.folderName }
    }

    /// Starts the guest, or brings it back if it is already running.
    ///
    /// - Parameters:
    ///   - icon: shown while the guest starts.
    ///   - fromHomeScreen: the user opened it from its own Home Screen icon,
    ///     so it is not offered the way back to Harbor.
    func open(_ guest: GuestApp, container: String? = nil, icon: UIImage? = nil, fromHomeScreen: Bool = false) throws {
        let id = container ?? guest.defaultContainer
        if controllers[id] != nil {
            show(id, fromHomeScreen: fromHomeScreen)
            return
        }

        let controller = HarborGuestSceneController(folderName: guest.folderName, container: id)
        controller.onFailed = { [weak self] reason in
            self?.ended(id)
            self?.onFailure?(guest, reason)
        }
        controller.onExited = { [weak self] in self?.ended(id) }
        controller.onOrientationsChanged = { [weak self] in self?.followVisibleGuest() }
        // Only the guest on screen decides the status bar and Home indicator.
        controller.onSystemAppearanceChanged = { [weak self] in
            guard let self, self.visible == id else { return }
            self.stage.systemAppearanceChanged()
        }

        try stage.add(controller, icon: icon)
        controllers[id] = controller
        running.append(Session(id: id, guest: guest))
        show(id, fromHomeScreen: fromHomeScreen)

        // One at a time. The view is in the window by now, which the scene
        // needs.
        let previous = starting
        starting = Task { [weak self, weak controller] in
            await previous?.value
            guard let self, let controller, self.controllers[id] === controller else { return }
            controller.start()
            try? await Task.sleep(for: Self.startSpacing)
        }
    }

    /// - Parameter quietly: no fade, and the way back to Harbor is offered
    ///   when Harbor comes back, not now.
    func show(_ id: String, fromHomeScreen: Bool = false, quietly: Bool = false) {
        guard let controller = controllers[id], let session = running.first(where: { $0.id == id }) else { return }
        // Its view comes back from Picture in Picture.
        if pictureInPicture.guest === controller {
            pictureInPicture.stop()
        }
        visible = id
        followVisibleGuest()
        preparePictureInPicture()
        // From the Home Screen, Harbor's interface is already covered by the
        // picture a guest starts with: there is nothing to fade in from.
        stage.show(controller, offerReturn: !fromHomeScreen && !quietly, animated: !fromHomeScreen && !quietly)
        onShown?(session)
    }

    /// Puts Harbor's own interface back on screen. Guests keep running.
    func showHarbor() {
        visible = nil
        followVisibleGuest()
        preparePictureInPicture()
        stage.show(nil)
    }

    func close(_ id: String) {
        guard let controller = controllers[id] else { return }
        if visible == id {
            showHarbor()
        }
        // The session is removed when the process is gone.
        controller.terminate()
    }

    /// Closes every session of `guest`: before its code is replaced or
    /// removed, or it is opened as the whole app.
    func close(_ guest: GuestApp) {
        for session in running where session.guest.folderName == guest.folderName {
            close(session.id)
        }
    }

    private func ended(_ id: String) {
        guard let controller = controllers.removeValue(forKey: id) else { return }
        if pictureInPicture.guest === controller {
            pictureInPicture.stop()
        }
        running.removeAll { $0.id == id }
        if visible == id {
            visible = nil
            followVisibleGuest()
            stage.show(nil)
        }
        stage.remove(controller)
    }

    /// Harbor's window turns only as far as the guest on screen can.
    private func followVisibleGuest() {
        GuestOrientation.follow(visible.flatMap { controllers[$0]?.guestOrientations })
    }

    /// What a long press on the return handle offers.
    private func handleMenu() -> [UIMenuElement] {
        var items: [UIMenuElement] = [
            UIAction(title: "Back to Harbor", image: UIImage(systemName: "square.grid.2x2")) { [weak self] _ in
                self?.showHarbor()
            },
        ]
        let others = running.filter { $0.id != visible }
        if !others.isEmpty {
            items.append(UIMenu(title: "Switch to", options: .displayInline, children: others.map { session in
                UIAction(title: session.guest.name, image: UIImage(systemName: "arrow.left.arrow.right")) { [weak self] _ in
                    self?.show(session.id)
                }
            }))
        }
        if HarborPictureInPicture.isSupported, let id = visible, let controller = controllers[id] {
            items.append(UIAction(title: "Picture in Picture", image: UIImage(systemName: "pip.enter")) { [weak self] _ in
                self?.pictureInPicture.start(controller)
            })
        }
        if let current = running.first(where: { $0.id == visible }) {
            items.append(UIAction(
                title: "Close \(current.guest.name)", image: UIImage(systemName: "xmark"), attributes: .destructive
            ) { [weak self] _ in
                self?.close(current.id)
            })
        }
        return items
    }
}
