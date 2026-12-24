//
//  Setup.swift
//  WhiskyCmd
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

import ArgumentParser
import Foundation
import SemanticVersion
import WhiskyKit

extension Whisky {
    /// The library's Set Up checklist (`GameSetupSheet`) without the window:
    /// same steps, same order, same WhiskyKit calls.
    struct Setup: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Give a Steam game its own bottle, as the library's Set Up does.",
            discussion: """
            Runs every step Whisky can do on its own: the game's Wine engine, its \
            bottle, Steam in that bottle and moving the installed game there. \
            Apple's Game Porting Toolkit has to be downloaded with your Apple ID \
            (https://developer.apple.com/download/all/?q=Game%20Porting%20Toolkit); \
            pass the .dmg with --gptk. Finished steps are skipped, so after a \
            failure the command can simply be run again. Logging in to Steam in \
            the new bottle stays manual.
            """
        )

        @Argument(help: "Steam App ID of the game")
        var appId: Int

        @Option(name: .long, help: "Bottle the game is installed in now (default: the first one that has it)")
        var from: String?

        @Option(name: .long, help: "Apple's Game Porting Toolkit .dmg, its mounted volume or a folder")
        var gptk: String?

        @MainActor
        mutating func run() async throws {
            guard let plan = GameSetup.plan(steamAppId: appId) else {
                throw DomainError("Whisky has no setup for Steam app \(appId).")
            }
            var bottlesList = BottleData()
            let bottles = bottlesList.loadBottles()
            var gameBottle = GameSetup.dedicatedBottle(for: plan, among: bottles)
            print("Setting up \(plan.entry.title)")

            if let requirement = plan.variant.requiredRuntime,
               !GameSetup.status(of: plan, dedicatedBottle: gameBottle).runtimeReady {
                print("• Installing Wine engine \(requirement.version)…")
                let runtime = try await GameRuntimeInstaller.install(requirement, gameTitle: plan.entry.title)
                _ = runtime.deployGPTKIfCapable()
            }

            if plan.variant.requiresGPTK == true {
                try Self.prepareGPTK(plan: plan, gameBottle: gameBottle, gptk: gptk)
            }

            if !GameSetup.status(of: plan, dedicatedBottle: gameBottle).bottleReady {
                print("• Configuring the game's bottle…")
                var bottle = gameBottle
                if bottle == nil {
                    bottle = try await Self.createBottle(for: plan, in: &bottlesList)
                }
                guard let bottle else { throw DomainError("The game's bottle could not be created.") }
                try await GameSetup.configureBottle(plan, bottle: bottle)
                gameBottle = bottle
            }
            guard let gameBottle else { throw DomainError("The game's bottle could not be created.") }

            if !GameSetup.status(of: plan, dedicatedBottle: gameBottle).steamInstalled {
                print("• Installing Steam in \(gameBottle.settings.name)…")
                try await SteamBottleSetup.installSteam(in: gameBottle)
            }

            if !GameSetup.status(of: plan, dedicatedBottle: gameBottle).gameInstalled {
                try await moveGame(plan: plan, to: gameBottle, among: bottles)
            }

            let status = GameSetup.status(of: plan, dedicatedBottle: gameBottle)
            Self.printNextStep(status, bottle: gameBottle, appId: appId)
        }

        /// Imports the GPTK payload when given one, and deploys a stored one into
        /// the game's runtime, as the sheet's refresh does.
        @MainActor
        private static func prepareGPTK(plan: GameSetupPlan, gameBottle: Bottle?, gptk: String?) throws {
            if let gptk, !GameSetup.status(of: plan, dedicatedBottle: gameBottle).gptkReady {
                print("• Importing the Game Porting Toolkit…")
                try GPTKDiskImage.importAndDeploy(from: URL(fileURLWithPath: gptk))
            }
            if GPTKImporter.storedRecord() != nil, !plan.runtime.isGPTKDeployed {
                _ = plan.runtime.deployGPTKIfCapable()
            }
            guard GameSetup.status(of: plan, dedicatedBottle: gameBottle).gptkReady else {
                throw DomainError("""
                \(plan.entry.title) needs Apple's Game Porting Toolkit. Download it with your Apple ID from \
                https://developer.apple.com/download/all/?q=Game%20Porting%20Toolkit and run again with \
                --gptk <path to the .dmg>.
                """)
            }
        }

        /// Creates the game's bottle the way the app's `BottleVM.createGameBottle` does.
        @MainActor
        private static func createBottle(for plan: GameSetupPlan, in bottlesList: inout BottleData) async throws
            -> Bottle {
            guard WhiskyWineInstaller.isWhiskyWineInstalled() else {
                throw DomainError("Whisky's Wine isn't installed yet. Open Whisky once to install it.")
            }
            let url = BottleData.defaultBottleDir.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let bottle = Bottle(bottleUrl: url, inFlight: true)
            bottle.settings.windowsVersion = .win10
            bottle.settings.name = plan.entry.title
            // Before the first Wine run, which creates the prefix with the bottle's runtime.
            bottle.settings.runtimeVersion = plan.variant.requiredRuntime?.version
            bottle.settings.dedicatedGameID = plan.entry.id
            do {
                _ = try await Wine.changeWinVersion(bottle: bottle, win: .win10)
                bottle.settings.wineVersion = try await SemanticVersion(Wine.wineVersion()) ?? SemanticVersion(0, 0, 0)
                BottleFontBootstrap.copySystemFonts(toPrefix: url)
                bottle.saveBottleSettings()
                guard bottlesList.registerBottlePath(url) else {
                    throw DomainError("The new bottle could not be added to Whisky's bottle list.")
                }
            } catch {
                // Leave nothing half-made behind: a rerun creates the bottle again.
                try? FileManager.default.removeItem(at: url)
                throw error
            }
            bottle.isAvailable = true
            bottle.inFlight = false
            return bottle
        }

        /// Moves the installed game into its bottle. Both Steam clients have to be
        /// closed: a running one rewrites the manifest it still thinks it owns.
        @MainActor
        private func moveGame(plan: GameSetupPlan, to gameBottle: Bottle, among bottles: [Bottle]) async throws {
            let others = bottles.filter { $0.url != gameBottle.url }
            let source: Bottle
            if let from {
                guard let named = others.first(where: { $0.settings.name == from }) else {
                    throw DomainError("A bottle named \"\(from)\" doesn't exist.")
                }
                source = named
            } else {
                guard let found = others.first(where: { bottle in
                    SteamLibrary.enumerate(bottleURL: bottle.url).contains { $0.appId == appId }
                }) else {
                    throw DomainError("""
                    \(plan.entry.title) isn't installed in any bottle. Install it with Steam (in any bottle, or \
                    in \(gameBottle.settings.name)) and run again.
                    """)
                }
                source = found
            }
            for bottle in [source, gameBottle] where await Wine.isWineserverRunning(for: bottle) {
                throw DomainError("Close Steam in \(bottle.settings.name) first, then run again.")
            }
            print("• Moving \(plan.entry.title) from \(source.settings.name) to \(gameBottle.settings.name)…")
            try SteamBottleSetup.moveGame(appId, from: source.url, to: gameBottle.url)
        }

        @MainActor
        private static func printNextStep(_ status: GameSetupStatus, bottle: Bottle, appId: Int) {
            let name = bottle.settings.name
            if status.steamLoggedIn {
                print("Done. Play with: whisky launch \(appId) --bottle \"\(name)\"")
                return
            }
            let steamExe = SteamLibrary.detectInstall(bottleURL: bottle.url)?
                .appending(path: "steam.exe").path(percentEncoded: false) ?? "<steam.exe>"
            print("""
            Almost done: log in to Steam in "\(name)", then the game is ready.
              whisky run "\(name)" "\(steamExe)"
            """)
        }
    }
}
