import AVKit
import CoreKit
import MediaKit
import os
import Photos

final class DanmakuOverlayView: UIView, AVPlayerViewControllerDelegate {
    private let controls: DanmakuControls
    private weak var controller: AVPlayerViewController?
    private var observers: [NSKeyValueObservation] = []
    private var jump: NSObjectProtocol?
    private var link: CADisplayLink?
    private var sourceTask, layoutTask, spriteTask: Task<Void, Never>?
    private var data: Data?
    private var options = DanmakuOptions()
    private var pixels = CGSize.zero
    private var timeline: DanmakuTimeline?
    private var sprites: [Int: LiveSprite] = [:]
    private var loadedAt = -Double.infinity
    private var active: [Int: CALayer] = [:]
    #if DEBUG
    private var maxWork = 0.0
    private var previous = 0.0
    private var intervals: [Double] = []
    #endif
    private var pool: [CALayer] = []

    init(controls: DanmakuControls) {
        self.controls = controls
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { nil }

    func install(on controller: AVPlayerViewController, target: MediaPlayerTarget, lookup: DanmakuFileLookup,
                 pictureInPicture: Bool = UserDefaults.standard.bool(forKey: "LD_GLASS_PIP")) {
        guard let host = controller.contentOverlayView, let player = controller.player else { return }
        self.controller = controller
        controller.delegate = self
        host.addSubview(self)
        // Off unless `-LD_GLASS_PIP YES`: it adds a second player layer to every video, the app declares
        // no background audio mode, and it has not been tried on a device.
        if !controller.showsPlaybackControls, pictureInPicture {
            controls.pictureInPicture = PlayerPictureInPicture(player: player, host: host) { [weak self] change in
                self?.pictureInPictureChanged(change)
            }
        }
        let isolated = LinkDownloaderApp.isUITestIsolated
        sourceTask = Task { [weak self] in
            let xml = await Task.detached(priority: .utility) { () -> Data? in
                let name: String
                let uri: String
                switch target.source {
                case .localFile(let url):
                    if isolated {
                        return try? Data(contentsOf: url.deletingPathExtension().appendingPathExtension("xml"))
                    }
                    uri = url.absoluteString
                    name = url.deletingPathExtension().lastPathComponent
                case .photoLibrary(let id):
                    uri = "photos://" + id
                    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
                          let file = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .video })
                    else { return nil }
                    name = (file.originalFilename as NSString).deletingPathExtension
                }
                guard let url = lookup.liveURL(stem: name, history: target.history, assetURI: uri) else { return nil }
                return try? Data(contentsOf: url)
            }.value
            guard !Task.isCancelled, let self, let xml else { return }
            self.data = xml
            self.observers = [
                controller.observe(\.videoBounds, options: [.initial, .new]) { [weak self] _, _ in
                    Task { @MainActor in self?.rebuild() }
                },
                player.observe(\.timeControlStatus) { [weak self] _, _ in
                    Task { @MainActor in self?.refresh() }
                }
            ]
            self.jump = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification,
                object: player.currentItem, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        }
    }

    func stop() {
        sourceTask?.cancel()
        layoutTask?.cancel()
        spriteTask?.cancel()
        observers.removeAll()
        if let jump { NotificationCenter.default.removeObserver(jump) }
        controller = nil
        controls.pictureInPicture?.stop()
        controls.pictureInPicture = nil
        link?.invalidate()
        link = nil
        removeFromSuperview()
    }

    func rebuild() {
        guard let data, let controller, let superview, !controller.videoBounds.isEmpty else { return }
        frame = controller.view.convert(controller.videoBounds, to: superview)
        let scale = min(traitCollection.displayScale, 1920 / max(bounds.width, bounds.height))
        let size = CGSize(width: round(bounds.width * scale), height: round(bounds.height * scale))
        let next = controls.options
        alpha = next.opacity
        let changed = pixels != size || next.stride != options.stride ||
            next.size != options.size || next.area != options.area || next.blockLevel != options.blockLevel
        options = next
        guard changed else { refresh(); return }
        pixels = size
        layoutTask?.cancel()
        spriteTask?.cancel()
        spriteTask = nil
        timeline = nil
        sprites.removeAll()
        loadedAt = -.infinity
        recycle(except: [])
        refresh()
        layoutTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                try? DanmakuTimeline(data: data, pixels: size, options: next)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.timeline = result
            self.controls.available = result?.layout.hasSourceItems == true
            self.refresh()
        }
    }

    private func refresh() {
        isHidden = !options.enabled || controls.pip || !controls.available || timeline?.layout.items.isEmpty != false
        if !isHidden, controller?.player?.timeControlStatus == .playing {
            if link == nil {
                let display = CADisplayLink(target: self, selector: #selector(tick))
                display.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60)
                display.add(to: .main, forMode: .common)
                link = display
            }
        } else {
            #if DEBUG
            previous = 0
            #endif
            link?.invalidate()
            link = nil
        }
        if isHidden && controls.showingItems { controls.showingItems = false }
        tick()
    }

    private func recycle(except visible: Set<Int>) {
        for (index, layer) in active where !visible.contains(index) {
            layer.removeFromSuperlayer()
            layer.contents = nil
            pool.append(layer)
            active[index] = nil
        }
    }

    @objc private func tick() {
        #if DEBUG
        let began = CACurrentMediaTime()
        #endif
        guard !isHidden, let timeline, let time = controller?.player?.currentTime().seconds, time.isFinite else { return }
        if spriteTask == nil, time < loadedAt || time >= loadedAt + 0.5 {
            spriteTask = Task { [weak self] in
                let result = await timeline.sprites(at: time)
                guard !Task.isCancelled, let self else { return }
                self.loadedAt = time
                self.sprites = result
                self.spriteTask = nil
                self.tick()
            }
        }
        let layout = timeline.layout
        let visible = layout.visibleIndices(at: time)
        let scale = bounds.width / pixels.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        recycle(except: Set(visible))
        for index in visible {
            guard let sprite = sprites[index] else { continue }
            let item = layout.items[index]
            let point = sprite.origin(at: time, item: item, layout: layout)
            let tile = active[index] ?? pool.popLast() ?? CALayer()
            if tile.superlayer == nil {
                active[index] = tile
                tile.contents = sprite.image
                tile.anchorPoint = .zero
                tile.bounds.size = CGSize(width: CGFloat(sprite.image.width) * scale,
                                          height: CGFloat(sprite.image.height) * scale)
                layer.addSublayer(tile)
            }
            tile.position = CGPoint(x: point.x * scale, y: point.y * scale)
        }
        CATransaction.commit()
        if controls.showingItems != !active.isEmpty { controls.showingItems = !active.isEmpty }
        #if DEBUG
        if let link, LinkDownloaderApp.isUITestIsolated, link.timestamp != previous {
            maxWork = max(maxWork, (CACurrentMediaTime() - began) * 1000)
            if previous > 0 {
                let gap = (link.timestamp - previous) * 1000
                if gap > 50 { print("Danmaku gap \(gap) ms at \(Date().timeIntervalSince1970)") }
                intervals.append(gap)
            }
            previous = link.timestamp
            if intervals.count == 240 {
                let sorted = intervals.sorted()
                print("Danmaku frames 240 median \(sorted[120]) p95 \(sorted[228]) max \(sorted[239]) ms, tick max \(maxWork) ms")
                maxWork = 0
                intervals.removeAll()
            }
        }
        #endif
    }

    func pictureInPictureChanged(_ change: PlayerPictureInPicture.Change) {
        switch change {
        case .started:
            controls.pip = true
            controls.pipFailed = false
        case .stopped:
            controls.pip = false
        case .failed(let reason):
            controls.pip = false
            controls.pipFailed = true
            Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "Player")
                .error("Picture in picture failed to start: \(reason, privacy: .public)")
        }
        refresh()
    }

    func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        pictureInPictureChanged(.started)
    }

    func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        pictureInPictureChanged(.stopped)
    }

    func playerViewController(_ playerViewController: AVPlayerViewController,
                              failedToStartPictureInPictureWithError error: Error) {
        pictureInPictureChanged(.failed(error.localizedDescription))
    }
}
