import AppKit
import SwiftUI

/// The phone on your desk: the rounded picture itself, with a glass strip
/// above it (traffic lights and name) and glass groups of buttons beside it.
/// The window is see-through around them. Mouse and keyboard become touches
/// and key events on the phone.
///
/// Shortcuts (⌘ so they don't collide with typing into the phone):
///   ⌘B back · ⌘H home · ⌘R recent apps · ⌘N notifications · ⌘P power ·
///   ⌘O phone screen off/on (mirroring continues) · right-click = back
final class SessionWindow: NSWindow, NSWindowDelegate {
    let player = H264Player(frame: NSRect(x: 0, y: 0, width: 360, height: 780))
    var session: Session?
    var onClose: (() -> Void)?
    private var screenOff = false
    /// Back, Home, volume…: beside the picture, or under it when it's sideways (never over it).
    private(set) lazy var controlBar = ControlBar(owner: self)
    private var sizedOnce = false
    /// How tall it was before the picture turned sideways.
    private var upright: CGFloat?
    private let frameKey: String
    /// The app this window is for, or nil for the whole phone.
    let app: String?
    private let desk: DeskView
    let input: InputView
    private lazy var reconnectNote: ReconnectNote = {
        let note = ReconnectNote(frame: input.bounds)
        note.autoresizingMask = [.width, .height]
        input.addSubview(note)
        return note
    }()

    /// The last picture stays up, dimmed, with a note over it, until video is back.
    func showReconnecting(_ on: Bool) { reconnectNote.show(on) }

    /// A line over the foot of the picture; nil hides it. `seconds`: hide by itself after that.
    func showNote(_ text: String?, for seconds: Double? = nil) { input.note(text, for: seconds) }

    /// `app`: the package when this shows one app on a screen of its own.
    init(app: String? = nil, title: String) {
        self.app = app
        frameKey = app.map { "appWindowFrame." + $0 } ?? "mirrorWindowFrame"
        input = InputView(player: player)
        desk = DeskView(video: input, title: title)
        super.init(contentRect: NSRect(origin: .zero, size: DeskView.windowSize(videoHeight: 780, aspect: 0.46)),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        self.title = title
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false                        // the picture has its own; the window's would outline the gaps
        input.owner = self
        desk.setBar(controlBar)
        contentView = desk
        delegate = self
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true           // for hover
        center()
    }

    /// Keeps the picture at the phone's shape while resizing, from whichever
    /// edge is being dragged.
    func windowWillResize(_ sender: NSWindow, to size: NSSize) -> NSSize {
        guard desk.aspect > 0, !styleMask.contains(.fullScreen) else { return size }
        let byWidth = abs(size.width - frame.width) > abs(size.height - frame.height)
        let height = byWidth ? DeskView.videoHeight(windowWidth: size.width, aspect: desk.aspect)
                             : size.height - DeskView.around(desk.aspect).height
        return DeskView.windowSize(videoHeight: max(height, smallest), aspect: desk.aspect)
    }

    // MARK: - Resizing
    //
    // Done here and not by macOS, which resizes from the window's own border.
    // That border is invisible, and some way off the picture (past the buttons,
    // on the right). So the picture's edges and corners are what you grab.

    struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1), right = Edges(rawValue: 2), top = Edges(rawValue: 4), bottom = Edges(rawValue: 8)
    }
    private struct Resize { let edges: Edges, mouse: NSPoint, frame: NSRect, height: CGFloat }
    private var resize: Resize?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown where !styleMask.contains(.fullScreen):
            let edges = desk.edges(at: event.locationInWindow)
            guard !edges.isEmpty else {
                if desk.isEmpty(at: event.locationInWindow) { return }      // the see-through parts do nothing
                break
            }
            resize = Resize(edges: edges, mouse: NSEvent.mouseLocation, frame: frame, height: desk.picture.height)
            desk.showHandle(at: edges, dragging: true)
            NSApp.activate(ignoringOtherApps: true)
            makeKeyAndOrderFront(nil)
            return
        case .leftMouseDragged:
            guard let start = resize else { break }
            follow(start)
            return
        case .leftMouseUp:
            guard let start = resize else { break }
            follow(start)
            resize = nil
            desk.pointerMoved(to: event.locationInWindow)
            return
        default: break
        }
        super.sendEvent(event)
    }

    var isResizing: Bool { resize != nil }

    /// Always worked out from where the drag began, so nothing adds up or flips
    /// along the way. The side opposite the one you hold stays where it is.
    private func follow(_ start: Resize) {
        let mouse = NSEvent.mouseLocation, aspect = desk.aspect
        let wider = (mouse.x - start.mouse.x) * (start.edges.contains(.left) ? -1 : 1)
        let taller = (mouse.y - start.mouse.y) * (start.edges.contains(.bottom) ? -1 : 1)
        let sideways = !start.edges.isDisjoint(with: [.left, .right]), upDown = !start.edges.isDisjoint(with: [.top, .bottom])
        let growth: CGFloat
        if sideways, upDown { growth = (wider * aspect + taller) / (aspect * aspect + 1) }      // along the corner's own diagonal
        else { growth = sideways ? wider / aspect : taller }
        let area = (screen ?? NSScreen.main)?.visibleFrame ?? start.frame
        let height = max(smallest, min(start.height + growth, max(largest(in: area), smallest)))
        let size = DeskView.windowSize(videoHeight: height, aspect: aspect)
        let new = NSRect(x: start.edges.contains(.left) ? start.frame.maxX - size.width : start.frame.minX,
                         y: start.edges.contains(.top) ? start.frame.minY : start.frame.maxY - size.height,
                         width: size.width, height: size.height)
        guard new != frame else { return }
        setFrame(new, display: false)
        desk.layoutSubtreeIfNeeded()             // the picture, glass and buttons in the same step as the window
        displayIfNeeded()
    }

    /// The green button without full screen: as big as the screen allows.
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame area: NSRect) -> NSRect {
        let size = DeskView.windowSize(videoHeight: largest(in: area), aspect: desk.aspect)
        return NSRect(x: min(frame.minX, area.maxX - size.width), y: area.maxY - size.height, width: size.width, height: size.height)
    }

    func windowDidResize(_ notification: Notification) { desk.needsLayout = true }
    func windowDidBecomeKey(_ notification: Notification) { desk.needsLayout = true }
    func windowDidResignKey(_ notification: Notification) { desk.needsLayout = true }
    func windowDidExitFullScreen(_ notification: Notification) { desk.needsLayout = true }
    func windowDidEnterFullScreen(_ notification: Notification) { backgroundColor = .black; desk.fullScreen = true }
    func windowWillExitFullScreen(_ notification: Notification) { backgroundColor = .clear; desk.fullScreen = false }

    override func close() {
        rememberFrame()
        super.close()
        onClose?()
    }

    private func rememberFrame() {
        // Only the upright shape: a landscape app shouldn't decide next time's size.
        guard sizedOnce, desk.aspect < 1, !styleMask.contains(.fullScreen) else { return }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: frameKey)
    }

    /// Room for every button: beside an upright picture, or under a wide one.
    private var smallest: CGFloat {
        let bar = controlBar.length
        return desk.aspect < 1 ? max(bar, 260) : max(bar / desk.aspect, 200)
    }

    private func largest(in area: NSRect) -> CGFloat {
        let around = DeskView.around(desk.aspect)
        return min(area.height - around.height, (area.width - around.width) / desk.aspect)
    }

    /// Fits the window to the video's shape. The first time in a session it
    /// goes where it was last closed; after that your own size is kept (the
    /// phone says its size again whenever the stream restarts).
    func apply(videoWidth: Int, videoHeight: Int) {
        guard videoWidth > 0, videoHeight > 0 else { return }
        let aspect = CGFloat(videoWidth) / CGFloat(videoHeight)
        // Rounded sizes differ slightly between quality levels: same shape.
        let sameShape = sizedOnce && abs(aspect - desk.aspect) < 0.02
        if sizedOnce, desk.aspect < 1, aspect >= 1 { upright = frame.height }
        desk.aspect = aspect
        contentMinSize = DeskView.windowSize(videoHeight: smallest, aspect: aspect)
        if sameShape || styleMask.contains(.fullScreen) { return }
        if !sizedOnce, aspect < 1, let text = UserDefaults.standard.string(forKey: frameKey) {
            let saved = NSRectFromString(text)
            // Not if that screen is gone.
            if saved.height > 200, NSScreen.screens.contains(where: { $0.visibleFrame.intersection(saved).width > saved.width * 0.6 && $0.visibleFrame.height >= saved.height * 0.9 }) {
                sizedOnce = true
                let size = DeskView.windowSize(videoHeight: max(saved.height - DeskView.around(aspect).height, smallest), aspect: aspect)
                setFrame(NSRect(x: saved.minX, y: saved.maxY - size.height, width: size.width, height: size.height), display: true)
                return
            }
        }
        sizedOnce = true
        let area = (screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // A phone turned sideways can be wider than a small screen has room for.
        var height = max(min(CGFloat(videoHeight), area.height * 0.85, largest(in: area)), smallest)
        // Turned back upright: as tall as before.
        if aspect < 1, let before = upright { height = before - DeskView.around(aspect).height; upright = nil }
        let size = DeskView.windowSize(videoHeight: height, aspect: aspect)
        // It grows to the right and down from where it is: bring it back if that's off the screen.
        setFrame(NSRect(x: max(area.minX, min(frame.minX, area.maxX - size.width)),
                        y: max(area.minY, min(frame.maxY, area.maxY) - size.height), width: size.width, height: size.height), display: true)
    }

    // MARK: - Actions

    func pressKey(_ keycode: Int32, meta: Int32 = 0) {
        session?.send(ScrcpyProtocol.key(down: true, keycode: keycode, meta: meta))
        session?.send(ScrcpyProtocol.key(down: false, keycode: keycode, meta: meta))
    }

    /// One of the bar's buttons.
    func barAction(_ action: ControlBar.Action) {
        guard let session = session else { return }
        switch action {
        case .back: pressKey(AndroidKey.back)
        case .home: pressKey(AndroidKey.home)
        case .recents: pressKey(AndroidKey.appSwitch)
        case .volumeUp: pressKey(24)
        case .volumeDown: pressKey(25)
        case .rotate: session.send(ScrcpyProtocol.simple(11))          // scrcpy ROTATE_DEVICE
        case .screenshot: pressKey(120)                               // KEYCODE_SYSRQ
        case .notifications: session.send(ScrcpyProtocol.simple(ScrcpyProtocol.expandNotificationPanel))
        case .files: Task { @MainActor in BridgeController.shared.openPhoneFiles() }
        // The phone's own power key: wakes it, or locks it. For phones where
        // tapping the picture doesn't wake the screen (no tap-to-wake).
        case .power: pressKey(AndroidKey.power)
        case .screenOff:
            screenOff.toggle()
            session.send(ScrcpyProtocol.displayPower(on: !screenOff))
        }
    }

    /// ⌘ shortcuts. Here rather than in keyDown, because the app's menus get
    /// them before keyDown does: the Edit menu swallowed ⌘V, ⌘C, ⌘X, ⌘A and ⌘Z
    /// (greyed out, since no text field is focused) and ⌘H hid Bridge.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard event.type == .keyDown, flags == .command, let session = session,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return super.performKeyEquivalent(with: event) }   // lowercased: Caps Lock
        switch key {
        case "b": pressKey(AndroidKey.back)
        // An app's own screen has no home screen, and the phone's screen isn't this window's business.
        case "h", "r", "p", "n", "o": if app == nil { phoneShortcut(key, session) }
        // The usual Mac editing keys, as the Ctrl ones Android apps know.
        case "v": Task { @MainActor in BridgeController.shared.pasteIntoPhone(self) }
        case "c", "x", "a", "z":
            guard let c = key.first, let code = AndroidKey.keycode(forCharacter: c) else { return false }
            pressKey(code, meta: AndroidKey.metaCtrl)
        default: return super.performKeyEquivalent(with: event)   // ⌘W, ⌘Q, ⌘M…
        }
        return true
    }

    private func phoneShortcut(_ key: String, _ session: Session) {
        switch key {
        case "h": pressKey(AndroidKey.home)
        case "r": pressKey(AndroidKey.appSwitch)
        case "p": pressKey(AndroidKey.power)
        case "n": session.send(ScrcpyProtocol.simple(ScrcpyProtocol.expandNotificationPanel))
        default:
            screenOff.toggle()
            session.send(ScrcpyProtocol.displayPower(on: !screenOff))
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let session = session else { return }
        let flags = event.modifierFlags
        if flags.contains(.command) { super.keyDown(with: event); return }   // ours went through performKeyEquivalent

        var meta: Int32 = 0
        if flags.contains(.shift) { meta |= AndroidKey.metaShift }
        if flags.contains(.control) { meta |= AndroidKey.metaCtrl }
        if flags.contains(.option) { meta |= AndroidKey.metaAlt }

        if let special = specialKey(event.keyCode) {
            session.send(ScrcpyProtocol.key(down: true, keycode: special, meta: meta))
            return
        }
        guard let chars = event.charactersIgnoringModifiers, let c = chars.first else { return }
        if let code = AndroidKey.keycode(forCharacter: c) {
            if c.isUppercase { meta |= AndroidKey.metaShift }
            session.send(ScrcpyProtocol.key(down: true, keycode: code, meta: meta))
        } else if let text = event.characters, !flags.contains(.control) {
            session.send(ScrcpyProtocol.text(text))
        }
    }

    override func keyUp(with event: NSEvent) {
        guard let session = session, !event.modifierFlags.contains(.command) else { return }
        var meta: Int32 = 0
        if event.modifierFlags.contains(.shift) { meta |= AndroidKey.metaShift }
        if event.modifierFlags.contains(.control) { meta |= AndroidKey.metaCtrl }
        if let special = specialKey(event.keyCode) {
            session.send(ScrcpyProtocol.key(down: false, keycode: special, meta: meta))
        } else if let c = event.charactersIgnoringModifiers?.first, let code = AndroidKey.keycode(forCharacter: c) {
            if c.isUppercase { meta |= AndroidKey.metaShift }
            session.send(ScrcpyProtocol.key(down: false, keycode: code, meta: meta))
        }
    }

    /// Mac virtual keycodes → Android keycodes for non-character keys.
    private func specialKey(_ code: UInt16) -> Int32? {
        switch code {
        case 36, 76: return AndroidKey.enter
        case 51: return AndroidKey.del
        case 117: return AndroidKey.forwardDel
        case 53: return AndroidKey.escape
        case 48: return AndroidKey.tab
        case 49: return AndroidKey.space
        case 126: return AndroidKey.dpadUp
        case 125: return AndroidKey.dpadDown
        case 123: return AndroidKey.dpadLeft
        case 124: return AndroidKey.dpadRight
        case 115: return AndroidKey.moveHome
        case 119: return AndroidKey.moveEnd
        case 116: return AndroidKey.pageUp
        case 121: return AndroidKey.pageDown
        default: return nil
        }
    }
}

/// The view that receives mouse events. Flipped so (0,0) is top-left like the phone.
final class InputView: NSView {
    private let player: H264Player
    unowned var owner: SessionWindow!

    init(player: H264Player) {
        self.player = player
        super.init(frame: player.frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        autoresizesSubviews = true
        addSubview(player)
        registerForDraggedTypes([.fileURL])   // drop files to send them to the phone
    }

    // MARK: - Dropping files onto the phone

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
              owner.session != nil else { return false }
        drop(urls)
        return true
    }

    func drop(_ urls: [URL]) {
        guard let session = owner.session else { return }
        noteModel.sending += 1
        session.pushFiles(urls) { [weak self] message in
            DispatchQueue.main.async {
                session.onLog?(message)
                self?.noteModel.sending -= 1
                self?.note(message, for: 4)
            }
        }
    }

    /// Files on their way, or a short message, over the foot of the picture.
    private let noteModel = NoteModel()
    private lazy var noteView: NoteHost = {
        let view = NoteHost(rootView: NoteView(model: noteModel))
        if #available(macOS 13.3, *) { view.safeAreaRegions = [] }
        addSubview(view)
        return view
    }()

    func note(_ text: String?, for seconds: Double?) { noteModel.show(text, for: seconds) }

    /// Video sizes are rounded, and Android fills what's left over with a thin
    /// black line. The picture spills this much over each edge, which hides it.
    private static let spill: CGFloat = 0.003

    override func layout() {
        super.layout()
        player.frame = bounds.insetBy(dx: -bounds.width * Self.spill, dy: -bounds.height * Self.spill)
        let height = min(bounds.height, 110)
        noteView.frame = NSRect(x: 12, y: bounds.height - height - 12, width: bounds.width - 24, height: height)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// View point → phone video coordinates (the window keeps the video's aspect, so it's a plain scale, less the spill).
    private func position(for event: NSEvent) -> ScrcpyProtocol.Position? {
        guard let session = owner.session, session.videoWidth > 0 else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        func along(_ part: CGFloat) -> CGFloat { (part + Self.spill) / (1 + 2 * Self.spill) }
        let x = Int32((along(p.x / bounds.width) * CGFloat(session.videoWidth)).rounded())
        let y = Int32((along(p.y / bounds.height) * CGFloat(session.videoHeight)).rounded())
        return ScrcpyProtocol.Position(x: x, y: y, width: session.videoWidth, height: session.videoHeight)
    }

    override func mouseDown(with event: NSEvent) {
        guard let p = position(for: event) else { return }
        owner.session?.send(ScrcpyProtocol.touch(action: ScrcpyProtocol.actionDown, at: p, pressed: true))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let p = position(for: event) else { return }
        owner.session?.send(ScrcpyProtocol.touch(action: ScrcpyProtocol.actionMove, at: p, pressed: true))
    }

    override func mouseUp(with event: NSEvent) {
        guard let p = position(for: event) else { return }
        owner.session?.send(ScrcpyProtocol.touch(action: ScrcpyProtocol.actionUp, at: p, pressed: false))
    }

    override func mouseMoved(with event: NSEvent) {
        owner.controlBar.wake()   // the pointer's here: bring the bar back
        guard let p = position(for: event) else { return }
        owner.session?.send(ScrcpyProtocol.hover(at: p))
    }

    override func rightMouseDown(with event: NSEvent) {
        owner.session?.send(ScrcpyProtocol.back(down: true))
    }

    override func rightMouseUp(with event: NSEvent) {
        owner.session?.send(ScrcpyProtocol.back(down: false))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let p = position(for: event) else { return }
        // Trackpads report pixel deltas; wheels report lines. Either way Android
        // wants "notches": scale so a normal flick is a couple of units.
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 / 20 : 1.0
        let h = Float(event.scrollingDeltaX * scale)
        let v = Float(event.scrollingDeltaY * scale)
        guard h != 0 || v != 0 else { return }
        owner.session?.send(ScrcpyProtocol.scroll(at: p, h: h, v: v))
    }
}


final class NoteModel: ObservableObject {
    @Published var text: String?
    /// Drops on this window still being sent.
    @Published var sending = 0
    private var hide: DispatchWorkItem?

    func show(_ text: String?, for seconds: Double?) {
        hide?.cancel()
        self.text = text
        guard text != nil, let seconds = seconds else { return }
        let work = DispatchWorkItem { [weak self] in self?.text = nil }
        hide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

/// On a dark plate, whatever the phone is showing under it.
struct NoteView: View {
    @ObservedObject var model: NoteModel
    @ObservedObject var transfers = Transfers.shared

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            if model.sending > 0, let now = transfers.now {
                TransferView(now: now, narrow: true).plate()
            } else if let text = model.text {
                Text(text).font(.system(size: 12)).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading).plate()
            }
        }
    }
}

private extension View {
    func plate() -> some View {
        padding(.horizontal, 14).padding(.vertical, 11)
            .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .environment(\.colorScheme, .dark)
    }
}

/// Only the Cancel button takes clicks; the rest go to the phone underneath.
final class NoteHost: NSHostingView<NoteView> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard rootView.model.sending > 0, Transfers.shared.now != nil else { return nil }
        let at = convert(point, from: superview)
        return at.x > bounds.width - 44 ? super.hitTest(point) : nil
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}


/// "Reconnecting…" with a spinner, on the same dark plate as the transfer bar,
/// over the dimmed last picture.
final class ReconnectNote: NSView {
    private let spinner = NSProgressIndicator()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        isHidden = true
        alphaValue = 0

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.appearance = NSAppearance(named: .darkAqua)     // a light spinner, whatever the Mac's theme
        let label = NSTextField(labelWithString: "Reconnecting…")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        let row = NSStackView(views: [spinner, label])
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 16)
        row.wantsLayer = true
        row.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
        row.layer?.cornerRadius = 14
        row.layer?.cornerCurve = .continuous
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([row.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     row.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Touches would go nowhere now; don't let them queue up on the picture.
    override func mouseDown(with event: NSEvent) {}

    func show(_ on: Bool) {
        guard on == isHidden else { return }
        if on { isHidden = false; spinner.startAnimation(nil) }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; animator().alphaValue = on ? 1 : 0 }) { [weak self] in
            guard let self = self, !on, self.alphaValue == 0 else { return }
            self.isHidden = true
            self.spinner.stopAnimation(nil)
        }
    }
}


/// The buttons: Back, Home, Recents; volume; rotate, screenshot,
/// notifications, files; power, screen off. Each group is a capsule of glass.
/// They fade to a faint strip after a few seconds without the pointer, and
/// come back when it moves over the window. Tooltips name each one and its
/// shortcut.
final class ControlBar: NSView {
    static let width: CGFloat = 40
    fileprivate static let button: CGFloat = 32, padding: CGFloat = 5, gap: CGFloat = 8

    enum Action { case back, home, recents, volumeUp, volumeDown, rotate, screenshot, notifications, files, power, screenOff }
    struct Item { let symbol: String, tip: String, action: Action }

    private var fadeWork: DispatchWorkItem?
    private var pointerInside = false
    private let groups: [[Item]]
    private let host: FirstClickHost<ControlButtons>
    private let press: (Action) -> Void

    /// How long it is, along the picture's edge.
    var length: CGFloat {
        groups.reduce(-Self.gap) { $0 + CGFloat($1.count) * Self.button + 2 * Self.padding + Self.gap }
    }
    /// Under the picture instead of beside it.
    var sideways = false {
        didSet { if sideways != oldValue { host.rootView = ControlButtons(groups: groups, sideways: sideways, press: press) } }
    }

    init(owner: SessionWindow) {
        // One app has no Home, no recents, no screen of the phone's to switch off.
        groups = owner.app != nil ? [
            [Item(symbol: "chevron.backward", tip: "Back · ⌘B", action: .back)],
            [Item(symbol: "folder", tip: "Phone files", action: .files)],
        ] : [
            [Item(symbol: "chevron.backward", tip: "Back · ⌘B", action: .back),
             Item(symbol: "circle", tip: "Home · ⌘H", action: .home),
             Item(symbol: "square.on.square", tip: "Recent apps · ⌘R", action: .recents)],
            [Item(symbol: "speaker.wave.3", tip: "Volume up", action: .volumeUp),
             Item(symbol: "speaker.wave.1", tip: "Volume down", action: .volumeDown)],
            [Item(symbol: "rotate.right", tip: "Rotate", action: .rotate),
             Item(symbol: "camera", tip: "Screenshot", action: .screenshot),
             Item(symbol: "bell", tip: "Notifications · ⌘N", action: .notifications),
             Item(symbol: "folder", tip: "Phone files", action: .files)],
            [Item(symbol: "power", tip: "Power (wake or lock the phone) · ⌘P", action: .power),
             Item(symbol: "rectangle.slash", tip: "Phone screen off, keep mirroring · ⌘O", action: .screenOff)],
        ]
        press = { [weak owner] action in owner?.barAction(action); owner?.controlBar.wake() }
        host = FirstClickHost(rootView: ControlButtons(groups: groups, sideways: false, press: press))
        if #available(macOS 13.3, *) { host.safeAreaRegions = [] }
        super.init(frame: .zero)
        host.autoresizingMask = [.width, .height]
        addSubview(host)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        wake()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with event: NSEvent) { pointerInside = true; wake() }
    override func mouseExited(with event: NSEvent) { pointerInside = false; wake() }

    /// Full strength now, faint again after 3 s unless the pointer is on the bar.
    func wake() {
        fadeWork?.cancel()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; animator().alphaValue = 1 }
        guard !pointerInside else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.pointerInside else { return }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.4; self.animator().alphaValue = 0.45 }
        }
        fadeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }
}

struct ControlButtons: View {
    let groups: [[ControlBar.Item]]
    let sideways: Bool
    let press: (ControlBar.Action) -> Void

    var body: some View {
        let outer = sideways ? AnyLayout(HStackLayout(spacing: ControlBar.gap)) : AnyLayout(VStackLayout(spacing: ControlBar.gap))
        let inner = sideways ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        outer {
            ForEach(groups.indices, id: \.self) { g in
                inner {
                    ForEach(groups[g], id: \.symbol) { item in
                        Button { press(item.action) } label: {
                            Image(systemName: item.symbol).font(.system(size: 14))
                                .frame(width: sideways ? ControlBar.button : ControlBar.width,
                                       height: sideways ? ControlBar.width : ControlBar.button)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(item.tip)
                        .accessibilityLabel(item.tip)
                    }
                }
                .padding(sideways ? .horizontal : .vertical, ControlBar.padding)
                .glassPanel(cornerRadius: ControlBar.width / 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Buttons that work on the first click, also while another app is in front.
final class FirstClickHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Layout

/// Places the strip, the picture and the buttons, and draws the picture's shadow.
final class DeskView: NSView {
    static let strip: CGFloat = 36, stripGap: CGFloat = 8, barGap: CGFloat = 10
    /// Room for the shadow to fall in, left, right and below.
    static let edge: CGFloat = 14

    private let video: InputView
    private let title: TitleStrip
    private var bar: ControlBar?
    private let shade = CALayer()
    /// The curved line outside a corner: grab here to resize.
    private let handle = CAShapeLayer()
    private var handleAt: SessionWindow.Edges = [.right, .bottom]
    /// The picture's width over its height.
    var aspect: CGFloat = 0.46 { didSet { bar?.sideways = aspect >= 1; needsLayout = true } }
    var fullScreen = false { didSet { title.isHidden = fullScreen; shade.isHidden = fullScreen; needsLayout = true } }

    /// What the window has around the picture.
    static func around(_ aspect: CGFloat) -> NSSize {
        let bar = ControlBar.width + barGap
        return aspect < 1 ? NSSize(width: edge + bar + 2, height: strip + stripGap + edge)
                          : NSSize(width: 2 * edge, height: strip + stripGap + bar + 2)
    }
    static func windowSize(videoHeight h: CGFloat, aspect: CGFloat) -> NSSize {
        let a = around(aspect)
        return NSSize(width: (h * aspect + a.width).rounded(), height: (h + a.height).rounded())
    }
    static func videoHeight(windowWidth w: CGFloat, aspect: CGFloat) -> CGFloat { (w - around(aspect).width) / aspect }

    init(video: InputView, title: String) {
        self.video = video
        self.title = TitleStrip(title)
        super.init(frame: .zero)
        wantsLayer = true
        shade.shadowColor = .black
        shade.shadowOpacity = 0.35
        shade.shadowRadius = 9
        shade.shadowOffset = CGSize(width: 0, height: -3)
        layer?.addSublayer(shade)
        addSubview(video)
        addSubview(self.title)
        handle.fillColor = nil
        handle.strokeColor = NSColor.white.cgColor
        handle.lineWidth = 4
        handle.lineCap = .round
        handle.shadowOpacity = 0.5
        handle.shadowRadius = 2
        handle.shadowOffset = .zero
        handle.opacity = 0
        layer?.addSublayer(handle)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    // MARK: Grabbing the edges

    /// Where the picture is in the window.
    var picture: NSRect { video.frame }

    /// Nothing of ours there: beside the buttons, or between the pieces.
    func isEmpty(at point: NSPoint) -> Bool {
        !video.frame.contains(point) && !title.frame.contains(point) && bar?.frame.contains(point) != true
    }

    /// Which edges a press at `point` would drag: the picture's, from just inside
    /// it to a little way out, and more generously around the corners.
    func edges(at point: NSPoint) -> SessionWindow.Edges {
        let f = video.frame, near: CGFloat = 30
        guard !fullScreen, f.width > 1, bar?.frame.contains(point) != true else { return [] }
        let head = title.frame
        // macOS resizes from the window's own corners too, out here where nothing
        // shows. Take those presses, so it's always done the one way.
        let c = bounds, reach: CGFloat = 22
        if point.x < reach || point.x > c.maxX - reach, point.y < reach || point.y > c.maxY - reach, !f.contains(point), !head.contains(point) {
            return [point.x < reach ? .left : .right, point.y < reach ? .bottom : .top]
        }
        var on: SessionWindow.Edges = []
        if point.x < f.minX + 2 { on.insert(.left) }
        // The gap before the buttons, and the window's own far edge.
        if (point.x > f.maxX - 2 && point.x < f.maxX + DeskView.barGap) || point.x > bounds.maxX - 5 { on.insert(.right) }
        if point.y < f.minY + 2 && (aspect < 1 || point.y > f.minY - DeskView.barGap || point.y < 5) { on.insert(.bottom) }
        if point.y > head.maxY - 4 { on.insert(.top) }
        // The picture's corners are round: what's outside the curve is the corner's.
        let r = cornerRadius
        if on.isEmpty, point.y < f.minY + r, point.x < f.minX + r || point.x > f.maxX - r {
            let left = point.x < f.midX
            let middle = NSPoint(x: left ? f.minX + r : f.maxX - r, y: f.minY + r)
            if hypot(point.x - middle.x, point.y - middle.y) > r - 2 { on = [left ? .left : .right, .bottom] }
        }
        guard !on.isEmpty else { return [] }
        // Close to a corner, an edge is the corner.
        if !on.isDisjoint(with: [.left, .right]) {
            if point.y < f.minY + near { on.insert(.bottom) } else if point.y > head.maxY - near / 2 { on.insert(.top) }
        } else {
            if point.x < f.minX + near { on.insert(.left) } else if point.x > f.maxX - near { on.insert(.right) }
        }
        return on
    }

    private var cornerRadius: CGFloat { fullScreen ? 0 : min(34, min(video.frame.width, video.frame.height) * 0.117) }

    override func mouseEntered(with event: NSEvent) { pointerMoved(to: event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { pointerMoved(to: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) {
        guard (window as? SessionWindow)?.isResizing != true else { return }
        show(0)
        if cursorSet { NSCursor.arrow.set(); cursorSet = false }
    }
    private var cursorSet = false

    func pointerMoved(to point: NSPoint) {
        guard (window as? SessionWindow)?.isResizing != true else { return }
        let on = edges(at: point)
        if on.isEmpty {
            handleAt = [.right, .bottom]
            placeHandle()
            show(fullScreen ? 0 : 0.45)
            if cursorSet { NSCursor.arrow.set(); cursorSet = false }
        } else {
            showHandle(at: on, dragging: false)
        }
    }

    func showHandle(at edges: SessionWindow.Edges, dragging: Bool) {
        handleAt = edges == [.left, .bottom] ? edges : [.right, .bottom]
        placeHandle()
        show(1)
        Self.cursor(edges).set()
        cursorSet = true
    }

    private func show(_ opacity: Float) {
        guard handle.opacity != opacity else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        handle.opacity = opacity
        CATransaction.commit()
    }

    /// Follows the picture's own curve, a little outside it.
    private func placeHandle() {
        let f = video.frame, r = cornerRadius, left = handleAt.contains(.left)
        let middle = CGPoint(x: left ? f.minX + r : f.maxX - r, y: f.minY + r)
        let path = CGMutablePath()
        let from: CGFloat = left ? 200 : 290, to: CGFloat = left ? 250 : 340
        path.addArc(center: middle, radius: r + 6, startAngle: from * .pi / 180, endAngle: to * .pi / 180, clockwise: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        handle.path = path
        CATransaction.commit()
    }

    private static func cursor(_ edges: SessionWindow.Edges) -> NSCursor {
        if #available(macOS 15.0, *) {
            let at: NSCursor.FrameResizePosition
            switch edges {
            case [.left, .top]: at = .topLeft
            case [.right, .top]: at = .topRight
            case [.left, .bottom]: at = .bottomLeft
            case [.right, .bottom]: at = .bottomRight
            case .left: at = .left
            case .right: at = .right
            case .top: at = .top
            default: at = .bottom
            }
            return .frameResize(position: at, directions: .all)
        }
        return edges.isDisjoint(with: [.top, .bottom]) ? .resizeLeftRight : .resizeUpDown
    }
    required init?(coder: NSCoder) { fatalError() }

    func setBar(_ bar: ControlBar) { self.bar = bar; addSubview(bar) }

    override func layout() {
        super.layout()
        let around = fullScreen ? NSSize(width: aspect < 1 ? 2 * (ControlBar.width + 20) : 0, height: aspect < 1 ? 0 : ControlBar.width + 20)
                                : Self.around(aspect)
        // Exactly the video's shape inside whatever there is: clicks are scaled by it.
        let height = max(1, min(bounds.height - around.height, (bounds.width - around.width) / aspect))
        let size = NSSize(width: height * aspect, height: height)
        let origin: NSPoint
        if fullScreen {
            let foot = aspect < 1 ? 0 : ControlBar.width + 20
            origin = NSPoint(x: (bounds.width - size.width) / 2, y: foot + (bounds.height - foot - size.height) / 2)
        } else {
            origin = NSPoint(x: Self.edge, y: bounds.height - Self.strip - Self.stripGap - size.height)
        }
        let frame = NSRect(origin: origin, size: size)
        video.frame = frame
        let radius = cornerRadius
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.layer?.cornerRadius = radius
        shade.frame = frame
        shade.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.commit()
        title.frame = NSRect(x: frame.minX, y: bounds.height - Self.strip, width: size.width, height: Self.strip)
        if let bar = bar {
            let length = min(bar.length, aspect < 1 ? size.height : size.width)
            bar.frame = aspect < 1
                ? NSRect(x: frame.maxX + Self.barGap, y: frame.midY - length / 2, width: ControlBar.width, height: length)
                : NSRect(x: frame.midX - length / 2, y: frame.minY - Self.barGap - ControlBar.width, width: length, height: ControlBar.width)
        }
        title.placeButtons()
        placeHandle()
    }
}

/// The glass strip above the picture: the window's traffic lights and its
/// name. Drag it to move the window.
final class TitleStrip: NSView {
    private struct Label: View {
        let text: String
        var body: some View {
            Text(text).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                .padding(.horizontal, 76)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .glassPanel(cornerRadius: DeskView.strip / 2)
        }
    }

    init(_ title: String) {
        super.init(frame: .zero)
        let host = NSHostingView(rootView: Label(text: title))
        if #available(macOS 13.3, *) { host.safeAreaRegions = [] }
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The window puts its traffic lights in the corner; they belong in the strip.
    func placeButtons() {
        guard let window = window, !window.styleMask.contains(.fullScreen) else { return }
        for (i, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
            guard let button = window.standardWindowButton(kind), let holder = button.superview else { continue }
            button.setFrameOrigin(NSPoint(x: frame.minX + 13 + 21 * CGFloat(i),
                                          y: holder.bounds.height - (DeskView.strip + button.frame.height) / 2))
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: event) }
    }
}
