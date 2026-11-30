import AppKit
import CoreGraphics
import ApplicationServices
import os

// MARK: - C Event Tap Callback

/// Global C callback for the CGEventTap. `userInfo` carries a TapContext owned
/// for the full lifetime of the tap's dedicated background run loop.
private func brightnessKeyEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let context = Unmanaged<BrightnessKeyTapContext>.fromOpaque(userInfo).takeUnretainedValue()
    guard let service = context.service else { return Unmanaged.passUnretained(event) }
    return service.handleEventFromCallback(type: type, event: event, generation: context.generation)
}

private final class BrightnessKeyTapContext {
    weak var service: BrightnessKeyService?
    let generation: UUID
    init(service: BrightnessKeyService, generation: UUID) {
        self.service = service
        self.generation = generation
    }
}

/// Dedicated run-loop thread hosting the global CGEventTap so main-thread UI,
/// display-reconfiguration, or CoreAudio stalls can never freeze keyboard input.
private final class KeyTapThread: @unchecked Sendable {
    private let lock = NSLock()
    private var loop: CFRunLoop?
    private var stopping = false

    func start(body: @escaping @Sendable (CFRunLoop) -> Void) {
        let worker = Thread { [self] in
            let current = CFRunLoopGetCurrent()!
            var sourceContext = CFRunLoopSourceContext()
            let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &sourceContext)
            CFRunLoopAddSource(current, keepAlive, .commonModes)
            lock.lock()
            loop = current
            let shouldRun = !stopping
            lock.unlock()
            if shouldRun {
                body(current)
            }
            CFRunLoopRemoveSource(current, keepAlive, .commonModes)
            lock.lock()
            loop = nil
            lock.unlock()
        }
        worker.name = "com.crisp.app.brightness-key-tap"
        worker.qualityOfService = .userInteractive
        worker.start()
    }

    func requestStop() {
        lock.lock()
        stopping = true
        let current = loop
        lock.unlock()
        if let current {
            CFRunLoopPerformBlock(current, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(current) }
            CFRunLoopWakeUp(current)
        }
    }
}

// MARK: - BrightnessKeyService

/// Intercepts macOS brightness keys and routes them to the display under the mouse cursor.
/// When the cursor is on an external display the key event is consumed and the external
/// display's brightness is adjusted via BrightnessService. When the cursor is on the
/// built-in display the event is passed through so macOS adjusts it normally.
/// Also intercepts the volume/mute keys when the default audio output is a monitor with
/// DDC speaker volume, routing them to VolumeService (see routeVolumePress).
@MainActor
final class BrightnessKeyService: @unchecked Sendable {
    static let shared = BrightnessKeyService()
    private init() {
        installObservers()
    }

    // MARK: - Routing Snapshot

    private struct ExternalDisplayBounds: Sendable {
        let id: CGDirectDisplayID
        let bounds: CGRect
    }

    private struct RoutingSnapshot: Sendable {
        var hasExplicitTargets = false
        var externalDisplays: [ExternalDisplayBounds] = []
        var volumeTargetID: CGDirectDisplayID?
    }

    private nonisolated let routingLock = OSAllocatedUnfairLock(initialState: RoutingSnapshot())

    /// Updates the lock-guarded snapshot read by the background CGEventTap callback
    /// so key routing never hops to MainActor or performs synchronous CoreAudio IPC.
    func refreshRoutingSnapshot() {
        let displays = DisplayManagerAccessor.shared.displays
        let hasExplicit = explicitTargets() != nil
        let externals = displays.compactMap { display -> ExternalDisplayBounds? in
            guard !display.isBuiltin else { return nil }
            let bounds = CGDisplayBounds(display.displayID)
            guard !bounds.isEmpty else { return nil }
            return ExternalDisplayBounds(id: display.displayID, bounds: bounds)
        }
        let volumeTargetID = VolumeService.shared.displayForDefaultAudioOutput(in: displays)?.displayID
        routingLock.withLock { state in
            state.hasExplicitTargets = hasExplicit
            state.externalDisplays = externals
            state.volumeTargetID = volumeTargetID
        }
    }

    // MARK: - Private State

    private var tapThread: KeyTapThread?
    private var tapGeneration = UUID()
    private var screenObserver: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    /// Monotonic time (systemUptime) of the last tap disable. retryUntilArmed
    /// waits rearmSettleDelay past this before re-arming, to avoid the freeze
    /// a re-arm during an unresolved revoke causes. (kome)
    private var disabledAt: TimeInterval = 0

    private func installObservers() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRoutingSnapshot() }
        }
        accessibilityObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAccessibilityChange() }
        }
    }

    private func handleAccessibilityChange() {
        if tapThread != nil {
            guard !AXIsProcessTrusted() else { return }
            Self.log.notice("Accessibility trust revoked, tearing the key tap down immediately")
            disabledAt = ProcessInfo.processInfo.systemUptime
            stop()
            retryUntilArmed()
        } else if AXIsProcessTrusted() {
            armIfSettled()
        }
    }

    // MARK: - NX Media Key Constants
    // `nonisolated` (immutable Sendable constants) so the nonisolated tap
    // callback can read them without hopping to the main actor.

    /// CGEventType raw value for NSSystemDefined / NX_SYSDEFINED events (media keys).
    private nonisolated static let cgEventTypeSystemDefinedRaw: UInt32 = 14
    /// NX_SUBTYPE_AUX_CONTROL_BUTTONS, the subtype value for media/function keys.
    private nonisolated static let nxSubtypeAuxControlButtons: Int16 = 8
    /// NX_KEYTYPE_BRIGHTNESS_UP
    private nonisolated static let nxKeytypeBrightnessUp: Int = 2
    /// NX_KEYTYPE_BRIGHTNESS_DOWN
    private nonisolated static let nxKeytypeBrightnessDown: Int = 3
    /// NX_KEYTYPE_SOUND_UP / NX_KEYTYPE_SOUND_DOWN / NX_KEYTYPE_MUTE
    private nonisolated static let nxKeytypeSoundUp: Int = 0
    private nonisolated static let nxKeytypeSoundDown: Int = 1
    private nonisolated static let nxKeytypeMute: Int = 7

    /// Tap lifecycle at notice: #57 lost a round trip on a silently dead tap.
    private nonisolated static let log = Logger(subsystem: "com.crisp.app", category: "keys")

    // MARK: - Start / Stop

    /// Installs the event tap on a dedicated background run loop. Requires Accessibility
    /// permissions. Safe to call multiple times; a running tap will not be re-created.
    func start() {
        guard tapThread == nil else { return }
        refreshRoutingSnapshot()

        // Try creating the tap directly, AXIsProcessTrusted can be unreliable
        // with ad-hoc signed Debug builds (TCC entry invalidates after each rebuild).
        let mask = CGEventMask(1 << Self.cgEventTypeSystemDefinedRaw)
            | CGEventMask(1 << CGEventType.keyDown.rawValue)
        let generation = UUID()
        let ready = DispatchSemaphore(value: 0)
        let started = OSAllocatedUnfairLock(initialState: false)
        let runner = KeyTapThread()

        tapGeneration = generation
        tapThread = runner

        runner.start { [weak self] current in
            guard let self else { ready.signal(); return }
            let context = BrightnessKeyTapContext(service: self, generation: generation)
            let userInfo = Unmanaged.passUnretained(context).toOpaque()
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: brightnessKeyEventCallback,
                userInfo: userInfo
            ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
                ready.signal()
                return
            }

            withExtendedLifetime(context) {
                CFRunLoopAddSource(current, source, .commonModes)
                started.withLock { $0 = true }
                ready.signal()
                CFRunLoopRun()
                // Remove source before disabling and invalidating so no synthetic
                // tapDisabledByUserInput callback can re-enter during teardown.
                CFRunLoopRemoveSource(current, source, .commonModes)
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
            }
        }

        _ = ready.wait(timeout: .now() + 0.5)
        guard started.withLock({ $0 }) else {
            runner.requestStop()
            tapThread = nil
            retryUntilArmed()
            return
        }

        stopRetrying()
        startTrustWatchdog()
        Self.log.notice("key tap armed")
    }

    /// Removes the event tap cleanly without blocking the main thread.
    func stop() {
        stopTrustWatchdog()
        tapGeneration = UUID()
        if let runner = tapThread {
            Self.log.notice("key tap removed")
            tapThread = nil
            runner.requestStop()
        }
    }

    // MARK: - Accessibility retry
    // No reliable system notification exists for every Accessibility-trust edge case,
    // so keep polling + activation retry alongside the distributed notification. (b00d.2)

    private var pollTimer: Timer?
    private var activationObserver: NSObjectProtocol?

    private func retryUntilArmed() {
        // ponytail: unbounded 2s poll; tapCreate is cheap and it stops the instant the grant
        // lands. The activation observer just makes it feel instant when the user clicks back in.
        if pollTimer == nil {
            Self.log.notice("key tap refused (Accessibility not granted for this build?), retrying every 2 s")
            pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                MainActor.assumeIsolated { self.armIfSettled() }
            }
        }
        if activationObserver == nil {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.armIfSettled() }
            }
        }
    }

    /// Long enough to outlast the AXIsProcessTrusted()/TCC lag that follows a
    /// revoke; re-arming before that churns and freezes input. (kome)
    private static let rearmSettleDelay: TimeInterval = 3.0

    /// disabledAt is 0 on the initial grant flow, so this arms immediately then.
    private func armIfSettled() {
        guard ProcessInfo.processInfo.systemUptime - disabledAt >= Self.rearmSettleDelay else { return }
        start()
    }

    private func stopRetrying() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let obs = activationObserver {
            NotificationCenter.default.removeObserver(obs)
            activationObserver = nil
        }
    }

    // MARK: - Trust watchdog
    // Fallback behind com.apple.accessibility.api: tears down the tap quickly if
    // trust drops without a notification. (kome)

    private var trustWatchdog: Timer?

    private func startTrustWatchdog() {
        guard trustWatchdog == nil else { return }
        trustWatchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                guard self.tapThread != nil, !AXIsProcessTrusted() else { return }
                Self.log.notice("Accessibility trust dropped, tearing the key tap down")
                self.disabledAt = ProcessInfo.processInfo.systemUptime
                self.stop()
                self.retryUntilArmed()
            }
        }
    }

    private func stopTrustWatchdog() {
        trustWatchdog?.invalidate()
        trustWatchdog = nil
    }

    // MARK: - Event Handling
    // Called from the C callback on the dedicated key-tap background thread.
    // All passthrough returns use passUnretained (never passRetained, which leaks
    // every intercepted CGEvent).

    nonisolated func handleEventFromCallback(
        type: CGEventType,
        event: CGEvent,
        generation: UUID
    ) -> Unmanaged<CGEvent>? {
        // The system disabled the tap. Never re-enable it here: after a revoke,
        // AXIsProcessTrusted() keeps returning a cached true for a second or
        // two, and re-enabling in that window churns and freezes clicks
        // system-wide. Stop the run loop and let retryUntilArmed re-install
        // once trust has actually resolved. (kome)
        if type.rawValue == CGEventType.tapDisabledByTimeout.rawValue ||
           type.rawValue == CGEventType.tapDisabledByUserInput.rawValue {
            Self.log.notice("key tap disabled by the system (\(type.rawValue == CGEventType.tapDisabledByTimeout.rawValue ? "timeout" : "user input", privacy: .public)), re-arming after settle")
            CFRunLoopStop(CFRunLoopGetCurrent())
            Task { @MainActor [weak self] in
                guard let self, self.tapGeneration == generation else { return }
                self.disabledAt = ProcessInfo.processInfo.systemUptime
                self.stop()
                self.retryUntilArmed()
            }
            return Unmanaged.passUnretained(event)
        }

        // Fallback: raw keyDown for brightness (144/145). In clamshell mode macOS can suppress
        // the NX_SYSDEFINED aux event while the raw keyDown still flows (issue #21). Third-party
        // keyboards in media-key mode send the pair as F14/F15 (107/113) with no SYSDEFINED
        // event at all (issue #69).
        if type.rawValue == CGEventType.keyDown.rawValue {
            let kc = event.getIntegerValueField(.keyboardEventKeycode)
            switch kc {
            case 144, 113:
                return routeBrightnessPress(up: true, event: event)
            case 145, 107:
                return routeBrightnessPress(up: false, event: event)
            default:
                return Unmanaged.passUnretained(event)
            }
        }

        guard type.rawValue == Self.cgEventTypeSystemDefinedRaw else {
            return Unmanaged.passUnretained(event)
        }

        // Convert to NSEvent to inspect media-key subtype.
        guard let nsEvent = NSEvent(cgEvent: event) else { return Unmanaged.passUnretained(event) }
        guard nsEvent.subtype.rawValue == Self.nxSubtypeAuxControlButtons else {
            return Unmanaged.passUnretained(event)
        }

        let data1 = nsEvent.data1
        let keyCode = (data1 >> 16) & 0xFF
        let isKeyDown = (data1 & 0x0100) == 0   // bit 8 clear → key down

        switch keyCode {
        case Self.nxKeytypeBrightnessUp, Self.nxKeytypeBrightnessDown:
            // For key-up events always pass through, only consume key-down on external displays.
            guard isKeyDown else { return Unmanaged.passUnretained(event) }
            return routeBrightnessPress(up: keyCode == Self.nxKeytypeBrightnessUp, event: event)
        case Self.nxKeytypeSoundUp, Self.nxKeytypeSoundDown, Self.nxKeytypeMute:
            guard isKeyDown else { return Unmanaged.passUnretained(event) }
            return routeVolumePress(keyCode: keyCode, event: event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// Shared routing for a brightness key-down, from both the media-key and the
    /// raw-keyDown path. Returns nil to consume when we adjusted a display
    /// ourselves, or a pass-through of `event` otherwise.
    nonisolated private func routeBrightnessPress(up: Bool, event: CGEvent) -> Unmanaged<CGEvent>? {
        let fine = event.flags.contains([.maskAlternate, .maskShift])
        let snapshot = routingLock.withLock { $0 }

        if snapshot.hasExplicitTargets {
            Task { @MainActor [weak self] in
                guard let self, let targets = self.explicitTargets() else { return }
                self.adjustDisplays(targets, up: up, fine: fine)
            }
            return nil
        }

        let pointer = CGEvent(source: nil)?.location ?? event.location
        guard let matched = snapshot.externalDisplays.first(where: { $0.bounds.contains(pointer) }) else {
            return Unmanaged.passUnretained(event)
        }

        let displayID = matched.id
        Task { @MainActor [weak self] in
            guard let self else { return }
            let displays = DisplayManagerAccessor.shared.displays
            guard let display = displays.first(where: { $0.displayID == displayID }) else { return }
            self.adjustDisplays([display], up: up, fine: fine)
        }
        return nil
    }

    /// Routes a volume/mute key-down to DDC speaker volume, only when the
    /// default audio output is that monitor (issue #23): HDMI/DP audio has no
    /// macOS volume control otherwise, and any other route passes through.
    nonisolated private func routeVolumePress(keyCode: Int, event: CGEvent) -> Unmanaged<CGEvent>? {
        guard let targetID = routingLock.withLock({ $0.volumeTargetID }) else {
            return Unmanaged.passUnretained(event)
        }

        // Option+Shift moves a quarter of a stop, the same finer grid the brightness
        // keys use. Read off the event here, where the flags still are.
        let fine = event.flags.contains([.maskAlternate, .maskShift])
        Task { @MainActor in
            guard let target = DisplayManagerAccessor.shared.displays.first(where: { $0.displayID == targetID })
            else { return }
            let service = VolumeService.shared
            switch keyCode {
            case Self.nxKeytypeMute:
                service.toggleMute(for: target)
            case Self.nxKeytypeSoundUp:
                service.setVolume(BrightnessKeySteps.next(from: target.volume, up: true, fine: fine), for: target)
            default:
                service.setVolume(BrightnessKeySteps.next(from: target.volume, up: false, fine: fine), for: target)
            }
            if let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == target.displayID
            }) {
                BrightnessHUDService.shared.show(
                    level: target.volume,
                    image: target.volume <= 0 ? .mute : .volume,
                    on: screen
                )
            }
        }
        // Consume: macOS must not also show its "no volume control" OSD on top.
        return nil
    }

    /// The Brightness Keys target setting's displays, or nil to leave the
    /// choice to the pointer (underCursor, or a selected set with none
    /// attached, so a press still does something instead of being dead).
    private func explicitTargets() -> [DisplayInfo]? {
        let displays = DisplayManagerAccessor.shared.displays
        switch SettingsService.shared.brightnessKeyTarget {
        case .allDisplays:
            return displays
        case .selected:
            let selected = SettingsService.shared.brightnessKeySelectedDisplayUUIDs
            let targets = displays.filter { selected.contains($0.displayUUID) }
            return targets.isEmpty ? nil : targets
        case .underCursor:
            return nil
        }
    }

    /// Steps brightness for a shortcut bound in Settings > Keyboard Shortcuts
    /// (issue #160), for keyboards whose brightness keys are missing or taken.
    /// Same stops, fades, banner and targets as the keys, except it moves the
    /// built-in itself under the cursor: a shortcut has no event to pass through.
    func adjustFromShortcut(up: Bool) {
        if let targets = explicitTargets() {
            adjustDisplays(targets, up: up)
            return
        }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }),
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let display = DisplayManagerAccessor.shared.displays.first(where: { $0.displayID == displayID })
        else { return }
        adjustDisplays([display], up: up)
    }

    /// Moves each display to its next stop through BrightnessService's smooth
    /// fade, and shows the HUD. Backs every key mode and the shortcuts; `fine`
    /// is the quarter step Option+Shift asks for (a shortcut always moves a
    /// whole stop).
    @MainActor
    private func adjustDisplays(_ displays: [DisplayInfo], up: Bool, fine: Bool = false) {
        let screens = NSScreen.screens
        for display in displays {
            // Step from the fade's target while one is running, not from the value
            // it is passing through, or a held key never gets past the first stop.
            let from = BrightnessService.shared.inFlightTarget(for: display.displayID) ?? display.brightness
            let newBrightness = max(0.0, min(display.maxBrightness,
                                             BrightnessKeySteps.next(from: from, up: up, fine: fine)))
            BrightnessService.shared.setBrightnessSmooth(newBrightness, for: display)
            if let screen = screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == display.displayID
            }) {
                BrightnessHUDService.shared.show(brightness: newBrightness / display.maxBrightness * 100.0, on: screen)
            }
        }
    }
}
