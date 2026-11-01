//
//  GameModeTests.swift
//  WhiskyKit
//
//  This file is part of Whisky.
//
//  Whisky is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Whisky is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Whisky.
//  If not, see https://www.gnu.org/licenses/.
//

import Foundation
import Testing
@testable import WhiskyKit

/// Stands in for `gamepolicyctl`: holds a policy, answers `status` the way
/// the real tool does, and records every call.
private final class FakeGamePolicyTool: @unchecked Sendable {
    private let lock = NSLock()
    private var storedPolicy: GameMode.Policy
    private var storedCalls: [[String]] = []
    private let failsToSet: Bool

    init(policy: GameMode.Policy = .automatic, failsToSet: Bool = false) {
        storedPolicy = policy
        self.failsToSet = failsToSet
    }

    var policy: GameMode.Policy {
        lock.withLock { storedPolicy }
    }

    var calls: [[String]] {
        lock.withLock { storedCalls }
    }

    var setCalls: [String] {
        calls.filter { $0.starts(with: ["game-mode", "set"]) }.compactMap(\.last)
    }

    var runner: GameMode.Runner {
        { [self] arguments in handle(arguments) }
    }

    private func handle(_ arguments: [String]) -> String? {
        lock.withLock {
            storedCalls.append(arguments)
            switch arguments {
            case ["game-mode", "status"]:
                return Self.status(for: storedPolicy)
            case ["game-mode", "set", "on"] where !failsToSet:
                storedPolicy = .forcedOn
                return "Game mode enablement policy set to \u{1B}[0;33mon\u{1B}[0;0m.\n"
            case ["game-mode", "set", "auto"] where !failsToSet:
                storedPolicy = .automatic
                return "Game mode enablement policy set to \u{1B}[0;33mauto\u{1B}[0;0m.\n"
            default:
                return nil
            }
        }
    }

    /// What `gamepolicyctl game-mode status` prints for each policy, colour codes included.
    static func status(for policy: GameMode.Policy) -> String {
        switch policy {
        case .automatic:
            "Game mode is \u{1B}[0;31moff\u{1B}[0;0m.\u{1B}[0;33m\u{1B}[0;0m\n"
                + "Game mode enablement policy is currently automatic. "
                + "The system must meet all specified requirements to enable game mode.\n"
        case .forcedOn:
            "Game mode is on.\n"
                + "Game mode enablement policy is currently disabled. Game mode is forced always on.\n"
        case .forcedOff:
            "Game mode is off.\n"
                + "Game mode enablement policy is currently disabled. Game mode is forced always off.\n"
        }
    }
}

@Suite("Game Mode Policy Parsing")
struct GameModePolicyTests {
    @Test("Each status gamepolicyctl prints maps to its policy", arguments: [
        GameMode.Policy.automatic, .forcedOn, .forcedOff
    ])
    func parsesStatus(policy: GameMode.Policy) {
        #expect(GameMode.Policy(status: FakeGamePolicyTool.status(for: policy)) == policy)
    }

    @Test("Output that names no policy parses to nothing")
    func unknownStatus() {
        #expect(GameMode.Policy(status: "") == nil)
        #expect(GameMode.Policy(status: "Error: unknown subcommand") == nil)
    }
}

@Suite("Game Mode")
@MainActor
struct GameModeTests {
    private let bottleURL: URL
    private let bottle: Bottle
    private let defaults: UserDefaults
    private let suiteName = "GameModeTests.\(UUID().uuidString)"

    init() throws {
        bottleURL = FileManager.default.temporaryDirectory.appending(path: "game-mode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bottleURL, withIntermediateDirectories: true)
        try BottleSettings().encode(to: bottleURL.appending(path: "Metadata.plist"))
        bottle = Bottle(bottleUrl: bottleURL, isAvailable: true)
        defaults = try #require(UserDefaults(suiteName: suiteName))
    }

    /// A controller over `tool` whose bottles count as running while `running` holds them.
    private func makeGameMode(tool: FakeGamePolicyTool?, running: RunningBottles) -> GameMode {
        GameMode(
            runner: tool?.runner, defaults: defaults, interval: .milliseconds(10),
            isRunning: { running.urls.contains($0.url) }
        )
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0 ..< 200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: bottleURL)
    }

    @Test("A launch forces Game Mode on, and the policy goes back to automatic once the bottle stops")
    func forcesOnWhileRunning() async {
        defer { cleanUp() }
        let tool = FakeGamePolicyTool()
        let running = RunningBottles([bottleURL])
        let gameMode = makeGameMode(tool: tool, running: running)
        gameMode.startManaging()

        gameMode.programLaunching(bottle: bottle)
        await gameMode.settle()

        #expect(tool.policy == .forcedOn)
        #expect(gameMode.isForcing)
        #expect(defaults.bool(forKey: GameMode.forcedKey))

        running.urls.removeAll()
        await waitUntil { tool.policy == .automatic }
        await gameMode.settle()

        #expect(tool.setCalls == ["on", "auto"])
        #expect(!gameMode.isForcing)
        #expect(!defaults.bool(forKey: GameMode.forcedKey))
    }

    @Test("A second launch while Game Mode is forced changes nothing")
    func secondLaunchIsIdempotent() async {
        defer { cleanUp() }
        let tool = FakeGamePolicyTool()
        let gameMode = makeGameMode(tool: tool, running: RunningBottles([bottleURL]))
        gameMode.startManaging()

        gameMode.programLaunching(bottle: bottle)
        gameMode.programLaunching(bottle: bottle)
        await gameMode.settle()

        #expect(tool.setCalls == ["on"])
        gameMode.stopManaging()
    }

    @Test("A bottle with Game Mode turned off leaves the policy alone")
    func bottleSettingOff() async {
        defer { cleanUp() }
        let tool = FakeGamePolicyTool()
        let gameMode = makeGameMode(tool: tool, running: RunningBottles([bottleURL]))
        gameMode.startManaging()
        bottle.settings.gameMode = false

        gameMode.programLaunching(bottle: bottle)
        await gameMode.settle()

        #expect(tool.calls.isEmpty)
    }

    @Test("A process that has not started managing, such as WhiskyCmd, never touches the policy")
    func notManaging() async {
        defer { cleanUp() }
        let tool = FakeGamePolicyTool()
        let gameMode = makeGameMode(tool: tool, running: RunningBottles([bottleURL]))

        gameMode.programLaunching(bottle: bottle)
        await gameMode.settle()

        #expect(tool.calls.isEmpty)
    }

    @Test("A policy someone forced themselves is neither overridden nor reset", arguments: [
        GameMode.Policy.forcedOn, .forcedOff
    ])
    func respectsForcedPolicy(policy: GameMode.Policy) async {
        defer { cleanUp() }
        let tool = FakeGamePolicyTool(policy: policy)
        let gameMode = makeGameMode(tool: tool, running: RunningBottles([bottleURL]))
        gameMode.startManaging()

        gameMode.programLaunching(bottle: bottle)
        await gameMode.settle()
        gameMode.stopManaging()

        #expect(tool.setCalls.isEmpty)
        #expect(tool.policy == policy)
        #expect(!defaults.bool(forKey: GameMode.forcedKey))
    }

    @Test("A failed attempt to force Game Mode on leaves nothing to restore")
    func failedSet() async {
        defer { cleanUp() }
        let tool = FakeGamePolicyTool(failsToSet: true)
        let gameMode = makeGameMode(tool: tool, running: RunningBottles([bottleURL]))
        gameMode.startManaging()

        gameMode.programLaunching(bottle: bottle)
        await gameMode.settle()

        #expect(!gameMode.isForcing)
        #expect(!defaults.bool(forKey: GameMode.forcedKey))
        gameMode.stopManaging()
    }

    @Test("Quitting puts the policy back while a game is still running")
    func stopManagingRestores() async {
        defer { cleanUp() }
        let tool = FakeGamePolicyTool()
        let gameMode = makeGameMode(tool: tool, running: RunningBottles([bottleURL]))
        gameMode.startManaging()
        gameMode.programLaunching(bottle: bottle)
        await gameMode.settle()

        gameMode.stopManaging()

        #expect(tool.policy == .automatic)
        #expect(!defaults.bool(forKey: GameMode.forcedKey))
    }

    @Test("A session that crashed with Game Mode forced has it put back on the next launch")
    func recoversAfterCrash() async {
        defer { cleanUp() }
        let tool = FakeGamePolicyTool(policy: .forcedOn)
        defaults.set(true, forKey: GameMode.forcedKey)
        let gameMode = makeGameMode(tool: tool, running: RunningBottles([]))

        gameMode.startManaging()
        await gameMode.settle()

        #expect(tool.setCalls == ["auto"])
        #expect(tool.policy == .automatic)
        #expect(!defaults.bool(forKey: GameMode.forcedKey))
    }

    @Test("Without gamepolicyctl the feature is unavailable and does nothing")
    func unavailable() async {
        defer { cleanUp() }
        let gameMode = makeGameMode(tool: nil, running: RunningBottles([bottleURL]))
        gameMode.startManaging()

        gameMode.programLaunching(bottle: bottle)
        await gameMode.settle()

        #expect(!gameMode.isAvailable)
        #expect(!gameMode.isForcing)
        #expect(!defaults.bool(forKey: GameMode.forcedKey))
    }

    @Test("Game Mode is on for a bottle whose settings predate it, and the choice round-trips")
    func settingDefaultAndRoundTrip() throws {
        defer { cleanUp() }
        // Bottles saved before the setting existed have no key for it.
        let legacy = try PropertyListDecoder().decode(
            BottlePerformanceConfig.self, from: PropertyListEncoder().encode([String: Bool]())
        )
        #expect(legacy.gameMode)

        var settings = BottleSettings()
        settings.gameMode = false
        let url = bottleURL.appending(path: "RoundTrip.plist")
        try settings.encode(to: url)
        #expect(try BottleSettings.decode(from: url).gameMode == false)
    }
}

/// The bottles a test treats as running.
@MainActor
private final class RunningBottles {
    var urls: Set<URL>

    init(_ urls: Set<URL>) {
        self.urls = urls
    }
}
