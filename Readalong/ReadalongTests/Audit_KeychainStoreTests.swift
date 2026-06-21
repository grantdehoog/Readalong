import XCTest
@testable import Readalong

/// Audit pass — tests for the secure-credential surface: parsing the Alibaba Model Studio
/// "API key" CSV export (`ApiKeyStore.parseKeyCSV`) and the `ApiKeyStore.applyFromCSV` /
/// `clearKey` flow. `parseKeyCSV` is pure (no Keychain, no socket), so it's exercised directly
/// with crafted CSVs; the store-level tests run against `UserDefaults.standard` for the
/// non-secret base-URL handling only and clean up after themselves. We deliberately do NOT
/// write the real key to the live Keychain in tests.
final class Audit_KeychainCSVParseTests: XCTestCase {

    func testParsesApiKeyAndDashScopeEndpoint() throws {
        let csv = """
        id,374447
        apiKey,sk-ws-ABCDEF1234567890
        dashScope,https://ws-xxxx.ap-southeast-1.maas.aliyuncs.com/api/v1
        openAiCompatible,https://ws-xxxx.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1
        """
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-ABCDEF1234567890")
        XCTAssertEqual(parsed.baseURL, "https://ws-xxxx.ap-southeast-1.maas.aliyuncs.com/api/v1")
    }

    func testMissingApiKeyRejected() {
        // No apiKey row → nil so the caller can reject clearly (rather than store an empty key).
        let csv = "id,1\ndashScope,https://x.example.com/api/v1\n"
        XCTAssertNil(ApiKeyStore.parseKeyCSV(csv))
    }

    func testEmptyApiKeyValueRejected() {
        XCTAssertNil(ApiKeyStore.parseKeyCSV("apiKey,\n"))
        XCTAssertNil(ApiKeyStore.parseKeyCSV("apiKey,   \n"))   // whitespace-only trims to empty
    }

    func testDerivesDashScopeFromOpenAICompatibleWhenDashScopeMissing() throws {
        // Only the openAiCompatible row is present — derive …/api/v1 from the same host.
        let csv = "apiKey,sk-ws-KEY\nopenAiCompatible,https://ws-yyyy.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-KEY")
        XCTAssertEqual(parsed.baseURL, "https://ws-yyyy.ap-southeast-1.maas.aliyuncs.com/api/v1")
    }

    func testNoEndpointWhenOnlyKeyPresent() throws {
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV("apiKey,sk-ws-ONLYKEY\n"))
        XCTAssertEqual(parsed.key, "sk-ws-ONLYKEY")
        XCTAssertNil(parsed.baseURL, "with no dashScope/openAiCompatible the base URL stays nil (store keeps its default)")
    }

    func testCaseInsensitiveFieldNamesAndCRLF() throws {
        // Field names matched case-insensitively; CRLF newlines handled.
        let csv = "APIKEY,sk-ws-MIXEDCASE\r\nDashScope,https://h.example.com/api/v1\r\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-MIXEDCASE")
        XCTAssertEqual(parsed.baseURL, "https://h.example.com/api/v1")
    }

    func testQuotedValuesAreUnquoted() throws {
        let csv = "\"apiKey\",\"sk-ws-QUOTED\"\n\"dashScope\",\"https://h.example.com/api/v1\"\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-QUOTED")
        XCTAssertEqual(parsed.baseURL, "https://h.example.com/api/v1")
    }

    func testValueContainingCommaSplitsOnFirstCommaOnly() throws {
        // A description row with embedded commas must not break the apiKey row; URLs may also
        // carry commas in theory — only the FIRST comma separates field from value.
        let csv = "description,my key, exported on a, comma day\napiKey,sk-ws-COMMAS\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-COMMAS")
    }

    func testHeaderRowAndBlankLinesIgnored() throws {
        let csv = "field,value\n\n   \napiKey,sk-ws-WITHHEADER\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-WITHHEADER")
    }

    /// The parser must never put the key anywhere observable except its return value — guard that a
    /// secret-looking CSV doesn't leak into the description fields the parser ignores.
    func testUnknownRowsDoNotContaminateResult() throws {
        let csv = "workspaceName,Personal\napiKey,sk-ws-CLEAN\napiHost,https://host\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-CLEAN")
    }
}

/// Store-level checks that don't touch the real Keychain: the non-secret base-URL handling in
/// `applyFromCSV` / `clearKey`, plus normalization. These run on the main actor (the store is
/// `@MainActor`) against `UserDefaults.standard`, restoring the CSV-base key afterward.
@MainActor
final class Audit_ApiKeyStoreBaseURLTests: XCTestCase {
    private let csvBaseURLKey = "create.dashscope.csvBaseURL"
    private var savedCSVBase: Any?

    override func setUp() {
        super.setUp()
        savedCSVBase = UserDefaults.standard.object(forKey: csvBaseURLKey)
        UserDefaults.standard.removeObject(forKey: csvBaseURLKey)
    }
    override func tearDown() {
        if let v = savedCSVBase { UserDefaults.standard.set(v, forKey: csvBaseURLKey) }
        else { UserDefaults.standard.removeObject(forKey: csvBaseURLKey) }
        super.tearDown()
    }

    func testNormalizedBaseTrimsTrailingSlashes() {
        let store = ApiKeyStore()
        store.baseURL = "https://h.example.com/api/v1///"
        XCTAssertEqual(store.baseURL, "https://h.example.com/api/v1")
        // endpoint builders can append a leading-slash path cleanly
        XCTAssertEqual(store.ttsURL?.absoluteString,
                       "https://h.example.com/api/v1/services/aigc/multimodal-generation/generation")
    }

    func testApplyFromCSVPersistsWorkspaceEndpoint() {
        let store = ApiKeyStore()
        store.applyFromCSV(key: "sk-ws-TEST", baseURL: "https://ws-zzzz.example.com/api/v1/")
        XCTAssertEqual(store.baseURL, "https://ws-zzzz.example.com/api/v1")
        XCTAssertEqual(UserDefaults.standard.string(forKey: csvBaseURLKey),
                       "https://ws-zzzz.example.com/api/v1")
        // Clean the key back out of the Keychain so we don't leave a dummy credential behind.
        store.clearKey()
    }

    func testClearKeyRevertsToDefaultEndpoint() {
        let store = ApiKeyStore()
        store.applyFromCSV(key: "sk-ws-TEST2", baseURL: "https://ws-aaaa.example.com/api/v1")
        store.clearKey()
        XCTAssertEqual(store.baseURL, ApiKeyStore.defaultBaseURL)
        XCTAssertNil(UserDefaults.standard.string(forKey: csvBaseURLKey),
                     "clearing the key also drops the CSV-provided endpoint")
        XCTAssertFalse(store.isConfigured)
    }

    func testAuthHeadersIncludeBearerAndJSON() {
        let store = ApiKeyStore()
        let headers = store.authHeaders(json: true)
        XCTAssertEqual(headers["Content-Type"], "application/json")
        XCTAssertTrue(headers["Authorization"]?.hasPrefix("Bearer ") ?? false)
    }
}
