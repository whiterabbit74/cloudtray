@testable import CcinnBucketKit
import Foundation
import Testing

@Suite("Dock badge")
struct DockBadgeTests {
    private func job(_ direction: TransferDirection, remaining: Int) -> TransferJob {
        var job = TransferJob(id: UUID(), title: "", subtitle: "", direction: direction, status: .running, totalBytes: 0,
                              transferredBytes: 0, totalItems: remaining, completedItems: 0, failures: [], bytesPerSecond: 0,
                              createdAt: Date())
        job.remainingItems = remaining
        return job
    }

    @Test("counts files left in all transfers, not deletions")
    func counts() {
        #expect(DockBadge.label(for: [job(.upload, remaining: 3), job(.download, remaining: 4), job(.delete, remaining: 50)],
                                hasUnseenFailure: true) == "7")
        #expect(DockBadge.label(for: [job(.upload, remaining: 9999)], hasUnseenFailure: false) == "9999")
        #expect(DockBadge.label(for: [job(.upload, remaining: 12_345)], hasUnseenFailure: false) == "12K")
    }

    @Test("disappears when nothing is left; an unseen failure leaves a mark")
    func idle() {
        #expect(DockBadge.label(for: [job(.upload, remaining: 0)], hasUnseenFailure: false) == nil)
        #expect(DockBadge.label(for: [], hasUnseenFailure: true) == "!")
    }
}
