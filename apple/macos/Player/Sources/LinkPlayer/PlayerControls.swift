import AppKit
import MediaKit
import SwiftUI

@MainActor
final class PlayerControls: NSObject, NSToolbarDelegate, NSPopoverDelegate, ObservableObject {
    private let toggleID = NSToolbarItem.Identifier("danmaku.toggle")
    private let settingsID = NSToolbarItem.Identifier("danmaku.settings")
    private let toggle = NSButton()
    private let settings = NSButton()
    private let fullScreenID = NSToolbarItem.Identifier("player.fullScreen")
    private let fullScreen = NSButton()
    private let popover = NSPopover()
    private let overlay: OverlayView
    @Published private(set) var options: DanmakuOptions

    init(window: NSWindow, overlay: OverlayView) {
        self.overlay = overlay
        options = overlay.options
        super.init()
        toggle.title = "弹"
        toggle.setButtonType(.toggle)
        toggle.action = #selector(toggleDanmaku)
        toggle.setAccessibilityLabel("显示弹幕")
        settings.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "弹幕设置")
        settings.action = #selector(showSettings)
        settings.toolTip = "弹幕设置"
        settings.setAccessibilityLabel("弹幕设置")
        fullScreen.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right",
                                   accessibilityDescription: "切换全屏幕")
        fullScreen.setAccessibilityLabel("切换全屏幕")
        fullScreen.toolTip = "切换全屏幕 (⌃⌘F)"
        fullScreen.action = #selector(NSWindow.toggleFullScreen(_:))
        for button in [toggle, settings, fullScreen] {
            button.target = self
            button.bezelStyle = .texturedRounded
        }
        fullScreen.target = window
        popover.delegate = self
        popover.behavior = .transient
        let toolbar = NSToolbar(identifier: "Player")
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        overlay.availabilityChanged = { [weak self, weak toolbar] available in
            guard let self else { return }
            if !available { self.dismiss() }
            self.refresh()
            guard let toolbar else { return }
            let installed = toolbar.items.contains { $0.itemIdentifier == self.toggleID }
            guard installed != available else { return }
            if available {
                toolbar.insertItem(withItemIdentifier: self.toggleID, at: 1)
                toolbar.insertItem(withItemIdentifier: self.settingsID, at: 2)
            } else {
                toolbar.removeItem(at: 2)
                toolbar.removeItem(at: 1)
            }
        }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, toggleID, settingsID, fullScreenID]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, fullScreenID]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id {
        case toggleID: item.view = toggle
        case settingsID: item.view = settings
        case fullScreenID: item.view = fullScreen
        default: return nil
        }
        item.label = item.view?.accessibilityLabel() ?? ""
        item.autovalidates = false
        return item
    }

    private func refresh() {
        options = overlay.options
        toggle.state = options.enabled ? .on : .off
        toggle.toolTip = options.enabled ? "隐藏弹幕 (⌘D)" : "显示弹幕 (⌘D)"
        toggle.setAccessibilityValue(options.enabled ? 1 : 0)
    }

    func binding<T>(_ path: WritableKeyPath<DanmakuOptions, T>) -> Binding<T> {
        Binding(get: { self.options[keyPath: path] }, set: { value in
            var next = self.options
            next[keyPath: path] = value
            self.overlay.apply(next)
            self.refresh()
        })
    }

    @objc func toggleDanmaku() {
        guard overlay.available else { return }
        binding(\.enabled).wrappedValue.toggle()
    }

    @objc func showSettings() {
        guard overlay.available else { return }
        if popover.isShown { return dismiss() }
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentViewController = NSHostingController(rootView: PlayerSettings(controls: self))
        guard let anchor = settings.window == nil ? overlay.window?.contentView : settings else { return }
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    var isShowingSettings: Bool { popover.isShown }

    func dismiss() {
        popover.close()
    }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
    }
}

private struct PlayerSettings: View {
    @ObservedObject var controls: PlayerControls

    var body: some View {
        let options = controls.options
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("弹幕设置").font(.headline)
                Spacer()
                Button("完成", action: controls.dismiss).keyboardShortcut(.cancelAction)
            }
            Toggle("显示弹幕", isOn: controls.binding(\.enabled))
            Form {
                LabeledContent("透明度") {
                    Slider(value: controls.binding(\.opacity), in: 0.1...1, step: 0.01)
                        .accessibilityLabel("透明度")
                        .accessibilityValue(Text(options.opacity, format: .percent))
                    Text(options.opacity, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().frame(width: 46, alignment: .trailing)
                }
                LabeledContent("字号") {
                    Slider(value: controls.binding(\.size), in: 0.7...1.6, step: 0.1)
                        .accessibilityLabel("字号")
                        .accessibilityValue(Text(options.size, format: .number.precision(.fractionLength(1))))
                    Text(options.size, format: .number.precision(.fractionLength(1)))
                        .monospacedDigit().frame(width: 46, alignment: .trailing)
                }
                Picker("显示区域", selection: controls.binding(\.area)) {
                    ForEach([25, 50, 75, 100], id: \.self) { Text("\($0)%").tag($0) }
                }
                Picker("密度", selection: controls.binding(\.stride)) {
                    Text("低").tag(4)
                    Text("中").tag(2)
                    Text("高").tag(1)
                }
                Stepper("屏蔽等级 \(options.blockLevel)", value: controls.binding(\.blockLevel), in: 0...10)
            }
            .pickerStyle(.segmented)
        }
        .padding(18)
        .frame(width: 340)
    }
}
