import AVFoundation
import AVFAudio
import FastLink
import GameController
import LocalAuthentication
import Network
import Observation
import RFB
import SwiftUI
import Tunnel
import UIKit
import UniformTypeIdentifiers

/// One visit to a Mac: connecting, staying connected, and everything the viewer shows about it.
@MainActor @Observable final class Session {
    enum Phase: Equatable {
        case connecting(String), live, reconnecting
        case trust(HostIdentity, changed: Bool, jump: Bool = false)
        case signIn(String?)
        case problem(String), ended
        /// Ended because nobody used it for this many minutes.
        case idle(minutes: Int)
        /// The helper cannot be reached, and Screen Sharing is set up without the tunnel.
        case unencrypted
    }
    enum Route: Equatable {
        case fast, secure, open
        var name: String { switch self { case .fast: "Fast"; case .secure: "Standard"; case .open: "Not encrypted" } }
    }

    private(set) var computer: Computer
    private(set) var phase = Phase.connecting("Connecting")
    private(set) var route: Route?
    private(set) var isZoomed = false
    private(set) var hasPicture = false
    private(set) var sizes: ScreenSizes?
    /// The helper can send the Mac's sound.
    private(set) var canSound = false
    /// The helper takes a pencil and mouse movements.
    private(set) var takesPrecise = false
    private(set) var takesPictures = false
    private(set) var isRecording = false
    private(set) var windowPictures: [UInt32: UIImage] = [:]
    /// The helper can list and open installed apps, and what it listed.
    private(set) var canLaunch = false
    private(set) var applications: [MacApplication] = []
    /// A game controller is being sent as keys and mouse. Off at the start of every visit.
    private(set) var padIsOn = false
    @ObservationIgnored private var pad: PadControl?
    /// Nil until the helper says. False where the Mac has nowhere to play a microphone.
    private(set) var canSpeak: Bool?
    /// Off at the start of every visit.
    private(set) var isSpeaking = false
    @ObservationIgnored private var mic: MicCapture?
    @ObservationIgnored private var soundBuffer: SoundBuffer?
    @ObservationIgnored private var player: SoundPlayer?
    @ObservationIgnored private var whyNotFast: String?
    /// While set, a Mac that does not answer is being woken.
    @ObservationIgnored private var wakingUntil: Date?
    /// The app filling the Mac's screen, when one is. Changing size would not help then.
    private(set) var coveredBy: String?
    /// As the helper last said. Nil with an older helper, or without one.
    private(set) var macIsLocked: Bool?
    /// Something to ask before the password can be typed.
    var unlockQuestion: UnlockQuestion?
    enum UnlockQuestion { case password, cannotTell }
    private(set) var sizesProblem: String?
    private(set) var isChangingSize = false
    /// What changes every second, apart from the rest so that only the stats card is redrawn for it.
    let figures = ConnectionFigures()
    /// The front Mac app's menus. An older helper gives none.
    private(set) var menuBar: MacMenuBar? { didSet { if menuBar != oldValue { UIMenuSystem.main.setNeedsRebuild() } } }
    /// The visit whose menus belong in the menu bar.
    static weak var frontmost: Session? { didSet { if frontmost !== oldValue { UIMenuSystem.main.setNeedsRebuild() } } }
    @ObservationIgnored private var menuWaiters: [[Int]: [CheckedContinuation<[MacMenuItem], Never>]] = [:]

    /// One menu's lines, or none if the Mac takes more than three seconds.
    func menuItems(_ path: [Int]) async -> [MacMenuItem] {
        guard let fast else { return [] }
        return await withCheckedContinuation { waiter in
            menuWaiters[path, default: []].append(waiter)
            fast.openMenu(path)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3))
                self?.answerMenu(path, [])
            }
        }
    }
    private func answerMenu(_ path: [Int], _ items: [MacMenuItem]) { menuWaiters.removeValue(forKey: path)?.forEach { $0.resume(returning: items) } }
    func chooseMenu(app: String, path: [Int], title: String) {
        guard !isViewOnly else { return }
        screen.lastUse = .now
        fast?.chooseMenu(app: app, path: path, title: title)
    }
    var showsStats: Bool {
        get { computer.showsFrameRate == true }
        set {
            var next = computer
            next.showsFrameRate = newValue
            save(next)
        }
    }
    /// Set in the last minute before an unused connection is ended.
    private(set) var idleSecondsLeft: Int?
    /// How long without use before the connection ends. Nil never. Tests set their own.
    @ObservationIgnored var idleLimit: TimeInterval? = {
        let minutes = UserDefaults.standard.object(forKey: "idleMinutes") as? Int ?? 15
        return minutes > 0 ? TimeInterval(minutes * 60) : nil
    }()
    @ObservationIgnored private var idleWatch: Task<Void, Never>?
    var toast: Toast?
    var asksToInstallHelper = false
    @ObservationIgnored private var offeredHelper = false

    private(set) var usesTrackpad: Bool { didSet { screen.usesTrackpad = usesTrackpad } }
    var isViewOnly = false { didSet { screen.isViewOnly = isViewOnly; if isViewOnly { showsKeyboard = false }; UIMenuSystem.main.setNeedsRebuild() } }
    var showsKeyboard = false { didSet { screen.showsKeyboard = showsKeyboard } }
    enum Hold { case once, locked }
    private(set) var modifiers: [KeyModifiers: Hold] = [:]

    @ObservationIgnored let screen = ScreenView()
    @ObservationIgnored private let store: ComputerStore
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var fast: FastClient?
    @ObservationIgnored private var standard: RFBClient?
    @ObservationIgnored private var tunnel: SSHTunnel?
    @ObservationIgnored private var sizer: ScreenSizer?
    @ObservationIgnored private var pictureCheck: Task<Void, Never>?
    @ObservationIgnored private var sizeAsked: ScreenSize?
    @ObservationIgnored private var sizeBefore = CGSize.zero
    @ObservationIgnored private var everLive = false
    @ObservationIgnored private var acceptsUnencrypted = false
    @ObservationIgnored private(set) var size = CGSize.zero
    @ObservationIgnored private var pasteboardSent = -1
    @ObservationIgnored private var macClipboard: Clip?
    /// The helper takes pictures, links and styled text.
    @ObservationIgnored private var takesClips = false
    @ObservationIgnored private var takesFiles = false
    @ObservationIgnored private var sending: Task<Void, Never>?
    @ObservationIgnored private var run = 0            // events from an earlier connection are ignored
    @ObservationIgnored private var meter: Task<Void, Never>?
    /// Watches for the helper while on Screen Sharing, as at a Mac's login window, where the helper is not yet running.
    @ObservationIgnored private var upgrader: Task<Void, Never>?
    /// Moving to the helper now, or already tried this visit: once only, so a helper that cannot show the screen is not retried for ever.
    @ObservationIgnored private var isSwitching = false
    @ObservationIgnored private var hasSwitched = false
    /// When the person last touched the Mac over Screen Sharing.
    @ObservationIgnored private var lastInput = Date.distantPast
    @ObservationIgnored private var video: VideoFeed?
    /// The Mac's screens, when its helper says there is more than one.
    private(set) var displays: Displays?
    /// What is open on the Mac, when its helper says.
    private(set) var apps: RunningApps?
    /// The app whose window is shown on its own, 0 for the whole screen.
    private(set) var windowApp: UInt32 = 0

    /// How long a sleeping Mac is given to answer.
    @ObservationIgnored var wakeSeconds = 45.0
    /// Where a Mac's helper listens. Tests move it, so a helper running on the same computer is not in the way.
    static var helperPort = FastLinkInfo.port

    init(_ computer: Computer, store: ComputerStore) {
        self.computer = computer
        self.store = store
        usesTrackpad = PointerChoice.saved.usesTrackpad()
        screen.usesTrackpad = usesTrackpad
        screen.onFiles = { [weak self] files in
            files.forEach(Outbox.shared.add)
            self?.sendWaiting()
        }
        screen.stickyModifiers = { [weak self] in self?.modifiers.keys.reduce(into: []) { $0.formUnion($1) } ?? [] }
        screen.usedStickyModifiers = { [weak self] in
            guard let self, modifiers.values.contains(.once) else { return }
            modifiers = modifiers.filter { $0.value == .locked }
        }
        screen.intercept = { [weak self] in self?.intercept($0) ?? false }
        screen.onViewport = { [weak self] v in if let self, isZoomed != v.isZoomed { isZoomed = v.isZoomed } }
    }

    /// The bar button: this way from now on, keyboard or not.
    func togglePointer() {
        PointerChoice.save(usesTrackpad ? .touch : .trackpad)
        usesTrackpad.toggle()
    }

    /// After a keyboard is attached or removed, or the choice changes in Settings.
    func followKeyboard() {
        let now = PointerChoice.saved.usesTrackpad()
        if usesTrackpad != now { usesTrackpad = now }
    }

    // MARK: Connecting

    func start() {
        work?.cancel()
        tearDown()
        isSwitching = false; hasSwitched = false
        work = Task { [weak self] in await self?.stayConnected() }
        idleWatch?.cancel()
        idleWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                await self?.checkIdle()
            }
        }
    }

    func stop() {
        if phase == .live { keepLastScreen() }
        screen.releaseEverything()                         // before the cancel, which closes the connection
        work?.cancel()
        work = nil
        idleWatch?.cancel(); idleWatch = nil
        idleSecondsLeft = nil
        tearDown()
        endGrace()
        showsKeyboard = false
    }

    /// Stays connected for as long as iPadOS lets an app carry on after it leaves the screen, so a quick look
    /// elsewhere costs no reconnecting. The network stops soon after that, so then close properly.
    func leaveScreen() {
        guard work != nil, grace == .invalid else { return }
        switch phase { case .live, .reconnecting, .connecting: break; default: return }
        screen.releaseEverything()
        stopMic()                                          // nothing is heard from a room that was left
        stopRecording()
        grace = UIApplication.shared.beginBackgroundTask(withName: "Stay connected") { [weak self] in self?.disconnectForNow() }
        if grace == .invalid { disconnectForNow() }
    }
    func returnToScreen() {
        endGrace()
        guard isAway else { return }
        isAway = false
        // Time spent elsewhere counts, so coming back cannot restart the clock.
        if let idleLimit, Date.now.timeIntervalSince(screen.lastUse) >= idleLimit { phase = .idle(minutes: Int(idleLimit / 60)) } else { start() }
    }

    /// The person is still there.
    func keepOn() { screen.lastUse = .now; idleSecondsLeft = nil }

    private func checkIdle() async {
        guard let idleLimit, work != nil else { return }
        switch phase { case .live, .reconnecting, .connecting: break; default: idleSecondsLeft = nil; return }
        let left = idleLimit - Date.now.timeIntervalSince(screen.lastUse)
        guard left <= 0 else {
            let shown = left <= min(60, idleLimit / 2) ? Int(left.rounded(.up)) : nil
            if idleSecondsLeft != shown { idleSecondsLeft = shown }
            return
        }
        idleSecondsLeft = nil
        if phase == .live, macIsLocked != true, UserDefaults.standard.object(forKey: "idleLocks") as? Bool ?? true {
            screen.lockMac()
            try? await Task.sleep(for: .milliseconds(500))      // closing at once could drop the keys
            guard !Task.isCancelled else { return }
        }
        stop()
        phase = .idle(minutes: Int(idleLimit / 60))
    }
    /// The time allowed has run out: close, and come back when the person does.
    func disconnectForNow() {
        let held = grace
        grace = .invalid
        stop()
        phase = .reconnecting
        isAway = true
        if held != .invalid { UIApplication.shared.endBackgroundTask(held) }      // last, so that the close is sent
    }
    private func endGrace() {
        if grace != .invalid { UIApplication.shared.endBackgroundTask(grace) }
        grace = .invalid
    }
    @ObservationIgnored private var isAway = false
    @ObservationIgnored private var grace = UIBackgroundTaskIdentifier.invalid

    func trust(_ identity: HostIdentity, jump: Bool = false) {
        var next = computer
        if jump { next.jumpIdentity = identity } else { next.identity = identity }
        save(next)
        start()
    }

    func signIn(username: String, password: String) {
        var next = computer
        next.username = username.trimmingCharacters(in: .whitespaces)
        save(next)
        do { try Secrets.setPassword(password, computer.id) } catch { toast = .failure(error.localizedDescription) }
        start()
    }

    func connectUnencrypted() { acceptsUnencrypted = true; start() }

    private func save(_ next: Computer) {
        var next = next
        // Changed on the Computers screen, maybe in another window during this visit. A stale copy must not unblur it.
        let stored = store.computers.first { $0.id == next.id }
        next.blursPicture = stored?.blursPicture
        // Changed on another device during this visit: what it says about the Mac wins over this copy.
        if let stored, SharedMac(stored) != SharedMac(computer) {
            SharedMac(stored).apply(to: &next)
            (next.identity, next.jumpIdentity, next.movedElsewhere) = (stored.identity, stored.jumpIdentity, stored.movedElsewhere)
        }
        computer = next
        do { try store.save(next) } catch { toast = .failure("This change could not be saved: \(error.localizedDescription)") }
    }

    /// Saves the picture, and the sound when it is playing, to Files. Only over the helper.
    func toggleRecording() {
        if isRecording { return stopRecording() }
        guard route == .fast, let fast, let video else { return }
        let folder = URL.documentsDirectory.appending(path: "Recordings")
        let day = Date.now.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
                                                locale: Locale(identifier: "en_US_POSIX"), timeZone: .current, calendar: Calendar(identifier: .gregorian)))
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { toast = .failure("Recording could not start: \(error.localizedDescription)"); return }
        video.recorder = Recorder(folder: folder, name: "\(computer.name.replacing("/", with: "-")) \(day)", withSound: canSound && usesSound) { [weak self] why in
            DispatchQueue.main.async { self?.stopRecording(); self?.toast = .failure("Recording stopped: \(why)") }
        }
        isRecording = true
        fast.requestKeyframe()                         // a film has to start with a whole picture
    }

    private func stopRecording() {
        isRecording = false
        guard let recorder = video?.recorder else { return }
        video?.recorder = nil
        // Time to close the file, when the app is on its way to the background.
        let time = UIApplication.shared.beginBackgroundTask(withName: "Save recording")
        Task {
            let saved = await recorder.finish()
            if !saved.isEmpty { toast = .success("Recording saved in Files, under Clacks › Recordings") }
            UIApplication.shared.endBackgroundTask(time)
        }
    }

    private func tearDown() {
        stopRecording()
        run += 1
        meter?.cancel(); meter = nil; video = nil; figures.clear(); macIsLocked = nil; unlockQuestion = nil
        upgrader?.cancel(); upgrader = nil
        screen.releaseEverything()
        screen.remote = nil
        sizer?.close(); fast?.close(); standard?.close(); tunnel?.close()
        sizer = nil; fast = nil; standard = nil; tunnel = nil
        displays = nil
        apps = nil
        menuBar = nil
        Array(menuWaiters.keys).forEach { answerMenu($0, []) }
        takesClips = false
        takesFiles = false
        takesPrecise = false
        takesPictures = false
        windowPictures = [:]
        canLaunch = false
        applications = []
        stopPad()
        sending?.cancel()
        sending = nil
        windowApp = 0
        sizes = nil; sizesProblem = nil; sizeAsked = nil; isChangingSize = false
        screen.pixelsPerPoint = nil
        stopMic()
        player?.stop(); player = nil; soundBuffer = nil; canSound = false; canSpeak = nil
        route = nil
        hasPicture = false
        Self.keepAwake(self, false)
    }

    private func stayConnected() async {
        var attempts = 0, askedAt = Date.distantPast
        wakingUntil = nil
        while !Task.isCancelled {
            if !isSwitching { phase = everLive ? .reconnecting : .connecting(wakingUntil == nil ? "Connecting to \(computer.name)" : "Waking \(computer.name)") }
            isSwitching = false
            let wasLive = Date.now
            do {
                try await connect()
                if Task.isCancelled { return }
                if isSwitching { leaveForTheHelper(); continue }
                tearDown()
                phase = .ended
                return
            } catch {
                let gotThrough = phase == .live
                if gotThrough { keepLastScreen() }
                if Task.isCancelled { return }
                if isSwitching { leaveForTheHelper(); continue }
                tearDown()
                switch error {
                case TunnelError.newHost(let identity): phase = .trust(identity, changed: false); return
                case TunnelError.changedHost(let identity): phase = .trust(identity, changed: true); return
                case TunnelError.newJumpHost(let identity): phase = .trust(identity, changed: false, jump: true); return
                case TunnelError.changedJumpHost(let identity): phase = .trust(identity, changed: true, jump: true); return
                case TunnelError.signInRefused(keyTried: false): phase = .signIn(error.localizedDescription); return
                case let e as RFBError where e.isSignInProblem: phase = .signIn(e.localizedDescription); return
                case NeedsPassword.password: phase = .signIn(nil); return
                default: break
                }
                // Not after a visit: a Mac put to sleep on purpose is left asleep.
                if !everLive, Self.isSilent(error), let addresses = computer.hardwareAddresses, !addresses.isEmpty {
                    let until = wakingUntil ?? Date.now.addingTimeInterval(wakeSeconds)
                    wakingUntil = until
                    if Date.now < until {
                        phase = .connecting("Waking \(computer.name)")
                        if Date.now.timeIntervalSince(askedAt) > 10 { askedAt = .now; Self.wake(computer, among: store.computers) }
                        try? await Task.sleep(for: .seconds(2))
                        continue
                    }
                    if !(error is WouldBeUnencrypted) {
                        phase = .problem("\(computer.name) did not wake. It may be shut down, have its lid closed or be on another network, or Wake for network access may be off.")
                        return
                    }
                }
                if gotThrough, Date.now.timeIntervalSince(wasLive) > 10 { attempts = 0 }
                guard everLive, attempts < 6 else { phase = error is WouldBeUnencrypted ? .unencrypted : .problem(error.localizedDescription); return }
                attempts += 1
                phase = .reconnecting
                try? await Task.sleep(for: .seconds(min(8, pow(2, Double(attempts - 1)))))
            }
        }
    }

    private enum NeedsPassword: Error { case password }
    private struct WouldBeUnencrypted: Error {}

    /// Returns when the Mac ended the visit on purpose. Throws for everything else.
    private func connect() async throws {
        let password = try Secrets.password(computer.id)
        if computer.isPaired, let key = try Secrets.pairedKey(computer.id) {
            do {
                try await connectFast(key)
                return
            } catch let error as LinkError {
                if phase == .live || password == nil { throw error }      // fall back only if it never worked and there is another way
                if Task.isCancelled { throw CancellationError() }
                whyNotFast = error.localizedDescription
                fast?.close()
                fast = nil
                // Pairing promised encryption, so losing it is the person's choice.
                if !computer.usesTunnel, !acceptsUnencrypted { throw WouldBeUnencrypted() }
            }
        }
        guard let password else { throw NeedsPassword.password }
        try await connectStandard(password)
    }

    /// The address that answers, of the one saved and those the Mac's helper said were its own. Local ones go first.
    private func reachableHost(port: Int) async -> String {
        let all = MacRoute.addresses(of: computer)
        guard all.count > 1 else { return computer.host }
        if let host = await Reach.first(all, port: port) { return host }
        // Nothing on that port, as when the helper is not running: one that answers SSH refuses at once, not after a wait.
        return await Reach.first(all, port: computer.sshPort) ?? computer.host
    }
    private func reachableHost(port: UInt16) async -> String { await reachableHost(port: Int(port)) }

    private static func isSilent(_ error: any Error) -> Bool {
        switch error {
        case TunnelError.unreachable, TunnelError.timedOut, RFBError.unreachable, LinkError.unreachable: true
        default: error is WouldBeUnencrypted
        }
    }

    /// The screen stays on while any window is showing a Mac.
    private static var showing: Set<ObjectIdentifier> = []
    private static func keepAwake(_ session: Session, _ on: Bool) {
        if on { showing.insert(ObjectIdentifier(session)) } else { showing.remove(ObjectIdentifier(session)) }
        UIApplication.shared.isIdleTimerDisabled = !showing.isEmpty
    }

    // MARK: Waking

    /// The signal goes straight to the Mac, and from every other saved Mac that is awake to pass it on.
    static func wake(_ computer: Computer, among computers: [Computer]) {
        guard let addresses = computer.hardwareAddresses, !addresses.isEmpty else { return }
        let host = computer.host
        Task.detached { WakeSignal.send(addresses, to: [host]) }
        for other in computers where other.id != computer.id { Task { await ask(other, toWake: addresses) } }
    }

    private static func ask(_ other: Computer, toWake addresses: [String]) async {
        if other.isPaired, other.helperWakes == true, let key = try? Secrets.pairedKey(other.id),
           await FastWake.send(addresses, through: other.host, port: Self.helperPort, key: key) { return }
        // Only a Mac whose identity is already known.
        guard other.usesTunnel, other.identity != nil, !other.username.isEmpty,
              let tunnel = try? await HelperSetup.tunnel(to: other, password: try? Secrets.password(other.id)) else { return }
        _ = try? await tunnel.wake(addresses)
        tunnel.close()
    }

    private func learn(_ info: WakeInfo, fromHelper: Bool) {
        var next = computer
        if !info.addresses.isEmpty { next.hardwareAddresses = info.addresses }
        next.wakesForNetwork = info.wakes
        if fromHelper { next.helperWakes = true }
        if next != computer { save(next) }
    }

    // MARK: Unlocking the Mac

    private func lockState() async -> Bool? {
        switch route {
        case .fast: macIsLocked
        case .secure: await tunnel?.isScreenLocked()
        default: nil
        }
    }

    /// Types the saved password and Return, once the person has been recognised. Never into a Mac that says
    /// it is unlocked, where it could land in a message.
    func unlockMac(evenIfUnsure: Bool = false) {
        guard !isViewOnly, phase == .live, route == .fast || route == .secure else { return }
        let asked = run
        Task {
            let locked = await lockState()
            guard run == asked else { return }
            if locked == false { toast = .failure("This Mac is not locked, so nothing was typed."); return }
            if locked == nil, !evenIfUnsure { unlockQuestion = .cannotTell; return }
            do {
                guard let password = try Secrets.password(computer.id), !password.isEmpty else { unlockQuestion = .password; return }
                guard try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Authenticate to unlock \(computer.name)") else { return }
                // The Face ID or Touch ID box leaves the app inactive, which blocks input, for a moment after it answers.
                for _ in 0..<30 where screen.isBlocked { try await Task.sleep(for: .milliseconds(100)) }
                // Face ID takes a moment, and the Mac may have been unlocked or the connection replaced meanwhile.
                let still = await lockState()
                guard run == asked, phase == .live, !isViewOnly, !screen.isBlocked, still != false, still != nil || evenIfUnsure else {
                    toast = .failure("Something changed, so nothing was typed.")
                    return
                }
                screen.releaseEverything()
                screen.remote?.type(password, modifiers: [])
                for down in [true, false] { screen.remote?.key(KeyPress(hid: 0x28), down: down, isRepeat: false) }
            } catch LAError.userCancel, LAError.systemCancel, LAError.appCancel {
            } catch { toast = .failure(error.localizedDescription) }
        }
    }

    func savePassword(_ password: String) {
        guard !password.isEmpty else { return }
        do { try Secrets.setPassword(password, computer.id) } catch { toast = .failure(error.localizedDescription); return }
        unlockMac()
    }

    // MARK: Screens

    func showScreen(_ id: UInt32) {
        guard let displays, id != displays.current, displays.all.contains(where: { $0.id == id }) else { return }
        screen.releaseEverything()                       // nothing stays held on the screen being left
        fast?.show(display: id)
    }

    func showApp(_ id: UInt32) {
        fast?.activate(app: id)
        sizeForApp(apps?.all.first { $0.id == id }?.name)
    }
    func askForPictures() { fast?.askForPictures() }
    func askForApplications() { if canLaunch { fast?.askForApplications() } }
    func launch(_ application: MacApplication) {
        fast?.launch(application: application.id)
        sizeForApp(application.name)
    }
    func showWindow(app id: UInt32) { fast?.showWindow(app: id) }

    // MARK: Sound

    var usesSound: Bool {
        get { computer.isMuted != true }
        set {
            var next = computer
            next.isMuted = !newValue
            save(next)
            applySound()
        }
    }

    private func applySound() {
        guard canSound, let fast, let soundBuffer else { return }
        player?.stop()
        player = nil
        if usesSound {
            let next = SoundPlayer(soundBuffer)
            do { try next.start(recording: isSpeaking); player = next } catch { toast = .failure("Sound could not start: \(error.localizedDescription)"); return }
        }
        fast.useSound(usesSound)
    }

    func toggleMic() {
        if isSpeaking { stopMic(); applySound(); return }
        guard canSpeak == true, let fast else { return }
        Task {
            guard await AVAudioApplication.requestRecordPermission() else {
                toast = .failure("Clacks is not allowed to use the microphone. You can allow it in the Settings app.")
                return
            }
            guard self.fast === fast, !isSpeaking else { return }
            isSpeaking = true
            applySound()                                  // the sound starts again in a session that can record
            do {
                try SoundPlayer.prepare(recording: true)
                let capture = MicCapture()
                try capture.start { [weak fast] data in fast?.speak(data) }
                mic = capture
                toast = .success("The Mac can hear you. Choose Clacks Microphone there.")
            } catch {
                stopMic(); applySound()
                toast = .failure("The microphone could not start: \(error.localizedDescription)")
            }
        }
    }

    private func stopMic() {
        guard isSpeaking else { return }
        mic?.stop()
        mic = nil
        isSpeaking = false
        fast?.speak(nil)
    }

    func togglePad() {
        if padIsOn { return stopPad() }
        guard GCController.current?.extendedGamepad != nil else { toast = .failure("Connect a game controller to this device first."); return }
        let pad = PadControl(screen: screen)
        pad.start()
        self.pad = pad
        padIsOn = true
        toast = .success(PadControl.summary)
    }

    private func stopPad() {
        pad?.stop()
        pad = nil
        padIsOn = false
    }

    private func becameLive(_ route: Route, _ remote: any Remote) {
        self.route = route
        screen.remote = remote
        screen.isViewOnly = isViewOnly
        everLive = true
        phase = .live
        Self.frontmost = self
        Self.keepAwake(self, true)
        screen.becomeFirstResponder()
        wakingUntil = nil
        if route != .fast, computer.isPaired, let why = whyNotFast {
            toast = .failure("Not using the Fast connection. \(why) On the Mac, check that Clacks Helper is running and has both permissions.")
        }
        whyNotFast = nil
        meter = Task { [weak self] in await self?.measure() }
        var next = computer
        next.lastUsed = .now
        save(next)
        if route != .fast, computer.isPaired, !hasSwitched, let key = try? Secrets.pairedKey(computer.id) { upgrader = Task { [weak self] in await self?.awaitHelper(key) } }
        if route == .fast, hasSwitched { toast = .success("Now using the Fast connection") }
    }

    /// Asks only whether the helper is there, which starts no visit, then moves over.
    private func awaitHelper(_ key: PairedKey) async {
        while (try? await Task.sleep(for: .seconds(5))) != nil {
            let host = await reachableHost(port: Self.helperPort)
            guard await FastClient.answers(host: host, port: Self.helperPort, key: key), !Task.isCancelled, phase == .live else { continue }
            // Not while they are busy: moving over mid-way through the Mac's password loses what was typed.
            guard Date.now.timeIntervalSince(lastInput) > 10 else { continue }
            isSwitching = true
            hasSwitched = true
            screen.releaseEverything()                       // while there is still a connection to say so on
            standard?.close()
            return
        }
    }

    /// The last picture stays up until the helper's own arrives.
    private func leaveForTheHelper() {
        let had = hasPicture
        tearDown()
        hasPicture = had
    }

    private func connectFast(_ key: PairedKey) async throws {
        let run = run
        screen.picture?.source.smooths = UserDefaults.standard.bool(forKey: "smoothMotion")
        let video = VideoFeed(screen.picture?.source)
        self.video = video
        let sound = SoundBuffer()
        soundBuffer = sound
        video.onFirst = { [weak self] in DispatchQueue.main.async { if let self, self.run == run { self.hasPicture = true } } }
        let host = await reachableHost(port: Self.helperPort)
        // QUIC first where the helper has offered it, then the first way in: some networks let nothing else through.
        var ways: [Data?] = computer.quicPin.map { [$0, nil] } ?? [nil]
        var nearby: NWEndpoint?, looksNearby = UserDefaults.standard.bool(forKey: "directWireless")
        while true {
            guard self.run == run else { throw CancellationError() }
            let pin = ways.isEmpty ? nil : ways.removeFirst()
            let client = FastClient(host: host, port: Self.helperPort, key: key, quic: pin, nearby: nearby, deviceName: UIDevice.current.name) { [weak self] event in
                if case .frame(let sample) = event { video.recorder?.add(sample); video.decoder.decode(sample); return }        // straight to the decoder, never through the main thread
                if case .sound(let data) = event { video.recorder?.add(sound: data); sound.add(data); return }
                DispatchQueue.main.async { if let self, self.run == run { self.received(event) } }
            }
            video.onLost = { [weak client] in client?.requestKeyframe() }
            let shownOn = screen.picture?.window ?? screen.window          // a monitor, when one has the picture
            let view = shownOn?.bounds.size ?? screen.bounds.size
            if view.width > 0, view.height > 0 { client.viewSize = (Int(view.width), Int(view.height)) }
            #if os(visionOS)
            client.framesPerSecond = 90                   // the headset's usual rate; there is no screen to ask
            #else
            client.framesPerSecond = shownOn?.screen.maximumFramesPerSecond ?? 60
            client.showsHighRange = (shownOn?.screen.potentialEDRHeadroom ?? 1) > 1
            #endif
            fast = client
            do {
                try await client.connect(timeout: nearby != nil ? 8 : pin == nil ? 3 : 1.5)
                break
            } catch where !ways.isEmpty && !Task.isCancelled {
                client.close()
            } catch where looksNearby && !Task.isCancelled {
                // No address answered. Last, look for the Mac itself, over direct wireless too.
                looksNearby = false
                client.close()
                guard let found = await FastClient.nearby(key: key) else { throw error }
                nearby = found
            }
        }
        guard let client = fast else { throw CancellationError() }
        guard self.run == run else { throw CancellationError() }
        let remote = FastRemote { [weak client] in client?.send($0) }
        remote.takesPrecise = takesPrecise               // it may have said so already
        becameLive(.fast, remote)
        try await client.waitUntilEnded()
    }

    private func received(_ event: FastEvent) {
        switch event {
        case .size(let width, let height): size = CGSize(width: width, height: height); screen.showContent(size, isVideo: true)
        case .pointer(let p): screen.macMovedPointer(to: p.point.unit, visible: p.visible)
        case .pointerShape(let s):
            screen.macPointer(UIImage(data: s.png)?.cgImage, size: CGSize(width: Int(s.width), height: Int(s.height)), tip: CGPoint(x: Int(s.hotX), y: Int(s.hotY)))
        case .clipboard(let text): take(Clip(text: text))
        case .clip(let clip): take(clip)
        case .clipsReady: takesClips = true
        case .filesReady: takesFiles = true; sendWaiting()
        case .micReady(let has): canSpeak = has
        case .picturesReady: takesPictures = true
        case .launcherReady: canLaunch = true
        case .applications(let found): applications = found
        case .picture(let app, let jpeg): windowPictures[app] = UIImage(data: jpeg)
        case .preciseReady: takesPrecise = true; (screen.remote as? FastRemote)?.takesPrecise = true
        case .sizes(let s): took(s)
        case .covered(let name): covered(name)
        case .locked(let locked): macIsLocked = locked
        case .soundReady: canSound = true; applySound()
        case .wakeInfo(let info): learn(info, fromHelper: true)
        case .displays(let found): displays = found
        case .apps(let found): apps = found
        case .window(let app): windowApp = app
        case .timing(let ms): figures.macDelay = ms
        case .menus(let found): menuBar = found
        case .menuItems(let path, let found): answerMenu(path, found)
        case .typingAt(let area): if let area { screen.follow(area) }
        case .quic(let fingerprint):
            var next = computer
            next.quicPin = fingerprint
            if next != computer { save(next) }
        case .helperVersion(let version):
            var next = computer
            next.helperVersion = version
            if next != computer { save(next) }
        case .addresses(let found):
            var next = computer
            next.otherHosts = found.filter { $0 != computer.host }
            if next != computer { save(next) }
        case .frame, .sound: break
        }
    }

    private func connectStandard(_ password: String) async throws {
        let run = run
        let transport: any ByteTransport
        if computer.usesTunnel {
            guard !computer.username.isEmpty else { throw NeedsPassword.password }
            let tunnel = try await HelperSetup.reach(computer, password: password)
            guard self.run == run else { tunnel.close(); throw CancellationError() }
            self.tunnel = tunnel
            transport = try await tunnel.open(port: computer.screenSharingPort)
        } else {
            guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: computer.screenSharingPort)) else { throw RFBError.unreachable("That port number is not usable.") }
            transport = try await TCPTransport.connect(to: .hostPort(host: NWEndpoint.Host(computer.host), port: port))
        }
        let source = screen.picture?.source, first = Once(), waiting = Newest()
        let client = RFBClient(transport: transport, credentials: Credentials(username: computer.username, password: password),
                               depth: computer.reducedColour ? .reduced : .full) { [weak self] event in
            switch event {
            case .updated(let areas): source?.update(areas); if !first.isSet { first.set() } else { return }
            case .screen(let buffer): source?.set(buffer)
            default: break
            }
            guard waiting.add(event) else { return }
            DispatchQueue.main.async { let events = waiting.take(); if let self, self.run == run { events.forEach(self.received) } }
        }
        guard self.run == run else { transport.close(); throw CancellationError() }
        standard = client
        let remote = ScreenSharingRemote(size: { [weak self] in self?.size ?? .zero },
                                         pointer: { [weak self, weak client] in self?.lastInput = .now; client?.pointer(x: $0, y: $1, buttons: $2) },
                                         key: { [weak self, weak client] in self?.lastInput = .now; client?.key($0, down: $1) })
        try await client.run { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.run == run else { return }
                self.becameLive(self.computer.usesTunnel ? .secure : .open, remote)
                if let tunnel = self.tunnel {
                    Task { await self.findSizes(tunnel) }
                    Task { if let info = try? await tunnel.wakeInfo(), self.run == run { self.learn(info, fromHelper: false) } }
                }
            }
        }
    }

    private func received(_ event: RFBEvent) {
        switch event {
        case .screen(let buffer): size = CGSize(width: buffer.width, height: buffer.height); screen.showContent(size, isVideo: false)
        case .pointer(let x, let y): screen.macMovedPointer(to: CGPoint(x: Double(x) / max(size.width, 1), y: Double(y) / max(size.height, 1)), visible: true)
        case .cursor(let c):
            screen.macPointer(c.flatMap(Self.image), size: CGSize(width: c?.width ?? 1, height: c?.height ?? 1), tip: CGPoint(x: c?.hotX ?? 0, y: c?.hotY ?? 0))
        case .clipboard(let text): take(Clip(text: text))
        case .updated: hasPicture = true                  // only the first one comes this way
        case .name: break
        }
    }

    private static func image(_ c: CursorImage) -> CGImage? {
        CGDataProvider(data: Data(c.bgra) as CFData).flatMap {
            CGImage(width: c.width, height: c.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: c.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                    provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    private func keepLastScreen() {
        if let image = screen.picture?.snapshot() { store.setLastScreen(image, computer.id) }
    }

    // MARK: Speed

    private func measure() async {
        var pace = Pace(), last = ContinuousClock.now, ticks = 0
        while (try? await Task.sleep(for: .seconds(1))) != nil {
            let now = ContinuousClock.now, seconds = (now - last) / .seconds(1)
            last = now
            var frames = video?.take() ?? 0
            if route == .fast, let drawn = screen.picture?.source.takeStats() {
                if let delay = drawn.delay { figures.deviceDelay = Int(delay.rounded()) }
                figures.shownPerSecond = Int((Double(drawn.shown) / seconds).rounded())
                figures.skippedPerSecond = Int((Double(drawn.skipped) / seconds).rounded())
                figures.stuttersPerSecond = Int((Double(drawn.stutters) / seconds).rounded())
            }
            if let load = standard?.takeLoad() {
                frames = load.updates
                if pace.add(updates: load.updates, busy: load.busy, seconds: seconds) { wasSlow() }
            }
            figures.framesPerSecond = frames == 0 ? nil : Int((Double(frames) / seconds).rounded())
            let bytes = (fast?.takeBytes() ?? 0) + (standard?.takeBytes() ?? 0)
            figures.bytesPerSecond = Int(Double(bytes) / seconds)
            if showsStats, ticks.isMultiple(of: 3) { figures.roundTrip = await timeRoundTrip() }
            ticks += 1
        }
    }

    /// How long the Mac takes to answer a new connection, in milliseconds. Not known through a jump host.
    private func timeRoundTrip() async -> Int? {
        guard (computer.jumpHost ?? "").isEmpty else { return nil }
        let port = route == .fast ? Int(Self.helperPort) : route == .secure ? computer.sshPort : computer.screenSharingPort
        let host = await reachableHost(port: port)
        let began = ContinuousClock.now
        guard await Reach.first([host], port: port) != nil else { return nil }
        return Int((ContinuousClock.now - began) / .milliseconds(1))
    }

    private func wasSlow() {
        var said: String?
        if !computer.reducedColour, computer.keepsFullColour != true {
            var next = computer
            next.reducedColour = true
            save(next)
            standard?.setDepth(.reduced)
            said = "The picture was slow, so Less data is now on."
        }
        if !offeredHelper, route == .secure, !computer.isPaired, HelperSetup.zip != nil {
            offeredHelper = true
            var offer = Toast.success((said.map { $0 + " " } ?? "The picture is slow. ") + "The Clacks Helper is much faster.")
            offer.action = Toast.Action(title: "Install") { [weak self] in self?.asksToInstallHelper = true }
            toast = offer
        } else if let said { toast = .success(said) }
    }

    func installHelper() {
        guard let tunnel else { return }
        let id = computer.id
        toast = .success("Installing the helper on the Mac")
        let hidden = coveredBy.map { " Quit \($0) on that Mac first, or you will not see the question." } ?? ""
        Task {
            do {
                try await HelperSetup.install(over: tunnel, for: id)
                var next = computer
                next.isPaired = true
                save(next)
                toast = .success("Installed. On the Mac, choose Allow, then click the Clacks icon in the menu bar and allow both permissions. Then connect again." + hidden)
            } catch { toast = .failure(error.localizedDescription) }
        }
    }

    // MARK: Screen size

    var bestSize: ScreenSize? { sizes?.best(for: screen.bounds.size) }

    private func findSizes(_ tunnel: SSHTunnel) async {
        let run = run
        do {
            let found = try await ScreenSizer.open(tunnel)
            guard self.run == run else { found.close(); return }
            sizer = found
            covered(await found.coveredBy)
            took(await found.sizes)
        } catch { if self.run == run { sizesProblem = error.localizedDescription } }
    }

    private func covered(_ name: String?) {
        guard name != coveredBy else { return }
        coveredBy = name
        if let name { toast = .failure("\(name) is filling this Mac's screen, so you are seeing its picture, not the Mac's own desktop. Changing the screen size will not help.") }
    }

    private func took(_ next: ScreenSizes) {
        let isFirst = sizes == nil
        let before = sizes?.now
        if sizes != next { sizes = next }
        screen.pixelsPerPoint = CGFloat(next.now.pixelWidth) / CGFloat(max(next.now.width, 1))
        if let asked = sizeAsked {
            sizeAsked = nil
            isChangingSize = false
            if next.now != asked { toast = .failure("The Mac did not change to \(asked.width) by \(asked.height).") }
            else if let before { checkPicture(from: before, to: asked) }
        } else if isFirst, coveredBy == nil, let wanted = computer.screenSize, wanted != next.now, next.all.contains(wanted) { change(to: wanted) }
    }

    /// The Mac saying it changed is not enough: the picture arriving here has to change size too.
    private func checkPicture(from old: ScreenSize, to new: ScreenSize) {
        let limit = route == .fast ? FastPicture.longestEdge : Int.max
        guard Self.pictureSize(old, limit: limit) != Self.pictureSize(new, limit: limit) else { return }
        let run = run, shown = sizeBefore
        pictureCheck?.cancel()
        pictureCheck = Task {
            for _ in 0..<24 {
                try? await Task.sleep(for: .milliseconds(250))
                if Task.isCancelled || self.run != run || size != shown { return }
            }
            toast = .failure("The Mac says it is now \(new.width) by \(new.height), but the picture here has not changed size.")
        }
    }

    private static func pictureSize(_ s: ScreenSize, limit: Int) -> [Int] {
        let width = s.pixelWidth, height = s.pixelWidth * s.height / max(s.width, 1)
        let scale = min(1, Double(limit) / Double(max(width, height, 1)))
        return [Int(Double(width) * scale) / 2, Int(Double(height) * scale) / 2]
    }

    /// Remembered for the next visit. The Mac goes back to its own size when this one ends.
    func choose(_ size: ScreenSize) {
        guard let sizes, !isChangingSize else { return }
        var next = computer
        if sizesByApp, let app = apps?.all.first(where: { $0.id == apps?.current })?.name {
            next.appSizes = (next.appSizes ?? [:]).merging([app: size]) { $1 }
        } else {
            next.screenSize = size == sizes.own ? nil : size
        }
        save(next)
        if size != sizes.now { change(to: size) }
    }

    private var sizesByApp: Bool { UserDefaults.standard.bool(forKey: "sizePerApp") }

    /// An app picked here gets the size chosen for it, or else the Mac's usual one, so none carries over from another.
    private func sizeForApp(_ name: String?) {
        guard sizesByApp, let name, let sizes, !isChangingSize, coveredBy == nil else { return }
        let wanted = computer.appSizes?[name] ?? computer.screenSize ?? sizes.own
        if wanted != sizes.now, wanted == sizes.own || sizes.all.contains(wanted) { change(to: wanted) }
    }

    private func change(to size: ScreenSize) {
        pictureCheck?.cancel()
        sizeBefore = self.size
        sizeAsked = size
        isChangingSize = true
        if let fast { fast.use(size); return }
        guard let sizer else { return }
        let run = run
        Task {
            do {
                let next = try await sizer.use(size)
                if self.run == run { took(next) }
            } catch {
                guard self.run == run else { return }
                sizeAsked = nil
                isChangingSize = false
                toast = .failure(error.localizedDescription)
            }
        }
    }

    // MARK: Controls

    var usesReducedColour: Bool {
        get { computer.reducedColour }
        set {
            var next = computer
            next.reducedColour = newValue
            if !newValue { next.keepsFullColour = true }
            save(next)
            standard?.setDepth(newValue ? .reduced : .full)
        }
    }

    /// Off, once, locked, off.
    func cycle(_ m: KeyModifiers) { modifiers[m] = switch modifiers[m] { case nil: .once; case .once: .locked; case .locked: nil } }

    // MARK: Files

    /// Sends whatever is waiting to the Mac's Downloads folder, one at a time.
    func sendWaiting() {
        guard !Outbox.shared.files.isEmpty, sending == nil else { return }
        guard !isViewOnly else { toast = .failure("Turn off Look only to send files."); return }
        guard takesFiles, let fast else {
            if phase == .live { toast = .failure("Sending files needs the Clacks Helper, up to date, on this Mac.") }
            return
        }
        sending = Task {
            while !Task.isCancelled, let url = Outbox.shared.files.first {
                toast = .success("Sending \(url.lastPathComponent)")
                do {
                    let name = try await fast.send(file: url)
                    toast = .success("Saved \(name) in Downloads on the Mac")
                } catch {
                    toast = .failure("\(url.lastPathComponent) was not sent. \(error.localizedDescription)")
                }
                Outbox.shared.done(url)
            }
            if !Task.isCancelled { sending = nil }      // a cancelled one has already been replaced
        }
    }

    // MARK: Clipboard

    private var canSync: Bool { route == .fast || route == .secure }

    /// Command-V brings this device's clipboard along. Command-C and Command-X fetch the Mac's afterwards.
    private func intercept(_ key: KeyPress) -> Bool {
        // Command, Option and a number goes to that screen.
        if key.modifiers.subtracting(.capsLock) == [.command, .option], let all = displays?.all {
            let number = Int(key.hid) - 0x1E                        // the keyboard's own number for "1"
            if all.indices.contains(number) { showScreen(all[number].id); return true }
        }
        guard key.modifiers.subtracting(.capsLock) == .command, canSync else { return false }
        switch key.hid {
        case KeyPress.v:
            guard UIPasteboard.general.changeCount != pasteboardSent, hasSomethingToPaste else { return false }
            Task {
                // Never paste after a failure: the Mac would put in whatever it had before.
                do { try await sendClipboard(); pasteOnMac() } catch { toast = .failure(error.localizedDescription) }
            }
            return true
        case KeyPress.c, KeyPress.x:
            if route == .secure { Task { try? await Task.sleep(for: .milliseconds(400)); await copyFromMac(quietly: true) } }
            return false                                 // the key itself still goes to the Mac
        default: return false
        }
    }

    /// iPadOS asks before an app reads what another app copied, and the person can say no.
    private struct ClipboardNotAllowed: LocalizedError {
        var errorDescription: String? { "Clacks was not allowed to read the clipboard. You can allow it under Paste from Other Apps in the Settings app." }
    }

    private func pasteOnMac() {
        let v = KeyPress(hid: KeyPress.v, characters: "v", plain: "v", modifiers: .command)
        screen.remote?.key(v, down: true, isRepeat: false)
        screen.remote?.key(v, down: false, isRepeat: false)
    }

    /// Pictures and links only reach a helper that takes them.
    private var hasSomethingToPaste: Bool {
        let board = UIPasteboard.general
        return board.hasStrings || takesClips && (board.hasImages || board.hasURLs)
    }

    private func readClip() -> Clip {
        let board = UIPasteboard.general
        var clip = Clip(text: board.string)
        guard takesClips else { return clip }
        clip.rtf = board.data(forPasteboardType: UTType.rtf.identifier)
        clip.html = board.data(forPasteboardType: UTType.html.identifier)
        clip.png = board.data(forPasteboardType: UTType.png.identifier) ?? (board.hasImages ? board.image?.pngData() : nil)
        if let url = board.url, !url.isFileURL { clip.url = url.absoluteString }
        return clip
    }

    private func sendClipboard() async throws {
        let count = UIPasteboard.general.changeCount
        let clip = readClip()
        guard !clip.isEmpty else {
            pasteboardSent = count                       // so the next Command-V pastes the Mac's own clipboard
            throw ClipboardNotAllowed()
        }
        if route == .fast, let fast {
            if clip.isRich, takesClips { try fast.send(clip) } else { try fast.sendClipboard(clip.text ?? "") }
            try await Task.sleep(for: .milliseconds(120))        // the Mac sets its clipboard on its main thread
        } else if let tunnel, let text = clip.text { try await tunnel.writeClipboard(text) }
        macClipboard = clip
        pasteboardSent = count
    }

    /// The Paste button. Without a secure route there is no clipboard to reach, so the text is typed instead.
    func pasteToMac() {
        guard hasSomethingToPaste else { toast = .failure("There is nothing on this device's clipboard that can be pasted."); return }
        guard canSync else {
            guard let text = UIPasteboard.general.string else { toast = .failure(ClipboardNotAllowed().localizedDescription); return }
            screen.remote?.type(String(text.prefix(2000)), modifiers: [])
            toast = .success(text.count > 2000 ? "Typed the first 2,000 characters" : "Typed the clipboard on the Mac")
            return
        }
        Task {
            do { try await sendClipboard(); pasteOnMac(); toast = .success("Pasted on the Mac") } catch { toast = .failure(error.localizedDescription) }
        }
    }

    func copyFromMac(quietly: Bool = false) async {
        if route == .open { toast = .failure("Copying from the Mac needs the secure tunnel or the Mac helper."); return }
        if route == .fast {                              // already here: the helper sends every copy at once
            toast = macClipboard == nil ? .failure("Nothing has been copied on the Mac since you connected.") : .success("Copied to this device")
            if let macClipboard { put(macClipboard) }
            return
        }
        guard let tunnel else { return }
        do {
            let text = try await tunnel.readClipboard()
            if text.isEmpty { if !quietly { toast = .failure("There is no text on the Mac's clipboard.") }; return }
            if quietly, text == macClipboard?.text { return }
            macClipboard = Clip(text: text)
            put(Clip(text: text))
            toast = .success("Copied to this device")
        } catch { toast = .failure(error.localizedDescription) }
    }

    private func take(_ clip: Clip) {
        guard !clip.isEmpty, clip.text != "" || clip.isRich else { return }
        macClipboard = clip
        put(clip)
        toast = .success("Copied to this device")
    }

    private func put(_ clip: Clip) {
        var item: [String: Any] = [:]
        if let text = clip.text { item[UTType.utf8PlainText.identifier] = text }
        if let url = clip.url.flatMap(URL.init(string:)) { item[UTType.url.identifier] = url }
        if let rtf = clip.rtf { item[UTType.rtf.identifier] = rtf }
        if let html = clip.html { item[UTType.html.identifier] = html }
        if let png = clip.png { item[UTType.png.identifier] = png }
        UIPasteboard.general.items = [item]
        pasteboardSent = UIPasteboard.general.changeCount        // the Mac already has it
    }
}

/// Decodes frames as they arrive and hands each picture to the view, never through the main thread.
private final class VideoFeed: @unchecked Sendable {
    private let source: PictureView.Source?
    var onLost: (@Sendable () -> Void)?, onFirst: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var frames = 0
    func take() -> Int { lock.withLock { defer { frames = 0 }; return frames } }
    private var saving: Recorder?
    var recorder: Recorder? { get { lock.withLock { saving } } set { lock.withLock { saving = newValue } } }
    init(_ source: PictureView.Source?) { self.source = source }

    private(set) lazy var decoder = VideoDecoder(onPicture: { [weak self] in self?.show($0, $1) }, onLost: { [weak self] in self?.onLost?() })

    private func show(_ frame: CVPixelBuffer, _ arrived: Double) {
        source?.show(frame, arrived: arrived)
        let first = lock.withLock { frames += 1; defer { onFirst = nil }; return onFirst }
        first?()
    }
}

/// Only ever touched by the connection's own reading loop.
private final class Once: @unchecked Sendable { private(set) var isSet = false; func set() { isSet = true } }

/// What the main thread has not dealt with yet, the newest of each kind. A server that talks too fast cannot fill the memory.
final class Newest: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [RFBEvent] = []

    /// True when nothing was waiting, so somebody has to come and take it.
    func add(_ event: RFBEvent) -> Bool {
        lock.withLock {
            let wasEmpty = events.isEmpty
            events.removeAll { Self.kind($0) == Self.kind(event) }
            events.append(event)
            return wasEmpty
        }
    }
    func take() -> [RFBEvent] { lock.withLock { defer { events = [] }; return events } }

    private static func kind(_ event: RFBEvent) -> Int {
        switch event { case .screen: 0; case .updated: 1; case .cursor: 2; case .pointer: 3; case .name: 4; case .clipboard: 5 }
    }
}
