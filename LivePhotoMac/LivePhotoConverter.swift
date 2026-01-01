import Foundation
import ZIPFoundation
import Photos

public struct LivePhotoConverter {
    public struct ExtractedMedia {
        public let imageURL: URL
        public let videoURL: URL
        public let baseName: String
        fileprivate let cleanup: (() -> Void)?
    }

    private struct StagedMedia {
        let imageURL: URL
        let videoURL: URL
        let baseName: String
        let cleanup: () -> Void
    }

    public static func extractMedia(from livpURL: URL) throws -> ExtractedMedia {
        let fm = FileManager.default
        let workDir: URL
        let cleanup: (() -> Void)?

        // 1) 如果 livpURL 本身是个目录，就直接用它；否则当成 zip 解压
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: livpURL.path, isDirectory: &isDir),
           isDir.boolValue {
            workDir = livpURL
            cleanup = nil
        } else {
            let tmp = fm.temporaryDirectory
                .appendingPathComponent("LivePhotoConverter_Extract", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            try fm.unzipItem(at: livpURL, to: tmp)
            workDir = tmp
            cleanup = { try? fm.removeItem(at: tmp) }
        }

        // 2) 递归枚举 workDir 下所有文件，筛选静态图+视频
        guard let enumerator = fm.enumerator(
            at: workDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            cleanup?()
            throw NSError(
                domain: "LivePhotoConverter",
                code: -10,
                userInfo: [NSLocalizedDescriptionKey: "无法遍历目录"]
            )
        }

        var images: [URL] = []
        var videos: [URL] = []

        for case let fileURL as URL in enumerator {
            let ext = fileURL.pathExtension.lowercased()
            if Self.supportedImageExtensions.contains(ext) {
                images.append(fileURL)
            } else if Self.supportedVideoExtensions.contains(ext) {
                videos.append(fileURL)
            }
        }

        guard !images.isEmpty, !videos.isEmpty else {
            cleanup?()
            throw NSError(
                domain: "LivePhotoConverter",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "未找到 .heic/.jpg 或 .mov/.mp4 文件"]
            )
        }

        let pair = Self.selectBestPair(images: images, videos: videos)
        return ExtractedMedia(imageURL: pair.image,
                              videoURL: pair.video,
                              baseName: pair.baseName ?? livpURL.deletingPathExtension().lastPathComponent,
                              cleanup: cleanup)
    }

    public static func saveLivePhotoToLibrary(
        imageURL: URL,
        videoURL: URL,
        fileName: String,
        completion: @escaping (Result<PHAsset, Error>) -> Void
    ) {
        let sanitizedName = sanitizeFileNameComponent(fileName)
        let imageExt = imageURL.pathExtension.isEmpty ? "heic" : imageURL.pathExtension
        let videoExt = videoURL.pathExtension.isEmpty ? "mov" : videoURL.pathExtension
        let imageFilename = sanitizedName + "." + imageExt
        let videoFilename = sanitizedName + "." + videoExt
        let requestedKeys: Set<URLResourceKey> = [.creationDateKey, .contentModificationDateKey]
        let imageValues = try? imageURL.resourceValues(forKeys: requestedKeys)
        let videoValues = try? videoURL.resourceValues(forKeys: requestedKeys)
        let creationDate = imageValues?.creationDate
            ?? imageValues?.contentModificationDate
            ?? videoValues?.creationDate
            ?? videoValues?.contentModificationDate

        PHPhotoLibrary.shared().performChanges({
            let req = PHAssetCreationRequest.forAsset()
            req.creationDate = creationDate

            let photoOpts = PHAssetResourceCreationOptions()
            photoOpts.originalFilename = imageFilename
            photoOpts.shouldMoveFile = true
            req.addResource(with: .photo, fileURL: imageURL, options: photoOpts)

            let videoOpts = PHAssetResourceCreationOptions()
            videoOpts.originalFilename = videoFilename
            videoOpts.shouldMoveFile = true
            req.addResource(with: .pairedVideo, fileURL: videoURL, options: videoOpts)
        }) { success, error in
            if let e = error {
                completion(.failure(e))
            } else if success {
                let fetchOpts = PHFetchOptions()
                fetchOpts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                if let asset = PHAsset.fetchAssets(with: .image, options: fetchOpts).firstObject {
                    completion(.success(asset))
                } else {
                    completion(.failure(NSError(domain:"",code:-2,userInfo:[NSLocalizedDescriptionKey:"保存成功但取不到 Asset"])))
                }
            } else {
                completion(.failure(NSError(domain:"",code:-3,userInfo:[NSLocalizedDescriptionKey:"未知失败"])))
            }
        }
    }

    public static func convertAndSave(
        livpURL: URL,
        completion: @escaping (Result<PHAsset, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                var extracted = try extractMedia(from: livpURL)
                let staged = try stageMediaFiles(using: extracted)
                extracted.cleanup?()

                DispatchQueue.main.async {
                    saveLivePhotoToLibrary(imageURL: staged.imageURL, videoURL: staged.videoURL, fileName: staged.baseName) { result in
                        staged.cleanup()
                        completion(result)
                    }
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    private static let supportedImageExtensions: Set<String> = ["heic", "heif", "jpg", "jpeg"]
    private static let supportedVideoExtensions: Set<String> = ["mov", "mp4"]

    private static func selectBestPair(images: [URL], videos: [URL]) -> (image: URL, video: URL, baseName: String?) {
        let sortedImages = images.sorted { extensionPriority(for: $0, in: supportedImageExtensions) < extensionPriority(for: $1, in: supportedImageExtensions) }
        let sortedVideos = videos.sorted { extensionPriority(for: $0, in: supportedVideoExtensions) < extensionPriority(for: $1, in: supportedVideoExtensions) }

        for image in sortedImages {
            let normalizedImageBase = normalizedBaseName(for: image)
            guard !normalizedImageBase.isEmpty else { continue }
            if let matchedVideo = sortedVideos.first(where: { normalizedBaseName(for: $0) == normalizedImageBase }) {
                return (image, matchedVideo, image.deletingPathExtension().lastPathComponent)
            }
        }

        // 兜底：直接取优先级最高的图与视频
        return (sortedImages[0], sortedVideos[0], nil)
    }

    private static func normalizedBaseName(for url: URL) -> String {
        var base = url.deletingPathExtension().lastPathComponent.lowercased()
        let suffixes = ["-video", "_video", "-img", "_img", "-photo", "_photo", "-live", "_live"]
        for suffix in suffixes where base.hasSuffix(suffix) {
            base.removeLast(suffix.count)
        }
        return base
    }

    private static func extensionPriority(for url: URL, in allowed: Set<String>) -> Int {
        let ext = url.pathExtension.lowercased()
        let priorities: [String: Int] = ["heic": 0, "heif": 1, "jpg": 2, "jpeg": 3, "mov": 0, "mp4": 1]
        return priorities[ext] ?? (allowed.contains(ext) ? 0 : Int.max)
    }

    private static func stageMediaFiles(using media: ExtractedMedia) throws -> StagedMedia {
        let fm = FileManager.default
        let stagingRoot = fm.temporaryDirectory
            .appendingPathComponent("LivePhotoConverter_Stage", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        let stagingDir = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let imageDest = stagingDir.appendingPathComponent(media.imageURL.lastPathComponent)
        let videoDest = stagingDir.appendingPathComponent(media.videoURL.lastPathComponent)

        if fm.fileExists(atPath: imageDest.path) { try fm.removeItem(at: imageDest) }
        if fm.fileExists(atPath: videoDest.path) { try fm.removeItem(at: videoDest) }

        try fm.copyItem(at: media.imageURL, to: imageDest)
        try fm.copyItem(at: media.videoURL, to: videoDest)

        let cleanup = {
            _ = try? fm.removeItem(at: stagingDir)
        }

        return StagedMedia(imageURL: imageDest,
                           videoURL: videoDest,
                           baseName: media.baseName.isEmpty ? UUID().uuidString : media.baseName,
                           cleanup: cleanup)
    }

    private static func sanitizeFileNameComponent(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let scalars = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let sanitized = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return sanitized.isEmpty ? UUID().uuidString : sanitized
    }
}
