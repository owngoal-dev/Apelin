import CoreGraphics
import Foundation

/// Aspect-aware album rows preserving input order with uniform gutters.
enum MessageImageLayout {
    static let spacing: CGFloat = 2
    static let minimumSide: CGFloat = 32

    static func frames(
        aspectRatios: [CGFloat], naturalSizes: [CGSize?], width: CGFloat,
        maximumHeight: CGFloat = .greatestFiniteMagnitude,
    ) -> [CGRect] {
        let full = frames(aspectRatios: aspectRatios, width: width, maximumHeight: maximumHeight)
        guard !full.isEmpty, naturalSizes.count == full.count else { return full }
        var leastEnlargement = CGFloat.infinity
        var shortestSide = CGFloat.infinity
        for (frame, natural) in zip(full, naturalSizes) {
            guard let natural, natural.width.isFinite, natural.height.isFinite,
                  natural.width > 0, natural.height > 0 else { return full }
            leastEnlargement = min(leastEnlargement, max(frame.width / natural.width, frame.height / natural.height))
            shortestSide = min(shortestSide, frame.width, frame.height)
        }
        let scale = min(1, max(1 / leastEnlargement, minimumSide / shortestSide))
        guard scale < 1 else { return full }
        let fullWidth = full.map(\.maxX).max() ?? 0
        var albumWidth = fullWidth * scale
        var fitted = frames(aspectRatios: aspectRatios, width: albumWidth, maximumHeight: maximumHeight)
        for _ in 0 ..< 3 {
            let shortest = fitted.map { min($0.width, $0.height) }.min() ?? 0
            guard shortest > 0, shortest < minimumSide - 0.001, albumWidth < fullWidth else { break }
            albumWidth = min(fullWidth, albumWidth * minimumSide / shortest)
            fitted = frames(aspectRatios: aspectRatios, width: albumWidth, maximumHeight: maximumHeight)
        }
        return fitted
    }

    static func frames(
        aspectRatios: [CGFloat], width: CGFloat, maximumHeight: CGFloat = .greatestFiniteMagnitude,
    ) -> [CGRect] {
        guard maximumHeight > 0 else { return [] }
        let frames = naturalFrames(aspectRatios: aspectRatios, width: width)
        let height = frames.map(\.maxY).max() ?? 0
        guard height > maximumHeight else { return frames }
        let scale = maximumHeight / height
        return frames.map { $0.applying(CGAffineTransform(scaleX: scale, y: scale)) }
    }

    private static func naturalFrames(aspectRatios: [CGFloat], width: CGFloat) -> [CGRect] {
        guard !aspectRatios.isEmpty, width.isFinite, width > 0 else { return [] }
        let spacing = min(Self.spacing, width / CGFloat(aspectRatios.count + 1))
        let ratios = aspectRatios.map { $0.isFinite && $0 > 0 ? min(100, max(0.01, $0)) : 1 }
        if ratios.count == 1 {
            let height = min(width / ratios[0], 540)
            return [CGRect(x: 0, y: 0, width: min(width, height * ratios[0]), height: height)]
        }
        if ratios.count == 3, ratios[0] < 0.8 {
            let height = min(width * 1.1, 540)
            let left = (width - spacing) * 0.56
            let right = width - left - spacing
            let top = (height - spacing) * ratios[2] / (ratios[1] + ratios[2])
            return [
                CGRect(x: 0, y: 0, width: left, height: height),
                CGRect(x: left + spacing, y: 0, width: right, height: top),
                CGRect(x: left + spacing, y: top + spacing, width: right, height: height - top - spacing),
            ]
        }
        let cropped = ratios.map { min(2, max(0.5, $0)) }
        let rows: [Int]
        if ratios.count == 2, ratios.allSatisfy({ $0 > 1.4 }) {
            rows = [1, 1]
        } else if (3 ... 4).contains(ratios.count), ratios[0] > 1.2 {
            rows = [1, ratios.count - 1]
        } else {
            var costs = Array(repeating: CGFloat.infinity, count: cropped.count + 1)
            var counts = Array(repeating: 0, count: cropped.count)
            costs[cropped.count] = 0
            for start in cropped.indices.reversed() {
                for count in 1 ... min(3, cropped.count - start) {
                    let sum = cropped[start ..< (start + count)].reduce(0, +)
                    let deviation = (width - spacing * CGFloat(count - 1)) / sum / width - 0.5
                    let cost = deviation * deviation + (count == 1 ? 0.8 : 0) + costs[start + count]
                    if cost < costs[start] {
                        costs[start] = cost
                        counts[start] = count
                    }
                }
            }
            var result: [Int] = []
            var start = 0
            while start < cropped.count {
                result.append(counts[start])
                start += counts[start]
            }
            rows = result
        }
        var frames: [CGRect] = []
        var index = 0
        var y: CGFloat = 0
        for count in rows {
            let height = (width - spacing * CGFloat(count - 1)) / cropped[index ..< (index + count)].reduce(0, +)
            var x: CGFloat = 0
            for column in 0 ..< count {
                let tileWidth = column == count - 1 ? width - x : cropped[index] * height
                frames.append(CGRect(x: x, y: y, width: tileWidth, height: height))
                x += tileWidth + spacing
                index += 1
            }
            y += height + spacing
        }
        return frames
    }
}
