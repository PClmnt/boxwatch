import SwiftUI

struct SparklineView: View {
    let values: [Double]
    let tint: Color

    var body: some View {
        Canvas { context, size in
            guard size.width > 4, size.height > 4 else { return }

            let padTop: CGFloat = 4
            let padBottom: CGFloat = 2
            let usableH = max(1, size.height - padTop - padBottom)

            let samples: [Double]
            if values.count >= 2 {
                samples = values
            } else if let v = values.first {
                samples = [v, v]
            } else {
                samples = [0, 0]
            }

            let peak = samples.max() ?? 0
            let ceiling = max(25.0, min(100.0, peak * 1.35))
            let stepX = size.width / CGFloat(max(1, samples.count - 1))

            let pts: [CGPoint] = samples.enumerated().map { idx, raw in
                let norm = min(ceiling, max(0, raw)) / ceiling
                let x = CGFloat(idx) * stepX
                let y = padTop + usableH * (1.0 - CGFloat(norm))
                return CGPoint(x: x, y: y)
            }

            var strokePath = Path()
            strokePath.move(to: pts[0])
            for i in 1..<pts.count {
                let prev = pts[i - 1]
                let curr = pts[i]
                let midX = (prev.x + curr.x) * 0.5
                strokePath.addCurve(
                    to: curr,
                    control1: CGPoint(x: midX, y: prev.y),
                    control2: CGPoint(x: midX, y: curr.y)
                )
            }

            var fillPath = strokePath
            fillPath.addLine(to: CGPoint(x: size.width, y: size.height))
            fillPath.addLine(to: CGPoint(x: 0, y: size.height))
            fillPath.closeSubpath()

            context.fill(
                fillPath,
                with: .linearGradient(
                    Gradient(colors: [tint.opacity(0.22), tint.opacity(0.0)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )

            context.stroke(
                strokePath,
                with: .color(tint.opacity(0.92)),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(height: 28)
    }
}
