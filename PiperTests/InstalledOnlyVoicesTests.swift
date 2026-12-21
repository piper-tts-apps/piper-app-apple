// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Ihor Shevchuk

import XCTest
@testable import Piper
import PiperAppUtils
import Foundation

/// Regression tests for the 1.0.15 custom-voice regression (#68):
/// a per-language list rendered catalog voices only, so an imported
/// voice counted in Installed languages but had no row to tap.
final class InstalledOnlyVoicesTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir,
                                                 withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    private func makeModel(dataset: String,
                           code: String,
                           family: String,
                           region: String,
                           quality: String) -> FileManager.ModelPaths? {
        // swiftlint:disable:next non_optional_string_data_conversion
        let json = """
        {
          "dataset":"\(dataset)",
          "piper_version":"1.0.0",
          "language":{"code":"\(code)","family":"\(family)","region":"\(region)"},
          "audio":{"sample_rate":22050,"quality":"\(quality)"}
        }
        """.data(using: .utf8)!
        let base = tempDir.appendingPathComponent(UUID().uuidString)
        let jsonURL = base.appendingPathExtension("onnx.json")
        try? json.write(to: jsonURL)
        let modelURL = base.appendingPathExtension("onnx")
        return FileManager.ModelPaths(model: modelURL, json: jsonURL)
    }

    private func catalogVoice(key: String,
                              name: String,
                              quality: String,
                              code: String) throws -> Voice {
        // swiftlint:disable:next non_optional_string_data_conversion
        let json = """
        {
          "key":"\(key)",
          "name":"\(name)",
          "quality":"\(quality)",
          "language":{"code":"\(code)"},
          "files":{
            "pl/pl_PL/\(name)/\(quality)/\(key).onnx":{"size_bytes":1000},
            "pl/pl_PL/\(name)/\(quality)/\(key).onnx.json":{"size_bytes":100}
          }
        }
        """.data(using: .utf8)!
        return try JSONDecoder().decode(Voice.self, from: json)
    }

    func testCustomVoiceSurfacesAndCatalogVoiceIsNotRepeated() throws {
        let custom = try XCTUnwrap(makeModel(dataset: "my-voice",
                                             code: "pl_PL",
                                             family: "pl",
                                             region: "PL",
                                             quality: "medium"))
        let catalogInstalled = try XCTUnwrap(makeModel(dataset: "glos",
                                                       code: "pl_PL",
                                                       family: "pl",
                                                       region: "PL",
                                                       quality: "medium"))
        let catalog = try catalogVoice(key: "pl_PL-glos-medium",
                                       name: "glos",
                                       quality: "medium",
                                       code: "pl_PL")
        let result = MainHostModel.installedOnlyModels(for: "pl_PL",
                                                       installed: [custom, catalogInstalled],
                                                       catalogVoices: [catalog],
                                                       catalogLanguageCodes: ["pl_PL"])
        XCTAssertEqual(result.map { $0.model.path }, [custom.model.path])
    }

    func testBareLanguageCodeResolvesToSingleCatalogLanguage() throws {
        let custom = try XCTUnwrap(makeModel(dataset: "my-uk-voice",
                                             code: "uk",
                                             family: "uk",
                                             region: "",
                                             quality: "medium"))
        let result = MainHostModel.installedOnlyModels(for: "uk_UA",
                                                       installed: [custom],
                                                       catalogVoices: [],
                                                       catalogLanguageCodes: ["uk_UA"])
        XCTAssertEqual(result.map { $0.model.path }, [custom.model.path])
    }

    func testVoiceWithoutLanguageStaysUngrouped() throws {
        let jsonURL = tempDir.appendingPathComponent(UUID().uuidString + ".onnx.json")
        try Data("{}".utf8).write(to: jsonURL)
        let modelURL = tempDir.appendingPathComponent(UUID().uuidString + ".onnx")
        let model = try XCTUnwrap(FileManager.ModelPaths(model: modelURL, json: jsonURL))
        XCTAssertNil(model.info)
        let result = MainHostModel.installedOnlyModels(for: "pl_PL",
                                                       installed: [model],
                                                       catalogVoices: [],
                                                       catalogLanguageCodes: ["pl_PL"])
        XCTAssertTrue(result.isEmpty)
    }

    func testInstalledVoiceMapsModelInfoToVoice() throws {
        let custom = try XCTUnwrap(makeModel(dataset: "my-voice",
                                             code: "pl_PL",
                                             family: "pl",
                                             region: "PL",
                                             quality: "medium"))
        let info = try XCTUnwrap(custom.info)
        let voice = info.installedVoice(paths: custom)
        XCTAssertEqual(voice.key, "installed:\(info.voiceId)")
        XCTAssertEqual(voice.name, "my-voice")
        XCTAssertEqual(voice.quality, "medium")
        XCTAssertEqual(voice.language.code, "pl_PL")
        XCTAssertNotNil(voice.files[custom.model.lastPathComponent])
        XCTAssertNotNil(voice.files[custom.json.lastPathComponent])
    }

    func testInstalledVoiceIsRecognisedAsInstalled() throws {
        let custom = try XCTUnwrap(makeModel(dataset: "my-voice",
                                             code: "pl_PL",
                                             family: "pl",
                                             region: "PL",
                                             quality: "medium"))
        let voice = try XCTUnwrap(custom.info).installedVoice(paths: custom)
        let matched = VoiceItemHostModel.installedPaths(for: voice, in: [custom])
        XCTAssertEqual(matched?.model.path, custom.model.path)
    }

    func testCatalogDownloadWithBareConfigCodeGroupsWithCatalogLanguage() throws {
        // es_ES-miro-high ships a stripped config: language code
        // "es" with no region, quality "training". Grouping by
        // the config code split Installed languages into
        // "Spanish" (Miro) plus "Spanish (Spain)" (the rest).
        var miro = try XCTUnwrap(makeModel(dataset: "miro",
                                           code: "es",
                                           family: "es",
                                           region: "",
                                           quality: "training"))
        miro.catalogKey = "es_ES-miro-high"
        var davefx = try XCTUnwrap(makeModel(dataset: "davefx",
                                             code: "es_ES",
                                             family: "es",
                                             region: "ES",
                                             quality: "medium"))
        davefx.catalogKey = "es_ES-davefx-medium"
        let catalog = [
            try catalogVoice(key: "es_ES-miro-high",
                             name: "miro",
                             quality: "high",
                             code: "es_ES"),
            try catalogVoice(key: "es_ES-davefx-medium",
                             name: "davefx",
                             quality: "medium",
                             code: "es_ES")
        ]
        let viewModel = MainHostModel.makeViewModel(installed: [miro, davefx],
                                                    catalogVoices: catalog)
        XCTAssertEqual(viewModel.installedByLanguage.map { $0.code }, ["es_ES"])
        XCTAssertEqual(viewModel.installedByLanguage.first?.models.count, 2)
    }

    func testImportedVoiceWithoutCatalogKeyGroupsByConfigCode() throws {
        let custom = try XCTUnwrap(makeModel(dataset: "my-voice",
                                             code: "es",
                                             family: "es",
                                             region: "",
                                             quality: "medium"))
        let catalog = [
            try catalogVoice(key: "es_ES-miro-high",
                             name: "miro",
                             quality: "high",
                             code: "es_ES")
        ]
        let viewModel = MainHostModel.makeViewModel(installed: [custom],
                                                    catalogVoices: catalog)
        XCTAssertEqual(viewModel.installedByLanguage.map { $0.code }, ["es"])
    }

    func testMergedVoicesSortsCatalogAndInstalledTogether() throws {
        let custom = try XCTUnwrap(makeModel(dataset: "aaa-voice",
                                             code: "pl_PL",
                                             family: "pl",
                                             region: "PL",
                                             quality: "medium"))
        let catalog = try catalogVoice(key: "pl_PL-glos-medium",
                                       name: "glos",
                                       quality: "medium",
                                       code: "pl_PL")
        let merged = MainHostModel.mergedVoices(catalogVoices: [catalog],
                                                installedOnly: [custom])
        // The installed voice sorts before the catalog voice even
        // though the catalog list was the first input: the merged
        // list is sorted, not just catalog-then-installed.
        XCTAssertEqual(merged.map { $0.key },
                       [try XCTUnwrap(custom.info).installedVoice(paths: custom).key,
                        catalog.key])
    }
}
