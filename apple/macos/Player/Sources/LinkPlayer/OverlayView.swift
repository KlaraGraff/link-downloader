import AVKit
import MediaKit

struct OverlayScale {
    private(set) var pointsPerPixel: CGFloat = 0

    // A paused resize can reuse the capped raster and every active layer.
    mutating func update(width: CGFloat, pixelWidth: CGFloat) -> Bool {
        let next = width / pixelWidth
        guard next != pointsPerPixel else { return false }
        pointsPerPixel = next
        return true
    }

    func size(for image: CGImage) -> CGSize {
        CGSize(width: CGFloat(image.width) * pointsPerPixel, height: CGFloat(image.height) * pointsPerPixel)
    }
}

final class OverlayView: NSView {
    private let source = OverlaySource()
    private weak var video: AVPlayerView?
    private var observations: [NSKeyValueObservation] = []
    private var notifications: [NSObjectProtocol] = []
    private var loading, building, rendering, retry: Task<Void, Never>?
    private var revision = OverlayRevision()
    private var data: Data?
    private var pixels = CGSize.zero
    private var scale = OverlayScale()
    private var timeline: DanmakuTimeline?
    private var link: CADisplayLink?
    private var sprites: [Int: LiveSprite] = [:]
    private var loadedAt = -Double.infinity
    private var active: [Int: CALayer] = [:]
    private var pool: [CALayer] = []
    private(set) var available = false
    private(set) var options = DanmakuOptions()
    var availabilityChanged: (Bool) -> Void = { _ in }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        options.enabled = UserDefaults.standard.object(forKey: "player.danmaku.enabled") as? Bool ?? true
        alphaValue = options.opacity
    }

    required init?(coder: NSCoder) { nil }

    func apply(_ next: DanmakuOptions) {
        guard available, next != options else { return }
        let old = options
        options = next
        alphaValue = next.opacity
        if old.enabled != next.enabled {
            UserDefaults.standard.set(next.enabled, forKey: "player.danmaku.enabled")
        }
        if old.size != next.size || old.area != next.area || old.stride != next.stride ||
            old.blockLevel != next.blockLevel {
            pixels = .zero
            resize()
        } else if old.enabled != next.enabled {
            resync()
        }
    }

    func install(_ movie: Movie, on video: AVPlayerView) {
        stop()
        guard movie.xml != nil, !movie.burned, let player = video.player else { return }
        self.video = video
        loading = Task { [weak self, source] in
            guard let data = await source.load(movie), !Task.isCancelled, let self else { return }
            self.data = data
            self.observations = [
                video.observe(\.videoBounds) { [weak self] _, _ in
                    Task { @MainActor in self?.resize() }
                },
                player.observe(\.timeControlStatus) { [weak self] _, _ in
                    Task { @MainActor in self?.refresh() }
                }
            ]
            self.observe(AVPlayerItem.timeJumpedNotification, object: player.currentItem) { $0.resync() }
            self.observe(NSWindow.didChangeOcclusionStateNotification, object: video.window) { $0.refresh() }
            self.observe(NSWindow.didChangeBackingPropertiesNotification, object: video.window) { $0.resize() }
            self.observe(NSWindow.didResizeNotification, object: video.window) { $0.resize() }
            self.resize()
        }
    }

    private func observe(_ name: Notification.Name, object: AnyObject?,
                         action: @escaping @MainActor (OverlayView) -> Void) {
        notifications.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        })
    }

    func stop() {
        loading?.cancel()
        retry?.cancel()
        building?.cancel()
        observations.removeAll()
        notifications.forEach(NotificationCenter.default.removeObserver)
        notifications.removeAll()
        video = nil
        data = nil
        pixels = .zero
        timeline = nil
        resync()
        pool.removeAll()
        removeFromSuperview()
        if available {
            available = false
            availabilityChanged(false)
        }
    }

    private func resize() {
        guard let video, let data else { return }
        retry?.cancel()
        guard let host = video.contentOverlayView, !video.videoBounds.isEmpty else {
            isHidden = true
            link?.invalidate()
            link = nil
            retry = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                if !Task.isCancelled { self?.resize() }
            }
            return
        }
        if superview !== host { host.addSubview(self) }
        frame = video.convert(video.videoBounds, to: host)
        let scale = min(window?.backingScaleFactor ?? 1, 1920 / max(bounds.width, bounds.height))
        let size = CGSize(width: round(bounds.width * scale), height: round(bounds.height * scale))
        guard size != pixels else { return refresh() }
        pixels = size
        building?.cancel()
        timeline = nil
        resync()
        guard min(size.width, size.height) >= 1 else { return }
        building = Task { [weak self, source, options] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            let result = await source.timeline(data, pixels: size, options: options)
            guard !Task.isCancelled, let self else { return }
            self.timeline = result
            // A denser layout may exceed the budget. Keep settings accessible
            // for a previously validated source until stop() changes the movie.
            if result != nil, !self.available {
                self.available = true
                self.availabilityChanged(true)
            }
            self.refresh()
        }
    }

    private func resync() {
        _ = revision.advance()
        rendering?.cancel()
        rendering = nil
        sprites.removeAll()
        loadedAt = -.infinity
        recycle(except: [])
        refresh()
    }

    private func refresh() {
        isHidden = !options.enabled || timeline?.layout.items.isEmpty != false ||
            window?.occlusionState.contains(.visible) != true || window?.isMiniaturized == true
        if !isHidden, video?.player?.timeControlStatus == .playing {
            if link == nil {
                let display = displayLink(target: self, selector: #selector(tick))
                display.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60)
                display.add(to: .main, forMode: .common)
                link = display
            }
        } else {
            link?.invalidate()
            link = nil
        }
        tick()
    }

    private func recycle(except visible: Set<Int>) {
        for (index, tile) in active where !visible.contains(index) {
            tile.removeFromSuperlayer()
            tile.contents = nil
            pool.append(tile)
            active[index] = nil
        }
    }

    @objc private func tick() {
        guard !isHidden, let timeline, let time = video?.player?.currentTime().seconds,
              time.isFinite else { return }
        if rendering == nil, time < loadedAt || time >= loadedAt + 0.5 {
            let token = revision.current
            rendering = Task { [weak self] in
                let result = await timeline.sprites(at: time)
                guard let self, self.revision.accepts(token) else { return }
                self.sprites = result
                self.loadedAt = time
                self.rendering = nil
                self.tick()
            }
        }
        let layout = timeline.layout
        let visible = layout.visibleIndices(at: time)
        let resized = scale.update(width: bounds.width, pixelWidth: pixels.width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        recycle(except: Set(visible))
        for index in visible {
            guard let sprite = sprites[index] else { continue }
            let point = sprite.origin(at: time, item: layout.items[index], layout: layout)
            let tile = active[index] ?? pool.popLast() ?? CALayer()
            let attaching = tile.superlayer == nil
            if attaching || resized {
                tile.bounds.size = scale.size(for: sprite.image)
            }
            if attaching {
                active[index] = tile
                tile.contents = sprite.image
                tile.anchorPoint = .zero
                layer?.addSublayer(tile)
            }
            tile.position = CGPoint(x: point.x * scale.pointsPerPixel, y: point.y * scale.pointsPerPixel)
        }
        CATransaction.commit()
    }
}
