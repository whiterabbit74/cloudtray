import Foundation

/// Space occupied in a bucket or drive, and how much there is, as far as it is known.
public struct StorageUsage: Sendable, Hashable, Codable {
    public var used: Int64
    /// Nil when there is no limit or the service does not tell it.
    public var total: Int64?
    /// More is occupied than `used`: counting stopped early.
    public var isPartial: Bool

    public init(used: Int64, total: Int64? = nil, isPartial: Bool = false) {
        self.used = used
        self.total = total
        self.isPartial = isPartial
    }

    public var free: Int64? { total.map { max(0, $0 - used) } }
    /// 0...1, for a gauge.
    public var fraction: Double? { total.flatMap { $0 > 0 ? min(1, max(0, Double(used) / Double($0))) : nil } }
}

extension ObjectStorage {
    /// Adds up the sizes of the current objects, for services that report no usage. Every 1,000 objects take a request,
    /// which object storage bills, so counting stops after `maxPages`.
    public func measureUsage(of bucket: String, maxPages: Int) async throws -> StorageUsage {
        var used: Int64 = 0
        var token: ListToken?
        for _ in 0..<maxPages {
            try Task.checkCancellation()
            let page = try await listObjects(ListObjectsRequest(bucket: bucket, delimiter: nil, token: token))
            used = page.objects.reduce(used) { $0 &+ $1.size }
            token = page.nextToken
            if token == nil { return StorageUsage(used: used) }
        }
        return StorageUsage(used: used, isPartial: true)
    }
}
