//
//  CancelFlowSheet.swift
//  Galva
//
//  One Cancel Flow on screen: the session its page renders, the outcome the
//  page reports, and whoever awaits the sheet closing.
//
//  The page reports its outcome as soon as it's known, not when the sheet
//  closes, since the subscriber can swipe the sheet away at any time. The
//  last one reported before the sheet closes is the call's result.
//

import Foundation

@MainActor
final class CancelFlowSheet {

    let session: CancelFlowSession

    var id: String { session.sessionId }

    /// The last outcome the page reported.
    private(set) var reportedOutcome: CancelFlow.Outcome?

    /// The page didn't load, crashed, or never became ready.
    private(set) var pageFailed = false

    private var result: CancelFlow.Outcome?
    private var waiters: [CheckedContinuation<CancelFlow.Outcome, Never>] = []

    init(session: CancelFlowSession) {
        self.session = session
    }

    func report(_ outcome: CancelFlow.Outcome) {
        reportedOutcome = outcome
    }

    func markPageFailed() {
        pageFailed = true
    }

    /// The sheet left the screen, however that happened. A page that failed
    /// before reporting anything leaves the subscriber where they started,
    /// so it counts as not shown and the fallback runs. Idempotent.
    func sheetDidClose() {
        guard result == nil else { return }
        let result = reportedOutcome ?? (pageFailed ? .couldNotBeShown : .closed)
        self.result = result
        let waiters = self.waiters
        self.waiters = []
        for waiter in waiters { waiter.resume(returning: result) }
    }

    /// The outcome, once the sheet has closed.
    func waitUntilClosed() async -> CancelFlow.Outcome {
        if let result { return result }
        return await withCheckedContinuation { waiters.append($0) }
    }
}
