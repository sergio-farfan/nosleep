// CaffeinateManager.swift
// NoSleep — macOS Menu Bar Caffeinate Utility
//
// Copyright (C) 2026 Sergio Farfan <sergio.farfan@gmail.com>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

import Foundation
import Observation
import os
import SwiftUI

enum SleepDuration: Int, CaseIterable, Identifiable, Sendable {
    case fifteenMin = 900
    case thirtyMin  = 1800
    case oneHour    = 3600
    case twoHours   = 7200
    case fourHours  = 14400
    case eightHours = 28800
    case tenHours   = 36000
    case indefinite = 0

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .fifteenMin: "15 minutes"
        case .thirtyMin:  "30 minutes"
        case .oneHour:    "1 hour"
        case .twoHours:   "2 hours"
        case .fourHours:  "4 hours"
        case .eightHours: "8 hours"
        case .tenHours:   "10 hours"
        case .indefinite: "Indefinite"
        }
    }
}

/// A timed session that expired on its own (not stopped by the user). Kept
/// as an in-app record of the expiry so the menu can show it even when the
/// completion notification was suppressed (Focus, display mirroring, denied
/// permission) or simply not noticed.
struct EndedSession: Equatable, Sendable {
    let duration: SleepDuration
    let endedAt: Date

    /// e.g. "Kept awake for 2 hours — ended 14:32", or, once the day has
    /// passed, "… — ended Sep 10, 2026 at 14:32" so an old cue cannot read as
    /// today's. `now` decides what "today" is: callers pass the moment the text
    /// is looked at (the manager uses the last menu open), not the expiry time.
    func summary(now: Date) -> String {
        let when = Calendar.current.isDate(endedAt, inSameDayAs: now)
            ? endedAt.formatted(date: .omitted, time: .shortened)
            : endedAt.formatted(date: .abbreviated, time: .shortened)
        return "Kept awake for \(duration.label) — ended \(when)"
    }
}

// MARK: - Process seam

/// A running `caffeinate` child. Abstracted so the start/stop/restart/termination
/// state machine can be unit-tested without spawning a real process.
@MainActor
protocol CaffeinateHandle: AnyObject {
    var isRunning: Bool { get }
    var processIdentifier: Int32 { get }
    func terminate()
}

extension Process: CaffeinateHandle {}

/// Launches `caffeinate`. `onTermination(clean)` must be invoked exactly once, on
/// the main actor, when the process exits for any reason. `clean` is true only
/// for a normal exit with status 0 (the `-t` timer fired); it is false when the
/// process was terminated by a signal — by `stop()` or by something external.
@MainActor
protocol CaffeinateLaunching {
    func launch(arguments: [String],
                onTermination: @escaping @MainActor (_ clean: Bool) -> Void) throws -> any CaffeinateHandle
}

/// Production launcher: Foundation `Process` around /usr/bin/caffeinate.
struct ProcessCaffeinateLauncher: CaffeinateLaunching {
    /// Overridable so the terminationReason/terminationStatus → `clean` mapping
    /// can be exercised with fast, deterministic stand-ins in tests.
    var executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")

    func launch(arguments: [String],
                onTermination: @escaping @MainActor (_ clean: Bool) -> Void) throws -> any CaffeinateHandle {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        proc.terminationHandler = { p in
            // Runs on a background thread; read the reason here and hop once.
            let clean = p.terminationReason == .exit && p.terminationStatus == 0
            Task { @MainActor in onTermination(clean) }
        }
        try proc.run()
        return proc
    }
}

// MARK: - Persistence seam

/// The key/value pairs the manager persists. Abstracted so tests can inject
/// an in-memory store: every `UserDefaults` suite, even a throwaway one, is
/// materialised by cfprefsd as ~/Library/Preferences/<suite>.plist, and
/// `removePersistentDomain(forName:)` does not unlink the file.
@MainActor
protocol DurationStore: AnyObject {
    func object(forKey defaultName: String) -> Any?
    func set(_ value: Any?, forKey defaultName: String)
}

extension UserDefaults: DurationStore {}

// MARK: - Manager

@MainActor
@Observable
final class CaffeinateManager {
    nonisolated private static let log = Logger(subsystem: "com.nosleep.app", category: "session")

    // `nonisolated` so the pure helpers and XCTest can reference them.
    nonisolated static let durationKey = "selectedDuration"
    nonisolated static let activateOnLaunchKey = "activateOnLaunch"

    var isActive = false
    /// Whole seconds left in a timed session; recomputed from `deadlineUptime`
    /// on every tick so missed timer fires (menu open, main-thread stall,
    /// system sleep) resynchronise instead of accumulating drift.
    private(set) var remainingSeconds: Int = 0
    /// `remainingSeconds` as the menu shows it: held still while the menu is
    /// open. SwiftUI replaces a changed item in an open `.menu`-style
    /// MenuBarExtra, and replacing one every second left the highlight stranded
    /// on separators when the pointer moved up across them (macOS 26.7.5).
    private(set) var shownRemainingSeconds: Int = 0
    /// The duration of the session that is currently running (nil when inactive).
    /// Distinct from `selectedDuration`: "Extend 1 hour" runs a 1-hour session
    /// without touching the user's saved preference.
    private(set) var activeDuration: SleepDuration?
    /// Set when a timed session expires naturally; cleared by the next
    /// *successful* start(), so a failed launch does not erase an unseen cue.
    private(set) var lastEnded: EndedSession?
    /// True when the user has denied notification permission, so the menu can
    /// say why no session-ended alert will appear.
    private(set) var notificationsDenied = false
    /// When the menu was last opened. The `.menu`-style MenuBarExtra rebuilds
    /// its items only when an observed value changes, never merely because it
    /// opened, so anything the status line derives from the clock (the ended
    /// cue's today/older wording) must read this to be re-evaluated per open.
    private(set) var menuOpenedAt = Date.now

    /// The user's saved preferred duration — what Start and Activate on Launch
    /// use. Persisted on every change; only `changeDuration(_:)` assigns it.
    var selectedDuration: SleepDuration {
        didSet {
            defaults.set(selectedDuration.rawValue, forKey: Self.durationKey)
        }
    }

    /// Opt-in: start a session with the saved duration as soon as the app
    /// launches (covers login-item launches, where nobody clicks anything).
    var activateOnLaunch: Bool {
        didSet {
            defaults.set(activateOnLaunch, forKey: Self.activateOnLaunchKey)
        }
    }

    // MARK: Pure decisions (unit-tested)

    /// Should a process termination fire a "session complete" notification?
    /// True only when the terminated run is still the current one (not a
    /// restart), the user didn't press Stop, the child exited normally (not
    /// killed by a signal, e.g. `killall caffeinate`), and the session was a
    /// timed (non-indefinite) duration.
    nonisolated static func shouldNotifyOnCompletion(
        terminatedToken: Int,
        currentToken: Int,
        stoppedByUser: Bool,
        terminationWasClean: Bool,
        duration: SleepDuration?
    ) -> Bool {
        guard terminatedToken == currentToken else { return false }
        guard !stoppedByUser else { return false }
        guard terminationWasClean else { return false }
        guard let duration, duration != .indefinite else { return false }
        return true
    }

    /// The duration to restore from a stored raw value. `nil` means the key was
    /// never written (fresh install) → 4 hours.
    ///
    /// Do NOT feed this `UserDefaults.integer(forKey:)`: that returns 0 for a
    /// missing key and 0 is `.indefinite`, which silently made Indefinite the
    /// first-run default.
    nonisolated static func restoredDuration(from stored: Int?) -> SleepDuration {
        guard let stored, let saved = SleepDuration(rawValue: stored) else { return .fourHours }
        return saved
    }

    /// Arguments for `/usr/bin/caffeinate`.
    ///
    /// `-w <own pid>` makes caffeinate release its assertions and exit as soon as
    /// NoSleep's process disappears for ANY reason (crash, Force Quit, kill,
    /// AppleScript quit, logout), so the child can never be orphaned. `-t` still
    /// applies; whichever of `-t` / `-w` fires first ends the session.
    nonisolated static func caffeinateArguments(for duration: SleepDuration, ownPID: Int32) -> [String] {
        var args = ["-d", "-i", "-w", "\(ownPID)"]
        if duration != .indefinite {
            args += ["-t", "\(duration.rawValue)"]
        }
        return args
    }

    /// Whole seconds left until `deadline`, clamped at 0 and rounded up so the
    /// display never reads 0 while caffeinate is still running.
    nonisolated static func remainingSeconds(deadline: TimeInterval, now: TimeInterval) -> Int {
        max(0, Int((deadline - now).rounded(.up)))
    }

    /// "7h 59m", "12m 5s", "9s".
    nonisolated static func format(seconds: Int) -> String {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        if h > 0 {
            return "\(h)h \(m)m"
        }
        let s = seconds % 60
        if m > 0 {
            return "\(m)m \(s)s"
        }
        return "\(s)s"
    }

    // MARK: State

    /// Called after every session that actually started.
    @ObservationIgnored var onStart: (() -> Void)?

    @ObservationIgnored private let launcher: any CaffeinateLaunching
    @ObservationIgnored private let defaults: any DurationStore
    let notifications: any NotificationPosting

    @ObservationIgnored private var process: (any CaffeinateHandle)?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var stoppedByUser = false
    @ObservationIgnored private var runToken = 0
    @ObservationIgnored private var didRunLaunchHook = false
    // nonisolated(unsafe) so deinit (nonisolated) may read it to remove the observer.
    @ObservationIgnored nonisolated(unsafe) private var menuObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var menuIsOpen = false
    /// Uptime-clock deadline of the current timed session. Same clock family as
    /// caffeinate's dispatch-time-based `-t`, so both pause during system sleep.
    @ObservationIgnored private var deadlineUptime: TimeInterval = 0
    /// Monotonic clock source; injectable so tests can simulate stalls exactly.
    @ObservationIgnored var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    init(launcher: any CaffeinateLaunching = ProcessCaffeinateLauncher(),
         notifications: any NotificationPosting = NotificationManager(),
         defaults: any DurationStore = UserDefaults.standard) {
        self.launcher = launcher
        self.notifications = notifications
        self.defaults = defaults
        self.selectedDuration = Self.restoredDuration(
            from: defaults.object(forKey: Self.durationKey) as? Int)
        self.activateOnLaunch = defaults.object(forKey: Self.activateOnLaunchKey) as? Bool ?? false
        self.notifications.onExtend = { [weak self] in self?.extendOneHour() }
        self.notifications.onAuthorizationDenied = { [weak self] denied in self?.notificationsDenied = denied }
        self.notifications.requestAuthorization()
        // Each time the menu opens: stamp the open (so clock-derived text is
        // re-evaluated) and re-check notification permission, so a change made
        // in System Settings is reflected without relaunching.
        menuObservers.append(NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.menuIsOpen = true
                self.menuOpenedAt = .now
                self.notifications.refreshAuthorizationStatus()
            }
        })
        menuObservers.append(NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.menuIsOpen = false
                self.shownRemainingSeconds = self.remainingSeconds
            }
        })
    }

    deinit {
        menuObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// Pid of the running session's caffeinate, for ClosedLidManager to tie
    /// itself to; nil when inactive.
    var sessionPID: Int32? { isActive ? process?.processIdentifier : nil }

    // MARK: Presentation

    /// Countdown text for a timed session; empty when inactive or indefinite
    /// (the indefinite wording lives in `statusText`).
    var formattedRemaining: String {
        guard isActive, activeDuration != .indefinite else { return "" }
        return Self.format(seconds: shownRemainingSeconds)
    }

    /// What the Duration menu checks: the running session while one is active
    /// (so an "Extend 1 hour" session shows "1 hour"), otherwise the saved
    /// preference it will start with next.
    var displayedDuration: SleepDuration { activeDuration ?? selectedDuration }

    /// The status line shown at the top of the menu.
    var statusText: String {
        if isActive {
            return activeDuration == .indefinite
                ? "Active — no time limit"
                : "Active — \(formattedRemaining) left"
        }
        if let lastEnded { return lastEnded.summary(now: menuOpenedAt) }
        return "Inactive"
    }

    // MARK: Session control

    /// Start a session with the user's preferred duration.
    func start() {
        start(duration: selectedDuration)
    }

    /// Start (or restart) a session with an explicit duration, leaving the
    /// saved preference alone.
    func start(duration: SleepDuration) {
        stop()

        runToken += 1
        let token = runToken
        stoppedByUser = false

        let args = Self.caffeinateArguments(for: duration,
                                            ownPID: ProcessInfo.processInfo.processIdentifier)

        let handle: any CaffeinateHandle
        do {
            handle = try launcher.launch(arguments: args) { [weak self] clean in
                self?.handleTermination(token: token, clean: clean)
            }
        } catch {
            // stop() above already reset isActive/remainingSeconds, so no partial
            // state survives a failed launch; just leave a trace for diagnosis.
            Self.log.error("failed to launch caffeinate: \(error.localizedDescription, privacy: .public)")
            return
        }

        process = handle
        activeDuration = duration
        isActive = true
        lastEnded = nil   // after a successful launch, so a failed one keeps the cue
        onStart?()

        if duration != .indefinite {
            remainingSeconds = duration.rawValue
            shownRemainingSeconds = remainingSeconds
            deadlineUptime = uptime() + Double(duration.rawValue)
            // .common so the session keeps counting while the NSMenu is open
            // (menu tracking runs the main run loop in NSEventTrackingRunLoopMode,
            // where .default-mode timers never fire).
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else {
            remainingSeconds = 0
        }
    }

    func stop() {
        stoppedByUser = true
        // Any earlier "session ended" notification is now moot; drop it so its
        // "Extend 1 hour" action can't later replace a newer session. Covers
        // restart (start() calls stop() first), user Stop, and cleanup() on Quit.
        notifications.clearDelivered()
        timer?.invalidate()
        timer = nil
        deadlineUptime = 0
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        isActive = false
        activeDuration = nil
        remainingSeconds = 0
    }

    func toggle() {
        if isActive { stop() } else { start() }
    }

    func changeDuration(_ duration: SleepDuration) {
        selectedDuration = duration
        start()
    }

    /// The notification's "Extend 1 hour" action: a fresh one-hour session that
    /// does not overwrite the user's preferred duration.
    func extendOneHour() {
        // Honour the action only for the session it announced: if a newer
        // session is already running, a stale notification must not replace it.
        guard !isActive else { return }
        start(duration: .oneHour)
    }

    /// One-shot launch hook, invoked when the menu-bar item first appears.
    /// Honours the opt-in "Activate on Launch" preference.
    func startOnLaunchIfNeeded() {
        guard !didRunLaunchHook else { return }
        didRunLaunchHook = true
        guard activateOnLaunch, !isActive else { return }
        start()
    }

    func cleanup() {
        stop()
    }

    // MARK: Internals

    func tick() {
        guard isActive, timer != nil else { return }
        remainingSeconds = Self.remainingSeconds(deadline: deadlineUptime, now: uptime())
        if !menuIsOpen { shownRemainingSeconds = remainingSeconds }
        if remainingSeconds <= 0 {
            timer?.invalidate()
            timer = nil
        }
    }

    private func handleTermination(token: Int, clean: Bool) {
        // Ignore stale terminations from a session that was already replaced.
        guard token == runToken else { return }

        let completed = activeDuration
        let notifiable = Self.shouldNotifyOnCompletion(
            terminatedToken: token,
            currentToken: runToken,
            stoppedByUser: stoppedByUser,
            terminationWasClean: clean,
            duration: completed
        )

        timer?.invalidate()
        timer = nil
        deadlineUptime = 0
        process = nil
        isActive = false
        activeDuration = nil
        remainingSeconds = 0
        stoppedByUser = false

        if notifiable, let completed {
            lastEnded = EndedSession(duration: completed, endedAt: .now)
            notifications.postCompletion(duration: completed)
        }
    }
}
