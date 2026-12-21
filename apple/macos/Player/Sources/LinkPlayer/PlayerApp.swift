import AppKit

@main
@MainActor
final class PlayerApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let output = DispatchQueue(label: "LinkPlayer.events")
    private var window: PlayerWindow?
    private var closing = false

    static func main() {
        let app = NSApplication.shared
        let delegate = PlayerApp()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Each event fits in PIPE_BUF. A stalled or disconnected parent must
        // never block shutdown or leave an orphan playing.
        signal(SIGPIPE, SIG_IGN)
        guard fcntl(STDOUT_FILENO, F_SETFL, O_NONBLOCK) == 0 else { return finish(0) }
        output.async {
            do {
                try FileHandle.standardOutput.write(contentsOf: Event(type: .ready, id: 0).line())
                DispatchQueue.main.async { self.listen() }
            } catch {
                DispatchQueue.main.async { self.finish(0) }
            }
        }
    }

    private func listen() {
        DispatchQueue.global(qos: .userInitiated).async {
            Input.listen(on: .standardInput) { command in
                // Apply backpressure on the reader, never on AppKit.
                DispatchQueue.main.sync { self.handle(command) }
            }
        }
    }

    private func handle(_ command: Command) -> Bool {
        guard !closing else { return false }
        switch command {
        case .open(let id, let movie):
            if window == nil {
                window = PlayerWindow()
                window?.delegate = self
                window?.send = { [weak self] in self?.send($0) }
            }
            window?.open(movie, id: id)
        case .focus(let id):
            if let window {
                window.focus()
            } else {
                send(Event(type: .error, id: id, code: .noMovie))
            }
        case .invalid(let id): send(Event(type: .error, id: id, code: .invalidRequest))
        case .close(let id): finish(id)
        case .eof: finish(window?.requestID ?? 0)
        }
        return !closing
    }

    private func send(_ event: Event) {
        guard !closing else { return }
        output.async {
            do {
                try FileHandle.standardOutput.write(contentsOf: event.line())
            } catch {
                DispatchQueue.main.async { self.finish(event.id) }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        finish(window?.requestID ?? 0)
    }

    private func finish(_ id: Int) {
        guard !closing else { return }
        send(Event(type: .closed, id: id))
        closing = true
        window?.reset()
        output.async {
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}
