//
//  GameMode.swift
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

import AppKit
import Foundation
import os.log

/// Turns macOS Game Mode on while a bottle that asks for it is running.
///
/// macOS turns Game Mode on by itself only for a full-screen, frontmost app
/// whose bundle declares itself a game (`LSApplicationCategoryType`). Every
/// Windows program runs as the `wine` loader, which declares nothing of the
/// kind, so the system never treats a game Whisky runs as one. Apple's
/// `gamepolicyctl`, which ships with Xcode, overrides that policy: Whisky sets
/// it to `on` when a program launches in a bottle with
/// ``BottleSettings/gameMode`` enabled, and back to `auto` once every such
/// bottle has stopped. Without Xcode there is no tool, and this does nothing.
///
/// The policy is system-wide and outlives the process that set it, so only a
/// process that stays around to put it back may change it: the app opts in
/// with ``startManaging()``. `WhiskyCmd run` returns as soon as the program is
/// started, and would leave Game Mode forced on for good.
@MainActor
public final class GameMode {
    public static let shared = GameMode(runner: toolURL.map(makeRunner(tool:)))

    private static let logger = Logger(subsystem: Bundle.whiskyBundleIdentifier, category: "GameMode")

    /// The `UserDefaults` key recording that Whisky forced Game Mode on and
    /// still owes the system its `auto` policy back. It survives a crash, so
    /// the next launch can restore what the crashed one could not.
    static let forcedKey = "gameModeForcedByWhisky"

    /// How long to leave the policy alone before probing whether the bottles
    /// it is forced for are still running. Each probe is a `wineserver -k0`.
    static let watchInterval: Duration = .seconds(30)

    /// Runs `gamepolicyctl` with the given arguments, blocking until it exits,
    /// and returns its output, or `nil` if it failed.
    typealias Runner = @Sendable ([String]) -> String?

    /// A Game Mode enablement policy, as `gamepolicyctl game-mode status` reports it.
    enum Policy: Equatable {
        /// The system decides, which for a Wine process means never.
        case automatic
        /// Forced on.
        case forcedOn
        /// Forced off.
        case forcedOff

        init?(status: String) {
            if status.contains("forced always on") {
                self = .forcedOn
            } else if status.contains("forced always off") {
                self = .forcedOff
            } else if status.contains("currently automatic") {
                self = .automatic
            } else {
                return nil
            }
        }
    }

    /// Apple's `gamepolicyctl` from the first Xcode that has one, or `nil`
    /// when none is installed.
    ///
    /// Looked up through Launch Services rather than `xcrun`, which offers to
    /// install the Command Line Tools when there are none, and which finds
    /// nothing when only the Command Line Tools are installed: they do not
    /// include it.
    public static let toolURL: URL? = NSWorkspace.shared
        .urlsForApplications(withBundleIdentifier: "com.apple.dt.Xcode")
        .map { $0.appending(path: "Contents/Developer/usr/bin/gamepolicyctl") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }

    /// Whether Whisky can turn Game Mode on, which takes an installed Xcode.
    public var isAvailable: Bool {
        runner != nil
    }

    private let runner: Runner?
    private let defaults: UserDefaults
    private let interval: Duration
    private let isRunning: @MainActor (Bottle) async -> Bool

    /// Whether this process may change the policy at all. See ``startManaging()``.
    private var isManaging = false
    /// The running bottles Game Mode is forced on for, by URL.
    private var bottles: [URL: Bottle] = [:]
    /// Whether Whisky has the policy forced on and owes the system a restore.
    private(set) var isForcing = false
    private var watcher: Task<Void, Never>?
    /// The last policy change queued. Every change waits for the one before
    /// it, so a launch arriving while the policy is being put back cannot
    /// have its `on` overtaken by that `auto`.
    private var pending: Task<Void, Never>?

    init(
        runner: Runner?,
        defaults: UserDefaults = .standard,
        interval: Duration = watchInterval,
        isRunning: @escaping @MainActor (Bottle) async -> Bool = { await Wine.isWineserverRunning(for: $0) }
    ) {
        self.runner = runner
        self.defaults = defaults
        self.interval = interval
        self.isRunning = isRunning
    }

    /// Lets this process change the Game Mode policy, and puts back the
    /// policy a previous session left forced on if it ended before it could.
    public func startManaging() {
        isManaging = true
        guard defaults.bool(forKey: Self.forcedKey) else { return }

        Self.logger.info("Restoring the Game Mode policy a previous session left forced on")
        isForcing = true
        enqueueReconcile()
    }

    /// Called as a program is about to launch in `bottle`.
    ///
    /// Best-effort: nothing here throws, and the launch does not wait for the
    /// policy to change.
    public func programLaunching(bottle: Bottle) {
        guard isManaging, isAvailable, bottle.settings.gameMode else { return }

        bottles[bottle.url] = bottle
        enqueueReconcile()
        watch()
    }

    /// Puts the policy back before the app exits, blocking until it is.
    ///
    /// Whatever is still running in a bottle Whisky leaves alive on quit loses
    /// Game Mode with it: nothing would be left to put the policy back once
    /// those programs exit.
    public func stopManaging() {
        isManaging = false
        watcher?.cancel()
        watcher = nil
        pending?.cancel()
        pending = nil
        bottles.removeAll()

        guard isForcing || defaults.bool(forKey: Self.forcedKey), let runner else { return }
        if runner(["game-mode", "set", "auto"]) != nil {
            isForcing = false
            defaults.removeObject(forKey: Self.forcedKey)
        }
    }

    /// Waits for every policy change queued so far.
    func settle() async {
        while let task = pending {
            await task.value
            if pending == task { return }
        }
    }

    private func enqueueReconcile() {
        let previous = pending
        pending = Task {
            await previous?.value
            await reconcile()
        }
    }

    /// Brings the policy in line with whether any bottle wants Game Mode.
    private func reconcile() async {
        guard !Task.isCancelled, let runner else { return }

        if !bottles.isEmpty, !isForcing {
            // Only an automatic policy is Whisky's to override: someone who
            // forced Game Mode on or off chose that themselves, and putting
            // `auto` back afterwards would undo their choice.
            let status = await Self.run(runner, ["game-mode", "status"])
            guard let status, let policy = Policy(status: status) else {
                Self.logger.error("Could not read the Game Mode policy; leaving it alone")
                return
            }
            guard policy == .automatic else {
                Self.logger.info("Game Mode is already forced on or off; leaving it alone")
                return
            }
            // Recorded before the change, so a crash in between still leaves
            // the next launch knowing it has a policy to put back.
            defaults.set(true, forKey: Self.forcedKey)
            guard await Self.run(runner, ["game-mode", "set", "on"]) != nil else {
                defaults.removeObject(forKey: Self.forcedKey)
                Self.logger.error("Could not turn Game Mode on")
                return
            }
            isForcing = true
            Self.logger.info("Turned Game Mode on")
        } else if bottles.isEmpty, isForcing {
            guard await Self.run(runner, ["game-mode", "set", "auto"]) != nil else {
                Self.logger.error("Could not put the Game Mode policy back to automatic")
                return
            }
            isForcing = false
            defaults.removeObject(forKey: Self.forcedKey)
            Self.logger.info("Put the Game Mode policy back to automatic")
        }
    }

    /// Drops each bottle once it stops running, and releases Game Mode when
    /// none is left.
    ///
    /// Whisky launches through `start /unix`, which returns long before the
    /// program it started exits, so there is no process to wait on: a bottle's
    /// wineserver going idle is the signal that its session is over. The first
    /// probe is deliberately one interval late, since the wineserver may not be
    /// up yet at the moment of launch.
    private func watch() {
        guard watcher == nil else { return }
        watcher = Task {
            while !bottles.isEmpty {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { return }

                for (url, bottle) in bottles where await !isRunning(bottle) {
                    bottles[url] = nil
                }
            }
            watcher = nil
            enqueueReconcile()
        }
    }

    /// Runs `runner` off the main actor, since it blocks until the tool exits.
    private static func run(_ runner: @escaping Runner, _ arguments: [String]) async -> String? {
        await Task.detached { runner(arguments) }.value
    }

    private nonisolated static func makeRunner(tool: URL) -> Runner {
        { arguments in
            let process = Process()
            process.executableURL = tool
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return nil
            }
            // The tool prints a line or two, far below what fills a pipe, so
            // reading after it exits cannot deadlock.
            process.waitUntilExit()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            return process.terminationStatus == 0 ? String(decoding: output, as: UTF8.self) : nil
        }
    }
}
