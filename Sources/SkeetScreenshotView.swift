import AppKit
import SwiftUI

struct ScreenshotMedia: Identifiable {
    let media: Media
    let image: NSImage?

    var id: String { media.id }
}

struct SkeetScreenshotView: View {
    static let width: CGFloat = 600
    static let padding: CGFloat = 28
    static var contentWidth: CGFloat { width - padding * 2 }

    let skeet: Skeet
    let avatar: NSImage?
    let media: [ScreenshotMedia]
    let quotedMedia: [ScreenshotMedia]
    let quotedAvatar: NSImage?
    let logo: NSImage?
    let isDark: Bool

    private var palette: SkeetScreenshotPalette {
        SkeetScreenshotPalette(isDark: isDark)
    }

    private var visibleMedia: [ScreenshotMedia] {
        Array(media.prefix(4))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header

            if !skeet.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(skeet.displayText)
                    .font(Theme.inter(22))
                    .foregroundColor(palette.primary)
                    .lineSpacing(6)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !visibleMedia.isEmpty {
                mediaGrid
            }

            if let poll = skeet.poll {
                ScreenshotPollView(poll: poll, palette: palette)
            }

            if let quoted = skeet.quotedSkeet {
                quotedView(quoted)
            }

            if let note = skeet.communityNote {
                communityNoteView(note)
            }

            footer
        }
        .padding(Self.padding)
        .frame(width: Self.width, alignment: .leading)
        .background(palette.background)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            avatarView

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(skeet.author.name)
                        .font(Theme.inter(20, weight: .bold))
                        .foregroundColor(palette.primary)
                        .shinigamiEyesNameColor(for: skeet.author.handle, fallback: palette.primary)
                        .lineLimit(1)

                    if skeet.author.isVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(Theme.accent)
                    }
                }

                Text("@\(skeet.author.handle)")
                    .font(Theme.inter(15))
                    .foregroundColor(palette.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            brand
        }
    }

    private var avatarView: some View {
        ZStack {
            Circle()
                .fill(skeet.author.avatarColor)

            Text(skeet.author.initials)
                .font(Theme.inter(20, weight: .bold))
                .foregroundColor(.white)

            if let avatar {
                Image(nsImage: avatar)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 56, height: 56)
                    .clipShape(Circle())
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(Circle())
    }

    private var brand: some View {
        VStack(spacing: 4) {
            if let logo {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Theme.accent)
                    .frame(width: 34, height: 34)
                    .overlay {
                        Text("T")
                            .font(Theme.inter(18, weight: .bold))
                            .foregroundColor(Theme.accentForeground)
                    }
            }

            Text("Sunset")
                .font(Theme.inter(10, weight: .bold))
                .foregroundColor(palette.secondary)
        }
        .frame(width: 80)
    }

    @ViewBuilder
    private var mediaGrid: some View {
        let items = visibleMedia
        let spacing: CGFloat = 4
        let width = Self.contentWidth

        switch items.count {
        case 1:
            let item = items[0]
            let ratio = mediaAspectRatio(item.media)
            let height = min(width / ratio, 520)

            ScreenshotMediaTile(item: item, palette: palette, fit: true)
                .frame(width: width, height: height)

        case 2:
            let tileWidth = (width - spacing) / 2

            HStack(spacing: spacing) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    ScreenshotMediaTile(item: item, palette: palette, fit: false, indexLabel: "\(index + 1)")
                        .frame(width: tileWidth, height: tileWidth)
                }
            }

        case 3:
            let leftWidth = width * 0.66
            let rightWidth = width - leftWidth - spacing
            let rightHeight = (leftWidth - spacing) / 2

            HStack(spacing: spacing) {
                ScreenshotMediaTile(item: items[0], palette: palette, fit: false, indexLabel: "1")
                    .frame(width: leftWidth, height: leftWidth)

                VStack(spacing: spacing) {
                    ScreenshotMediaTile(item: items[1], palette: palette, fit: false, indexLabel: "2")
                        .frame(width: rightWidth, height: rightHeight)
                    ScreenshotMediaTile(item: items[2], palette: palette, fit: false, indexLabel: "3")
                        .frame(width: rightWidth, height: rightHeight)
                }
            }

        default:
            let tileWidth = (width - spacing) / 2
            let tileHeight = tileWidth * 0.75

            VStack(spacing: spacing) {
                HStack(spacing: spacing) {
                    ScreenshotMediaTile(item: items[0], palette: palette, fit: false, indexLabel: "1")
                        .frame(width: tileWidth, height: tileHeight)
                    ScreenshotMediaTile(item: items[1], palette: palette, fit: false, indexLabel: "2")
                        .frame(width: tileWidth, height: tileHeight)
                }

                HStack(spacing: spacing) {
                    ScreenshotMediaTile(item: items[2], palette: palette, fit: false, indexLabel: "3")
                        .frame(width: tileWidth, height: tileHeight)
                    ScreenshotMediaTile(item: items[3], palette: palette, fit: false, indexLabel: "4")
                        .frame(width: tileWidth, height: tileHeight)
                }
            }
        }
    }

    private func quotedView(_ quoted: QuotedSkeet) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                quotedAvatarView(for: quoted)

                HStack(spacing: 4) {
                    Text(quoted.authorName)
                        .font(Theme.inter(15, weight: .bold))
                        .foregroundColor(palette.primary)
                        .lineLimit(1)

                    if quoted.authorIsVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(Theme.accent)
                    }

                    Text("@\(quoted.authorHandle)")
                        .font(Theme.inter(15))
                        .foregroundColor(palette.secondary)
                        .lineLimit(1)
                }
            }

            Text(quoted.displayText)
                .font(Theme.inter(15))
                .foregroundColor(palette.primary)
                .lineLimit(5)
                .fixedSize(horizontal: false, vertical: true)

            if !quotedMedia.isEmpty {
                quotedMediaGrid
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.mutedFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private func quotedAvatarView(for quoted: QuotedSkeet) -> some View {
        let account = quoted.authorAccount
        return ZStack {
            Circle()
                .fill(account.avatarColor)

            Text(account.initials)
                .font(Theme.inter(13, weight: .bold))
                .foregroundColor(.white)

            if let quotedAvatar {
                Image(nsImage: quotedAvatar)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 32, height: 32)
                    .clipShape(Circle())
            }
        }
        .frame(width: 32, height: 32)
        .clipShape(Circle())
    }

    private var quotedMediaGrid: some View {
        let items = Array(quotedMedia.prefix(4))
        let spacing: CGFloat = 4
        let available = Self.contentWidth - 24

        return Group {
            if items.count == 1, let item = items.first {
                let ratio = mediaAspectRatio(item.media)
                let height = min(120, max(88, available / max(ratio, 1.4)))
                ScreenshotMediaTile(item: item, palette: palette, fit: true)
                    .frame(width: available, height: height)
                    .clipped()
            } else {
                let tileWidth = (available - spacing) / 2
                let tileHeight = min(96, tileWidth * 0.48)
                let rows = stride(from: 0, to: items.count, by: 2).map { start in
                    Array(items[start..<min(start + 2, items.count)])
                }

                VStack(spacing: spacing) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                        HStack(spacing: spacing) {
                            ForEach(Array(row.enumerated()), id: \.element.id) { colIndex, item in
                                let index = rowIndex * 2 + colIndex
                                ScreenshotMediaTile(
                                    item: item,
                                    palette: palette,
                                    fit: true,
                                    indexLabel: items.count > 1 ? "\(index + 1)" : nil
                                )
                                .frame(width: tileWidth, height: tileHeight)
                                .clipped()
                            }
                            if row.count < 2 {
                                Color.clear
                                    .frame(width: tileWidth, height: tileHeight)
                            }
                        }
                    }
                }
            }
        }
    }

    private func communityNoteView(_ note: CommunityNote) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Readers added context")
                .font(Theme.inter(14, weight: .bold))
                .foregroundColor(palette.primary)

            Text(note.text)
                .font(Theme.inter(14))
                .foregroundColor(palette.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.mutedFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle()
                .fill(palette.border)
                .frame(height: 1)

            HStack(spacing: 6) {
                Text(fullRelativeDate(from: skeet.date))
                Text("·")
                Text("\(formatCount(skeet.reskeetCount)) Reskeets")
                Text("·")
                Text("\(formatCount(skeet.likeCount)) Likes")
            }
            .font(Theme.inter(13))
            .foregroundColor(palette.secondary)
        }
    }

    private func mediaAspectRatio(_ media: Media) -> CGFloat {
        guard let width = media.width,
              let height = media.height,
              width > 0,
              height > 0 else {
            return 16.0 / 9.0
        }

        let ratio = CGFloat(width) / CGFloat(height)
        return min(max(ratio, 0.6), 1.91)
    }
}

private struct ScreenshotMediaTile: View {
    let item: ScreenshotMedia
    let palette: SkeetScreenshotPalette
    let fit: Bool
    var indexLabel: String? = nil

    private var media: Media { item.media }

    var body: some View {
        ZStack {
            if let image = item.image {
                if fit {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                } else {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                }
            } else {
                placeholder
            }

            if media.isPlayable {
                Image(systemName: "play.fill")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 54, height: 54)
                    .background(Circle().fill(.black.opacity(0.5)))
            }

            if let indexLabel {
                VStack {
                    HStack {
                        Text(indexLabel)
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.black.opacity(0.6)))
                        Spacer()
                    }
                    Spacer()
                }
                .padding(8)
            }

            VStack {
                Spacer()
                HStack(spacing: 6) {
                    if media.kind == .gif {
                        badge("GIF")
                    }
                    if let duration = media.durationLabel {
                        badge(duration)
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.mutedFill)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(
                colors: [media.color, media.color.opacity(0.62)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Image(systemName: media.symbolName)
                .font(.system(size: 44, weight: .regular))
                .foregroundColor(.white.opacity(0.9))
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(Theme.inter(11, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(Capsule().fill(.black.opacity(0.6)))
    }
}

private struct ScreenshotPollView: View {
    let poll: SkeetPollInfo
    let palette: SkeetScreenshotPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(poll.choices) { choice in
                let percentage = poll.percentage(for: choice)

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(palette.primary.opacity(0.06))

                    GeometryReader { geometry in
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Theme.accent.opacity(0.18))
                            .frame(width: max(0, geometry.size.width * percentage))
                    }

                    HStack(spacing: 8) {
                        Text(choice.label)
                            .font(Theme.inter(15, weight: .semibold))
                            .foregroundColor(palette.primary)
                            .lineLimit(1)

                        Spacer(minLength: 8)

                        Text("\(Int((percentage * 100).rounded()))%")
                            .font(Theme.inter(14, weight: .semibold))
                            .foregroundColor(palette.secondary)
                    }
                    .padding(.horizontal, 12)
                }
                .frame(height: 38)
            }

            HStack(spacing: 6) {
                Text("\(formatCount(poll.totalVotes)) votes")
                Text("·")
                Text(poll.hasEnded ? "Final results" : pollEndsText)
            }
            .font(Theme.inter(13))
            .foregroundColor(palette.secondary)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.mutedFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private var pollEndsText: String {
        guard let endDate = poll.endDate else { return "Open" }
        return "Ends \(fullRelativeDate(from: endDate))"
    }
}

struct SkeetScreenshotPalette {
    let isDark: Bool
    let background: Color
    let primary: Color
    let secondary: Color
    let border: Color
    let mutedFill: Color

    init(isDark: Bool) {
        self.isDark = isDark

        if isDark {
            background = Color(hex: 0x000000)
            primary = Color(hex: 0xFFFFFF)
            secondary = Color(hex: 0x8B98A5)
            border = Color(hex: 0x2F3336)
            mutedFill = Color(hex: 0x16181C)
        } else {
            background = Color(hex: 0xFFFFFF)
            primary = Color(hex: 0x0F1419)
            secondary = Color(hex: 0x536471)
            border = Color(hex: 0xEFF3F4)
            mutedFill = Color(hex: 0xF7F9F9)
        }
    }
}
