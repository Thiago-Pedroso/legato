import Foundation

/// Turns raw presses of the trigger key into dictation actions.
///
/// Hold the key: record while it is down. Tap it twice: keep recording hands-free
/// until the next tap. A single short tap is treated as an accident and discarded.
public struct HotkeyStateMachine: Equatable {
    public enum State: Equatable {
        case idle
        case holding(since: TimeInterval)
        /// A short tap just ended; recording continues while we wait for the second tap.
        case tapPending(deadline: TimeInterval)
        case locked
        /// The tap that ends hands-free is down. The dictation ends when the key lifts,
        /// so the text is never pasted while the trigger is still held.
        case ending
    }

    public enum Action: Equatable {
        case start, finish, cancel, lock
    }

    public private(set) var state: State = .idle
    /// A press shorter than this is a tap, not a hold.
    public var tapThreshold: TimeInterval = 0.35
    /// How long after a tap the second tap may arrive.
    public var doubleTapWindow: TimeInterval = 0.45
    /// Another key pressed this soon after the trigger means the trigger was used as a modifier.
    public var modifierUseWindow: TimeInterval = 1.0

    public init() {}

    public var isRecording: Bool { state != .idle }

    public mutating func triggerDown(at time: TimeInterval) -> Action? {
        switch state {
        case .idle:
            state = .holding(since: time)
            return .start
        case .tapPending:
            state = .locked
            return .lock
        case .locked:
            state = .ending
            return nil
        case .holding, .ending:
            return nil
        }
    }

    public mutating func triggerUp(at time: TimeInterval) -> Action? {
        if state == .ending {
            state = .idle
            return .finish
        }
        guard case .holding(let since) = state else { return nil }
        if time - since >= tapThreshold {
            state = .idle
            return .finish
        }
        state = .tapPending(deadline: time + doubleTapWindow)
        return nil
    }

    /// Call periodically (or at `pendingDeadline`) so an unanswered tap gets discarded.
    public mutating func tick(at time: TimeInterval) -> Action? {
        guard case .tapPending(let deadline) = state, time >= deadline else { return nil }
        state = .idle
        return .cancel
    }

    public var pendingDeadline: TimeInterval? {
        if case .tapPending(let deadline) = state { return deadline }
        return nil
    }

    public mutating func otherKeyDown(at time: TimeInterval) -> Action? {
        guard case .holding(let since) = state, time - since < modifierUseWindow else { return nil }
        state = .idle
        return .cancel
    }

    public mutating func escape() -> Action? {
        guard state != .idle else { return nil }
        state = .idle
        return .cancel
    }

    /// The recording ended for an outside reason (error, microphone lost).
    public mutating func reset() {
        state = .idle
    }
}

/// The modifier keys, without telling left from right.
public struct ModifierKeys: OptionSet, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let command = ModifierKeys(rawValue: 1 << 0)
    public static let option = ModifierKeys(rawValue: 1 << 1)
    public static let control = ModifierKeys(rawValue: 1 << 2)
    public static let shift = ModifierKeys(rawValue: 1 << 3)
    public static let fn = ModifierKeys(rawValue: 1 << 4)
    public static let all: ModifierKeys = [.command, .option, .control, .shift, .fn]

    /// The names kept in the settings file, in the order macOS shows modifiers.
    public static let names = ["fn", "control", "option", "shift", "command"]
    private static let byName: [String: ModifierKeys] = [
        "fn": .fn, "control": .control, "option": .option, "shift": .shift, "command": .command,
    ]

    /// Unknown names are skipped, so a hand-edited file cannot break the trigger.
    public init(names: [String]) {
        self = names.reduce(into: []) { keys, name in keys.formUnion(Self.byName[name] ?? []) }
    }

    public var names: [String] {
        Self.names.filter { contains(Self.byName[$0]!) }
    }

    public var count: Int { names.count }

    public static func title(of name: String) -> String {
        name == "fn" ? "fn" : name.prefix(1).uppercased() + name.dropFirst()
    }

    /// Such as "Control + Option".
    public var title: String {
        names.map(Self.title(of:)).joined(separator: " + ")
    }

    public enum Warning: Hashable {
        /// Control + Option is what VoiceOver listens for.
        case voiceOver
        /// Most app shortcuts start with Command, so a combination with it starts a dictation
        /// for a moment before each of them.
        case commandShortcuts
    }

    /// Reasons this combination may get in the way, as a trigger.
    public var warnings: [Warning] {
        var found: [Warning] = []
        if isSuperset(of: [.control, .option]) { found.append(.voiceOver) }
        if contains(.command) { found.append(.commandShortcuts) }
        return found
    }
}

/// Turns modifier changes into presses of a combination trigger, such as Control + Option.
///
/// The combination goes down when its keys are pressed and nothing else is held, so
/// Control + Shift + Option never starts a dictation, not even once Shift is let go, and it
/// comes up when any of its keys is released. A modifier added
/// while it is held means a shortcut is on its way, and is reported as such.
public struct ChordTracker: Equatable {
    public enum Event: Equatable {
        case down, up, extraModifier
    }

    public let keys: ModifierKeys
    public private(set) var isDown = false
    private var held: ModifierKeys = []

    public init(keys: ModifierKeys) {
        self.keys = keys
    }

    public mutating func update(_ modifiers: ModifierKeys) -> Event? {
        let now = modifiers.intersection(.all)
        let before = held
        held = now
        if !isDown {
            guard now == keys, before.isStrictSubset(of: keys) else { return nil }
            isDown = true
            return .down
        }
        if !now.isSuperset(of: keys) {
            isDown = false
            return .up
        }
        return now.subtracting(before).isEmpty ? nil : .extraModifier
    }
}
