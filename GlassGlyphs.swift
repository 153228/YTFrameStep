import Foundation
import SwiftUI
import Symbols

extension Color {
    init(panelHex value: String) {
        let hex = value.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let number = UInt32(hex, radix: 16) ?? 0xFFFFFF
        self.init(red: Double((number >> 16) & 255) / 255, green: Double((number >> 8) & 255) / 255, blue: Double(number & 255) / 255)
    }
}

@available(iOS 26.0, *)
struct HeaderGradient: Codable, Equatable {
    var color = "#000000"
    var opacity = 0.5
    var height = 60.0
    var midpoint = 30.0

    var shades: [Color] {
        let fraction = min(0.999, max(0.001, midpoint / max(1, height)))
        let exponent = log(0.5) / log(fraction)
        return (0...32).map { index in
            let pace = pow(Double(index) / 32, exponent)
            return Color(panelHex: color).opacity(opacity * (1 - pace * pace * (3 - 2 * pace)))
        }
    }
}

@available(iOS 26.0, *)
struct SymbolPaint: Codable, Equatable {
    var mode: String
    var colors: [String]
    var adaptWhite: Bool?

    static let white = SymbolPaint(mode: "monochrome", colors: ["#FFFFFF"])

    var rendering: SymbolRenderingMode {
        switch mode {
        case "palette": .palette
        case "hierarchical": .hierarchical
        case "multicolor": .multicolor
        default: .monochrome
        }
    }

    func color(_ index: Int) -> Color {
        Color(panelHex: colors.indices.contains(index) ? colors[index] : colors.last ?? "#FFFFFF")
    }
}

@available(iOS 26.0, *)
struct Relay: Codable, Equatable {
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
}

@available(iOS 26.0, *)
struct SymbolMotion: Codable, Equatable {
    var effect: String
    var scope: String?
    var speed: Double?
    var trigger, direction, from, to: String?
    var relay: Relay?
    var repeats: Bool?

    enum CodingKeys: String, CodingKey {
        case effect, scope, speed, trigger, direction, from, to, relay
        case repeats = "repeat"
    }

    static let none = SymbolMotion(effect: "none")
    static let replacement = SymbolMotion(effect: "replace", speed: 1.4)
    static let markReplacement = SymbolMotion(effect: "replace.magic", speed: 1.4)
    static let markPulse = SymbolMotion(effect: "pulse", speed: 1, repeats: true)

    var rate: Double { min(4, max(0.1, speed ?? 1)) }
    var isReplacement: Bool { effect.hasPrefix("replace") || effect == "fade" }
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
struct PreviewGlyph: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let name: String
    let size: CGFloat
    let weight: Font.Weight
    let paint: SymbolPaint
    let transition: SymbolMotion
    let tapMotion: SymbolMotion
    let heldMotion: SymbolMotion
    let holdActive: Bool
    let tick: Int
    var direction: Double = 1
    @State private var tapped = false
    @State private var relayStart: Date?
    @State private var stateTick = 0

    init(name: String, size: CGFloat, weight: Font.Weight, paint: SymbolPaint, transition: SymbolMotion,
         tapMotion: SymbolMotion, heldMotion: SymbolMotion, holdActive: Bool = false, tick: Int, direction: Double = 1) {
        self.name = name
        self.size = size
        self.weight = weight
        self.paint = paint
        self.transition = transition
        self.tapMotion = tapMotion
        self.heldMotion = heldMotion
        self.holdActive = holdActive
        self.tick = tick
        self.direction = direction
    }

    var body: some View {
        let motionTick = tapMotion.trigger == "stateChange" ? stateTick : tick
        Group {
            if tapMotion.effect == "custom.triangleRelay" {
                if let relayStart {
                    TimelineView(.animation(minimumInterval: 1 / 60)) { time in
                        let duration = min(2, max(0.08, tapMotion.relay?.durationSeconds ?? 0.24))
                        let progress = min(1, max(0, time.date.timeIntervalSince(relayStart) * tapMotion.rate / duration))
                        RelayView(progress: progress, motion: tapMotion, size: size, direction: direction, color: paint.color(0))
                    }
                } else {
                    RelayView(progress: 0, motion: tapMotion, size: size, direction: direction, color: paint.color(0))
                }
            } else {
                Image(systemName: name)
                    .font(.system(size: size, weight: weight))
                    .symbolRenderingMode(paint.rendering)
                    .foregroundStyle(paint.color(0), paint.color(1), paint.color(2))
                    .modifier(SymbolAnimation(motion: tapMotion, tick: reduceMotion ? 0 : motionTick,
                                              active: tapped && !reduceMotion, held: false))
                    .modifier(SymbolAnimation(motion: heldMotion, tick: 0,
                                              active: holdActive && !reduceMotion, held: true))
                    .contentTransition(reduceMotion ? .identity : transition.contentTransition)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.26 / transition.rate), value: name)
            }
        }
        .onChange(of: name) { _, _ in stateTick &+= 1 }
        .task(id: motionTick) {
            tapped = false
            relayStart = nil
            guard motionTick > 0, !reduceMotion else { return }
            if tapMotion.effect == "custom.triangleRelay" {
                relayStart = Date()
                let duration = min(2, max(0.08, tapMotion.relay?.durationSeconds ?? 0.24))
                try? await Task.sleep(for: .seconds(duration / tapMotion.rate))
                if !Task.isCancelled { relayStart = nil }
            } else if tapMotion.effect != "none" {
                tapped = true
                let duration = tapMotion.repeats == true ? 2.2 : 0.32
                try? await Task.sleep(for: .seconds(duration / tapMotion.rate))
                if !Task.isCancelled { tapped = false }
            }
        }
    }
}

@available(iOS 26.0, *)
private struct RelayView: View {
    let progress: Double
    let motion: SymbolMotion
    let size: CGFloat
    let direction: Double
    let color: Color

    var body: some View {
        let relay = motion.relay ?? Relay()
        let tracks = relay.tracks ?? Relay.standardTracks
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

private func relayWeight(_ value: String?) -> Font.Weight {
    switch value { case "light": .light; case "medium": .medium; case "bold": .bold; default: .regular }
}

@available(iOS 26.0, *)
private struct SymbolAnimation: ViewModifier {
    let motion: SymbolMotion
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

