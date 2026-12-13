import SwiftUI

/// Parses the subset of SVG path data used by the OS glyphs: M L H V C S Q A Z, absolute
/// and relative. Coordinates are in the 24 point glyph grid.
enum SVGPath {
    static func parse(_ data: String) -> Path {
        var scanner = Tokenizer(data)
        var path = Path()
        var current = CGPoint.zero
        var start = CGPoint.zero
        var lastControl: CGPoint?
        var command: Character = "M"

        while let next = scanner.nextCommandOrNumber() {
            if case .command(let c) = next {
                command = c
                if c == "Z" || c == "z" {
                    path.closeSubpath()
                    current = start
                    lastControl = nil
                    continue
                }
            } else {
                scanner.pushBack()
            }
            let relative = command.isLowercase
            let base = relative ? current : .zero
            switch command.uppercased() {
            case "M":
                guard let p = scanner.point() else { return path }
                current = CGPoint(x: base.x + p.x, y: base.y + p.y)
                start = current
                path.move(to: current)
                command = relative ? "l" : "L"
                lastControl = nil
            case "L":
                guard let p = scanner.point() else { return path }
                current = CGPoint(x: base.x + p.x, y: base.y + p.y)
                path.addLine(to: current)
                lastControl = nil
            case "H":
                guard let x = scanner.number() else { return path }
                current = CGPoint(x: relative ? current.x + x : x, y: current.y)
                path.addLine(to: current)
                lastControl = nil
            case "V":
                guard let y = scanner.number() else { return path }
                current = CGPoint(x: current.x, y: relative ? current.y + y : y)
                path.addLine(to: current)
                lastControl = nil
            case "C":
                guard let c1 = scanner.point(), let c2 = scanner.point(), let p = scanner.point() else { return path }
                let control1 = CGPoint(x: base.x + c1.x, y: base.y + c1.y)
                let control2 = CGPoint(x: base.x + c2.x, y: base.y + c2.y)
                current = CGPoint(x: base.x + p.x, y: base.y + p.y)
                path.addCurve(to: current, control1: control1, control2: control2)
                lastControl = control2
            case "S":
                guard let c2 = scanner.point(), let p = scanner.point() else { return path }
                let control1 = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                let control2 = CGPoint(x: base.x + c2.x, y: base.y + c2.y)
                current = CGPoint(x: base.x + p.x, y: base.y + p.y)
                path.addCurve(to: current, control1: control1, control2: control2)
                lastControl = control2
            case "Q":
                guard let c = scanner.point(), let p = scanner.point() else { return path }
                let control = CGPoint(x: base.x + c.x, y: base.y + c.y)
                current = CGPoint(x: base.x + p.x, y: base.y + p.y)
                path.addQuadCurve(to: current, control: control)
                lastControl = nil
            case "A":
                guard
                    let rx = scanner.number(), let ry = scanner.number(), let rotation = scanner.number(),
                    let largeArc = scanner.flag(), let sweep = scanner.flag(), let p = scanner.point()
                else { return path }
                let end = CGPoint(x: base.x + p.x, y: base.y + p.y)
                addArc(to: &path, from: current, to: end, rx: rx, ry: ry, rotation: rotation, largeArc: largeArc, sweep: sweep)
                current = end
                lastControl = nil
            default:
                return path
            }
        }
        return path
    }

    // SVG 1.1 implementation notes, appendix F.6.5: endpoint to center parameterization.
    private static func addArc(
        to path: inout Path, from p0: CGPoint, to p1: CGPoint,
        rx rxIn: CGFloat, ry ryIn: CGFloat, rotation: CGFloat, largeArc: Bool, sweep: Bool
    ) {
        var rx = abs(rxIn)
        var ry = abs(ryIn)
        guard rx > 0, ry > 0, p0 != p1 else {
            path.addLine(to: p1)
            return
        }
        let phi = rotation * .pi / 180
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)
        let dx = (p0.x - p1.x) / 2
        let dy = (p0.y - p1.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy
        let y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 {
            rx *= sqrt(lambda)
            ry *= sqrt(lambda)
        }
        let numerator = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var factor = sqrt(max(0, numerator / denominator))
        if largeArc == sweep { factor = -factor }
        let cx1 = factor * rx * y1 / ry
        let cy1 = -factor * ry * x1 / rx
        let cx = cosPhi * cx1 - sinPhi * cy1 + (p0.x + p1.x) / 2
        let cy = sinPhi * cx1 + cosPhi * cy1 + (p0.y + p1.y) / 2

        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let sign: CGFloat = ux * vy - uy * vx < 0 ? -1 : 1
            let dot = ux * vx + uy * vy
            let length = sqrt(ux * ux + uy * uy) * sqrt(vx * vx + vy * vy)
            return sign * acos(min(1, max(-1, dot / length)))
        }
        let theta1 = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var delta = angle((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep && delta > 0 { delta -= 2 * .pi }
        if sweep && delta < 0 { delta += 2 * .pi }

        let segments = Int(ceil(abs(delta) / (.pi / 2)))
        let step = delta / CGFloat(segments)
        let kappa = 4.0 / 3.0 * tan(step / 4)
        var theta = theta1
        func point(_ t: CGFloat) -> CGPoint {
            CGPoint(
                x: cx + rx * cos(t) * cosPhi - ry * sin(t) * sinPhi,
                y: cy + rx * cos(t) * sinPhi + ry * sin(t) * cosPhi
            )
        }
        func derivative(_ t: CGFloat) -> CGPoint {
            CGPoint(
                x: -rx * sin(t) * cosPhi - ry * cos(t) * sinPhi,
                y: -rx * sin(t) * sinPhi + ry * cos(t) * cosPhi
            )
        }
        for _ in 0..<segments {
            let next = theta + step
            let start = point(theta)
            let end = point(next)
            let d1 = derivative(theta)
            let d2 = derivative(next)
            path.addCurve(
                to: end,
                control1: CGPoint(x: start.x + kappa * d1.x, y: start.y + kappa * d1.y),
                control2: CGPoint(x: end.x - kappa * d2.x, y: end.y - kappa * d2.y)
            )
            theta = next
        }
    }

    private enum Token {
        case command(Character)
        case number(CGFloat)
    }

    private struct Tokenizer {
        let chars: [Character]
        var index = 0
        var previous = 0

        init(_ string: String) {
            chars = Array(string)
        }

        mutating func skipSeparators() {
            while index < chars.count, chars[index] == " " || chars[index] == "," || chars[index] == "\n" {
                index += 1
            }
        }

        mutating func pushBack() {
            index = previous
        }

        mutating func nextCommandOrNumber() -> Token? {
            skipSeparators()
            previous = index
            guard index < chars.count else { return nil }
            let c = chars[index]
            if c.isLetter {
                index += 1
                return .command(c)
            }
            return number().map(Token.number)
        }

        mutating func flag() -> Bool? {
            skipSeparators()
            guard index < chars.count else { return nil }
            let c = chars[index]
            guard c == "0" || c == "1" else { return nil }
            index += 1
            return c == "1"
        }

        mutating func number() -> CGFloat? {
            skipSeparators()
            let begin = index
            var seenDot = false
            var seenExponent = false
            if index < chars.count, chars[index] == "-" || chars[index] == "+" { index += 1 }
            while index < chars.count {
                let c = chars[index]
                if c.isNumber {
                    index += 1
                } else if c == ".", !seenDot, !seenExponent {
                    seenDot = true
                    index += 1
                } else if c == "e" || c == "E", !seenExponent {
                    seenExponent = true
                    index += 1
                    if index < chars.count, chars[index] == "-" || chars[index] == "+" { index += 1 }
                } else {
                    break
                }
            }
            guard index > begin, let value = Double(String(chars[begin..<index])) else {
                index = begin
                return nil
            }
            return CGFloat(value)
        }

        mutating func point() -> CGPoint? {
            guard let x = number(), let y = number() else { return nil }
            return CGPoint(x: x, y: y)
        }
    }
}
