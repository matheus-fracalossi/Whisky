//
//  GPTKOptionalCodeTests.swift
//  WhiskyKitTests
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

/// Apple-built code only some GPTK releases ship (``GPTKImporter/optionalAppleSignedCode``).
@Suite("GPTK optional Apple code")
struct GPTKOptionalCodeTests {
    private let tempDir: URL

    init() throws {
        tempDir = try makeGPTKTempDir()
    }

    /// GPTK 4.0b4's arm64e framework, in Apple's versioned layout.
    private func addCrossArchitecture(to lib: URL) throws -> URL {
        let fileManager = FileManager.default
        let framework = lib.appending(path: "external").appending(path: "CrossArchitecture.framework")
        let sealed = framework.appending(path: "Versions").appending(path: "A")
        try fileManager.createDirectory(at: sealed.appending(path: "Resources"), withIntermediateDirectories: true)
        try Data("fake framework binary".utf8).write(to: sealed.appending(path: "CrossArchitecture"))
        let links = [
            "Versions/Current": "A",
            "CrossArchitecture": "Versions/Current/CrossArchitecture",
            "Resources": "Versions/Current/Resources"
        ]
        for (link, destination) in links {
            try fileManager.createSymbolicLink(
                atPath: framework.appending(path: link).path(percentEncoded: false),
                withDestinationPath: destination
            )
        }
        return framework
    }

    @Test("GPTK 4.0b4's CrossArchitecture framework passes when Apple signed it, and is checked as Apple's")
    func acceptsCrossArchitecture() throws {
        let lib = tempDir.appending(path: "lib")
        try makePayload(at: lib)
        _ = try addCrossArchitecture(to: lib)
        var checked: [String] = []

        let payload = try GPTKImporter.validatePayload(at: lib, isAppleSigned: { url, identifier in
            checked.append("\(url.lastPathComponent) \(identifier)")
            return true
        })

        #expect(payload.version == "4.0b2")
        #expect(checked.contains("CrossArchitecture.framework com.apple.CrossArchitecture"))
    }

    @Test("A CrossArchitecture framework Apple did not sign is refused by name")
    func refusesUnsignedCrossArchitecture() throws {
        let lib = tempDir.appending(path: "lib")
        try makePayload(at: lib)
        _ = try addCrossArchitecture(to: lib)

        #expect(throws: GPTKImportError.notAppleSigned("external/CrossArchitecture.framework")) {
            try GPTKImporter.validatePayload(at: lib, isAppleSigned: { url, _ in
                url.lastPathComponent != "CrossArchitecture.framework"
            })
        }
    }

    @Test("A folder planted beside CrossArchitecture's sealed version is refused, as it is beside D3DMetal's")
    func refusesTamperedCrossArchitecture() throws {
        let lib = tempDir.appending(path: "lib")
        try makePayload(at: lib)
        let framework = try addCrossArchitecture(to: lib)
        try FileManager.default.createDirectory(
            at: framework.appending(path: "Versions").appending(path: "Resources"), withIntermediateDirectories: true
        )

        #expect(throws: GPTKImportError.unsealedItem("external/CrossArchitecture.framework/Versions/Resources")) {
            try GPTKImporter.validatePayload(at: lib, isAppleSigned: { _, _ in true })
        }
    }
}
