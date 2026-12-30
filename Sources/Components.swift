import AppKit
import SwiftUI

struct FeedLoadingState: View {
    let title: String
    var topPadding: CGFloat = 90

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(title)
                .font(Theme.inter(13))
                .foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, topPadding)
    }
}

struct FeedEmptyState: View {
    let symbol: String
    let title: String
    let message: String

    var symbolSize: CGFloat = 34
    var symbolWeight: Font.Weight = .regular
    var symbolOpacity: Double = 1
    var titleFont: Font = Theme.inter(17, weight: .bold)
    var messageFont: Font = Theme.inter(13)
    var spacing: CGFloat = 8
    var horizontalPadding: CGFloat = 32
    var topPadding: CGFloat = 90
    var verticalPadding: CGFloat = 0

    var body: some View {
        VStack(spacing: spacing) {
            Image(systemName: symbol)
                .font(.system(size: symbolSize, weight: symbolWeight))
                .foregroundColor(Theme.textSecondary.opacity(symbolOpacity))
            Text(title)
                .font(titleFont)
                .foregroundColor(Theme.textPrimary)
            Text(message)
                .font(messageFont)
                .foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, horizontalPadding)
        .padding(.top, topPadding)
        .padding(.vertical, verticalPadding)
    }
}

struct AvatarView: View {
    let account: Account
    let size: CGFloat
    var enablePeek: Bool = true

    @State private var showPeek = false
    @Environment(\.displayScale) private var displayScale

    /// Row-sized avatars use the CDN thumbnail; large ones keep the original.
    private var imageURL: URL? {
        guard let url = account.avatarURL else { return nil }
        return size <= 64 ? AvatarURL.thumbnail(for: url) : url
    }

    var body: some View {
        avatarContent
            .overlay {
                if enablePeek {
                    ForceClickDetector { showPeek = true }
                        .allowsHitTesting(false)
                        .clipShape(Circle())
                }
            }
            .contextMenu {
                if enablePeek {
                    Button("Peek Profile") { showPeek = true }
                    Divider()
                }
                ShinigamiEyesMarkMenuItems(handle: account.handle, displayName: account.name)
            }
            .popover(isPresented: $showPeek, arrowEdge: .bottom) {
                ProfilePeekPopover(account: account)
            }
    }

    private var avatarContent: some View {
        Group {
            if let url = imageURL {
                // Decode at the drawn size so a few hundred rows don't each
                // keep a full-resolution bitmap in memory.
                CachedAsyncImage(url: url, maxPixelSize: size * max(displayScale, 1)) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .scaledToFill()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private var placeholder: some View {
        ZStack {
            Circle()
                .fill(account.avatarColor)
            Text(account.initials)
                .font(.system(size: size * 0.38, weight: .bold))
                .foregroundColor(.white)
                .minimumScaleFactor(0.6)
        }
    }
}

struct PillSegmentedControl: View {
    let items: [String]
    @Binding var selection: Int

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items.indices, id: \.self) { index in
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        selection = index
                    }
                } label: {
                    Text(items[index])
                        .font(Theme.inter(13, weight: .semibold))
                        .foregroundColor(selection == index ? .white : Theme.textSecondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background(
                            Capsule()
                                .fill(selection == index ? Theme.accent : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Capsule().fill(Theme.textPrimary.opacity(0.06)))
        .frame(height: 32)
    }
}

/// Shared by the Home timeline and its navigation placeholder so the switcher
/// looks the same from the first frame.
struct HomeFeedHeader: View {
    @Binding var selection: HomeTimelineTab
    var savedSearches: [SavedSearch] = []
    var onRemoveSavedSearch: ((SavedSearch) -> Void)? = nil

    private struct TabItem: Identifiable {
        let id: String
        let title: String
        let tab: HomeTimelineTab
        let savedSearch: SavedSearch?
    }

    private var tabs: [TabItem] {
        var items: [TabItem] = [
            TabItem(id: "forYou", title: "Discover", tab: .forYou, savedSearch: nil),
            TabItem(id: "following", title: "Following", tab: .following, savedSearch: nil)
        ]
        for search in savedSearches {
            items.append(
                TabItem(
                    id: "saved-\(search.id.uuidString)",
                    title: search.query,
                    tab: .savedSearch(search.id),
                    savedSearch: search
                )
            )
        }
        return items
    }

    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { geo in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(tabs) { item in
                            tabButton(item)
                        }
                    }
                    .padding(.horizontal, 4)
                    .frame(minWidth: geo.size.width, alignment: .center)
                }
            }
            .frame(height: 38)

            TimelineFilterMenu()
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .background(alignment: .bottom) {
            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private func tabButton(_ item: TabItem) -> some View {
        let selected = selection == item.tab
        HStack(spacing: 0) {
            Button {
                selection = item.tab
            } label: {
                Text(item.title)
                    .font(Theme.inter(14, weight: selected ? .semibold : .regular))
                    .foregroundColor(selected ? Theme.textPrimary : Theme.textSecondary)
                    .lineLimit(1)
                    .padding(.leading, 14)
                    .padding(.trailing, item.savedSearch == nil ? 14 : 4)
                    .frame(height: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let search = item.savedSearch, let onRemoveSavedSearch {
                Button {
                    onRemoveSavedSearch(search)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(Theme.textSecondary)
                        .frame(width: 18, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                .help("Remove saved search")
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(selected ? Theme.accent : .clear)
                .frame(height: 2)
        }
    }
}

/// Borderless back control inside the content. The title bar owns the page
/// title, so this row sits just below it.
struct BackButtonRow: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack {
            Button(action: action) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                    Text("Back")
                        .font(Theme.inter(14, weight: .semibold))
                }
                .foregroundColor(Theme.accent.opacity(isHovered ? 0.65 : 1))
                .padding(.horizontal, 12)
                .frame(height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help("Back")

            Spacer()
        }
        .frame(height: 44)
    }
}

struct TimelineHeader: View {
    let title: String
    let subtitle: String?

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.inter(22, weight: .bold))
                    .foregroundColor(Theme.textPrimary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                }
            }

            Spacer(minLength: 0)

            TimelineFilterMenu()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }
}

struct SensitiveMediaCover: View {
    let height: CGFloat
    var width: CGFloat? = nil
    let onReveal: () -> Void

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: 0x26303A), Color(hex: 0x111820)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(spacing: 8) {
                Image(systemName: "eye.slash.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
                Text("Sensitive content")
                    .font(Theme.inter(14, weight: .bold))
                    .foregroundColor(.white)
                Text("This media may contain sensitive content.")
                    .font(Theme.inter(12))
                    .foregroundColor(.white.opacity(0.7))
                Button("Show media", action: onReveal)
                    .buttonStyle(.plain)
                    .font(Theme.inter(12, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 14)
                    .frame(height: 28)
                    .background(Capsule().fill(.white))
                    .padding(.top, 2)
            }
            .multilineTextAlignment(.center)
            .padding(20)
        }
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct MediaCardView: View {
    let media: Media
    var width: CGFloat? = nil
    var height: CGFloat = 200
    var onOpen: (() -> Void)? = nil
    var indexLabel: String? = nil

    @EnvironmentObject private var model: AppModel
    @State private var isHovered = false
    @State private var showingAltText = false

    var body: some View {
        Group {
            if media.isPlayable {
                InlineVideoView(
                    media: media,
                    width: width,
                    height: height,
                    onOpen: onOpen
                )
                .id(media.id)
            } else if let onOpen {
                Button(action: onOpen) {
                    artwork
                }
                .buttonStyle(.plain)
                .help("Open image")
            } else {
                artwork
            }
        }
        .onHover { isHovered = $0 }
        .contextMenu {
            if media.kind == .photo, media.url != nil || media.playbackURL != nil {
                Button("Copy Photo") {
                    MediaDownload.copyPhoto(media)
                }
            }
            if media.url != nil || media.playbackURL != nil {
                Button(MediaDownload.menuTitle(for: media)) {
                    MediaDownload.save(media)
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if let indexLabel {
                Text(indexLabel)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(.black.opacity(0.6)))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if onOpen != nil, !media.isPlayable {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(.black.opacity(0.55)))
                    .padding(8)
                    .opacity(isHovered ? 1 : 0)
                    .animation(.easeOut(duration: 0.12), value: isHovered)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let altText = media.altText, !altText.isEmpty {
                Button {
                    showingAltText = true
                } label: {
                    Text("ALT")
                        .font(Theme.inter(9, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .frame(height: 19)
                        .background(Capsule().fill(.black.opacity(0.62)))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showingAltText, arrowEdge: .bottom) {
                    AltTextView(altText: altText)
                        .frame(width: 280)
                        .frame(maxHeight: 320)
                }
                .padding(8)
                .help("View alt text")
            }
        }
    }

    private var artwork: some View {
        ZStack(alignment: .bottomLeading) {
            if let url = media.url {
                CachedAsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: width == nil ? .fill : .fit)
                    default:
                        gradient
                    }
                }
            } else {
                gradient
            }

            if let caption = media.caption {
                Text(caption)
                    .font(Theme.inter(13, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        LinearGradient(
                            colors: [.black.opacity(0.6), .clear],
                            startPoint: .bottom,
                            endPoint: .top
                        )
                    )
            }
        }
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var gradient: some View {
        ZStack {
            LinearGradient(
                colors: [media.color, media.color.opacity(0.62)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: media.symbolName)
                .font(.system(size: 52, weight: .regular))
                .foregroundColor(.white.opacity(0.92))
        }
    }
}

struct AltTextView: View {
    let altText: String

    var body: some View {
        ScrollView {
            Text(altText)
                .font(Theme.inter(13))
                .foregroundColor(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
        .background(Theme.contentBackground)
    }
}

struct ContainerWidthPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct MediaCarouselView: View {
    let media: [Media]
    let skeet: Skeet
    /// Width of the surrounding skeet content. Passing a stable width avoids a
    /// measure and resize loop.
    var availableWidth: CGFloat = 0

    /// At narrow widths the card uses the compact size. As the timeline widens
    /// the card grows until `maxHeight`.
    var minHeight: CGFloat = 220
    var maxHeight: CGFloat = 760
    var heightRatio: CGFloat = 0.52
    var singleWidthRatio: CGFloat = 0.92
    var multiWidthRatio: CGFloat = 0.86

    @EnvironmentObject private var windows: WindowCoordinator
    @State private var isSensitiveRevealed = false

    private struct CardLayout {
        let media: Media
        let width: CGFloat
        let height: CGFloat
    }

    private var resolvedWidth: CGFloat {
        availableWidth > 0 ? availableWidth : minHeight * (16.0 / 9.0)
    }

    private var targetHeight: CGFloat {
        guard availableWidth > 0 else { return minHeight }
        return min(max(minHeight, availableWidth * heightRatio), maxHeight)
    }

    /// Keep the image's real aspect ratio. Wide images fill the width and tall
    /// ones grow to the target height and stay narrow instead of being cropped.
    private func layout(
        for item: Media,
        maxWidth: CGFloat
    ) -> (width: CGFloat, height: CGFloat) {
        let aspect = max(0.05, item.displayAspectRatio)
        let widthAtTargetHeight = targetHeight * aspect
        if widthAtTargetHeight <= maxWidth {
            return (max(1, widthAtTargetHeight), targetHeight)
        }
        return (max(1, maxWidth), max(1, maxWidth / aspect))
    }

    private var singleLayout: (width: CGFloat, height: CGFloat)? {
        guard let item = media.first else { return nil }
        return layout(for: item, maxWidth: resolvedWidth * singleWidthRatio)
    }

    private var multiLayouts: [CardLayout] {
        let maxWidth = max(200, resolvedWidth * multiWidthRatio)
        let heights = media.map { item in
            layout(for: item, maxWidth: maxWidth).height
        }
        // Use the shortest image height so the carousel sits on one baseline.
        // Each card keeps its own aspect ratio, so widths vary.
        let sharedHeight = heights.min() ?? targetHeight
        return media.map { item in
            let aspect = max(0.05, item.displayAspectRatio)
            return CardLayout(
                media: item,
                width: max(1, sharedHeight * aspect),
                height: sharedHeight
            )
        }
    }

    private var carouselHeight: CGFloat {
        multiLayouts.map(\.height).max() ?? targetHeight
    }

    private var mediaHeight: CGFloat {
        media.count <= 1 ? (singleLayout?.height ?? targetHeight) : carouselHeight
    }

    private var coverWidth: CGFloat? {
        media.count <= 1 ? singleLayout?.width : nil
    }

    private var requiresSensitiveWarning: Bool {
        skeet.isSensitive || media.contains { $0.isSensitive }
    }

    var body: some View {
        Group {
            if requiresSensitiveWarning && !isSensitiveRevealed {
                SensitiveMediaCover(height: mediaHeight, width: coverWidth) {
                    isSensitiveRevealed = true
                }
            } else {
                mediaContent
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: skeet.id) {
            isSensitiveRevealed = false
        }
    }

    @ViewBuilder
    private var mediaContent: some View {
        Group {
            if media.count <= 1 {
                if let item = media.first, let layout = singleLayout {
                    MediaCardView(
                        media: item,
                        width: layout.width,
                        height: layout.height
                    ) {
                        windows.openImage(skeet: skeet, mediaIndex: 0)
                    }
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        ForEach(Array(multiLayouts.enumerated()), id: \.offset) { index, layout in
                            MediaCardView(
                                media: layout.media,
                                width: layout.width,
                                height: layout.height,
                                onOpen: {
                                    windows.openImage(skeet: skeet, mediaIndex: index)
                                },
                                indexLabel: "\(index + 1)"
                            )
                        }
                    }
                }
                .frame(height: carouselHeight)
            }
        }
    }
}

struct QuotedSkeetMediaView: View {
    let media: [Media]
    var isSensitive: Bool = false
    var singleHeight: CGFloat = 150

    @State private var isRevealed = false

    private var items: [Media] {
        Array(media.prefix(4))
    }

    private var needsWarning: Bool {
        isSensitive || media.contains { $0.isSensitive }
    }

    private var rows: [[Media]] {
        stride(from: 0, to: items.count, by: 2).map { start in
            Array(items[start..<min(start + 2, items.count)])
        }
    }

    private let tileSpacing: CGFloat = 2
    private let gridHeight: CGFloat = 96

    private var gridHeightTotal: CGFloat {
        let rowCount = rows.count
        return CGFloat(rowCount) * gridHeight
            + CGFloat(max(0, rowCount - 1)) * tileSpacing
    }

    private func tileWidth(_ item: Media, height: CGFloat) -> CGFloat {
        max(1, height * max(0.05, item.displayAspectRatio))
    }

    var body: some View {
        Group {
            if needsWarning && !isRevealed {
                SensitiveMediaCover(height: singleHeight) {
                    isRevealed = true
                }
            } else if items.count == 1, let item = items.first {
                GeometryReader { geometry in
                    tile(
                        item,
                        width: min(
                            geometry.size.width,
                            tileWidth(item, height: singleHeight)
                        ),
                        height: singleHeight
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: singleHeight)
            } else {
                GeometryReader { geometry in
                    VStack(alignment: .leading, spacing: tileSpacing) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                            HStack(alignment: .top, spacing: tileSpacing) {
                                ForEach(Array(row.enumerated()), id: \.element.id) { colIndex, item in
                                    let index = rowIndex * 2 + colIndex
                                    let cellWidth = max(
                                        1,
                                        (
                                            geometry.size.width
                                                - CGFloat(max(0, row.count - 1)) * tileSpacing
                                        ) / CGFloat(row.count)
                                    )
                                    tile(
                                        item,
                                        width: min(
                                            cellWidth,
                                            tileWidth(item, height: gridHeight)
                                        ),
                                        height: gridHeight,
                                        indexLabel: items.count > 1 ? "\(index + 1)" : nil
                                    )
                                }
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: gridHeightTotal)
            }
        }
        .onChange(of: media) {
            isRevealed = false
        }
    }

    private func tile(_ item: Media, width: CGFloat, height: CGFloat, indexLabel: String? = nil) -> some View {
        ZStack {
            if let url = item.url {
                CachedAsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                    default:
                        placeholder(item)
                    }
                }
            } else {
                placeholder(item)
            }

            if item.isPlayable {
                Image(systemName: "play.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 42, height: 42)
                    .background(Circle().fill(.black.opacity(0.55)))
            }
        }
        .frame(width: max(1, width), height: max(1, height))
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(alignment: .topLeading) {
            if let indexLabel {
                Text(indexLabel)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(.black.opacity(0.6)))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func placeholder(_ item: Media) -> some View {
        ZStack {
            LinearGradient(
                colors: [item.color, item.color.opacity(0.62)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: item.symbolName)
                .font(.system(size: 30, weight: .regular))
                .foregroundColor(.white.opacity(0.92))
        }
    }
}

struct QuotedSkeetView: View {
    let quoted: QuotedSkeet
    var helpText: String = "View quoted Skeet"
    var onOpen: (() -> Void)? = nil
    var mediaHeight: CGFloat = 150

    var body: some View {
        if let onOpen {
            card
                .onTapGesture(perform: onOpen)
                .help(helpText)
        } else {
            card
        }
    }

    private var card: some View {
        HStack(alignment: .top, spacing: 8) {
            AvatarView(account: quoted.authorAccount, size: 30)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Text(quoted.authorName)
                        .font(Theme.inter(14, weight: .bold))
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(1)

                    if quoted.authorIsVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.accent)
                    }

                    Text("@\(quoted.authorHandle)")
                        .font(Theme.inter(14))
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)

                    if let createdAt = quoted.createdAt {
                        Text("· \(shortRelativeTime(from: createdAt))")
                            .font(Theme.inter(14))
                            .foregroundColor(Theme.textSecondary)
                            .fixedSize()
                    }

                    Spacer(minLength: 0)
                }

                SkeetBodyText(
                    text: quoted.displayText,
                    fontSize: 14,
                    color: Theme.textPrimary,
                    lineSpacing: 2,
                    lineLimit: 3,
                    linkFacets: quoted.linkFacets
                )

                if !quoted.media.isEmpty {
                    QuotedSkeetMediaView(
                        media: quoted.media,
                        isSensitive: quoted.isSensitive,
                        singleHeight: mediaHeight
                    )
                }

                if let linkCard = quoted.linkCard {
                    LinkCardView(card: linkCard, compact: true)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.textPrimary.opacity(0.02))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.chromeSeparator, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A clickable preview of a link a skeet embeds: thumbnail, title,
/// description and site. Clicking opens the link. `compact` puts a small
/// thumbnail beside the text, for cards nested inside quotes.
struct LinkCardView: View {
    let card: LinkCard
    var compact = false

    @Environment(\.openURL) private var openURL
    @State private var isHovered = false

    private var cornerRadius: CGFloat { compact ? 10 : 12 }

    var body: some View {
        Button {
            openURL(card.url)
        } label: {
            Group {
                if compact {
                    compactLayout
                } else {
                    fullLayout
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Theme.textPrimary.opacity(isHovered ? 0.05 : 0.02))
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Theme.chromeSeparator, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(card.url.absoluteString)
        .contextMenu {
            Button("Open Link") { openURL(card.url) }
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(card.url.absoluteString, forType: .string)
            }
        }
    }

    private var fullLayout: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let thumbnailURL = card.thumbnailURL {
                Color.clear
                    .aspectRatio(1.91, contentMode: .fit)
                    .overlay { thumbnail(thumbnailURL) }
                    .clipped()

                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(height: 1)
            }
            text
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
        }
    }

    private var compactLayout: some View {
        HStack(alignment: .center, spacing: 10) {
            if let thumbnailURL = card.thumbnailURL {
                thumbnail(thumbnailURL)
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            text
        }
        .padding(8)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 3) {
            if !card.title.isEmpty {
                Text(card.title)
                    .font(Theme.inter(compact ? 13 : 14, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            if !card.description.isEmpty {
                Text(card.description)
                    .font(Theme.inter(compact ? 12 : 13))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(compact ? 1 : 2)
                    .multilineTextAlignment(.leading)
            }
            HStack(spacing: 4) {
                Image(systemName: "globe")
                    .font(.system(size: 10, weight: .medium))
                Text(card.displayHost)
                    .font(Theme.inter(12))
                    .lineLimit(1)
            }
            .foregroundColor(Theme.textSecondary)
            .padding(.top, card.title.isEmpty && card.description.isEmpty ? 0 : 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func thumbnail(_ url: URL) -> some View {
        CachedAsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .scaledToFill()
            default:
                Theme.textPrimary.opacity(0.05)
            }
        }
    }
}

/// Compact parent-skeet card shown above a reply in the profile Replies tab.
struct ReplyContextView: View {
    let quoted: QuotedSkeet
    var onOpen: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Replying to")
                .font(Theme.inter(11, weight: .semibold))
                .foregroundColor(Theme.textSecondary)

            QuotedSkeetView(
                quoted: quoted,
                helpText: "View parent Skeet",
                onOpen: onOpen
            )
        }
    }
}

struct AccountRow: View {
    let account: Account
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController

    private var current: Account {
        var resolved = store.profileAccount(for: account.handle) ?? account
        // Connection lists carry the real follow flags. A stale profile cache
        // must not turn Following into Follow or drop the follows-you badge.
        resolved.isFollowing = account.isFollowing
        if let followedBy = account.isFollowedBy {
            resolved.isFollowedBy = followedBy
        }
        return resolved
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AvatarView(account: current, size: 44)
                .contextMenu {
                    ShinigamiEyesMarkMenuItems(handle: current.handle, displayName: current.name)
                }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(current.name)
                        .font(Theme.inter(15, weight: .bold))
                        .shinigamiEyesNameColor(for: current.handle)
                        .shinigamiEyesMarkContextMenu(for: current)
                        .lineLimit(1)
                    if current.isVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 12))
                            .foregroundColor(Theme.accent)
                    }
                }
                HStack(spacing: 6) {
                    Text("@\(current.handle)")
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                    if current.followsYou && current.id != store.currentAccount.id {
                        FollowsYouBadge(isMutual: current.isFollowing)
                            .fixedSize()
                    }
                }
                if !current.bio.isEmpty {
                    SkeetBodyText(
                        text: current.bio,
                        fontSize: 13,
                        color: Theme.textSecondary,
                        lineLimit: 2
                    )
                    .padding(.top, 2)
                }
            }

            Spacer(minLength: 8)

            Button {
                if current.id == store.currentAccount.id {
                    model.showToast("Profile editing isn't available yet.")
                } else {
                    Task { await live.toggleFollow(current, model: model) }
                }
            } label: {
                Text(current.id == store.currentAccount.id
                     ? "Edit"
                     : (current.isFollowing ? "Following" : "Follow"))
                    .font(Theme.inter(12, weight: .bold))
                    .foregroundColor(current.isFollowing || current.id == store.currentAccount.id
                                     ? Theme.textPrimary
                                     : .white)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(
                        Capsule().fill(
                            current.isFollowing || current.id == store.currentAccount.id
                                ? Theme.textPrimary.opacity(0.08)
                                : Theme.accent
                        )
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

struct FollowsYouBadge: View {
    var isMutual: Bool = false

    var body: some View {
        Text(isMutual ? "oomfies ^-^" : "Follows you")
            .font(Theme.inter(11, weight: .semibold))
            .foregroundColor(isMutual ? Theme.accentForeground : Theme.textSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(isMutual ? Theme.accent : Theme.textPrimary.opacity(0.06)))
    }
}

struct FollowButton: View {
    let account: Account
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController

    private var current: Account {
        store.profileAccount(for: account.handle) ?? account
    }

    var body: some View {
        Button {
            if current.id == store.currentAccount.id {
                model.showToast("Profile editing isn't available yet.")
            } else {
                Task { await live.toggleFollow(current, model: model) }
            }
        } label: {
            Text(current.id == store.currentAccount.id
                 ? "Edit Profile"
                 : (current.isFollowing ? "Following" : "Follow"))
                .font(Theme.inter(13, weight: .bold))
                .foregroundColor(current.isFollowing || current.id == store.currentAccount.id
                                 ? Theme.textPrimary
                                 : .white)
                .padding(.horizontal, 16)
                .frame(height: 32)
                .background(
                    Capsule().fill(
                        current.isFollowing || current.id == store.currentAccount.id
                            ? Theme.textPrimary.opacity(0.08)
                            : Theme.accent
                    )
                )
        }
        .buttonStyle(.plain)
    }
}

/// Lays items left to right and starts a new row only when the next item
/// would run past the available width.
struct WrappingHStack: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalHeight: CGFloat = 0
        var widestRow: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if rowWidth > 0, rowWidth + horizontalSpacing + size.width > maxWidth {
                widestRow = max(widestRow, rowWidth)
                totalHeight += rowHeight + verticalSpacing
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth += (rowWidth > 0 ? horizontalSpacing : 0) + size.width
                rowHeight = max(rowHeight, size.height)
            }
        }

        widestRow = max(widestRow, rowWidth)
        totalHeight += rowHeight
        return CGSize(width: proposal.width ?? widestRow, height: totalHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + horizontalSpacing + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            } else if x > bounds.minX {
                x += horizontalSpacing
            }

            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            x += size.width
            rowHeight = max(rowHeight, size.height)
        }
    }
}

struct SectionHeading: View {
    let title: String

    var body: some View {
        Text(title.uppercased())
            .font(Theme.inter(11, weight: .bold))
            .foregroundColor(Theme.textSecondary)
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Loads the next page when this row appears, with a button fallback.
struct LoadMoreRow: View {
    let isLoading: Bool
    let action: () async -> Void

    @State private var loadTask: Task<Void, Never>?

    var body: some View {
        HStack {
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                Text("Loading more…")
                    .font(Theme.inter(13))
                    .foregroundColor(Theme.textSecondary)
            } else {
                Button(action: startLoad) {
                    Text("Load more")
                        .font(Theme.inter(13, weight: .semibold))
                        .foregroundColor(Theme.accent)
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .background(Capsule().fill(Theme.accent.opacity(0.1)))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .onAppear(perform: startLoad)
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
        }
    }

    private func startLoad() {
        guard !isLoading else { return }
        loadTask?.cancel()
        loadTask = Task {
            // Give quick navigation a moment to cancel this before it reaches
            // the bridge. Normal pagination still starts almost at once.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            await action()
        }
    }
}
