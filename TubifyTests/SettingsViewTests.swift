import XCTest
@testable import Tubify

final class SettingsViewTests: XCTestCase {
    func testDownloadCommandValidationRejectsEmptyCommand() {
        XCTAssertEqual(validateDownloadCommand("  \n\t"), .empty)
    }

    func testDownloadCommandValidationRequiresYouTubeURLPlaceholder() {
        XCTAssertEqual(
            validateDownloadCommand("yt-dlp --format best"),
            .missingYouTubeURLPlaceholder
        )
    }

    func testDownloadCommandValidationAcceptsYouTubeURLPlaceholder() {
        XCTAssertEqual(
            validateDownloadCommand("yt-dlp --format best $youtubeUrl"),
            .valid
        )
    }
}

final class AppAppearanceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = temporaryDefaultsSuite("AppAppearanceTests")
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testSavedAppearanceFollowsSystemWhenNothingStored() {
        XCTAssertEqual(AppAppearance.saved(in: defaults), .system)
    }

    /// 以字面值寫入，固定已發佈的保存格式；改動 key 或 raw value 會讓使用者更新後失去原本的選擇。
    func testSavedAppearanceReadsStoredValue() {
        for (stored, expected) in [("system", AppAppearance.system), ("light", .light), ("dark", .dark)] {
            defaults.set(stored, forKey: "appearance")
            XCTAssertEqual(AppAppearance.saved(in: defaults), expected)
        }
    }

    func testSavedAppearanceFollowsSystemWhenStoredValueIsUnknown() {
        defaults.set("sepia", forKey: "appearance")
        XCTAssertEqual(AppAppearance.saved(in: defaults), .system)
    }

    func testNSAppearanceMatchesSelection() {
        XCTAssertNil(AppAppearance.system.nsAppearance)
        XCTAssertEqual(AppAppearance.light.nsAppearance?.name, .aqua)
        XCTAssertEqual(AppAppearance.dark.nsAppearance?.name, .darkAqua)
    }

    /// 先套用深色再改回跟隨系統，確認固定外觀不會殘留；結束時還原測試行程原本的外觀。
    @MainActor
    func testApplyToApplicationSetsAndClearsFixedAppearance() {
        let original = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = original }

        AppAppearance.dark.applyToApplication()
        XCTAssertEqual(NSApplication.shared.appearance?.name, .darkAqua)

        AppAppearance.system.applyToApplication()
        XCTAssertNil(NSApplication.shared.appearance)
    }

    /// 必須在 willFinishLaunching 套用：等視窗出現後才套用，啟動瞬間會先閃過系統外觀。
    @MainActor
    func testAppDelegateAppliesSavedAppearanceBeforeLaunchFinishes() {
        var applyCount = 0
        let delegate = AppDelegate(
            initializeNotificationService: {},
            applySavedAppearance: { applyCount += 1 }
        )

        delegate.applicationWillFinishLaunching(
            Notification(name: NSApplication.willFinishLaunchingNotification)
        )

        XCTAssertEqual(applyCount, 1)
    }
}
