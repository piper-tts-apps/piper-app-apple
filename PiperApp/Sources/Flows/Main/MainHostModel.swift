// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Ihor Shevchuk

import Foundation
import Combine
import PiperAppUtils

class MainHostModel: @unchecked Sendable, ObservableObject {
    @Published var viewModel: MainViewModel
    let piper: PiperManager
    let loader: VoiceLoader
    var languages: [String: [Voice]] = [:]
    /// The last catalog loaded, kept so update checks can re-run
    /// when the installed set changes without refetching it.
    private var catalogVoices: [Voice] = []
    private var defaultsObserver: NSObjectProtocol?

    init(piper: PiperManager,
         loader: VoiceLoader = AppManager.shared.loader) {
        self.piper = piper
        self.loader = loader
        viewModel = Self.makeViewModel(installed: piper.installedVoices)
        // Voice sizes follow the Model format and Streaming voices
        // settings; refresh the list when they change in Settings.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.objectWillChange.send()
        }
        connect()
        loadVoices()
    }

    /// Model configs do not always use the catalog's language code:
    /// community configs ship codes like "en-gb-x-rp" where the catalog
    /// says "en_GB". Reduce a code to family + region so installed
    /// voices group under the same key the catalog uses.
    static func canonicalLanguageCode(_ code: String) -> String {
        let components = code.split(whereSeparator: { $0 == "_" || $0 == "-" }).map(String.init)
        guard let family = components.first?.lowercased() else {
            return code
        }
        guard components.count > 1 else {
            return family
        }
        return "\(family)_\(components[1].uppercased())"
    }

    /// Groups installed voices by language for the main list.
    /// A downloaded voice groups under its catalog entry's
    /// language, found through the catalog key recorded at
    /// install time: some configs carry a stripped code with no
    /// region (es_ES-miro-high ships just "es"), which split
    /// Installed languages into "Spanish" plus "Spanish (Spain)".
    /// Imported voices, and downloads whose catalog entry is
    /// gone, fall back to the code in their own config.
    static func makeViewModel(installed: [FileManager.ModelPaths],
                              catalogVoices: [Voice] = []) -> MainViewModel {
        let sorted = installed.sorted(by: { model1, model2 in
            return model1.modelTitle < model2.modelTitle
        })
        let catalogLanguageByKey = Dictionary(
            catalogVoices.map { voice in
                (voice.key, canonicalLanguageCode(voice.language.code))
            },
            uniquingKeysWith: { first, _ in first })
        var byLanguage: [String: [FileManager.ModelPaths]] = [:]
        var ungrouped: [FileManager.ModelPaths] = []
        for model in sorted {
            if let catalogKey = model.catalogKey,
               let code = catalogLanguageByKey[catalogKey] {
                byLanguage[code, default: []].append(model)
            } else if let code = model.info?.language.code {
                byLanguage[canonicalLanguageCode(code), default: []].append(model)
            } else {
                ungrouped.append(model)
            }
        }
        let groups = byLanguage
            .map { MainViewModel.InstalledLanguage(code: $0.key, models: $0.value) }
            .sorted(by: { group1, group2 in
                return group1.code.localizedLanguageFromCode < group2.code.localizedLanguageFromCode
            })
        return MainViewModel(installedModels: sorted,
                             installedByLanguage: groups,
                             ungroupedInstalled: ungrouped)
    }

    func loadVoices() {
        Task {
            do {
                let voices = try await self.loader.loadVoices()
                self.catalogVoices = voices
                self.loader.checkForUpdates(voices: voices, installed: self.piper.installedVoices)
                self.languages = Dictionary(grouping: voices) { voice in
                    Self.canonicalLanguageCode(voice.language.code)
                }
                let codes = self.languages.keys
                    .sorted(by: { lang1, lang2 in
                        return lang1.localizedLanguageFromCode < lang2.localizedLanguageFromCode
                    })
                await MainActor.run {
                    self.updateCatalog(codes: codes, state: .loaded)
                }
            } catch {
                Log.error("Failed to load voices: \(error)")
                await MainActor.run {
                    self.updateCatalog(codes: [], state: .failed)
                }
            }
        }
    }

    private func updateCatalog(codes: [String], state: MainViewModel.CatalogState) {
        // Regroup installed voices now that the catalog is known:
        // the first grouping ran before it loaded and could only
        // use each config's own language code.
        var updated = Self.makeViewModel(installed: piper.installedVoices,
                                         catalogVoices: catalogVoices)
        updated.languageCodes = codes
        updated.catalogState = state
        viewModel = updated
    }

    /// Catalog voices of one language, without any installed-only
    /// rows. Kept separate from `voices(for:)` so the installed-only
    /// dedup below does not recurse through the merged list.
    func catalogVoices(for languageCode: String) -> [Voice] {
        return languages[languageCode]?
            .filter { voice in
                return voice.isSupported
            }
            .sorted(by: { voice1, voice2 in
                return voice1.name < voice2.name
            }) ?? []
    }

    /// The single list for one language: its catalog voices plus
    /// its installed-only voices, as synthetic `Voice` rows, sorted
    /// together by name (then quality, for voices sharing a name).
    /// The per-language view renders exactly this list, in one
    /// section, instead of a catalog section plus a separate
    /// installed-only section.
    func voices(for languageCode: String) -> [Voice] {
        return Self.mergedVoices(catalogVoices: catalogVoices(for: languageCode),
                                 installedOnly: installedOnlyModels(for: languageCode))
    }

    /// Merges catalog voices with already-deduped installed-only
    /// models, as a static helper so the merge and its sort order
    /// are testable without a `MainHostModel` instance.
    static func mergedVoices(catalogVoices: [Voice],
                             installedOnly: [FileManager.ModelPaths]) -> [Voice] {
        let installed = installedOnly.compactMap { model in
            model.info?.installedVoice(paths: model)
        }
        return (catalogVoices + installed).sorted(by: { voice1, voice2 in
            if voice1.name != voice2.name {
                return voice1.name < voice2.name
            }
            return voice1.quality < voice2.quality
        })
    }

    /// Maps an installed language group to the catalog key its voices
    /// list lives under: the canonical code when the catalog has it,
    /// else the catalog's only language with the same family (a config
    /// that ships just "uk" still finds "uk_UA").
    func resolvedLanguageCode(for code: String) -> String {
        Self.resolvedLanguageCode(for: code, catalogLanguageCodes: Set(languages.keys))
    }

    static func resolvedLanguageCode(for code: String,
                                     catalogLanguageCodes: Set<String>) -> String {
        let canonical = canonicalLanguageCode(code)
        if catalogLanguageCodes.contains(canonical) {
            return canonical
        }
        let family = canonical.split(separator: "_").first.map(String.init) ?? canonical
        let matches = catalogLanguageCodes.filter { key in
            return key.split(separator: "_").first.map(String.init) == family
        }
        return matches.count == 1 ? matches.first ?? canonical : canonical
    }

    /// Installed voices of one language that have no catalog row.
    /// Since #68 the per-language list only renders catalog voices,
    /// so an imported voice (a config whose name is not a catalog
    /// entry) counted in Installed languages but had no row to tap.
    /// These are exactly the voices the per-language list must also
    /// render, as installed-only rows to their detail screen.
    /// Voices without a parseable language stay ungrouped on the
    /// main screen, as before, and are not repeated here.
    func installedOnlyModels(for languageCode: String) -> [FileManager.ModelPaths] {
        Self.installedOnlyModels(for: languageCode,
                                 installed: piper.installedVoices,
                                 catalogVoices: catalogVoices(for: languageCode),
                                 catalogLanguageCodes: Set(languages.keys))
    }

    static func installedOnlyModels(for languageCode: String,
                                    installed: [FileManager.ModelPaths],
                                    catalogVoices: [Voice],
                                    catalogLanguageCodes: Set<String>) -> [FileManager.ModelPaths] {
        let matched = Set(catalogVoices.compactMap { voice in
            VoiceItemHostModel.installedPaths(for: voice, in: installed)
        })
        return installed.filter { model in
            guard let code = model.info?.language.code else {
                return false
            }
            guard resolvedLanguageCode(for: code,
                                       catalogLanguageCodes: catalogLanguageCodes) == languageCode else {
                return false
            }
            return !matched.contains(model)
        }.sorted(by: { model1, model2 in
            return model1.modelTitle < model2.modelTitle
        })
    }

    func installedPaths(for voice: Voice) -> FileManager.ModelPaths? {
        VoiceItemHostModel.installedPaths(for: voice, in: piper.installedVoices)
    }

    func searchResults(for query: String) -> [Voice] {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let foldedQuery = query.folding(options: options, locale: .current)
        guard !foldedQuery.isEmpty else {
            return []
        }
        return languages.values.flatMap { $0 }
            .filter { voice in
                return voice.isSupported
            }
            .filter { voice in
                if voice.name.folding(options: options, locale: .current).contains(foldedQuery) {
                    return true
                }
                let language = voice.language
                let candidates = [language.code,
                                  language.family,
                                  language.country,
                                  language.language,
                                  language.nameEnglish,
                                  language.nameNative,
                                  language.countryEnglish,
                                  language.code.localizedLanguageFromCode].compactMap { $0 }
                return candidates.contains { candidate in
                    return candidate.folding(options: options, locale: .current).contains(foldedQuery)
                }
            }
            .sorted(by: { voice1, voice2 in
                let language1 = voice1.language.code.localizedLanguageFromCode
                let language2 = voice2.language.code.localizedLanguageFromCode
                if language1 != language2 {
                    return language1 < language2
                }
                return voice1.name < voice2.name
            })
    }

    func connect() {
        Task {
#if DEBUG
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                Log.error("Error happened during waiting: \(error)")
            }
#endif
            await self.piper.audioUnit.connect()
        }
    }

    func selected(files: [URL]) {
        if files.count != 2 {
            Log.error("Wrong number of files selected: \(files.count)")
            return
        }

        let model = files.model
        let modelJSON = files.json

        guard let paths = FileManager.ModelPaths(model: model, json: modelJSON) else {
            Log.error("Failed to find model or model JSON file")
            return
        }

        Task { [weak self] in
            defer {
                paths.model.stopAccessingSecurityScopedResource()
                paths.json.stopAccessingSecurityScopedResource()
            }

            if paths.model.startAccessingSecurityScopedResource() != true {
                Log.error("Failed to access model")
                return
            }

            if paths.json.startAccessingSecurityScopedResource() != true {
                Log.error("Failed to access JSON")
                return
            }

            if (try? ModelInfo.create(from: paths.json)) == nil {
                Log.error("Failed to create ModelInfo from modelJSON")
                return
            }

            guard let self else {
                return
            }

            await self.piper.install(paths: paths)
            self.modelDidChange()
        }
    }
}

extension MainHostModel: ModelChangeDelegate {
    func modelDidChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var updated = Self.makeViewModel(installed: self.piper.installedVoices,
                                             catalogVoices: self.catalogVoices)
            updated.languageCodes = self.viewModel.languageCodes
            updated.catalogState = self.viewModel.catalogState
            self.viewModel = updated
            // An install or uninstall (an update is both) changes
            // which installed voices are stale.
            self.loader.checkForUpdates(voices: self.catalogVoices,
                                        installed: self.piper.installedVoices)
        }
    }
}
