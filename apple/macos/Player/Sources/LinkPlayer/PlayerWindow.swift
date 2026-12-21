import AVKit

final class PlayerWindow: NSWindow {
    private let view = AVPlayerView()
    let overlay = OverlayView(frame: .zero)
    private lazy var controls = PlayerControls(window: self, overlay: overlay)
    private let player = AVPlayer()
    private var loading: Task<Void, Never>?
    private var observations: [NSKeyValueObservation] = []
    private var notifications: [NSObjectProtocol] = []
    private var movie: ResolvedMovie?
    private var opened = false
    private var lastState: Event.State?
    private(set) var requestID = 0
    var send: (Event) -> Void = { _ in }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 880, height: 495),
                   styleMask: [.titled, .closable, .resizable, .miniaturizable],
                   backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        title = "播放器"
        collectionBehavior = [.fullScreenPrimary]
        contentMinSize = NSSize(width: 360, height: 220)
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.allowsPictureInPicturePlayback = false
        view.player = player
        contentView = view
        _ = controls
        center()
    }

    func installMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "播放器", action: nil, keyEquivalent: "").submenu = NSMenu()
        let view = NSMenu(title: "显示")
        menu.addItem(withTitle: "显示", action: nil, keyEquivalent: "").submenu = view
        let fullScreen = view.addItem(withTitle: "进入全屏幕", action: #selector(toggleFullScreen(_:)),
                                      keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.control, .command]
        controls.addSettings(to: view)
        NSApp.mainMenu = menu
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch (flags, event.charactersIgnoringModifiers) {
        case (.command, "d") where isKeyWindow && NSApp.isActive && overlay.available:
            controls.toggleDanmaku()
        case (.command, "w"): performClose(nil)
        case (.command, "q"): send(Event(type: .requestQuit, id: requestID))
        case ([.control, .command], "f"): toggleFullScreen(nil)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func cancelOperation(_ sender: Any?) {
        if controls.isShowingSettings { controls.dismiss() }
        else if styleMask.contains(.fullScreen) { toggleFullScreen(sender) }
    }

    func focus() {
        if isMiniaturized { deminiaturize(nil) }
        NSApp.activate()
        makeKeyAndOrderFront(nil)
        makeFirstResponder(view)
    }

    func open(_ target: ResolvedMovie?, id: Int) {
        requestID = id
        focus()
        guard let target else { return fail(.unplayable) }
        if movie?.updateIfSameVideo(target) == true {
            if player.currentItem != nil { overlay.install(target.movie, on: view) }
            if opened { send(Event(type: .opened, id: id)) }
            return
        }
        reset()
        movie = target
        loading = Task { [weak self] in
            do {
                let asset = try await Self.load(target)
                try Task.checkCancellation()
                self?.attach(AVPlayerItem(asset: asset))
            } catch {
                if !Task.isCancelled { self?.fail(.unplayable) }
            }
        }
    }

    private nonisolated static func load(_ target: ResolvedMovie) async throws -> AVURLAsset {
        let url = target.movie.url
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        guard try await asset.load(.isPlayable),
              try await !asset.loadTracks(withMediaType: .video).isEmpty,
              try VideoIdentity(url) == target.identity
        else { throw CocoaError(.fileReadCorruptFile) }
        return asset
    }

    private func attach(_ item: AVPlayerItem) {
        player.replaceCurrentItem(with: item)
        let update = { [weak self, weak item] in
            DispatchQueue.main.async {
                guard let self, let item, self.player.currentItem === item else { return }
                self.update(item)
            }
        }
        observations = [
            item.observe(\.status, options: .initial) { _, _ in update() },
            player.observe(\.timeControlStatus) { _, _ in update() }
        ]
        notifications = [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification]
            .map { name in
                NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) {
                    [weak self, weak item] _ in
                    MainActor.assumeIsolated {
                        guard let self, let item, self.player.currentItem === item else { return }
                        if name == AVPlayerItem.didPlayToEndTimeNotification {
                            self.state(.ended)
                        } else {
                            self.fail(.playbackFailed)
                        }
                    }
                }
            }
        player.play()
        if let movie { overlay.install(movie.movie, on: view) }
    }

    private func update(_ item: AVPlayerItem) {
        if item.status == .failed { return fail(.playbackFailed) }
        guard item.status == .readyToPlay else { return }
        if !opened {
            opened = true
            send(Event(type: .opened, id: requestID))
        }
        switch player.timeControlStatus {
        case .playing: state(.playing)
        case .paused where lastState != .ended: state(.paused)
        default: break
        }
    }

    private func state(_ value: Event.State) {
        guard lastState != value else { return }
        lastState = value
        send(Event(type: .state, id: requestID, state: value))
    }

    private func fail(_ code: Event.Code) {
        reset()
        send(Event(type: .error, id: requestID, code: code))
    }

    func reset() {
        overlay.stop()
        loading?.cancel()
        loading = nil
        observations.removeAll()
        notifications.forEach(NotificationCenter.default.removeObserver)
        notifications.removeAll()
        player.pause()
        player.replaceCurrentItem(with: nil)
        movie = nil
        opened = false
        lastState = nil
    }
}
