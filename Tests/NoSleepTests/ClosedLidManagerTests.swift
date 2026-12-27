// ClosedLidManagerTests.swift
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

import XCTest
@testable import NoSleep

@MainActor
private final class FakeClosedLidSystem: ClosedLidSystem {
    struct Request {
        let shell: String
        let handle: FakeHandle
        let completion: @MainActor (PrivilegedOutcome) -> Void
    }
    var disabled: Bool? = false
    var overheating = false
    private(set) var requests: [Request] = []

    func sleepDisabled() -> Bool? { disabled }
    func isOverheating() -> Bool { overheating }
    func runPrivileged(_ shell: String, prompt: String,
                       completion: @escaping @MainActor (PrivilegedOutcome) -> Void) throws -> any CaffeinateHandle {
        let handle = FakeHandle()
        requests.append(Request(shell: shell, handle: handle, completion: completion))
        return handle
    }
}

@MainActor
final class ClosedLidManagerTests: XCTestCase {
    private var system: FakeClosedLidSystem!
    private var launcher: FakeLauncher!
    private var store: InMemoryStore!
    private var now: TimeInterval = 1000

    override func setUp() async throws {
        try await super.setUp()
        system = FakeClosedLidSystem()
        launcher = FakeLauncher()
        store = InMemoryStore()
        now = 1000
    }

    private func makeManager() -> ClosedLidManager {
        ClosedLidManager(launcher: launcher, system: system, defaults: store, uptime: { [unowned self] in now })
    }

    private func makeRunning() throws -> ClosedLidManager {
        let m = makeManager()
        m.turnOn(sessionPID: 77)
        system.disabled = true
        try XCTUnwrap(system.requests.last).completion(.succeeded)
        XCTAssertEqual(m.state, .on)
        return m
    }

    private var pending: Bool? { store.values["closedLidRestorePending"] as? Bool }

    func testOffByDefaultAndNeverRestoredAsOn() throws {
        XCTAssertEqual(makeManager().state, .off)
        XCTAssertTrue(launcher.launches.isEmpty)

        _ = try makeRunning()
        system.disabled = false
        XCTAssertEqual(makeManager().state, .off)
        XCTAssertEqual(system.requests.count, 1, "a relaunch must not ask for a password")
    }

    func testTurnOnTiesSentinelToSessionAndWaitsForPassword() throws {
        let m = makeManager()
        m.turnOn(sessionPID: 77)
        XCTAssertEqual(launcher.last?.arguments, ["-i", "-w", "77"])
        XCTAssertEqual(m.state, .requesting)
        XCTAssertEqual(pending, true, "must be recorded before root can change anything")
        system.disabled = true
        system.requests[0].completion(.succeeded)
        XCTAssertEqual(m.state, .on)
    }

    func testRefusesWithoutPromptWhenUnsafeOrNotOurs() {
        let cases: [(disabled: Bool?, hot: Bool)] = [(true, false), (nil, false), (false, true)]
        for c in cases {
            system.disabled = c.disabled
            system.overheating = c.hot
            let m = makeManager()
            m.turnOn(sessionPID: 77)
            XCTAssertEqual(m.state, .off, "\(c)")
            XCTAssertNotNil(m.notice, "\(c)")
        }
        XCTAssertTrue(system.requests.isEmpty)
        XCTAssertTrue(launcher.launches.isEmpty)
    }

    func testCancelledPasswordEndsSentinelQuietly() {
        let m = makeManager()
        m.turnOn(sessionPID: 77)
        system.requests[0].completion(.cancelled)
        XCTAssertEqual(m.state, .off)
        XCTAssertNil(m.notice)
        XCTAssertEqual(launcher.last?.handle.terminateCount, 1)
        XCTAssertEqual(pending, false)
    }

    func testNothingWrittenMeansAnotherAppsSettingIsLeftAlone() {
        for outcome in [PrivilegedOutcome.cancelled, .failed(code: -60007)] {
            system.disabled = false
            let m = makeManager()
            m.turnOn(sessionPID: 77)
            system.disabled = true      // another app, while the prompt was open
            system.requests.last?.completion(outcome)
            XCTAssertEqual(m.state, .off, "\(outcome)")
            XCTAssertEqual(pending, false, "\(outcome)")
            XCTAssertEqual(launcher.last?.handle.terminateCount, 1, "\(outcome)")
        }
    }

    func testQuitWaitsForNormalSleepAndLeavesNoMarker() throws {
        let m = try makeRunning()
        var done = 0
        m.shutDown { done += 1 }
        XCTAssertEqual(done, 0)
        XCTAssertEqual(launcher.last?.handle.terminateCount, 1)
        system.disabled = false
        m.poll()
        XCTAssertEqual(done, 1)
        XCTAssertEqual(pending, false)
    }

    func testQuitGivesUpAfterGraceAndLeavesTheAlertToTheNextLaunch() throws {
        let m = try makeRunning()
        var done = 0, asked = 0
        m.onStuck = { asked += 1 }
        m.shutDown { done += 1 }
        now += 15
        m.poll()
        XCTAssertEqual(done, 1)
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(pending, true)
    }

    func testQuitIsImmediateWhenOff() {
        var done = 0
        makeManager().shutDown { done += 1 }
        XCTAssertEqual(done, 1)
    }

    func testStaleRestorePromptCannotDropANewerPrompt() throws {
        store.values["closedLidRestorePending"] = true
        system.disabled = true
        let m = makeManager()
        now += 15
        m.poll()
        m.restore()
        let old = try XCTUnwrap(system.requests.last)
        system.disabled = false         // cleared by hand, dialog still open
        m.poll()
        XCTAssertEqual(old.handle.terminateCount, 1)

        m.turnOn(sessionPID: 77)
        old.completion(.cancelled)
        m.turnOff()
        XCTAssertEqual(system.requests.last?.handle.terminateCount, 1)
    }

    func testSessionEndedDuringWarningIsExplained() {
        let m = makeManager()
        m.turnOn(sessionPID: nil)
        XCTAssertEqual(m.notice, "Lid mode not started: the session ended")
        XCTAssertTrue(system.requests.isEmpty)
        m.clearNotice()
        XCTAssertNil(m.notice)
    }

    func testScriptRefusalLeavesAnotherAppsSettingAlone() {
        let m = makeManager()
        m.turnOn(sessionPID: 77)
        system.disabled = true          // another app, while the prompt was open
        system.requests[0].completion(.failed(code: 4))
        XCTAssertEqual(m.state, .off)
        XCTAssertEqual(pending, false)
        XCTAssertNotNil(m.notice)
        XCTAssertEqual(launcher.last?.handle.terminateCount, 1)
    }

    func testTurnOffIsReportedOnlyOnceKernelConfirms() throws {
        let m = try makeRunning()
        m.turnOff()
        XCTAssertEqual(launcher.last?.handle.terminateCount, 1)
        XCTAssertEqual(m.state, .stopping)
        XCTAssertEqual(pending, true)
        system.disabled = false
        m.poll()
        XCTAssertEqual(m.state, .off)
        XCTAssertEqual(pending, false)
    }

    func testSessionEndingWhileOnTurnsOff() throws {
        let m = try makeRunning()
        launcher.last?.onTermination(true)
        XCTAssertEqual(m.state, .stopping)
    }

    func testSessionEndingDuringPasswordPromptDismissesItAndIgnoresLateSuccess() {
        let m = makeManager()
        m.turnOn(sessionPID: 77)
        launcher.last?.onTermination(true)
        XCTAssertEqual(system.requests[0].handle.terminateCount, 1)
        system.requests[0].completion(.succeeded)
        XCTAssertEqual(m.state, .off)
    }

    func testOverheatingTurnsOff() throws {
        let m = try makeRunning()
        m.poll()
        XCTAssertEqual(m.state, .on)
        system.overheating = true
        m.poll()
        XCTAssertEqual(m.state, .stopping)
        XCTAssertEqual(launcher.last?.handle.terminateCount, 1)
        XCTAssertNotNil(m.notice)
    }

    func testGuardEndingOnItsOwnTurnsOffWithNotice() throws {
        let m = try makeRunning()
        system.disabled = false
        m.poll()
        XCTAssertEqual(m.state, .off)
        XCTAssertNotNil(m.notice)
    }

    func testLeftoverAfterPowerLossAsksOnceThenRestores() throws {
        store.values["closedLidRestorePending"] = true
        system.disabled = true
        let m = makeManager()
        var asked = 0
        m.onStuck = { asked += 1 }
        m.poll()
        XCTAssertEqual(m.state, .stopping, "a crashed app's watcher may still be restoring")

        now += 15
        m.poll()
        m.poll()
        XCTAssertEqual(m.state, .stuck)
        XCTAssertEqual(asked, 1)

        m.restore()
        XCTAssertEqual(system.requests.last?.shell, "/usr/bin/pmset -a disablesleep 0")
        system.disabled = false
        system.requests.last?.completion(.succeeded)
        XCTAssertEqual(m.state, .off)
        XCTAssertEqual(pending, false)
    }

    func testAnotherAppsSettingIsNotTreatedAsLeftover() {
        system.disabled = true
        XCTAssertEqual(makeManager().state, .off)
    }
}

final class PrivilegedOutcomeTests: XCTestCase {
    func testParse() {
        // Message shapes from osascript on macOS 26.
        let cases: [(Int32, String, PrivilegedOutcome)] = [
            (0, "", .succeeded),
            (1, "0:75: execution error: User canceled. (-128)\n", .cancelled),
            (1, "0:20: execution error: The command exited with a non-zero status. (5)\n", .failed(code: 5)),
            (15, "", .failed(code: nil)),
        ]
        for (status, text, expected) in cases {
            XCTAssertEqual(PrivilegedOutcome.parse(status: status, stderr: text), expected, text)
        }
    }
}

/// Runs the real guard script under /bin/sh, unprivileged, with stub tools.
final class ClosedLidGuardScriptTests: XCTestCase {
    private var dir: URL!

    // Trimmed from `ioreg -r -c IOMobileFramebufferShim -d 1 -w0`, macOS 26.7.5,
    // Apple Silicon: a port with nothing attached is still "external".
    private static let emptyPort = """
        +-o IOMobileFramebufferShim  <class IOMobileFramebufferShim, id 0x100000660, registered>
            {
              "external" = Yes
              "NormalModeActive" = Yes
            }

        """
    /// Modelled, not captured: a built-in panel that also reports attributes.
    private static let internalPanel = """
        +-o IOMobileFramebufferShim  <class IOMobileFramebufferShim, id 0x1000006fc, registered>
            {
              "DisplayAttributes" = {"SupportsSuspend"=No}
            }

        """
    private static let attachedDisplay = """
        +-o IOMobileFramebufferShim  <class IOMobileFramebufferShim, id 0x1000006f6, registered>
            {
              "DisplayAttributes" = {"SupportsSuspend"=No,"ProductAttributes"={"ProductName"="DELL U3415W"}}
              "external" = Yes
            }

        """

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("nosleep-guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try put("disabled", "0")
        try put("alive", "/usr/bin/caffeinate")
        try put("batt", "Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t9%; charging;")
        try put("lid", "No")
        try put("causes", "Yes")
        try stub("fake-pmset", """
            echo "$*" >> "$D/calls"
            case "$*" in
              "-g") printf ' SleepDisabled\\t\\t%s\\n' "$(cat "$D/disabled")" ;;
              "-g batt") cat "$D/batt" ;;
              "-a disablesleep 0") [ -e "$D/failonce" ] && rm "$D/failonce" && exit 1; printf 0 > "$D/disabled" ;;
              "-a disablesleep 1") echo "$PPID" > "$D/watcher"; [ -e "$D/broken" ] || printf %s "$3" > "$D/disabled" ;;
            esac
            """)
        try stub("fake-ps", "cat \"$D/alive\"")
        try put("displays", Self.emptyPort)
        try stub("fake-ioreg", """
            case "$*" in *IOMobileFramebufferShim*) cat "$D/displays"; exit ;; esac
            echo "\\"AppleClamshellCausesSleep\\" = $(cat "$D/causes")"
            echo "\\"AppleClamshellState\\" = $(cat "$D/lid")"
            """)
    }

    override func tearDownWithError() throws {
        try put("alive", "")           // ends any watcher a failed test left
        Thread.sleep(forTimeInterval: 0.3)
        try FileManager.default.removeItem(at: dir)
    }

    private func put(_ name: String, _ text: String) throws {
        try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func stub(_ name: String, _ body: String) throws {
        try put(name, "#!/bin/sh\nD='\(dir.path)'\n\(body)\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: dir.appendingPathComponent(name).path)
    }

    private func read(_ name: String) -> String {
        (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }

    private func writes() -> [String] {
        read("calls").split(separator: "\n").map(String.init).filter { !$0.hasPrefix("-g") }
    }

    private func batteryReads() -> Int {
        read("calls").split(separator: "\n").filter { $0 == "-g batt" }.count
    }

    private func runGuard() throws -> Int32 {
        let tools = ClosedLidGuard.Tools(pmset: dir.appendingPathComponent("fake-pmset").path,
                                         ps: dir.appendingPathComponent("fake-ps").path,
                                         ioreg: dir.appendingPathComponent("fake-ioreg").path,
                                         pollSeconds: "0.05")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", ClosedLidGuard.script(sentinelPID: 4242, tools: tools)]
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    private func waitFor(_ expected: [String], line: UInt = #line) {
        let end = Date.now.addingTimeInterval(60)
        while writes() != expected, Date.now < end { Thread.sleep(forTimeInterval: 0.05) }
        Thread.sleep(forTimeInterval: 0.3)   // catch anything extra
        XCTAssertEqual(writes(), expected, line: line)
    }

    /// For a guard that is expected to finish: checks its writes only once the
    /// process is gone, so a late `sleepnow` cannot slip past the assertion.
    private func waitForEnd(_ expected: [String], line: UInt = #line) throws {
        let watcher = try XCTUnwrap(Int32(read("watcher").trimmingCharacters(in: .whitespacesAndNewlines)), line: line)
        let end = Date.now.addingTimeInterval(60)
        while kill(watcher, 0) == 0, Date.now < end { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertNotEqual(kill(watcher, 0), 0, "guard still running", line: line)
        XCTAssertEqual(writes(), expected, line: line)
    }

    func testRestoresWhenSentinelEnds() throws {
        XCTAssertEqual(try runGuard(), 0)
        waitFor(["-a disablesleep 1"])
        try put("alive", "")
        try waitForEnd(["-a disablesleep 1", "-a disablesleep 0"])
    }

    /// Restart and shutdown send SIGTERM; the setting would survive the reboot.
    func testRestoresOnTerminationSignalWithoutForcingSleep() throws {
        XCTAssertEqual(try runGuard(), 0)
        try put("lid", "Yes")
        let watcher = try XCTUnwrap(Int32(read("watcher").trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(watcher, SIGTERM), 0)
        try waitForEnd(["-a disablesleep 1", "-a disablesleep 0"])
    }

    func testRetriesWhenRestoreFails() throws {
        XCTAssertEqual(try runGuard(), 0)
        try put("failonce", "")
        try put("alive", "")
        try waitForEnd(["-a disablesleep 1", "-a disablesleep 0", "-a disablesleep 0"])
        XCTAssertEqual(read("disabled"), "0")
    }

    func testRecycledPIDCountsAsEnded() throws {
        XCTAssertEqual(try runGuard(), 0)
        try put("alive", "/bin/zsh")
        try waitForEnd(["-a disablesleep 1", "-a disablesleep 0"])
    }

    func testRestoringWithLidClosedPutsMacToSleep() throws {
        XCTAssertEqual(try runGuard(), 0)
        try put("lid", "Yes")
        try put("alive", "")
        try waitForEnd(["-a disablesleep 1", "-a disablesleep 0", "sleepnow"])
    }

    /// A display or another app can make the kernel answer No. That is respected
    /// on power only: on battery this may be the low-battery cutoff.
    func testKernelLidAnswerIsIgnoredOnBattery() throws {
        try put("lid", "Yes")
        try put("causes", "No")
        XCTAssertEqual(try runGuard(), 0)
        try put("alive", "")
        try waitForEnd(["-a disablesleep 1", "-a disablesleep 0"])

        try put("calls", "")
        try put("alive", "/usr/bin/caffeinate")
        try put("batt", "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t80%; discharging;")
        XCTAssertEqual(try runGuard(), 0)
        try put("alive", "")
        try waitForEnd(["-a disablesleep 1", "-a disablesleep 0", "sleepnow"])
    }

    func testBuiltInPanelIsNotADeskSetup() throws {
        try put("displays", Self.internalPanel + Self.emptyPort)
        try put("lid", "Yes")
        XCTAssertEqual(try runGuard(), 0)
        try put("alive", "")
        try waitForEnd(["-a disablesleep 1", "-a disablesleep 0", "sleepnow"])
    }

    func testClosedDeskSetupStaysAwakeOnlyOnPower() throws {
        try put("displays", Self.attachedDisplay + Self.emptyPort)
        try put("lid", "Yes")
        XCTAssertEqual(try runGuard(), 0)
        try put("alive", "")
        try waitForEnd(["-a disablesleep 1", "-a disablesleep 0"])

        try put("calls", "")
        try put("alive", "/usr/bin/caffeinate")
        try put("batt", "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t80%; discharging;")
        XCTAssertEqual(try runGuard(), 0)
        try put("alive", "")
        try waitForEnd(["-a disablesleep 1", "-a disablesleep 0", "sleepnow"])
    }

    func testLowBatteryRestoresOnlyAtFloorWhenUnplugged() throws {
        XCTAssertEqual(try runGuard(), 0)
        try put("batt", "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t21%; discharging;")
        // Two more battery reads, so at least one saw 21% from start to end.
        let seen = batteryReads()
        let end = Date.now.addingTimeInterval(60)
        while batteryReads() < seen + 2, Date.now < end { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertGreaterThanOrEqual(batteryReads(), seen + 2)
        waitFor(["-a disablesleep 1"])
        try put("batt", "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t20%; discharging;")
        try waitForEnd(["-a disablesleep 1", "-a disablesleep 0"])
    }

    func testRefusalsChangeNothing() throws {
        try put("disabled", "1")
        XCTAssertEqual(try runGuard(), 4)
        try put("disabled", "0")
        try put("alive", "")
        XCTAssertEqual(try runGuard(), 3)
        try put("alive", "/usr/bin/caffeinate")
        try put("batt", "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t12%; discharging;")
        XCTAssertEqual(try runGuard(), 5)
        XCTAssertEqual(writes(), [])
    }

    func testReportsFailureWhenSettingDoesNotTake() throws {
        try put("broken", "")
        XCTAssertEqual(try runGuard(), 6)
    }

    /// Through osascript itself, unprivileged, so quoting is checked by the
    /// real AppleScript parser rather than against our own escaping.
    func testScriptSurvivesAppleScriptQuoting() throws {
        let shell = #"printf '%s' 'a "b" \c'"#
        let source = ClosedLidGuard.appleScript(running: shell, prompt: "p")
            .replacingOccurrences(of: " with prompt \"p\" with administrator privileges", with: "")
        let p = Process()
        let out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", source]
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(text, #"a "b" \c"# + "\n")
    }
}
