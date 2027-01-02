import MemwhereCore
import SwiftUI

struct Slab: Identifiable {
    var id: String
    var layer: Layer
    /// Bytes or thousandths of a core: only the proportions matter.
    var amount: UInt64
    var frame: CGRect = .zero
    var shade: Double = 1
}

/// Memory drawn to scale as a core sample: one slab per layer, or per group once zoomed in.
struct CoreSample: View {
    var slabs: [Slab]
    var highlighted: String?

    static func layout(_ slabs: [Slab], height: CGFloat, width: CGFloat) -> [Slab] {
        let total = max(1, slabs.reduce(0) { $0 + Double($1.amount) })
        var y: CGFloat = 0
        return slabs.map { slab in
            var slab = slab
            let slabHeight = CGFloat(Double(slab.amount) / total) * height
            slab.frame = CGRect(x: 0, y: y, width: width, height: slabHeight)
            y += slabHeight
            return slab
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(slabs) { slab in
                Group {
                    switch slab.layer {
                    case .free: Rectangle().strokeBorder(Color.hairline, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    case .kernel: Hatch().stroke(slab.layer.color, lineWidth: 1).background(slab.layer.color.opacity(0.18)).clipped()
                    default: Rectangle().fill(slab.layer.color.opacity(slab.shade))
                    }
                }
                .frame(width: slab.frame.width, height: max(1, slab.frame.height - 1.5))
                .opacity(highlighted == nil || highlighted == slab.id ? 1 : 0.35)
                .offset(y: slab.frame.minY)
            }
        }
        .accessibilityHidden(true) // The list beside it says the same thing.
    }
}

struct Hatch: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += 6
        }
        return path
    }
}
