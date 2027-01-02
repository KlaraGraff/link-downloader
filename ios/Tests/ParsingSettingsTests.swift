import CoreKit
import XCTest
@testable import LinkDownloader

@MainActor
final class ParsingSettingsTests: XCTestCase {
    func testChoicesAreSaved() async {
        let store = UserDefaultsPreferencesStore.inMemory()
        let vm = SettingsViewModel(preferencesStore: store)
        await vm.load()
        XCTAssertEqual(vm.preferences.keepParsedMinutes, 1440)
        vm.preferences.keepParsedMinutes = 60
        vm.preferences.parseGapSeconds = 5
        XCTAssertFalse(vm.preferences.prefersNovelEPUB)
        vm.preferences.prefersNovelEPUB = true
        await vm.savePreferences()
        let saved = await store.load()
        XCTAssertEqual(saved.keepParsedMinutes, 60)
        XCTAssertEqual(saved.parseGapSeconds, 5)
        XCTAssertTrue(saved.prefersNovelEPUB)
        XCTAssertEqual(SettingsViewModel.keepParsedChoices.map(SettingsViewModel.keepParsedLabel),
                       ["不留", "5 分钟", "1 小时", "1 天（默认）", "3 天", "7 天"])
    }
}
