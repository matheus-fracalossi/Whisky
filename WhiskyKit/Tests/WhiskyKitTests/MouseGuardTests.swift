//
//  MouseGuardTests.swift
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

/// Records the `.reg` documents a sync imports, in place of the `reg import` that needs Wine.
@MainActor
private final class ImportRecorder {
    private(set) var imports: [String] = []

    var importer: Wine.RegistryImporter {
        { document, _ in self.imports.append(document) }
    }
}

@Suite("MouseGuard")
@MainActor
final class MouseGuardTests {
    private let bottleURL: URL

    init() throws {
        bottleURL = FileManager.default.temporaryDirectory.appending(path: "mouse_guard_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bottleURL, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: bottleURL)
    }

    /// Writes a `user.reg` whose Mac driver key holds `capture`, or no such key when `nil`.
    private func writeUserReg(capture: String?) throws {
        var userReg = """
        WINE REGISTRY Version 2
        ;; All keys relative to \\\\User\\\\S-1-5-21-0-0-0-1000

        #arch=win64

        [Software\\\\Wine\\\\Fonts\\\\Replacements] 1788028200
        "SimSun"="Source Han Sans SC"

        """
        if let capture {
            userReg += """

            [Software\\\\Wine\\\\Mac Driver] 1793213836
            #time=1dd670e26a63c0c
            "AllowSetGamma"=dword:00000000
            "CaptureDisplaysForFullscreen"="\(capture)"

            """
        }
        try userReg.write(to: bottleURL.appending(path: "user.reg"), atomically: true, encoding: .utf8)
    }

    @Test("The setting reads as on the way the Mac driver reads it, by its first character")
    func readsLikeTheDriver() {
        for value in ["y", "Y", "yes", "t", "True", "1"] {
            #expect(MouseGuard.isOn(value), "\(value)")
        }
        for value in ["n", "N", "no", "false", "0", ""] {
            #expect(!MouseGuard.isOn(value), "\(value)")
        }
    }

    @Test("Only a value that differs from what is asked for is written")
    func decision() {
        #expect(MouseGuard.pendingValue(enabled: true, current: nil) == "y")
        #expect(MouseGuard.pendingValue(enabled: true, current: "n") == "y")
        #expect(MouseGuard.pendingValue(enabled: true, current: "y") == nil)
        #expect(MouseGuard.pendingValue(enabled: true, current: "Y") == nil)
        #expect(MouseGuard.pendingValue(enabled: false, current: "y") == "n")
        #expect(MouseGuard.pendingValue(enabled: false, current: "n") == nil)
        // Absent is the driver's default, which is already off.
        #expect(MouseGuard.pendingValue(enabled: false, current: nil) == nil)
    }

    @Test("A prefix's own registry decides what is written", arguments: [
        (capture: String?.none, enabled: true, expected: String?("y")),
        (capture: "n", enabled: true, expected: "y"),
        (capture: "y", enabled: true, expected: nil),
        (capture: "y", enabled: false, expected: "n"),
        (capture: nil, enabled: false, expected: nil)
    ])
    func readsThePrefix(capture: String?, enabled: Bool, expected: String?) throws {
        try writeUserReg(capture: capture)
        #expect(MouseGuard.pendingValue(enabled: enabled, bottleURL: bottleURL) == expected)
    }

    @Test("A prefix that has not been set up gets nothing written")
    func prefixWithoutUserReg() {
        #expect(MouseGuard.pendingValue(enabled: true, bottleURL: bottleURL) == nil)
    }

    @Test("The document sets the one value and leaves the key's others alone")
    func document() {
        let document = MouseGuard.registryDocument(value: "y")

        #expect(document.hasPrefix("Windows Registry Editor Version 5.00\r\n"))
        #expect(document.contains("[HKEY_CURRENT_USER\\Software\\Wine\\Mac Driver]\r\n"))
        #expect(document.contains("\"CaptureDisplaysForFullscreen\"=\"y\"\r\n"))
        // No `-` line or `[-...]` header, either of which would delete.
        #expect(!document.contains("[-"))
        #expect(!document.contains("=-"))
    }

    @Test("A sync imports the value once, and nothing once the prefix holds it")
    func syncImportsOnlyWhilePending() async throws {
        try writeUserReg(capture: nil)
        let bottle = Bottle(bottleUrl: bottleURL)
        let recorder = ImportRecorder()

        await Wine.syncMouseGuard(bottle: bottle, importer: recorder.importer)
        #expect(recorder.imports == [MouseGuard.registryDocument(value: "y")])

        // What Wine writes back once the import has run.
        try writeUserReg(capture: "y")
        await Wine.syncMouseGuard(bottle: bottle, importer: recorder.importer)
        #expect(recorder.imports.count == 1)
    }

    @Test("Turning MouseGuard off turns the capture back off")
    func syncTurnsCaptureOff() async throws {
        try writeUserReg(capture: "y")
        let bottle = Bottle(bottleUrl: bottleURL)
        bottle.settings.mouseGuard = false
        let recorder = ImportRecorder()

        await Wine.syncMouseGuard(bottle: bottle, importer: recorder.importer)

        #expect(recorder.imports == [MouseGuard.registryDocument(value: "n")])
    }

    @Test("A failed import is only logged")
    func failedImportDoesNotThrow() async throws {
        try writeUserReg(capture: nil)
        let bottle = Bottle(bottleUrl: bottleURL)

        await Wine.syncMouseGuard(bottle: bottle) { _, _ in
            throw Wine.RegistryImportError(exitCode: 1)
        }
    }

    @Test("MouseGuard is on for a bottle whose settings predate it, and the choice round-trips")
    func settingDefaultAndRoundTrip() throws {
        // Bottles saved before the setting existed have no key for it.
        let legacy = try PropertyListDecoder().decode(
            BottleInputConfig.self, from: PropertyListEncoder().encode([String: Bool]())
        )
        #expect(legacy.mouseGuard)

        var settings = BottleSettings()
        settings.mouseGuard = false
        let url = bottleURL.appending(path: "RoundTrip.plist")
        try settings.encode(to: url)
        #expect(try BottleSettings.decode(from: url).mouseGuard == false)
    }
}
