import FastLink
import Observation
import SwiftUI
import Tunnel

struct ComputerEditor: View {
    let store: ComputerStore
    @State var computer: Computer
    @State private var password = ""
    @State private var local: String
    @State private var remote: String
    @State private var pairing = Pairing()
    @State private var asksToRemove = false
    @State private var asksToInstall = false
    @State private var working: String?
    @State private var toast: Toast?
    @Environment(\.dismiss) private var dismiss

    private let savedPassword: String
    private let shown: (local: String, remote: String)

    init(store: ComputerStore, computer: Computer) {
        self.store = store
        _computer = State(initialValue: computer)
        shown = MacRoute.shown(of: computer)
        _local = State(initialValue: shown.local)
        _remote = State(initialValue: shown.remote)
        let saved = (try? Secrets.password(computer.id)) ?? ""
        savedPassword = saved
        _password = State(initialValue: saved)
    }

    private var isNew: Bool { !store.computers.contains { $0.id == computer.id } }
    private var host: String { [local, remote].map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? "" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Name") { TextField("Studio", text: $computer.name).multilineTextAlignment(.trailing) }
                    address("Local address", "studio.local", $local)
                    address("Remote address", "Meshnet or Tailscale, if any", $remote)
                } header: { Text("Mac") } footer: { Text("Local is used at home. Remote is used when local does not answer.") }
                Section {
                    LabeledContent("User name") {
                        TextField("The short name on the Mac", text: $computer.username).multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.username)
                    }
                    LabeledContent("Password") { SecureField("Required", text: $password).multilineTextAlignment(.trailing).textContentType(.password) }
                } header: { Text("Sign in to the Mac") } footer: { Text("Kept in the Keychain on this device only.") }
                Section {
                    Toggle("Secure tunnel", isOn: $computer.usesTunnel)
                    if computer.usesTunnel {
                        Picker("Open the tunnel with", selection: $computer.sshSignIn) {
                            Text("The same password").tag(Computer.SSHSignIn.password)
                            Text("This device's key").tag(Computer.SSHSignIn.key)
                        }
                        port("SSH port", $computer.sshPort)
                        LabeledContent("Jump host") {
                            TextField("None", text: Binding(get: { computer.jumpHost ?? "" }, set: { computer.jumpHost = $0.isEmpty ? nil : $0 }))
                                .multilineTextAlignment(.trailing).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        }
                    }
                    port("Screen Sharing port", $computer.screenSharingPort)
                } header: { Text("Screen Sharing") } footer: {
                    if computer.usesTunnel { Text("Encrypts everything with SSH. The Mac needs Remote Login turned on. This device's key is in Settings.\n\nA jump host is a machine to go through first, written name@address, with :port if it is not 22. It signs in with this device's key, so add the key to it.") } else {
                        Label { Text("Anyone on the same network could watch the screen and read what you type. Use this only on a network you trust.").foregroundStyle(Color.primary) } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    }
                }
                Section {
                    Toggle("Show connection stats", isOn: Binding(get: { computer.showsFrameRate ?? false }, set: { computer.showsFrameRate = $0 }))
                } footer: { Text("A small card with frames a second, data and reply time, for finding out why this Mac feels slow.") }
                if FilesShare.isOffered, computer.usesTunnel {
                    Section {
                        Toggle("Show in Files", isOn: Binding(get: { computer.showsInFiles ?? false }, set: { computer.showsInFiles = $0 }))
                            .disabled(computer.identity == nil)
                    } footer: {
                        Text(computer.identity == nil ? "Connect to this Mac once first."
                             : "Puts this Mac's home folder in the Files app. Deleting there moves to the Mac's Trash. For Desktop, Documents and Downloads, the Mac may need Allow full disk access for remote users, under Remote Login.")
                    }
                }
                Section {
                    if HelperSetup.zip != nil {
                        if let working { HStack { ProgressView(); Text(working) } } else {
                            Button(computer.isPaired ? standing.button : "Install Helper") { asksToInstall = true }.disabled(!canInstall)
                            if computer.isPaired { Button("Remove Helper From the Mac", role: .destructive) { uninstall() }.disabled(!canInstall) }
                        }
                        if !canInstall { Text("To install it from here, turn on the secure tunnel and connect to this Mac once.").font(.subheadline).foregroundStyle(.secondary) }
                    } else {
                        if !computer.isPaired { VStack(alignment: .leading, spacing: 6) {
                            Text("Smoother with the Clacks Helper").font(.headline)
                            Text("Games, videos and pages full of pictures scroll smoothly. On the Mac, open Clacks Helper, allow its two permissions, and choose Pair a Device in its menu. Then tap Pair with Helper here.")
                                .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }.padding(.vertical, 4) }
                        Link("Get Clacks Helper for Your Mac", destination: HelperSetup.download)
                    }
                    if computer.isPaired {
                        LabeledContent("On the Mac", value: computer.helperVersion?.text ?? "Unknown")
                        if let bundled = HelperSetup.bundled {
                            LabeledContent("In this app", value: bundled.text)
                            Text(standing.rawValue).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    helper
                } header: { Text("Clacks Helper") } footer: { Text("Much smoother for games, video and pictures. Always encrypted. Clacks uses the helper when it can, and Screen Sharing otherwise.\n\nThe Mac may hold back its notifications while its screen is being viewed. To see them, turn on Allow notifications when mirroring or sharing the display, in System Settings, Notifications, on the Mac.") }
                if computer.wakesForNetwork == false {
                    Section {
                        Label { Text("Wake for network access is off on this Mac, so Clacks cannot wake it. Turn it on in System Settings, Energy (a laptop: Battery, Options).") } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    } header: { Text("Waking") }
                }
                if !isNew { Section { Button("Remove This Mac", role: .destructive) { asksToRemove = true } } }
            }
            .navigationTitle(isNew ? "Add a Mac" : computer.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { cancel() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(host.isEmpty) }
            }
            .confirmationDialog("Install Clacks Helper on \(computer.name)?", isPresented: $asksToInstall, titleVisibility: .visible) {
                Button("Install") { install() }
            } message: { Text(HelperSetup.whatHappens) }
            .confirmationDialog("Remove \(computer.name)?", isPresented: $asksToRemove, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { remove() }
            } message: { Text("Its password and pairing are deleted from this device. Nothing changes on the Mac.") }
        }
        .interactiveDismissDisabled()
        .onDisappear { pairing.cancel() }
        .toast($toast)
    }

    private func address(_ title: String, _ prompt: String, _ value: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField(prompt, text: value).multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
        }
    }

    private func port(_ title: String, _ value: Binding<Int>) -> some View {
        LabeledContent(title) {
            TextField(title, value: value, format: .number.grouping(.never)).multilineTextAlignment(.trailing).keyboardType(.numberPad).frame(maxWidth: 100)
        }
    }

    private var standing: HelperSetup.Standing { HelperSetup.standing(installed: computer.helperVersion, bundled: HelperSetup.bundled) }

    @ViewBuilder private var helper: some View {
        switch pairing.state {
        case .idle where computer.isPaired:
            LabeledContent("Paired") { Button("Remove Pairing", role: .destructive) { unpair() } }
        case .idle: Button("Pair with Helper") { pair() }.disabled(host.isEmpty)
        case .connecting: HStack { ProgressView(); Text("Asking the Mac"); Spacer(); Button("Cancel") { pairing.cancel() } }
        case .compare(let code):
            VStack(alignment: .leading, spacing: 14) {
                Text("Does the Mac show this code?")
                Text(code.prefix(3) + " " + code.suffix(3)).font(.system(size: 44, weight: .semibold, design: .rounded)).monospacedDigit()
                    .accessibilityLabel(code.map(String.init).joined(separator: " "))
                HStack(spacing: 12) {
                    Button("Yes, They Match") { pairing.confirm(true) }.prominent()
                    Button("No") { pairing.confirm(false) }.buttonStyle(.bordered)
                }
            }.padding(.vertical, 6)
        case .waitingForMac: HStack { ProgressView(); Text("Now confirm on the Mac"); Spacer(); Button("Cancel") { pairing.cancel() } }
        case .message(let text):
            Text(text)
            Button("Try Again") { pair() }
        }
    }

    private var canInstall: Bool { computer.usesTunnel && computer.identity != nil && store.computers.first(where: { $0.id == computer.id }).map { MacRoute.all(of: $0).contains(host) } == true }

    private func install() {
        overTunnel("Installing the helper") { tunnel in
            try await HelperSetup.install(over: tunnel, for: computer.id)
            computer.helperVersion = nil
            try setPaired(true)
            toast = .success("Installed. Connect to the Mac, choose Allow there, then click the Clacks icon in its menu bar and allow both permissions.")
        }
    }

    private func uninstall() {
        overTunnel("Removing the helper") { tunnel in
            try await HelperInstaller(tunnel).remove()
            try Secrets.setPairedKey(nil, computer.id)
            computer.helperVersion = nil
            try setPaired(false)
            toast = .success("The helper is in the Trash on the Mac")
        }
    }

    private func overTunnel(_ doing: String, _ body: @escaping @MainActor (SSHTunnel) async throws -> Void) {
        working = doing
        Task {
            defer { working = nil }
            do {
                let tunnel = try await HelperSetup.tunnel(to: computer, password: password)
                defer { tunnel.close() }
                try await body(tunnel)
            } catch { toast = .failure(error.localizedDescription) }
        }
    }

    private func setPaired(_ paired: Bool) throws {
        computer.isPaired = paired
        if !isNew { try store.save(computer) }
    }

    private func pair() {
        pairing.start(host: host) { key in
            do {
                try Secrets.setPairedKey(key, computer.id)
                computer.isPaired = true
                if !isNew { try store.save(computer) }
                toast = .success("Paired with the Mac")
            } catch { toast = .failure(error.localizedDescription) }
        }
    }

    private func unpair() {
        do {
            try Secrets.setPairedKey(nil, computer.id)
            computer.isPaired = false
            if !isNew { try store.save(computer) }
        } catch { toast = .failure(error.localizedDescription) }
    }

    private func cancel() {
        if isNew { try? Secrets.setPairedKey(nil, computer.id) }
        dismiss()
    }

    private func save() {
        let typed = (local: local.trimmingCharacters(in: .whitespaces), remote: remote.trimmingCharacters(in: .whitespaces))
        computer.host = host
        computer.remoteHost = typed.local.isEmpty || typed.remote.isEmpty ? nil : typed.remote
        // An address that was cleared or changed is not tried again.
        let dropped = [shown.local, shown.remote].filter { !$0.isEmpty && $0 != typed.local && $0 != typed.remote }
        computer.otherHosts = computer.otherHosts?.filter { !dropped.contains($0) }
        computer.movedElsewhere = nil          // saved here, so it has been seen
        computer.username = computer.username.trimmingCharacters(in: .whitespaces)
        if computer.name.trimmingCharacters(in: .whitespaces).isEmpty { computer.name = host }
        guard (1...65535).contains(computer.sshPort), (1...65535).contains(computer.screenSharingPort) else {
            toast = .failure("Ports are numbers from 1 to 65535.")
            return
        }
        if let saved = store.computers.first(where: { $0.id == computer.id }), !MacRoute.all(of: saved).contains(computer.host) || saved.sshPort != computer.sshPort { computer.identity = nil }
        if !(computer.jumpHost ?? "").isEmpty, computer.jump == nil {
            toast = .failure("Write the jump host as name@address, with :port if it is not 22.")
            return
        }
        if let saved = store.computers.first(where: { $0.id == computer.id }), saved.jumpHost != computer.jumpHost { computer.jumpIdentity = nil }
        do {
            if password != savedPassword { try Secrets.setPassword(password.isEmpty ? nil : password, computer.id) }
            try store.save(computer)
            if FilesShare.isOffered {
                let saved = computer
                Task { do { try await FilesShare.update(saved) } catch { toast = .failure("Files could not be set up: \(error.localizedDescription)") } }
            }
            dismiss()
        } catch { toast = .failure("This Mac could not be saved: \(error.localizedDescription)") }
    }

    private func remove() {
        do { try store.remove(computer); dismiss() } catch { toast = .failure(error.localizedDescription) }
    }
}

@MainActor @Observable private final class Pairing {
    enum State: Equatable { case idle, connecting, compare(String), waitingForMac, message(String) }
    private(set) var state = State.idle
    @ObservationIgnored private var guest: PairingGuest?

    func start(host: String, onPaired: @escaping @MainActor (PairedKey) -> Void) {
        let guest = PairingGuest(host: host, deviceName: UIDevice.current.name)
        self.guest = guest
        state = .connecting
        guest.onCode = { [weak self] in self?.state = .compare($0) }
        guest.onFinished = { [weak self, weak guest] outcome in
            guard let self, self.guest === guest else { return }
            self.guest = nil
            switch outcome {
            case .paired(let key): state = .idle; onPaired(key)
            case .cancelled: state = .idle
            case .rejected: state = .message("Nothing was paired, because the codes were not confirmed.")
            case .expired: state = .message("Pairing took too long. Start again on both screens.")
            case .tooManyFailures: state = .message("The Mac stopped pairing after three failed attempts.")
            case .failed(let why): state = .message(why)
            }
        }
        guest.start()
    }

    func confirm(_ yes: Bool) { if yes { state = .waitingForMac }; guest?.confirm(yes) }
    func cancel() { guest?.cancel() }
}
