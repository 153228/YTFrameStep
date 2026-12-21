import SwiftUI
import Symbols
import UIKit

@available(iOS 26.0, *)
enum PanelSurface {
    static let fill = Color.black.opacity(0.52)
}

@available(iOS 26.0, *)
struct PanelSurfaceSettings: Codable, Equatable {
    var opacity = 0.52
    var shadowOpacity = 0.24
    var shadowRadius = 4.0

    var valid: Bool {
        (0...1).contains(opacity) && (0...1).contains(shadowOpacity) && (0...24).contains(shadowRadius)
    }
}

@available(iOS 26.0, *)
enum IconWeight: String, Codable, CaseIterable, Identifiable {
    case ultraLight = "极细", thin = "纤细", light = "细", regular = "常规", medium = "中等"
    case semibold = "半粗", bold = "粗体", heavy = "特粗", black = "极粗"
    var id: Self { self }

    var fontWeight: Font.Weight {
        switch self {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        }
    }
}

@available(iOS 26.0, *)
enum PanelButton: String, Codable, CaseIterable, Identifiable {
    case back, transport, forward, mark, origin, jump, endpoint, save, clear
    case playClip, loop, stop, library, capture, swap, more, export, close, pin

    var id: Self { self }

    static let core: Set<PanelButton> = [.back, .transport, .forward]

    var names: [(label: String, symbol: String)] {
        switch self {
        case .back: [("后退", "backward.fill")]
        case .transport: [("暂停", "pause.fill"), ("播放", "play.fill")]
        case .forward: [("前进", "forward.fill")]
        case .mark: [("标记终点", "bookmark.fill")]
        case .origin: [("设为原点", "mappin"), ("清除原点", "mappin.and.ellipse")]
        case .jump: [("跳始", "backward.end.fill")]
        case .endpoint: [("更新端点", "viewfinder"), ("更新成功", "checkmark.circle.fill")]
        case .save: [("保存片段", "plus.circle.fill"), ("保存成功", "checkmark.circle.fill")]
        case .clear: [("清除草稿", "trash.fill")]
        case .playClip: [("播放片段", "play.rectangle.fill")]
        case .loop: [("循环片段", "repeat")]
        case .stop: [("暂停片段", "stop.fill"), ("停止循环", "stop.fill")]
        case .library: [("片段列表", "inset.filled.tophalf.bottomhalf.rectangle")]
        case .capture: [("取帧保存到相册", "camera.fill"), ("保存成功", "checkmark.circle.fill")]
        case .swap: [("换到右侧", "inset.filled.leadingthird.rectangle"),
                     ("换到左侧", "inset.filled.trailingthird.rectangle")]
        case .pin: [("打开常显", "sun.min"), ("关闭常显", "sun.max.fill")]
        case .more: [("更多", "ellipsis")]
        case .export: [("分享预览状态", "square.and.arrow.up")]
        case .close: [("关闭面板", "xmark")]
        }
    }

    var supportsHiddenIcon: Bool { self == .close || self == .pin }

    var hasSuccessState: Bool {
        [.capture, .save, .endpoint].contains(self)
    }

    var title: String {
        switch self {
        case .transport: "播放／暂停"
        case .mark: "标记终点"
        default: names[0].label
        }
    }

    private static let defaultSymbolColors: [PanelButton: [Int: Color]] = [
        .pin: [1: Color(red: 1, green: 0.84, blue: 0.23)]
    ]

    func symbolColor(_ state: Int, customHex: String?) -> Color {
        panelColor(customHex) ?? Self.defaultSymbolColors[self]?[state] ?? .white
    }
}

@available(iOS 26.0, *)
enum PanelMotion: String, Codable, CaseIterable, Identifiable {
    case none = "无", replace = "智能替换", bounce = "弹跳", pulse = "脉冲", relay = "三角接力"
    var id: Self { self }
}

@available(iOS 26.0, *)
enum PanelAnimationSpeed: String, Codable, CaseIterable, Identifiable {
    case slow = "慢", normal = "标准", fast = "快"
    var id: Self { self }
    var rate: Double {
        switch self {
        case .slow: 0.65
        case .normal: 1
        case .fast: 1.5
        }
    }
}

@available(iOS 26.0, *)
enum OperationTransition: String, Codable, CaseIterable, Identifiable {
    case slide, fade

    var id: Self { self }
    var title: String {
        switch self {
        case .slide: "水平位移、缩放与渐变"
        case .fade: "原地渐入与渐出"
        }
    }
}

@available(iOS 26.0, *)
struct PanelAnimationSpeeds: Codable, Equatable {
    var stage = PanelAnimationSpeed.normal
    private var side: PanelAnimationSpeed?

    init() {}

    var swap: PanelAnimationSpeed {
        get { side ?? .normal }
        set { side = newValue }
    }
}

@available(iOS 26.0, *)
enum PanelRendering: String, Codable, CaseIterable, Identifiable {
    case monochrome = "单色", multicolor = "多色", hierarchical = "分层", palette = "调色盘"
    var id: Self { self }
    var mode: SymbolRenderingMode {
        switch self {
        case .monochrome: .monochrome
        case .multicolor: .multicolor
        case .hierarchical: .hierarchical
        case .palette: .palette
        }
    }
}

@available(iOS 26.0, *)
struct PanelSymbolPaint: Codable, Equatable {
    var rendering = PanelRendering.monochrome
    var swatches: [String] = []

    func color(_ index: Int, fallback: Color) -> Color {
        guard swatches.indices.contains(index) else { return fallback }
        return panelColor(swatches[index]) ?? fallback
    }
}

@available(iOS 26.0, *)
struct PanelButtonStyle: Codable, Equatable {
    var diameter = 44.0
    var iconSize = 16.0
    var colors: [String: String] = [:]
    var symbols: [String: String] = [:]
    var motion = PanelMotion.replace
    var speed = 1.0
    var weight: IconWeight?
    var paints: [String: PanelSymbolPaint]?
    var tapEffect: EdgeSymbolMotion?
    var replacementEffect: EdgeSymbolMotion?
    var hideIcon: Bool?
    var backgroundColor: String?
    var activeBackgroundColor: String?
    var iconRotation: Int?

    func resolvedTapEffect(for button: PanelButton) -> EdgeSymbolMotion {
        var resolved: EdgeSymbolMotion
        if let tapEffect {
            resolved = tapEffect
        } else {
            let effect: String
            switch motion {
            case .none: effect = "none"
            case .replace: effect = button == .back || button == .forward ? "custom.triangleRelay" : "none"
            case .bounce: effect = "bounce"
            case .pulse: effect = "pulse"
            case .relay: effect = "custom.triangleRelay"
            }
            resolved = EdgeSymbolMotion(effect: effect, speed: speed)
        }
        if resolved.effect == "custom.triangleRelay" && (button == .back || button == .forward) {
            resolved.relay = (resolved.relay ?? EdgeRelay()).withMainPanelDefaults(direction: button == .back ? -1 : 1)
        }
        return resolved
    }

    var resolvedReplacementEffect: EdgeSymbolMotion {
        replacementEffect ?? EdgeSymbolMotion(effect: motion == .replace ? "replace.magic" : "none", speed: speed)
    }

}

@available(iOS 26.0, *)
private struct SymbolTransitionAnimation: ViewModifier {
    let motion: EdgeSymbolMotion
    let symbol: String
    let useLocalAnimation: Bool

    func body(content: Content) -> some View {
        if useLocalAnimation {
            content.animation(motion.transitionAnimation, value: symbol)
        } else {
            content
        }
    }
}

@available(iOS 26.0, *)
struct PanelButtonFace: View {
    let button: PanelButton
    let state: Int
    let style: PanelButtonStyle
    let fallback: Color
    let enabled: Bool
    let trigger: Int
    var usesExternalTransition = false

    var body: some View {
        ZStack(alignment: .center) {
            if !button.supportsHiddenIcon || style.hideIcon != true {
                PreviewPanelSymbol(button: button, state: state, style: style, fallback: fallback,
                                   enabled: enabled, trigger: trigger,
                                   usesExternalTransition: usesExternalTransition)
                    .id(button)
                    .opacity(enabled ? 1 : 0.8)
            }
        }
        .fixedSize()
        .allowsHitTesting(false)
    }
}

@available(iOS 26.0, *)
struct PreviewPanelSymbol: View {
    let button: PanelButton
    let state: Int
    let style: PanelButtonStyle
    let fallback: Color
    let enabled: Bool
    let trigger: Int
    var usesExternalTransition = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var relayStart: Date?
    @State private var tapped = false
    @State private var acceptedTap = 0
    @State private var consumedTap = 0

    var body: some View {
        let key = String(state)
        let name = style.symbols[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let symbol = name?.nilIfEmpty ?? button.names[state].symbol
        let paint = style.paints?[key] ?? PanelSymbolPaint()
        let base = enabled ? fallback : Color.gray
        let rendering: SymbolRenderingMode = enabled ? paint.rendering.mode : .monochrome
        let primary = enabled ? paint.color(0, fallback: base) : base
        let secondary = enabled ? paint.color(1, fallback: base) : base
        let tertiary = enabled ? paint.color(2, fallback: base) : base
        let tap = style.resolvedTapEffect(for: button)
        let replacement = style.resolvedReplacementEffect
        let relay = tap.effect == "custom.triangleRelay" && (button == .back || button == .forward)
        let glyph = ZStack {
            if relay {
                let direction: Double = button == .back ? -1 : 1
                let color = primary
                if let relayStart, !reduceMotion {
                    TimelineView(.animation(minimumInterval: 1 / 60)) { time in
                        let duration = min(2, max(0.08, tap.relay?.durationSeconds ?? 0.24))
                        let progress = min(1, max(0, time.date.timeIntervalSince(relayStart) * tap.rate / duration))
                        RelayView(progress: progress, motion: tap, size: CGFloat(style.iconSize),
                                  direction: direction, color: color)
                    }
                } else {
                    RelayView(progress: 0, motion: tap, size: CGFloat(style.iconSize),
                              direction: direction, color: color)
                }
            } else {
                Image(systemName: symbol)
                    .font(.system(size: style.iconSize, weight: (style.weight ?? .semibold).fontWeight))
                    .symbolRenderingMode(rendering)
                    .foregroundStyle(primary, secondary, tertiary)
                    .modifier(SymbolAnimation(motion: reduceMotion ? .none : tap, tick: acceptedTap,
                                              active: tapped && !reduceMotion, held: false))
                    .contentTransition(reduceMotion ? .identity : replacement.contentTransition)
                    .modifier(SymbolTransitionAnimation(motion: replacement, symbol: symbol,
                                                        useLocalAnimation: !usesExternalTransition && !reduceMotion))
            }
        }

        oriented(glyph)
        // A remounted symbol starts at rest even when its owner retains a previous tap count.
        .onChange(of: trigger) { _, _ in
            if !reduceMotion && tap.effect != "none" { acceptedTap &+= 1 }
        }
        .task(id: acceptedTap) {
            relayStart = nil
            tapped = false
            guard acceptedTap != consumedTap else { return }
            consumedTap = acceptedTap
            guard !reduceMotion, tap.effect != "none" else { return }
            if relay {
                relayStart = .now
                let duration = min(2, max(0.08, tap.relay?.durationSeconds ?? 0.24))
                try? await Task.sleep(for: .seconds(duration / tap.rate))
                if !Task.isCancelled { relayStart = nil }
            } else {
                tapped = true
                let duration = tap.repeats == true ? 2.2 : 0.32
                try? await Task.sleep(for: .seconds(duration / tap.rate))
                if !Task.isCancelled { tapped = false }
            }
        }
    }

    @ViewBuilder
    private func oriented<Content: View>(_ content: Content) -> some View {
        if let degrees = style.iconRotation, degrees != 0 {
            content.rotationEffect(.degrees(Double(degrees)), anchor: .center)
        } else {
            content
        }
    }
}

@available(iOS 26.0, *)
extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}

@available(iOS 26.0, *)
func panelColor(_ code: String?) -> Color? {
    guard let rgb = panelRGB(code) else { return nil }
    return Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
}

@available(iOS 26.0, *)
private func panelRGB(_ code: String?) -> (red: Double, green: Double, blue: Double)? {
    guard let code else { return nil }
    let hex = code.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
    guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
    return (red: Double((value >> 16) & 255) / 255,
            green: Double((value >> 8) & 255) / 255,
            blue: Double(value & 255) / 255)
}

@available(iOS 26.0, *)
struct EdgeRelay: Codable, Equatable {
    struct Track: Codable, Equatable {
        var startSlot, endSlot, startScale, endScale, startAlpha, endAlpha: Double
    }
    var durationSeconds, extensionSlots, pointSize, slotWidthPt: Double?
    var buttonWidthPt, buttonHeightPt, drawingWidthPt, directionSign: Double?
    var weight: String?
    var trackOrder: [String]?
    var tracks: [Track]?

    static let standardTracks = [
        Track(startSlot: 0.5, endSlot: 1.5, startScale: 1, endScale: 0, startAlpha: 1, endAlpha: 0),
        Track(startSlot: -0.5, endSlot: 0.5, startScale: 1, endScale: 1, startAlpha: 1, endAlpha: 1),
        Track(startSlot: -1.5, endSlot: -0.5, startScale: 0, endScale: 1, startAlpha: 0, endAlpha: 1)
    ]

    func withMainPanelDefaults(direction: Double) -> Self {
        var result = self
        let size = pointSize ?? 20
        let slot = slotWidthPt ?? (size / 20) * (52.0 / 3.0)
        result.pointSize = size
        result.slotWidthPt = slot
        result.drawingWidthPt = drawingWidthPt ?? 2 * slot
        result.durationSeconds = durationSeconds ?? 0.24
        result.extensionSlots = extensionSlots ?? 0
        result.buttonWidthPt = buttonWidthPt ?? 36
        result.buttonHeightPt = buttonHeightPt ?? 36
        result.directionSign = directionSign ?? direction
        result.weight = weight ?? "regular"
        result.trackOrder = trackOrder ?? ["exit", "middle", "entry"]
        result.tracks = tracks ?? [
            Track(startSlot: 0.5, endSlot: 1, startScale: 1, endScale: 0, startAlpha: 1, endAlpha: 0),
            Track(startSlot: -0.5, endSlot: 0.5, startScale: 1, endScale: 1, startAlpha: 1, endAlpha: 1),
            Track(startSlot: -1, endSlot: -0.5, startScale: 0, endScale: 1, startAlpha: 0, endAlpha: 1)
        ]
        return result
    }
}

@available(iOS 26.0, *)
struct EdgeSymbolMotion: Codable, Equatable {
    var effect: String
    var scope: String?
    var speed: Double?
    var trigger, direction, from, to: String?
    var relay: EdgeRelay?
    var repeats: Bool?

    enum CodingKeys: String, CodingKey {
        case effect, scope, speed, trigger, direction, from, to, relay
        case repeats = "repeat"
    }

    static let none = EdgeSymbolMotion(effect: "none")
    static let replacement = EdgeSymbolMotion(effect: "replace", speed: 1.4)
    static let markReplacement = EdgeSymbolMotion(effect: "replace.magic", speed: 1.4)
    static let markPulse = EdgeSymbolMotion(effect: "pulse", speed: 1, repeats: true)

    var rate: Double { min(4, max(0.1, speed ?? 1)) }
    var isReplacement: Bool { effect.hasPrefix("replace") || effect == "fade" }
    var transitionAnimation: Animation? { isReplacement ? .easeInOut(duration: 0.22 / rate) : nil }
    var options: SymbolEffectOptions {
        (repeats == true ? SymbolEffectOptions.repeating : .nonRepeating).speed(rate)
    }

    func scoped<T>(_ variant: T, byLayer: KeyPath<T, T>, whole: KeyPath<T, T>) -> T {
        switch scope {
        case "byLayer": variant[keyPath: byLayer]
        case "whole": variant[keyPath: whole]
        default: variant
        }
    }

    var contentTransition: ContentTransition {
        switch effect {
        case "replace.magic": return .symbolEffect(.replace.magic(fallback: .downUp), options: options)
        case "replace.automatic": return .symbolEffect
        case "replace", "replace.downUp", "replace.upUp", "replace.offUp":
            let base: ReplaceSymbolEffect = .replace
            let value = effect == "replace.downUp" ? base.downUp :
                effect == "replace.upUp" ? base.upUp : effect == "replace.offUp" ? base.offUp : base
            return .symbolEffect(scoped(value, byLayer: \.byLayer, whole: \.wholeSymbol), options: options)
        case "fade": return .opacity
        default: return .identity
        }
    }
}

@available(iOS 26.0, *)
private struct RelayView: View {
    let progress: Double
    let motion: EdgeSymbolMotion
    let size: CGFloat
    let direction: Double
    let color: Color

    var body: some View {
        let relay = motion.relay ?? EdgeRelay()
        let tracks = relay.tracks ?? EdgeRelay.standardTracks
        let sign = relay.directionSign ?? direction
        let pointSize = Double(size)
        let slot = relay.slotWidthPt ?? pointSize * 0.72
        ZStack {
            ForEach(Array(tracks.enumerated()), id: \.offset) { _, track in
                let scale = track.startScale + (track.endScale - track.startScale) * progress
                let alpha = track.startAlpha + (track.endAlpha - track.startAlpha) * progress
                let location = track.startSlot + (track.endSlot - track.startSlot) * progress
                Image(systemName: "play.fill")
                    .font(.system(size: CGFloat(relay.pointSize ?? pointSize), weight: relayWeight(relay.weight)))
                    .scaleEffect(x: CGFloat(sign * max(0.001, scale)), y: CGFloat(max(0.001, scale)))
                    .opacity(min(1, max(0, alpha)))
                    .offset(x: CGFloat(location * sign * slot))
            }
        }
        .frame(width: CGFloat(max(pointSize, (relay.drawingWidthPt ?? pointSize * 2) + 2 * (relay.extensionSlots ?? 0.5) * slot)))
        .clipped()
        .foregroundStyle(color)
        .allowsHitTesting(false)
    }
}

@available(iOS 26.0, *)
private func relayWeight(_ value: String?) -> Font.Weight {
    switch value { case "light": .light; case "medium": .medium; case "bold": .bold; default: .regular }
}

@available(iOS 26.0, *)
private struct SymbolAnimation: ViewModifier {
    let motion: EdgeSymbolMotion
    let tick: Int
    let active, held: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        let options = motion.options
        switch motion.effect {
        case "bounce", "bounce.up", "bounce.down":
            let base: BounceSymbolEffect = .bounce
            let style = motion.effect == "bounce.up" ? base.up : motion.effect == "bounce.down" ? base.down : base
            content.symbolEffect(motion.scoped(style, byLayer: \.byLayer, whole: \.wholeSymbol), options: options, value: tick)
        case "pulse":
            let effect = motion.scoped(PulseSymbolEffect.pulse, byLayer: \.byLayer, whole: \.wholeSymbol)
            if held {
                content.symbolEffect(effect, options: options, isActive: active)
            } else {
                content.symbolEffect(effect, options: options, value: tick)
            }
        case "breathe", "breathe.plain", "breathe.pulse":
            let base: BreatheSymbolEffect = .breathe
            let style = motion.effect == "breathe.plain" ? base.plain : motion.effect == "breathe.pulse" ? base.pulse : base
            let effect = motion.scoped(style, byLayer: \.byLayer, whole: \.wholeSymbol)
            if held {
                content.symbolEffect(effect, options: options, isActive: active)
            } else {
                content.symbolEffect(effect, options: options, value: tick)
            }
        case "rotate", "rotate.clockwise", "rotate.counterclockwise":
            let base: RotateSymbolEffect = .rotate
            let style = motion.effect == "rotate.clockwise" ? base.clockwise :
                motion.effect == "rotate.counterclockwise" ? base.counterClockwise : base
            let effect = motion.scoped(style, byLayer: \.byLayer, whole: \.wholeSymbol)
            if held {
                content.symbolEffect(effect, options: options, isActive: active)
            } else {
                content.symbolEffect(effect, options: options, value: tick)
            }
        case "wiggle", "wiggle.left", "wiggle.right", "wiggle.up", "wiggle.down", "wiggle.forward", "wiggle.backward",
             "wiggle.clockwise", "wiggle.counterclockwise":
            let effect = motion.scoped(wiggle, byLayer: \.byLayer, whole: \.wholeSymbol)
            if held {
                content.symbolEffect(effect, options: options, isActive: active)
            } else {
                content.symbolEffect(effect, options: options, value: tick)
            }
        case "variableColor":
            let base: VariableColorSymbolEffect = .variableColor
            let effect = switch motion.scope {
            case "cumulative": base.cumulative
            case "iterative": base.iterative
            case "iterativeReversing": base.iterative.reversing
            case "cumulativeReversing": base.cumulative.reversing
            default: base
            }
            if held {
                content.symbolEffect(effect, options: options, isActive: active)
            } else {
                content.symbolEffect(effect, options: options, value: tick)
            }
        case "scale", "scale.up", "scale.down":
            let base: ScaleSymbolEffect = .scale
            let style = motion.effect == "scale.up" ? base.up : motion.effect == "scale.down" ? base.down : base
            content.symbolEffect(motion.scoped(style, byLayer: \.byLayer, whole: \.wholeSymbol), options: options, isActive: active)
        case "appear", "appear.up", "appear.down":
            let base: AppearSymbolEffect = .appear
            let style = motion.effect == "appear.up" ? base.up : motion.effect == "appear.down" ? base.down : base
            content.symbolEffect(motion.scoped(style, byLayer: \.byLayer, whole: \.wholeSymbol),
                                 options: options, isActive: held ? active : !active)
        case "disappear", "disappear.up", "disappear.down":
            let base: DisappearSymbolEffect = .disappear
            let style = motion.effect == "disappear.up" ? base.up : motion.effect == "disappear.down" ? base.down : base
            content.symbolEffect(motion.scoped(style, byLayer: \.byLayer, whole: \.wholeSymbol), options: options, isActive: active)
        case "drawOn":
            let base: DrawOnSymbolEffect = .drawOn
            let effect = motion.scope == "individually" ? base.individually : motion.scoped(base, byLayer: \.byLayer, whole: \.wholeSymbol)
            content.symbolEffect(effect, options: options, isActive: held ? active : !active)
        case "drawOff", "drawOff.reversed":
            let plain: DrawOffSymbolEffect = .drawOff
            let base = motion.effect == "drawOff.reversed" ? plain.reversed : plain
            let effect = motion.scope == "individually" ? base.individually : motion.scoped(base, byLayer: \.byLayer, whole: \.wholeSymbol)
            content.symbolEffect(effect, options: options, isActive: active)
        default:
            content
        }
    }

    private var wiggle: WiggleSymbolEffect {
        let base: WiggleSymbolEffect = .wiggle
        return switch motion.effect {
        case "wiggle.left": base.left
        case "wiggle.right": base.right
        case "wiggle.up": base.up
        case "wiggle.down": base.down
        case "wiggle.forward": base.forward
        case "wiggle.backward": base.backward
        case "wiggle.clockwise": base.clockwise
        case "wiggle.counterclockwise": base.counterClockwise
        default: base
        }
    }
}

@available(iOS 26.0, *)
enum PanelPhase: String, CaseIterable, Hashable {
    case playing, paused, completed
}

@available(iOS 26.0, *)
enum PanelRegion: String, CaseIterable {
    case tools, transport, first, second

    var shared: Bool { self == .tools || self == .transport }
    var phases: Set<String> {
        switch self {
        case .tools, .transport: ["shared"]
        case .first: ["paused", "completed"]
        case .second: ["completed"]
        }
    }

    func allows(_ button: PanelButton, in phase: String) -> Bool {
        switch self {
        case .tools: [.close, .pin, .capture, .swap].contains(button)
        case .transport: PanelButton.core.contains(button)
        case .first, .second:
            if phase == "paused" { [.origin, .mark, .jump].contains(button) }
            else { [.endpoint, .jump, .clear, .save, .playClip, .loop].contains(button) }
        }
    }
}

@available(iOS 26.0, *)
struct PanelBox: Codable, Equatable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double
    var radius: Double

    var rect: CGRect { CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h) }
    var valid: Bool {
        (-4096...4096).contains(x) && (-4096...4096).contains(y) &&
        (1...4096).contains(w) && (1...4096).contains(h) && (0...320).contains(radius)
    }
}

@available(iOS 26.0, *)
struct PanelSlot: Codable, Equatable, Identifiable {
    var id: String
    var background: PanelBox
    var hitW: Double = 36
    var hitH: Double = 36
    var buttons: [String: PanelButton]

    var hit: CGRect {
        CGRect(x: background.x - hitW / 2, y: background.y - hitH / 2, width: hitW, height: hitH)
    }
}

@available(iOS 26.0, *)
struct SlotGroup: Codable, Equatable, Identifiable {
    var id: String
    var background: PanelBox
    var members: [String]
    var vertical: Bool?
}

@available(iOS 26.0, *)
struct SlotRegion: Codable, Equatable {
    var slots: [PanelSlot]
    var groups: [SlotGroup]

    var bounds: CGRect {
        let grouped = Set(groups.flatMap(\.members))
        var bounds = groups.reduce(CGRect.null) { $0.union($1.background.rect) }
        for slot in slots {
            bounds = bounds.union(slot.hit)
            if !grouped.contains(slot.id) { bounds = bounds.union(slot.background.rect) }
        }
        return bounds
    }

    func valid(for kind: PanelRegion) -> Bool {
        let identifiers = Set(slots.map(\.id))
        guard slots.count <= 12, groups.count <= 6, identifiers.count == slots.count,
              Set(groups.map(\.id)).count == groups.count else { return false }
        var members = Set<String>()
        return slots.allSatisfy { slot in
            !slot.id.isEmpty && slot.id.count <= 96 && slot.background.valid &&
                slot.background.w <= 640 && slot.background.h <= 640 &&
                (12...320).contains(slot.hitW) && (12...320).contains(slot.hitH) &&
                slot.buttons.allSatisfy { phase, button in kind.phases.contains(phase) && kind.allows(button, in: phase) }
        } && groups.allSatisfy { group in
            !group.id.isEmpty && group.id.count <= 96 && group.background.valid && group.members.count >= 2 &&
                group.members.allSatisfy { identifiers.contains($0) && members.insert($0).inserted }
        }
    }
}

@available(iOS 26.0, *)
struct PanelLayout: Codable, Equatable {
    var formatVersion = 3
    var symbolVersion: Int? = 2
    var left = true
    var edge = 4.0
    var idleDelay = 4.0
    var toolsInside: Bool?
    var toolGap: Double?
    var regions = Self.defaults
    var styles: [String: PanelButtonStyle] = [:]
    var surface: PanelSurfaceSettings?
    var animationSpeeds: PanelAnimationSpeeds?
    var operationTransition: OperationTransition?
    var tunedSymbols: [PanelButton]?

    func style(_ button: PanelButton) -> PanelButtonStyle { styles[button.rawValue] ?? .init() }

    static func load(_ data: Data) throws -> Self {
        var layout = try JSONDecoder().decode(Self.self, from: data)
        if layout.symbolVersion == nil {
            for button in [PanelButton.clear, .jump] {
                let key = button.rawValue
                layout.styles[key]?.symbols.removeValue(forKey: "1")
                layout.styles[key]?.colors.removeValue(forKey: "1")
                layout.styles[key]?.paints?.removeValue(forKey: "1")
            }
            layout.symbolVersion = 2
        }
        guard layout.valid else { throw CocoaError(.fileReadCorruptFile) }
        return layout
    }

    private var valid: Bool {
        guard formatVersion == 3, (0...96).contains(edge), (1...120).contains(idleDelay),
              (0...96).contains(toolGap ?? 6), surface?.valid ?? true,
              regions.count == PanelRegion.allCases.count,
              PanelRegion.allCases.allSatisfy({ regions[$0.rawValue]?.valid(for: $0) == true }),
              styles.allSatisfy({ key, value in
                  PanelButton(rawValue: key) != nil && (9...44).contains(value.iconSize) &&
                   (0.5...2).contains(value.speed) && [-90, 0, 90].contains(value.iconRotation ?? 0)
              }) else { return false }
        return PanelPhase.allCases.allSatisfy { phase in
            let buttons: [PanelButton] = PanelRegion.allCases.flatMap { kind in
                (regions[kind.rawValue]?.slots ?? []).compactMap { $0.buttons[kind.shared ? "shared" : phase.rawValue] }
            }
            return Set(buttons).count == buttons.count
        }
    }

    mutating func adoptTuning(from previous: Self) {
        for button in previous.tunedSymbols ?? [] {
            var next = style(button)
            let existing = previous.style(button)
            next.colors = existing.colors
            next.paints = existing.paints
            next.motion = existing.motion
            next.speed = existing.speed
            next.tapEffect = existing.tapEffect
            next.replacementEffect = existing.replacementEffect
            styles[button.rawValue] = next
        }
        tunedSymbols = Array(Set((tunedSymbols ?? []) + (previous.tunedSymbols ?? []))).sorted {
            $0.rawValue < $1.rawValue
        }
        animationSpeeds = previous.animationSpeeds ?? animationSpeeds
        operationTransition = previous.operationTransition ?? operationTransition
    }

    private static var defaults: [String: SlotRegion] {
        func column(x: Double, keys: [[String: PanelButton]], size: Double = 42, step: Double = 48) -> [PanelSlot] {
            keys.enumerated().map { index, buttons in
                let y = (Double(index) - Double(keys.count - 1) / 2) * step
                let box = PanelBox(x: x, y: y, w: size, h: size, radius: size / 2)
                return PanelSlot(id: "s\(index + 1)", background: box, hitW: size, hitH: size, buttons: buttons)
            }
        }

        let tools = column(x: 18, keys: [["shared": .close], ["shared": .pin], ["shared": .capture]], size: 36, step: 40)
        let transport = column(x: 64, keys: [["shared": .back], ["shared": .transport], ["shared": .forward]])
        let capsule = SlotGroup(id: "core", background: PanelBox(x: 64, y: 0, w: 46, h: 142, radius: 23),
                                members: transport.map(\.id))
        let first = column(x: 115, keys: [
            ["paused": .origin, "completed": .endpoint],
            ["paused": .mark, "completed": .jump],
            ["paused": .jump, "completed": .clear]
        ])
        let second = column(x: 163, keys: [["completed": .save], ["completed": .playClip], ["completed": .loop]])
        return [
            "tools": SlotRegion(slots: tools, groups: []),
            "transport": SlotRegion(slots: transport, groups: [capsule]),
            "first": SlotRegion(slots: first, groups: []),
            "second": SlotRegion(slots: second, groups: [])
        ]
    }
}

@available(iOS 26.0, *)
struct SlotCanvas {
    struct Control: Identifiable {
        let slotID: String
        let button: PanelButton
        let frame: CGRect
        let animated: Bool
        var id: String { "\(slotID):\(button.rawValue)" }
    }

    struct Background: Identifiable {
        let id: String
        let frame: CGRect
        let radius: CGFloat
        let slotIDs: [String]
        let animated: Bool
        var toolbarVertical: Bool? = nil
    }

    let controls: [Control]
    let backgrounds: [Background]
    let size: CGSize
    let fit: CGFloat
    let leading: CGFloat

    init(layout: PanelLayout, phase: PanelPhase, viewport: CGSize) {
        let toolBounds = layout.regions["tools"]?.bounds ?? .null
        let coreBounds = layout.regions["transport"]?.bounds ?? .null
        let toolOffset = toolBounds.isNull || coreBounds.isNull ? 0 : coreBounds.midY - toolBounds.midY
        func toolShift(in stage: PanelPhase) -> CGFloat {
            guard layout.toolsInside == true, !toolBounds.isNull else { return 0 }
            var right: CGFloat?
            for kind in PanelRegion.allCases where kind != .tools {
                let key = kind.shared ? "shared" : stage.rawValue
                guard let region = layout.regions[kind.rawValue],
                      region.slots.contains(where: { $0.buttons[key] != nil }) else { continue }
                let edge = region.bounds.maxX
                right = right.map { max($0, edge) } ?? edge
            }
            return (right ?? 0) + CGFloat(layout.toolGap ?? 6) - toolBounds.minX
        }

        var occupied = CGRect.null
        for kind in PanelRegion.allCases {
            guard let region = layout.regions[kind.rawValue] else { continue }
            let bounds = region.bounds
            guard !bounds.isNull else { continue }
            if kind == .tools {
                for stage in PanelPhase.allCases {
                    occupied = occupied.union(bounds.offsetBy(dx: toolShift(in: stage), dy: toolOffset))
                }
            } else {
                occupied = occupied.union(bounds)
            }
        }
        if occupied.isNull { occupied = CGRect(x: 0, y: 0, width: 1, height: 1) }
        size = occupied.size
        let edge = min(CGFloat(layout.edge), max(0, viewport.width - 1))
        fit = min(1, min(max(1, viewport.width - edge) / occupied.width, max(1, viewport.height) / occupied.height))
        leading = layout.left ? edge : viewport.width - edge - occupied.width * fit
        func frame(_ box: CGRect, dx: CGFloat, dy: CGFloat) -> CGRect {
            let x = layout.left ? box.minX + dx - occupied.minX : occupied.maxX - box.maxX - dx
            return CGRect(x: x, y: box.minY + dy - occupied.minY, width: box.width, height: box.height)
        }

        var buttons: [Control] = []
        var surfaces: [Background] = []
        for kind in PanelRegion.allCases {
            let key = kind.shared ? "shared" : phase.rawValue
            guard kind.phases.contains(key), let region = layout.regions[kind.rawValue] else { continue }
            let prefix = kind.rawValue + ":"
            let dy = kind == .tools ? toolOffset : 0
            let dx = kind == .tools ? toolShift(in: phase) : 0
            let active = region.slots.filter { $0.buttons[key] != nil }
            let activeIDs = Set(active.map(\.id))
            let grouped = Set(region.groups.flatMap(\.members))
            for group in region.groups where group.members.contains(where: activeIDs.contains) {
                let members = group.members.map { prefix + $0 }
                let vertical = group.vertical ?? (group.background.h >= group.background.w)
                surfaces.append(Background(id: prefix + "group:" + group.id, frame: frame(group.background.rect, dx: dx, dy: dy),
                                           radius: CGFloat(group.background.radius), slotIDs: members,
                                           animated: !kind.shared, toolbarVertical: kind == .tools ? vertical : nil))
            }
            for slot in active {
                let id = prefix + slot.id
                if !grouped.contains(slot.id) {
                    surfaces.append(Background(id: id, frame: frame(slot.background.rect, dx: dx, dy: dy),
                                               radius: CGFloat(slot.background.radius), slotIDs: [id], animated: !kind.shared))
                }
                if let button = slot.buttons[key] {
                    let hit = frame(slot.hit, dx: dx, dy: dy)
                    buttons.append(Control(slotID: id, button: button, frame: hit, animated: !kind.shared))
                }
            }
        }
        controls = buttons
        backgrounds = surfaces
    }
}

@available(iOS 26.0, *)
struct PanelPressEffect: ViewModifier {
    let trigger: Int
    var anchor: UnitPoint = .center

    private struct Values {
        var scale: CGFloat = 1
    }

    func body(content: Content) -> some View {
        // Advance the press on its own timeline even if the nested symbol is still animating.
        content.keyframeAnimator(initialValue: Values(), trigger: trigger) { view, values in
            view.scaleEffect(values.scale, anchor: anchor)
        } keyframes: { _ in
            KeyframeTrack(\.scale) {
                CubicKeyframe(0.93, duration: 0.06)
                SpringKeyframe(1, duration: 0.24, spring: .bouncy)
            }
        }
    }
}
