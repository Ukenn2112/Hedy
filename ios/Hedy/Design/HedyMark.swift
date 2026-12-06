import SwiftUI

/// The Hedy mark (design/logo/hedy-mark.svg): a house outline with a dot, drawn
/// on a 256-unit grid and scaled to fit the rect, centred. Outline and hole wind
/// in opposite directions, so it fills correctly with either rule; fill it with
/// `FillStyle(eoFill: true)` as the SVG does.
struct HedyMark: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 256
        let r2 = CGFloat(2).squareRoot()
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

        var path = Path()

        // Outline: walls x 67/189, roof at 45° to a peak rounded around (128, 44),
        // eaves r 9, base y 225 with r 27 corners.
        let peak = 44 - 9 * r2            // the outer roof lines meet here
        let eave = peak + 61              // where the roof meets the walls
        path.move(to: p(67, 198))
        path.addArc(tangent1End: p(67, eave), tangent2End: p(128, peak), radius: 9)
        path.addArc(tangent1End: p(128, peak), tangent2End: p(189, eave), radius: 9)
        path.addArc(tangent1End: p(189, eave), tangent2End: p(189, 225), radius: 9)
        path.addArc(tangent1End: p(189, 225), tangent2End: p(67, 225), radius: 27)
        path.addArc(tangent1End: p(67, 225), tangent2End: p(67, eave), radius: 27)
        path.closeSubpath()

        // Hole: sharp roof and eaves, r 9 corners at the base (y 207).
        let innerPeak = 44 + 9 * r2
        let innerEave = innerPeak + 43
        path.move(to: p(128, innerPeak))
        path.addLine(to: p(85, innerEave))
        path.addArc(tangent1End: p(85, 207), tangent2End: p(171, 207), radius: 9)
        path.addArc(tangent1End: p(171, 207), tangent2End: p(171, innerEave), radius: 9)
        path.addLine(to: p(171, innerEave))
        path.closeSubpath()

        // Dot.
        path.addEllipse(in: CGRect(x: 116, y: 166, width: 24, height: 24))

        let side = 256 * scale
        return path.applying(
            CGAffineTransform(translationX: rect.midX - side / 2, y: rect.midY - side / 2)
                .scaledBy(x: scale, y: scale))
    }
}

/// The mark at a given size, in the current foreground style. With `drawsIn`
/// it traces its outline on first appearance, then fills (about 1.1 s); with
/// Reduce Motion it only fades in.
struct HedyMarkView: View {
    var size: CGFloat = 44
    var drawsIn = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var traced: CGFloat
    @State private var filled: Bool

    init(size: CGFloat = 44, drawsIn: Bool = false) {
        self.size = size
        self.drawsIn = drawsIn
        _traced = State(initialValue: drawsIn ? 0 : 1)
        _filled = State(initialValue: !drawsIn)
    }

    var body: some View {
        ZStack {
            // Half the wall thickness (18 of 256 units), so the traced lines
            // sit inside the shape the fill then completes.
            HedyMark()
                .trim(from: 0, to: traced)
                .stroke(style: StrokeStyle(lineWidth: size * 9 / 256, lineCap: .round, lineJoin: .round))
                .opacity(filled ? 0 : 1)
            HedyMark()
                .fill(style: FillStyle(eoFill: true))
                .opacity(filled ? 1 : 0)
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: "Hedy"))
        .accessibilityAddTraits(.isImage)
        .onAppear {
            guard !filled else { return }
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.4)) { filled = true }
                return
            }
            withAnimation(.easeInOut(duration: 0.85).delay(0.1)) {
                traced = 1
            } completion: {
                withAnimation(.easeOut(duration: 0.25)) { filled = true }
            }
        }
    }
}

#Preview {
    HStack(spacing: 24) {
        HedyMarkView(size: 44)
        HedyMarkView(size: 120, drawsIn: true)
    }
    .padding()
}
