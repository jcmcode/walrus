import SwiftUI

/// Minimal SVG path `d` parser: M L H V C S Q T A Z, absolute and relative.
enum SVGPath {
  static func parse(_ d: String) -> Path {
    var p = Path()
    let chars = Array(d.unicodeScalars)
    var i = 0
    func isDigit(_ c: Unicode.Scalar) -> Bool { c.value >= 48 && c.value <= 57 }
    func skip() { while i < chars.count, chars[i] == " " || chars[i] == "," || chars[i] == "\n" || chars[i] == "\t" { i += 1 } }
    func number() -> CGFloat? {
      skip()
      let start = i
      if i < chars.count, chars[i] == "-" || chars[i] == "+" { i += 1 }
      var dot = false
      while i < chars.count {
        let c = chars[i]
        if isDigit(c) { i += 1 }
        else if c == ".", !dot { dot = true; i += 1 }
        else if c == "e" || c == "E" {
          i += 1
          if i < chars.count, chars[i] == "-" || chars[i] == "+" { i += 1 }
        } else { break }
      }
      guard i > start else { return nil }
      var s = ""
      s.unicodeScalars.append(contentsOf: chars[start..<i])
      return Double(s).map { CGFloat($0) }
    }
    func flag() -> Bool? {
      skip()
      guard i < chars.count, chars[i] == "0" || chars[i] == "1" else { return nil }
      defer { i += 1 }
      return chars[i] == "1"
    }
    var cur = CGPoint.zero, start = CGPoint.zero
    var lastC: CGPoint?, lastQ: CGPoint?
    var cmd: Character = "M"
    while true {
      skip()
      guard i < chars.count else { break }
      let c = Character(chars[i])
      if c.isLetter { cmd = c; i += 1 } else if cmd == "M" { cmd = "L" } else if cmd == "m" { cmd = "l" }
      let rel = cmd.isLowercase
      let base = cur
      func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { rel ? CGPoint(x: base.x + x, y: base.y + y) : CGPoint(x: x, y: y) }
      var newC: CGPoint?, newQ: CGPoint?
      switch cmd.uppercased().first! {
      case "M":
        guard let x = number(), let y = number() else { return p }
        cur = pt(x, y); start = cur; p.move(to: cur)
      case "L":
        guard let x = number(), let y = number() else { return p }
        cur = pt(x, y); p.addLine(to: cur)
      case "H":
        guard let x = number() else { return p }
        cur.x = rel ? cur.x + x : x; p.addLine(to: cur)
      case "V":
        guard let y = number() else { return p }
        cur.y = rel ? cur.y + y : y; p.addLine(to: cur)
      case "C":
        guard let a = number(), let b = number(), let c2 = number(), let d2 = number(), let x = number(), let y = number() else { return p }
        let c1 = pt(a, b), cc = pt(c2, d2), e = pt(x, y)
        p.addCurve(to: e, control1: c1, control2: cc); newC = cc; cur = e
      case "S":
        guard let c2 = number(), let d2 = number(), let x = number(), let y = number() else { return p }
        let c1 = lastC.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
        let cc = pt(c2, d2), e = pt(x, y)
        p.addCurve(to: e, control1: c1, control2: cc); newC = cc; cur = e
      case "Q":
        guard let a = number(), let b = number(), let x = number(), let y = number() else { return p }
        let q = pt(a, b), e = pt(x, y)
        p.addQuadCurve(to: e, control: q); newQ = q; cur = e
      case "T":
        guard let x = number(), let y = number() else { return p }
        let q = lastQ.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
        let e = pt(x, y)
        p.addQuadCurve(to: e, control: q); newQ = q; cur = e
      case "A":
        guard let rx = number(), let ry = number(), let rot = number(), let large = flag(), let sweep = flag(),
              let x = number(), let y = number() else { return p }
        let e = pt(x, y)
        addArc(&p, from: cur, to: e, rx: rx, ry: ry, rotation: rot, large: large, sweep: sweep)
        cur = e
      case "Z":
        p.closeSubpath(); cur = start
      default:
        return p
      }
      lastC = newC; lastQ = newQ
    }
    return p
  }

  /// SVG endpoint-arc to cubic Béziers (SVG spec F.6.5).
  private static func addArc(_ p: inout Path, from a: CGPoint, to b: CGPoint, rx rx0: CGFloat, ry ry0: CGFloat,
                             rotation: CGFloat, large: Bool, sweep: Bool) {
    var rx = abs(rx0), ry = abs(ry0)
    if a == b { return }
    if rx == 0 || ry == 0 { p.addLine(to: b); return }
    let phi = rotation * .pi / 180, cp = cos(phi), sp = sin(phi)
    let dx = (a.x - b.x) / 2, dy = (a.y - b.y) / 2
    let x1 = cp * dx + sp * dy, y1 = -sp * dx + cp * dy
    let lam = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
    if lam > 1 { rx *= sqrt(lam); ry *= sqrt(lam) }
    let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
    let den = rx * rx * y1 * y1 + ry * ry * x1 * x1
    var co = den == 0 ? 0 : sqrt(max(0, num / den))
    if large == sweep { co = -co }
    let cxp = co * rx * y1 / ry, cyp = -co * ry * x1 / rx
    let cx = cp * cxp - sp * cyp + (a.x + b.x) / 2
    let cy = sp * cxp + cp * cyp + (a.y + b.y) / 2
    func ang(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
      atan2(ux * vy - uy * vx, ux * vx + uy * vy)
    }
    let th1 = ang(1, 0, (x1 - cxp) / rx, (y1 - cyp) / ry)
    var dth = ang((x1 - cxp) / rx, (y1 - cyp) / ry, (-x1 - cxp) / rx, (-y1 - cyp) / ry)
    if !sweep && dth > 0 { dth -= 2 * .pi } else if sweep && dth < 0 { dth += 2 * .pi }
    let n = max(1, Int(ceil(abs(dth) / (.pi / 2))))
    let step = dth / CGFloat(n)
    let t = 4 / 3 * tan(step / 4)
    var th = th1
    func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
      CGPoint(x: cx + cp * rx * x - sp * ry * y, y: cy + sp * rx * x + cp * ry * y)
    }
    for _ in 0..<n {
      let c1 = cos(th), s1 = sin(th), c2 = cos(th + step), s2 = sin(th + step)
      p.addCurve(to: map(c2, s2),
                 control1: map(c1 - t * s1, s1 + t * c1),
                 control2: map(c2 + t * s2, s2 - t * c2))
      th += step
    }
  }
}
