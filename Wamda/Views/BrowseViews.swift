import SwiftUI

// MARK: - Discover

/// Every catalog from every enabled add-on, as rows.
struct DiscoverView: View {
    @EnvironmentObject private var store: AppStore
    @State private var sections: [(title: String, items: [MetaPreview])] = []
    @State private var isLoading = false
    // Filters (client-side + genre extra where add-ons support it)
    @State private var typeFilter = "all"          // all/movie/series
    @State private var genreFilter = ""
    @State private var minRating = 0.0
    @State private var yearRange = "all"
    @State private var sortMode = "default"        // default/rating/year/title

    private var availableGenres: [String] {
        var set = Set<String>()
        for section in sections {
            for item in section.items {
                for genre in item.genres ?? [] { set.insert(genre) }
            }
        }
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? [] {
                for extra in catalog.extra ?? []
                where extra.name == "genre" {
                    for option in extra.options ?? [] {
                        set.insert(option)
                    }
                }
            }
        }
        return set.sorted()
    }

    private func filtered(_ items: [MetaPreview]) -> [MetaPreview] {
        var result = items.filter { item in
            if typeFilter != "all", item.type != typeFilter {
                return false
            }
            if !genreFilter.isEmpty,
               !(item.genres ?? []).contains(where: {
                   $0.caseInsensitiveCompare(genreFilter)
                       == .orderedSame
               }) {
                return false
            }
            if minRating > 0,
               (item.imdbRating?.value ?? 0) < minRating {
                return false
            }
            if yearRange != "all", let year = item.yearValue {
                switch yearRange {
                case "2020s" where year < 2020: return false
                case "2010s" where !(2010...2019).contains(year):
                    return false
                case "2000s" where !(2000...2009).contains(year):
                    return false
                case "classic" where year >= 2000: return false
                default: break
                }
            }
            return true
        }
        switch sortMode {
        case "rating":
            result.sort {
                ($0.imdbRating?.value ?? 0) > ($1.imdbRating?.value ?? 0)
            }
        case "year":
            result.sort { ($0.yearValue ?? 0) > ($1.yearValue ?? 0) }
        case "title":
            result.sort {
                $0.name.localizedCaseInsensitiveCompare($1.name)
                    == .orderedAscending
            }
        default: break
        }
        return result
    }

    private var visibleSections:
        [(title: String, items: [MetaPreview])] {
        sections.map { (title: $0.title, items: filtered($0.items)) }
            .filter { !$0.items.isEmpty }
    }

    var body: some View {
        Group {
            if store.enabledAddons.isEmpty {
                EmptyStateView(
                    symbol: "safari",
                    title: store.tr("لا توجد إضافات بعد", "No add-ons yet"),
                    message: store.tr(
                        "استورد إضافاتك من الإعدادات عشان تظهر كتالوجاتها هنا للاكتشاف.",
                        "Import your add-ons in Settings and their catalogs will show up here."))
            } else if isLoading && sections.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 36) {
                        filterBar
                        if visibleSections.isEmpty {
                            Text(store.tr(
                                "ما في نتائج تطابق الفلاتر. بعض الكتالوجات ما ترسل سنة/تقييم/نوع، فتختفي مع الفلترة.",
                                "Nothing matches the filters. Some catalogs omit year/rating/genre, so items drop out when filtering."))
                                .font(.system(size: 26))
                                .foregroundColor(
                                    store.palette.secondaryText)
                                .padding(.horizontal, 60)
                        }
                        ForEach(visibleSections.indices, id: \.self) {
                            index in
                            PosterRow(
                                title: visibleSections[index].title,
                                items: visibleSections[index].items)
                        }
                    }
                    .padding(.vertical, 40)
                }
                .focusSection()
            }
        }
        .task(id: store.addons.map(\.manifestURL)
            .joined(separator: ",")) {
            await load()
        }
        .onChange(of: genreFilter) { _, _ in
            // Reload with genre extra where add-ons declare it.
            Task { await load(force: true) }
        }
    }

    private var filterBar: some View {
        HStack(spacing: 22) {
            Picker(store.tr("النوع", "Type"), selection: $typeFilter) {
                Text(store.tr("الكل", "All")).tag("all")
                Text(store.tr("أفلام", "Movies")).tag("movie")
                Text(store.tr("مسلسلات", "Series")).tag("series")
            }
            .frame(width: 420)
            Picker(store.tr("التصنيف", "Genre"),
                   selection: $genreFilter) {
                Text(store.tr("الكل", "All")).tag("")
                ForEach(availableGenres, id: \.self) { genre in
                    Text(genre).tag(genre)
                }
            }
            .frame(width: 460)
            Picker(store.tr("أقل تقييم", "Min Rating"),
                   selection: $minRating) {
                Text(store.tr("أي تقييم", "Any")).tag(0.0)
                Text("6+").tag(6.0)
                Text("7+").tag(7.0)
                Text("8+").tag(8.0)
            }
            .frame(width: 440)
            Picker(store.tr("السنة", "Year"), selection: $yearRange) {
                Text(store.tr("كل السنوات", "All Years")).tag("all")
                Text("2020+").tag("2020s")
                Text("2010–2019").tag("2010s")
                Text("2000–2009").tag("2000s")
                Text(store.tr("قبل 2000", "Before 2000")).tag("classic")
            }
            .frame(width: 440)
            Picker(store.tr("الترتيب", "Sort"), selection: $sortMode) {
                Text(store.tr("الافتراضي", "Default")).tag("default")
                Text(store.tr("التقييم", "Rating")).tag("rating")
                Text(store.tr("السنة", "Year")).tag("year")
                Text(store.tr("الاسم", "Title")).tag("title")
            }
            .frame(width: 420)
            Spacer()
        }
        .font(.system(size: 25))
        .padding(.horizontal, 60)
    }

    private func load(force: Bool = false) async {
        guard force || !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let client = AddonClient()
        var loaded: [(title: String, items: [MetaPreview])] = []
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? [] {
                let requiresExtra = catalog.extra?.contains {
                    $0.isRequired == true
                } ?? false
                if requiresExtra { continue }
                var extra: [String: String] = [:]
                if !genreFilter.isEmpty,
                   catalog.extra?.contains(where: {
                       $0.name == "genre"
                   }) == true {
                    extra["genre"] = genreFilter
                }
                if let items = try? await client.catalog(
                    addon: addon, type: catalog.type,
                    catalogID: catalog.id, extra: extra),
                   !items.isEmpty {
                    let title = catalog.name ?? addon.manifest.name
                    loaded.append((title: title, items: items))
                }
            }
        }
        sections = loaded.map {
            (title: $0.title, items: store.kidsFiltered($0.items))
        }.filter { !$0.items.isEmpty }
    }
}

// MARK: - Library

struct LibraryView: View {
    @EnvironmentObject private var store: AppStore

    private var items: [MetaPreview] {
        store.kidsFiltered(store.myListItems.map {
            MetaPreview(id: $0.metaID, type: $0.type, name: $0.name, poster: $0.poster)
        })
    }

    var body: some View {
        Group {
            if items.isEmpty && store.activeProfile.collections.isEmpty {
                EmptyStateView(
                    symbol: "books.vertical",
                    title: store.tr("مكتبتك فارغة", "Your library is empty"),
                    message: store.tr(
                        "أضف أفلامًا ومسلسلات لقائمتك من صفحة التفاصيل، وبتظهر هنا مع مجموعاتك الخاصة.",
                        "Add movies and shows from their detail pages; they'll appear here with your collections."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 44) {
                        PosterRow(title: store.tr("قائمتي", "My List"), items: items)
                        ForEach(store.activeProfile.collections) { collection in
                            PosterRow(
                                title: collection.name,
                                items: collection.items.map {
                                    MetaPreview(id: $0.metaID, type: $0.type,
                                                name: $0.name, poster: $0.poster)
                                })
                        }
                    }
                    .padding(.vertical, 40)
                }
                .focusSection()
            }
        }
    }
}

// MARK: - Search

/// Searches across add-on catalogs that declare the `search` extra.
struct SearchView: View {
    @EnvironmentObject private var store: AppStore
    @State private var query = ""
    @State private var results: [MetaPreview] = []
    @State private var isSearching = false
    @State private var searchedOnce = false
    @FocusState private var searchFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            HStack(spacing: 24) {
                TextField(store.tr("ابحث عن فيلم أو مسلسل…", "Search movies & shows…"),
                          text: $query)
                    .font(.system(size: 32))
                    .focused($searchFieldFocused)
                    .onSubmit { Task { await search() } }
                // Voice search: focuses the field so tvOS dictation
                // (Siri Remote mic) appears; Arabic + English both
                // work through the same catalog search.
                Button {
                    searchFieldFocused = true
                } label: {
                    Label(store.tr("بحث صوتي", "Voice Search"),
                          systemImage: "mic.fill")
                }
                Button(store.tr("بحث", "Search")) {
                    Task { await search() }
                }
                .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || isSearching)
            }
            .padding(.horizontal, 60)
            .padding(.top, 48)
            Text(store.tr(
                "للبحث الصوتي: اضغط «بحث صوتي» ثم زر الميكروفون في ريموت Siri وتكلّم بالعربي أو الإنجليزي — الإملاء من نظام tvOS نفسه.",
                "For voice search: tap Voice Search, then hold the Siri Remote mic and speak Arabic or English — dictation is provided by tvOS itself."))
                .font(.system(size: 23))
                .foregroundColor(store.palette.secondaryText)
                .padding(.horizontal, 60)

            if store.enabledAddons.isEmpty {
                EmptyStateView(
                    symbol: "magnifyingglass",
                    title: store.tr("لا توجد إضافات للبحث فيها", "No add-ons to search"),
                    message: store.tr(
                        "البحث يشتغل عبر كتالوجات إضافاتك. استورد إضافة أولًا من الإعدادات.",
                        "Search runs across your add-ons' catalogs. Import an add-on in Settings first."))
            } else if isSearching {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if searchedOnce && results.isEmpty {
                EmptyStateView(
                    symbol: "magnifyingglass",
                    title: store.tr("ما لقينا شيئًا", "No results"),
                    message: store.tr(
                        "جرّب كلمة ثانية، أو تأكد أن إضافاتك تدعم البحث.",
                        "Try another term, or check that your add-ons support search."))
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(
                            minimum: store.settings.posterSize.width), spacing: 40)],
                        spacing: 48
                    ) {
                        ForEach(results) { meta in
                            NavigationLink(value: meta) {
                                PosterCard(meta: meta)
                            }
                            .buttonStyle(.card)
                        }
                    }
                    .padding(.horizontal, 60)
                    .padding(.vertical, 24)
                }
                .focusSection()
            }
        }
    }

    private func search() async {
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { return }
        isSearching = true
        defer { isSearching = false }
        searchedOnce = true

        let client = AddonClient()
        var found: [MetaPreview] = []
        var seen = Set<String>()
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? [] where catalog.supportsSearch {
                if let items = try? await client.catalog(
                    addon: addon, type: catalog.type, catalogID: catalog.id,
                    extra: ["search": term]) {
                    for item in items where !seen.contains(item.id) {
                        seen.insert(item.id)
                        found.append(item)
                    }
                }
            }
        }
        results = store.kidsFiltered(found)
    }
}

// MARK: - قائمتي (My List: local list unified with Trakt watchlist)

enum MyListSort: String, CaseIterable, Identifiable {
    case recentlyAdded, title, year, rating
    var id: String { rawValue }
    @MainActor
    func label(_ store: AppStore) -> String {
        switch self {
        case .recentlyAdded:
            return store.tr("الأحدث إضافة", "Recently Added")
        case .title: return store.tr("الاسم", "Title")
        case .year: return store.tr("السنة", "Year")
        case .rating: return store.tr("التقييم", "Rating")
        }
    }
}

struct MyListView: View {
    @EnvironmentObject private var store: AppStore
    @State private var sort: MyListSort = .recentlyAdded

    private var items: [MetaPreview] {
        var list = store.myListItems
        switch sort {
        case .recentlyAdded:
            list.sort { ($0.addedAt ?? 0) > ($1.addedAt ?? 0) }
        case .title:
            list.sort {
                $0.name.localizedCaseInsensitiveCompare($1.name)
                    == .orderedAscending
            }
        case .year:
            list.sort { ($0.year ?? 0) > ($1.year ?? 0) }
        case .rating:
            list.sort { ($0.rating ?? 0) > ($1.rating ?? 0) }
        }
        return store.kidsFiltered(list.map {
            MetaPreview(id: $0.metaID, type: $0.type, name: $0.name,
                        poster: $0.poster)
        })
    }

    var body: some View {
        Group {
            if items.isEmpty {
                EmptyStateView(
                    symbol: "bookmark",
                    title: store.tr("قائمتك فارغة", "Your list is empty"),
                    message: store.tr(
                        "أضف أعمالك من صفحة التفاصيل بزر «أضف لقائمتي»، أو اضغط مطولًا على أي بوستر. قائمتك مرتبطة تلقائيًا بقائمة Trakt (watchlist) إذا ربطت حسابك، فتظهر في Infuse بعد.",
                        "Add titles from their detail page with Add to My List, or long-press any poster. Your list syncs automatically with your Trakt watchlist when connected, so it shows in Infuse too."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 32) {
                        HStack(spacing: 24) {
                            Text(store.tr("قائمتي", "My List"))
                                .font(.system(
                                    size: 48, weight: .bold,
                                    design: store.settings.fontChoice
                                        .design))
                                .foregroundColor(
                                    store.palette.primaryText)
                            Spacer()
                            Picker(store.tr("الترتيب", "Sort"),
                                   selection: $sort) {
                                ForEach(MyListSort.allCases) { option in
                                    Text(option.label(store))
                                        .tag(option)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 760)
                        }
                        LazyVGrid(
                            columns: [GridItem(.adaptive(
                                minimum: store.settings.posterSize
                                    .width), spacing: 40)],
                            spacing: 48) {
                            ForEach(items) { meta in
                                NavigationLink(value: meta) {
                                    PosterCard(meta: meta)
                                }
                                .buttonStyle(.card)
                            }
                        }
                    }
                    .padding(.horizontal, 60)
                    .padding(.vertical, 48)
                }
                .focusSection()
            }
        }
    }
}


// MARK: - Person works (أعمال الشخص)

struct PersonWorksView: View {
    @EnvironmentObject private var store: AppStore
    let person: PersonRef
    @State private var works: [MetaPreview] = []
    @State private var loaded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                HStack(spacing: 36) {
                    PosterImage(urlString: person.photoURL,
                                title: person.name)
                        .frame(width: 240, height: 320)
                        .cornerRadius(20)
                    VStack(alignment: .leading, spacing: 12) {
                        Text(person.name)
                            .font(.system(size: 52, weight: .bold))
                            .foregroundColor(store.palette.primaryText)
                        Text(store.tr("أعماله", "Works"))
                            .font(.system(size: 30))
                            .foregroundColor(store.palette.secondaryText)
                    }
                    Spacer()
                }
                if !loaded {
                    ProgressView()
                } else if works.isEmpty {
                    Text(store.tr(
                        "ما لقينا أعمالًا لهذا الشخص من إضافاتك. الفيلموغرافيا الكاملة تظهر إذا حفظت توكن TMDB في قسم المزامنة؛ بدونها نبحث بالاسم في كتالوجات إضافاتك فقط.",
                        "No works found from your add-ons. A full filmography needs a TMDB token in Sync; otherwise we search your add-on catalogs by name only."))
                        .font(.system(size: 26))
                        .foregroundColor(store.palette.secondaryText)
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(
                            minimum: store.settings.posterSize.width),
                            spacing: 40)],
                        spacing: 48) {
                        ForEach(works) { meta in
                            NavigationLink(value: meta) {
                                PosterCard(meta: meta)
                            }
                            .buttonStyle(.card)
                        }
                    }
                }
            }
            .padding(60)
        }
        .focusSection()
        .background(store.palette.background.ignoresSafeArea())
        .task {
            works = await DiscoveryService.personWorks(
                person, store: store)
            loaded = true
        }
    }
}

// MARK: - Server comparison table (مقارنة السيرفرات)

struct ServerComparisonView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let streams: [RankedStream]
    let arabicSubtitles: Bool?
    var onPick: (RankedStream) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    Text(store.tr("مقارنة السيرفرات",
                                  "Server Comparison"))
                        .font(.system(size: 42, weight: .bold))
                        .foregroundColor(store.palette.primaryText)
                    Spacer()
                    Button(store.tr("إغلاق", "Close")) { dismiss() }
                        .font(.system(size: 27))
                }
                Text(store.tr(
                    "البيانات مستخرجة من أسماء الروابط كما ترسلها إضافاتك؛ الفراغ يعني أن الإضافة ما ذكرته. الترجمة العربية على مستوى العنوان، مو كل رابط لحاله.",
                    "Data is parsed from stream names as your add-ons send them; blank means the add-on didn't state it. Arabic subtitles are title-level, not per-stream."))
                    .font(.system(size: 23))
                    .foregroundColor(store.palette.secondaryText)

                // Header row
                comparisonRow(
                    cells: [store.tr("السيرفر", "Server"),
                            store.tr("الجودة", "Quality"),
                            store.tr("الحجم", "Size"),
                            store.tr("الصوت", "Audio"),
                            "HDR",
                            store.tr("الترجمة", "Subtitles")],
                    isHeader: true)
                ForEach(streams) { ranked in
                    Button {
                        onPick(ranked)
                    } label: {
                        comparisonRow(cells: [
                            ranked.addonName,
                            [ranked.info.qualityLabel,
                             ranked.info.isRemux ? "Remux" : ""]
                                .filter { !$0.isEmpty }
                                .joined(separator: " "),
                            ranked.info.sizeGB.map {
                                String(format: "%.1f GB", $0)
                            } ?? "—",
                            ranked.info.audioLabel.isEmpty
                                ? "—" : ranked.info.audioLabel,
                            ranked.info.hdr.label.isEmpty
                                ? "—" : ranked.info.hdr.label,
                            subtitleCell(ranked)
                        ], isHeader: false)
                    }
                    .buttonStyle(.plain)
                    .disabled(!ranked.stream.isPlayable)
                }
            }
            .padding(56)
        }
        .focusSection()
        .background(store.palette.background.ignoresSafeArea())
    }

    private func subtitleCell(_ ranked: RankedStream) -> String {
        if ranked.info.languageHints.contains("ar") {
            return store.tr("عربي مذكور", "Arabic stated")
        }
        if arabicSubtitles == true {
            return store.tr("عربية متوفرة للعنوان",
                            "Arabic available for title")
        }
        return store.tr("غير مؤكدة", "Unconfirmed")
    }

    private func comparisonRow(cells: [String],
                               isHeader: Bool) -> some View {
        HStack(spacing: 16) {
            ForEach(cells.indices, id: \.self) { index in
                Text(cells[index].isEmpty ? "—" : cells[index])
                    .font(.system(size: isHeader ? 24 : 26,
                                  weight: isHeader ? .bold : .medium))
                    .foregroundColor(isHeader
                                     ? store.palette.accent
                                     : store.palette.primaryText)
                    .lineLimit(2)
                    .frame(width: index == 0 ? 380 : 250,
                           alignment: .leading)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(isHeader ? Color.clear : store.palette.surface)
        .cornerRadius(14)
    }
}

// MARK: - وش أشوف الليلة؟

struct TonightView: View {
    @EnvironmentObject private var store: AppStore
    @State private var minutes = 120
    @State private var mood: TonightMood = .any
    @State private var pick: MetaPreview?
    @State private var tried = false

    private func moodLabel(_ mood: TonightMood) -> String {
        switch mood {
        case .any: return store.tr("أي شي", "Anything")
        case .action: return store.tr("أكشن", "Action")
        case .comedy: return store.tr("كوميديا", "Comedy")
        case .drama: return store.tr("دراما", "Drama")
        case .thriller: return store.tr("إثارة", "Thriller")
        case .family: return store.tr("عائلي", "Family")
        case .horror: return store.tr("رعب", "Horror")
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                Text(store.tr("وش أشوف الليلة؟",
                              "What Should I Watch Tonight?"))
                    .font(.system(size: 52, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                HStack(spacing: 28) {
                    Picker(store.tr("الوقت المتاح", "Time Available"),
                           selection: $minutes) {
                        Text(store.tr("٤٥ دقيقة", "45 min")).tag(45)
                        Text(store.tr("ساعة ونص", "1.5 h")).tag(90)
                        Text(store.tr("ساعتين", "2 h")).tag(120)
                        Text(store.tr("٣ ساعات+", "3 h+")).tag(200)
                    }
                    .frame(width: 560)
                    Picker(store.tr("المزاج", "Mood"),
                           selection: $mood) {
                        ForEach(TonightMood.allCases) { option in
                            Text(moodLabel(option)).tag(option)
                        }
                    }
                    .frame(width: 560)
                    Button {
                        tried = true
                        pick = DiscoveryService.tonightPick(
                            store: store, minutes: minutes,
                            mood: mood, excluding: pick?.id)
                    } label: {
                        Label(pick == nil
                              ? store.tr("اقترح لي", "Suggest")
                              : store.tr("غيّره", "Reshuffle"),
                              systemImage: "shuffle")
                            .font(.system(size: 30, weight: .bold))
                    }
                    Spacer()
                }
                if let pick {
                    NavigationLink(value: pick) {
                        HStack(spacing: 40) {
                            PosterImage(urlString: pick.poster,
                                        title: pick.name)
                                .frame(width: 340, height: 510)
                                .cornerRadius(22)
                            VStack(alignment: .leading, spacing: 16) {
                                Text(pick.name)
                                    .font(.system(size: 46,
                                                  weight: .bold))
                                    .foregroundColor(
                                        store.palette.primaryText)
                                if let rating = pick.imdbRating?.value {
                                    Label(String(format: "%.1f", rating),
                                          systemImage: "star.fill")
                                        .foregroundColor(
                                            store.palette.accent)
                                        .font(.system(size: 30,
                                                      weight: .bold))
                                }
                                if let genres = pick.genres,
                                   !genres.isEmpty {
                                    Text(genres.joined(separator: "، "))
                                        .font(.system(size: 27))
                                        .foregroundColor(
                                            store.palette.secondaryText)
                                }
                                if let description = pick.description {
                                    Text(description)
                                        .font(.system(size: 27))
                                        .foregroundColor(
                                            store.palette.secondaryText)
                                        .lineLimit(5)
                                        .frame(maxWidth: 1000,
                                               alignment: .leading)
                                }
                                Text(store.tr(
                                    "اضغط لفتح صفحة العمل والتشغيل",
                                    "Select to open and play"))
                                    .font(.system(size: 25,
                                                  weight: .semibold))
                                    .foregroundColor(store.palette.accent)
                            }
                            Spacer()
                        }
                        .padding(36)
                        .background(store.palette.surface)
                        .cornerRadius(24)
                    }
                    .buttonStyle(.plain)
                } else if tried {
                    Text(store.tr(
                        "قائمتك فارغة أو كلها مشاهَدة. أضف عناوين لقائمتك أولًا وبرجع أقترح منها.",
                        "Your list is empty or all watched. Add titles to your list first."))
                        .font(.system(size: 27))
                        .foregroundColor(store.palette.secondaryText)
                } else {
                    Text(store.tr(
                        "اختر وقتك ومزاجك، وبقترح عليك من قائمتك حسب المدة والتصنيف والتقييم.",
                        "Pick your time and mood; I'll suggest from your list by runtime, genre, and rating."))
                        .font(.system(size: 27))
                        .foregroundColor(store.palette.secondaryText)
                }
            }
            .padding(60)
        }
        .focusSection()
        .background(store.palette.background.ignoresSafeArea())
    }
}
