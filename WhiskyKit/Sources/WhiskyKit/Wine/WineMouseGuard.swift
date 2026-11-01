//
//  WineMouseGuard.swift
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
import os.log

private let logger = Logger(subsystem: Bundle.whiskyBundleIdentifier, category: "MouseGuard")

/// Keeps the macOS cursor out of full-screen games.
///
/// A game hides its cursor and Wine hides the macOS one for it, but macOS
/// shows its own again whenever something of the system's comes up over the
/// game: the menu bar when the pointer reaches the top edge, the Dock at the
/// bottom, a notification. A shooter's aim and a strategy game's edge panning
/// both run the pointer into those edges. Wine's Mac driver can capture the
/// displays while a window covers them (`CaptureDisplaysForFullscreen`),
/// which keeps all of that from drawing over the game, and the cursor with it.
/// The driver captures only while the game is frontmost and full screen, so
/// Command-Tab and windowed play behave as before. The cost is that it
/// captures every display: a second monitor goes dark while the game fills
/// the first.
enum MouseGuard {
    /// Where the Mac driver reads its settings.
    static let registryKey = #"HKEY_CURRENT_USER\Software\Wine\Mac Driver"#

    /// The Mac driver setting that captures the displays for a full-screen window.
    static let valueName = "CaptureDisplaysForFullscreen"

    /// Whether the Mac driver reads `value` as on. Like the driver, this looks
    /// only at the first character.
    static func isOn(_ value: String) -> Bool {
        guard let first = value.first else { return false }
        return "yYtT1".contains(first)
    }

    /// The value a bottle needs written to match `enabled`, or `nil` when the
    /// one it holds already does.
    ///
    /// Turned off, an absent value is left absent: that is the driver's own
    /// default, and it is off.
    static func pendingValue(enabled: Bool, current: String?) -> String? {
        let capturing = current.map(isOn) ?? false
        if enabled {
            return capturing ? nil : "y"
        }
        return capturing ? "n" : nil
    }

    /// The value a bottle needs written, read from its prefix without starting Wine.
    ///
    /// Also `nil` when `user.reg` cannot be read: a prefix without one has
    /// not been set up yet, and the first launch once it has been writes the value.
    static func pendingValue(enabled: Bool, bottleURL: URL) -> String? {
        guard WineRegistryFile.valueNames(bottleURL: bottleURL, key: registryKey) != nil else {
            return nil
        }
        let current = WineRegistryFile.readValue(bottleURL: bottleURL, key: registryKey, valueName: valueName)
        return pendingValue(enabled: enabled, current: current)
    }

    /// A `.reg` that sets the setting to `value` and leaves the key's other values alone.
    static func registryDocument(value: String) -> String {
        [
            "Windows Registry Editor Version 5.00", "",
            "[\(registryKey)]",
            "\"\(valueName)\"=\"\(value)\"", ""
        ].joined(separator: "\r\n")
    }
}

public extension Wine {
    /// Brings a bottle's display capture in line with ``BottleSettings/mouseGuard``.
    ///
    /// For a setting changed while the bottle is running, so the next program
    /// it starts, from Steam say, gets it without going through Whisky.
    @MainActor
    static func syncMouseGuard(bottle: Bottle) async {
        await syncMouseGuard(bottle: bottle, importer: { try await importRegistry(document: $0, bottle: $1) })
    }
}

extension Wine {
    /// Brings a bottle's display capture in line with ``BottleSettings/mouseGuard``.
    ///
    /// Runs on every launch, before the program starts, since the Mac driver
    /// reads its settings once, as a process starts. A launch costs a read of
    /// `user.reg`; a `reg import` happens only while the value has to change.
    /// It never fails a launch.
    ///
    /// - Parameters:
    ///   - bottle: The bottle a program is about to start in.
    ///   - importer: What imports the value.
    @MainActor
    static func syncMouseGuard(bottle: Bottle, importer: RegistryImporter) async {
        let enabled = bottle.settings.mouseGuard
        // Off the main actor: the whole hive is read, and it grows with the prefix.
        let bottleURL = bottle.url
        let pending = await Task.detached(priority: .userInitiated) {
            MouseGuard.pendingValue(enabled: enabled, bottleURL: bottleURL)
        }.value
        guard let pending else {
            return
        }

        do {
            try await importer(MouseGuard.registryDocument(value: pending), bottle)
            logger.info("Set CaptureDisplaysForFullscreen to \(pending, privacy: .public) in '\(bottle.settings.name)'")
        } catch {
            logger.error(
                "MouseGuard sync failed for '\(bottle.settings.name)': \(error.localizedDescription)"
            )
        }
    }
}
