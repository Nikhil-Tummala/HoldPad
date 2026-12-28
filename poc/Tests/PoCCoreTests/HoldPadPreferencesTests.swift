import Foundation
import Testing
@testable import PoCCore

@Suite struct HoldPadPreferencesTests {
    @Test func persistsIndependentEdgeSettingsAndSideAwareModifier() throws {
        let suite = "HoldPadPreferencesTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        var prefs = HoldPadPreferences()
        prefs.activation = .leftOption
        prefs.brightness.width = 0.22
        prefs.brightness.sensitivity = 2.8
        prefs.brightness.reversed = true
        prefs.volume.enabled = false
        prefs.volume.width = 0.08
        prefs.volume.sensitivity = 0.6
        try prefs.save(to: store)

        let reopened = HoldPadPreferences.load(from: store)
        #expect(reopened == prefs)
        #expect(reopened.activation.key == .leftOption)
        #expect(reopened.enabledSliders == [.brightness])
        #expect(reopened.geometry.zone(x: 0.20, y: 0.5) == .left)
        #expect(reopened.geometry.zone(x: 0.88, y: 0.5) == .center)
        #expect(reopened.geometry.zone(x: 0.97, y: 0.5) == .right)
    }

    @Test func invalidValuesAreClampedAndCorruptStorageHasSafeDefaults() throws {
        let suite = "HoldPadPreferencesTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        store.set(Data("not preferences".utf8), forKey: HoldPadPreferences.storageKey)
        #expect(HoldPadPreferences.load(from: store) == HoldPadPreferences())
        var prefs = HoldPadPreferences()
        prefs.volume.width = -1
        prefs.brightness.width = 1
        prefs.volume.sensitivity = .infinity
        prefs.brightness.sensitivity = 0
        try prefs.save(to: store)
        let loaded = HoldPadPreferences.load(from: store)
        #expect(loaded.geometry.isValid)
        #expect(loaded.volume.width == HoldPadPreferences.Edge.widthRange.lowerBound)
        #expect(loaded.brightness.width == HoldPadPreferences.Edge.widthRange.upperBound)
        #expect(loaded.volume.sensitivity == 1.5)
        #expect(loaded.brightness.sensitivity == HoldPadPreferences.Edge.sensitivityRange.lowerBound)
    }
}
