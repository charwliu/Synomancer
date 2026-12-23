/**
 * @file EBookPageRegion.swift
 * @brief 解析 EPUB 区域导航（Region-Based Navigation）片段选择器并计算归一化页面区域。
 */

import Foundation
import CoreGraphics

/**
 * @brief 表示页面上的几何区域选择器，支持矩形（`xywh`）、圆形（`xyr`）与多边形（`xyn`）。
 *
 * 用于解析 EPUB 区域索引或媒体片段中的像素/百分比几何坐标，并将其裁切、归一化到页面坐标系。
 */
public struct EBookPageRegion {
    /**
     * @brief 区域几何形状的内部表示。
     */
    private enum Shape {
        /// @brief 矩形区域。
        case rectangle(CGRect)
        /// @brief 圆形区域，包含圆心与半径。
        case circle(center: CGPoint, radius: CGFloat)
        /// @brief 多边形区域，按顺序记录顶点坐标。
        case polygon([CGPoint])
    }

    /// @brief 解析得到的原始几何形状。
    private let shape: Shape
    /// @brief 坐标值是否采用 `percent:` 百分比单位（否则为像素单位）。
    private let percentage: Bool

    /**
     * @brief 从 URL 片段字符串解析页面区域。
     *
     * 支持 `xywh=`、`xyr=`、`xyn=` 选择器以及可选的 `percent:` / `pixel:` 单位前缀。
     *
     * @param fragment 不含 `#` 前缀的片段字符串。
     * @return 解析失败或数值非法时返回 `nil`。
     */
    public init?(_ fragment: String) {
        guard let delimiter = fragment.firstIndex(of: "=") else { return nil }
        let selector = fragment[..<delimiter]
        guard ["xywh", "xyr", "xyn"].contains(selector) else { return nil }
        var values = fragment[fragment.index(after: delimiter)...]
        percentage = values.hasPrefix("percent:")
        if percentage { values = values.dropFirst(8) }
        else if values.hasPrefix("pixel:") { values = values.dropFirst(6) }
        let fields = values.split(separator: ",", omittingEmptySubsequences: false)
        switch selector {
        case "xywh": guard fields.count == 4 else { return nil }
        case "xyr": guard fields.count == 3 else { return nil }
        default: guard fields.count >= 6, fields.count.isMultiple(of: 2) else { return nil }
        }
        let numbers = fields.compactMap { [percentage] field -> Double? in
            let parts = percentage ? field.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false) : [field]
            guard parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
            if percentage { return Double(field).flatMap { $0.isFinite ? $0 : nil } }
            return Int(field).map(Double.init)
        }
        // Some region indexes, including Haruko, write fractional percentages near the page edge.
        guard numbers.count == fields.count, !percentage || numbers.allSatisfy({ $0 <= 100 + 1e-9 }) else { return nil }
        switch selector {
        case "xywh":
            guard numbers[2] > 0, numbers[3] > 0 else { return nil }
            let rect = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
            guard !percentage || (rect.maxX <= 100 + 1e-9 && rect.maxY <= 100 + 1e-9) else { return nil }
            shape = .rectangle(rect)
        case "xyr":
            guard numbers[2] > 0 else { return nil }
            shape = .circle(center: CGPoint(x: numbers[0], y: numbers[1]), radius: numbers[2])
        default:
            shape = .polygon(stride(from: 0, to: numbers.count, by: 2).map { CGPoint(x: numbers[$0], y: numbers[$0 + 1]) })
        }
    }

    /**
     * @brief 从 `id=<elementID>` 片段中提取 SVG 元素标识符。
     *
     * @param fragment URL 片段字符串。
     * @return 提取出的非空元素 ID；格式不匹配时返回 `nil`。
     */
    public static func svgElementID(_ fragment: String) -> String? {
        guard fragment.hasPrefix("id="), fragment.count > 3 else { return nil }
        return String(fragment.dropFirst(3))
    }

    /**
     * @brief 判断给定片段字符串是否为受支持的页面区域或元素选择器前缀。
     *
     * @param fragment URL 片段字符串。
     * @return 以 `xywh=`、`xyr=`、`xyn=` 或 `id=` 开头时返回 `true`。
     */
    public static func isSelector(_ fragment: String) -> Bool {
        ["xywh=", "xyr=", "xyn=", "id="].contains { fragment.hasPrefix($0) }
    }

    /**
     * @brief 将当前区域按给定页面尺寸裁切并归一化到 `[0, 1] x [0, 1]` 矩形。
     *
     * @param size 目标页面的逻辑尺寸。
     * @return 归一化后的页面边界框；页面尺寸无效或区域完全落在页面之外时返回 `nil`。
     */
    public func normalized(in size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let extent = percentage ? CGSize(width: 100, height: 100) : size
        let page = CGRect(origin: .zero, size: extent)
        let region: CGRect
        switch shape {
        case .rectangle(let rect):
            region = rect
        case .circle(let center, let radius):
            // The percentage radius uses the page width, while the center's y uses the page height.
            let radiusY = percentage ? radius * size.width / size.height : radius
            let dx = max(0, (center.x - page.maxX) / radius)
            let dy = max(0, (center.y - page.maxY) / radiusY)
            guard dx * dx + dy * dy < 1 else { return nil }
            let reachX = radius * sqrt(1 - dy * dy)
            let reachY = radiusY * sqrt(1 - dx * dx)
            region = CGRect(x: center.x - reachX, y: center.y - reachY, width: 2 * reachX, height: 2 * reachY)
        case .polygon(let points):
            let polygon = CGMutablePath()
            polygon.addLines(between: points)
            polygon.closeSubpath()
            region = polygon.intersection(CGPath(rect: page, transform: nil)).boundingBoxOfPath
        }
        return Self.normalized(region, in: extent)
    }

    /**
     * @brief 将任意矩形边界与页面区域求交并归一化到 `[0, 1]` 坐标系。
     *
     * @param bounds 待归一化的矩形边界。
     * @param size 参考页面尺寸。
     * @return 归一化后的非空矩形；输入尺寸非法或交集为空时返回 `nil`。
     */
    public static func normalized(_ bounds: CGRect, in size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let rect = bounds.intersection(CGRect(origin: .zero, size: size))
        guard !rect.isEmpty, !rect.isInfinite else { return nil }
        return CGRect(x: rect.minX / size.width, y: rect.minY / size.height, width: rect.width / size.width, height: rect.height / size.height)
    }

    /**
     * @brief 计算归一化区域矩形的中心点。
     *
     * @param region 归一化页面区域矩形。
     * @return 对应的页面中心点。
     */
    public static func center(of region: CGRect) -> LayoutPagePoint {
        LayoutPagePoint(x: region.midX, y: region.midY)
    }
}

/// Shares decoded CSS image URLs across elements using the same style rule.
