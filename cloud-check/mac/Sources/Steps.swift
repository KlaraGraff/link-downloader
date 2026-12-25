import XCTest

/// Runs a list of UI steps (JSON in STEPS) against an app that is already running. Hosted runners only.
final class Steps: XCTestCase {
    func out(_ s: String) { print("LDX|" + s.replacingOccurrences(of: "\n", with: "\\n")); fflush(stdout) }

    func testSteps() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        let steps = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(env["STEPS"]).utf8)) as? [[String: Any]])
        let app: XCUIApplication
        if let id = env["APP_ID"], !id.isEmpty {
            app = id.hasPrefix("/") ? XCUIApplication(url: URL(fileURLWithPath: id)) : XCUIApplication(bundleIdentifier: id)
        } else {
            app = XCUIApplication(url: URL(fileURLWithPath: "/Applications/链接解析下载器.app"))
        }
        guard app.state != .notRunning else { out("FAIL app is not running"); return XCTFail("app is not running") }
        if env["NO_ACTIVATE"] == nil { app.activate() }
        for (n, step) in steps.enumerated() {
            let what = step["do"] as? String ?? "", text = step["text"] as? String ?? ""
            let optional = step["optional"] as? Bool ?? false
            let timeout = step["timeout"] as? Double ?? 10
            var ok = true
            func find() -> XCUIElement {
                let op = step["op"] as? String ?? "=="
                let asked = step["kind"] as? String ?? ""
                // BEGINSWITH on a value that is a number raises inside XCTest's helper and ends the app, so only labels may use value.
                let fields = op == "==" ? ["title", "label", "value"] : asked == "text" ? ["value", "label"] : ["title", "label"]
                var format = "(" + fields.map { "\($0) \(op) %@" }.joined(separator: " OR ") + ")"
                if let id = step["id"] as? String { format += " AND identifier ENDSWITH '\(id)'" }
                if let id = step["notId"] as? String { format += " AND NOT (identifier ENDSWITH '\(id)')" }
                let kind: XCUIElement.ElementType = asked == "button" ? .button : asked == "text" ? .staticText : .any
                let all = app.windows.descendants(matching: kind).matching(NSPredicate(format: format, argumentArray: fields.map { _ in text }))
                return all.element(boundBy: step["index"] as? Int ?? 0)
            }
            switch what {
            case "wait": ok = find().waitForExistence(timeout: timeout)
            case "gone": ok = find().waitForNonExistence(timeout: timeout)
            case "click":
                let e = find()
                ok = e.waitForExistence(timeout: timeout)
                if ok { e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click() }
            case "key":
                var flags: XCUIElement.KeyModifierFlags = []
                for m in step["mods"] as? [String] ?? [] { flags.insert(["cmd": .command, "ctrl": .control, "alt": .option, "shift": .shift][m]!) }
                let named: [String: XCUIKeyboardKey] = ["esc": .escape, "return": .return]
                if let k = named[text] { app.typeKey(k, modifierFlags: flags) } else { app.typeKey(text, modifierFlags: flags) }
            case "type": app.typeText(text)
            case "sleep": RunLoop.current.run(until: Date().addingTimeInterval(timeout))
            case "menu":    // context menu of the found row; Qt never posts AXMenuOpened, so no rightClick()
                let e = find()
                ok = e.waitForExistence(timeout: timeout)
                if ok {
                    XCUIElement.perform(withKeyModifiers: .control) {
                        let pt = e.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
                        pt.click(forDuration: 0.1, thenDragTo: pt.withOffset(CGVector(dx: 1, dy: 1)))
                    }
                }
            case "item":
                let item = app.menuItems[text].firstMatch
                ok = item.waitForExistence(timeout: timeout)
                if !ok { out("TREE " + app.debugDescription) }
                if ok {
                    let r = item.frame, w = app.windows.firstMatch, o = w.frame.origin
                    w.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: r.midX - o.x, dy: r.midY - o.y)).click()
                }
            case "moving":  // the picture of the front window changes by itself: a video is playing
                let w = app.windows.firstMatch
                ok = w.waitForExistence(timeout: timeout)
                if ok {
                    let a = w.screenshot().pngRepresentation
                    RunLoop.current.run(until: Date().addingTimeInterval(2))
                    ok = a != w.screenshot().pngRepresentation
                }
            case "texts":
                for e in app.windows.descendants(matching: .staticText).allElementsBoundByIndex.prefix(150) {
                    let v = e.value as? String ?? ""
                    out("TEXT \(v.isEmpty ? e.label : v)")
                }
            case "tree": out("TREE " + app.debugDescription)
            default: ok = false
            }
            out("\(ok ? "OK" : optional ? "NO" : "FAIL") \(n) \(what) \(text)")
            if !ok && !optional { return XCTFail("step \(n) \(what) \(text)") }
        }
        out("DONE")
    }
}
