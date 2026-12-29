import Foundation
import Testing
@testable import HoldPadCore

@Suite struct HoldPadPreferencesTests {
    @Test func betaPreferencesMigrateWithoutOptingIntoMedia() throws {
        let suite = "HoldPadPreferencesTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let oldRecord = """
        {"activation":"leftCommand","volume":{"enabled":true,"width":0.21,"sensitivity":2.75,"reversed":true},
         "brightness":{"enabled":false,"width":0.09,"sensitivity":0.75,"reversed":false}}
        """
        store.set(Data(oldRecord.utf8), forKey: HoldPadPreferences.storageKey)
        var prefs = HoldPadPreferences.load(from: store)
        #expect(prefs.activation == .leftCommand)
        #expect(prefs.volume.width == 0.21 && prefs.volume.sensitivity == 2.75 && prefs.volume.reversed)
        #expect(!prefs.brightness.enabled && prefs.brightness.width == 0.09 && prefs.brightness.sensitivity == 0.75)
        #expect(!prefs.media.enabled && prefs.geometry.topBand == 0.15)
        prefs.media.enabled = true
        prefs.media.height = 0.24
        prefs.media.next = false
        try prefs.save(to: store)
        #expect(HoldPadPreferences.load(from: store) == prefs)
        #expect(prefs.geometry.topBand == 0.24)
    }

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
