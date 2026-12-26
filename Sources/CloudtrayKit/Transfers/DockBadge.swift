/// The number on the Dock icon: files still to be transferred, gone when everything is done.
public enum DockBadge {
    /// - Parameter hasUnseenFailure: a transfer failed while nobody was looking. Shown once nothing is running any more.
    public static func label(for jobs: [TransferJob], hasUnseenFailure: Bool) -> String? {
        // Deleting moves no files anywhere; its number would only be mistaken for a transfer.
        let remaining = jobs.filter { $0.direction != .delete }.reduce(0) { $0 + $1.remainingItems }
        if remaining > 9999 { return "\(remaining / 1000)K" }
        if remaining > 0 { return String(remaining) }
        return hasUnseenFailure ? "!" : nil
    }
}
