import QuartzCore
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

@MainActor
final class ClipSwipeMaskTracking: NSObject {
    private final class Marker {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    private weak var scroll: UIScrollView?
    private weak var observer: ClipSwipeMaskObserver?
    private var markers: [String: Marker] = [:]
    private var pendingVerticalRow: String?
    private var activeRow: String?
    private var displayLink: CADisplayLink?
    private var deadline: CFTimeInterval = 0
    private weak var correctedMask: CALayer?
    private var lastMaskY: CGFloat?
    private let alignmentKey = "YTPanel.verticalSwipeViewport"

    func register(_ view: UIView, row: String) {
        guard view.window != nil else { return }
        var ancestor = view.superview
        while let element = ancestor {
            if let viewport = element as? UIScrollView {
                connect(viewport)
                if markers[row]?.view !== view { markers[row] = Marker(view) }
                return
            }
            ancestor = element.superview
        }
    }

    func unregister(_ view: UIView, row: String) {
        guard markers[row]?.view === view else { return }
        markers[row] = nil
    }

    private func connect(_ viewport: UIScrollView) {
        guard viewport !== scroll else { return }
        stopTracking()
        pendingVerticalRow = nil
        if let observer, let old = observer.view { old.removeGestureRecognizer(observer) }
        scroll = viewport
        markers = [:]
        let recognizer = ClipSwipeMaskObserver(target: nil, action: nil)
        recognizer.tracking = self
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        viewport.addGestureRecognizer(recognizer)
        observer = recognizer
    }

    func row(at point: CGPoint) -> String? {
        for (row, entry) in markers {
            guard let view = entry.view, let window = view.window else { continue }
            if view.convert(view.bounds, to: window).contains(point) { return row }
        }
        return nil
    }

    func detected(horizontal: Bool, row: String?, delta: CGPoint) {
        if horizontal {
            if delta.x < 0, let row { pendingVerticalRow = row }
        } else if let target = pendingVerticalRow {
            pendingVerticalRow = nil
            startTracking(row: target)
        }
    }

    private func startTracking(row: String) {
        stopTracking()
        guard let scroll, let marker = markers[row]?.view, marker.window != nil else { return }
        let rowBounds = marker.convert(marker.bounds, to: scroll)
        let isPartiallyVisible = rowBounds.minY < scroll.bounds.minY - 1 || rowBounds.maxY > scroll.bounds.maxY + 1
        guard isPartiallyVisible else { return }
        activeRow = row
        deadline = CACurrentMediaTime() + 2.2
        let link = CADisplayLink(target: self, selector: #selector(updateMask(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        displayLink = link
        updateMask(link)
        link.add(to: .main, forMode: .common)
    }

    private func stopTracking() {
        displayLink?.invalidate()
        displayLink = nil
        activeRow = nil
        clearMaskAlignment()
    }

    private func clearMaskAlignment() {
        correctedMask?.removeAnimation(forKey: alignmentKey)
        correctedMask = nil
        lastMaskY = nil
    }

    @objc private func updateMask(_ link: CADisplayLink) {
        guard let row = activeRow, let scroll, scroll.window != nil, CACurrentMediaTime() < deadline else {
            stopTracking()
            return
        }
        guard let marker = markers[row]?.view, marker.window != nil else {
            clearMaskAlignment()
            return
        }
        var ancestor = marker.superview
        while let view = ancestor, view !== scroll, !(view is UICollectionViewCell), !(view is UITableViewCell) {
            ancestor = view.superview
        }
        guard let cell = ancestor, cell !== scroll, let mask = cell.layer.mask,
              CATransform3DIsIdentity(mask.transform),
              abs(mask.bounds.width - scroll.bounds.width) < 2,
              abs(mask.bounds.height - scroll.bounds.height) < 2,
              mask.sublayers?.isEmpty != false else {
            clearMaskAlignment()
            return
        }
        if correctedMask !== mask { clearMaskAlignment(); correctedMask = mask }

        let viewportInCell = scroll.convert(scroll.bounds, to: cell)
        let desiredY = viewportInCell.minY + mask.frame.height * mask.anchorPoint.y
        let presentY = mask.presentation()?.position.y ?? mask.position.y
        if let lastMaskY, abs(lastMaskY - desiredY) < 0.25 { return }
        guard lastMaskY != nil || abs(presentY - desiredY) > 0.5 else { return }

        // Keep UIKit's horizontal transition and track only the viewport's vertical edge.
        let alignment = CABasicAnimation(keyPath: "position.y")
        alignment.fromValue = NSNumber(value: Double(desiredY))
        alignment.toValue = alignment.fromValue
        alignment.duration = 0.05
        alignment.fillMode = .both
        alignment.isRemovedOnCompletion = false
        mask.add(alignment, forKey: alignmentKey)
        lastMaskY = desiredY
    }
}

@MainActor
private final class ClipSwipeMaskObserver: UIGestureRecognizer {
    weak var tracking: ClipSwipeMaskTracking?
    private var start: CGPoint?
    private var startRow: String?
    private var detectedDirection = false

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func reset() {
        super.reset()
        start = nil
        startRow = nil
        detectedDirection = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard start == nil, let touch = touches.first, let window = view?.window else { return }
        let point = touch.location(in: window)
        start = point
        startRow = tracking?.row(at: point)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !detectedDirection, let start, let touch = touches.first, let window = view?.window else { return }
        let point = touch.location(in: window)
        let delta = CGPoint(x: point.x - start.x, y: point.y - start.y)
        guard hypot(delta.x, delta.y) >= 10 else { return }
        detectedDirection = true
        tracking?.detected(horizontal: abs(delta.x) > abs(delta.y), row: startRow, delta: delta)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
}

struct ClipSwipeMaskMarker: UIViewRepresentable {
    let row: String
    let tracking: ClipSwipeMaskTracking

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        marker.accessibilityElementsHidden = true
        marker.row = row
        marker.tracking = tracking
        return marker
    }

    func updateUIView(_ view: Marker, context: Context) {
        if view.row != row {
            view.tracking?.unregister(view, row: view.row)
            view.row = row
        }
        tracking.register(view, row: row)
    }

    static func dismantleUIView(_ view: Marker, coordinator: ()) {
        view.tracking?.unregister(view, row: view.row)
    }

    final class Marker: UIView {
        var row = ""
        weak var tracking: ClipSwipeMaskTracking?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { tracking?.unregister(self, row: row) }
            else { tracking?.register(self, row: row) }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            tracking?.register(self, row: row)
        }
    }
}

