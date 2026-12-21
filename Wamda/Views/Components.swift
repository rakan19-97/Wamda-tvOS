import SwiftUI

/// Built-in profile avatar: one of the 20 embedded cinematic scene
/// images (`ProfileAvatarImages`), fill-cropped in a rounded square
/// with a subtle border and glow. Falls back to a gradient + SF
/// Symbol if the embedded image ever fails to decode.
struct ProfileAvatarView: View {
    let avatar: ProfileAvatar
    var size: CGFloat = 84

    var body: some View {
        Group {
            if let image = ProfileAvatarImages.image(for: avatar.id) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [Color(hex: avatar.gradientStartHex) ?? .gray,
                                 Color(hex: avatar.gradientEndHex) ?? .black],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: avatar.symbol)
                        .font(.system(size: size * 0.44, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22,
                                    style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .stroke(Color.white.opacity(0.28),
                        lineWidth: max(1.5, size * 0.022)))
        .shadow(color: (Color(hex: avatar.gradientEndHex) ?? .black)
                    .opacity(0.45),
                radius: size * 0.12, y: size * 0.04)
        .accessibilityLabel(avatar.nameArabic)
    }
}

/// Poster/backdrop image with a branded placeholder while loading or
/// on failure. Artwork quality setting rewrites CDN size segments
/// (up to original/4K); decoding is downsampled to display size and
/// cached (see Artwork.swift) so 4K artwork stays memory-safe.
struct PosterImage: View {
    @EnvironmentObject private var store: AppStore
    let urlString: String?
    var title: String = ""
    var kind: ArtworkKind = .poster

    @State private var image: UIImage?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                store.palette.surface
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    placeholder
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .task(id: taskKey(width: geo.size.width,
                               height: geo.size.height)) {
                await load(width: geo.size.width,
                           height: geo.size.height)
            }
        }
    }

    private func taskKey(width: CGFloat, height: CGFloat) -> String {
        "\(urlString ?? "")|\(store.settings.posterQuality.rawValue)"
            + "|\(Int(max(width, height) / 200))"
    }

    private func load(width: CGFloat, height: CGFloat) async {
        guard let upgraded = ArtworkURL.upgraded(
            urlString, quality: store.settings.posterQuality,
            kind: kind) else {
            image = nil
            return
        }
        // Decode at ~2x display size (tvOS rendering), capped so a
        // 4K original never lands in memory at full size for a tile.
        let maxPixels = min(max(width, height) * 2, 2560)
        image = await ArtworkImageCache.shared.image(
            urlString: upgraded, maxPixelSize: maxPixels)
    }

    private var placeholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 40))
                .foregroundColor(store.palette.accent)
            if !title.isEmpty {
                Text(title)
                    .font(.caption)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .foregroundColor(store.palette.secondaryText)
                    .padding(.horizontal, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One poster card honoring poster shape/size and badge settings.
struct PosterCard: View {
    @EnvironmentObject private var store: AppStore
    let meta: MetaPreview

    private var width: CGFloat {
        let base = store.settings.posterSize.width
        return store.settings.posterShape == .landscape ? base * 1.5 : base
    }
    private var height: CGFloat { width / store.settings.posterShape.aspectRatio }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .topLeading) {
                PosterImage(
                    urlString: store.settings.posterShape == .landscape
                        ? (meta.background ?? meta.poster)
                        : meta.poster,
                    title: meta.name
                )
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 20,
                                            style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20,
                                     style: .continuous)
                        .stroke(Color.white.opacity(0.10),
                                lineWidth: 1))
                .shadow(color: .black.opacity(0.45),
                        radius: 16, y: 8)

                badges
                    .padding(10)
            }
            Text(meta.name)
                .font(.system(size: 25 * store.settings.textSize.scale,
                              weight: .semibold,
                              design: store.settings.fontChoice.design))
                .lineLimit(1)
                .foregroundColor(store.palette.primaryText)
                .frame(width: width, alignment: .leading)
        }
        // Long-press / menu on any poster: قائمتي add/remove.
        .contextMenu {
            Button {
                store.toggleMyList(MediaCollection.Item(
                    metaID: meta.id, type: meta.type, name: meta.name,
                    poster: meta.poster, year: meta.year?.value,
                    rating: meta.imdbRating?.value))
            } label: {
                Label(
                    store.isInMyList(metaID: meta.id)
                        ? store.tr("إزالة من قائمتي",
                                   "Remove from My List")
                        : store.tr("أضف لقائمتي", "Add to My List"),
                    systemImage: store.isInMyList(metaID: meta.id)
                        ? "bookmark.slash" : "bookmark")
            }
        }
    }

    @ViewBuilder
    private var badges: some View {
        HStack(spacing: 8) {
            if store.settings.showYearBadge, let year = meta.displayYear {
                badge(year)
            }
            if store.settings.showDurationBadge, let runtime = meta.runtime {
                badge(runtime)
            }
            // Quality badge: catalog previews rarely carry quality; the
            // setting is honored on the detail page's stream list instead.
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 18, weight: .semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.65))
            .cornerRadius(8)
    }
}

/// A horizontal scrolling row of posters (one home/catalog row).
struct PosterRow: View {
    @EnvironmentObject private var store: AppStore
    let title: String
    let items: [MetaPreview]
    /// Optional focus callback (Home poster-focus preview).
    var onFocusItem: ((MetaPreview?) -> Void)? = nil
    @FocusState private var focusedID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(store.palette.accent)
                    .frame(width: 7, height: 38)
                Text(title)
                    .font(.system(size: 36 * store.settings.textSize.scale,
                                  weight: .bold,
                                  design: store.settings.fontChoice.design))
                    .foregroundColor(store.palette.primaryText)
                if !items.isEmpty {
                    Text("\(items.count)")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundColor(store.palette.secondaryText)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                        .background(store.palette.surface)
                        .cornerRadius(12)
                }
            }
            .padding(.horizontal, 60)

            if items.isEmpty {
                Text(store.tr("لا يوجد محتوى بعد", "Nothing here yet"))
                    .foregroundColor(store.palette.secondaryText)
                    .padding(.horizontal, 60)
                    .padding(.bottom, 8)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 32) {
                        ForEach(items) { meta in
                            NavigationLink(value: meta) {
                                PosterCard(meta: meta)
                            }
                            .buttonStyle(.card)
                            .focused($focusedID, equals: meta.id)
                        }
                    }
                    .padding(.horizontal, 60)
                    .padding(.vertical, 20)
                }
                .focusSection()
            }
        }
        .onChange(of: focusedID) { _, newValue in
            onFocusItem?(items.first { $0.id == newValue })
        }
    }
}

/// Full-screen empty state with a call to action (used before any add-on
/// is installed — the app ships empty by design).
struct EmptyStateView: View {
    @EnvironmentObject private var store: AppStore
    var symbol: String = "sparkles"
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: symbol)
                .font(.system(size: 72))
                .foregroundColor(store.palette.accent)
            Text(title)
                .font(.title.bold())
                .foregroundColor(store.palette.primaryText)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundColor(store.palette.secondaryText)
                .frame(maxWidth: 900)
        }
        .padding(64)
        .background(
            RoundedRectangle(cornerRadius: 32, style: .continuous)
                .fill(.ultraThinMaterial.opacity(0.55))
                .overlay(
                    RoundedRectangle(cornerRadius: 32,
                                     style: .continuous)
                        .stroke(Color.white.opacity(0.08),
                                lineWidth: 1)))
        .padding(.horizontal, 140)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
    }
}
