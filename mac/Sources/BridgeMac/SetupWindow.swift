import AppKit
import CoreImage
import SwiftUI

/// The first setup, in two parts: what happens on the phone (get Bridge, follow
/// it), and once the phone asks for the cable, what happens here. Plugging the
/// phone in moves on to the second part by itself. A phone that was plugged in
/// all along may still be busy with its own steps, so then you say when.
@MainActor
final class SetupModel: ObservableObject {
    enum Phone: Equatable { case none, waiting, ready, other(String) }

    @Published private(set) var phone: Phone = .none
    @Published private(set) var phoneName = ""
    /// Nil until the phone has let us look.
    @Published private(set) var installed: Bool?
    @Published var usingTicket = false
    /// The part on the phone is over: you clicked Continue, or plugged it in.
    @Published var continued = false
    /// How often in a row there was no phone. adb needs a moment to see one
    /// that's already there, so only a few times mean it isn't.
    private var unplugged = 0
    @Published private(set) var pasteProblem: String?
    /// Paired without the cable.
    @Published private(set) var byTicket = false
    /// It ran once in this window; a failure is shown, not repeated forever.
    @Published private(set) var tried = false

    private let bridge = BridgeController.shared
    private var watching: Task<Void, Never>?

    func start() {
        guard watching == nil else { return }
        tried = false; usingTicket = false; byTicket = false; continued = false; unplugged = 0; pasteProblem = nil; installed = nil; phone = .none
        bridge.setupFinished = false
        bridge.setupNote = nil
        bridge.clearFailure()
        watching = Task { [weak self] in
            while !Task.isCancelled {
                await self?.look()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    func stop() { watching?.cancel(); watching = nil }

    func again() { tried = false; bridge.clearFailure() }

    func paste() {
        pasteProblem = bridge.pasteTicket() ? nil : bridge.ticketProblem
        if pasteProblem == nil {
            bridge.setupNote = "Mirroring needs the cable once, if you haven't set this phone up before."
            byTicket = true
            bridge.setupFinished = true; usingTicket = false
        }
    }

    /// While it waits for the link: the phone can say why, as long as it's plugged in.
    private func lookAtBluetooth() async {
        guard bridge.useBluetooth, !bridge.bluetoothLinked, !byTicket, let adb = Shell.find("adb") else { return }
        let off = await Task.detached { () -> Bool in
            let phones = BridgeController.usbDevices(in: Shell.run(adb, ["devices", "-l"], timeout: 10).output)
            guard let one = phones.first(where: { $0.state == "device" }) else { return false }
            return Shell.run(adb, ["-s", one.serial, "shell", "content", "query", "--uri", BridgeController.ticketURI], timeout: 10).output.contains("bt=0")
        }.value
        if bridge.phoneBluetoothOff != off { bridge.phoneBluetoothOff = off }
    }

    private func look() async {
        if bridge.setupFinished { return await lookAtBluetooth() }
        guard !usingTicket, !bridge.isBusy, !bridge.isConnected, !bridge.setupFinished, let adb = Shell.find("adb") else { return }
        let seen = await Task.detached { () -> (phones: [BridgeController.USBPhone], installed: Bool?) in
            let phones = BridgeController.usbDevices(in: Shell.run(adb, ["devices", "-l"], timeout: 10).output)
            guard let one = phones.first(where: { $0.state == "device" }) else { return (phones, nil) }
            let path = Shell.run(adb, ["-s", one.serial, "shell", "pm", "path", BridgeController.phonePackage], timeout: 10)
            return (phones, path.output.contains("package:"))
        }.value
        guard !Task.isCancelled else { return }
        if let one = seen.phones.first(where: { $0.state == "device" }) {
            phone = .ready; phoneName = one.name
        } else if let one = seen.phones.first {
            phone = one.state == "unauthorized" || one.state == "authorizing" ? .waiting : .other(one.state)
        } else {
            phone = .none
        }
        installed = seen.installed
        if phone == .none { unplugged += 1 } else {
            if unplugged >= 3 { continued = true }
            unplugged = 0
        }
        if installed == false { continued = false }     // back to the phone's part
        if continued, phone == .ready, installed == true, !tried, !bridge.isBusy {
            tried = true
            bridge.setUpOverUSB()
        }
    }
}

final class SetupWindow: NSWindow {
    let model = SetupModel()

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 720, height: 500),
                   styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        title = "Set Up Your Phone"
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        let host = NSHostingView(rootView: SetupView(bridge: .shared, model: model))
        if #available(macOS 13.3, *) { host.safeAreaRegions = [] }     // up to the top edge, under the title bar
        contentView = host
        setContentSize(NSSize(width: 720, height: 500))
        center()
    }

    override func close() {
        model.stop()
        super.close()
    }
}

struct SetupView: View {
    @ObservedObject var bridge: BridgeController
    @ObservedObject var model: SetupModel

    private static let download = URL(string: "https://github.com/Bonevane/Bridge/releases/latest")!

    /// The step it's on, 1…3; 4 when everything is done.
    private var step: Int {
        if bridge.setupFinished { return bridge.bluetoothLinked || !bridge.useBluetooth ? 4 : 3 }
        switch model.phone {
        case .ready, .waiting: return 2
        case .none, .other: return 1
        }
    }

    /// The first part: nothing to do here yet, it's the phone's turn.
    private var phoneFirst: Bool {
        if case .failed = bridge.phase, model.installed != false { return false }
        return !model.continued && !model.usingTicket && !bridge.setupFinished && !bridge.isBusy
    }

    var body: some View {
        HStack(spacing: 0) {
            PhoneMock(showing: phoneFirst ? .plugIn : model.phone == .waiting || bridge.askingForOwnKey ? .question : .nothing)
                .padding(.top, 44)
                .frame(width: 316, height: 500, alignment: .top)
                .clipped()
                .background(Color.primary.opacity(0.05))
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 26, weight: .bold))
                Text(subtitle).foregroundStyle(.secondary).padding(.top, 4)
                Group {
                    if model.usingTicket { ticket } else if phoneFirst { phoneSteps } else { steps }
                }
                .padding(.top, 30)
                Spacer(minLength: 0)
                foot
            }
            .font(.system(size: 13))
            .padding(.top, 56).padding(.bottom, 28).padding(.horizontal, 36)
            .frame(width: 404, height: 500, alignment: .topLeading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var title: String {
        if step == 4 { return bridge.setupNote == nil ? "All Set" : "Almost There" }
        return phoneFirst ? "Start on Your Phone" : model.usingTicket ? "Use a Ticket" : step == 3 ? "Almost There" : "Connect It to This Mac"
    }

    private var subtitle: String {
        if model.byTicket { return "Paired with a ticket." }
        if step >= 3 { return "Unplug it whenever you like." }
        return phoneFirst ? "This Mac's turn comes after." : model.usingTicket ? "Without a cable." : "You only need the cable this once."
    }

    /// Part one. The phone knows its own steps, so this only sends you there.
    private var phoneSteps: some View {
        VStack(alignment: .leading, spacing: 20) {
            line(Image(systemName: "1.circle.fill"), .tint, "Install Bridge on it") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 4) { Text("Scan this, or"); Link("get it from GitHub", destination: Self.download).foregroundStyle(.tint) }
                    Self.code.resizable().interpolation(.none).frame(width: 104, height: 104)
                        .padding(5).background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityLabel("QR code for the download page")
                }
            }
            line(Image(systemName: "2.circle.fill"), .tint, "Open it and follow along") { Text("Allow what it asks for") }
            line(Image(systemName: "3.circle.fill"), .tint, "Stop at “Plug in, just this once”") { Text("Then come back here") }
        }
    }

    private static let code: Image = {
        let filter = CIFilter(name: "CIQRCodeGenerator")
        filter?.setValue(Data(download.absoluteString.utf8), forKey: "inputMessage")
        guard let out = filter?.outputImage, let cg = CIContext().createCGImage(out, from: out.extent) else { return Image(systemName: "qrcode") }
        return Image(decorative: cg, scale: 1)
    }()

    private var steps: some View {
        VStack(alignment: .leading, spacing: 20) {
            if !model.byTicket {
                row(1, "Plug the phone in") {
                    if step > 1 { Text(model.phoneName.isEmpty ? "Found" : "\(model.phoneName) found") }
                    else if case .other(let state) = model.phone { Text("It says it's \(state). Unlock it and plug it in again.") }
                    else { Text("If nothing happens, turn on USB debugging on it") }
                }
                row(2, "Tap Allow when Android asks") {
                    Text(bridge.allowedOnce ? "It was allowed only once. Tick “Always allow”, then tap Allow again"
                         : bridge.askingForOwnKey ? "Once more, for the Bridge app itself" : "Tick “Always allow from this computer” too")
                }
            }
            row(3, "Pair over Bluetooth") { Text(link) }
        }
    }

    /// The last step: linked, or what it's waiting for.
    private var link: String {
        guard bridge.useBluetooth else { return "Bluetooth is switched off in Settings" }
        guard step >= 3 else { return "For notifications and the clipboard" }
        if step == 4 { return "Linked" }
        switch bridge.bluetoothState {
        case .off: return "Turn on Bluetooth on this Mac"
        case .unauthorized: return "Allow Bridge under Privacy & Security › Bluetooth in System Settings"
        case .searching where bridge.phoneBluetoothOff: return "Turn on Bluetooth on the phone"
        case .searching, .linked: return "Turn on the phone's Bluetooth too, and accept if asked"
        }
    }

    private func row<D: View>(_ n: Int, _ name: String, @ViewBuilder detail: () -> D) -> some View {
        let done = step > n, now = n == step
        return line(Image(systemName: done ? "checkmark.circle.fill" : "\(model.byTicket ? 1 : n).circle\(now ? ".fill" : "")"),
                    done ? AnyShapeStyle(.green) : now ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary), name, detail: detail)
            .opacity(done || now ? 1 : 0.7)
            .accessibilityValue(done ? "Done" : now ? "Now" : "")
    }

    private func line<S: ShapeStyle, D: View>(_ icon: Image, _ color: S, _ name: String, @ViewBuilder detail: () -> D) -> some View {
        HStack(alignment: .top, spacing: 12) {
            icon.font(.system(size: 20)).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).fontWeight(.semibold)
                detail().font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
        }
        .accessibilityElement(children: .contain)
    }

    private var ticket: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("In Bridge on the phone, tap Add a computer, then copy the ticket and get it to this Mac.")
            Text("It works like a password, so send it privately.").foregroundStyle(.secondary)
            Button("Paste Ticket") { model.paste() }.buttonStyle(.borderedProminent).capsuleButton().controlSize(.large)
            if let problem = model.pasteProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var foot: some View {
        HStack(spacing: 10) {
            if step == 4 {
                if let note = bridge.setupNote { warning(note) }
                Spacer()
                Button("Done") { NSApp.keyWindow?.close() }.keyboardShortcut(.defaultAction)
            } else if phoneFirst {
                if model.installed == false {
                    ProgressView().controlSize(.small)
                    Text("Your phone is plugged in, but Bridge isn't on it yet").font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                } else {
                    Button("Use a Ticket") { model.usingTicket = true }
                    Spacer()
                    Button("Continue") { model.continued = true }.keyboardShortcut(.defaultAction)
                }
            } else if case .failed(let why) = bridge.phase, !model.usingTicket {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                Text(why).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Try Again") { model.again() }
            } else {
                if !model.usingTicket {
                    if step == 3, let note = bridge.setupNote {
                        warning(note)
                    } else {
                        ProgressView().controlSize(.small)
                        Text(progress).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer()
                if asking, !model.usingTicket {
                    Button("Ask Again") { bridge.askPhoneAgain() }.help("If the question on the phone is gone")
                } else if step == 1 || model.usingTicket {
                    Button("Back") { model.usingTicket = false; model.continued = false }.disabled(bridge.isBusy)
                }
            }
        }
        .capsuleButton().controlSize(.large)
    }

    /// Android is asking about this Mac, or was told Cancel.
    private var asking: Bool { step < 3 && (model.phone == .waiting && !bridge.isBusy || bridge.phoneAsksAboutMac) }

    @ViewBuilder private func warning(_ text: String) -> some View {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
        Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
    }

    private var progress: String {
        if case .working(let what) = bridge.phase { return what }
        return step == 3 ? "Waiting for Bluetooth" : asking ? "Waiting for you to tap Allow" : "Waiting for your phone"
    }
}

/// A phone, any phone: what the real one shows, or will when it's time to
/// come back here. Else a plain wallpaper.
private struct PhoneMock: View {
    enum Screen { case nothing, plugIn, question }
    let showing: Screen

    private let ink = Color(red: 0.85, green: 0.91, blue: 0.96)
    private let blue = Color(red: 0.38, green: 0.77, blue: 1)

    var body: some View {
        ZStack(alignment: .bottom) {
            DefaultWallpaper().clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
            if showing == .plugIn { plugIn.transition(.opacity) }
            if showing == .question {
                Color.black.opacity(0.45).clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
                dialog.padding(.bottom, 170).transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(width: 236, height: 531)
        .padding(6)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 36, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 36, style: .continuous).strokeBorder(Color.gray.opacity(0.5)))
        .animation(.spring(duration: 0.35), value: showing)
        .accessibilityHidden(true)
    }

    /// Bridge's own screen on the phone, where its part ends.
    private var plugIn: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Plug in, just this once").font(BridgeFont.text(19)).padding(.top, 62)
            Text("After this, everything is wireless.").font(BridgeFont.text(11)).opacity(0.7).padding(.top, 5)
            HStack(spacing: 14) {
                Image(systemName: "iphone.gen1").font(.system(size: 38))
                Image(systemName: "cable.connector").font(.system(size: 18)).foregroundStyle(blue)
                Image(systemName: "laptopcomputer").font(.system(size: 42))
            }
            .frame(maxWidth: .infinity).padding(.vertical, 26)
            ForEach([110, 128, 96, 140], id: \.self) { width in
                HStack(spacing: 11) {
                    Circle().strokeBorder(blue, lineWidth: 1.5).frame(width: 15, height: 15)
                    Capsule().fill(ink.opacity(0.28)).frame(width: width, height: 7)
                }
                .padding(.vertical, 9)
            }
            Text("Waiting for your computer").font(BridgeFont.text(11.5, 500)).opacity(0.6)
                .frame(maxWidth: .infinity).frame(height: 36).background(ink.opacity(0.12), in: Capsule()).padding(.top, 16)
            Spacer(minLength: 0)
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 20)
        .frame(width: 236, height: 531)
        .background(Color(red: 0.05, green: 0.11, blue: 0.16), in: RoundedRectangle(cornerRadius: 30, style: .continuous))
    }

    private var dialog: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Allow USB debugging?").font(BridgeFont.text(18)).frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 5) {
                Text("The computer's RSA key fingerprint is:").font(BridgeFont.text(10.5))
                ForEach([150, 110], id: \.self) { Capsule().fill(ink.opacity(0.25)).frame(width: $0, height: 6) }
            }
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.black)
                    .frame(width: 15, height: 15).background(blue, in: RoundedRectangle(cornerRadius: 3))
                Text("Always allow from this computer").font(BridgeFont.text(10.5))
            }
            HStack(spacing: 8) {
                Spacer()
                Text("Cancel").padding(.horizontal, 14).frame(height: 30).overlay(Capsule().strokeBorder(ink.opacity(0.5)))
                Text("Allow").padding(.horizontal, 16).frame(height: 30).foregroundStyle(.black).background(blue, in: Capsule())
            }
            .font(BridgeFont.text(12, 500))
        }
        .foregroundStyle(ink)
        .padding(16)
        .frame(width: 214)
        .background(Color(red: 0.07, green: 0.16, blue: 0.22), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}
