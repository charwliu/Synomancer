import Foundation

@MainActor
enum OpenAIServiceTests {
    static func configurationTests() throws {
        let suite = "Synomancer.ServiceTest." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(true, forKey: "openAIEnabled")
        preferences.set("https://api.fixture.invalid/v1", forKey: "openAIBaseURL")
        preferences.set(" shared-model \nshared-model\n", forKey: "openAIModels")
        preferences.set(false, forKey: "openAIUseResponses")
        preferences.set(true, forKey: "openAISendTemperature")
        let base = try OpenAIConfiguration.normalizedBaseURL("https://api.fixture.invalid/v1")
        let legacyAccount = OpenAIConfiguration.keychainAccount(for: base)
        var keys = [legacyAccount: "legacy-fixture-credential"]
        var writes = 0, deletes: [String] = []
        let state = OpenAISettingsState(preferences: preferences, readKey: { keys[$0] ?? "" },
            writeKey: { key, account in keys[account] = key; writes += 1 }, deleteKeys: { id in
                deletes.append(id)
                keys = keys.filter { !$0.key.hasPrefix("openai.service." + id + ".") }
            })
        state.load()
        precondition(state.services.count == 1)
        let legacy = state.services[0]
        precondition(legacy.id == OpenAIService.legacyID && legacy.apiKey == "legacy-fixture-credential")
        precondition(legacy.profile.modelIDs == ["shared-model"] && !legacy.profile.useResponses && legacy.profile.sendTemperature)
        precondition(legacy.profile.modelName("shared-model") == "openai:shared-model")
        try state.apply()
        precondition(preferences.object(forKey: "openAIEnabled") == nil && preferences.object(forKey: "openAIBaseURL") == nil)
        precondition(writes == 0 && keys[legacyAccount] == "legacy-fixture-credential")
        state.add(); state.add()
        let a = state.services[1], b = state.services[2]
        a.profile.name = "Service A"; b.profile.name = "Service B"
        for editor in [a, b] {
            editor.setBaseURL(base.absoluteString)
            precondition(editor.apiKey.isEmpty, "New services must not inherit any other key")
            editor.profile.enabled = true
            editor.profile.models = "shared-model\nvendor/model:revision"
        }
        a.apiKey = "service-a-fixture-credential"; b.apiKey = "service-b-fixture-credential"
        a.profile.useResponses = false; b.profile.sendTemperature = true
        let aAccount = OpenAIConfiguration.keychainAccount(serviceID: a.id, baseURL: base)
        let bAccount = OpenAIConfiguration.keychainAccount(serviceID: b.id, baseURL: base)
        precondition(aAccount != bAccount && aAccount != legacyAccount)
        try state.apply()
        precondition(writes == 2 && keys[aAccount] == a.apiKey && keys[bAccount] == b.apiKey)
        let saved = preferences.data(forKey: OpenAIServices.preferencesKey)!
        let json = String(decoding: saved, as: UTF8.self)
        for key in keys.values { precondition(!json.contains(key)) }
        precondition(!json.lowercased().contains("apikey"))
        for editor in [a, b] {
            let config = try OpenAIConfiguration.load(serviceID: editor.id, in: preferences, readKey: { keys[$0] ?? "" })
            precondition(config.apiKey == editor.apiKey && config.baseURL == base)
            precondition(config.useResponses == editor.profile.useResponses && config.sendTemperature == editor.profile.sendTemperature)
        }
        a.profile.name = "Renamed A"
        try state.apply()
        precondition(a.id != b.id && a.profile.modelName("shared-model") != b.profile.modelName("shared-model"))
        precondition(writes == 2)
        a.setBaseURL("https://other.fixture.invalid/v1")
        precondition(a.apiKey.isEmpty && b.apiKey == "service-b-fixture-credential")
        a.apiKey = "unsaved-fixture-credential"
        a.setBaseURL(base.absoluteString)
        precondition(a.apiKey == "service-a-fixture-credential")
        let beforeInvalid = preferences.data(forKey: OpenAIServices.preferencesKey)
        a.apiKey = "replacement-fixture-credential"
        b.setBaseURL("https://api.fixture.invalid/v1?token=fixture-only")
        do { try state.apply(); preconditionFailure("Invalid profile published") } catch { }
        precondition(writes == 2 && preferences.data(forKey: OpenAIServices.preferencesKey) == beforeInvalid)
        b.setBaseURL(base.absoluteString)
        b.profile.name = "renamed a"
        do { try state.apply(); preconditionFailure("Ambiguous service names accepted") } catch { }
        precondition(writes == 2)
        b.profile.name = "Service B"
        a.apiKey = "service-a-fixture-credential"
        b.profile.enabled = false
        try state.apply()
        var reads = 0
        do {
            _ = try OpenAIConfiguration.load(serviceID: b.id, in: preferences, readKey: { _ in reads += 1; return "fixture-key" })
            preconditionFailure("Disabled service accepted")
        } catch { precondition(error.localizedDescription.contains("disabled") && reads == 0) }
        state.remove(a.id)
        try state.apply()
        precondition(deletes == [a.id] && keys[aAccount] == nil && keys[bAccount] == "service-b-fixture-credential")
        do {
            _ = try OpenAIConfiguration.load(serviceID: a.id, in: preferences, readKey: { _ in reads += 1; return "fixture-key" })
            preconditionFailure("Removed service fell back")
        } catch { precondition(error.localizedDescription.contains("removed") && reads == 0) }
        let reopened = OpenAISettingsState(preferences: preferences, readKey: { keys[$0] ?? "" }, writeKey: { _, _ in preconditionFailure("Read rewrote key") }, deleteKeys: { _ in preconditionFailure("Read deleted key") })
        reopened.load()
        precondition(reopened.services.count == 2 && reopened.services[1].id == b.id)
        precondition(reopened.services[1].apiKey == "service-b-fixture-credential")
        // A corrupt registry is an error, never a reason to silently use old defaults.
        let corrupt = Data("not a services list".utf8)
        preferences.set(corrupt, forKey: OpenAIServices.preferencesKey)
        preferences.set(true, forKey: "openAIEnabled")
        let invalid = OpenAISettingsState(preferences: preferences, readKey: { _ in preconditionFailure("Corrupt registry read a key") }, writeKey: { _, _ in preconditionFailure("Corrupt registry wrote a key") }, deleteKeys: { _ in preconditionFailure("Corrupt registry deleted a key") })
        invalid.load()
        precondition(invalid.loadError != nil && invalid.add() == nil)
        do { try invalid.apply(); preconditionFailure("Corrupt registry replaced") } catch { }
        precondition(preferences.data(forKey: OpenAIServices.preferencesKey) == corrupt)
        try automaticApplyTests()
        try deferredURLTests()
        try confirmedGenerationEndpointTests()
        print("PASS: multi-service migration/reload, same-URL independent keys, renames, invalid/duplicate drafts, disable/remove without fallback, no credentials in preferences")
    }

    private static func automaticApplyTests() throws {
        let suite = "Synomancer.AutomaticApplyTest." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        var writes = 0
        var deleted: [String] = []
        let state = OpenAISettingsState(preferences: preferences, readKey: { _ in "" },
            writeKey: { _, _ in writes += 1 }, deleteKeys: { deleted.append($0) })
        state.load()
        let original = state.services[0]
        let newID = state.add()!
        let added = state.services[1]
        let inserted = try state.applyChanges(to: newID)
        precondition(inserted)

        original.editBaseURL("https://fixture.invalid/v1?invalid=1")
        added.profile.name = "Auto-applied"
        added.apiKey = "fixture-only"
        let edited = try state.applyChanges(to: newID)
        let unchanged = try state.applyChanges(to: newID)
        let saved = try OpenAIServices.load(in: preferences)
        precondition(edited && !unchanged && writes == 1)
        precondition(saved[0].baseURL == OpenAIConfiguration.officialBaseURL.absoluteString)
        precondition(saved[1].name == "Auto-applied")
        do {
            _ = try state.applyChanges(to: original.id)
            preconditionFailure("An invalid endpoint was automatically applied")
        } catch {}
        try state.removeAndApply(newID)
        let remaining = try OpenAIServices.load(in: preferences)
        precondition(deleted == [newID] && remaining.map(\.id) == [original.id])
        print("PASS: automatic settings applied valid services independently, skipped unchanged values and removed credentials")
    }

    private static func confirmedGenerationEndpointTests() throws {
        let suite = "Synomancer.TitleEndpointTest." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let base = URL(string: "https://original.fixture.invalid/v1")!
        var service = OpenAIService(baseURL: base.absoluteString, enabled: true)
        try OpenAIServices.save([service], in: preferences)
        let confirmed = base.appendingPathComponent("responses")
        let accepted = try OpenAIConfiguration.load(serviceID: service.id, in: preferences,
                                                     expectedGenerationEndpoint: confirmed, readKey: { _ in "" })
        precondition(accepted.generationEndpoint == confirmed)

        func checkRejected() throws {
            try OpenAIServices.save([service], in: preferences)
            var keyReads = 0
            do {
                _ = try OpenAIConfiguration.load(serviceID: service.id, in: preferences, expectedGenerationEndpoint: confirmed,
                                                 readKey: { _ in keyReads += 1; return "" })
                preconditionFailure("A changed generation endpoint reused the existing confirmation")
            } catch {
                precondition(keyReads == 0)
            }
        }

        service.useResponses = false
        try checkRejected()
        service.useResponses = true
        service.baseURL = "https://changed.fixture.invalid/v1"
        try checkRejected()
        print("PASS: approved generation URL matched, protocol and host edits were rejected before credential lookup")
    }

    private static func deferredURLTests() throws {
        let originalURL = "https://first.fixture.invalid/v1"
        let destinationURL = "https://second.fixture.invalid/v1"
        let profile = OpenAIService(name: "Editing fixture", baseURL: originalURL, enabled: true)
        let original = OpenAIConfiguration.keychainAccount(serviceID: profile.id, baseURL: try OpenAIConfiguration.normalizedBaseURL(originalURL))
        let destination = OpenAIConfiguration.keychainAccount(serviceID: profile.id, baseURL: try OpenAIConfiguration.normalizedBaseURL(destinationURL))
        var reads = 0, writes = 0
        let editor = OpenAIServiceSettingsState(profile: profile, readKey: { account in
            reads += 1
            return account == original ? "first-fixture-key" : account == destination ? "second-fixture-key" : ""
        }, writeKey: { _, _ in writes += 1 })
        precondition(reads == 1 && editor.apiKey == "first-fixture-key")
        for partial in ["h", "https://s", "https://second.fixture.invalid", destinationURL] {
            editor.editBaseURL(partial)
            precondition(editor.apiKey.isEmpty && reads == 1 && writes == 0)
        }
        precondition(editor.profile.baseURL == destinationURL)
        editor.finishBaseURLEditing()
        precondition(reads == 2 && editor.apiKey == "second-fixture-key")
        editor.finishBaseURLEditing()
        precondition(reads == 2)
        editor.editBaseURL(originalURL)
        editor.apiKey = "new-fixture-key"
        editor.finishBaseURLEditing()
        precondition(reads == 2 && editor.apiKey == "new-fixture-key")
        try editor.validateKey()
        try editor.saveKey()
        precondition(writes == 1)
        editor.editBaseURL(destinationURL)
        try editor.validateKey() // Save/fetch must finish editing even if focus did not change.
        precondition(reads == 3 && editor.apiKey == "second-fixture-key")
        editor.editBaseURL("https://second.fixture.invalid/v1?token=fixture-value")
        editor.finishBaseURLEditing()
        do { try editor.validateKey(); preconditionFailure("Invalid URL accepted") } catch { }
        precondition(reads == 3 && writes == 1 && editor.apiKey.isEmpty)
        print("PASS: Base URL typing preserves drafts, clears the old key without Keychain reads, loads once on blur/save and preserves a newly entered destination key")
    }

}
