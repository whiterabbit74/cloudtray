import Foundation

/// What a service offers beyond plain reading and writing. The app shows an action only when its feature is present and
/// never asks which service it talks to; a new difference between services becomes a new feature here.
public struct StorageFeatures: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Object versions and delete markers can be listed, restored and deleted.
    public static let versions = StorageFeatures(rawValue: 1 << 0)
    /// Versioning, lifecycle, CORS, policy, ACL, encryption and unfinished uploads of a bucket.
    public static let bucketSettings = StorageFeatures(rawValue: 1 << 1)
    /// Buckets can be created and deleted.
    public static let bucketManagement = StorageFeatures(rawValue: 1 << 2)
    /// Temporary signed links.
    public static let presignedLinks = StorageFeatures(rawValue: 1 << 3)
    /// HTTP headers, user metadata, tags and storage classes can be read and changed.
    public static let objectMetadata = StorageFeatures(rawValue: 1 << 4)
    /// Folders are real: moving, renaming and deleting one is a single request (`moveObject`, a key ending in `/`).
    public static let nativeFolders = StorageFeatures(rawValue: 1 << 5)
    /// Deleted items go to the service's trash and can be restored there.
    public static let trash = StorageFeatures(rawValue: 1 << 6)
    /// Items have a page on the service's website (`webURL`).
    public static let webLinks = StorageFeatures(rawValue: 1 << 7)
    /// A file is uploaded in one request, streamed from disk (`putFile`); there are no parts to resume from.
    public static let wholeFileUploads = StorageFeatures(rawValue: 1 << 8)

    /// Object storage as S3 defines it.
    public static let objectStore: StorageFeatures = [.versions, .bucketSettings, .bucketManagement, .presignedLinks, .objectMetadata]
    /// A cloud drive with real folders.
    public static let drive: StorageFeatures = [.nativeFolders, .trash]
}

/// Static facts about a service, so the UI can adapt without knowing which backend is used.
public struct StorageCapabilities: Sendable, Hashable {
    public var features: StorageFeatures
    /// Scheme of copyable addresses such as `s3://bucket/key` (`nil`: the service has none).
    public var uriScheme: String?
    public var storageClasses: [String]
    public var defaultStorageClass: String
    /// Largest object a single server-side copy can handle (larger copies use multipart copy).
    public var maxSingleCopySize: Int64
    /// Longest presigned-URL lifetime, in seconds.
    public var maxPresignExpiry: Int
    /// Parts of one upload that may be sent at the same time (1: strictly in order).
    public var maxPartConcurrency: Int

    public init(features: StorageFeatures, uriScheme: String? = nil, storageClasses: [String] = [], defaultStorageClass: String = "",
                maxSingleCopySize: Int64 = .max, maxPresignExpiry: Int = 0, maxPartConcurrency: Int = .max) {
        self.features = features
        self.uriScheme = uriScheme
        self.storageClasses = storageClasses
        self.defaultStorageClass = defaultStorageClass
        self.maxSingleCopySize = maxSingleCopySize
        self.maxPresignExpiry = maxPresignExpiry
        self.maxPartConcurrency = max(1, maxPartConcurrency)
    }

    public func supports(_ feature: StorageFeatures) -> Bool { features.contains(feature) }
}

/// The parts an upload will be sent in, for services that must know the size before the first byte.
public struct UploadLayout: Sendable, Hashable {
    public var totalSize: Int64
    public var partSize: Int64

    public init(totalSize: Int64, partSize: Int64) {
        self.totalSize = totalSize
        self.partSize = partSize
    }
}

/// Service-neutral bucket and object operations. Every service implements this protocol in `Providers/<Name>` and is
/// wrapped by `ReadOnlyStorage` for read-only accounts.
///
/// A key is a path below a bucket (or drive); a key ending in `/` is a folder. Operations that only some services have are
/// announced in `capabilities.features` and have a default implementation that fails with `.notSupported`.
public protocol ObjectStorage: Sendable {
    var capabilities: StorageCapabilities { get }
    var isReadOnly: Bool { get }

    // Buckets
    func listBuckets() async throws -> [BucketInfo]
    func createBucket(_ name: String, region: String?) async throws
    func deleteBucket(_ name: String) async throws
    func bucketLocation(_ bucket: String) async throws -> String?
    func headBucket(_ bucket: String) async throws
    /// What is wrong with a name for a new bucket (empty when it is fine).
    func bucketNameProblems(_ name: String) -> [String]
    /// The bucket's region as far as it is known without a request.
    func knownRegion(of bucket: String) -> String?
    /// Occupied and available space as the service reports it; nil when it has no such figure (object storage, shared drives).
    func usage(of bucket: String) async throws -> StorageUsage?

    // Listing
    func listObjects(_ request: ListObjectsRequest) async throws -> ListPage
    func listObjectVersions(_ request: VersionListRequest) async throws -> VersionPage
    func listMultipartUploads(bucket: String, prefix: String, keyMarker: String?, uploadIDMarker: String?) async throws -> MultipartUploadsPage

    // Objects
    func headObject(bucket: String, key: String, versionID: String?) async throws -> ObjectMetadata
    /// Bounded in-memory GET (previews). Ranged when `range` is given; fails beyond `maxBytes`.
    func getObject(bucket: String, key: String, versionID: String?, range: ByteRange?, maxBytes: Int) async throws -> ObjectData
    /// Streams the body (or a range of it) into an open file descriptor at `fileOffset`.
    func downloadObject(bucket: String, key: String, versionID: String?, range: ByteRange?, ifMatch: String?,
                        descriptor: Int32, fileOffset: Int64, progress: TransferProgressHandler?) async throws -> ObjectMetadata
    func putObject(bucket: String, key: String, body: Data, options: ObjectWriteOptions,
                   progress: TransferProgressHandler?) async throws -> PutResult
    /// Uploads a whole local file (`.wholeFileUploads`).
    func putFile(bucket: String, key: String, file: URL, options: ObjectWriteOptions, progress: TransferProgressHandler?) async throws -> PutResult
    func deleteObject(bucket: String, key: String, versionID: String?) async throws
    /// Deletes up to 1,000 objects in one request; keys that cannot be expressed in XML are deleted individually.
    func deleteObjects(bucket: String, objects: [ObjectReference]) async throws -> DeleteResult
    /// Replaces a file at the destination, but never a folder.
    func copyObject(_ request: CopyObjectRequest) async throws -> PutResult
    /// Moves or renames an item in place (`.nativeFolders`); never replaces an existing destination.
    func moveObject(_ request: CopyObjectRequest) async throws
    func getObjectTags(bucket: String, key: String, versionID: String?) async throws -> [ObjectTag]
    func putObjectTags(bucket: String, key: String, versionID: String?, tags: [ObjectTag]) async throws

    // Multipart
    /// - Parameter layout: known for uploads of local files; `nil` when the parts are not planned yet.
    func createMultipartUpload(bucket: String, key: String, options: ObjectWriteOptions, layout: UploadLayout?) async throws -> String
    func uploadPart(bucket: String, key: String, uploadID: String, partNumber: Int, body: Data,
                    progress: TransferProgressHandler?) async throws -> UploadedPart
    func uploadPartCopy(bucket: String, key: String, uploadID: String, partNumber: Int, sourceBucket: String,
                        sourceKey: String, sourceVersionID: String?, range: ByteRange) async throws -> UploadedPart
    func completeMultipartUpload(bucket: String, key: String, uploadID: String, parts: [UploadedPart]) async throws -> PutResult
    func abortMultipartUpload(bucket: String, key: String, uploadID: String) async throws
    func listParts(bucket: String, key: String, uploadID: String) async throws -> [UploadedPart]

    // Bucket settings
    func bucketSetting(_ kind: BucketSettingKind, bucket: String) async throws -> BucketSettingDocument
    func versioningStatus(bucket: String) async throws -> VersioningStatus
    func setVersioning(bucket: String, enabled: Bool) async throws

    // Sharing
    func presignedURL(bucket: String, key: String, versionID: String?, method: String, expires: Int,
                      responseContentDisposition: String?) async throws -> URL
    /// The item's page on the service's website (`.webLinks`).
    func webURL(bucket: String, key: String) async throws -> URL
}

extension ObjectStorage {
    public var isReadOnly: Bool { false }

    public func createMultipartUpload(bucket: String, key: String, options: ObjectWriteOptions) async throws -> String {
        try await createMultipartUpload(bucket: bucket, key: key, options: options, layout: nil)
    }

    // Defaults of the operations that only some services have.
    public func createBucket(_ name: String, region: String?) async throws { throw StorageError.notSupported }
    public func deleteBucket(_ name: String) async throws { throw StorageError.notSupported }
    public func bucketLocation(_ bucket: String) async throws -> String? { nil }
    public func bucketNameProblems(_ name: String) -> [String] { [] }
    public func knownRegion(of bucket: String) -> String? { nil }
    public func usage(of bucket: String) async throws -> StorageUsage? { nil }
    public func listObjectVersions(_ request: VersionListRequest) async throws -> VersionPage { throw StorageError.notSupported }
    public func listMultipartUploads(bucket: String, prefix: String, keyMarker: String?, uploadIDMarker: String?) async throws -> MultipartUploadsPage {
        throw StorageError.notSupported
    }
    public func putFile(bucket: String, key: String, file: URL, options: ObjectWriteOptions, progress: TransferProgressHandler?) async throws -> PutResult {
        throw StorageError.notSupported
    }
    public func moveObject(_ request: CopyObjectRequest) async throws { throw StorageError.notSupported }
    public func getObjectTags(bucket: String, key: String, versionID: String?) async throws -> [ObjectTag] { [] }
    public func putObjectTags(bucket: String, key: String, versionID: String?, tags: [ObjectTag]) async throws { throw StorageError.notSupported }
    public func uploadPartCopy(bucket: String, key: String, uploadID: String, partNumber: Int, sourceBucket: String,
                               sourceKey: String, sourceVersionID: String?, range: ByteRange) async throws -> UploadedPart {
        throw StorageError.notSupported
    }
    public func bucketSetting(_ kind: BucketSettingKind, bucket: String) async throws -> BucketSettingDocument { throw StorageError.notSupported }
    public func versioningStatus(bucket: String) async throws -> VersioningStatus { .unversioned }
    public func setVersioning(bucket: String, enabled: Bool) async throws { throw StorageError.notSupported }
    public func presignedURL(bucket: String, key: String, versionID: String?, method: String, expires: Int,
                             responseContentDisposition: String?) async throws -> URL { throw StorageError.notSupported }
    public func webURL(bucket: String, key: String) async throws -> URL { throw StorageError.notSupported }
}

/// Decorator that refuses every mutating operation before any request is sent.
public struct ReadOnlyStorage: ObjectStorage {
    public let base: any ObjectStorage

    public init(_ base: any ObjectStorage) {
        self.base = base
    }

    public var capabilities: StorageCapabilities { base.capabilities }
    public var isReadOnly: Bool { true }

    public func listBuckets() async throws -> [BucketInfo] { try await base.listBuckets() }
    public func createBucket(_ name: String, region: String?) async throws { throw StorageError.readOnly }
    public func deleteBucket(_ name: String) async throws { throw StorageError.readOnly }
    public func bucketLocation(_ bucket: String) async throws -> String? { try await base.bucketLocation(bucket) }
    public func headBucket(_ bucket: String) async throws { try await base.headBucket(bucket) }
    public func bucketNameProblems(_ name: String) -> [String] { base.bucketNameProblems(name) }
    public func knownRegion(of bucket: String) -> String? { base.knownRegion(of: bucket) }
    public func usage(of bucket: String) async throws -> StorageUsage? { try await base.usage(of: bucket) }

    public func listObjects(_ request: ListObjectsRequest) async throws -> ListPage { try await base.listObjects(request) }
    public func listObjectVersions(_ request: VersionListRequest) async throws -> VersionPage { try await base.listObjectVersions(request) }
    public func listMultipartUploads(bucket: String, prefix: String, keyMarker: String?, uploadIDMarker: String?) async throws -> MultipartUploadsPage {
        try await base.listMultipartUploads(bucket: bucket, prefix: prefix, keyMarker: keyMarker, uploadIDMarker: uploadIDMarker)
    }

    public func headObject(bucket: String, key: String, versionID: String?) async throws -> ObjectMetadata {
        try await base.headObject(bucket: bucket, key: key, versionID: versionID)
    }

    public func getObject(bucket: String, key: String, versionID: String?, range: ByteRange?, maxBytes: Int) async throws -> ObjectData {
        try await base.getObject(bucket: bucket, key: key, versionID: versionID, range: range, maxBytes: maxBytes)
    }

    public func downloadObject(bucket: String, key: String, versionID: String?, range: ByteRange?, ifMatch: String?,
                               descriptor: Int32, fileOffset: Int64, progress: TransferProgressHandler?) async throws -> ObjectMetadata {
        try await base.downloadObject(bucket: bucket, key: key, versionID: versionID, range: range, ifMatch: ifMatch,
                                      descriptor: descriptor, fileOffset: fileOffset, progress: progress)
    }

    public func putObject(bucket: String, key: String, body: Data, options: ObjectWriteOptions,
                          progress: TransferProgressHandler?) async throws -> PutResult { throw StorageError.readOnly }
    public func putFile(bucket: String, key: String, file: URL, options: ObjectWriteOptions, progress: TransferProgressHandler?) async throws -> PutResult {
        throw StorageError.readOnly
    }
    public func deleteObject(bucket: String, key: String, versionID: String?) async throws { throw StorageError.readOnly }
    public func deleteObjects(bucket: String, objects: [ObjectReference]) async throws -> DeleteResult { throw StorageError.readOnly }
    public func copyObject(_ request: CopyObjectRequest) async throws -> PutResult { throw StorageError.readOnly }
    public func moveObject(_ request: CopyObjectRequest) async throws { throw StorageError.readOnly }
    public func getObjectTags(bucket: String, key: String, versionID: String?) async throws -> [ObjectTag] {
        try await base.getObjectTags(bucket: bucket, key: key, versionID: versionID)
    }
    public func putObjectTags(bucket: String, key: String, versionID: String?, tags: [ObjectTag]) async throws { throw StorageError.readOnly }

    public func createMultipartUpload(bucket: String, key: String, options: ObjectWriteOptions, layout: UploadLayout?) async throws -> String {
        throw StorageError.readOnly
    }
    public func uploadPart(bucket: String, key: String, uploadID: String, partNumber: Int, body: Data,
                           progress: TransferProgressHandler?) async throws -> UploadedPart { throw StorageError.readOnly }
    public func uploadPartCopy(bucket: String, key: String, uploadID: String, partNumber: Int, sourceBucket: String,
                               sourceKey: String, sourceVersionID: String?, range: ByteRange) async throws -> UploadedPart { throw StorageError.readOnly }
    public func completeMultipartUpload(bucket: String, key: String, uploadID: String, parts: [UploadedPart]) async throws -> PutResult {
        throw StorageError.readOnly
    }
    public func abortMultipartUpload(bucket: String, key: String, uploadID: String) async throws { throw StorageError.readOnly }
    public func listParts(bucket: String, key: String, uploadID: String) async throws -> [UploadedPart] {
        try await base.listParts(bucket: bucket, key: key, uploadID: uploadID)
    }

    public func bucketSetting(_ kind: BucketSettingKind, bucket: String) async throws -> BucketSettingDocument {
        try await base.bucketSetting(kind, bucket: bucket)
    }
    public func versioningStatus(bucket: String) async throws -> VersioningStatus { try await base.versioningStatus(bucket: bucket) }
    public func setVersioning(bucket: String, enabled: Bool) async throws { throw StorageError.readOnly }

    public func presignedURL(bucket: String, key: String, versionID: String?, method: String, expires: Int,
                             responseContentDisposition: String?) async throws -> URL {
        guard method.uppercased() == "GET" || method.uppercased() == "HEAD" else { throw StorageError.readOnly }
        return try await base.presignedURL(bucket: bucket, key: key, versionID: versionID, method: method, expires: expires,
                                           responseContentDisposition: responseContentDisposition)
    }
    public func webURL(bucket: String, key: String) async throws -> URL { try await base.webURL(bucket: bucket, key: key) }
}
