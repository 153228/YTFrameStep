import SwiftUI
import UIKit

@available(iOS 26.0, *)
@objc(YTEdgePanelBridge)
final class EdgePanelBridge: NSObject, ObservableObject {
    struct Playback: Equatable {
        var phase = PanelPhase.playing
        var enabled: [String: Bool] = [:]
        var origin = false
        var samplingTransport = true
        var saveFeedbackPending = false
    }

    @Published var layout: PanelLayout
    @Published private(set) var playback = Playback()
    @Published private(set) var sideOpacity = 0.0
    @Published private(set) var verticalPosition: CGFloat = 0.5
    @Published private(set) var successes: [PanelButton: UUID] = [:]
    @Published private(set) var restoringSaveIcon: UUID?
    @Published var choosingEndpoint = false
    private var endpointChoice: ((Bool) -> Void)?
    private(set) var transitioning = false
    let activate: (String) -> Void

    @objc(initWithLayoutData:activate:)
    init?(layoutData: Data, activate: @escaping (String) -> Void) {
        guard var layout = try? PanelLayout.load(layoutData) else { return nil }
        layout.edge = 0
        layout.left = true
        self.layout = layout
        self.activate = activate
        super.init()
    }

    @objc func makeController() -> UIViewController {
        UIHostingController(rootView: EdgePluginPanel(model: self).ignoresSafeArea())
    }

    @objc(updateWithState:)
    func update(state: NSDictionary) {
        let next = Playback(
            phase: PanelPhase(rawValue: state["phase"] as? String ?? "") ?? .playing,
            enabled: state["enabled"] as? [String: Bool] ?? [:],
            origin: state["origin"] as? Bool ?? false,
            samplingTransport: state["samplingTransport"] as? Bool ?? false,
            saveFeedbackPending: state["saveFeedbackPending"] as? Bool ?? false
        )
        if playback != next { playback = next }
    }

    @objc(containsPoint:viewport:)
    func contains(_ point: CGPoint, viewport: CGSize) -> Bool {
        let canvas = SlotCanvas(layout: layout, phase: playback.phase, viewport: viewport)
        let local = CGPoint(x: (point.x - canvas.leading) / canvas.fit,
                            y: (point.y - top(canvas, viewport: viewport)) / canvas.fit)
        return touchZone(canvas).contains(local)
    }

    func touchZone(_ canvas: SlotCanvas) -> CGRect {
        canvas.backgrounds.reduce(CGRect.null) { $0.union($1.frame) }
    }

    @objc func resetDocking() {
        layout.left = true
        verticalPosition = 0.5
    }

    func travel(_ canvas: SlotCanvas, viewport: CGSize) -> CGFloat {
        max(0, viewport.height - canvas.size.height * canvas.fit)
    }

    func top(_ canvas: SlotCanvas, viewport: CGSize) -> CGFloat {
        verticalPosition * travel(canvas, viewport: viewport)
    }

    func move(to position: CGFloat) {
        verticalPosition = min(1, max(0, position))
    }

    var speeds: PanelAnimationSpeeds { layout.animationSpeeds ?? .init() }

    private func fade(to opacity: Double, completion: @escaping () -> Void) {
        let incoming = opacity > sideOpacity
        let speed = speeds.swap.rate
        if UIAccessibility.isReduceMotionEnabled || sideOpacity == opacity {
            sideOpacity = opacity
            completion()
            return
        }
        let animation = incoming ? Animation.easeIn(duration: 0.18 / speed) : .easeOut(duration: 0.16 / speed)
        withAnimation(animation, completionCriteria: .removed) {
            sideOpacity = opacity
        } completion: { completion() }
    }

    @objc func reveal() {
        guard !transitioning else { return }
        transitioning = true
        fade(to: 1) { self.transitioning = false }
    }

    @objc(dismissWithCompletion:)
    func dismiss(completion: @escaping () -> Void) {
        guard !transitioning else { return }
        transitioning = true
        fade(to: 0) {
            self.transitioning = false
            completion()
        }
    }

    func swap() {
        guard !transitioning else { return }
        transitioning = true
        fade(to: 0) {
            self.layout.left.toggle()
            self.activate("swap")
            self.fade(to: 1) { self.transitioning = false }
        }
    }

    @objc(requestEndpointChoice:)
    func requestEndpointChoice(_ callback: @escaping (Bool) -> Void) {
        endpointChoice = callback
        choosingEndpoint = true
    }

    func chooseEndpoint(_ first: Bool) {
        let callback = endpointChoice
        endpointChoice = nil
        callback?(first)
    }

    func cancelEndpointChoice() { endpointChoice = nil }

    @objc(showSuccess:)
    func showSuccess(_ key: String) {
        guard let button = PanelButton(rawValue: key), button.hasSuccessState else { return }
        let token = UUID()
        let animation = UIAccessibility.isReduceMotionEnabled ? nil : layout.style(button).resolvedReplacementEffect.transitionAnimation
        withAnimation(animation, completionCriteria: .removed) {
            successes[button] = token
        } completion: {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard let self, self.successes[button] == token else { return }
                if button == .save { self.restoringSaveIcon = token }
                withAnimation(animation, completionCriteria: .removed) {
                    _ = self.successes.removeValue(forKey: button)
                } completion: {
                    if self.restoringSaveIcon == token { self.restoringSaveIcon = nil }
                }
            }
        }
    }

    func state(for button: PanelButton) -> Int {
        switch button {
        case .transport: playback.phase == .playing ? 0 : 1
        case .origin: playback.origin ? 1 : 0
        case .swap: layout.left ? 0 : 1
        default: successes[button] == nil ? 0 : 1
        }
    }
}

@available(iOS 26.0, *)
private struct EdgePluginPanel: View {
    private struct DragSession {
        let horizontal: Bool
        let initialPosition: CGFloat
    }

    @ObservedObject var model: EdgePanelBridge
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @GestureState private var dragging = false
    @State private var dragSession: DragSession?
    @State private var suppressTapUntil = Date.distantPast
    @State private var symbolTriggers: [PanelButton: Int] = [:]
    @State private var cellPresses: [String: Int] = [:]

    var body: some View {
        GeometryReader { proxy in
            panel(viewport: proxy.size)
        }
        .onChange(of: dragging) { _, active in
            if !active { dragSession = nil }
        }
        .confirmationDialog("更新片段端点", isPresented: $model.choosingEndpoint, titleVisibility: .visible) {
            Button("设为起点") { model.chooseEndpoint(true) }
            Button("设为终点") { model.chooseEndpoint(false) }
            Button("取消", role: .cancel) { model.cancelEndpointChoice() }
        }
    }

    private func panel(viewport: CGSize) -> some View {
        let canvas = SlotCanvas(layout: model.layout, phase: model.playback.phase, viewport: viewport)
        let travel = model.travel(canvas, viewport: viewport)
        let top = model.top(canvas, viewport: viewport)
        let touchZone = model.touchZone(canvas)
        return ZStack(alignment: .topLeading) {
            if !touchZone.isNull {
                Color.clear
                    .frame(width: touchZone.width, height: touchZone.height)
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .position(x: touchZone.midX, y: touchZone.midY)
                    .accessibilityHidden(true)
            }
            ForEach(canvas.backgrounds) { background in
                group(background, controls: canvas.controls)
                    .transition(transition(background.animated))
            }
        }
        .animation(reducedMotion ? nil : .easeInOut(duration: 0.22 / model.speeds.stage.rate),
                   value: model.playback.phase)
        .frame(width: canvas.size.width, height: canvas.size.height, alignment: .topLeading)
        .fixedSize()
        .scaleEffect(canvas.fit, anchor: .topLeading)
        .offset(x: canvas.leading, y: top)
        .opacity(model.sideOpacity)
        .simultaneousGesture(drag(travel: travel))
    }

    private func drag(travel: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($dragging) { _, state, transaction in
                transaction.animation = nil
                state = true
            }
            .onChanged { value in
                suppressTapUntil = .now.addingTimeInterval(0.15)
                guard !model.transitioning else { return }
                let motion = value.translation
                if dragSession == nil {
                    dragSession = DragSession(horizontal: abs(motion.width) > abs(motion.height),
                                              initialPosition: model.verticalPosition)
                }
                if let session = dragSession, !session.horizontal, travel > 0 {
                    model.move(to: session.initialPosition + motion.height / travel)
                }
            }
            .onEnded { value in
                suppressTapUntil = .now.addingTimeInterval(0.15)
                let session = dragSession
                dragSession = nil
                guard !model.transitioning else { return }
                let motion = value.translation
                let inward = model.layout.left ? motion.width : -motion.width
                let horizontal = session?.horizontal ?? (abs(motion.width) > abs(motion.height))
                if horizontal && abs(inward) >= 22 && abs(motion.width) > 1.15 * abs(motion.height) {
                    if inward > 0 { model.swap() }
                    else { model.activate("close") }
                } else if !horizontal {
                    if let session, travel > 0 { model.move(to: session.initialPosition + motion.height / travel) }
                    model.activate("move")
                }
            }
    }

    private func group(_ background: SlotCanvas.Background, controls: [SlotCanvas.Control]) -> some View {
        let members = controls.filter { background.slotIDs.contains($0.slotID) }
        let bounds = members.reduce(background.frame) { $0.union($1.frame) }
        let anchor = UnitPoint(x: (background.frame.midX - bounds.minX) / bounds.width,
                               y: (background.frame.midY - bounds.minY) / bounds.height)
        let trigger = background.slotIDs.reduce(0) { $0 &+ cellPresses[$1, default: 0] }
        return ZStack(alignment: .topLeading) {
            surface(background)
                .position(x: background.frame.midX - bounds.minX, y: background.frame.midY - bounds.minY)
            ForEach(members) { member in
                button(member)
                    .position(x: member.frame.midX - bounds.minX, y: member.frame.midY - bounds.minY)
                    .transition(transition(member.animated))
            }
        }
        .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
        .modifier(PanelPressEffect(trigger: reducedMotion ? 0 : trigger, anchor: anchor))
        .offset(x: bounds.minX, y: bounds.minY)
    }

    private func surface(_ background: SlotCanvas.Background) -> some View {
        let style = model.layout.surface ?? PanelSurfaceSettings()
        let radius = min(background.radius, min(background.frame.width, background.frame.height) / 2)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return shape.fill(Color.black.opacity(style.opacity))
            .frame(width: background.frame.width, height: background.frame.height)
            .shadow(color: Color.black.opacity(style.shadowOpacity), radius: style.shadowRadius)
            .contentShape(shape)
            .accessibilityHidden(true)
    }

    private func button(_ item: SlotCanvas.Control) -> some View {
        let button = item.button
        let style = model.layout.style(button)
        let state = model.state(for: button)
        let tint = button.symbolColor(state, customHex: style.colors[String(state)])
        let feedback = model.successes[button] != nil
        let available = model.playback.enabled[button.rawValue] == true
        let keepSaveColor = button == .save && (model.playback.saveFeedbackPending || model.restoringSaveIcon != nil)
        return Button {
            guard !model.transitioning, !dragging, Date.now >= suppressTapUntil else { return }
            guard available, !feedback else { return }
            cellPresses[item.slotID, default: 0] += 1
            symbolTriggers[button, default: 0] += 1
            model.activate(button.rawValue)
        } label: {
            Color.clear
                .frame(width: item.frame.width, height: item.frame.height)
                .contentShape(Rectangle())
                .overlay {
                    PanelButtonFace(button: button, state: state, style: style, fallback: tint,
                                    enabled: available || feedback || keepSaveColor, trigger: symbolTriggers[button, default: 0],
                                    usesExternalTransition: button.hasSuccessState)
                        .opacity(button == .transport && model.playback.samplingTransport ? 0 : 1)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(button.names[state].label)
        .accessibilityAddTraits(available && !feedback ? [] : .isStaticText)
    }

    private func transition(_ enabled: Bool) -> AnyTransition {
        guard enabled else { return .identity }
        if reducedMotion || model.layout.operationTransition == .fade { return .opacity }
        return .opacity.combined(with: .scale(scale: 0.92))
            .combined(with: .offset(x: model.layout.left ? -3 : 3, y: 0))
    }
}
