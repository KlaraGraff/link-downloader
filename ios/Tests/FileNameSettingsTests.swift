import CoreKit
import XCTest
@testable import LinkDownloader

@MainActor
final class FileNameSettingsTests: XCTestCase {
    func testRuleIsSavedAndTheOldFormatIsNil() async {
        let store = UserDefaultsPreferencesStore.inMemory()
        let vm = SettingsViewModel(preferencesStore: store)
        await vm.load()
        XCTAssertEqual(vm.fileNaming, .legacy)
        vm.fileNaming = FileNaming([.author, .title])
        await vm.savePreferences()

        let again = SettingsViewModel(preferencesStore: store)
        await again.load()
        XCTAssertEqual(again.fileNaming, FileNaming([.author, .title]))
        again.fileNaming = .legacy
        XCTAssertNil(again.preferences.fileNaming)
    }
}
