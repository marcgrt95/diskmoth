// Zeichnet den Schriftzug „DiskMoth“ aus eigenen Konturen, ohne Schriftdatei.
// Ausgabe: Breite in Zeile 1, SVG-Pfad in Zeile 2. Grundlinie y = 700, Versalhöhe 700.
import CoreGraphics
let W: CGFloat = 108            // Stammbreite
let X: CGFloat = 512            // x-Höhe
func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGPath { CGPath(rect: CGRect(x: x, y: y, width: w, height: h), transform: nil) }
func poly(_ p: [CGPoint]) -> CGPath { let m = CGMutablePath(); m.addLines(between: p); m.closeSubpath(); return m }
func line(_ w: CGFloat, _ build: (CGMutablePath) -> Void) -> CGPath {
    let m = CGMutablePath(); build(m)
    return m.copy(strokingWithWidth: w, lineCap: .butt, lineJoin: .round, miterLimit: 4)
}
// Superellipse: etwas voller als ein Kreisbogen
func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ k: CGFloat = 0.6) -> CGPath {
    let m = CGMutablePath(), a = w/2, b = h/2, cx = x+a, cy = y+b
    m.move(to: pt(cx+a, cy))
    m.addCurve(to: pt(cx, cy+b), control1: pt(cx+a, cy+b*k), control2: pt(cx+a*k, cy+b))
    m.addCurve(to: pt(cx-a, cy), control1: pt(cx-a*k, cy+b), control2: pt(cx-a, cy+b*k))
    m.addCurve(to: pt(cx, cy-b), control1: pt(cx-a, cy-b*k), control2: pt(cx-a*k, cy-b))
    m.addCurve(to: pt(cx+a, cy), control1: pt(cx+a*k, cy-b), control2: pt(cx+a, cy-b*k))
    m.closeSubpath(); return m
}
func bowl(_ x0: CGFloat, _ xs: CGFloat, _ x1: CGFloat, _ y0: CGFloat, _ y1: CGFloat) -> CGPath {
    let m = CGMutablePath(), b = (y1-y0)/2, k: CGFloat = 0.58
    m.move(to: pt(x0, y0)); m.addLine(to: pt(xs, y0))
    m.addCurve(to: pt(x1, y0+b), control1: pt(xs+(x1-xs)*k, y0), control2: pt(x1, y0+b*(1-k)))
    m.addCurve(to: pt(xs, y1), control1: pt(x1, y1-b*(1-k)), control2: pt(xs+(x1-xs)*k, y1))
    m.addLine(to: pt(x0, y1)); m.closeSubpath(); return m
}
// Zeichen: (Form, Dickte)
let D = bowl(0, 236, 588, 0, 700).subtracting(bowl(W, 232, 476, 96, 604))
let i = rect(0, 0, W, X).union(CGPath(ellipseIn: CGRect(x: W/2-64, y: 598, width: 128, height: 128), transform: nil))
let s = line(99) { m in
    m.move(to: pt(372, 352))
    m.addCurve(to: pt(212, 472), control1: pt(362, 428), control2: pt(300, 472))
    m.addCurve(to: pt(62, 367), control1: pt(122, 472), control2: pt(62, 432))
    m.addCurve(to: pt(214, 261), control1: pt(62, 298), control2: pt(128, 279))
    m.addCurve(to: pt(371, 148), control1: pt(304, 242), control2: pt(371, 222))
    m.addCurve(to: pt(212, 40), control1: pt(371, 82), control2: pt(308, 40))
    m.addCurve(to: pt(46, 168), control1: pt(112, 40), control2: pt(52, 86))
}
let k = rect(0, 0, W, 700)
    .union(poly([pt(W-4, 172), pt(W-4, 306), pt(302, X), pt(436, X)]))
    .union(poly([pt(176, 262), pt(254, 338), pt(456, 0), pt(328, 0)]))
let M = poly([pt(0,0), pt(0,700), pt(150,700), pt(374,212), pt(598,700), pt(748,700), pt(748,0), pt(640,0), pt(640,486), pt(417,0), pt(331,0), pt(108,486), pt(108,0)])
let o = oval(0, -12, 536, 536).subtracting(oval(W+2, 84, 312, 344))
let t = rect(0, 418, 326, 94).union(line(W) { m in
    m.move(to: pt(152, 650)); m.addLine(to: pt(152, 176))
    m.addCurve(to: pt(268, 46), control1: pt(152, 88), control2: pt(186, 46))
    m.addLine(to: pt(326, 46))
})
let h = rect(0, 0, W, 700).union(line(W) { m in
    m.move(to: pt(54, 268))
    m.addCurve(to: pt(248, 470), control1: pt(54, 392), control2: pt(132, 470))
    m.addCurve(to: pt(414, 290), control1: pt(360, 470), control2: pt(414, 402))
    m.addLine(to: pt(414, 0))
})
let folge: [(CGPath, CGFloat)] = [(D, 588+58), (i, W+46), (s, 422+58), (k, 456+46), (M, 748+52), (o, 536+20), (t, 326+60), (h, 468)]
var x: CGFloat = 0; let all = CGMutablePath()
for (p, adv) in folge { all.addPath(p.normalized(), transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: x, ty: 700)); x += adv }
var out = ""
let n = { (q: CGPoint) in "\((q.x*10).rounded()/10) \((q.y*10).rounded()/10)" }
all.applyWithBlock { e in let a = e.pointee.points
    switch e.pointee.type {
    case .moveToPoint: out += "M\(n(a[0]))"
    case .addLineToPoint: out += "L\(n(a[0]))"
    case .addQuadCurveToPoint: out += "Q\(n(a[0])) \(n(a[1]))"
    case .addCurveToPoint: out += "C\(n(a[0])) \(n(a[1])) \(n(a[2]))"
    case .closeSubpath: out += "Z"
    @unknown default: break }
}
print(Int(x)); print(out.replacing(".0", with: ""))
