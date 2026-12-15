#if canImport(UIKit)
import UIKit

/// 各纸叶共用最底层的静态书页。双页两侧可从不同书组取样。
@MainActor
final class PaperBookTurnBackdrop: UIView {
    private let left = CALayer()
    private let right = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        [left, right].forEach { page in
            page.isOpaque = true
            page.contentsGravity = .resize
            layer.addSublayer(page)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// - Parameters: settled: 最早一层纸页下方保留的静态半页；uncovered: 新近揭开的底页。
    ///   spread: 是否中央双页；workingSideIsRight: 纸页从右侧抬起；direction: 翻页方向。
    func update(settled: CGImage, uncovered: CGImage, spread: Bool,
                workingSideIsRight: Bool, direction: PageTurnDirection, axis: PageTurnAxis = .horizontal) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        right.isHidden = !spread
        if spread {
            let horizontal = axis == .horizontal
            let scale = max(1, window?.screen.scale ?? traitCollection.displayScale)
            let extent = horizontal ? bounds.width : bounds.height
            let split = floor((extent * scale).rounded() / 2) / scale
            let halves = bounds.divided(atDistance: split, from: horizontal ? .minXEdge : .minYEdge)
            left.frame = halves.slice
            right.frame = halves.remainder
            left.contentsRect = horizontal ? CGRect(x: 0, y: 0, width: 0.5, height: 1)
                                           : CGRect(x: 0, y: 0, width: 1, height: 0.5)
            right.contentsRect = horizontal ? CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
                                            : CGRect(x: 0, y: 0.5, width: 1, height: 0.5)
            left.contents = workingSideIsRight ? settled : uncovered
            right.contents = workingSideIsRight ? uncovered : settled
        } else {
            left.frame = bounds
            left.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            left.contents = direction == .next ? uncovered : settled
            right.contents = nil
        }
    }
}
#endif
