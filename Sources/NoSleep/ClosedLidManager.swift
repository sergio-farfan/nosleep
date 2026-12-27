// ClosedLidManager.swift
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
import IOKit
import Observation
import os

// MARK: - Root guard

/// The shell script that runs as root, once per opt-in, to keep the Mac awake
/// with the lid closed.
///
/// `pmset disablesleep` is the only switch that covers the lid. It is
/// undocumented in pmset(1), needs root, and is persistent (it is saved in
/// com.apple.PowerManagement.plist), so whoever sets it must be certain to
/// clear it. The app cannot promise that (it can crash, and it is not root), so
/// the root process that sets it stays behind to clear it.
///
/// The script is passed inline, never written to disk: a user-writable file
/// executed as root could be swapped between the write and the prompt. The only
/// interpolated run-time value is an integer pid.
enum ClosedLidGuard {
    static let batteryFloor = 20

    enum ExitCode {
        static let sessionGone = 3
        static let alreadyDisabled = 4
        static let batteryLow = 5
        static let notApplied = 6
    }

    struct Tools {
        var pmset = "/usr/bin/pmset"
        var ps = "/bin/ps"
        var ioreg = "/usr/sbin/ioreg"
        var pollSeconds = "2"
    }

    /// Exits 0 once lid sleep is confirmed off, leaving a background watcher
    /// that restores it when `sentinelPID` stops being a caffeinate process
    /// (checked by name, so a recycled pid does not count), or when the battery
    /// reaches the floor.
    ///
    /// The kernel does not look at the lid again when `disablesleep` is cleared,
    /// so a closed Mac must be told to sleep: always on battery, whatever the
    /// kernel says about the lid, because that may be the low-battery cutoff. On
    /// AC, `display_attached` spares one in use with an external display, the
    /// exception xnu itself makes (shouldSleepOnClamshellClosed in
    /// IOPMrootDomain.cpp). It is checked directly because the kernel's own answer was wrong: DesktopMode read No
    /// and AppleClamshellCausesSleep Yes with two displays in use (macOS 26.7.5,
    /// 2026-12-26). Displays are found on Apple Silicon only; elsewhere a closed
    /// Mac is put to sleep.
    static func script(sentinelPID: Int32, tools: Tools = Tools()) -> String {
        """
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin
        disabled() { \(tools.pmset) -g | awk '$1 == "SleepDisabled" { print $2 }'; }
        alive() { case "$(\(tools.ps) -p \(sentinelPID) -o comm=)" in *caffeinate) return 0 ;; esac; return 1; }
        low() {
          batt=$(\(tools.pmset) -g batt)
          case "$batt" in *"'Battery Power'"*) ;; *) return 1 ;; esac
          pct=$(printf '%s\\n' "$batt" | grep -Eo '[0-9]+%' | head -n 1 | tr -d '%')
          [ -n "$pct" ] && [ "$pct" -le \(batteryFloor) ]
        }
        restore() {
          for attempt in 1 2 3 4 5; do
            \(tools.pmset) -a disablesleep 0 && return 0
            sleep 1
          done
        }
        sleep_if_closed() {
          sleep \(tools.pollSeconds)
          lid=$(\(tools.ioreg) -r -c IOPMrootDomain -d 1)
          case "$lid" in *'"AppleClamshellState" = Yes'*) ;; *) return 0 ;; esac
          case "$(\(tools.pmset) -g batt)" in
            *"'AC Power'"*)
              case "$lid" in *'"AppleClamshellCausesSleep" = Yes'*) ;; *) return 0 ;; esac
              display_attached && return 0 ;;
          esac
          \(tools.pmset) sleepnow
        }
        display_attached() {
          \(tools.ioreg) -r -c IOMobileFramebufferShim -d 1 -w0 | awk '
            /^\\+-o/ { external = 0; attached = 0 }
            /"external" = Yes/ { external = 1 }
            /"DisplayAttributes" = / { attached = 1 }
            external && attached { found = 1 }
            END { exit !found }'
        }
        watch() {
          trap '' HUP
          trap 'restore; exit 0' TERM INT
          \(tools.pmset) -a disablesleep 1
          n=0
          while alive; do
            sleep \(tools.pollSeconds)
            n=$((n + 1))
            [ $((n % 5)) -eq 0 ] || continue
            [ "$(disabled)" = 0 ] && exit 0
            low && break
          done
          restore
          sleep_if_closed
        }
        [ "$(disabled)" = 1 ] && exit \(ExitCode.alreadyDisabled)
        alive || exit \(ExitCode.sessionGone)
        low && exit \(ExitCode.batteryLow)
        watch </dev/null >/dev/null 2>&1 &
        watcher=$!
        for attempt in 1 2 3 4 5 6 7 8 9 10; do
          [ "$(disabled)" = 1 ] && exit 0
          sleep 0.5
        done
        kill "$watcher" 2>/dev/null
        exit \(ExitCode.notApplied)
        """
    }

    /// Clears a setting left behind by a power loss, kernel panic or SIGKILL of
    /// the watcher: the cases no process can clean up after itself.
    static let restoreScript = "/usr/bin/pmset -a disablesleep 0"

    static func appleScript(running shell: String, prompt: String) -> String {
        "do shell script \(quoted(shell)) with prompt \(quoted(prompt)) with administrator privileges"
    }

    private static func quoted(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

// MARK: - System seam

enum PrivilegedOutcome: Equatable, Sendable {
    case succeeded
    case cancelled
    /// `code` is the shell script's exit status when AppleScript reported one.
    case failed(code: Int?)

    /// osascript exits 1 for every error and puts the real number, in
    /// parentheses, at the end of its message; -128 is "User canceled".
    static func parse(status: Int32, stderr: String) -> PrivilegedOutcome {
        guard status != 0 else { return .succeeded }
        let text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasSuffix(")"), let open = text.lastIndex(of: "("),
              let code = Int(text[text.index(after: open)...].dropLast())
        else { return .failed(code: nil) }
        return code == -128 ? .cancelled : .failed(code: code)
    }
}

@MainActor
protocol ClosedLidSystem: AnyObject {
    /// The kernel's live value, or nil if it cannot be read.
    func sleepDisabled() -> Bool?
    func isOverheating() -> Bool
    /// Asks for an administrator password and runs `shell` as root.
    /// `completion` is called exactly once unless this throws.
    func runPrivileged(_ shell: String, prompt: String,
                       completion: @escaping @MainActor (PrivilegedOutcome) -> Void) throws -> any CaffeinateHandle
}

@MainActor
final class MacClosedLidSystem: ClosedLidSystem {
    func sleepDisabled() -> Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
    }

    func isOverheating() -> Bool {
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical: true
        default: false
        }
    }

    func runPrivileged(_ shell: String, prompt: String,
                       completion: @escaping @MainActor (PrivilegedOutcome) -> Void) throws -> any CaffeinateHandle {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", ClosedLidGuard.appleScript(running: shell, prompt: prompt)]
        let stderr = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderr
        proc.terminationHandler = { p in
            // Read only on failure: on success the root watcher lives on, and
            // waiting for end-of-file must never depend on it.
            let status = p.terminationStatus
            let text = status == 0 ? "" : String(
                decoding: stderr.fileHandleForReading.availableData, as: UTF8.self)
            let outcome = PrivilegedOutcome.parse(status: status, stderr: text)
            Task { @MainActor in completion(outcome) }
        }
        try proc.run()
        return proc
    }
}

// MARK: - Manager

/// Opt-in "Keep Awake with Lid Closed". Belongs to one running session and is
/// never remembered: the user must turn it on, and authenticate, every time.
@MainActor
@Observable
final class ClosedLidManager {
    nonisolated private static let log = Logger(subsystem: "com.nosleep.app", category: "closed-lid")

    /// Set while lid sleep may be off because of us, so that a launch after a
    /// power loss can tell our leftover from another app's setting.
    nonisolated static let pendingKey = "closedLidRestorePending"
    /// How long the root watcher gets to restore the setting before the user is
    /// asked to do it.
    nonisolated static let restoreGrace: TimeInterval = 15

    enum State: Equatable {
        case off
        case requesting
        case on
        case stopping
        /// Lid sleep is still off and nothing is left running to restore it.
        case stuck
    }

    private(set) var state: State = .off
    /// Why the mode is off when the user did not turn it off.
    private(set) var notice: String?

    /// Called once when a leftover setting needs the user's password to clear.
    @ObservationIgnored var onStuck: (() -> Void)?

    @ObservationIgnored private let launcher: any CaffeinateLaunching
    @ObservationIgnored private let system: any ClosedLidSystem
    @ObservationIgnored private let defaults: any DurationStore
    @ObservationIgnored private let uptime: () -> TimeInterval
    @ObservationIgnored private var sentinel: (any CaffeinateHandle)?
    @ObservationIgnored private var prompt: (any CaffeinateHandle)?
    @ObservationIgnored private var runToken = 0
    @ObservationIgnored private var restoreDeadline: TimeInterval = 0
    @ObservationIgnored private var reportedStuck = false
    @ObservationIgnored private var onSettled: (() -> Void)?
    @ObservationIgnored private var timer: Timer?

    init(launcher: any CaffeinateLaunching = ProcessCaffeinateLauncher(),
         system: any ClosedLidSystem = MacClosedLidSystem(),
         defaults: any DurationStore = UserDefaults.standard,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.launcher = launcher
        self.system = system
        self.defaults = defaults
        self.uptime = uptime
        // After a crash the watcher may still be restoring, hence the grace
        // period rather than an immediate alarm.
        if defaults.object(forKey: Self.pendingKey) as? Bool == true { beginStopping() }
    }

    /// Turn the mode on for the session whose caffeinate is `sessionPID`. Call
    /// only after the user has accepted the warning.
    /// `sessionPID` is nil when the session ended while the warning was open.
    func turnOn(sessionPID: Int32?) {
        guard state == .off else { return }
        notice = nil
        guard let sessionPID else {
            notice = Self.message(for: ClosedLidGuard.ExitCode.sessionGone)
            return
        }
        // An unreadable value counts as a refusal: without it there is no way to
        // confirm later that normal sleep came back.
        let current = system.sleepDisabled()
        guard current == false else {
            notice = Self.message(for: current == nil ? nil : ClosedLidGuard.ExitCode.alreadyDisabled)
            return
        }
        guard !system.isOverheating() else {
            notice = "Lid mode not started: your Mac is too hot"
            return
        }

        runToken += 1
        let token = runToken
        do {
            // The sentinel is what the root watcher watches. `-w` chains it to
            // the session's caffeinate, itself chained to the app, so the timer,
            // Stop, Quit, a crash and Force Quit all end it with no app code
            // involved.
            let child = try launcher.launch(arguments: ["-i", "-w", "\(sessionPID)"]) { [weak self] _ in
                self?.sentinelEnded(token: token)
            }
            sentinel = child
            defaults.set(true, forKey: Self.pendingKey)
            state = .requesting
            prompt = try system.runPrivileged(
                ClosedLidGuard.script(sentinelPID: child.processIdentifier),
                prompt: "NoSleep needs administrator permission to keep your Mac awake with the lid closed."
            ) { [weak self] outcome in
                self?.promptFinished(outcome, token: token)
            }
        } catch {
            Self.log.error("could not start closed-lid mode: \(error.localizedDescription, privacy: .public)")
            notice = Self.message(for: nil)
            beginStopping()
        }
    }

    func turnOff() {
        guard state == .on || state == .requesting else { return }
        beginStopping()
    }

    /// A new session makes the reason the last one lost lid mode stale.
    func clearNotice() { notice = nil }

    /// Turn off and call `done` once the kernel confirms normal sleep, or once
    /// the grace period is over. Quitting sooner would leave `pendingKey` set,
    /// and the next launch could take another app's setting for our leftover.
    func shutDown(then done: @escaping () -> Void) {
        turnOff()
        guard state == .stopping else { return done() }
        onSettled = done
    }

    /// Clear a leftover setting; asks for the administrator password.
    func restore() {
        guard state == .stuck, prompt == nil else { return }
        runToken += 1
        let token = runToken
        do {
            prompt = try system.runPrivileged(
                ClosedLidGuard.restoreScript,
                prompt: "NoSleep needs administrator permission to restore normal sleep when the lid is closed."
            ) { [weak self] _ in
                guard let self, token == runToken else { return }
                prompt = nil
                poll()
            }
        } catch {
            Self.log.error("could not restore lid sleep: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Reconcile with the kernel's value. Driven by a timer whenever not off.
    func poll() {
        switch state {
        case .off, .requesting:
            break
        case .on:
            if system.sleepDisabled() == false {
                notice = "Lid mode ended: low battery, or changed by another app"
                beginStopping()
            } else if system.isOverheating() {
                notice = "Lid mode ended: your Mac got too hot"
                beginStopping()
            }
        case .stopping, .stuck:
            if system.sleepDisabled() == false {
                finish()
            } else if state == .stopping, uptime() >= restoreDeadline {
                state = .stuck
                if let onSettled {
                    // Quitting: the flag stays set, so the next launch asks.
                    self.onSettled = nil
                    onSettled()
                } else if !reportedStuck {
                    reportedStuck = true
                    onStuck?()
                }
            }
        }
    }

    // MARK: Internals

    private func promptFinished(_ outcome: PrivilegedOutcome, token: Int) {
        guard token == runToken, state == .requesting else { return }
        prompt = nil
        switch outcome {
        case .succeeded:
            state = .on
            startTimer()
        case .cancelled:
            finish()
        case .failed(let code):
            Self.log.error("closed-lid guard failed, code \(code ?? -1, privacy: .public)")
            notice = Self.message(for: code)
            // Nothing was written: the script refused first, or (AppleScript's
            // negative codes, such as a failed authorisation) never ran. Whatever
            // the kernel reports now is someone else's setting.
            let refusals = [ClosedLidGuard.ExitCode.sessionGone,
                            ClosedLidGuard.ExitCode.alreadyDisabled,
                            ClosedLidGuard.ExitCode.batteryLow]
            if let code, code < 0 || refusals.contains(code) {
                finish()
            } else {
                beginStopping()
            }
        }
    }

    private func sentinelEnded(token: Int) {
        guard token == runToken, state == .on || state == .requesting else { return }
        beginStopping()
    }

    /// Ending the sentinel is the "off" signal: the app is not root, so it
    /// cannot clear the setting or signal the watcher itself.
    private func beginStopping() {
        endSentinel()
        restoreDeadline = uptime() + Self.restoreGrace
        state = .stopping
        startTimer()
        poll()
    }

    private func endSentinel() {
        runToken += 1
        if let prompt, prompt.isRunning { prompt.terminate() }
        prompt = nil
        if let sentinel, sentinel.isRunning { sentinel.terminate() }
        sentinel = nil
    }

    private func finish() {
        endSentinel()
        defaults.set(false, forKey: Self.pendingKey)
        state = .off
        reportedStuck = false
        timer?.invalidate()
        timer = nil
        let settled = onSettled
        onSettled = nil
        settled?()
    }

    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    nonisolated private static func message(for code: Int?) -> String? {
        switch code {
        case ClosedLidGuard.ExitCode.sessionGone:
            "Lid mode not started: the session ended"
        case ClosedLidGuard.ExitCode.alreadyDisabled:
            "Lid sleep is already off (another app or pmset)"
        case ClosedLidGuard.ExitCode.batteryLow:
            "Lid mode not started: battery is at \(ClosedLidGuard.batteryFloor)% or less"
        default:
            "Lid mode could not be turned on"
        }
    }
}
