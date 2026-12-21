import CoreGraphics
import Foundation

/// Every kind of ink OxEarth can draw on the screen overlay.
public enum DrawShapeKind: String, Codable, CaseIterable, Sendable {
    case box, highlight, circle, arrow, step, label, card, erase
}

/// One piece of Guide ink. All geometry is in overlay-local, top-left-origin (y grows downward) points.
public struct DrawAnnotation: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public var stepNumber: Int?
    public var kind: DrawShapeKind
    /// The frame to draw. Shapes carry the already-placed ring; `.erase` carries the area to wipe (empty = everything).
    public var rect: CGRect
    public var arrowFrom: CGPoint?
    public var label: String
    public var colorHex: String?

    public init(
        id: String = UUID().uuidString,
        stepNumber: Int? = nil,
        kind: DrawShapeKind,
        rect: CGRect,
        arrowFrom: CGPoint? = nil,
        label: String = "",
        colorHex: String? = nil
    ) {
        self.id = id
        self.stepNumber = stepNumber
        self.kind = kind
        self.rect = rect
        self.arrowFrom = arrowFrom
        self.label = label
        self.colorHex = colorHex
    }
}

/// Pure placement math for Guide/Draw ink, so it can be unit-tested without a window.
public enum DrawGeometry {
    public static let defaultPadding: CGFloat = 4
    public static let labelGap: CGFloat = 10
    public static let screenMargin: CGFloat = 8
    public static let maxAnnotations = 64

    // MARK: Snapping to a control

    /// Snaps a ring to a control's frame. The padding shrinks on tiny controls (never more than 35% of the short
    /// side), so a 10 pt button gets a 17 pt ring instead of being inflated to a fixed minimum. Returns `.null`
    /// for a non-finite frame.
    public static func placeOnElement(elementFrame: CGRect, padding: CGFloat = defaultPadding) -> CGRect {
        let frame = elementFrame.standardized
        guard [frame.origin.x, frame.origin.y, frame.width, frame.height].allSatisfy(\.isFinite) else { return .null }
        let width = max(frame.width, 1)
        let height = max(frame.height, 1)
        let requested = padding.isFinite ? max(0, padding) : defaultPadding
        let pad = min(requested, min(width, height) * 0.35)
        return CGRect(
            x: frame.midX - width / 2 - pad,
            y: frame.midY - height / 2 - pad,
            width: width + pad * 2,
            height: height + pad * 2
        )
    }

    /// An ellipse that circumscribes the control (so its corners are never clipped) with a small margin that shrinks
    /// on tiny controls. Returns `.null` for a non-finite frame.
    public static func placeCircle(elementFrame: CGRect, padding: CGFloat = defaultPadding) -> CGRect {
        let frame = elementFrame.standardized
        guard [frame.origin.x, frame.origin.y, frame.width, frame.height].allSatisfy(\.isFinite) else { return .null }
        let width = max(frame.width, 1)
        let height = max(frame.height, 1)
        let requested = padding.isFinite ? max(0, padding) : defaultPadding
        let pad = min(requested, min(width, height) * 0.2)
        let scale = CGFloat(2).squareRoot()
        let outerWidth = width * scale + pad * 2
        let outerHeight = height * scale + pad * 2
        return CGRect(x: frame.midX - outerWidth / 2, y: frame.midY - outerHeight / 2, width: outerWidth, height: outerHeight)
    }

    // MARK: Label placement

    /// Places a label card beside, then under, then over the target, without covering the control, any `obstacles`,
    /// or leaving `screenBounds`. When nothing is free it picks the position with the least overlap.
    public static func placeLabel(
        for targetRect: CGRect,
        labelSize: CGSize,
        in screenBounds: CGRect,
        gap: CGFloat = labelGap,
        avoiding obstacles: [CGRect] = []
    ) -> CGRect {
        let target = targetRect.standardized
        let area = usableBounds(screenBounds)
        let size = CGSize(
            width: min(max(labelSize.width.isFinite ? labelSize.width : 0, 0), area.width),
            height: min(max(labelSize.height.isFinite ? labelSize.height : 0, 0), area.height)
        )
        let spacing = gap.isFinite ? max(0, gap) : labelGap

        func clampX(_ x: CGFloat) -> CGFloat { min(max(x, area.minX), area.maxX - size.width) }
        func clampY(_ y: CGFloat) -> CGFloat { min(max(y, area.minY), area.maxY - size.height) }
        func rect(_ x: CGFloat, _ y: CGFloat) -> CGRect { CGRect(origin: CGPoint(x: x, y: y), size: size) }

        // Order matters: beside (right, left), under, over.
        let sides: [CGRect] = [
            rect(target.maxX + spacing, clampY(target.midY - size.height / 2)),
            rect(target.minX - spacing - size.width, clampY(target.midY - size.height / 2)),
            rect(clampX(target.midX - size.width / 2), target.maxY + spacing),
            rect(clampX(target.midX - size.width / 2), target.minY - spacing - size.height),
        ]
        let blockers = [target] + obstacles.map(\.standardized)
        func isFree(_ candidate: CGRect) -> Bool {
            area.contains(candidate) && !blockers.contains { $0.intersects(candidate) }
        }
        if let free = sides.first(where: isFree) { return free }

        let corners: [CGRect] = [
            rect(area.minX, area.minY), rect(area.maxX - size.width, area.minY),
            rect(area.minX, area.maxY - size.height), rect(area.maxX - size.width, area.maxY - size.height),
        ]
        let fallbacks = (sides + corners).map { rect(clampX($0.minX), clampY($0.minY)) }
        func overlap(_ candidate: CGRect) -> CGFloat {
            // The control itself weighs the most: covering it is the worst outcome.
            var total = surface(of: candidate.intersection(target)) * 4
            for obstacle in obstacles.map(\.standardized) { total += surface(of: candidate.intersection(obstacle)) }
            return total
        }
        return fallbacks.min { lhs, rhs in
            let l = overlap(lhs), r = overlap(rhs)
            if l != r { return l < r }
            return distance(lhs, target) > distance(rhs, target)
        } ?? rect(clampX(target.maxX + spacing), clampY(target.midY - size.height / 2))
    }

    /// Places the "Step N" pill on the outside top-left corner of the target (or below it when there is no room above).
    public static func placeStepBadge(for targetRect: CGRect, badgeSize: CGSize, in screenBounds: CGRect) -> CGRect {
        let target = targetRect.standardized
        let area = usableBounds(screenBounds)
        let size = CGSize(width: min(badgeSize.width, area.width), height: min(badgeSize.height, area.height))
        let x = min(max(target.minX, area.minX), area.maxX - size.width)
        let above = CGRect(x: x, y: target.minY - size.height - 4, width: size.width, height: size.height)
        if area.contains(above) { return above }
        let below = CGRect(x: x, y: target.maxY + 4, width: size.width, height: size.height)
        if area.contains(below) { return below }
        return CGRect(x: x, y: min(max(above.minY, area.minY), area.maxY - size.height), width: size.width, height: size.height)
    }

    // MARK: Arrows

    /// The point where an arrow from `from` should stop: on the target's edge, `gap` short of it, so the head never
    /// covers the control. A start point inside the target resolves to the target's center.
    public static func arrowEndpoint(from: CGPoint, to targetRect: CGRect, gap: CGFloat = 4) -> CGPoint {
        let target = targetRect.standardized
        let center = CGPoint(x: target.midX, y: target.midY)
        guard !target.insetBy(dx: -0.001, dy: -0.001).contains(from) else { return center }

        let dx = center.x - from.x
        let dy = center.y - from.y
        // Slab method: the ray enters the rectangle at the largest of the per-axis entry times.
        func entry(_ start: CGFloat, _ delta: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            guard delta != 0 else { return -.infinity }
            let a = (low - start) / delta
            let b = (high - start) / delta
            return min(a, b)
        }
        let t = min(1, max(0, max(entry(from.x, dx, target.minX, target.maxX), entry(from.y, dy, target.minY, target.maxY))))
        let edge = CGPoint(x: from.x + dx * t, y: from.y + dy * t)
        let length = hypot(edge.x - from.x, edge.y - from.y)
        guard length > 0 else { return edge }
        let back = min(max(0, gap), length / 2)
        return CGPoint(x: edge.x - (edge.x - from.x) / length * back, y: edge.y - (edge.y - from.y) / length * back)
    }

    /// A start point for an arrow that has none: up-left of the target, falling back to whichever diagonal fits on screen.
    public static func defaultArrowOrigin(for targetRect: CGRect, in screenBounds: CGRect, length: CGFloat = 96) -> CGPoint {
        let target = targetRect.standardized
        let area = usableBounds(screenBounds)
        let offsets: [(CGFloat, CGFloat)] = [(-1, -1), (1, -1), (-1, 1), (1, 1)]
        let candidates = offsets.map {
            CGPoint(x: target.midX + $0.0 * length * 0.9, y: target.midY + $0.1 * length * 0.7)
        }
        if let fit = candidates.first(where: { area.contains($0) }) { return fit }
        let first = candidates[0]
        return CGPoint(x: min(max(first.x, area.minX), area.maxX), y: min(max(first.y, area.minY), area.maxY))
    }

    // MARK: Building and merging annotations

    /// Builds the ink for one Guide step: the ring, the "Step N" pill and the label card.
    /// Unknown shapes draw a rounded box, matching the original highlight behavior.
    public static func makeAnnotations(
        shape: String?,
        target: CGRect?,
        point: CGPoint?,
        arrowFrom: CGPoint?,
        label: String,
        stepNumber: Int?,
        idPrefix: String = UUID().uuidString
    ) -> [DrawAnnotation] {
        let kind = shapeKind(for: shape)
        if kind == .erase {
            return [DrawAnnotation(id: "\(idPrefix)-erase", kind: .erase, rect: target ?? .null)]
        }

        let anchor: CGRect? = target ?? point.map { CGRect(x: $0.x - 1, y: $0.y - 1, width: 2, height: 2) }
        guard let anchor, !anchor.isNull else {
            return []
        }

        let cleanLabel = stripStepPrefix(label, stepNumber: stepNumber)
        var out: [DrawAnnotation] = []
        switch kind {
        case .circle:
            out.append(DrawAnnotation(id: "\(idPrefix)-shape", stepNumber: stepNumber, kind: .circle, rect: placeCircle(elementFrame: anchor)))
        case .arrow:
            // A real control gets its ring too, so the arrow points at something outlined.
            if target != nil {
                out.append(DrawAnnotation(id: "\(idPrefix)-ring", stepNumber: stepNumber, kind: .box, rect: placeOnElement(elementFrame: anchor)))
            }
            out.append(DrawAnnotation(id: "\(idPrefix)-shape", stepNumber: stepNumber, kind: .arrow, rect: placeOnElement(elementFrame: anchor), arrowFrom: arrowFrom))
        case .step, .label, .card:
            break
        case .box, .highlight, .erase:
            out.append(DrawAnnotation(id: "\(idPrefix)-shape", stepNumber: stepNumber, kind: kind, rect: placeOnElement(elementFrame: anchor)))
        }
        let ring = out.first?.rect ?? placeOnElement(elementFrame: anchor)
        if let stepNumber {
            out.append(DrawAnnotation(id: "\(idPrefix)-step", stepNumber: stepNumber, kind: .step, rect: ring, label: "Step \(stepNumber)"))
        }
        if !cleanLabel.isEmpty {
            out.append(DrawAnnotation(
                id: "\(idPrefix)-label",
                stepNumber: stepNumber,
                kind: stepNumber == nil ? .label : .card,
                rect: ring,
                label: cleanLabel
            ))
        }
        return out
    }

    /// Applies new ink to the current list. `.erase` removes everything it touches (or everything when its area is empty);
    /// ink with a known `id` is replaced in place; the list never grows past `maxAnnotations`.
    public static func apply(_ incoming: [DrawAnnotation], to existing: [DrawAnnotation]) -> [DrawAnnotation] {
        var result = existing
        for item in incoming {
            if item.kind == .erase {
                let area = item.rect
                if area.isNull || area.isEmpty || !area.origin.x.isFinite {
                    result.removeAll()
                } else {
                    result.removeAll { $0.rect.intersects(area) }
                }
            } else if let index = result.firstIndex(where: { $0.id == item.id }) {
                result[index] = item
            } else {
                result.append(item)
            }
        }
        if result.count > maxAnnotations { result.removeFirst(result.count - maxAnnotations) }
        return result
    }

    /// Guide labels arrive as "1. Click Send"; the step pill already shows the number, so the prefix is dropped.
    public static func stripStepPrefix(_ label: String, stepNumber: Int?) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let stepNumber else { return trimmed }
        for prefix in ["\(stepNumber). ", "\(stepNumber)) ", "\(stepNumber): "] where trimmed.hasPrefix(prefix) {
            return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    public static func shapeKind(for shape: String?) -> DrawShapeKind {
        switch (shape ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "circle", "ring", "ellipse", "oval", "": return .circle
        case "arrow": return .arrow
        case "box", "rect", "rectangle": return .box
        case "step": return .step
        case "label": return .label
        case "card": return .card
        case "erase", "clear": return .erase
        default: return .highlight
        }
    }

    // MARK: Helpers

    /// The screen minus a small margin, or the screen itself when it is too small to inset.
    private static func usableBounds(_ bounds: CGRect) -> CGRect {
        let standard = bounds.standardized
        let inset = standard.insetBy(dx: screenMargin, dy: screenMargin)
        return (inset.width > 0 && inset.height > 0) ? inset : standard
    }

    private static func surface(of rect: CGRect) -> CGFloat {
        rect.isNull || rect.isEmpty ? 0 : rect.width * rect.height
    }

    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        hypot(a.midX - b.midX, a.midY - b.midY)
    }
}
