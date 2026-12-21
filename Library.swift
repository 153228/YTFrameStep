import SwiftUI
import UIKit

private struct Clip: Identifiable {
    let id: Int
    var name: String
    var athlete: String
    let videoID: String
    let author: String
    let poster: URL?
    let posterFallback: URL?
    let videoDuration: String
    var video: String
    let time: String
    var tags: [String]
    let image: UIImage?
    var viewed: Int
    var favorite: Bool

    init(id: Int, data: NSDictionary) {
        self.id = id
        videoID = data["videoID"] as? String ?? ""
        author = data["author"] as? String ?? ""
        poster = (data["poster"] as? String).flatMap { URL(string: $0) }
        posterFallback = (data["posterFallback"] as? String).flatMap { URL(string: $0) }
        name = data["name"] as? String ?? ""
        athlete = data["athlete"] as? String ?? ""
        video = data["video"] as? String ?? "未命名视频"
        time = data["time"] as? String ?? ""
        videoDuration = data["videoDuration"] as? String ?? ""
        tags = data["tags"] as? [String] ?? []
        image = data["photo"] as? UIImage
        viewed = (data["viewed"] as? NSNumber)?.intValue ?? 0
        favorite = (data["favorite"] as? NSNumber)?.boolValue ?? false
    }

    var athletes: [String] { athlete.split(separator: "、").map(String.init) }

    func matches(_ input: String, videoNote: String = "") -> Bool {
        func compact(_ value: String) -> String {
            value.lowercased().filter { !$0.isWhitespace }
        }
        let query = Array(compact(input))
        if query.isEmpty { return true }
        guard query.count <= 160 else { return false }
        let fields = ([name, video, videoNote] + athletes + tags).map(compact).filter { !$0.isEmpty }
        if fields.contains(where: { $0.contains(String(query)) }) { return true }
        var reachable = Set([0])
        for start in query.indices where reachable.contains(start) {
            for end in (start + 1)...query.count {
                let part = String(query[start..<end])
                if fields.contains(where: { $0 == part || (part.count > 1 && $0.contains(part)) }) {
                    reachable.insert(end)
                }
            }
        }
        return reachable.contains(query.count)
    }
}

private struct VideoNote: Codable {
    var name = ""
    var showNote = false
}

private enum Category: String, CaseIterable, Identifiable {
    case all = "全部"
    case tags = "标签"
    case athletes = "选手"
    case videos = "视频"
    case favorites = "收藏"

    var id: Self { self }
}

private enum LibrarySort: String, CaseIterable, Identifiable {
    case viewed = "按查看时间排序"
    case created = "按创建时间排序"

    var id: Self { self }

    func precedes(_ left: Clip, _ right: Clip) -> Bool {
        if self == .viewed, left.viewed != right.viewed {
            return left.viewed > right.viewed
        }
        // The preview's sample array is in creation order.
        return left.id > right.id
    }
}

private struct ClipTitle: View {
    let title: String
    @ScaledMetric(relativeTo: .body) private var lineHeight = 22.0
    @ScaledMetric(relativeTo: .body) private var fadeWidth = 12.0

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(title)
                .fixedSize(horizontal: true, vertical: true)
            ViewThatFits(in: .vertical) {
                Text(title).fixedSize(horizontal: false, vertical: true)
                Text(title)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .frame(height: lineHeight * 2, alignment: .topLeading)
                    .clipped()
                    .mask(alignment: .bottomTrailing) {
                        Rectangle().overlay(alignment: .bottomTrailing) {
                            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                                .frame(width: fadeWidth, height: lineHeight)
                                .blendMode(.destinationOut)
                        }.compositingGroup()
                    }
            }
            .frame(maxHeight: lineHeight * 2, alignment: .topLeading)
        }
        .font(.body.weight(.semibold))
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct CardGeometry {
    enum TimeAlignment { case leading, center, trailing }
    let cover: CGRect
    let title: CGRect
    let athlete: CGRect
    let time: CGRect
    let referenceWidth: CGFloat
    let rowGap: CGFloat
    let coverColor: Color
    let coverOpacity: CGFloat
    let timeColor: Color
    let timeOpacity: CGFloat
    let timeFont: Font
    let timeMeasureFont: UIFont
    let timePadding: CGFloat
    let timeTopPadding: CGFloat
    let timeBottomPadding: CGFloat
    let timeRadius: CGFloat
    let timeBackgroundOpacity: CGFloat
    let timeAutoWidth: Bool
    let timeAlignment: TimeAlignment

    init(page: NSDictionary, shelf: NSDictionary) {
        let current = (page["libraryCardGeometryVersion"] as? NSNumber)?.intValue == 1
        let layers = current ? (page["items"] as? [NSDictionary] ?? []) : []
        func layer(_ role: String, in source: [NSDictionary]) -> NSDictionary? {
            source.first { $0["libraryRole"] as? String == role && $0["libraryScope"] as? String == "card" }
        }
        func value(_ item: NSDictionary?, _ key: String, _ fallback: CGFloat, _ limits: ClosedRange<CGFloat>) -> CGFloat {
            guard let number = (item?[key] as? NSNumber)?.doubleValue, number.isFinite else { return fallback }
            return min(max(CGFloat(number), limits.lowerBound), limits.upperBound)
        }
        func box(_ item: NSDictionary?, _ defaults: CGRect) -> CGRect {
            return CGRect(x: value(item, "x", defaults.minX, 0...1000),
                          y: value(item, "y", defaults.minY, 0...1000),
                          width: value(item, "w", defaults.width, 1...500),
                          height: value(item, "h", defaults.height, 1...500))
        }
        func color(_ item: NSDictionary?, fallback: Color) -> Color {
            guard let hex = item?["color"] as? String, hex.count == 7, hex.first == "#",
                  let rgb = UInt32(hex.dropFirst(), radix: 16) else { return fallback }
            return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                         blue: Double(rgb & 255) / 255)
        }
        let shelfLayers = shelf["items"] as? [NSDictionary] ?? []
        let originalCover = box(layer("cover", in: layers), CGRect(x: 16, y: 16, width: 144, height: 81))
        let sourceCover = layer("cover", in: shelfLayers) ?? layer("cover", in: layers)
        let sharedCover = box(sourceCover, originalCover)
        let coverShift = sharedCover.maxX - originalCover.maxX
        cover = sharedCover.offsetBy(dx: 0, dy: originalCover.minY - sharedCover.minY)
        func shiftedLabel(_ box: CGRect) -> CGRect {
            CGRect(x: box.minX + coverShift, y: box.minY, width: max(1, box.width - coverShift), height: box.height)
        }
        title = shiftedLabel(box(layer("name", in: layers), CGRect(x: 172, y: 16, width: 202, height: 21)))
        athlete = shiftedLabel(box(layer("athlete", in: layers), CGRect(x: 172, y: 41, width: 202, height: 18)))
        let sourceTime = layer("time", in: shelfLayers) ?? layer("time", in: layers)
        time = box(sourceTime, CGRect(x: sharedCover.maxX - 73, y: sharedCover.maxY - 22, width: 69, height: 18))
            .offsetBy(dx: 0, dy: originalCover.minY - sharedCover.minY)
        coverColor = color(sourceCover, fallback: Color(uiColor: .secondarySystemBackground))
        coverOpacity = value(sourceCover, "opacity", 1, 0...1)
        timeColor = color(sourceTime, fallback: .white)
        timeOpacity = value(sourceTime, "opacity", 1, 0...1)
        let weights: [String: Font.Weight] = [
            "ultralight": .ultraLight, "thin": .thin, "light": .light, "regular": .regular,
            "medium": .medium, "semibold": .semibold, "bold": .bold, "heavy": .heavy, "black": .black
        ]
        let timeSize = value(sourceTime, "pointSize", 11, 1...1000)
        let timeWeight = sourceTime?["weight"] as? String ?? "medium"
        timeFont = .system(size: timeSize, weight: weights[timeWeight] ?? .medium)
        let uiWeights: [String: UIFont.Weight] = [
            "ultralight": .ultraLight, "thin": .thin, "light": .light, "regular": .regular,
            "medium": .medium, "semibold": .semibold, "bold": .bold, "heavy": .heavy, "black": .black
        ]
        timeMeasureFont = .systemFont(ofSize: timeSize, weight: uiWeights[timeWeight] ?? .medium)
        let style = sourceTime?["badge"] as? NSDictionary
        timePadding = value(style, "padding", 4, 0...100)
        timeTopPadding = value(style, "paddingTop", 0, 0...100)
        timeBottomPadding = value(style, "paddingBottom", 0, 0...100)
        timeRadius = value(style, "radius", 5, 0...500)
        timeBackgroundOpacity = value(style, "opacity", 0.62, 0...1)
        timeAutoWidth = (style?["auto"] as? NSNumber)?.boolValue ?? true
        switch sourceTime?["align"] as? String {
        case "left": timeAlignment = .leading
        case "center": timeAlignment = .center
        default: timeAlignment = .trailing
        }
        referenceWidth = value(page, "width", 390, 240...1500)
        rowGap = value(current ? page : nil, "libraryGap", 12, 0...120)
    }
}

private struct Cover: View {
    let clip: Clip
    let showsTime: Bool
    let geometry: CardGeometry

    private var badgeTime: String { showsTime ? clip.time : clip.videoDuration }

    var body: some View {
        Rectangle()
            .fill(geometry.coverColor.opacity(geometry.coverOpacity))
            .frame(width: geometry.cover.width, height: geometry.cover.height)
            .overlay {
                if !showsTime {
                    AsyncImage(url: clip.poster) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().scaledToFill()
                        case .failure where clip.posterFallback != nil:
                            AsyncImage(url: clip.posterFallback) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Image(systemName: "play.rectangle").foregroundStyle(.secondary)
                            }
                        default:
                            Image(systemName: "play.rectangle").foregroundStyle(.secondary)
                        }
                    }
                } else if let image = clip.image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.cover.width, height: geometry.cover.height)
                        .opacity(geometry.coverOpacity)
                } else {
                    Image(systemName: "film")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .topLeading) {
                if showsTime, !badgeTime.isEmpty {
                    let designWidth = min(geometry.time.width, geometry.cover.width)
                    let naturalWidth = (badgeTime as NSString).size(withAttributes: [.font: geometry.timeMeasureFont]).width
                        + 2 * geometry.timePadding
                    let width = geometry.timeAutoWidth ? min(designWidth, naturalWidth) : designWidth
                    let height = min(geometry.time.height, geometry.cover.height)
                    let spare = designWidth - width
                    let anchor = geometry.timeAlignment == .trailing ? spare : geometry.timeAlignment == .center ? spare / 2 : 0
                    let x = min(geometry.cover.width - width, max(0, geometry.time.minX - geometry.cover.minX + anchor))
                    let y = min(geometry.cover.height - height, max(0, geometry.time.minY - geometry.cover.minY))
                    Text(badgeTime)
                        .font(geometry.timeFont)
                        .foregroundStyle(geometry.timeColor.opacity(geometry.timeOpacity))
                        .lineLimit(1)
                        .padding(.horizontal, geometry.timePadding)
                        .padding(.top, geometry.timeTopPadding)
                        .padding(.bottom, geometry.timeBottomPadding)
                        .frame(width: width, height: height, alignment: .leading)
                        .background(.black.opacity(geometry.timeBackgroundOpacity),
                                    in: RoundedRectangle(cornerRadius: geometry.timeRadius))
                        .clipped()
                        .offset(x: x, y: y)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !showsTime, !badgeTime.isEmpty {
                    Text(badgeTime)
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityLabel(showsTime ? "开始时间 \(badgeTime)" : "视频时长 \(badgeTime)")
            .accessibilityHidden(badgeTime.isEmpty)
    }
}

private struct LibraryCard: View {
    let clip: Clip
    let geometry: CardGeometry
    var isVideo = false
    var videoTitle: String? = nil

    var body: some View {
        let name = isVideo ? (videoTitle ?? clip.video) : clip.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let labelsLeft = max(geometry.cover.maxX, isVideo ? geometry.title.minX : min(geometry.title.minX, geometry.athlete.minX))
        let rowTop = min(geometry.cover.minY, geometry.title.minY)
        HStack(alignment: .top, spacing: labelsLeft - geometry.cover.maxX) {
            Cover(clip: clip, showsTime: !isVideo, geometry: geometry)
                .padding(.top, geometry.cover.minY - rowTop)
            VStack(alignment: .leading, spacing: max(0, geometry.athlete.minY - geometry.title.maxY)) {
                if !name.isEmpty {
                    Group {
                        if isVideo {
                            Text(name)
                                .font(.body.weight(.semibold))
                                .lineLimit(3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            ClipTitle(title: name)
                        }
                    }
                        .padding(.leading, max(0, geometry.title.minX - labelsLeft))
                        .padding(.trailing, trailing(for: geometry.title))
                }
                if !(isVideo ? clip.author : clip.athlete).isEmpty {
                    Text(isVideo ? clip.author : clip.athlete)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.leading, max(0, geometry.athlete.minX - labelsLeft))
                        .padding(.trailing, trailing(for: geometry.athlete))
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.top, geometry.title.minY - rowTop)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func trailing(for box: CGRect) -> CGFloat {
        min(geometry.referenceWidth / 2, max(0, geometry.referenceWidth - box.maxX))
    }
}

private enum LibraryPrompt: Identifiable {
    case remove(ids: [Int], scope: String)
    case opened(id: Int, title: String)

    var id: String {
        switch self {
        case .remove: "remove"
        case .opened: "opened"
        }
    }
}

private enum LibrarySelection: Hashable {
    case clip(Int)
    case video(String)
}

private final class LibraryPageState: ObservableObject {
    @Published var category = Category.all
    @Published var tags: Set<String> = []
    @Published var athlete: String?
    @Published var favoritesOnly = false
    @Published var showingRename = false
    @Published var editingVideo = false
    @Published var editingID = 0
    @Published var editingOriginalVideo = ""
    @Published var editingName = ""
    @Published var editingAthlete = ""
    @Published var editingTags = ""
    @Published var prompt: LibraryPrompt?
    @Published var editMode: EditMode = .inactive
    @Published var selection: Set<LibrarySelection> = []
    @Published var query = ""
}

private struct LibraryVideoFilter {
    var category = Category.all
    var tags: Set<String> = []
    var athlete: String?
    var favoritesOnly = false
    var query = ""
}

private struct LibraryScreen: View {
    let cardGeometry: CardGeometry
    let navigation: LibraryNavigationModel
    @Binding var clips: [Clip]
    @Binding var sort: LibrarySort
    @Binding var videoNotes: [String: VideoNote]
    let opened: (Int) -> Void
    let deleted: ([Int]) -> Void
    let renamed: (Int, NSDictionary) -> Void
    let closeLibrary: () -> Void
    let allowsClipTap: () -> Bool

    @StateObject private var pageState = LibraryPageState()
    @State private var searchPresented = false
    @State private var expandedVideoID: String?
    @State private var videoFilters: [String: LibraryVideoFilter] = [:]
    private var selecting: Bool { pageState.editMode.isEditing }
    private var hasFilters: Bool { !pageState.tags.isEmpty || pageState.athlete != nil || pageState.favoritesOnly }

    private var categories: [Category] {
        Category.allCases
    }

    private var scoped: [Clip] {
        clips.filter {
            $0.matches(pageState.query, videoNote: videoNotes[$0.videoID]?.name ?? "")
        }
    }

    private var visible: [Clip] {
        members(of: pageState.category).sorted(by: sort.precedes)
    }

    private var currentVideo: String? {
        guard pageState.category == .videos else { return nil }
        return expandedVideoID
    }

    private func filterState(for video: String) -> LibraryVideoFilter {
        videoFilters[video] ?? LibraryVideoFilter()
    }

    private func updateVideoFilter(_ video: String, _ change: (inout LibraryVideoFilter) -> Void) {
        var state = filterState(for: video)
        change(&state)
        videoFilters[video] = state
    }

    private var searchText: Binding<String> {
        guard let id = currentVideo else { return $pageState.query }
        return Binding(get: { filterState(for: id).query }, set: { query in
            updateVideoFilter(id) { $0.query = query }
        })
    }

    private var searchPrompt: Text {
        Text(currentVideo == nil ? "搜索片段" : "搜索当前视频内的片段")
    }

    private func videoScoped(_ video: String) -> [Clip] {
        let state = filterState(for: video)
        return clips.filter { $0.videoID == video && $0.matches(state.query, videoNote: videoNotes[video]?.name ?? "") }
    }

    private func videoMembers(_ video: String, category: Category) -> [Clip] {
        let state = filterState(for: video)
        return videoScoped(video).filter { clip in
            let tags = Set(facetNames(for: clip, in: .tags))
            let athletes = facetNames(for: clip, in: .athletes)
            return (!(state.favoritesOnly || category == .favorites) || clip.favorite)
                && state.tags.isSubset(of: tags)
                && (state.athlete.map { athletes.contains($0) } ?? true)
                && (category != .tags || !tags.isEmpty)
                && (category != .athletes || !athletes.isEmpty)
        }
    }

    private func videoVisible(_ video: String) -> [Clip] {
        videoMembers(video, category: filterState(for: video).category).sorted(by: sort.precedes)
    }

    private var menuRows: [Clip] { currentVideo.map { videoVisible($0) } ?? visible }

    private var selectableRows: [LibrarySelection] {
        if let id = currentVideo { return videoVisible(id).map { .clip($0.id) } }
        return visible.map { rowSelection($0) }
    }

    private func setVideoExpanded(_ id: String, expanded: Bool) {
        guard !selecting, allowsClipTap(), expanded != (currentVideo == id) else { return }
        expandedVideoID = expanded ? id : nil
        ClipLibraryDiagnostics.append("inline video group \(expandedVideoID == nil ? "collapsed" : "expanded")")
    }

    private func videoExpansion(_ id: String) -> Binding<Bool> {
        Binding(get: { currentVideo == id }, set: { setVideoExpanded(id, expanded: $0) })
    }

    private func members(of category: Category) -> [Clip] {
        scoped.filter { clip in
            let tags = Set(facetNames(for: clip, in: .tags))
            let athletes = facetNames(for: clip, in: .athletes)
            let requiresFavorite = category != .videos && (pageState.favoritesOnly || category == .favorites)
            return (!requiresFavorite || clip.favorite)
                && pageState.tags.isSubset(of: tags)
                && (pageState.athlete.map { athletes.contains($0) } ?? true)
                && (category != .tags || !tags.isEmpty)
                && (category != .athletes || !athletes.isEmpty)
        }
    }

    private func facetNames(for clip: Clip, in category: Category) -> [String] {
        let names: [String]
        switch category {
        case .tags: names = clip.tags
        case .athletes: names = clip.athletes
        default: return []
        }
        return names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func facetCounts(for category: Category) -> [String: Int] {
        var counts: [String: Int] = [:]
        for clip in scoped where !pageState.favoritesOnly || clip.favorite {
            for name in Set(facetNames(for: clip, in: category)) {
                counts[name, default: 0] += 1
            }
        }
        return counts
    }

    var body: some View {
        let rows = visible
        return searchablePage(fixedHeader(list(rows: rows)))
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("关闭", systemImage: "xmark", action: closeLibrary)
                    .labelStyle(.iconOnly)
            }
            ToolbarItem(placement: .topBarTrailing) {
                if selecting {
                    Button("完成") { pageState.editMode = .inactive }
                } else {
                    moreMenu(menuRows.map(\.id))
                }
            }
            if selecting {
                ToolbarItemGroup(placement: .bottomBar) {
                    Text(pageState.selection.count.formatted())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("已选 \(pageState.selection.count) 项")
                    Spacer()
                    Button("删除所选项", role: .destructive) {
                        let ids = clips.filter {
                            pageState.selection.contains(.clip($0.id)) || pageState.selection.contains(.video($0.videoID))
                        }.map(\.id)
                        requestRemoval(ids, scope: "所选条目")
                    }
                    .disabled(pageState.selection.isEmpty)
                }
            }
        }
        .navigationTitle("片段库")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .background {
            LibraryTitleAppearanceProbe()
        }
        .alert(pageState.editingVideo ? "视频备注" : "重命名", isPresented: $pageState.showingRename) {
            TextField(pageState.editingVideo ? "备注" : "名称", text: $pageState.editingName)
            if !pageState.editingVideo {
                TextField("选手", text: $pageState.editingAthlete)
                TextField("标签", text: $pageState.editingTags)
            }
            Button("取消", role: .cancel) {}
            Button("保存") {
                saveRename(pageState.editingVideo ? .video(pageState.editingOriginalVideo) : .clip(pageState.editingID),
                           renameTitle: pageState.editingName, renameAthlete: pageState.editingAthlete, renameTags: pageState.editingTags)
            }
        }
        .environment(\.editMode, $pageState.editMode)
        .onChange(of: selectableRows) { _, items in
            pageState.selection.formIntersection(items)
        }
        .onChange(of: pageState.category) { _, category in
            if category != .videos { expandedVideoID = nil }
        }
        .onChange(of: videoRows(rows).map(\.videoID)) { _, ids in
            if let expandedVideoID, !ids.contains(expandedVideoID) { self.expandedVideoID = nil }
        }
        .onAppear {
            if let id = navigation.initialVideo {
                navigation.initialVideo = nil
                pageState.category = .videos
                expandedVideoID = id
            }
        }
        .onChange(of: selecting) { _, active in
            if active { searchPresented = false }
            else { pageState.selection.removeAll() }
        }
        .alert(item: $pageState.prompt, content: alert)
    }

    @ViewBuilder
    private func searchablePage<Content: View>(_ content: Content) -> some View {
        if selecting {
            content.toolbar(.visible, for: .bottomBar)
        } else if #available(iOS 26, *) {
            content
                .searchable(text: searchText, isPresented: $searchPresented, prompt: searchPrompt)
                .toolbar { DefaultToolbarItem(kind: .search, placement: .bottomBar) }
                .toolbar(.visible, for: .bottomBar)
        } else {
            content
                .searchable(text: searchText, isPresented: $searchPresented, prompt: searchPrompt)
                .toolbar(.hidden, for: .bottomBar)
        }
    }

    private func list(rows: [Clip]) -> some View {
        List(selection: selecting ? $pageState.selection : nil) {
            if pageState.category == .videos {
                ForEach(videoRows(rows), id: \.videoID) { clip in
                    if selecting && currentVideo == nil {
                        LibraryCard(clip: clip, geometry: cardGeometry, isVideo: true, videoTitle: title(for: clip))
                            .modifier(CardRow(geometry: cardGeometry))
                            .tag(rowSelection(clip))
                    } else {
                        DisclosureGroup(isExpanded: videoExpansion(clip.videoID)) {
                            videoHeaderFilters(clip.videoID)
                                .listRowInsets(EdgeInsets(top: headerRowSpacing / 2, leading: 0,
                                                         bottom: headerRowSpacing / 2, trailing: 0))
                                .listRowSeparator(.hidden)
                                .selectionDisabled(true)
                            let innerRows = videoVisible(clip.videoID)
                            if innerRows.isEmpty {
                                Text("没有符合条件的片段")
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 20)
                                    .listRowSeparator(.hidden)
                            }
                            ForEach(innerRows) { item in
                                if selecting {
                                    LibraryCard(clip: item, geometry: cardGeometry)
                                        .modifier(CardRow(geometry: cardGeometry))
                                        .tag(LibrarySelection.clip(item.id))
                                } else { clipRow(item) }
                            }
                        } label: {
                            videoDisclosureLabel(clip)
                        }
                        .modifier(CardRow(geometry: cardGeometry))
                    }
                }
            } else {
                ForEach(rows) { clip in
                    if selecting {
                        LibraryCard(clip: clip, geometry: cardGeometry)
                            .modifier(CardRow(geometry: cardGeometry))
                            .tag(rowSelection(clip))
                    } else { clipRow(clip) }
                }
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if rows.isEmpty {
                if pageState.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView(hasFilters ? "没有符合筛选的片段" : "暂无片段", systemImage: "rectangle.stack")
                } else {
                    emptySearch
                }
            }
        }
    }

    @ViewBuilder
    private func fixedHeader<Content: View>(_ content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .safeAreaBar(edge: .top, spacing: 0) { header }
                .scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content.safeAreaInset(edge: .top, spacing: 0) {
                header
                    .background(.regularMaterial)
            }
        }
    }

    private let headerMargin: CGFloat = 16
    private let headerRowSpacing: CGFloat = 12

    private var header: some View {
        VStack(alignment: .leading, spacing: headerRowSpacing) {
            headerFilters
        }
        .padding(.top, headerRowSpacing)
        .padding(.bottom, headerRowSpacing)
    }

    @ViewBuilder private var emptySearch: some View {
        let locale = Locale(identifier: Locale.preferredLanguages.first ?? Locale.current.identifier)
        if locale.language.languageCode?.identifier == "zh" {
            let traditional = locale.language.script?.identifier == "Hant"
            ContentUnavailableView {
                Label(traditional ? "找不到「\(pageState.query)」的結果" : "找不到“\(pageState.query)”的结果", systemImage: "magnifyingglass")
            } description: {
                Text(traditional ? "請檢查拼字，或嘗試其他搜尋字詞。" : "请检查拼写，或尝试其他搜索词。")
            }
        } else {
            ContentUnavailableView.search(text: pageState.query).environment(\.locale, locale)
        }
    }

    private var headerFilters: some View {
        VStack(spacing: headerRowSpacing) {

            tagRow {
                ForEach(categories) { option in
                    let count = option == .videos ? videoRows(members(of: option)).count : members(of: option).count
                    tagButton(option.rawValue, count: count,
                              selected: option == .favorites ? pageState.favoritesOnly : pageState.category == option) {
                        if option == .favorites {
                            pageState.favoritesOnly.toggle()
                            if pageState.favoritesOnly {
                                pageState.category = .favorites
                            } else if pageState.category == .favorites {
                                pageState.category = !pageState.tags.isEmpty ? .tags : (pageState.athlete != nil ? .athletes : .all)
                            }
                        } else {
                            pageState.category = option
                            if option == .all || option == .videos { pageState.favoritesOnly = false }
                            if option == .all || option == .tags {
                                pageState.tags.removeAll()
                            }
                            if option == .all || option == .athletes {
                                pageState.athlete = nil
                            }
                        }
                    }
                }
            }
            .accessibilityLabel("片段筛选")

            if pageState.category == .tags || !pageState.tags.isEmpty {
                facetRow(.tags, selected: pageState.tags) { tag in
                    if pageState.tags.remove(tag) == nil { pageState.tags.insert(tag) }
                }
            }
            if pageState.category == .athletes || pageState.athlete != nil {
                facetRow(.athletes, selected: Set([pageState.athlete].compactMap { $0 })) { athlete in
                    pageState.athlete = pageState.athlete == athlete ? nil : athlete
                }
            }
        }
        .foregroundStyle(.primary)
        .tint(Color.primary)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func facetRow(_ category: Category, selected: Set<String>, toggle: @escaping (String) -> Void) -> some View {
        let counts = facetCounts(for: category)
        let names = Set(counts.keys).union(selected).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        if !names.isEmpty {
            tagRow {
                ForEach(names, id: \.self) { name in
                    tagButton(name, count: counts[name, default: 0], selected: selected.contains(name)) {
                        toggle(name)
                    }
                }
            }
            .accessibilityLabel(category.rawValue)
        }
    }

    private func videoHeaderFilters(_ id: String) -> some View {
        let state = filterState(for: id)
        return VStack(spacing: headerRowSpacing) {
            tagRow {
                ForEach([Category.all, .tags, .athletes, .favorites]) { option in
                    tagButton(option.rawValue, count: videoMembers(id, category: option).count,
                              selected: option == .favorites ? state.favoritesOnly : state.category == option) {
                        updateVideoFilter(id) { filter in
                            if option == .favorites {
                                filter.favoritesOnly.toggle()
                                if filter.favoritesOnly { filter.category = .favorites }
                                else if filter.category == .favorites {
                                    filter.category = !filter.tags.isEmpty ? .tags : (filter.athlete != nil ? .athletes : .all)
                                }
                            } else {
                                filter.category = option
                                if option == .all { filter.favoritesOnly = false }
                                if option == .all || option == .tags { filter.tags.removeAll() }
                                if option == .all || option == .athletes { filter.athlete = nil }
                            }
                        }
                    }
                }
            }
            .accessibilityLabel("当前视频片段筛选")
            if state.category == .tags || !state.tags.isEmpty {
                videoFacetRow(id, category: .tags, selected: state.tags) { tag in
                    updateVideoFilter(id) { filter in
                        if filter.tags.remove(tag) == nil { filter.tags.insert(tag) }
                    }
                }
            }
            if state.category == .athletes || state.athlete != nil {
                videoFacetRow(id, category: .athletes, selected: Set([state.athlete].compactMap { $0 })) { athlete in
                    updateVideoFilter(id) { $0.athlete = $0.athlete == athlete ? nil : athlete }
                }
            }
        }
        .foregroundStyle(.primary)
        .tint(Color.primary)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func videoFacetRow(_ id: String, category: Category, selected: Set<String>, toggle: @escaping (String) -> Void) -> some View {
        let state = filterState(for: id)
        let counts = videoScoped(id).filter { !state.favoritesOnly || $0.favorite }.reduce(into: [String: Int]()) { result, clip in
            for name in Set(facetNames(for: clip, in: category)) { result[name, default: 0] += 1 }
        }
        let names = Set(counts.keys).union(selected).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if !names.isEmpty {
            tagRow {
                ForEach(names, id: \.self) { name in
                    tagButton(name, count: counts[name, default: 0], selected: selected.contains(name)) { toggle(name) }
                }
            }
            .accessibilityLabel(category.rawValue)
        }
    }

    private func setVideoTitleMode(_ showNote: Bool, for ids: Set<String>) {
        guard !ids.isEmpty else { return }
        var notes = videoNotes
        for id in ids { notes[id]?.showNote = showNote }
        videoNotes = notes
    }

    private func moreMenu(_ visibleIDs: [Int]) -> some View {
        Menu {
            if pageState.category == .videos {
                let noted = Set(videoRows(visible).map(\.videoID).filter { videoNotes[$0]?.name.isEmpty == false })
                let modes = Set(noted.compactMap { videoNotes[$0]?.showNote })
                Menu {
                    if modes.count > 1 {
                        // Existing per-video preferences may be mixed. Do not show a false checkmark.
                        Button("原标题") { setVideoTitleMode(false, for: noted) }
                        Button("备注") { setVideoTitleMode(true, for: noted) }
                    } else {
                        Picker("视频标题", selection: Binding<Bool>(
                            get: { !noted.isEmpty && noted.allSatisfy { videoNotes[$0]?.showNote == true } },
                            set: { setVideoTitleMode($0, for: noted) }
                        )) {
                            Text("原标题").tag(false)
                            Text("备注").tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.inline)
                    }
                } label: {
                    Label("视频标题", systemImage: "textformat")
                }
                .disabled(noted.isEmpty)
            }
            Button("选择", systemImage: "checkmark.circle") {
                pageState.selection.removeAll()
                pageState.editMode = .active
            }
            .disabled(visibleIDs.isEmpty)
            Menu {
                Picker("排序方式", selection: $sort) {
                    ForEach(LibrarySort.allCases) { choice in
                        Text(choice.rawValue).tag(choice)
                    }
                }
                .labelsHidden()
                .pickerStyle(.inline)
            } label: {
                Label("排序方式", systemImage: "arrow.up.arrow.down")
            }
            Button(role: .destructive) {
                let searching = !pageState.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let scope = currentVideo != nil ? "当前视频内显示的片段" : (hasFilters ? "当前筛选结果" : (searching ? "当前搜索结果" : "当前片段库"))
                requestRemoval(visibleIDs, scope: scope)
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(visibleIDs.isEmpty)
        } label: {
            Label("更多", systemImage: "ellipsis").labelStyle(.iconOnly)
        }
        .menuOrder(.fixed)
    }

    private func tagRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8, content: content)
                .padding(.horizontal, headerMargin)
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .frame(maxWidth: .infinity)
        .ignoresSafeArea(.container, edges: .horizontal)
    }

    private func tagButton(_ option: String, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("\(option) \(count)").monospacedDigit().fixedSize()
        }
        .buttonStyle(TagButtonStyle(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func videoRows(_ rows: [Clip]) -> [Clip] {
        var seen = Set<String>()
        return rows.filter { seen.insert($0.videoID).inserted }
    }

    private func requestRemoval(_ ids: [Int], scope: String) {
        guard !ids.isEmpty else { return }
        pageState.prompt = .remove(ids: ids, scope: scope)
    }

    private func alert(for prompt: LibraryPrompt) -> Alert {
        switch prompt {
        case let .remove(ids, scope):
            return Alert(
                title: Text("删除片段？"),
                message: Text("删除「\(scope)」中的 \(ids.count) 条模拟片段？"),
                primaryButton: .cancel(Text("取消")),
                secondaryButton: .destructive(Text("删除")) {
                    let removed = Set(ids)
                    clips.removeAll { removed.contains($0.id) }
                    deleted(ids)
                    pageState.selection.removeAll()
                    pageState.editMode = .inactive
                }
            )
        case let .opened(id, title):
            return Alert(title: Text("跳到片段起点？"), message: Text(title),
                         primaryButton: .cancel(Text("取消")),
                         secondaryButton: .default(Text("跳始")) {
                             ClipLibraryDiagnostics.append("clip jump confirmed from \(currentVideo == nil ? "home" : "inline video group")")
                             pageState.prompt = nil
                             opened(id)
                         })
        }
    }

    private func rowSelection(_ clip: Clip) -> LibrarySelection {
        pageState.category == .videos ? .video(clip.videoID) : .clip(clip.id)
    }

    private func startRename(_ clip: Clip, videoGroup: Bool) {
        searchPresented = false
        pageState.editingVideo = videoGroup
        pageState.editingID = clip.id
        pageState.editingOriginalVideo = clip.videoID
        pageState.editingName = videoGroup ? videoNotes[clip.videoID]?.name ?? "" : clip.name
        pageState.editingAthlete = clip.athlete
        pageState.editingTags = clip.tags.joined(separator: "、")
        pageState.showingRename = true
    }
    private func saveRename(_ target: LibrarySelection, renameTitle: String, renameAthlete: String, renameTags: String) {
        let title = renameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        switch target {
        case .clip(let id):
            guard let index = clips.firstIndex(where: { $0.id == id }) else { break }
            let athlete = renameAthlete.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = renameTags.components(separatedBy: CharacterSet(charactersIn: "、，,"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            var tags = [String]()
            for tag in parts where !tags.contains(tag) { tags.append(tag) }
            clips[index].name = title
            clips[index].athlete = athlete
            clips[index].tags = tags
            renamed(id, ["name": title, "athlete": athlete, "tags": tags] as NSDictionary)
        case .video(let id):
            if title.isEmpty {
                videoNotes.removeValue(forKey: id)
            } else {
                videoNotes[id, default: VideoNote()].name = title
            }
        }
    }

    private func title(for clip: Clip) -> String {
        guard let note = videoNotes[clip.videoID], note.showNote, !note.name.isEmpty else { return clip.video }
        return note.name
    }

    private func renameButton(_ clip: Clip, videoGroup: Bool) -> some View {
        Button { startRename(clip, videoGroup: videoGroup) } label: { Image(systemName: "pencil") }
            .tint(videoGroup ? .blue : .orange)
            .accessibilityLabel(videoGroup ? "添加备注" : "重命名")
    }

    private func favoriteButton(_ clip: Clip) -> some View {
        Button {
            guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return }
            let favorite = !clips[index].favorite
            withAnimation { clips[index].favorite = favorite }
            // The existing edit bridge merges fields into the stable video/clip ID record.
            renamed(clip.id, ["favorite": NSNumber(value: favorite)] as NSDictionary)
        } label: {
            Image(uiImage: FavoriteSwipeGlyph.image(filled: clip.favorite))
                .renderingMode(.template)
        }
        .tint(.yellow)
        .accessibilityLabel(clip.favorite ? "取消收藏" : "收藏")
    }

    private func clipRow(_ clip: Clip) -> some View {
        Button {
            guard allowsClipTap() else { return }
            pageState.prompt = .opened(id: clip.id, title: clip.name)
        } label: {
            LibraryCard(clip: clip, geometry: cardGeometry)
                .background { LibrarySwipeRowProbe(navigation: navigation, video: nil, inset: cardGeometry.cover.minX) }
        }
        .buttonStyle(.plain)
        .modifier(CardRow(geometry: cardGeometry))
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if !selecting {
                Button {
                    requestRemoval([clip.id], scope: clip.name.isEmpty ? clip.time : clip.name)
                } label: {
                    Image(systemName: "trash")
                }
                .accessibilityLabel("删除")
                .tint(.red)
                renameButton(clip, videoGroup: false)
                favoriteButton(clip)
            }
        }
    }

    private func videoDisclosureLabel(_ clip: Clip) -> some View {
        LibraryCard(clip: clip, geometry: cardGeometry, isVideo: true, videoTitle: title(for: clip))
            .contentShape(Rectangle())
            .background { LibrarySwipeRowProbe(navigation: navigation, video: nil, inset: cardGeometry.cover.minX) }
            .selectionDisabled(selecting)
            // Attach video actions only to the label, never to the child clips.
            .swipeActions(edge: .trailing, allowsFullSwipe: true) { videoSwipeActions(clip) }
    }

    @ViewBuilder
    private func videoSwipeActions(_ clip: Clip) -> some View {
        if !selecting {
            Button {
                requestRemoval(clips.filter { $0.videoID == clip.videoID }.map(\.id), scope: title(for: clip))
            } label: { Image(systemName: "trash") }
            .accessibilityLabel("删除")
            .tint(.red)
            renameButton(clip, videoGroup: true)
        }
    }
}

// Render both SF Symbols into transparent template bitmaps so SwiftUI's
// automatic swipe-action symbol variants cannot turn the outline into a fill.
@MainActor
private enum FavoriteSwipeGlyph {
    private static let outline = make("star")
    private static let solid = make("star.fill")

    static func image(filled: Bool) -> UIImage { filled ? solid : outline }

    private static func make(_ name: String) -> UIImage {
        guard let source = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)) else { return UIImage() }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let bitmap = UIGraphicsImageRenderer(size: source.size, format: format).image { _ in
            source.withTintColor(.white, renderingMode: .alwaysOriginal).draw(at: .zero)
        }
        return bitmap.withRenderingMode(.alwaysTemplate)
    }
}

private struct TagAppearance: ViewModifier {
    let selected: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .background {
                Capsule()
                    .fill(selected ? Color(red: 1, green: 0, blue: 0.2) : Color(uiColor: .secondarySystemBackground))
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.24 : 0.13), radius: 2, x: 0, y: 0)
            }
            .contentShape(Capsule())
    }
}

private struct TagButtonStyle: ButtonStyle {
    let selected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(TagAppearance(selected: selected))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: selected)
            .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.76),
                       value: configuration.isPressed)
    }
}

private struct CardRow: ViewModifier {
    let geometry: CardGeometry

    func body(content: Content) -> some View {
        content
            .listRowInsets(EdgeInsets(top: geometry.rowGap / 2, leading: geometry.cover.minX,
                                      bottom: geometry.rowGap / 2, trailing: geometry.cover.minX))
            .listRowSeparator(.hidden)
    }
}

@MainActor
@objc(YTClipLibraryDiagnostics)
final class ClipLibraryDiagnostics: NSObject {
    private static var entries: [String] = []

    @objc static func append(_ message: String) {
        let stamp = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
        entries.append("\(stamp) \(message)")
        if entries.count > 240 { entries.removeFirst(entries.count - 240) }
    }

    @objc static func snapshot() -> [String] { entries }
}

@MainActor
private final class LibraryNavigationModel: ObservableObject {
    var initialVideo: String?
    var closeLibrary: (() -> Void)?
    var closeSwipeInProgress = false
    let swipeRows = NSHashTable<LibrarySwipeRowView>.weakObjects()
    var suppressClipTapUntil: TimeInterval = 0

    var allowsClipTap: Bool {
        !closeSwipeInProgress && ProcessInfo.processInfo.systemUptime >= suppressClipTapUntil
    }

    init(video: String?) {
        initialVideo = video
    }

    func hasRevealedRow(at point: CGPoint, in container: UIView) -> Bool {
        swipeRows.allObjects.contains { $0.isRevealed(at: point, in: container) }
    }
}

// Geometry-only observation of native List rows: no custom swipe animation,
// gesture on the card, or private swipe action view/class is required.
private final class LibrarySwipeRowView: UIView {
    var video: String?
    var inset: CGFloat = 16

    func isRevealed(at point: CGPoint, in container: UIView) -> Bool {
        guard window != nil, window === container.window, bounds.width > 1 else { return false }
        var ancestor = superview
        var list: UIScrollView?
        while let current = ancestor {
            if current.isHidden || current.alpha < 0.05 { return false }
            if let scroll = current as? UIScrollView {
                list = scroll
                break
            }
            ancestor = current.superview
        }
        guard let list, list.isDescendant(of: container) else { return false }
        let touch = container.convert(point, to: list)
        let row = convert(bounds, to: list)
        let visible = list.bounds
        guard visible.contains(touch), row.minY <= touch.y, touch.y <= row.maxY,
              row.maxY > visible.minY, row.minY < visible.maxY else { return false }
        let left = visible.minX + list.adjustedContentInset.left
        let right = visible.maxX - list.adjustedContentInset.right
        let rtl = list.effectiveUserInterfaceLayoutDirection == .rightToLeft
        // A revealed native row shifts beyond its normal leading inset.
        // Also cover layouts in which native List shrinks its content width.
        if rtl {
            return row.maxX > right + 6 || row.minX - left > inset + 45
        }
        return row.minX < left - 6 || right - row.maxX > inset + 45
    }
}

private struct LibrarySwipeRowProbe: UIViewRepresentable {
    let navigation: LibraryNavigationModel
    let video: String?
    let inset: CGFloat

    func makeUIView(context: Context) -> LibrarySwipeRowView {
        let view = LibrarySwipeRowView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: LibrarySwipeRowView, context: Context) {
        view.video = video
        view.inset = inset
        navigation.swipeRows.add(view)
    }
}

@MainActor
@objc(YTClipLibraryNavigation)
final class ClipLibraryNavigation: UIViewController, UIGestureRecognizerDelegate {
    private let navigation: LibraryNavigationModel
    private let host: UIHostingController<LibraryRoot>
    private let onExit: () -> Void
    private var closing = false
    private var edgeSwipe: UIScreenEdgePanGestureRecognizer?
    private var contentSwipeNearEdge = false
    private weak var nativeEdge: UIScreenEdgePanGestureRecognizer?
    private var savedHostEdgeEnabled: Bool?
    private weak var activeCloseSwipe: UIPanGestureRecognizer?
    private weak var swipeScrollView: UIScrollView?
    private var closeSwipeMovementAnchor: CGFloat = 0
    private var lastCloseSwipeAdvance: TimeInterval = 0

    fileprivate init(root: LibraryRoot, navigation: LibraryNavigationModel, onExit: @escaping () -> Void) {
        self.navigation = navigation
        self.onExit = onExit
        host = UIHostingController(rootView: root)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overCurrentContext
        modalTransitionStyle = .coverVertical
        navigation.closeLibrary = { [weak self] in self?.closeLibrary(trigger: "button") }
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)

        let edge = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleCloseSwipe(_:)))
        edge.edges = direction > 0 ? .left : .right
        edge.maximumNumberOfTouches = 1
        edge.cancelsTouchesInView = true
        edge.delegate = self
        view.addGestureRecognizer(edge)
        edgeSwipe = edge
        edge.isEnabled = nativeEdge == nil

        let swipe = UIPanGestureRecognizer(target: self, action: #selector(handleCloseSwipe(_:)))
        swipe.maximumNumberOfTouches = 1
        swipe.cancelsTouchesInView = true
        swipe.delegate = self
        view.addGestureRecognizer(swipe)
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .portrait }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setNeedsUpdateOfSupportedInterfaceOrientations()
        guard let scene = view.window?.windowScene, scene.interfaceOrientation != .portrait else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { error in
            DispatchQueue.main.async {
                ClipLibraryDiagnostics.append("library portrait request failed code=\((error as NSError).code)")
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed { releaseLibraryHostEdge() }
        guard isBeingDismissed, !closing else { return }
        closing = true
        ClipLibraryDiagnostics.append("library dismissed outside its close handler")
        DispatchQueue.main.async { [self] in onExit() }
    }

    private var direction: CGFloat { view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1 }

    private var canClose: Bool {
        !closing && !isBeingPresented && !isBeingDismissed &&
            presentingViewController != nil && viewIfLoaded?.window != nil && presentedViewController == nil
    }

    @objc var shouldTraceLibrarySwipes: Bool { !closing }
    @objc func setLibraryHostEdge(_ gesture: UIScreenEdgePanGestureRecognizer?) {
        if nativeEdge !== gesture, activeCloseSwipe === nativeEdge {
            activeCloseSwipe = nil
            navigation.closeSwipeInProgress = false
        }
        if nativeEdge !== gesture { restoreHostEdge() }
        nativeEdge = gesture
        updateEdgeOwnership()
        ClipLibraryDiagnostics.append("library edge source=\(gesture == nil ? "fallback" : "youtube")")
    }

    private func restoreHostEdge() {
        if let enabled = savedHostEdgeEnabled { nativeEdge?.isEnabled = enabled }
        savedHostEdgeEnabled = nil
    }

    private func updateEdgeOwnership() {
        edgeSwipe?.isEnabled = nativeEdge == nil
        restoreHostEdge()
        ClipLibraryDiagnostics.append("library edge ownership page=library hostEnabled=\(nativeEdge?.isEnabled ?? false)")
    }

    @objc func releaseLibraryHostEdge() {
        restoreHostEdge()
        nativeEdge = nil
    }

    @objc func handleLibraryHostEdge(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard gesture === nativeEdge else { return }
        handleCloseSwipe(gesture)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let point = touch.location(in: view)
        let edgeDistance = direction > 0 ? point.x - view.bounds.minX : view.bounds.maxX - point.x
        if edgeDistance <= 24 && shouldTraceLibrarySwipes {
            let recognizer = gestureRecognizer === edgeSwipe ? "edge" : "content"
            ClipLibraryDiagnostics.append("library swipe received recognizer=\(recognizer) x=\(Int(edgeDistance.rounded())) canClose=\(canClose)")
        }
        guard canClose else { return false }
        if gestureRecognizer === edgeSwipe { return edgeDistance <= 24 }
        // Leave the immediate screen edge to the edge recognizer. The content
        // recognizer still covers the rest of the library, including near the edge.
        guard edgeDistance > (nativeEdge == nil ? 12 : 24) else { return false }
        if edgeDistance > 24, navigation.hasRevealedRow(at: point, in: view) {
            ClipLibraryDiagnostics.append("library root row-close touch prioritized")
            return false
        }
        contentSwipeNearEdge = edgeDistance <= 24
        swipeScrollView = nil
        var candidate = touch.view
        while let current = candidate, current !== view {
            if current is UITextInput { return false }
            if let scroll = current as? UIScrollView {
                let inset = scroll.adjustedContentInset
                let canScrollHorizontally = scroll.contentSize.width + inset.left + inset.right > scroll.bounds.width + 1
                let canScrollVertically = scroll.contentSize.height + inset.top + inset.bottom > scroll.bounds.height + 1
                if scroll.alwaysBounceHorizontal ||
                    (canScrollHorizontally && !scroll.alwaysBounceVertical && !canScrollVertically) {
                    return false
                }
                if swipeScrollView == nil { swipeScrollView = scroll }
            }
            candidate = current.superview
        }
        return swipeScrollView != nil ||
            (point.y >= view.safeAreaInsets.top + 88 && point.y <= view.bounds.maxY - view.safeAreaInsets.bottom - 52)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        guard canClose else { return false }
        let velocity = pan.velocity(in: view)
        let displacement = pan.translation(in: view)
        let motion = velocity == .zero ? displacement : velocity
        let accepted = direction * motion.x > 1.25 * abs(motion.y)
        let recognizer = gestureRecognizer === edgeSwipe ? "edge" : "content"
        ClipLibraryDiagnostics.append("library swipe direction recognizer=\(recognizer) accepted=\(accepted) vx=\(velocity.x) vy=\(velocity.y)")
        return accepted
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if canClose, let edge = edgeSwipe, otherGestureRecognizer === edge, gestureRecognizer !== edge {
            return false
        }
        if canClose, let edge = edgeSwipe, gestureRecognizer === edge,
           let otherView = otherGestureRecognizer.view,
           otherView === view || otherView.isDescendant(of: view) || view.isDescendant(of: otherView) {
            return otherGestureRecognizer is UIPanGestureRecognizer || otherGestureRecognizer is UISwipeGestureRecognizer
        }
        guard canClose, let scroll = swipeScrollView, let other = otherGestureRecognizer.view,
              other === scroll || other.isDescendant(of: scroll) else { return false }
        return otherGestureRecognizer is UIPanGestureRecognizer || otherGestureRecognizer is UISwipeGestureRecognizer
    }

    private func closeLibrary(trigger: String) {
        guard canClose else { return }
        closing = true
        view.endEditing(true)
        let context = presentingViewController
        ClipLibraryDiagnostics.append("root local modal close began trigger=\(trigger)")
        dismiss(animated: true) { [self, weak context] in
            context?.setNeedsUpdateOfSupportedInterfaceOrientations()
            ClipLibraryDiagnostics.append("root local modal close completed trigger=\(trigger)")
            onExit()
        }
    }

    @objc private func handleCloseSwipe(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard canClose, activeCloseSwipe == nil else { return }
            if gesture === nativeEdge {
                let point = gesture.location(in: view)
                guard view.bounds.contains(point), let window = view.window,
                      let hit = window.hitTest(gesture.location(in: window), with: nil),
                      hit === view || hit.isDescendant(of: view) else { return }
            }
            activeCloseSwipe = gesture
            if gesture === nativeEdge || gesture === edgeSwipe { ClipLibraryDiagnostics.append("root edge swipe began source=\(gesture === nativeEdge ? "youtube" : "fallback")") }
            navigation.closeSwipeInProgress = true
            closeSwipeMovementAnchor = direction * gesture.translation(in: view).x
            lastCloseSwipeAdvance = ProcessInfo.processInfo.systemUptime
        case .changed:
            guard activeCloseSwipe === gesture else { return }
            let position = direction * gesture.translation(in: view).x
            let movement = position - closeSwipeMovementAnchor
            if abs(movement) >= 3 {
                closeSwipeMovementAnchor = position
                if movement > 0 {
                    lastCloseSwipeAdvance = ProcessInfo.processInfo.systemUptime
                }
            }
        case .ended, .cancelled, .failed:
            guard activeCloseSwipe === gesture else { return }
            activeCloseSwipe = nil
            let wasSwiping = navigation.closeSwipeInProgress
            navigation.closeSwipeInProgress = false
            if wasSwiping { navigation.suppressClipTapUntil = ProcessInfo.processInfo.systemUptime + 0.12 }
            if gesture === edgeSwipe && gesture.state != .ended {
                ClipLibraryDiagnostics.append("root edge swipe stopped state=\(gesture.state.rawValue) began=\(wasSwiping)")
            }
            guard gesture.state == .ended, wasSwiping, canClose else { return }
            let translation = direction * gesture.translation(in: view).x
            let speed = direction * gesture.velocity(in: view).x
            let swipeFromEdge = gesture === nativeEdge || gesture === edgeSwipe || contentSwipeNearEdge
            let minDistance: CGFloat = swipeFromEdge ? 36 : 64
            let quickDistance: CGFloat = swipeFromEdge ? 18 : 34
            let quickSpeed: CGFloat = swipeFromEdge ? 360 : 500
            let stationaryTime = ProcessInfo.processInfo.systemUptime - lastCloseSwipeAdvance
            let shouldClose = stationaryTime < 0.25 && speed > -280 && (translation >= minDistance ||
                (translation >= quickDistance && speed >= quickSpeed))
            let trigger = gesture === nativeEdge ? "native-edge" : (swipeFromEdge ? "edge" : "content")
            let stationaryMilliseconds = Int(stationaryTime * 1_000)
            ClipLibraryDiagnostics.append("root swipe release trigger=\(trigger) finish=\(shouldClose) distance=\(translation) stationaryMs=\(stationaryMilliseconds)")
            if shouldClose { closeLibrary(trigger: trigger) }
        default:
            break
        }
    }
}

private final class LibraryClipStore: ObservableObject {
    private static let notesKey = "YTFrameStep.VideoNotes.v1"
    @Published var clips: [Clip]
    @Published var videoNotes: [String: VideoNote] {
        didSet {
            if let data = try? JSONEncoder().encode(videoNotes) {
                UserDefaults.standard.set(data, forKey: Self.notesKey)
            }
        }
    }

    init(clips: [Clip]) {
        self.clips = clips
        let data = UserDefaults.standard.data(forKey: Self.notesKey)
        videoNotes = data.flatMap { try? JSONDecoder().decode([String: VideoNote].self, from: $0) } ?? [:]
    }
}

private struct LibraryRoot: View {
    @ObservedObject var store: LibraryClipStore
    @ObservedObject var navigation: LibraryNavigationModel
    @AppStorage("YTPanelPreview.LibrarySort") private var sort = LibrarySort.viewed
    let cardGeometry: CardGeometry
    let opened: (Int) -> Void
    let deleted: ([Int]) -> Void
    let renamed: (Int, NSDictionary) -> Void

    var body: some View {
        NavigationStack {
            LibraryScreen(cardGeometry: cardGeometry, navigation: navigation, clips: $store.clips,
                          sort: $sort, videoNotes: $store.videoNotes, opened: opened, deleted: deleted,
                          renamed: renamed, closeLibrary: { navigation.closeLibrary?() },
                          allowsClipTap: { navigation.allowsClipTap })
        }
    }
}

// Scope the native title font to the homepage's navigation item. Copy its
// existing appearances to preserve backgrounds, colors and system transitions.
private struct LibraryTitleAppearanceProbe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> LibraryTitleAppearanceController {
        LibraryTitleAppearanceController()
    }

    func updateUIViewController(_ controller: LibraryTitleAppearanceController, context: Context) {
        controller.scheduleAppearanceUpdate()
    }
}

@MainActor
private final class LibraryTitleAppearanceController: UIViewController {
    private var scheduled = false
    private var didReport = false

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        scheduleAppearanceUpdate()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scheduleAppearanceUpdate()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scheduleAppearanceUpdate()
    }

    func scheduleAppearanceUpdate() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            self.applyAppearance()
        }
    }

    private func applyAppearance() {
        guard viewIfLoaded?.window != nil else { return }
        var owner: UIViewController? = self
        var navigation: UINavigationController?
        while let controller = owner {
            if let found = controller as? UINavigationController ?? controller.navigationController {
                navigation = found
                break
            }
            owner = controller.parent
        }
        guard let bar = navigation?.navigationBar, let item = bar.topItem,
              item.title == "片段库" else { return }

        let font = UIFont.systemFont(ofSize: 22, weight: .bold)
        func styled(_ source: UINavigationBarAppearance) -> UINavigationBarAppearance? {
            if let current = source.titleTextAttributes[.font] as? UIFont, current.isEqual(font) {
                return nil
            }
            guard let copy = source.copy() as? UINavigationBarAppearance else { return nil }
            copy.titleTextAttributes[.font] = font
            return copy
        }

        if let appearance = styled(item.standardAppearance ?? bar.standardAppearance) {
            item.standardAppearance = appearance
        }
        if let edge = item.scrollEdgeAppearance ?? bar.scrollEdgeAppearance,
           let appearance = styled(edge) {
            item.scrollEdgeAppearance = appearance
        }
        if let compact = item.compactAppearance ?? bar.compactAppearance,
           let appearance = styled(compact) {
            item.compactAppearance = appearance
        }
        if let compactEdge = item.compactScrollEdgeAppearance ?? bar.compactScrollEdgeAppearance,
           let appearance = styled(compactEdge) {
            item.compactScrollEdgeAppearance = appearance
        }
        if !didReport {
            didReport = true
            ClipLibraryDiagnostics.append("library native title appearance applied font=22pt bold")
        }
    }
}

private struct HostedClipContent: UIViewRepresentable {
    let view: UIView

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        attachCard(to: container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        attachCard(to: container)
    }

    static func dismantleUIView(_ container: UIView, coordinator: ()) {
        for card in container.subviews { card.removeFromSuperview() }
    }

    private func attachCard(to container: UIView) {
        if view.superview !== container { container.addSubview(view) }
        view.frame = CGRect(origin: .zero, size: view.bounds.size)
    }
}

private struct ClipScrollProbe: UIViewRepresentable {
    let resolved: (UIScrollView) -> Void

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.resolved = resolved
        return probe
    }

    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        var resolved: ((UIScrollView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            findScrollView()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            findScrollView()
        }

        private func findScrollView() {
            guard window != nil, let resolved else { return }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    self.resolved = nil
                    DispatchQueue.main.async { [weak scroll] in
                        if let scroll, scroll.window != nil { resolved(scroll) }
                    }
                    return
                }
                ancestor = view.superview
            }
        }
    }
}

private struct FloatingClipList: View {
    struct Row: Identifiable {
        let id: Int
        let index: NSNumber?
        let view: UIView
        let frame: CGRect
    }

    let rows: [Row]
    let top: CGFloat
    let bottom: CGFloat
    let stride: CGFloat
    let deleteClip: (NSNumber) -> Void
    let renameClip: (NSNumber) -> Void
    let scrollReady: (UIScrollView) -> Void
    @State private var revisions: [Int: Int] = [:]
    @State private var visibleRows: Set<Int> = []

    init(rows: [Row], top: CGFloat, bottom: CGFloat, stride: CGFloat,
         deleteClip: @escaping (NSNumber) -> Void, renameClip: @escaping (NSNumber) -> Void,
         scrollReady: @escaping (UIScrollView) -> Void) {
        self.rows = rows
        self.top = top
        self.bottom = bottom
        self.stride = stride
        self.deleteClip = deleteClip
        self.renameClip = renameClip
        self.scrollReady = scrollReady
    }

    private struct RenderedRow: Identifiable {
        struct ID: Hashable {
            let row: Int
            let revision: Int
        }
        let row: Row
        let id: ID
    }

    var body: some View {
        let rendered = rows.map { RenderedRow(row: $0, id: .init(row: $0.id, revision: revisions[$0.id, default: 0])) }
        return List {
            Color.clear
                .frame(height: max(0, top))
                .background { ClipScrollProbe(resolved: scrollReady) }
                .modifier(FloatingListRow())
                .accessibilityHidden(true)

            ForEach(rendered) { entry in
                let row = entry.row
                FloatingSwipeCard(row: row,
                                  height: row.id == rows.count - 1 ? row.frame.height : stride,
                                  topOffset: row.id == 0 ? min(0, top) : 0,
                                  deleteClip: deleteClip, renameClip: renameClip)
                    .modifier(FloatingListRow())
                    .onAppear { visibleRows.insert(row.id) }
                    .onDisappear {
                        visibleRows.remove(row.id)
                        DispatchQueue.main.async {
                            guard !visibleRows.contains(row.id), revisions[row.id, default: 0] == entry.id.revision else { return }
                            // Give the next native cell a new identity so SwiftUI drops its old swipe offset.
                            revisions[row.id, default: 0] &+= 1
                        }
                    }
            }

            Color.clear
                .frame(height: bottom)
                .modifier(FloatingListRow())
                .accessibilityHidden(true)
        }
        .listStyle(.plain)
        .listRowSpacing(0)
        .environment(\.defaultMinListRowHeight, 0)
        .contentMargins(.all, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
    }
}

private struct FloatingSwipeCard: View {
    let row: FloatingClipList.Row
    let height: CGFloat
    let topOffset: CGFloat
    let deleteClip: (NSNumber) -> Void
    let renameClip: (NSNumber) -> Void

    var body: some View {
        let card = Color.clear
            .frame(height: max(1, height + topOffset))
            .overlay(alignment: .topLeading) {
                HostedClipContent(view: row.view)
                    .frame(width: row.frame.width, height: row.frame.height)
                    .padding(.leading, row.frame.minX)
                    .offset(y: topOffset)
            }
        Group {
            if let index = row.index {
                card.swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button { deleteClip(index) } label: { Image(systemName: "trash") }
                        .accessibilityLabel("删除")
                        .tint(.red)
                    Button { renameClip(index) } label: { Image(systemName: "pencil") }
                        .accessibilityLabel("重命名")
                        .tint(.orange)
                }
            } else {
                card
            }
        }
    }
}

private struct FloatingListRow: ViewModifier {
    func body(content: Content) -> some View {
        content
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

@MainActor
@objc(YTNativeLibraryPreview)
final class NativeLibraryPreview: NSObject {
    @objc(makeFloatingClipListWithRows:indices:top:bottom:stride:deleted:renamed:scrollReady:)
    static func makeFloatingClipList(rows: [UIView], indices: [NSNumber], top: CGFloat, bottom: CGFloat, stride: CGFloat,
                                    deleted: @escaping (NSNumber) -> Void,
                                    renamed: @escaping (NSNumber) -> Void,
                                    scrollReady: @escaping (UIScrollView) -> Void) -> UIViewController {
        let entries = rows.enumerated().map { position, view in
            FloatingClipList.Row(id: position, index: indices.indices.contains(position) ? indices[position] : nil,
                                 view: view, frame: view.frame)
        }
        let controller = UIHostingController(rootView: FloatingClipList(rows: entries, top: top, bottom: bottom,
                                                                           stride: stride, deleteClip: deleted, renameClip: renamed,
                                                                           scrollReady: scrollReady))
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        return controller
    }

    @objc(makeWithSamples:page:shelfPage:video:opened:deleted:renamed:closed:)
    static func make(samples: NSArray, page: NSDictionary, shelfPage: NSDictionary, video: String?,
                     opened: @escaping (NSNumber) -> Void,
                     deleted: @escaping (NSArray) -> Void,
                     renamed: @escaping (NSNumber, NSDictionary) -> Void,
                     closed: @escaping () -> Void) -> UIViewController {
        let clips = samples.enumerated().compactMap { index, item in
            (item as? NSDictionary).map { Clip(id: index, data: $0) }
        }
        let navigation = LibraryNavigationModel(video: video)
        let root = LibraryRoot(
            store: LibraryClipStore(clips: clips), navigation: navigation,
            cardGeometry: CardGeometry(page: page, shelf: shelfPage),
            opened: { opened(NSNumber(value: $0)) },
            deleted: { deleted($0.map { NSNumber(value: $0) } as NSArray) },
            renamed: { renamed(NSNumber(value: $0), $1) }
        )
        return ClipLibraryNavigation(root: root, navigation: navigation, onExit: closed)
    }
}
