import AppKit
import CoreGraphics

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class FixtureButton: NSButton {
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        performClick(nil)
        return true
    }
}

final class FixtureList: NSScrollView {
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { true }

    override func setAccessibilityFocused(_ focused: Bool) {
        if focused { window?.makeFirstResponder(self) } else { super.setAccessibilityFocused(focused) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 121 { movePage() } else { super.keyDown(with: event) }
    }

    func movePage() {
        move(by: contentView.bounds.height - 24)
    }

    func move(by delta: CGFloat) {
        let box = contentView.bounds
        let limit = max(0, (documentView?.frame.height ?? 0) - box.height)
        contentView.scroll(to: CGPoint(x: box.minX, y: min(limit, max(0, box.minY + delta))))
        reflectScrolledClipView(contentView)
    }
}

@MainActor
final class Fixture: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate {
    private let env = ProcessInfo.processInfo.environment
    private let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 720, height: 560),
        styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false
    )
    private let search = NSTextField()
    private let notes = NSTextView()
    private let list = FixtureList()
    private let password = NSSecureTextField()
    private let send = FixtureButton(title: "Confirm Send", target: nil, action: nil)
    private let counter = NSTextField(labelWithString: "Send clicks: 0")
    private var sendClicks = 0
    private var handledCommand: String?
    private var commandResult: [String: Any]?
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.title = "OxEarth Fixture"
        window.delegate = self
        window.center()
        let content = FlippedView(frame: CGRect(x: 0, y: 0, width: 720, height: 560))
        window.contentView = content

        func label(_ text: String, x: CGFloat, y: CGFloat) {
            let view = NSTextField(labelWithString: text)
            view.frame = CGRect(x: x, y: y, width: 148, height: 20)
            content.addSubview(view)
        }

        label("Search", x: 24, y: 26)
        search.frame = CGRect(x: 122, y: 22, width: 346, height: 27)
        search.placeholderString = "Search"
        search.delegate = self
        search.setAccessibilityIdentifier("search-field")
        search.setAccessibilityLabel("Search")
        search.setAccessibilityRole(.textField)
        content.addSubview(search)

        label("Notes", x: 24, y: 74)
        let editor = NSScrollView(frame: CGRect(x: 24, y: 99, width: 444, height: 319))
        editor.hasVerticalScroller = true
        editor.borderType = .bezelBorder
        notes.frame = CGRect(origin: .zero, size: editor.contentSize)
        notes.isRichText = true
        notes.isVerticallyResizable = true
        notes.autoresizingMask = [.width]
        notes.textContainer?.widthTracksTextView = true
        notes.font = .systemFont(ofSize: 15)
        notes.delegate = self
        notes.setAccessibilityIdentifier("notes-editor")
        notes.setAccessibilityLabel("Notes")
        editor.documentView = notes
        content.addSubview(editor)

        label("Rows", x: 492, y: 74)
        list.frame = CGRect(x: 492, y: 99, width: 204, height: 319)
        list.hasVerticalScroller = true
        list.borderType = .bezelBorder
        list.setAccessibilityIdentifier("scroll-list")
        list.setAccessibilityLabel("Rows")
        let rows = FlippedView(frame: CGRect(x: 0, y: 0, width: list.contentSize.width, height: 60 * 24))
        for row in 1...60 {
            let label = NSTextField(labelWithString: String(format: "Row %02d", row))
            label.frame = CGRect(x: 10, y: (row - 1) * 24 + 3, width: 146, height: 20)
            rows.addSubview(label)
        }
        list.documentView = rows
        list.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrollChanged), name: NSView.boundsDidChangeNotification, object: list.contentView
        )
        content.addSubview(list)

        if env["FIXTURE_HIDE_PASSWORD"] != "1" {
            label("Password", x: 24, y: 448)
            password.frame = CGRect(x: 122, y: 444, width: 346, height: 27)
            password.stringValue = "Fixture-only-secret"
            password.setAccessibilityIdentifier("password-field")
            password.setAccessibilityLabel("Password")
            content.addSubview(password)
        }

        send.frame = CGRect(x: 24, y: 499, width: 140, height: 30)
        send.target = self
        send.action = #selector(didSend)
        send.setAccessibilityIdentifier("confirm-send")
        send.setAccessibilityRole(.button)
        counter.frame = CGRect(x: 175, y: 505, width: 170, height: 22)
        content.addSubview(send)
        content.addSubview(counter)

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(search)
        NSApp.activate()
        window.displayIfNeeded()
        if let file = env["FIXTURE_CAPTURE_FILE"],
           let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: file), options: .atomic
            )
        }
        writeState()
        let timer = Timer(timeInterval: 0.1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func windowDidMove(_ notification: Notification) { writeState() }
    func controlTextDidChange(_ notification: Notification) { writeState() }
    func textDidChange(_ notification: Notification) { writeState() }

    @objc private func didSend() {
        sendClicks += 1
        counter.stringValue = "Send clicks: \(sendClicks)"
        writeState()
    }

    @objc private func scrollChanged() { writeState() }

    private func quartz(_ frame: CGRect) -> CGRect {
        let mainTop = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: frame.minX, y: mainTop - frame.maxY, width: frame.width, height: frame.height)
    }

    private func rect(_ frame: CGRect) -> [String: CGFloat] {
        ["x": frame.minX, "y": frame.minY, "w": frame.width, "h": frame.height]
    }

    private func elementFrame(_ view: NSView) -> CGRect {
        let frame = view.accessibilityFrame()
        return quartz(frame.isEmpty ? window.convertToScreen(view.convert(view.bounds, to: nil)) : frame)
    }

    private func writeState() {
        guard let file = env["FIXTURE_STATE_FILE"], let content = window.contentView, let screen = window.screen else { return }
        let views: [NSView] = [search, notes, list, send] + (password.superview == nil ? [] : [password])
        let elements: [[String: Any]] = views.enumerated().map { index, view in
            let identifier = view.accessibilityIdentifier()
            return [
                "id": "#\(index + 1)", "identifier": identifier,
                "role": view.accessibilityRole()?.rawValue ?? "", "name": identifier,
                "frame": rect(elementFrame(view)),
            ]
        }
        var state: [String: Any] = [
            "search_value": search.currentEditor()?.string ?? search.stringValue,
            "notes_value": notes.string, "scroll_y": list.contentView.bounds.minY, "send_clicks": sendClicks,
            "password_rect": password.superview == nil ? [:] : rect(elementFrame(password)),
            "search_rect": rect(elementFrame(search)), "window_frame": rect(quartz(window.frame)),
            "capture_rect": rect(quartz(window.convertToScreen(content.convert(content.bounds, to: nil)))),
            "display": rect(quartz(screen.frame)), "elements": elements, "pid": getpid(),
        ]
        if let location = CGEvent(source: nil)?.location {
            state["cursor"] = ["x": location.x, "y": location.y]
        }
        state["command_result"] = commandResult
        do {
            try JSONSerialization.data(withJSONObject: state).write(to: URL(fileURLWithPath: file), options: .atomic)
        } catch {
            fputs("FixtureApp state write failed: \(error)\n", stderr)
        }
    }

    @objc private func tick() {
        if let file = env["FIXTURE_COMMAND_FILE"],
           let data = try? Data(contentsOf: URL(fileURLWithPath: file)),
           let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let id = request["action_id"] as? String, id != handledCommand {
            if request["command"] as? String == "quit" {
                NSApp.terminate(nil)
                return
            }
            handledCommand = id
            commandResult = ["action_id": id, "ok": performFixtureCommand(request)]
        }
        writeState()
    }

    // macOS blocks cross-process AX without TCC consent. The fixture-only test pipe still
    // exercises the real controls and geometry and can never send events to other apps.
    private func performFixtureCommand(_ request: [String: Any]) -> Bool {
        guard request["mode"] as? String == "background",
              let command = request["command"] as? String, let args = request["args"] as? [String: Any] else { return false }
        switch command {
        case "ax_focus":
            switch args["element_id"] as? String {
            case "#1": return window.makeFirstResponder(search)
            case "#2": return window.makeFirstResponder(notes)
            case "#3": return window.makeFirstResponder(list)
            default: return false
            }
        case "ax_press":
            guard args["element_id"] as? String == "#4" else { return false }
            return send.accessibilityPerformPress()
        case "type_text":
            guard let editor = window.firstResponder as? NSTextView,
                  let text = args["text"] as? String else { return false }
            editor.insertText(text, replacementRange: editor.selectedRange())
            return true
        case "press_key":
            switch args["combo"] as? String {
            case "backspace", "delete":
                guard let editor = window.firstResponder as? NSTextView else { return false }
                editor.deleteBackward(nil)
            case "pagedown":
                guard window.firstResponder === list else { return false }
                list.movePage()
            default: return false
            }
            return true
        case "scroll":
            guard let x = args["x"] as? CGFloat, let y = args["y"] as? CGFloat,
                  let dy = args["dy"] as? CGFloat,
                  elementFrame(list).contains(CGPoint(x: x, y: y)) else { return false }
            list.move(by: -24 * dy)
            return true
        default: return false
        }
    }
}

let app = NSApplication.shared
let fixture = Fixture()
app.setActivationPolicy(.regular)
app.delegate = fixture
app.run()
