import SwiftUI

struct SparklineView: View {
    let values: [Double]
    let tint: Color

    var body: some View {
        Canvas { context, size in
            guard values.count >= 2 else {
                let midY = size.height * 0.8
                var line = Path()
                line.move(to: CGPoint(x: 0, y: midY))
                line.addLine(to: CGPoint(x: size.width, y: midY))
                context.stroke(line, with: .color(tint.opacity(0.25)), lineWidth: 1)
                return
            }

            let stepX = size.width / CGFloat(max(1, values.count - 1))
            let padY: CGFloat = 2
            let usableH = max(1, size.height - padY * 2)

            func point(at i: Int) -> CGPoint {
                let v = min(100, max(0, values[i]))
                let x = CGFloat(i) * stepX
                let y = padY + usableH * (1.0 - CGFloat(v / 100.0))
                return CGPoint(x: x, y: y)
            }

            var strokePath = Path()
            strokePath.move(to: point(at: 0))
            for i in 1..<values.count {
                strokePath.addLine(to: point(at: i))
            }

            var fillPath = strokePath
            fillPath.addLine(to: CGPoint(x: size.width, y: size.height))
            fillPath.addLine(to: CGPoint(x: 0, y: size.height))
            fillPath.closeSubpath()

            context.fill(
                fillPath,
                with: .linearGradient(
                    Gradient(colors: [tint.opacity(0.28), tint.opacity(0.02)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )
            context.stroke(strokePath, with: .color(tint), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .frame(height: 26)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}
