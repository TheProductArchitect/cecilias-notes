import CoreGraphics
import Foundation
import PencilKit
import UIKit

/// Geometry helpers for the lasso subsystem (Step 9).
/// All coordinates here are in the page's *point* coordinate
/// space (NOT normalised) — the lasso overlay captures gestures in
/// page-pt and converts at the model boundary.
enum LassoMath {

    /// Lasso mode — the user picks one of two freehand selection
    /// gestures. Persisted via UserDefaults (key `lasso.mode`).
    enum Mode: String, CaseIterable, Codable {
        case freeform     // hand-drawn closed shape
        case marquee      // axis-aligned rectangle from drag start → end
    }

    /// Build a closed `CGPath` from the user's drag points.
    /// Freeform: walks the sampled points and closes the path.
    /// Marquee: returns a rect from the first to the last point.
    static func selectionPath(
        for mode: Mode,
        points: [CGPoint]
    ) -> CGPath? {
        guard !points.isEmpty else { return nil }
        switch mode {
        case .freeform:
            guard points.count >= 3 else { return nil }
            let path = CGMutablePath()
            path.move(to: points[0])
            for p in points.dropFirst() { path.addLine(to: p) }
            path.closeSubpath()
            return path
        case .marquee:
            guard let first = points.first, let last = points.last else { return nil }
            let rect = CGRect(
                x: min(first.x, last.x),
                y: min(first.y, last.y),
                width:  abs(last.x - first.x),
                height: abs(last.y - first.y)
            )
            return CGPath(rect: rect, transform: nil)
        }
    }

    /// True when the closed shape covers less than a tenth of its box.
    static func isNearlyStraight(_ points: [CGPoint]) -> Bool {
        guard points.count >= 2 else { return false }
        let box = boundingBox(of: points)
        let doubledArea = zip(points, points.dropFirst() + points.prefix(1))
            .reduce(0) { $0 + $1.0.x * $1.1.y - $1.1.x * $1.0.y }
        return abs(doubledArea) / 2 < box.width * box.height * 0.1
    }

    /// Axis-aligned bounding box of a set of points. Used as a
    /// cheap pre-filter before per-point intersection tests.
    static func boundingBox(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x, maxX = first.x
        var minY = first.y, maxY = first.y
        for p in points.dropFirst() {
            if p.x < minX { minX = p.x }
            if p.x > maxX { maxX = p.x }
            if p.y < minY { minY = p.y }
            if p.y > maxY { maxY = p.y }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Bounding box of a closed `CGPath`. `CGPath.boundingBoxOfPath`
    /// is the tight bound (controls excluded) — what we want for
    /// intersection tests.
    static func boundingBox(of path: CGPath) -> CGRect {
        path.boundingBoxOfPath
    }

    // MARK: - Containment

    /// True when `point` is inside the closed path. Uses the
    /// even-odd fill rule, which matches the visual closure of a
    /// freeform lasso (self-intersecting loops behave intuitively).
    static func contains(_ path: CGPath, _ point: CGPoint) -> Bool {
        path.contains(point, using: .evenOdd, transform: .identity)
    }

    /// True when an axis-aligned rectangle's centre is inside the
    /// lasso path. Precise containment — used by per-stroke matching
    /// (each PKStroke's bbox is small, so centre is the right signal).
    static func rectCentreContained(_ rect: CGRect, in path: CGPath) -> Bool {
        contains(path, CGPoint(x: rect.midX, y: rect.midY))
    }

    /// Whether a non-stroke element's rect counts as "in the lasso."
    /// True when **either**:
    ///   • the element's centre is inside the path (the strict case),
    ///     **or**
    ///   • the element's rect overlaps the lasso path's bounding box by
    ///     at least 25% of the element's own area.
    ///
    /// Point-only sampling (centre or corner counts) felt unintuitive:
    /// lassoing 40% of a wide text block but leaving the centre just
    /// outside the loop selected nothing. The area-overlap rule
    /// matches the natural "if I loop over a chunk of this thing, it's
    /// selected" expectation, without catching incidental grazes (a
    /// 5% clip stays out). For marquee paths the path *is* its bbox so
    /// the overlap reflects the path exactly; for freeform paths the
    /// bbox is the convex envelope, which is a fine proxy for the
    /// typical "draw a loop around content" gesture.
    static func rectSubstantiallyInside(_ rect: CGRect, in path: CGPath) -> Bool {
        if contains(path, CGPoint(x: rect.midX, y: rect.midY)) { return true }
        let pathBBox = path.boundingBoxOfPath
        let intersection = rect.intersection(pathBBox)
        guard !intersection.isNull, !intersection.isEmpty else { return false }
        let elementArea = rect.width * rect.height
        guard elementArea > 0 else { return false }
        let coverage = (intersection.width * intersection.height) / elementArea
        return coverage >= 0.25
    }

    /// More forgiving variant for shape elements. Shapes are often
    /// thin or small (a single line, a small circle), so the
    /// centre-inside check from `rectSubstantiallyInside` misses
    /// cases where the user's lasso clearly envelops the shape
    /// but the centre point falls just outside the path. We sample
    /// five points (four corners + centre) instead of one and lower
    /// the area threshold to 10%, so a lasso that brushes most of a
    /// thin line will still snag it — matching the "I drew a loop
    /// around it, why isn't it selected" expectation that shaped
    /// the user feedback.
    static func shapeSubstantiallyInside(_ rect: CGRect, in path: CGPath) -> Bool {
        let samples: [CGPoint] = [
            CGPoint(x: rect.midX, y: rect.midY),
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.maxY),
        ]
        if samples.contains(where: { contains(path, $0) }) { return true }
        let pathBBox = path.boundingBoxOfPath
        let intersection = rect.intersection(pathBBox)
        guard !intersection.isNull, !intersection.isEmpty else { return false }
        let elementArea = rect.width * rect.height
        guard elementArea > 0 else { return false }
        let coverage = (intersection.width * intersection.height) / elementArea
        return coverage >= 0.10
    }

    /// Whether a lasso selects a stroke: about a third of the visible line
    /// must be inside. Bounding boxes don't work for ink: those of long or
    /// curved strokes cover much more than the line itself.
    static func strokeInside(_ stroke: PKStroke, path: CGPath) -> Bool {
        var inside = 0, total = 0
        for range in stroke.maskedPathRanges {
            for point in stroke.path.interpolatedPoints(in: range, by: .distance(4)) {
                total += 1
                if contains(path, point.location.applying(stroke.transform)) { inside += 1 }
            }
        }
        guard total > 1 else { return rectCentreContained(stroke.renderBounds, in: path) }
        return Double(inside) >= Double(total) * 0.35
    }

    // MARK: - Affine transform builders

    /// Translation transform built around the origin. Simple
    /// wrapper kept here for symmetry with the other builders.
    static func translation(dx: CGFloat, dy: CGFloat) -> CGAffineTransform {
        CGAffineTransform(translationX: dx, y: dy)
    }

    /// Scale transform anchored at `anchor` — `T(anchor) · S(sx, sy) · T(-anchor)`.
    /// Used by both group-resize on non-stroke element positions and
    /// by per-stroke `PKStroke.transformed(using:)` calls.
    static func scale(sx: CGFloat, sy: CGFloat, around anchor: CGPoint) -> CGAffineTransform {
        CGAffineTransform(translationX: anchor.x, y: anchor.y)
            .scaledBy(x: sx, y: sy)
            .translatedBy(x: -anchor.x, y: -anchor.y)
    }

    /// Rotation transform anchored at `anchor` — `T(anchor) · R(θ) · T(-anchor)`.
    /// `angle` is in radians.
    static func rotation(angle: CGFloat, around anchor: CGPoint) -> CGAffineTransform {
        CGAffineTransform(translationX: anchor.x, y: anchor.y)
            .rotated(by: angle)
            .translatedBy(x: -anchor.x, y: -anchor.y)
    }

    /// Apply a 2D affine to a single point.
    static func apply(_ transform: CGAffineTransform, to point: CGPoint) -> CGPoint {
        point.applying(transform)
    }

    /// Convex hull of a point cloud (Andrew's monotone chain,
    /// O(n log n)). Returns the hull vertices in counter-clockwise
    /// order; fewer than 3 input points (or a degenerate collinear
    /// cloud) returns an empty array so callers fall back to the
    /// rectangular chrome.
    ///
    /// Drives the freeform lasso's hugging selection outline — the
    /// dashed boundary follows the selected content instead of its
    /// axis-aligned bounding box.
    static func convexHull(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count >= 3 else { return [] }
        let sorted = points.sorted {
            $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x
        }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [CGPoint] = []
        for p in sorted {
            while lower.count >= 2,
                  cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 {
                lower.removeLast()
            }
            lower.append(p)
        }
        var upper: [CGPoint] = []
        for p in sorted.reversed() {
            while upper.count >= 2,
                  cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 {
                upper.removeLast()
            }
            upper.append(p)
        }
        lower.removeLast()
        upper.removeLast()
        let hull = lower + upper
        return hull.count >= 3 ? hull : []
    }
}
