import XCTest
@testable import Burrow

/// Guards the bundled `CleanRules.json`, which is hand-merged from Mole.
final class CleanCatalogIntegrityTests: XCTestCase {

    private var categories: [CleanCategory]!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let url = try XCTUnwrap(
            Bundle(for: type(of: self)).url(forResource: "CleanRules", withExtension: "json")
                ?? Bundle.main.url(forResource: "CleanRules", withExtension: "json")
        )
        categories = try RuleEngine.loadCatalog(from: url).categories
    }

    private var paths: [String] {
        categories.flatMap(\.rules).compactMap(\.path)
    }

    func testCategoryIdsAreUnique() {
        let ids = categories.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count)
    }

    func testEveryCategoryHasRules() {
        for category in categories {
            XCTAssertFalse(category.rules.isEmpty, category.id)
        }
    }

    func testRulesStayOutOfUserDataAndSystemStores() {
        let forbidden = [
            "/Mobile Documents", "/Library/Messages", "/Library/Keychains", "/Library/Mail/",
            "/Library/Accounts", "/Library/Calendars", "/Library/Preferences", "/AddressBook",
            "/Library/Suggestions", "/Saved Application State",
        ]
        for path in paths {
            for fragment in forbidden {
                XCTAssertFalse(path.contains(fragment), path)
            }
        }
    }

    func testRulesNeverTargetAWholeAppDataRoot() {
        let roots = ["~/Library/Caches", "~/Library/Application Support", "~/Library/Containers", "~/.cache", "~"]
        for path in paths {
            XCTAssertFalse(roots.contains(path), path)
            XCTAssertFalse(roots.contains { path == $0 + "/*" }, path)
        }
    }

    // Mole sync 2026-12: paths Mole stopped cleaning because they hold
    // sign-in state or user data.
    func testRulesLeaveSignInTokensAndCompletionsAlone() throws {
        XCTAssertFalse(paths.contains { $0.hasPrefix("~/.aws/cli/cache") }, "AWS SSO / assumed-role credentials")
        XCTAssertFalse(paths.contains("~/.kube/cache"), "kube credential plugins keep tokens beside the cache")
        let tools = try XCTUnwrap(categories.first { $0.id == "developer.tool_caches" })
        if paths.contains("~/.oh-my-zsh/cache") {
            XCTAssertTrue(tools.exclude?.contains("~/.oh-my-zsh/cache/completions") == true,
                          "completions/ is on fpath; removing it breaks Tab in open shells")
        }
    }

    func testSpotifyIsOptInBecauseItCanHoldOfflineSongs() throws {
        let spotify = try XCTUnwrap(categories.first { $0.id == "app.spotify" })
        XCTAssertFalse(spotify.defaultEnabled)
        XCTAssertEqual(spotify.risk, .high)
    }
}
