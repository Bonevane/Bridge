import AppKit
import SwiftUI

/// Set Up Over USB, watched step by step: it looks for the phone by itself
/// and starts as soon as the phone lets this Mac in, so there's nothing to
/// click here unless something went wrong.
@MainActor
final class SetupModel: ObservableObject {
    enum Phone: Equatable { case none, waiting, ready, other(String) }

    @Published private(set) var phone: Phone = .none
    @Published private(set) var phoneName = ""
    /// Nil until the phone has let us look.
    @Published private(set) var installed: Bool?
    @Published var usingTicket = false
    @Published private(set) var pasteProblem: String?
    /// It ran once in this window; a failure is shown, not repeated forever.
    @Published private(set) var tried = false

    private let bridge = BridgeController.shared
    private var watching: Task<Void, Never>?

    func start() {
        guard watching == nil else { return }
        tried = false; usingTicket = false; pasteProblem = nil; installed = nil; phone = .none
        bridge.setupFinished = false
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
        if pasteProblem == nil { bridge.setupFinished = true; usingTicket = false }
    }

    private func look() async {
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
        if phone == .ready, installed == true, !tried, !bridge.isBusy {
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

    /// The step it's on, 1…4; 5 when everything is done.
    private var step: Int {
        if bridge.setupFinished { return bridge.bluetoothLinked || !bridge.useBluetooth ? 5 : 4 }
        switch model.phone {
        case .ready: return model.installed == false ? 1 : 3
        case .waiting: return 3
        case .none, .other: return 2
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            PhoneMock(asking: model.phone == .waiting || bridge.askingForOwnKey)
                .padding(.top, 44)
                .frame(width: 316, height: 500, alignment: .top)
                .clipped()
                .background(Color.primary.opacity(0.05))
            VStack(alignment: .leading, spacing: 0) {
                Text(step == 5 ? "All Set" : "Set Up Your Phone").font(.system(size: 26, weight: .bold))
                Text(step == 5 ? "Unplug it whenever you like." : model.usingTicket ? "Without a cable." : "You only need the cable this once.")
                    .foregroundStyle(.secondary).padding(.top, 4)
                if model.usingTicket { ticket.padding(.top, 30) } else { steps.padding(.top, 30) }
                Spacer(minLength: 0)
                foot
            }
            .font(.system(size: 13))
            .padding(.top, 56).padding(.bottom, 28).padding(.horizontal, 36)
            .frame(width: 404, height: 500, alignment: .topLeading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 20) {
            row(1, "Install Bridge on the phone") {
                if model.installed == true || step > 3 { Text("Installed") }
                else { Link("Download it from GitHub", destination: Self.download) }
            }
            row(2, "Plug the phone in") {
                if step > 2 || step == 1 { Text(model.phoneName.isEmpty ? "Found" : "\(model.phoneName) found") }
                else if case .other(let state) = model.phone { Text("It says it's \(state). Unlock it and plug it in again.") }
                else { Text("Turn on USB debugging in its Developer options first") }
            }
            row(3, "Tap Allow when Android asks") {
                Text(bridge.askingForOwnKey ? "Once more, for the Bridge app itself" : "Tick “Always allow from this computer” too")
            }
            row(4, "Pair over Bluetooth") {
                Text(!bridge.useBluetooth ? "Bluetooth is switched off in Settings"
                     : step == 4 ? "Accept it on the phone and on this Mac" : "For notifications and the clipboard")
            }
        }
    }

    private func isDone(_ n: Int) -> Bool {
        switch n {
        case 1: return model.installed == true || step > 3
        case 2: return step > 2 || step == 1
        default: return step > n
        }
    }

    private func row<D: View>(_ n: Int, _ name: String, @ViewBuilder detail: () -> D) -> some View {
        let done = isDone(n), now = n == step
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(n).circle\(now ? ".fill" : "")")
                .font(.system(size: 20))
                .foregroundStyle(done ? AnyShapeStyle(.green) : now ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            VStack(alignment: .leading, spacing: 2) {
                Text(name).fontWeight(.semibold)
                detail().font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
        }
        .opacity(done || now || n == 1 ? 1 : 0.7)
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? "Done" : now ? "Now" : "")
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
            if step == 5 {
                Spacer()
                Button("Done") { NSApp.keyWindow?.close() }.keyboardShortcut(.defaultAction)
            } else if case .failed(let why) = bridge.phase, !model.usingTicket {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                Text(why).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Try Again") { model.again() }
            } else {
                if !model.usingTicket {
                    ProgressView().controlSize(.small)
                    Text(progress).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                if step < 4 {
                    Button(model.usingTicket ? "Use the Cable" : "Use a Ticket") { model.usingTicket.toggle() }
                        .disabled(bridge.isBusy)
                }
            }
        }
        .capsuleButton().controlSize(.large)
    }

    private var progress: String {
        if case .working(let what) = bridge.phase { return what }
        return step == 4 ? "Waiting for Bluetooth" : "Waiting for your phone"
    }
}

/// A phone, any phone: a plain wallpaper, and Android's own question while
/// that's what the real one is showing.
private struct PhoneMock: View {
    let asking: Bool

    private let ink = Color(red: 0.85, green: 0.91, blue: 0.96)
    private let blue = Color(red: 0.38, green: 0.77, blue: 1)

    var body: some View {
        ZStack(alignment: .bottom) {
            DefaultWallpaper().clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
            if asking {
                Color.black.opacity(0.45).clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
                dialog.padding(.bottom, 170).transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(width: 236, height: 531)
        .padding(6)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 36, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 36, style: .continuous).strokeBorder(Color.gray.opacity(0.5)))
        .animation(.spring(duration: 0.35), value: asking)
        .accessibilityHidden(true)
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
