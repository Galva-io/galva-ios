//
//  SDKCoreCancelFlowTests.swift
//  GalvaTests
//
//  `CancelFlow.show` through SDKCore, on the iOS Simulator:
//    • whatever stops the sheet, the call returns `.couldNotBeShown` and one
//      page where the subscriber can cancel is opened
//    • the sign-in token goes to Galva and never to the log
//    • a second call while one runs doesn't open a second session
//    • a failure gives the display slot back to in-app messages
//    • only a Cancel Flow's page gets the Cancel Flow bridge methods
//
//  UIKit never finishes a presentation in the test runner (see
//  `InAppMessagePresentationTestSupport`), so a sheet that opens and closes
//  isn't covered here.
//

import Foundation
@_spi(GalvaIntegration) @testable import Galva
import XCTest
#if canImport(UIKit) && canImport(WebKit)
import UIKit
import WebKit

@MainActor
final class SDKCoreCancelFlowTests: XCTestCase {

    // MARK: - Falling back

    func test_show_beforeConfigure_opensTheStore() async {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let harness = await SDKHarness.make()
        defer { harness.cleanup() }
        let opened = await Self.recordOpenedURLs(in: harness)

        let outcome = await harness.core.showCancelFlow(in: nil, product: nil, signInToken: nil)

        XCTAssertEqual(outcome, .couldNotBeShown)
        XCTAssertEqual(opened.urls, [CancelFlowFallback.storeURL])
    }

    func test_show_whenTheSessionFails_opensTheStoreAndFreesTheDisplaySlot() async {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let harness = await SDKHarness.makeConfigured()
        defer { harness.cleanup() }
        let manager = await harness.installInAppMessaging()
        let opened = await Self.recordOpenedURLs(in: harness)
        // A server without the session API answers 404.
        URLProtocolStub.handler = { (URLProtocolStub.httpResponse(url: $0.url!, status: 404), Data()) }

        let outcome = await harness.core.showCancelFlow(in: nil, product: nil, signInToken: nil)

        XCTAssertEqual(outcome, .couldNotBeShown)
        XCTAssertEqual(opened.urls, [CancelFlowFallback.storeURL])
        let slot = await manager.displaySlot
        XCTAssertEqual(slot, .available, "in-app messages may be fetched again")
    }

    func test_show_whenTheSessionTakesTooLong_fallsBack() async {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let harness = await SDKHarness.makeConfigured()
        defer { harness.cleanup() }
        _ = await harness.installInAppMessaging()
        let opened = await Self.recordOpenedURLs(in: harness)
        await Self.setPrepareTimeout(0.2, in: harness)
        let blocker = DispatchSemaphore(value: 0)
        defer { blocker.signal() }
        URLProtocolStub.handler = { request in
            _ = blocker.wait(timeout: .now() + 20)
            return (URLProtocolStub.httpResponse(url: request.url!, status: 500), Data())
        }

        let start = Date()
        let outcome = await harness.core.showCancelFlow(in: nil, product: nil, signInToken: nil)

        XCTAssertEqual(outcome, .couldNotBeShown)
        XCTAssertEqual(opened.urls.count, 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 15, "must not wait for the request")
    }

    func test_show_whenTheSheetCannotBePresented_opensTheSessionsHostedPage() async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let harness = await SDKHarness.makeConfigured()
        defer { harness.cleanup() }
        _ = await harness.installInAppMessaging()
        let opened = await Self.recordOpenedURLs(in: harness)
        let hosted = "https://acme.ongalva.io/portal/cancel?s=1"
        URLProtocolStub.handler = try sessionHandler(hostedUrl: hosted)

        // The test runner has no window scene to present on.
        let outcome = await harness.core.showCancelFlow(in: nil, product: nil, signInToken: nil)

        XCTAssertEqual(outcome, .couldNotBeShown)
        XCTAssertEqual(opened.urls.map(\.absoluteString), [hosted])
    }

    // MARK: - Session

    func test_show_sendsTheSignInTokenToGalva_andNeverLogsIt() async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let logger = MessageRecordingLogger()
        let harness = await SDKHarness.make()
        defer { harness.cleanup() }
        await harness.configure(logger: logger)
        _ = await harness.installInAppMessaging(logger: logger)
        _ = await Self.recordOpenedURLs(in: harness)
        let bodies = RequestBodies()
        let respond = try sessionHandler(hostedUrl: nil)
        URLProtocolStub.handler = { request in
            bodies.record(request)
            return try respond(request)
        }

        _ = await harness.core.showCancelFlow(in: nil, product: "premium", signInToken: "secret-jwt")

        let sent = bodies.all.joined()
        XCTAssertTrue(sent.contains("secret-jwt"), sent)
        XCTAssertTrue(sent.contains("premium"), sent)
        XCTAssertFalse(logger.text.contains("secret-jwt"))
        XCTAssertFalse(logger.text.contains("session-token"))
        XCTAssertTrue(logger.text.contains("cancel flow not shown"), "the logger must have been listening")
        XCTAssertTrue(logger.text.contains(SDKConstants.portalSessionsPath), "to the request too")
    }

    func test_show_twiceAtOnce_opensOneSession_andBothGetItsOutcome() async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let harness = await SDKHarness.makeConfigured()
        defer { harness.cleanup() }
        _ = await harness.installInAppMessaging()
        let opened = await Self.recordOpenedURLs(in: harness)
        URLProtocolStub.handler = { (URLProtocolStub.httpResponse(url: $0.url!, status: 500), Data()) }

        async let first = harness.core.showCancelFlow(in: nil, product: nil, signInToken: nil)
        async let second = harness.core.showCancelFlow(in: nil, product: nil, signInToken: nil)
        let outcomes = await [first, second]

        XCTAssertEqual(outcomes, [.couldNotBeShown, .couldNotBeShown])
        XCTAssertEqual(opened.urls.count, 1, "a double tap opens one page")

        _ = await harness.core.showCancelFlow(in: nil, product: nil, signInToken: nil)
        XCTAssertEqual(opened.urls.count, 2, "a later call starts over")
    }

    // MARK: - Bridge

    func test_bridge_recordsThePagesOutcome() async throws {
        let sheet = CancelFlowSheet(session: try makeCancelFlowSession())
        let (bridge, harness) = await makeBridge(cancelFlow: sheet)
        defer { harness.cleanup() }

        guard case .failure(let error) = bridge.handleSetOutcome(payload: ["outcome": .string("nope")]) else {
            return XCTFail("an unknown outcome must be refused")
        }
        XCTAssertEqual(error.code, .invalidPayload)
        XCTAssertNil(sheet.reportedOutcome)

        guard case .success = bridge.handleSetOutcome(payload: ["outcome": .string("cancelled")]) else {
            return XCTFail("a known outcome must be accepted")
        }
        XCTAssertEqual(sheet.reportedOutcome, .cancelled)
    }

    func test_bridge_reportsProtocol1_1_toACancelFlowsPageOnly() async throws {
        let sheet = CancelFlowSheet(session: try makeCancelFlowSession())
        let (flowBridge, flowHarness) = await makeBridge(cancelFlow: sheet)
        defer { flowHarness.cleanup() }
        XCTAssertEqual(flowBridge.bridgeProtocol, "1.1")

        let (messageBridge, messageHarness) = await makeBridge(cancelFlow: nil)
        defer { messageHarness.cleanup() }
        XCTAssertEqual(messageBridge.bridgeProtocol, "1.0")
    }

    func test_bridge_refusesCancelFlowMethodsFromAMessagesPage() async {
        let (bridge, harness) = await makeBridge(cancelFlow: nil)
        defer { harness.cleanup() }
        let results = [
            bridge.handleSetOutcome(payload: ["outcome": .string("cancelled")]),
            await bridge.handleShowManageSubscriptions(),
        ]
        for result in results {
            guard case .failure(let error) = result else { return XCTFail("must be refused") }
            XCTAssertEqual(error.code, .unknownMethod)
        }
    }

    // MARK: - Helpers

    private func makeBridge(cancelFlow: CancelFlowSheet?) async -> (NativeBridge, SDKHarness) {
        let harness = await SDKHarness.makeConfigured()
        let manager = await harness.makeInAppMessageManager()
        let bridge = NativeBridge(
            messageId: cancelFlow?.id ?? "m",
            cancelFlow: cancelFlow,
            messageManager: manager,
            identity: harness.identity,
            storeKitPrefetcher: nil,
            logger: SilentLogger()
        )
        return (bridge, harness)
    }

    private func sessionHandler(hostedUrl: String?) throws -> URLProtocolStub.Handler {
        let session = try makeCancelFlowSessionBody(hostedUrl: hostedUrl)
        return { request in
            let url = request.url!
            let body = url.path == SDKConstants.portalSessionsPath ? session : Data("<html></html>".utf8)
            return (URLProtocolStub.httpResponse(url: url, status: 200), body)
        }
    }

    /// Record the pages opened outside the app instead of opening them, on a
    /// device with no App Store subscription.
    @GalvaActor
    private static func recordOpenedURLs(in harness: SDKHarness) async -> OpenedURLs {
        let opened = await OpenedURLs()
        harness.core.cancelFlowEnvironment = CancelFlowEnvironment(
            openURL: { opened.urls.append($0) },
            hasStoreSubscription: { false }
        )
        return opened
    }

    @GalvaActor
    private static func setPrepareTimeout(_ seconds: TimeInterval, in harness: SDKHarness) {
        harness.core.cancelFlowPrepareTimeout = seconds
    }
}

@MainActor
private final class OpenedURLs {
    var urls: [URL] = []
}

/// Request bodies, which URLSession hands a URLProtocol as a stream.
private final class RequestBodies: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String] = []

    var all: [String] { lock.withLock { bodies } }

    func record(_ request: URLRequest) {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                data.append(contentsOf: buffer[0..<count])
            }
        }
        lock.withLock { bodies.append(String(decoding: data, as: UTF8.self)) }
    }
}

/// Everything logged, as one string.
private final class MessageRecordingLogger: GalvaLogger, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    var text: String { lock.withLock { entries.joined(separator: "\n") } }

    func log(_ entry: Galva.LogEntry) {
        lock.withLock { entries.append(String(describing: entry)) }
    }
}
#endif
