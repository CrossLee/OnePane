import AppKit
import Carbon
import CrossToolCore
import Testing
@testable import CrossToolApp

@MainActor
@Suite("Global hot key recovery", .serialized)
struct GlobalHotKeyRecoveryTests {
    typealias Command = GlobalShortcutCommand
    private let shortcuts: [Command: GlobalShortcut] = [
        .screenshotRegion: GlobalShortcut(keyCode: 0, modifiers: .option),
        .screenshotScrolling: GlobalShortcut(keyCode: 1, modifiers: .option),
        .toggleFlashBar: GlobalShortcut(keyCode: 49, modifiers: .option),
    ]

    // Only stub the exclusive reservation. Exercise the real Carbon event
    // handler without grabbing any shortcuts from the user's session.
    @MainActor
    private final class Reservations {
        var blocked: Set<UInt32> = [1, 49]
        var active: [Command: GlobalShortcut] = [:]
        var attempts: [UInt32] = []
        var releases: [UInt32] = []
        var actions: [Command] = []
        var retries: [GlobalHotKeyManager.StartResult] = []

        func makeManager() -> GlobalHotKeyManager {
            _ = NSApplication.shared
            let manager = GlobalHotKeyManager(register: { [self] command, shortcut in
                attempts.append(shortcut.keyCode)
                guard !blocked.contains(shortcut.keyCode) else {
                    return .failed(OSStatus(eventHotKeyExistsErr))
                }
                #expect(active[command] == nil)
                active[command] = shortcut
                return .active { [self] in
                    releases.append(shortcut.keyCode)
                    active[command] = nil
                }
            }, action: { [self] command in actions.append(command) })
            manager.onRetry = { [self] result in retries.append(result) }
            return manager
        }
    }

    private func send(_ command: Command, released: Bool = false) throws {
        var event: EventRef?
        let kind = released ? kEventHotKeyReleased : kEventHotKeyPressed
        let status = CreateEvent(
            nil, OSType(kEventClassKeyboard), UInt32(kind),
            GetCurrentEventTime(), 0, &event
        )
        try #require(status == noErr)
        let keyEvent = try #require(event)
        defer { ReleaseEvent(keyEvent) }
        var identifier = EventHotKeyID(signature: 0x4352_5354, id: command.registrationID)
        let parameterStatus = SetEventParameter(
            keyEvent, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            MemoryLayout<EventHotKeyID>.size, &identifier
        )
        try #require(parameterStatus == noErr)
        #expect(SendEventToEventTarget(keyEvent, GetApplicationEventTarget()) == noErr)
    }

    @Test("A login conflict keeps region capture active and retries only missing keys")
    func partialStartAndRecovery() throws {
        let keys = Reservations()
        let manager = keys.makeManager()
        defer { manager.stop() }
        let result = manager.start(shortcuts: shortcuts)
        #expect(!result.succeeded)
        #expect(result.failedCommands == [.screenshotScrolling, .toggleFlashBar])
        #expect(keys.active == [.screenshotRegion: shortcuts[.screenshotRegion]!])
        #expect(manager.configuredShortcuts == shortcuts)
        try send(.screenshotRegion)
        try send(.toggleFlashBar)
        #expect(keys.actions == [.screenshotRegion])

        keys.blocked.remove(49)
        manager.retryUnavailable()
        #expect(keys.retries.last?.failedCommands == [.screenshotScrolling])
        #expect(keys.attempts == [0, 1, 49, 1, 49])
        try send(.screenshotRegion) // still held, not a second invocation
        try send(.screenshotRegion, released: true)
        try send(.screenshotRegion)
        try send(.toggleFlashBar)
        #expect(keys.actions == [.screenshotRegion, .screenshotRegion, .toggleFlashBar])

        keys.blocked.removeAll()
        manager.retryUnavailable()
        manager.retryUnavailable()
        #expect(keys.attempts == [0, 1, 49, 1, 49, 1])
        #expect(keys.retries.count == 2)
        #expect(keys.retries.last?.succeeded == true)
        #expect(keys.active == shortcuts)
        #expect(keys.releases.isEmpty)
        manager.stop()
        #expect(keys.releases.sorted() == [0, 1, 49])
    }

    @Test("All keys can recover automatically without a relaunch or activation")
    func automaticRecovery() async throws {
        let keys = Reservations()
        keys.blocked.insert(0)
        let manager = keys.makeManager()
        defer { manager.stop() }
        #expect(manager.start(shortcuts: shortcuts).failedCommands.count == 3)
        keys.blocked.removeAll()
        let deadline = ContinuousClock.now + .seconds(5)
        while keys.retries.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(keys.retries.last?.succeeded == true)
        #expect(keys.active == shortcuts)
        try send(.screenshotRegion)
        try send(.toggleFlashBar)
        #expect(keys.actions == [.screenshotRegion, .toggleFlashBar])
    }

    @Test("Recording a new shortcut suspends even pending automatic retries")
    func suspendedRegistration() async throws {
        let keys = Reservations()
        let manager = keys.makeManager()
        defer { manager.stop() }
        manager.start(shortcuts: shortcuts)
        manager.stop()
        keys.blocked.removeAll()
        manager.retryUnavailable()
        try await Task.sleep(for: .milliseconds(1200))
        #expect(keys.retries.isEmpty)
        #expect(keys.attempts == [0, 1, 49])
        #expect(keys.active.isEmpty)
        #expect(manager.configuredShortcuts == nil)
        #expect(manager.start(shortcuts: shortcuts).succeeded)
    }

    @Test("A rejected edit restores the original set even when it was partially unavailable")
    func rollbackToPartialSet() {
        let keys = Reservations()
        let manager = keys.makeManager()
        defer { manager.stop() }
        manager.start(shortcuts: shortcuts)
        var candidate = shortcuts
        candidate[.screenshotRegion] = GlobalShortcut(keyCode: 8, modifiers: .option)
        candidate[.toggleFlashBar] = GlobalShortcut(keyCode: 9, modifiers: .option)
        keys.blocked.insert(9)
        let result = manager.reconfigure(shortcuts: candidate)
        #expect(!result.succeeded)
        #expect(result.rollbackStartResult?.failedCommands == [.screenshotScrolling, .toggleFlashBar])
        #expect(keys.active == [.screenshotRegion: shortcuts[.screenshotRegion]!])
        #expect(manager.configuredShortcuts == shortcuts)
        keys.blocked.removeAll()
        manager.retryUnavailable()
        #expect(keys.active == shortcuts)
    }

    @Test("Rejected candidates never survive without a previous configuration")
    func noPreviousConfiguration() {
        let keys = Reservations()
        let manager = keys.makeManager()
        defer { manager.stop() }
        let result = manager.reconfigure(shortcuts: shortcuts)
        #expect(!result.succeeded)
        #expect(manager.configuredShortcuts == nil)
        keys.blocked.removeAll()
        manager.retryUnavailable()
        #expect(keys.active.isEmpty)
        #expect(keys.retries.isEmpty)
    }
}
