import XCTest
@testable import Burrow

final class AppLeftoversCatalogTests: XCTestCase {

    private func loadBundledCatalog() throws -> AppLeftoversCatalog {
        let url = try XCTUnwrap(
            Bundle(for: type(of: self)).url(forResource: "AppLeftovers", withExtension: "json")
                ?? Bundle.main.url(forResource: "AppLeftovers", withExtension: "json"),
            "AppLeftovers.json must be in the app bundle"
        )
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(AppLeftoversCatalog.self, from: data)
    }

    // MARK: - Top-level shape

    func testBundledCatalogDecodes() throws {
        let catalog = try loadBundledCatalog()
        XCTAssertEqual(catalog.schemaVersion, 2)
        XCTAssertEqual(catalog.userPaths.count, 38)
        XCTAssertEqual(catalog.systemPaths.count, 19)
    }

    // MARK: - vendorOverrides _doc filtering

    func testVendorOverridesFiltersUnderscoreKeys() throws {
        let catalog = try loadBundledCatalog()
        XCTAssertEqual(
            catalog.vendorOverrides.count, 7,
            "expected 7 real vendors after _doc filter (Adobe, Microsoft, JetBrains, Chrome, Firefox, Spotify, Docker)"
        )
        XCTAssertNil(catalog.vendorOverrides["_doc"], "_doc must not appear")
        XCTAssertNil(catalog.vendorOverrides["_documentation"], "_documentation must not appear")
    }

    func testVendorOverridesContainExpectedVendors() throws {
        let catalog = try loadBundledCatalog()
        for key in ["com.adobe.", "com.microsoft.", "com.jetbrains.",
                    "com.google.Chrome", "org.mozilla.firefox",
                    "com.spotify.client", "com.docker."] {
            XCTAssertNotNil(catalog.vendorOverrides[key], "missing vendor key \(key)")
        }
    }

    func testAdobeVendorEntryShape() throws {
        let catalog = try loadBundledCatalog()
        let adobe = try XCTUnwrap(catalog.vendorOverrides["com.adobe."])
        XCTAssertEqual(adobe.displayName, "Adobe")
        XCTAssertGreaterThanOrEqual(adobe.paths.count, 4)
        XCTAssertNotNil(adobe.warning, "Adobe entry has the shared-resource warning")
    }

    // MARK: - Pattern enums

    func testAllMatchTypesAppearInCatalog() throws {
        let catalog = try loadBundledCatalog()
        let allPatterns = catalog.userPaths + catalog.systemPaths +
            catalog.vendorOverrides.values.flatMap(\.paths)
        let matchTypes = Set(allPatterns.map(\.matchType))
        XCTAssertEqual(matchTypes,
                       [.exact, .prefix, .containsBundleId, .glob, .nestedName],
                       "every matchType from the schema docs should appear in v2")
    }

    func testAllRiskValuesAppearInCatalog() throws {
        let catalog = try loadBundledCatalog()
        let allPatterns = catalog.userPaths + catalog.systemPaths +
            catalog.vendorOverrides.values.flatMap(\.paths)
        let risks = Set(allPatterns.map(\.risk))
        XCTAssertEqual(risks, [.safe, .caution, .highValue])
    }

    // MARK: - Config blocks

    func testIgnoreAppsAndDetectionBlocksLoad() throws {
        let catalog = try loadBundledCatalog()
        XCTAssertFalse(catalog.ignoreApps.patterns.isEmpty)
        XCTAssertTrue(catalog.ignoreApps.patterns.contains("com.apple.*"))
        XCTAssertFalse(catalog.homebrewDetection.caskroomPrefixes.isEmpty)
        XCTAssertEqual(catalog.macAppStoreDetection.receiptPath, "Contents/_MASReceipt/receipt")
    }

    // MARK: - Round-trip resilience

    func testEncodeDecodeRoundTripPreservesData() throws {
        let original = try loadBundledCatalog()
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AppLeftoversCatalog.self, from: encoded)
        XCTAssertEqual(decoded.schemaVersion, original.schemaVersion)
        XCTAssertEqual(decoded.userPaths.count, original.userPaths.count)
        XCTAssertEqual(decoded.systemPaths.count, original.systemPaths.count)
        XCTAssertEqual(Set(decoded.vendorOverrides.keys), Set(original.vendorOverrides.keys))
    }

    // MARK: - personalData

    func testBundledCatalogListsPersonalData() throws {
        let catalog = try loadBundledCatalog()
        let paths = catalog.personalData.map(\.path)
        for expected in ["~/Library/Caches/com.spotify.client", "~/Library/Caches/com.raycast.macos",
                         "~/Library/Caches/MullvadBrowser", "~/Library/Caches/Buzz",
                         "~/Library/Application Support/Spotify/PersistentCache"] {
            XCTAssertTrue(paths.contains(expected), expected)
        }
    }

    func testCatalogWithoutPersonalDataStillDecodes() throws {
        let catalog = try loadBundledCatalog()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(catalog)) as? [String: Any])
        json.removeValue(forKey: "personalData")
        let older = try JSONDecoder().decode(
            AppLeftoversCatalog.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(older.personalData, [])
    }

    func testPersonalDataTurnsAMatchHighValue() {
        let generic = LeftoverPattern(path: "~/Library/Caches/{bundleId}", risk: .safe, category: "cache",
                                      description: "App cache")
        let data = [AppLeftoversCatalog.PersonalDataPath(path: "~/Library/Caches/com.raycast.macos",
                                                         description: "Raycast clipboard history images")]
        let home = NSHomeDirectory()
        func risk(_ path: String) -> LeftoverPattern.Risk {
            AppScanner.protectingPersonalData(generic, at: URL(fileURLWithPath: home + path), data).risk
        }
        XCTAssertEqual(risk("/Library/Caches/com.raycast.macos"), .highValue, "the path itself")
        XCTAssertEqual(risk("/Library/Caches/com.raycast.macos/clipboard"), .highValue, "inside it")
        XCTAssertEqual(risk("/Library/Caches"), .highValue, "a folder containing it")
        XCTAssertEqual(risk("/Library/Caches/com.raycast.macos2"), .safe, "a sibling with a longer name")
        XCTAssertEqual(risk("/Library/Caches/com.other.app"), .safe)
        XCTAssertEqual(risk("/Library/Caches/COM.Raycast.MacOS"), .highValue, "the disk ignores case")
        XCTAssertEqual(
            AppScanner.protectingPersonalData(generic, at: URL(fileURLWithPath: home + "/Library/Caches/com.raycast.macos"), data).description,
            "Raycast clipboard history images")
    }
}
