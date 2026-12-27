import Foundation
import ImageIO
import UIKit

/// 封面图片压缩工具：把任何来源的封面统一压成小缩略图后再存库/缓存，
/// 避免大图内联进 SwiftData 主表（曾导致库膨胀到 196MB、主线程 save 卡顿、看门狗崩溃）。
///
/// 设计：在"图片进入 App 的入口"（下载器、相册选择）统一调用，
/// 下游的内存缓存与 SwiftData 持久化拿到的都是小图。
enum CoverImageProcessor {
    /// 缩略图最长边像素（详情页封面约 160pt，800px 给 3x Retina 留足余量，封面清晰不虚）
    static let maxPixelSize: CGFloat = 800
    static let jpegQuality: CGFloat = 0.7
    /// 已经足够小的数据直接放行，避免重复解码（≈40KB 以内）
    static let passthroughBelowBytes = 40_000

    /// 历史占位数据通常小于 1 KB，合法 PNG 或其他微型图片也可小于这个大小。
    static func isUnreadableSmallCover(_ data: Data) -> Bool {
        guard data.count < 1024 else { return false }
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else { return true }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) == nil
    }

    /// 把封面数据压成 ≤maxPixelSize 的 JPEG 缩略图。
    /// - 数据已经很小、无法解码、或压缩后反而更大时，原样返回（绝不丢数据）。
    /// - 线程安全（ImageIO / UIImage(cgImage:).jpegData 均可在后台调用）。
    static func thumbnailData(from data: Data) -> Data {
        guard data.count > passthroughBelowBytes else { return data }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgThumb = thumbnail(of: source),
              let jpeg = UIImage(cgImage: cgThumb).jpegData(compressionQuality: jpegQuality)
        else {
            return data
        }
        return jpeg.count < data.count ? jpeg : data
    }

    /// 外部目录可能返回 HTTP 200 的错误页面或一个占位像素。仅接受可解码的封面。
    static func catalogThumbnail(from data: Data) -> Data? {
        guard let (source, width, height) = coverSource(from: data),
              let image = thumbnail(of: source) else { return nil }
        let resized = max(width, height) > Int(maxPixelSize)
        if !resized && data.count <= passthroughBelowBytes { return data }
        guard let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: jpegQuality) else { return nil }
        return resized || jpeg.count < data.count ? jpeg : data
    }

    /// 编辑时核对旧库中已有的封面，只解码一个像素判断内容能否读取。
    static func isUsableStoredCover(_ data: Data) -> Bool {
        guard let (source, _, _) = coverSource(from: data) else { return false }
        return thumbnail(of: source, maxSize: 1) != nil
    }

    private static func coverSource(from data: Data) -> (CGImageSource, Int, Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 1,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 1 else { return nil }
        return (source, width, height)
    }

    private static func thumbnail(of source: CGImageSource, maxSize: CGFloat = maxPixelSize) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
