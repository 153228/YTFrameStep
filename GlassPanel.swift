import Foundation
import SwiftUI
import UIKit

@available(iOS 26.0, *)
private struct GlassLayer: Identifiable {
    let id: String
    let kind: String
    let x, y, w, h: CGFloat
    let size: CGFloat
    let fontWeight: Font.Weight
    let alternateWeight: Font.Weight
    let alignment: Alignment
    let name, alternate, color, text: String
    let opacity, radius: CGFloat
    let badge: [String: Any]
    let paints: [String: SymbolPaint]
    let choices: [String: SymbolMotion]
    let iconShadow: [String: Any]

    init(id: String, value: [String: Any]) {
        self.id = id
        kind = value["kind"] as? String ?? ""
        x = Self.number(value, "x")
        y = Self.number(value, "y")
        w = Self.number(value, "w")
        h = Self.number(value, "h")
        size = Self.number(value, "pointSize", fallback: 17)
        fontWeight = Self.weight(value["weight"] as? String)
        alternateWeight = Self.weight((value["alternateWeight"] ?? value["weight"]) as? String)
        let horizontal: HorizontalAlignment = value["align"] as? String == "left" ? .leading :
            value["align"] as? String == "right" ? .trailing : .center
        let vertical: VerticalAlignment = value["verticalAlign"] as? String == "top" ? .top :
            value["verticalAlign"] as? String == "bottom" ? .bottom : .center
        alignment = Alignment(horizontal: horizontal, vertical: vertical)
        name = value["symbol"] as? String ?? ""
        alternate = value["alternateSymbol"] as? String ?? name
        color = value["color"] as? String ?? "#FFFFFF"
        text = value["text"] as? String ?? ""
        opacity = Self.number(value, "opacity", fallback: 1)
        radius = Self.number(value, "radius", fallback: 6)
        badge = value["badge"] as? [String: Any] ?? [:]
        iconShadow = value["iconShadow"] as? [String: Any] ?? [:]
        paints = Self.decode([String: SymbolPaint].self, value["symbolColors"]) ?? [:]
        choices = Self.decode([String: SymbolMotion].self, value["choices"]) ?? [:]
    }

    static func decode<T: Decodable>(_ type: T.Type, _ value: Any?) -> T? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func number(_ dictionary: [String: Any], _ key: String, fallback: CGFloat = 0) -> CGFloat {
        (dictionary[key] as? NSNumber).map { CGFloat($0.doubleValue) } ?? fallback
    }

    static func weight(_ value: String?) -> Font.Weight {
        switch value {
        case "ultralight": .ultraLight
        case "thin": .thin
        case "light": .light
        case "medium": .medium
        case "semibold": .semibold
        case "bold": .bold
        case "heavy": .heavy
        case "black": .black
        default: .regular
        }
    }

    func anchor(_ yOffset: CGFloat = 0) -> CGPoint {
        CGPoint(x: x + w / 2, y: y + h / 2 + yOffset)
    }
}

@available(iOS 26.0, *)
private struct GlassPage {
    let width, height, radius: CGFloat
    let items: [GlassLayer]
    let gap, bottom: CGFloat
    let gradient: HeaderGradient

    init(_ config: [String: Any]) {
        width = GlassLayer.number(config, "width")
        height = GlassLayer.number(config, "height")
        radius = GlassLayer.number(config, "radius", fallback: 20)
        gap = GlassLayer.number(config, "clipCoverGap", fallback: 8)
        bottom = GlassLayer.number(config, "clipCoverBottom", fallback: 8)
        let range = GlassLayer.number(config, "clipHeaderRange", fallback: 60)
        let half = GlassLayer.number(config, "clipHeaderHalfPoint", fallback: range / 2)
        gradient = HeaderGradient(opacity: Double(GlassLayer.number(config, "clipHeaderTintOpacity", fallback: 0.5)),
                                  height: Double(range), midpoint: Double(half))
        items = (config["items"] as? [String: [String: Any]] ?? [:]).map { GlassLayer(id: $0.key, value: $0.value) }
            .sorted { $0.y == $1.y ? $0.x < $1.x : $0.y < $1.y }
    }

    func item(_ id: String) -> GlassLayer? { items.first { $0.id == id } }
}

@available(iOS 26.0, *)
private struct GlassClip: Identifiable {
    let id, name, athlete, time: String
    let cover: UIImage?

    init?(_ row: [String: Any]) {
        guard let identifier = row["id"] as? String, !identifier.isEmpty else { return nil }
        id = identifier
        name = row["name"] as? String ?? ""
        athlete = row["athlete"] as? String ?? ""
        time = row["time"] as? String ?? ""
        cover = (row["cover"] as? Data).flatMap { UIImage(data: $0) }
    }
}

@available(iOS 26.0, *)
@MainActor
@objc(YTGlassPanelBridge)
final class GlassPanelBridge: NSObject, ObservableObject {
    fileprivate let pages: [String: GlassPage]
    fileprivate let activate: (String, String) -> Void
    @Published fileprivate var state: [String: Any] = [:]
    @Published fileprivate var rows: [GlassClip] = []
    private var priorRows: NSArray = []
    @Published fileprivate var endpointPresented = false
    private var endpointChoice: ((Bool) -> Void)?

    @objc(initWithLayout:activate:)
    init(layout: NSDictionary, activate: @escaping (String, String) -> Void) {
        var adjusted = layout as? [String: [String: Any]] ?? [:]
        if let main = adjusted["main"]?["items"] as? [String: [String: Any]],
           var collapsed = adjusted["mainCollapsed"], var items = collapsed["items"] as? [String: [String: Any]] {
            for (label, geometry) in items {
                guard let expanded = main[label] else { continue }
                var item = geometry
                for key in ["symbolColors", "choices", "alternateWeight", "alternateSymbol"] {
                    item[key] = expanded[key]
                }
                items[label] = item
            }
            collapsed["items"] = items
            adjusted["mainCollapsed"] = collapsed
        }
        pages = adjusted.mapValues(GlassPage.init)
        self.activate = activate
        super.init()
    }

    @objc(makeController)
    func makeController() -> UIViewController {
        let controller = UIHostingController(rootView: GlassPluginPanel(model: self))
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        return controller
    }

    @objc(requestEndpointChoice:)
    func requestEndpointChoice(_ choice: @escaping (Bool) -> Void) {
        endpointChoice = choice
        endpointPresented = true
    }

    fileprivate func chooseEndpoint(start: Bool) {
        let choose = endpointChoice
        endpointChoice = nil
        endpointPresented = false
        choose?(start)
    }

    @objc(updateWithState:rows:)
    func update(state snapshot: NSDictionary, rows records: NSArray) {
        if !priorRows.isEqual(records) {
            rows = (records as? [[String: Any]] ?? []).compactMap(GlassClip.init)
            priorRows = records
        }
        guard !(state as NSDictionary).isEqual(snapshot) else { return }
        let previous = state["page"] as? String
        let next = snapshot["page"] as? String
        let folding = (previous == "main" && next == "mainCollapsed") || (previous == "mainCollapsed" && next == "main")
        if folding && !UIAccessibility.isReduceMotionEnabled {
            withAnimation(.easeInOut(duration: 0.20)) { state = snapshot as? [String: Any] ?? [:] }
        } else {
            state = snapshot as? [String: Any] ?? [:]
        }
    }
}

@available(iOS 26.0, *)
private struct GlassPluginPanel: View {
    @ObservedObject var model: GlassPanelBridge
    @State private var taps: [String: Int] = [:]
    @State private var swipeMask = ClipSwipeMaskTracking()

    private var mode: String { model.state["page"] as? String ?? "mainCollapsed" }
    private var buttons: [String: [String: Any]] { model.state["buttons"] as? [String: [String: Any]] ?? [:] }
    private var isPlaying: Bool { model.state["playing"] as? Bool ?? false }
    private var activeClip: String { model.state["activeClip"] as? String ?? "" }

    var body: some View {
        if let page = model.pages[mode] {
            let shape = RoundedRectangle(cornerRadius: page.radius)
            GlassEffectContainer(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    Color.clear
                    if mode == "clips", let cover = page.item("封面占位") {
                        clipList(page, cover: cover)
                    } else {
                        ForEach(page.items) { layer in
                            if layer.kind == "icon", let state = buttons[layer.id], state["hidden"] as? Bool != true {
                                button(layer, state: state)
                                    .transition(.opacity)
                            } else if layer.id == "帧率" {
                                fps(layer)
                            }
                        }
                    }
                }
                .frame(width: page.width, height: page.height)
                .clipShape(shape)
                .glassEffect(.regular, in: shape)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: model.state["foldFromBottom"] as? Bool == true ? .bottomLeading : .topLeading)
        }
    }

    private func fps(_ layer: GlassLayer) -> some View {
        Text(model.state["fps"] as? String ?? "—")
            .font(.system(size: layer.size, weight: layer.fontWeight))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(Color(panelHex: layer.color))
            .opacity(layer.opacity)
            .offset(x: layer.x, y: layer.y)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func button(_ layer: GlassLayer, state: [String: Any], row: String = "", yOffset: CGFloat = 0) -> some View {
        let key = "\(row)/\(layer.id)"
        let name = state["symbol"] as? String ?? layer.name
        let active = state["active"] as? Bool ?? false
        let enabled = state["enabled"] as? Bool ?? true
        let phase = symbolPhase(layer.id, name: name, active: active, feedback: state["feedback"] as? Bool ?? false)
        let choices = layer.choices
        let motion = choices[phase] ?? choices["forward"] ??
            (layer.name != layer.alternate ? .replacement : .none)
        let isMark = layer.id == "标记"
        let waiting = isMark && name == "exclamationmark.circle.fill"
        let paint = (active ? layer.paints["active"] : nil) ?? layer.paints["normal"] ??
            SymbolPaint(mode: "monochrome", colors: [layer.color])
        let visualMotion = isMark && phase == "markSaved" ? SymbolMotion(effect: "fade", speed: 1.4) : motion
        let control = Button {
            taps[key, default: 0] &+= 1
            model.activate(layer.id, row)
        } label: {
            PreviewGlyph(name: name, size: layer.size, weight: active ? layer.alternateWeight : layer.fontWeight,
                         paint: paint, transition: visualMotion.isReplacement ? visualMotion : .none,
                         tapMotion: visualMotion, heldMotion: isMark ? choices["markWait"] ?? .markPulse : .none,
                         holdActive: waiting, tick: taps[key, default: 0], direction: layer.id == "后退" ? -1 : 1)
                .shadow(color: .black.opacity(Double(GlassLayer.number(layer.iconShadow, "opacity"))),
                        radius: GlassLayer.number(layer.iconShadow, "radius"))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: layer.alignment)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(state["label"] as? String ?? layer.id)
        .opacity(layer.opacity * (enabled || phase == "completed" ? 1 : 0.32))
        .frame(width: layer.w, height: layer.h)
        Group {
            if row.isEmpty && layer.id == "更新片段端点" {
                control.confirmationDialog("更新片段端点", isPresented: $model.endpointPresented, titleVisibility: .hidden) {
                    Button("设为起点") { model.chooseEndpoint(start: true) }
                    Button("设为终点") { model.chooseEndpoint(start: false) }
                }
            } else {
                control
            }
        }
        .position(layer.anchor(yOffset))
    }

    private func symbolPhase(_ label: String, name: String, active: Bool, feedback: Bool) -> String {
        if label == "标记" {
            switch name {
            case "exclamationmark.circle.fill": return "markStart"
            case "checkmark.circle.fill": return "markEnd"
            case "bookmark.fill": return "markSaved"
            default: break
            }
        }
        if feedback { return "completed" }
        return active ? "forward" : "reverse"
    }


    @ViewBuilder
    private func clipList(_ page: GlassPage, cover: GlassLayer) -> some View {
        let ready = model.state["clipsReady"] as? Bool ?? false
        List {
            if model.rows.isEmpty {
                Text(model.state["emptyText"] as? String ?? "还没有保存的片段")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
                    .frame(width: page.width, height: 28)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            ForEach(model.rows) { clip in
                card(clip, page: page, cover: cover)
                    .background {
                        ClipSwipeMaskMarker(row: clip.id, tracking: swipeMask)
                            .allowsHitTesting(false)
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if ready {
                            Button { model.activate("删除", clip.id) } label: { Image(systemName: "trash") }
                                .accessibilityLabel("删除")
                                .tint(.red)
                            Button { model.activate("重命名", clip.id) } label: { Image(systemName: "pencil") }
                                .accessibilityLabel("重命名")
                                .tint(.orange)
                        }
                    }
            }
        }
        .listStyle(.plain)
        .listRowSpacing(page.gap)
        .environment(\.defaultMinListRowHeight, 0)
        .contentMargins(.top, max(0, cover.y), for: .scrollContent)
        .contentMargins(.horizontal, 0, for: .scrollContent)
        .contentMargins(.bottom, page.bottom, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .frame(width: page.width, height: page.height)

        if page.gradient.height > 0 {
            LinearGradient(colors: page.gradient.shades, startPoint: .top, endPoint: .bottom)
                .frame(width: page.width, height: CGFloat(page.gradient.height))
                .allowsHitTesting(false)
        }
        ForEach(page.items.filter { $0.y < cover.y && $0.kind != "background" }) { layer in
            if layer.kind == "icon", let state = buttons[layer.id] {
                button(layer, state: state)
            } else if layer.id == "片段数" {
                Text("\(model.rows.count)")
                    .font(.system(size: layer.size, weight: layer.fontWeight))
                    .monospacedDigit()
                    .foregroundStyle(Color(panelHex: layer.color))
                    .frame(width: layer.w, height: layer.h, alignment: layer.alignment)
                    .position(layer.anchor())
                    .allowsHitTesting(false)
            }
        }
    }

    private func card(_ clip: GlassClip, page: GlassPage, cover: GlassLayer) -> some View {
        let ready = model.state["clipsReady"] as? Bool ?? false
        return ZStack(alignment: .topLeading) {
            Button {
                model.activate("跳始", clip.id)
            } label: {
                GeometryReader { size in
                    if let image = clip.cover {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: size.size.width, height: size.size.height).clipped()
                    } else {
                        Color(panelHex: cover.color)
                            .overlay { Image(systemName: "film").foregroundStyle(.secondary) }
                    }
                }
                .clipShape(.rect(cornerRadius: cover.radius))
            }
            .buttonStyle(.plain)
            .disabled(!ready)
            .accessibilityLabel("跳始 \(clip.name)")
            .frame(width: cover.w, height: cover.h)
            .position(cover.anchor(-cover.y))

            if let title = page.item("片段名"), let athlete = page.item("运动员名字") {
                let textWidth = max(0, cover.x + cover.w - title.x - (title.x - cover.x))
                VStack(alignment: .leading, spacing: max(0, athlete.y - title.y - title.h)) {
                    if !clip.name.isEmpty { badge(clip.name, layer: title, lines: 2) }
                    if !clip.athlete.isEmpty { badge(clip.athlete, layer: athlete, lines: 1) }
                }
                .frame(width: textWidth, alignment: .leading)
                .offset(x: clip.name.isEmpty ? athlete.x : title.x, y: title.y - cover.y)
                .allowsHitTesting(false)
            }
            if let time = page.item("开始时间") {
                let reference = NSAttributedString(string: time.text, attributes: [
                    .font: UIFont.systemFont(ofSize: time.size, weight: .medium)
                ])
                let edge = min(cover.x + cover.w - 2, time.x + ceil(reference.size().width) + 2 * GlassLayer.number(time.badge, "padding", fallback: 3))
                badge(clip.time, layer: time, lines: 1)
                    .fixedSize()
                    .frame(width: max(0, edge - cover.x), alignment: .trailing)
                    .offset(x: cover.x, y: time.y - cover.y)
                    .allowsHitTesting(false)
            }
            ForEach(page.items.filter { $0.kind == "icon" && $0.y >= cover.y }) { layer in
                button(layer, state: clipButtonState(layer, row: clip.id), row: clip.id, yOffset: -cover.y)
            }
        }
        .frame(width: page.width, height: cover.h)
    }

    private func badge(_ text: String, layer: GlassLayer, lines: Int) -> some View {
        Text(text)
            .font(.system(size: layer.size, weight: layer.fontWeight))
            .foregroundStyle(Color(panelHex: layer.color))
            .lineLimit(lines)
            .padding(.horizontal, GlassLayer.number(layer.badge, "padding", fallback: 3))
            .padding(.top, GlassLayer.number(layer.badge, "paddingTop"))
            .padding(.bottom, GlassLayer.number(layer.badge, "paddingBottom"))
            .background(Color.black.opacity(Double(GlassLayer.number(layer.badge, "opacity", fallback: 0.5))),
                        in: .rect(cornerRadius: GlassLayer.number(layer.badge, "radius", fallback: 5)))
    }

    private func clipButtonState(_ layer: GlassLayer, row: String) -> [String: Any] {
        let ready = model.state["clipsReady"] as? Bool ?? false
        let active: Bool
        let enabled: Bool
        switch layer.id {
        case "播放／暂停":
            active = isPlaying
            enabled = model.state["transportReady"] as? Bool ?? false
        case "后退", "前进":
            active = false
            enabled = model.state["stepReady"] as? Bool ?? false
        case "播放片段":
            active = row == activeClip && model.state["repeating"] as? Bool != true
            enabled = ready
        case "循环":
            active = row == activeClip && model.state["repeating"] as? Bool == true
            enabled = ready || (active && model.state["seeking"] as? Bool != true)
        default:
            active = false
            enabled = ready
        }
        return ["symbol": active ? layer.alternate : layer.name, "active": active, "enabled": enabled]
    }
}

