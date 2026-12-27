import Foundation
import StorageKit

/// Amazon S3, S3-compatible services and Alibaba Cloud OSS.
extension ProviderDescriptor {
    static func objectStore(_ displayName: String, symbolName: String, _ preset: AccessKeyPreset) -> ProviderDescriptor {
        ProviderDescriptor(displayName: displayName, symbolName: symbolName, signIn: .accessKeys(preset)) { account, credentials, _ in
            ObjectStorageClient(configuration: try account.storageConfiguration(), credentials: credentials, transport: URLSessionTransport())
        }
    }

    static let amazonS3 = objectStore("Amazon S3", symbolName: "shippingbox", AccessKeyPreset(
        requiresEndpoint: false, endpointPlaceholder: "Derived from the region (optional override)", defaultAddressing: .virtualHosted,
        suggestedRegions: ["us-east-1", "us-east-2", "us-west-1", "us-west-2", "ca-central-1", "eu-west-1", "eu-west-2", "eu-west-3", "eu-central-1",
                           "eu-north-1", "ap-southeast-1", "ap-southeast-2", "ap-southeast-5", "ap-northeast-1", "ap-northeast-2", "ap-south-1",
                           "sa-east-1", "me-south-1", "af-south-1", "cn-north-1", "cn-northwest-1"],
        createsBucketsInAnyRegion: true))

    static let minio = objectStore("MinIO", symbolName: "externaldrive.connected.to.line.below",
                                   AccessKeyPreset(endpointPlaceholder: "http://127.0.0.1:9000"))

    static let cloudflareR2 = objectStore("Cloudflare R2", symbolName: "cloud", AccessKeyPreset(
        endpointPlaceholder: "https://<account-id>.r2.cloudflarestorage.com", defaultRegion: "auto", suggestedRegions: ["auto"]))

    static let cephRGW = objectStore("Ceph RGW", symbolName: "square.stack.3d.up", AccessKeyPreset(endpointPlaceholder: "https://rgw.example.com"))

    static let wasabi = objectStore("Wasabi", symbolName: "leaf", AccessKeyPreset(
        endpointPlaceholder: "https://s3.us-east-1.wasabisys.com", defaultEndpoint: "https://s3.us-east-1.wasabisys.com",
        defaultAddressing: .virtualHosted,
        suggestedRegions: ["us-east-1", "us-east-2", "us-west-1", "eu-central-1", "eu-west-1", "ap-northeast-1", "ap-southeast-1"]))

    static let tencentCOS = objectStore("Tencent COS (S3 API)", symbolName: "cloud.fill", AccessKeyPreset(
        endpointPlaceholder: "https://cos.ap-guangzhou.myqcloud.com", defaultEndpoint: "https://cos.ap-guangzhou.myqcloud.com",
        defaultRegion: "ap-guangzhou", defaultAddressing: .virtualHosted,
        suggestedRegions: ["ap-guangzhou", "ap-shanghai", "ap-beijing", "ap-chengdu", "ap-hongkong", "ap-singapore", "na-siliconvalley"]))

    static let otherS3 = objectStore("Other S3-compatible", symbolName: "cube.transparent",
                                     AccessKeyPreset(endpointPlaceholder: "https://s3.example.com"))

    static let alibabaOSS = objectStore("Alibaba Cloud OSS", symbolName: "globe.asia.australia", AccessKeyPreset(
        dialect: .oss, requiresEndpoint: false, endpointPlaceholder: "Derived from the region (or a custom domain)", defaultRegion: "cn-hangzhou",
        defaultAddressing: .virtualHosted,
        suggestedRegions: ["cn-hangzhou", "cn-shanghai", "cn-beijing", "cn-shenzhen", "cn-qingdao", "cn-zhangjiakou", "cn-chengdu", "cn-hongkong",
                           "ap-southeast-1", "ap-southeast-3", "ap-southeast-5", "ap-northeast-1", "eu-central-1", "eu-west-1", "us-west-1", "us-east-1"],
        createsBucketsInAnyRegion: true))
}
