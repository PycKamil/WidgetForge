import CoreGraphics
import Foundation

/// Parses SVG path data (the `d` attribute) into a `CGPath`, so `path` nodes can draw any
/// vector icon or logo as native SwiftUI shapes, which WidgetKit can archive.
///
/// Supports every path command: M L H V C S Q T A Z, absolute and relative, with implicit
/// repeats, compact numbers (`1.5.5`, `1-2`, `1e-3`) and compact arc flags (`a1 1 0 011 1`).
public enum SVGPath {
    public struct Failure: LocalizedError, Equatable {
        public var message: String
        public var errorDescription: String? { "Invalid SVG path: \(message)" }
    }

    public static func parse(_ d: String) throws -> CGPath {
        var parser = Parser(chars: Array(d.utf8))
        return try parser.run()
    }

    /// Parses a `viewBox` ("minX minY width height", spaces or commas).
    public static func viewBox(_ s: String?) -> CGRect? {
        guard let s else { return nil }
        let parts = s.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
        guard parts.count == 4, parts[2] > 0, parts[3] > 0 else { return nil }
        return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }

    private struct Parser {
        let chars: [UInt8]
        var i = 0
        let path = CGMutablePath()
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        /// Second control point of the previous C/S (or the control point of Q/T), for S and T.
        var lastControl: CGPoint?
        var lastCommand: UInt8 = 0

        init(chars: [UInt8]) { self.chars = chars }

        mutating func run() throws -> CGPath {
            skipSeparators()
            guard !atEnd else { throw Failure(message: "empty path") }
            var command: UInt8 = 0
            while true {
                skipSeparators()
                if atEnd { break }
                let c = chars[i]
                if Self.isCommand(c) {
                    command = c
                    i += 1
                } else if command == 0 {
                    throw Failure(message: "path must start with a command such as M")
                } else if command == UInt8(ascii: "M") {
                    command = UInt8(ascii: "L") // pairs after M are implicit lines
                } else if command == UInt8(ascii: "m") {
                    command = UInt8(ascii: "l")
                } else if command == UInt8(ascii: "Z") || command == UInt8(ascii: "z") {
                    throw Failure(message: "unexpected number after Z at offset \(i)")
                }
                try segment(command)
                lastCommand = command
            }
            return path
        }

        private var atEnd: Bool { i >= chars.count }

        private static func isCommand(_ c: UInt8) -> Bool {
            "MmLlHhVvCcSsQqTtAaZz".utf8.contains(c)
        }

        private mutating func skipSeparators() {
            while !atEnd, chars[i] == 32 || chars[i] == 9 || chars[i] == 10 || chars[i] == 13 || chars[i] == 44 { i += 1 }
        }

        private mutating func number() throws -> CGFloat {
            skipSeparators()
            let start = i
            if !atEnd, chars[i] == 43 || chars[i] == 45 { i += 1 } // + -
            var sawDot = false, sawDigit = false
            while !atEnd {
                let c = chars[i]
                if c >= 48 && c <= 57 { sawDigit = true; i += 1 }
                else if c == 46 && !sawDot { sawDot = true; i += 1 }
                else { break }
            }
            if sawDigit, !atEnd, chars[i] == 101 || chars[i] == 69 { // e E
                var j = i + 1
                if j < chars.count, chars[j] == 43 || chars[j] == 45 { j += 1 }
                if j < chars.count, chars[j] >= 48 && chars[j] <= 57 {
                    i = j
                    while !atEnd, chars[i] >= 48 && chars[i] <= 57 { i += 1 }
                }
            }
            guard sawDigit, let v = Double(String(decoding: chars[start..<i], as: UTF8.self)) else {
                throw Failure(message: "expected a number at offset \(start)")
            }
            return CGFloat(v)
        }

        private mutating func flag() throws -> Bool {
            skipSeparators()
            guard !atEnd, chars[i] == 48 || chars[i] == 49 else { throw Failure(message: "expected an arc flag (0 or 1) at offset \(i)") }
            defer { i += 1 }
            return chars[i] == 49
        }

        private mutating func point(relative: Bool) throws -> CGPoint {
            let x = try number(), y = try number()
            return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        }

        private func reflected(_ previousCommands: String) -> CGPoint {
            guard let c = lastControl, previousCommands.utf8.contains(lastCommand) else { return current }
            return CGPoint(x: 2 * current.x - c.x, y: 2 * current.y - c.y)
        }

        private mutating func segment(_ command: UInt8) throws {
            let rel = command >= 97 // lowercase
            switch command | 0x20 { // to lowercase
            case UInt8(ascii: "m"):
                let p = try point(relative: rel)
                path.move(to: p)
                current = p; subpathStart = p; lastControl = nil
            case UInt8(ascii: "l"):
                let p = try point(relative: rel)
                ensureStarted()
                path.addLine(to: p); current = p; lastControl = nil
            case UInt8(ascii: "h"):
                let x = try number()
                ensureStarted()
                current = CGPoint(x: rel ? current.x + x : x, y: current.y)
                path.addLine(to: current); lastControl = nil
            case UInt8(ascii: "v"):
                let y = try number()
                ensureStarted()
                current = CGPoint(x: current.x, y: rel ? current.y + y : y)
                path.addLine(to: current); lastControl = nil
            case UInt8(ascii: "c"):
                let c1 = try point(relative: rel), c2 = try point(relative: rel), p = try point(relative: rel)
                ensureStarted()
                path.addCurve(to: p, control1: c1, control2: c2)
                current = p; lastControl = c2
            case UInt8(ascii: "s"):
                let c1 = reflected("CcSs")
                let c2 = try point(relative: rel), p = try point(relative: rel)
                ensureStarted()
                path.addCurve(to: p, control1: c1, control2: c2)
                current = p; lastControl = c2
            case UInt8(ascii: "q"):
                let c = try point(relative: rel), p = try point(relative: rel)
                ensureStarted()
                path.addQuadCurve(to: p, control: c)
                current = p; lastControl = c
            case UInt8(ascii: "t"):
                let c = reflected("QqTt")
                let p = try point(relative: rel)
                ensureStarted()
                path.addQuadCurve(to: p, control: c)
                current = p; lastControl = c
            case UInt8(ascii: "a"):
                let rx = try number(), ry = try number(), rotation = try number()
                let large = try flag(), sweep = try flag()
                let p = try point(relative: rel)
                ensureStarted()
                addArc(to: p, rx: rx, ry: ry, rotation: rotation, large: large, sweep: sweep)
                current = p; lastControl = nil
            case UInt8(ascii: "z"):
                if !path.isEmpty { path.closeSubpath() }
                current = subpathStart; lastControl = nil
            default:
                throw Failure(message: "unknown command")
            }
        }

        private func ensureStarted() {
            if path.isEmpty { path.move(to: current) }
        }

        /// Endpoint-to-center arc conversion (SVG spec F.6.5), drawn as cubic Béziers of ≤ 90°.
        private func addArc(to end: CGPoint, rx rxIn: CGFloat, ry ryIn: CGFloat, rotation: CGFloat, large: Bool, sweep: Bool) {
            let start = current
            var rx = abs(rxIn), ry = abs(ryIn)
            if start == end { return }
            if rx == 0 || ry == 0 { path.addLine(to: end); return }

            let phi = rotation * .pi / 180
            let cosPhi = cos(phi), sinPhi = sin(phi)
            let dx = (start.x - end.x) / 2, dy = (start.y - end.y) / 2
            let x1p = cosPhi * dx + sinPhi * dy
            let y1p = -sinPhi * dx + cosPhi * dy

            // Scale radii up if they can't span the endpoints.
            let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
            if lambda > 1 { rx *= sqrt(lambda); ry *= sqrt(lambda) }

            let num = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p
            let den = rx * rx * y1p * y1p + ry * ry * x1p * x1p
            var coef = den == 0 ? 0 : sqrt(max(0, num / den))
            if large == sweep { coef = -coef }
            let cxp = coef * rx * y1p / ry
            let cyp = -coef * ry * x1p / rx
            let cx = cosPhi * cxp - sinPhi * cyp + (start.x + end.x) / 2
            let cy = sinPhi * cxp + cosPhi * cyp + (start.y + end.y) / 2

            func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
                let a = atan2(ux * vy - uy * vx, ux * vx + uy * vy)
                return a
            }
            let theta1 = angle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
            var delta = angle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
            if !sweep && delta > 0 { delta -= 2 * .pi }
            if sweep && delta < 0 { delta += 2 * .pi }

            let segments = max(1, Int(ceil(abs(delta) / (.pi / 2) - 1e-7)))
            let step = delta / CGFloat(segments)
            let k = 4 / 3 * tan(step / 4)
            func pointAt(_ t: CGFloat) -> CGPoint {
                let x = rx * cos(t), y = ry * sin(t)
                return CGPoint(x: cosPhi * x - sinPhi * y + cx, y: sinPhi * x + cosPhi * y + cy)
            }
            func derivative(_ t: CGFloat) -> CGPoint {
                let x = -rx * sin(t), y = ry * cos(t)
                return CGPoint(x: cosPhi * x - sinPhi * y, y: sinPhi * x + cosPhi * y)
            }
            var t = theta1
            for s in 0..<segments {
                let t2 = t + step
                let p1 = pointAt(t), p2 = s == segments - 1 ? end : pointAt(t2)
                let d1 = derivative(t), d2 = derivative(t2)
                path.addCurve(to: p2,
                              control1: CGPoint(x: p1.x + k * d1.x, y: p1.y + k * d1.y),
                              control2: CGPoint(x: p2.x - k * d2.x, y: p2.y - k * d2.y))
                t = t2
            }
        }
    }
}
