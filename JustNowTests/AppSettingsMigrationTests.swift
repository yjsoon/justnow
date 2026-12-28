import XCTest
@testable import JustNow

final class AppSettingsMigrationTests: XCTestCase {
    func testReducedDiskWritesDefaultsOnWhenPreferenceIsMissing() {
        let defaults = makeDefaults()

        XCTAssertEqual(
            HistoryStorageMode.launchDefault(defaults: defaults),
            .hybridRAM(byteCap: RecentDetailMemoryLimit.defaultValue.byteCount)
        )
        XCTAssertTrue(AppStorageDefault.reducedDiskWritesEnabled)
    }

    func testReducedDiskWritesPreservesExplicitOptOut() {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppStorageKey.reducedDiskWritesEnabled)

        XCTAssertEqual(HistoryStorageMode.launchDefault(defaults: defaults), .allDisk)
    }

    func testReducedDiskWritesDefaultsOnWhenPreferenceIsMalformed() {
        let malformedValues: [Any] = ["garbage", Data([0]), -1, 2]

        for value in malformedValues {
            let defaults = makeDefaults()
            defaults.set(value, forKey: AppStorageKey.reducedDiskWritesEnabled)

            XCTAssertEqual(
                HistoryStorageMode.launchDefault(defaults: defaults),
                .hybridRAM(byteCap: RecentDetailMemoryLimit.defaultValue.byteCount)
            )
        }
    }

    func testReducedDiskWritesResolvesEverySupportedMemoryLimit() {
        for limit in RecentDetailMemoryLimit.allCases {
            let defaults = makeDefaults()
            defaults.set(true, forKey: AppStorageKey.reducedDiskWritesEnabled)
            defaults.set(limit.rawValue, forKey: AppStorageKey.recentDetailMemoryMiB)

            XCTAssertEqual(
                HistoryStorageMode.launchDefault(defaults: defaults),
                .hybridRAM(byteCap: limit.byteCount)
            )
        }
    }

    func testReducedDiskWritesSanitisesMissingAndCorruptMemoryLimits() {
        for rawValue in [0, -1, 257, Int.max] {
            let defaults = makeDefaults()
            defaults.set(true, forKey: AppStorageKey.reducedDiskWritesEnabled)
            if rawValue != 0 {
                defaults.set(rawValue, forKey: AppStorageKey.recentDetailMemoryMiB)
            }

            XCTAssertEqual(
                HistoryStorageMode.launchDefault(defaults: defaults),
                .hybridRAM(byteCap: RecentDetailMemoryLimit.defaultValue.byteCount)
            )
        }
    }

    func testExistingInstallReceivesLegacyDefaultsWhenValuesWereNeverStored() {
        let defaults = makeDefaults()

        AppSettingsMigration.migrateIfNeeded(defaults: defaults, existingInstall: true)

        XCTAssertEqual(defaults.double(forKey: AppStorageKey.captureInterval), 0.5)
        XCTAssertEqual(defaults.double(forKey: AppStorageKey.recentTimelineWindowSeconds), 300)
        XCTAssertEqual(defaults.integer(forKey: AppStorageKey.settingsMigrationVersion), 2)
    }

    func testExistingInstallKeepsExplicitValues() {
        let defaults = makeDefaults()
        defaults.set(2.0, forKey: AppStorageKey.captureInterval)
        defaults.set(600.0, forKey: AppStorageKey.recentTimelineWindowSeconds)

        AppSettingsMigration.migrateIfNeeded(defaults: defaults, existingInstall: true)

        XCTAssertEqual(defaults.double(forKey: AppStorageKey.captureInterval), 2)
        XCTAssertEqual(defaults.double(forKey: AppStorageKey.recentTimelineWindowSeconds), 600)
    }

    func testNewInstallKeepsNewDefaultsUnstored() {
        let defaults = makeDefaults()

        AppSettingsMigration.migrateIfNeeded(defaults: defaults, existingInstall: false)

        XCTAssertNil(defaults.object(forKey: AppStorageKey.captureInterval))
        XCTAssertNil(defaults.object(forKey: AppStorageKey.recentTimelineWindowSeconds))
        XCTAssertEqual(defaults.integer(forKey: AppStorageKey.settingsMigrationVersion), 2)
    }

    func testMigrationOnlyRunsOnce() {
        let defaults = makeDefaults()
        AppSettingsMigration.migrateIfNeeded(defaults: defaults, existingInstall: false)

        AppSettingsMigration.migrateIfNeeded(defaults: defaults, existingInstall: true)

        XCTAssertNil(defaults.object(forKey: AppStorageKey.captureInterval))
        XCTAssertNil(defaults.object(forKey: AppStorageKey.recentTimelineWindowSeconds))
    }

    // MARK: - Mode

    func testExistingInstallKeepsRewindingWithoutBeingAsked() {
        let defaults = makeDefaults()

        AppSettingsMigration.migrateIfNeeded(defaults: defaults, existingInstall: true)

        XCTAssertEqual(AppMode.stored(in: defaults), .rewind)
    }

    func testInstallAlreadyMigratedOnceGainsRewindWithoutLegacyDefaults() {
        let defaults = makeDefaults()
        defaults.set(1, forKey: AppStorageKey.settingsMigrationVersion)

        AppSettingsMigration.migrateIfNeeded(defaults: defaults, existingInstall: true)

        XCTAssertEqual(AppMode.stored(in: defaults), .rewind)
        XCTAssertNil(defaults.object(forKey: AppStorageKey.captureInterval))
        XCTAssertNil(defaults.object(forKey: AppStorageKey.recentTimelineWindowSeconds))
    }

    func testExistingInstallWithWatchAlreadyOnRunsBoth() {
        let defaults = makeDefaults()
        defaults.set(true, forKey: WatchSettings.Key.isEnabled)

        AppSettingsMigration.migrateIfNeeded(defaults: defaults, existingInstall: true)

        XCTAssertEqual(AppMode.stored(in: defaults), .both)
    }

    func testNewInstallHasNoModeUntilOneIsChosenEvenAfterRelaunching() {
        let defaults = makeDefaults()
        AppSettingsMigration.migrateIfNeeded(defaults: defaults, existingInstall: false)
        XCTAssertNil(AppMode.stored(in: defaults))

        // Quitting at the first-launch question leaves preferences behind, so
        // the second launch looks like an existing install. It must still ask.
        AppSettingsMigration.migrateIfNeeded(defaults: defaults, existingInstall: true)

        XCTAssertNil(AppMode.stored(in: defaults))
    }

    func testEachModeIsRestoredAsChosen() {
        for mode in AppMode.allCases {
            let defaults = makeDefaults()

            mode.store(in: defaults)

            XCTAssertEqual(AppMode.stored(in: defaults), mode)
            XCTAssertEqual(WatchSettings.load(from: defaults, protected: WatchProtectedSettings()).isEnabled, mode != .rewind)
        }
    }

    func testBothSwitchesOffReadsAsRewind() {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppStorageKey.rewindEnabled)
        defaults.set(false, forKey: WatchSettings.Key.isEnabled)

        XCTAssertEqual(AppMode.stored(in: defaults), .rewind)
    }

    func testExistingInstallDetectionUsesPreferencesOrStorage() {
        XCTAssertFalse(
            AppSettingsMigration.isExistingInstall(
                persistentDomain: nil,
                storageDirectoryExists: false
            )
        )
        XCTAssertFalse(
            AppSettingsMigration.isExistingInstall(
                persistentDomain: [:],
                storageDirectoryExists: false
            )
        )
        XCTAssertTrue(
            AppSettingsMigration.isExistingInstall(
                persistentDomain: ["existingPreference": true],
                storageDirectoryExists: false
            )
        )
        XCTAssertTrue(
            AppSettingsMigration.isExistingInstall(
                persistentDomain: nil,
                storageDirectoryExists: true
            )
        )
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "AppSettingsMigrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }
}
