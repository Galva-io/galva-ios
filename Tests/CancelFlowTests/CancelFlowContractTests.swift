//
//  CancelFlowContractTests.swift
//  GalvaTests
//
//  The Cancel Flow's wire contracts and pure decisions:
//    • what the session request carries, and what it leaves out
//    • which `setOutcome` payloads the page may send
//    • which page the fallback opens
//    • the outcome a closed sheet leaves
//    • message pages keep bridge protocol 1.0
//

import Foundation
@testable import Galva
import XCTest

final class CancelFlowContractTests: XCTestCase {

    // MARK: - Session request

    func test_sessionRequest_carriesTheAppsProofAndContext() throws {
        let json = try encode(CancelFlowSessionRequest(
            product: "premium",
            signInToken: "jwt",
            anonymousId: "anon",
            endUserId: "user_42",
            storefrontCountryCode: "USA",
            locale: "en_US"
        ))
        XCTAssertEqual(json, [
            "entryFlow": .string("cancel"),
            "product": .string("premium"),
            "signInToken": .string("jwt"),
            "anonymousId": .string("anon"),
            "endUserId": .string("user_42"),
            "devicePlatform": .string("ios"),
            "inApp": .bool(true),
            "storefrontCountryCode": .string("USA"),
            "locale": .string("en_US"),
            "bridgeProtocolVersion": .string("1.1"),
        ])
    }

    func test_sessionRequest_leavesOutWhatTheAppDidNotPass() throws {
        let json = try encode(CancelFlowSessionRequest(
            product: "",
            signInToken: "",
            anonymousId: "anon",
            endUserId: nil,
            storefrontCountryCode: nil,
            locale: "en_US"
        ))
        for key in ["product", "signInToken", "endUserId", "storefrontCountryCode"] {
            XCTAssertNil(json[key], "\(key) must be absent, not empty")
        }
    }

    func test_messagePages_stayOnBridgeProtocol1_0() {
        // Published pages declare "1.0", which the server reads as 1.0.x:
        // a higher version here leaves messages without a page.
        XCTAssertEqual(SDKConstants.bridgeProtocolVersion, "1.0")
    }

    // MARK: - setOutcome

    func test_setOutcome_readsEveryOutcomeThePageMayReport() {
        XCTAssertEqual(outcome(["outcome": .string("cancelled")]), .cancelled)
        XCTAssertEqual(outcome(["outcome": .string("handedToStore")]), .handedToStore)
        XCTAssertEqual(outcome(["outcome": .string("closed")]), .closed)
        XCTAssertEqual(
            outcome(["outcome": .string("stayed"), "treatment": .string("switch-plan")]),
            .stayed(.switchPlan)
        )
    }

    func test_setOutcome_keepsATreatmentThisVersionDoesNotKnow() {
        XCTAssertEqual(
            outcome(["outcome": .string("stayed"), "treatment": .string("extension")]),
            .stayed(.init(rawValue: "extension"))
        )
    }

    func test_setOutcome_rejectsAnythingElse() {
        XCTAssertNil(outcome(nil))
        XCTAssertNil(outcome([:]))
        XCTAssertNil(outcome(["outcome": .bool(true)]))
        XCTAssertNil(outcome(["outcome": .string("saved")]))
        XCTAssertNil(outcome(["outcome": .string("stayed")]), "stayed says which treatment")
        XCTAssertNil(outcome(["outcome": .string("couldNotBeShown")]), "only the SDK reports that")
    }

    // MARK: - Fallback

    func test_fallback_withASession_followsTheServer() throws {
        let web = try makeCancelFlowSession(hostedUrl: "https://acme.ongalva.io/portal/cancel?s=1")
        XCTAssertEqual(
            fallback(session: web, hasStoreSubscription: true),
            "https://acme.ongalva.io/portal/cancel?s=1"
        )
        let store = try makeCancelFlowSession(hostedUrl: nil)
        XCTAssertEqual(
            fallback(session: store, portal: "https://acme.ongalva.io/portal"),
            CancelFlowFallback.storeURL.absoluteString
        )
    }

    func test_fallback_withoutASession_goesByTheDevice() {
        XCTAssertEqual(
            fallback(hasStoreSubscription: true, portal: "https://acme.ongalva.io/portal"),
            CancelFlowFallback.storeURL.absoluteString
        )
        XCTAssertEqual(
            fallback(portal: "https://acme.ongalva.io/portal", storefront: "USA"),
            "https://acme.ongalva.io/portal?inApp=true&storefront=USA"
        )
        XCTAssertEqual(fallback(), CancelFlowFallback.storeURL.absoluteString)
    }

    func test_fallback_opensWebPagesOnly() throws {
        for address in ["javascript:alert(1)", "http://acme.ongalva.io", "myapp://x", "https://", ""] {
            XCTAssertEqual(
                fallback(session: try makeCancelFlowSession(hostedUrl: address)),
                CancelFlowFallback.storeURL.absoluteString, address
            )
            XCTAssertEqual(fallback(portal: address), CancelFlowFallback.storeURL.absoluteString, address)
        }
    }

    // MARK: - Outcome of a closed sheet

    @MainActor
    func test_closedSheet_returnsTheLastReportedOutcome() async throws {
        let sheet = CancelFlowSheet(session: try makeCancelFlowSession())
        sheet.report(.handedToStore)
        sheet.report(.stayed(.pause))
        sheet.sheetDidClose()
        let outcome = await sheet.waitUntilClosed()
        XCTAssertEqual(outcome, .stayed(.pause))
    }

    @MainActor
    func test_closedSheet_withNothingReported_isClosed() async throws {
        let sheet = CancelFlowSheet(session: try makeCancelFlowSession())
        let waiter = Task { await sheet.waitUntilClosed() }
        await Task.yield()
        sheet.sheetDidClose()
        sheet.report(.cancelled) // too late
        sheet.sheetDidClose()
        let outcome = await waiter.value
        XCTAssertEqual(outcome, .closed)
    }

    @MainActor
    func test_failedPage_couldNotBeShown_unlessItReportedAnOutcomeFirst() async throws {
        let failed = CancelFlowSheet(session: try makeCancelFlowSession())
        failed.markPageFailed()
        failed.sheetDidClose()
        let failedOutcome = await failed.waitUntilClosed()
        XCTAssertEqual(failedOutcome, .couldNotBeShown)

        let done = CancelFlowSheet(session: try makeCancelFlowSession())
        done.report(.cancelled)
        done.markPageFailed()
        done.sheetDidClose()
        let doneOutcome = await done.waitUntilClosed()
        XCTAssertEqual(doneOutcome, .cancelled, "the cancellation happened; the crash after it doesn't undo it")
    }

    // MARK: - Hosted portal address from /sdk/initialize

    func test_initializationData_keepsTheHostedPortalThroughTheCache() throws {
        let wire = #"{"webviewVersions":["1.0.0"],"batchCollection":{"flushSize":10,"flushIntervalMs":1000},"hostedPortalUrl":"https://acme.ongalva.io/portal"}"#
        let decoded = try JSONDecoder().decode(InitializationData.self, from: Data(wire.utf8))
        XCTAssertEqual(decoded.hostedPortalUrl, "https://acme.ongalva.io/portal")
        let cached = try JSONDecoder().decode(InitializationData.self, from: JSONEncoder().encode(decoded))
        XCTAssertEqual(cached, decoded)
    }

    // MARK: - Helpers

    private func outcome(_ payload: [String: AnyJSONValue]?) -> CancelFlow.Outcome? {
        CancelFlow.Outcome(bridgePayload: payload)
    }

    private func fallback(
        session: CancelFlowSession? = nil,
        hasStoreSubscription: Bool = false,
        portal: String? = nil,
        storefront: String? = nil
    ) -> String {
        CancelFlowFallback.url(
            session: session,
            hasStoreSubscription: hasStoreSubscription,
            hostedPortalURL: portal,
            storefrontCountryCode: storefront
        ).absoluteString
    }

    private func encode(_ request: CancelFlowSessionRequest) throws -> [String: AnyJSONValue] {
        try JSONDecoder().decode([String: AnyJSONValue].self, from: JSONEncoder().encode(request))
    }
}

/// A session as the server returns it.
func makeCancelFlowSession(hostedUrl: String? = nil) throws -> CancelFlowSession {
    try JSONDecoder().decode(CancelFlowSessionResponse.self, from: makeCancelFlowSessionBody(hostedUrl: hostedUrl)).data
}

/// The body of a `POST /v1/portal/sessions` answer.
func makeCancelFlowSessionBody(hostedUrl: String? = nil) throws -> Data {
    var session: [String: Any] = [
        "sessionId": "ps_1",
        "sessionToken": "session-token",
        "webviewVersion": "1.0.0",
        "payload": ["type": "cancel-flow"],
    ]
    session["hostedUrl"] = hostedUrl
    return try JSONSerialization.data(withJSONObject: ["data": session])
}
