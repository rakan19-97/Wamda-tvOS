import SwiftUI

/// Full customization UI. Every option Rakan asked for lives here and
/// writes straight into the active profile's persisted settings.
struct SettingsView: View {
    @EnvironmentObject private var store: AppStore

    @State private var newProfileName = ""
    @State private var manifestURLInput = ""
    @State private var customAccentHex = ""
    @State private var traktClientIDInput = ""
    @State private var traktClientSecretInput = ""
    @ObservedObject private var trakt = TraktService.shared
    @State private var tmdbTokenInput = ""
    @State private var exportedJSON: String?
    @State private var statusMessage: String?
    @State private var isImportingAddon = false
    @State private var pinInput = ""
    @State private var omdbKeyInput = ""
    @State private var selectedSection: SettingsSection = .profiles
    @State private var didInitialSection = false
    @FocusState private var sideFocus: SettingsSection?

    var body: some View {
        if store.activeProfile.isKidsProfile
            && !store.kidsSettingsUnlocked {
            kidsLockedView
        } else {
            settingsScroll
        }
    }

    private var kidsLockedView: some View {
        VStack(spacing: 32) {
            Image(systemName: "figure.child")
                .font(.system(size: 80))
                .foregroundColor(store.palette.accent)
            Text(store.tr("الإعدادات مقفلة في ملف الأطفال",
                          "Settings are locked in the kids profile"))
                .font(.system(size: 40, weight: .bold))
                .foregroundColor(store.palette.primaryText)
            Text(store.tr(
                "إدارة الإضافات وتغيير الإعدادات تحتاج الرقم السري للوالدين. إذا ما عيّنت رقمًا سريًا بعد، اضغط فتح وعيّنه من قسم الملفات الشخصية.",
                "Add-on management and settings changes need the parent PIN. If no PIN is set yet, tap Unlock and set one in the Profiles section."))
                .foregroundColor(store.palette.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 1100)
            Button(store.tr("فتح بالرقم السري", "Unlock with PIN")) {
                store.requestUnlockSettings()
            }
            .font(.system(size: 30, weight: .semibold))
        }
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Two-pane settings: section list on the side + one section's
    /// content. The old single long ScrollView trapped tvOS focus
    /// (user only ever saw language + profile picture); each pane is
    /// its own focus section so the remote moves list <-> content
    /// horizontally and scrolls the content vertically.
    private var settingsScroll: some View {
        HStack(alignment: .top, spacing: 0) {
            sectionList
            Divider()
                .background(Color.white.opacity(0.08))
            sectionContent
        }
        .onAppear {
            if let requested = store.requestedSettingsSection,
               let target = SettingsSection(rawValue: requested) {
                selectedSection = target
                store.requestedSettingsSection = nil
            } else if !didInitialSection, store.addons.isEmpty {
                // First run: land on Add-ons, the one section that
                // makes the app show content.
                selectedSection = .addons
            }
            didInitialSection = true
            sideFocus = selectedSection
        }
        .onChange(of: store.requestedSettingsSection) { _, requested in
            if let requested,
               let target = SettingsSection(rawValue: requested) {
                selectedSection = target
                store.requestedSettingsSection = nil
            }
        }
    }

    private var sectionList: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                Text(store.tr("الإعدادات", "Settings"))
                    .font(.system(size: 44, weight: .bold,
                                  design: store.settings.fontChoice.design))
                    .foregroundColor(store.palette.primaryText)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 18)
                ForEach(SettingsSection.allCases) { section in
                    Button {
                        selectedSection = section
                    } label: {
                        SettingsSectionLabel(
                            symbol: section.symbol,
                            title: section.title(store),
                            isSelected: selectedSection == section,
                            accent: store.palette.accent,
                            textColor: store.palette.primaryText)
                    }
                    .buttonStyle(.plain)
                    .focused($sideFocus, equals: section)
                    .onChange(of: sideFocus) { _, focused in
                        // Browsing the list previews the section,
                        // like Apple TV Settings.
                        if let focused { selectedSection = focused }
                    }
                }
                if let statusMessage {
                    Text(statusMessage)
                        .foregroundColor(store.palette.accent)
                        .font(.system(size: 24))
                        .padding(.horizontal, 20)
                        .padding(.top, 18)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 44)
        }
        .frame(width: 460)
        .background(.ultraThinMaterial.opacity(0.45))
        .focusSection()
    }

    private var sectionContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                switch selectedSection {
                case .profiles: profilesSection
                case .appearance: appearanceSection
                case .layout: layoutSection
                case .home: homeSection
                case .detail: detailAndSubtitlesSection
                case .playback: playbackSection
                case .extras: extrasSection
                case .sync: syncSection
                case .accounts: accountsSection
                case .addons: addonsSection
                case .importExport: importExportSection
                case .about: aboutSection
                }
            }
            .padding(.horizontal, 56)
            .padding(.vertical, 48)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(selectedSection)
        .focusSection()
    }

    // MARK: Binding helper

    private func bind<T>(_ keyPath: WritableKeyPath<CustomizationSettings, T>) -> Binding<T> {
        Binding(
            get: { store.settings[keyPath: keyPath] },
            set: { store.settings[keyPath: keyPath] = $0 }
        )
    }

    private func sectionTitle(_ arabic: String, _ english: String) -> some View {
        HStack(spacing: 16) {
            RoundedRectangle(cornerRadius: 4)
                .fill(store.palette.accent)
                .frame(width: 8, height: 44)
            Text(store.tr(arabic, english))
                .font(.system(size: 42, weight: .bold,
                              design: store.settings.fontChoice.design))
                .foregroundColor(store.palette.primaryText)
        }
    }

    private func row<Content: View>(_ arabic: String, _ english: String,
                                    @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 32) {
            Text(store.tr(arabic, english))
                .font(.system(size: 28, weight: .medium))
                .foregroundColor(store.palette.primaryText)
                .frame(width: 500, alignment: .leading)
            content()
            Spacer()
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 18)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(store.palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 20,
                                     style: .continuous)
                        .stroke(Color.white.opacity(0.07),
                                lineWidth: 1)))
    }

    // MARK: Profiles

    private var profilesSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("الملفات الشخصية", "Profiles")
            HStack(spacing: 24) {
                ForEach(store.profiles) { profile in
                    Button {
                        store.requestSwitchProfile(to: profile.id)
                    } label: {
                        VStack(spacing: 10) {
                            ProfileAvatarView(avatar: profile.avatar, size: 88)
                            Text(profile.name)
                                .font(.system(size: 26))
                        }
                        .foregroundColor(profile.id == store.activeProfileID
                                         ? store.palette.accent
                                         : store.palette.primaryText)
                        .padding(24)
                        .background(store.palette.surface)
                        .cornerRadius(18)
                    }
                }
            }
            HStack(spacing: 24) {
                TextField(store.tr("اسم ملف جديد", "New profile name"),
                          text: $newProfileName)
                    .frame(width: 520)
                Button(store.tr("إضافة ملف", "Add Profile")) {
                    store.addProfile(name: newProfileName)
                    newProfileName = ""
                }
                if store.profiles.count > 1 {
                    Button(store.tr("حذف الملف الحالي", "Delete Current Profile"),
                           role: .destructive) {
                        store.deleteProfile(id: store.activeProfileID)
                    }
                }
            }
            Text(store.tr(
                "كل ملف له ثيمه وإعداداته وقائمته ومجموعاته الخاصة.",
                "Each profile keeps its own theme, settings, list and collections."))
                .foregroundColor(store.palette.secondaryText)

            Text(store.tr(
                "صورة الملف الحالي — ٢٠ صورة جاهزة، والملفات الجديدة تاخذ صورة تلقائيًا:",
                "Current profile picture — 20 built-in avatars; new profiles get one automatically:"))
                .font(.system(size: 28, weight: .semibold))
                .foregroundColor(store.palette.primaryText)

            LazyVGrid(
                columns: Array(repeating: GridItem(.fixed(190), spacing: 24), count: 5),
                alignment: .leading, spacing: 24
            ) {
                ForEach(ProfileAvatars.all) { avatar in
                    let isSelected = store.activeProfile.avatarID == avatar.id
                    Button {
                        store.setAvatar(profileID: store.activeProfileID,
                                        avatarID: avatar.id)
                    } label: {
                        VStack(spacing: 8) {
                            ProfileAvatarView(avatar: avatar, size: 96)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 96 * 0.22,
                                                     style: .continuous)
                                        .stroke(
                                            isSelected ? store.palette.accent : Color.clear,
                                            lineWidth: 5))
                            Text(store.tr(avatar.nameArabic, avatar.nameEnglish))
                                .font(.system(size: 22))
                                .foregroundColor(isSelected
                                                 ? store.palette.accent
                                                 : store.palette.secondaryText)
                        }
                        .padding(14)
                        .background(store.palette.surface)
                        .cornerRadius(18)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: Appearance

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("المظهر واللغة", "Appearance & Language")

            row("لغة الواجهة", "UI Language") {
                Picker("", selection: bind(\.language)) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.label).tag(language)
                    }
                }
                .labelsHidden()
            }

            row("الثيم", "Theme") {
                Picker("", selection: bind(\.theme)) {
                    Text(store.tr("داكن", "Dark")).tag(AppTheme.dark)
                    Text(store.tr("أسود OLED", "OLED Black")).tag(AppTheme.oledBlack)
                    Text(store.tr("زجاجي", "Glass")).tag(AppTheme.glass)
                    Text(store.tr("سينمائي", "Cinematic")).tag(AppTheme.cinematic)
                }
                .labelsHidden()
            }

            row("لون التمييز", "Accent Color") {
                HStack(spacing: 16) {
                    ForEach(ColorPresets.accents) { preset in
                        Button {
                            store.settings.accentHex = preset.hex ?? store.settings.accentHex
                        } label: {
                            Circle()
                                .fill(Color(hex: preset.hex ?? "") ?? .gray)
                                .frame(width: 52, height: 52)
                                .overlay(
                                    Circle().stroke(
                                        store.settings.accentHex == preset.hex
                                            ? Color.white : Color.clear,
                                        lineWidth: 4))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            row("لون مخصص (Hex)", "Custom Color (Hex)") {
                HStack(spacing: 20) {
                    TextField("#FFB43C", text: $customAccentHex)
                        .frame(width: 320)
                    Button(store.tr("تطبيق", "Apply")) {
                        if Color(hex: customAccentHex) != nil {
                            store.settings.accentHex = customAccentHex
                            statusMessage = store.tr("تم تطبيق اللون", "Color applied")
                        } else {
                            statusMessage = store.tr(
                                "صيغة اللون غير صالحة، مثال: #FFB43C",
                                "Invalid hex color, e.g. #FFB43C")
                        }
                    }
                }
            }

            row("لون الخلفية", "Background Color") {
                Picker("", selection: bind(\.backgroundHex)) {
                    ForEach(ColorPresets.backgrounds) { preset in
                        Text(preset.name).tag(preset.hex)
                    }
                }
                .labelsHidden()
            }

            row("الخط", "Font") {
                Picker("", selection: bind(\.fontChoice)) {
                    Text(store.tr("النظام", "System")).tag(FontChoice.system)
                    Text(store.tr("مستدير", "Rounded")).tag(FontChoice.rounded)
                    Text(store.tr("كلاسيكي", "Serif")).tag(FontChoice.serif)
                }
                .labelsHidden()
            }

            row("إظهار الساعة", "Show Clock") {
                Toggle("", isOn: bind(\.showClock)).labelsHidden()
            }
            row("مكان الساعة", "Clock Position") {
                Picker("", selection: bind(\.clockPosition)) {
                    Text(store.tr("يمين", "Right"))
                        .tag(ClockPosition.right)
                    Text(store.tr("يسار", "Left"))
                        .tag(ClockPosition.left)
                }
                .labelsHidden()
            }
            row("الثيم التلقائي حسب الوقت", "Auto Theme by Time") {
                Toggle("", isOn: bind(\.autoThemeEnabled)).labelsHidden()
            }
            row("ثيم النهار", "Day Theme") {
                Picker("", selection: bind(\.dayTheme)) {
                    Text(store.tr("داكن", "Dark")).tag(AppTheme.dark)
                    Text(store.tr("أسود OLED", "OLED Black")).tag(AppTheme.oledBlack)
                    Text(store.tr("زجاجي", "Glass")).tag(AppTheme.glass)
                    Text(store.tr("سينمائي", "Cinematic")).tag(AppTheme.cinematic)
                }
                .labelsHidden()
            }
            row("يبدأ ثيم النهار الساعة", "Day Theme Starts") {
                Picker("", selection: bind(\.dayThemeStartHour)) {
                    ForEach(0..<24, id: \.self) { hour in
                        Text(String(format: "%02d:00", hour)).tag(hour)
                    }
                }
                .labelsHidden()
            }
            row("ثيم المساء", "Evening Theme") {
                Picker("", selection: bind(\.eveningTheme)) {
                    Text(store.tr("داكن", "Dark")).tag(AppTheme.dark)
                    Text(store.tr("أسود OLED", "OLED Black")).tag(AppTheme.oledBlack)
                    Text(store.tr("زجاجي", "Glass")).tag(AppTheme.glass)
                    Text(store.tr("سينمائي", "Cinematic")).tag(AppTheme.cinematic)
                }
                .labelsHidden()
            }
            row("يبدأ ثيم المساء الساعة", "Evening Theme Starts") {
                Picker("", selection: bind(\.eveningThemeStartHour)) {
                    ForEach(0..<24, id: \.self) { hour in
                        Text(String(format: "%02d:00", hour)).tag(hour)
                    }
                }
                .labelsHidden()
            }
            Text(store.tr(
                "الثيم التلقائي يتجاوز اختيار الثيم اليدوي وقت تفعيله ويتبدل وحده حسب الساعة.",
                "Auto theme overrides the manual theme while enabled and switches by the clock."))
                .foregroundColor(store.palette.secondaryText)
            row("شاشة التوقف", "Screensaver") {
                Picker("", selection: bind(\.screensaverMinutes)) {
                    Text(store.tr("إيقاف", "Off")).tag(0)
                    Text(store.tr("دقيقتان", "2 minutes")).tag(2)
                    Text(store.tr("٥ دقائق", "5 minutes")).tag(5)
                    Text(store.tr("١٠ دقائق", "10 minutes")).tag(10)
                }
                .labelsHidden()
            }
            Text(store.tr(
                "بعد الخمول تعرض بوسترات قائمتك ببطء مع الساعة؛ أي ضغطة بالريموت تطلع منها، وما تظهر أثناء التشغيل أبدًا.",
                "After idle time it slowly crossfades your list posters with a clock; any remote press exits, and it never appears during playback."))
                .foregroundColor(store.palette.secondaryText)
            row("حجم النص", "Text Size") {
                Picker("", selection: bind(\.textSize)) {
                    Text(store.tr("صغير", "Small")).tag(TextSizeChoice.small)
                    Text(store.tr("قياسي", "Standard")).tag(TextSizeChoice.standard)
                    Text(store.tr("كبير", "Large")).tag(TextSizeChoice.large)
                }
                .labelsHidden()
            }
        }
    }

    // MARK: Layout & posters

    private var layoutSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("التخطيط والملصقات", "Layout & Posters")

            row("شريط التنقل", "Navigation") {
                Picker("", selection: bind(\.navigationStyle)) {
                    Text(store.tr("جانبي", "Sidebar")).tag(NavigationStyle.sidebar)
                    Text(store.tr("علوي", "Top Bar")).tag(NavigationStyle.topBar)
                    Text(store.tr("بدون شريط", "None")).tag(NavigationStyle.none)
                }
                .labelsHidden()
            }

            row("شكل الملصق", "Poster Shape") {
                Picker("", selection: bind(\.posterShape)) {
                    Text(store.tr("عمودي", "Portrait")).tag(PosterShape.portrait)
                    Text(store.tr("أفقي", "Landscape")).tag(PosterShape.landscape)
                }
                .labelsHidden()
            }

            row("حجم الملصق", "Poster Size") {
                Picker("", selection: bind(\.posterSize)) {
                    Text(store.tr("مضغوط", "Compact")).tag(PosterSize.compact)
                    Text(store.tr("قياسي", "Standard")).tag(PosterSize.standard)
                    Text(store.tr("كبير", "Large")).tag(PosterSize.large)
                }
                .labelsHidden()
            }

            row("جودة البوسترات", "Poster Quality") {
                Picker("", selection: bind(\.posterQuality)) {
                    Text(store.tr("عادية", "Normal"))
                        .tag(PosterQuality.normal)
                    Text(store.tr("عالية", "High"))
                        .tag(PosterQuality.high)
                    Text("4K").tag(PosterQuality.uhd4k)
                }
                .labelsHidden()
            }
            Text(store.tr(
                "البوسترات نظيفة بدون شارات افتراضيًا، والتقييمات تظهر في صفحة التفاصيل فوق القصة. جودة 4K تطلب أكبر نسخة متوفرة من المصدر — الدقة الفعلية تعتمد على ما توفره الإضافة.",
                "Posters are clean with no badges by default; ratings appear on the detail page above the synopsis. 4K requests the largest variant the source offers — actual resolution depends on the add-on."))
                .foregroundColor(store.palette.secondaryText)
            row("شارة السنة", "Year Badge") {
                Toggle("", isOn: bind(\.showYearBadge)).labelsHidden()
            }
            row("شارة الجودة", "Quality Badge") {
                Toggle("", isOn: bind(\.showQualityBadge)).labelsHidden()
            }
            row("شارة المدة", "Duration Badge") {
                Toggle("", isOn: bind(\.showDurationBadge)).labelsHidden()
            }
        }
    }

    // MARK: Home rows

    private var homeSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("الصفحة الرئيسية", "Home Screen")

            row("البانر الرئيسي", "Hero Banner") {
                Toggle("", isOn: bind(\.showHeroBanner)).labelsHidden()
            }
            row("معاينة الإعلان عند التركيز على البوستر",
                "Poster Focus Trailer Preview") {
                Toggle("", isOn: bind(\.posterFocusPreviewEnabled))
                    .labelsHidden()
            }
            row("صف أعلى تقييم في قائمتي",
                "Highest Rated Row") {
                Toggle("", isOn: bind(\.showSmartTopRatedRow))
                    .labelsHidden()
            }
            row("صف لم أشاهده بعد", "Not Watched Yet Row") {
                Toggle("", isOn: bind(\.showSmartUnwatchedRow))
                    .labelsHidden()
            }
            row("صف جديد هذا الأسبوع", "New This Week Row") {
                Toggle("", isOn: bind(\.showSmartNewThisWeekRow))
                    .labelsHidden()
            }
            Text(store.tr(
                "القوائم الذكية تُبنى من قائمتك: الأعلى تقييمًا، ما لم تشاهده، وما أضفته آخر ٧ أيام. معاينة التركيز تشغّل الإعلان صامتًا في البانر إذا توفر رابط مباشر.",
                "Smart rows build from your list: top rated, unwatched, added in the last 7 days. Focus preview plays the trailer muted in the hero when a direct stream exists."))
                .foregroundColor(store.palette.secondaryText)

            Text(store.tr(
                "رتّب الصفوف أو أخفِها. صفوف الكتالوجات تجي من إضافاتك، وتقدر تضيف صفوفًا مخصصة من أي كتالوج.",
                "Reorder or hide rows. Catalog rows come from your add-ons; custom rows can point at any catalog."))
                .foregroundColor(store.palette.secondaryText)

            ForEach(store.settings.homeRows) { rowConfig in
                let index = store.settings.homeRows.firstIndex(where: { $0.id == rowConfig.id }) ?? 0
                HStack(spacing: 24) {
                    Text(rowConfig.title)
                        .font(.system(size: 28))
                        .foregroundColor(rowConfig.isHidden
                                         ? store.palette.secondaryText
                                         : store.palette.primaryText)
                        .frame(width: 620, alignment: .leading)
                    Button {
                        moveRow(from: index, by: -1)
                    } label: { Image(systemName: "chevron.up") }
                        .disabled(index == 0)
                    Button {
                        moveRow(from: index, by: 1)
                    } label: { Image(systemName: "chevron.down") }
                        .disabled(index == store.settings.homeRows.count - 1)
                    Toggle(store.tr("إخفاء", "Hide"), isOn: Binding(
                        get: { store.settings.homeRows[index].isHidden },
                        set: { store.settings.homeRows[index].isHidden = $0 }
                    ))
                    .frame(width: 260)
                }
            }
        }
    }

    private func moveRow(from index: Int, by offset: Int) {
        let target = index + offset
        guard store.settings.homeRows.indices.contains(index),
              store.settings.homeRows.indices.contains(target) else { return }
        store.settings.homeRows.swapAt(index, target)
    }

    // MARK: Detail & subtitles

    private var detailAndSubtitlesSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("صفحة التفاصيل والترجمة", "Detail Page & Subtitles")

            row("تخطيط التفاصيل", "Detail Layout") {
                Picker("", selection: bind(\.detailLayout)) {
                    Text(store.tr("خلفية كبيرة أولًا", "Backdrop First"))
                        .tag(DetailLayout.backdropFirst)
                    Text(store.tr("ملصق أولًا", "Poster First"))
                        .tag(DetailLayout.posterFirst)
                }
                .labelsHidden()
            }

            row("إخفاء الحرق", "Hide Spoilers") {
                Toggle("", isOn: bind(\.hideSpoilers)).labelsHidden()
            }

            row("حجم الترجمة", "Subtitle Size") {
                Picker("", selection: bind(\.subtitleSize)) {
                    Text(store.tr("صغير", "Small")).tag(TextSizeChoice.small)
                    Text(store.tr("قياسي", "Standard")).tag(TextSizeChoice.standard)
                    Text(store.tr("كبير", "Large")).tag(TextSizeChoice.large)
                }
                .labelsHidden()
            }

            row("لون الترجمة", "Subtitle Color") {
                HStack(spacing: 16) {
                    ForEach(["#FFFFFF", "#FFE45C", "#7CFC9A", "#7CD4FC"], id: \.self) { hex in
                        Button {
                            store.settings.subtitleColorHex = hex
                        } label: {
                            Circle()
                                .fill(Color(hex: hex) ?? .white)
                                .frame(width: 48, height: 48)
                                .overlay(Circle().stroke(
                                    store.settings.subtitleColorHex == hex
                                        ? store.palette.accent : Color.clear,
                                    lineWidth: 4))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            row("خلفية الترجمة", "Subtitle Background") {
                Toggle("", isOn: bind(\.subtitleBackground)).labelsHidden()
            }

            row("مكان الترجمة", "Subtitle Position") {
                Picker("", selection: bind(\.subtitlePosition)) {
                    Text(store.tr("أسفل الشاشة", "Bottom")).tag(SubtitlePosition.bottom)
                    Text(store.tr("الثلث السفلي", "Lower Third")).tag(SubtitlePosition.lowerThird)
                    Text(store.tr("الوسط", "Center")).tag(SubtitlePosition.center)
                }
                .labelsHidden()
            }
        }
    }

    // MARK: Playback

    private var playbackSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("المشغّل", "Player")

            row("المشغّل المفضل", "Preferred Player") {
                Picker("", selection: bind(\.playerPreference)) {
                    Text(store.tr("تلقائي حسب الرابط", "Auto per stream"))
                        .tag(PlayerPreference.auto)
                    Text(store.tr("السريع (Apple)", "Fast (Apple)"))
                        .tag(PlayerPreference.native)
                    Text(store.tr("مشغّل الريمكس (4K/Dolby Vision)", "Remux player (4K/Dolby Vision)"))
                        .tag(PlayerPreference.wideCompat)
                    Text(store.tr("مشغّل خارجي: Infuse", "External player: Infuse"))
                        .tag(PlayerPreference.externalInfuse)
                }
                .labelsHidden()
            }

            Text(ExternalPlayerService.isInfuseAvailable
                 ? store.tr(
                    "Infuse مثبّت على هذا الجهاز. تقدّم المشاهدة مربوط بين ومضة وInfuse عن طريق Trakt: فعّل نفس حساب Trakt في Infuse (الإعدادات ← Trakt) واربطه في قسم المزامنة تحت — المزامنة باتجاهين داخل Infuse تحتاج Infuse Pro، والمطابقة تعتمد على معرّفات IMDb/TMDB. ملاحظة: الروابط اللي تحتاج هيدرز خاصة من الإضافة ممكن ما تشتغل في Infuse. وتقدر بعد تشغّل أي رابط في Infuse من زر «تشغيل في Infuse» بصفحة التفاصيل.",
                    "Infuse is installed on this device. Progress bridges Wamda and Infuse through Trakt: enable the same Trakt account in Infuse (Settings > Trakt) and connect it in the Sync section below — two-way sync inside Infuse needs Infuse Pro, and matching depends on IMDb/TMDB ids. Note: streams needing custom add-on headers may fail in Infuse. You can also send any single stream to Infuse from the detail page.")
                 : store.tr(
                    "Infuse غير مثبّت على هذا الجهاز — ثبّته من App Store (إصدار 8.4.7 أو أحدث) عشان يشتغل خيار المشغّل الخارجي. تقدّم المشاهدة مربوط بين ومضة وInfuse عن طريق Trakt (نفس الحساب في التطبيقين؛ باتجاهين داخل Infuse تحتاج Pro). الروابط اللي تحتاج هيدرز خاصة ممكن ما تشتغل فيه.",
                    "Infuse is not installed on this device — install it from the App Store (8.4.7 or later) to use the external player. Progress bridges Wamda and Infuse through Trakt (same account in both apps; two-way inside Infuse needs Pro). Streams needing custom headers may fail there."))
                .foregroundColor(store.palette.secondaryText)

            row("بطاقة الحلقة التالية", "Next Episode Card") {
                Toggle("", isOn: bind(\.showNextEpisode)).labelsHidden()
            }

            row("الجودة المفضلة", "Preferred Quality") {
                Picker("", selection: bind(\.preferredQuality)) {
                    ForEach(QualityPreference.allCases) { quality in
                        Text(quality.label).tag(quality)
                    }
                }
                .labelsHidden()
            }

            row("لغة الصوت المفضلة", "Preferred Audio") {
                languagePicker(bind(\.preferredAudioLanguage))
            }
            row("لغة الترجمة المفضلة", "Preferred Subtitles") {
                languagePicker(bind(\.preferredSubtitleLanguage))
            }

            Text(store.tr(
                "إعدادات الريمكس 4K: ملفات ثقيلة (55–110 Mbps) مع Dolby Vision وHDR. لشاشتك LG C2: فعّل Match Content في إعدادات Apple TV (معدل الإطارات + النطاق الديناميكي) وخلِّ صيغة الإخراج 4K SDR عشان تتبدل الشاشة حسب العنوان، وفعّل HDMI Deep Color في التلفزيون.",
                "4K remux settings: heavy files (55–110 Mbps) with Dolby Vision and HDR. For your LG C2: enable Match Content on Apple TV (frame rate + dynamic range), keep output format at 4K SDR so the TV switches per title, and turn on HDMI Deep Color on the TV."))
                .foregroundColor(store.palette.secondaryText)

            row("حجم التخزين المؤقت", "Buffer Size") {
                Picker("", selection: bind(\.bufferSize)) {
                    Text(store.tr("قياسي (٤٠ ثانية)", "Standard (~40s)"))
                        .tag(BufferSizeChoice.standard)
                    Text(store.tr("كبير (دقيقتان) — موصى به للريمكس", "Large (~2 min) — recommended"))
                        .tag(BufferSizeChoice.large)
                    Text(store.tr("أقصى (٥ دقائق)", "Maximum (~5 min)"))
                        .tag(BufferSizeChoice.maximum)
                }
                .labelsHidden()
            }

            row("إخراج الصوت", "Audio Output") {
                Picker("", selection: bind(\.audioOutput)) {
                    Text(store.tr("سماعات التلفزيون (LG C2)", "TV speakers (LG C2)"))
                        .tag(AudioOutputPreference.tvSpeakers)
                    Text(store.tr("سماعات التلفزيون — وضع ليلي", "TV speakers — night mode"))
                        .tag(AudioOutputPreference.tvSpeakersNight)
                    Text(store.tr("صوت محيطي (ساوندبار/رسيفر)", "Surround (soundbar/receiver)"))
                        .tag(AudioOutputPreference.surround)
                    Text(store.tr("PCM بدون فقدان", "Lossless PCM"))
                        .tag(AudioOutputPreference.losslessPCM)
                }
                .labelsHidden()
            }

            row("رفع صوت الحوار", "Dialogue Boost") {
                Toggle("", isOn: bind(\.dialogueBoost)).labelsHidden()
            }
            row("توحيد مستوى الصوت", "Loudness Normalization") {
                Toggle("", isOn: bind(\.loudnessNormalization)).labelsHidden()
            }

            row("ترميز الصوت المفضل", "Preferred Audio Codec") {
                Picker("", selection: bind(\.preferredAudioCodec)) {
                    Text(store.tr("تلقائي", "Auto")).tag(AudioCodecPreference.auto)
                    Text("TrueHD").tag(AudioCodecPreference.trueHD)
                    Text("DTS / DTS-HD").tag(AudioCodecPreference.dts)
                    Text("E-AC-3").tag(AudioCodecPreference.eac3)
                }
                .labelsHidden()
            }

            row("صيغة الترجمة المفضلة", "Preferred Subtitle Format") {
                Picker("", selection: bind(\.subtitleFormat)) {
                    Text(store.tr("تلقائي", "Auto")).tag(SubtitleFormatPreference.auto)
                    Text(store.tr("نصية (SRT/VTT)", "Text (SRT/VTT)"))
                        .tag(SubtitleFormatPreference.text)
                    Text("PGS").tag(SubtitleFormatPreference.pgs)
                    Text("ASS").tag(SubtitleFormatPreference.ass)
                }
                .labelsHidden()
            }

            row("مطابقة المحتوى (Match Content)", "Match Content") {
                Toggle("", isOn: bind(\.matchContentEnabled)).labelsHidden()
            }
            row("شاشتي تدعم Dolby Vision", "My TV supports Dolby Vision") {
                Toggle("", isOn: bind(\.panelPresentsDolbyVision)).labelsHidden()
            }

            Text(store.tr(
                "نصيحة شبكة: للريمكس فوق 80 Mbps وصّل Apple TV بسلك Ethernet. الواي فاي ممكن يقطّع مع ذروات الملف حتى لو السرعة الاسمية عالية. شاشة LG C2 لا تدعم HDR10+، فملفات HDR10+ بتشتغل بطبقة HDR10 الأساسية.",
                "Network tip: for remux above 80 Mbps, wire the Apple TV with Ethernet. Wi-Fi can stutter on bitrate spikes even at high nominal speeds. The LG C2 has no HDR10+, so HDR10+ files play their HDR10 base layer."))
                .foregroundColor(store.palette.secondaryText)
        }
    }

    private func languagePicker(_ selection: Binding<String>) -> some View {
        Picker("", selection: selection) {
            Text(store.tr("العربية", "Arabic")).tag("ar")
            Text("English").tag("en")
            Text(store.tr("الأصلية", "Original")).tag("original")
        }
        .labelsHidden()
    }

    // MARK: Sign-in / accounts (after the standalone sync section)

    private var accountsSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("تسجيل الدخول والحسابات", "Sign-In & Accounts")

            row("الحساب النشط", "Active Account") {
                Picker("", selection: bind(\.activeProvider)) {
                    ForEach(AccountProvider.allCases) { provider in
                        Text(provider.label).tag(provider)
                    }
                }
                .labelsHidden()
            }

            ForEach(AccountProvider.allCases) { provider in
                let service = AccountServices.service(for: provider)
                HStack(spacing: 24) {
                    Text(provider.label)
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundColor(store.palette.primaryText)
                        .frame(width: 300, alignment: .leading)
                    Text(accountStateText(service.state))
                        .foregroundColor(store.palette.secondaryText)
                    Spacer()
                    Button(store.tr("ربط الحساب", "Connect")) {
                        Task {
                            do {
                                try await service.connect()
                            } catch {
                                statusMessage = error.localizedDescription
                            }
                        }
                    }
                    Button(store.tr("فصل", "Disconnect")) {
                        service.disconnect()
                        statusMessage = store.tr(
                            "تم فصل \(provider.label)",
                            "\(provider.label) disconnected")
                    }
                }
            }

            Text(store.tr(
                "ربط الحسابات ومزامنة الإضافات تلقائيًا قيد التفعيل. حاليًا استورد إضافاتك برابط الـ manifest من القسم اللي تحت.",
                "Account sign-in and automatic add-on sync are being enabled. For now, import your add-ons by manifest URL below."))
                .foregroundColor(store.palette.secondaryText)
        }
    }

    private func accountStateText(_ state: AccountConnectionState) -> String {
        switch state {
        case .disconnected:
            return store.tr("غير مرتبط", "Not connected")
        case .connected(let label):
            return store.tr("مرتبط: \(label)", "Connected: \(label)")
        case .pendingVerification:
            return store.tr("قيد التفعيل", "Pending activation")
        }
    }

    // MARK: Add-ons

    private var addonsSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("الإضافات", "Add-ons")

            Text(store.tr(
                "ومضة تأتي فارغة. الصق رابط manifest الإضافة اللي تبيها (ينتهي بـ manifest.json) وبتظهر كتالوجاتها وروابطها في التطبيق.",
                "Wamda ships empty. Paste an add-on manifest URL (ending in manifest.json) and its catalogs and streams will appear in the app."))
                .foregroundColor(store.palette.secondaryText)

            HStack(spacing: 24) {
                TextField("https://…/manifest.json", text: $manifestURLInput)
                    .frame(width: 900)
                Button(isImportingAddon
                       ? store.tr("جارٍ الاستيراد…", "Importing…")
                       : store.tr("استيراد", "Import")) {
                    Task { await importAddon() }
                }
                .disabled(isImportingAddon
                          || manifestURLInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if store.addons.isEmpty {
                Text(store.tr("ما في إضافات مثبتة بعد.", "No add-ons installed yet."))
                    .foregroundColor(store.palette.secondaryText)
            } else {
                ForEach(store.addons) { addon in
                    HStack(spacing: 24) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(addon.manifest.name)
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundColor(store.palette.primaryText)
                            Text(addon.manifestURL)
                                .font(.system(size: 20))
                                .foregroundColor(store.palette.secondaryText)
                                .lineLimit(1)
                        }
                        Spacer()
                        Toggle(store.tr("مفعّلة", "Enabled"), isOn: Binding(
                            get: { addon.isEnabled },
                            set: { store.setAddonEnabled(
                                manifestURL: addon.manifestURL, enabled: $0) }
                        ))
                        .frame(width: 280)
                        Button(store.tr("حذف", "Remove"), role: .destructive) {
                            store.removeAddon(manifestURL: addon.manifestURL)
                        }
                    }
                    .padding(20)
                    .background(store.palette.surface)
                    .cornerRadius(16)
                }
            }
        }
    }

    private func importAddon() async {
        isImportingAddon = true
        defer { isImportingAddon = false }
        do {
            try await store.importAddon(manifestURL: manifestURLInput)
            statusMessage = store.tr("تم استيراد الإضافة", "Add-on imported")
            manifestURLInput = ""
        } catch {
            statusMessage = store.tr(
                "فشل الاستيراد: \(error.localizedDescription)",
                "Import failed: \(error.localizedDescription)")
        }
    }

    // MARK: Sync (standalone, before sign-in)

    /// Standalone sync card, deliberately placed BEFORE the sign-in
    /// (accounts) section at Rakan's request. Covers every sync surface:
    /// Stremio/Nuvio add-on & library sync, Trakt, TMDB, last-sync state.
    /// Engines are pending verification — status text says so honestly.
    private var syncSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("المزامنة", "Sync")

            Text(store.tr(
                "كل المزامنة في مكان واحد، قبل تسجيل الدخول. مزامنة Trakt تلقائية بالكامل بعد الربط: سجل التقدّم والمشاهدة مربوط بين ومضة وInfuse عن طريق Trakt بدون أي تدخل منك — تحديث عند فتح التطبيق والعناوين وقبل التشغيل وبعد الرجوع من Infuse وكل ٥ دقائق. مزامنة Stremio وNuvio وTMDB لسا قيد التفعيل والتحقق.",
                "All sync in one place, before sign-in. Trakt sync is fully automatic once connected: progress and watched history bridge Wamda and Infuse through Trakt with no action needed — refreshing on launch, on opening titles, before playback, after returning from Infuse, and every 5 minutes. Stremio, Nuvio and TMDB sync are still pending activation and verification."))
                .foregroundColor(store.palette.secondaryText)

            syncStatusRow(
                title: "Stremio",
                detail: store.tr(
                    "مزامنة الإضافات والمكتبة: \(accountStateText(AccountServices.service(for: .stremio).state))",
                    "Add-on & library sync: \(accountStateText(AccountServices.service(for: .stremio).state))"))
            syncStatusRow(
                title: "Nuvio",
                detail: store.tr(
                    "مزامنة الإضافات والمكتبة: \(accountStateText(AccountServices.service(for: .nuvio).state))",
                    "Add-on & library sync: \(accountStateText(AccountServices.service(for: .nuvio).state))"))
            syncStatusRow(
                title: store.tr("آخر مزامنة Trakt", "Last Trakt Sync"),
                detail: trakt.lastSyncDate.map {
                    DateFormatter.localizedString(
                        from: $0, dateStyle: .medium, timeStyle: .short)
                } ?? store.tr("لم تتم أي مزامنة بعد",
                              "No sync has run yet"))

            HStack(spacing: 24) {
                Button(store.tr("زامن الآن (احتياطي)", "Sync Now (fallback)")) {
                    Task { await trakt.pullSync(force: true) }
                }
                .disabled(!trakt.isConnected || trakt.isSyncing)
                if trakt.isSyncing {
                    ProgressView()
                }
                Text(store.tr(
                    "الحساب النشط للمزامنة: \(store.settings.activeProvider.label) (يُبدَّل من قسم تسجيل الدخول تحت)",
                    "Active sync account: \(store.settings.activeProvider.label) (switch it in the sign-in section below)"))
                    .foregroundColor(store.palette.secondaryText)
            }

            row("مزامنة Trakt", "Trakt Sync") {
                Toggle("", isOn: bind(\.traktSyncEnabled)).labelsHidden()
            }
            Text(store.tr(
                "عشان يرتبط سجل التقدّم والمشاهدة بين ومضة وInfuse: ١) فعّل نفس حساب Trakt داخل Infuse (الإعدادات ← Trakt) — المزامنة باتجاهين في Infuse تحتاج Infuse Pro، والمجاني يرسل لـ Trakt. ٢) سوِّ تطبيق API خاص فيك على trakt.tv/oauth/applications وحط رابط إعادة التوجيه urn:ietf:wg:oauth:2.0:oob. ٣) الصق Client ID وClient Secret هنا واضغط ربط، ثم أدخل الرمز اللي يظهر على trakt.tv/activate. المطابقة تعتمد على معرّفات IMDb/TMDB؛ العناوين بدونها تتخطى المزامنة.",
                "To bridge progress and watched history between Wamda and Infuse: 1) Enable the same Trakt account inside Infuse (Settings > Trakt) — two-way sync in Infuse needs Infuse Pro; free sends to Trakt. 2) Create your own API app at trakt.tv/oauth/applications with redirect urn:ietf:wg:oauth:2.0:oob. 3) Paste its Client ID and Client Secret here, tap Connect, then enter the shown code at trakt.tv/activate. Matching depends on IMDb/TMDB ids; titles without them skip sync."))
                .foregroundColor(store.palette.secondaryText)

            if trakt.isConnected {
                syncStatusRow(
                    title: "Trakt",
                    detail: store.tr("مربوط — مزامنة تلقائية: التقدّم والمشاهدة يتزامنون مع Infuse عبر Trakt بدون تدخل منك",
                                     "Connected — automatic sync: progress and watched history sync with Infuse via Trakt, no action needed"))
                Button(store.tr("قطع ربط Trakt", "Disconnect Trakt"),
                       role: .destructive) {
                    trakt.disconnect()
                }
            } else {
                HStack(spacing: 24) {
                    TextField(store.tr("Trakt Client ID", "Trakt Client ID"),
                              text: $traktClientIDInput)
                        .frame(width: 620)
                    SecureField(store.tr("Trakt Client Secret",
                                         "Trakt Client Secret"),
                                text: $traktClientSecretInput)
                        .frame(width: 620)
                }
                HStack(spacing: 24) {
                    Button(store.tr("حفظ بيانات Trakt في Keychain",
                                    "Save Trakt credentials to Keychain")) {
                        trakt.saveCredentials(
                            clientID: traktClientIDInput,
                            clientSecret: traktClientSecretInput)
                        traktClientIDInput = ""
                        traktClientSecretInput = ""
                        statusMessage = store.tr(
                            "تم حفظ بيانات Trakt بأمان في Keychain",
                            "Trakt credentials saved securely in the Keychain")
                    }
                    Button(store.tr("ربط Trakt", "Connect Trakt")) {
                        Task { await trakt.beginConnect() }
                    }
                    .disabled(trakt.isConnecting)
                    Text(trakt.hasCredentials
                         ? store.tr("بيانات التطبيق محفوظة", "App credentials saved")
                         : store.tr("لا توجد بيانات تطبيق بعد",
                                    "No app credentials yet"))
                        .foregroundColor(store.palette.secondaryText)
                }
                if let userCode = trakt.userCode {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(store.tr(
                            "افتح \(trakt.verificationURL ?? "trakt.tv/activate") على جوالك وأدخل الرمز:",
                            "Open \(trakt.verificationURL ?? "trakt.tv/activate") on your phone and enter the code:"))
                            .foregroundColor(store.palette.primaryText)
                        Text(userCode)
                            .font(.system(size: 64, weight: .bold,
                                          design: .monospaced))
                            .foregroundColor(store.palette.accent)
                        Button(store.tr("إلغاء الربط", "Cancel")) {
                            trakt.cancelConnect()
                        }
                    }
                }
            }
            if let traktError = trakt.lastError {
                Text(traktError)
                    .foregroundColor(.red)
            }
            if let skippedNote = trakt.skippedNote {
                Text(skippedNote)
                    .foregroundColor(store.palette.secondaryText)
            }

            row("إرسال تقدّم التشغيل إلى Trakt", "Scrobble playback to Trakt") {
                Toggle("", isOn: bind(\.traktScrobbleEnabled)).labelsHidden()
            }
            row("سحب التقدّم والمشاهدة من Trakt", "Pull progress & watched from Trakt") {
                Toggle("", isOn: bind(\.traktPullEnabled)).labelsHidden()
            }
            row("دفع «علّم كمشاهَد» إلى Trakt", "Push watched marks to Trakt") {
                Toggle("", isOn: bind(\.traktPushWatchedEnabled)).labelsHidden()
            }

            row("مزامنة TMDB", "TMDB Sync") {
                Toggle("", isOn: bind(\.tmdbSyncEnabled)).labelsHidden()
            }
            HStack(spacing: 24) {
                SecureField(store.tr("رمز TMDB", "TMDB token"), text: $tmdbTokenInput)
                    .frame(width: 620)
                Button(store.tr("حفظ في Keychain", "Save to Keychain")) {
                    KeychainStore.save(tmdbTokenInput, for: KeychainStore.Keys.tmdbToken)
                    tmdbTokenInput = ""
                    statusMessage = store.tr("تم حفظ رمز TMDB", "TMDB token saved")
                }
                Text(SyncService.hasTMDBToken()
                     ? store.tr("رمز محفوظ", "Token saved")
                     : store.tr("لا يوجد رمز", "No token"))
                    .foregroundColor(store.palette.secondaryText)
            }

            Text(store.tr(
                "مزامنة TMDB وStremio وNuvio تجي في تحديث لاحق؛ رموزها تنحفظ الآن بأمان في Keychain فقط. بيانات Trakt ورموزه في Keychain فقط بعد، ما تنحفظ في الكود ولا الإعدادات المصدّرة.",
                "TMDB, Stremio and Nuvio sync arrive in a later update; their tokens are stored securely in the Keychain only. Trakt credentials and tokens also live only in the Keychain — never in code or exported settings."))
                .foregroundColor(store.palette.secondaryText)
        }
        .padding(36)
        .background(store.palette.surface)
        .cornerRadius(24)
        .overlay(
            RoundedRectangle(cornerRadius: 24)
                .stroke(store.palette.accent.opacity(0.45), lineWidth: 2))
    }

    private func syncStatusRow(title: String, detail: String) -> some View {
        HStack(spacing: 24) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundColor(store.palette.accent)
                .font(.system(size: 28))
            Text(title)
                .font(.system(size: 28, weight: .semibold))
                .foregroundColor(store.palette.primaryText)
                .frame(width: 300, alignment: .leading)
            Text(detail)
                .foregroundColor(store.palette.secondaryText)
            Spacer()
        }
    }

    // MARK: About & open-source licenses


    // MARK: Streams, ratings, trailer, PIN & kids, notifications

    private var extrasSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("الروابط والتقييمات والإعلان",
                         "Streams, Ratings & Trailer")

            row("ترتيب الروابط الافتراضي", "Default Stream Sort") {
                Picker("", selection: bind(\.streamSortOrder)) {
                    Text(store.tr("ذكي (حسب تفضيلاتي)", "Smart"))
                        .tag(StreamSortOrder.smart)
                    Text(store.tr("الجودة", "Quality"))
                        .tag(StreamSortOrder.quality)
                    Text(store.tr("الحجم", "Size"))
                        .tag(StreamSortOrder.size)
                    Text(store.tr("ترتيب الإضافات", "Add-on Order"))
                        .tag(StreamSortOrder.addonOrder)
                }
                .labelsHidden()
            }
            row("تفضيل الريمكس", "Prefer Remux") {
                Toggle("", isOn: bind(\.preferRemuxStreams))
                    .labelsHidden()
            }
            row("تفضيل Dolby Vision", "Prefer Dolby Vision") {
                Toggle("", isOn: bind(\.preferDolbyVision))
                    .labelsHidden()
            }
            row("أقصى حجم رابط", "Max Stream Size") {
                Picker("", selection: bind(\.maxStreamSizeGB)) {
                    Text(store.tr("بدون حد", "Unlimited")).tag(0.0)
                    Text("20 GB").tag(20.0)
                    Text("40 GB").tag(40.0)
                    Text("60 GB").tag(60.0)
                    Text("90 GB").tag(90.0)
                }
                .labelsHidden()
            }
            Text(store.tr(
                "زر «تشغيل ذكي» في صفحة التفاصيل يختار أفضل رابط حسب هذه التفضيلات ولغة الصوت والجودة المفضلة، ويعرض شارات توضح سبب الاختيار.",
                "Smart Play on the detail page picks the best stream by these preferences plus preferred audio language and quality, with badges explaining the pick."))
                .foregroundColor(store.palette.secondaryText)

            row("إزاحة الترجمة الافتراضية", "Default Subtitle Offset") {
                offsetPicker(bind(\.subtitleOffsetMs))
            }
            row("إزاحة الصوت الافتراضية", "Default Audio Offset") {
                offsetPicker(bind(\.audioOffsetMs))
            }
            Text(store.tr(
                "الإزاحة لكل عنوان تُضبط من أدوات المشغّل وتُحفظ له. إزاحة الصوت والترجمة المدمجة تشتغل في مشغّل الريمكس؛ المشغّل السريع (Apple) ما يدعم تأخير الصوت.",
                "Per-title offsets are set in the player tools and saved per title. Audio and embedded-subtitle offsets work in the remux player; the fast Apple player cannot delay audio."))
                .foregroundColor(store.palette.secondaryText)

            row("إظهار إحصائيات التشغيل", "Playback Stats Overlay") {
                Toggle("", isOn: bind(\.showPlaybackStats))
                    .labelsHidden()
            }
            row("سرعة التشغيل الافتراضية", "Default Playback Speed") {
                Picker("", selection: bind(\.defaultPlaybackSpeed)) {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0],
                            id: \.self) { speed in
                        Text(String(format: "%.2gx", speed)).tag(speed)
                    }
                }
                .labelsHidden()
            }
            row("تشغيل الإعلان تلقائيًا عند التركيز",
                "Autoplay Trailer on Focus") {
                Toggle("", isOn: bind(\.trailerAutoplayOnFocus))
                    .labelsHidden()
            }
            Text(store.tr(
                "عند وقوف المؤشر على بلاطة الكاميرا «الإعلان» في صفحة التفاصيل يشتغل الإعلان صامتًا داخل الخلفية، والضغط عليه يشغّله بملء الشاشة مع الصوت. الإعلانات المتوفرة على يوتيوب فقط ما تشتغل داخل التطبيق.",
                "Focusing the camera Trailer tile on the detail page plays a muted inline preview; selecting it plays fullscreen with sound. YouTube-only trailers cannot play in-app."))
                .foregroundColor(store.palette.secondaryText)

            sectionTitle("وضع السينما وتخطي المقدمة والملخص والنهاية",
                         "Cinema Mode & Skip Intro/Recap/Outro")
            row("وضع السينما عند التشغيل", "Cinema Mode on Playback") {
                Toggle("", isOn: bind(\.cinemaModeEnabled))
                    .labelsHidden()
            }
            Text(store.tr(
                "بافر عميق، إخفاء الساعة والإحصائيات أثناء التشغيل، وواجهة خافتة — وكل شي يرجع مثل ما كان بعد الخروج. تقدر تبدّله أيضًا من أدوات المشغّل.",
                "Deep buffer, clock/stats hidden during playback, dimmed chrome — everything restores after. Also toggleable in player tools."))
                .foregroundColor(store.palette.secondaryText)
            row("تخطي المقدمة", "Skip Intro") {
                Toggle("", isOn: bind(\.skipIntroEnabled))
                    .labelsHidden()
            }
            row("وضع تخطي المقدمة", "Skip Intro Mode") {
                Picker("", selection: bind(\.skipIntroMode)) {
                    Text(store.tr("يدوي (زر)", "Manual (button)"))
                        .tag(SkipSegmentMode.manual)
                    Text(store.tr("تلقائي", "Automatic"))
                        .tag(SkipSegmentMode.automatic)
                }
                .labelsHidden()
                .disabled(!store.settings.skipIntroEnabled)
            }
            row("تخطي الملخص", "Skip Recap") {
                Toggle("", isOn: bind(\.skipRecapEnabled))
                    .labelsHidden()
            }
            row("وضع تخطي الملخص", "Skip Recap Mode") {
                Picker("", selection: bind(\.skipRecapMode)) {
                    Text(store.tr("يدوي (زر)", "Manual (button)"))
                        .tag(SkipSegmentMode.manual)
                    Text(store.tr("تلقائي", "Automatic"))
                        .tag(SkipSegmentMode.automatic)
                }
                .labelsHidden()
                .disabled(!store.settings.skipRecapEnabled)
            }
            row("تخطي النهاية", "Skip Outro") {
                Toggle("", isOn: bind(\.skipOutroEnabled))
                    .labelsHidden()
            }
            row("وضع تخطي النهاية", "Skip Outro Mode") {
                Picker("", selection: bind(\.skipOutroMode)) {
                    Text(store.tr("يدوي (زر)", "Manual (button)"))
                        .tag(SkipSegmentMode.manual)
                    Text(store.tr("تلقائي", "Automatic"))
                        .tag(SkipSegmentMode.automatic)
                }
                .labelsHidden()
                .disabled(!store.settings.skipOutroEnabled)
            }
            row("تعلم مواضع التخطي لكل مسلسل", "Learn Skip Positions") {
                Toggle("", isOn: bind(\.smartSkipEnabled))
                    .labelsHidden()
            }
            Text(store.tr(
                "الأزرار تظهر داخل المشغّل: «تخطي الملخص» في أول الحلقة، «تخطي المقدمة» بعدها، و«تخطي النهاية» قرب الختام وتنقلك للحلقة التالية إذا وجدت. المواضع تُكتشف أولًا من فصول/علامات الملف إن وجدت، ثم من مواضع تعلّمها ومضة من تخطياتك لكل مسلسل، وإلا أزرار افتراضية (ملخص أول ٩٠ ثانية، مقدمة مبكرًا، نهاية آخر دقيقتين). الوضع التلقائي يطبق فقط المواضع المكتشفة أو المتعلمة، ما يخمّن.",
                "In-player buttons: Skip Recap at the start, Skip Intro after it, Skip Outro near the credits (jumps to the next episode when available). Positions come first from stream chapter/metadata markers, then per-show timings Wamda learns from your skips, else default buttons (recap first ~90s, intro early, outro last ~2 min). Automatic mode only applies detected/learned positions — it never guesses."))
                .foregroundColor(store.palette.secondaryText)

            sectionTitle("فلاتر التشغيل التلقائي",
                         "Auto-Play Quality Filters")
            row("أقل جودة", "Minimum Quality") {
                Picker("", selection: bind(\.autoMinQualityRank)) {
                    Text(store.tr("بدون حد", "No minimum")).tag(0)
                    Text("720p").tag(2)
                    Text("1080p").tag(3)
                    Text("4K").tag(4)
                }
                .labelsHidden()
            }
            row("أقصى جودة", "Maximum Quality") {
                Picker("", selection: bind(\.autoMaxQualityRank)) {
                    Text("720p").tag(2)
                    Text("1080p").tag(3)
                    Text("4K").tag(4)
                }
                .labelsHidden()
            }
            row("ريمكس 4K فقط", "Only 4K Remux") {
                Toggle("", isOn: bind(\.autoOnly4KRemux))
                    .labelsHidden()
            }
            row("استبعاد الجودة الرديئة (CAM/TS/SD)",
                "Exclude Low Quality (CAM/TS/SD)") {
                Toggle("", isOn: bind(\.autoExcludeLowQuality))
                    .labelsHidden()
            }
            row("نوع HDR المفضل", "Preferred HDR") {
                Picker("", selection: bind(\.autoPreferredHDR)) {
                    Text(store.tr("أي نوع", "Any"))
                        .tag(AutoHDRPreference.any)
                    Text("Dolby Vision")
                        .tag(AutoHDRPreference.dolbyVision)
                    Text("HDR10").tag(AutoHDRPreference.hdr10)
                    Text("HDR10+").tag(AutoHDRPreference.hdr10Plus)
                    Text("SDR").tag(AutoHDRPreference.sdr)
                }
                .labelsHidden()
            }
            Text(store.tr(
                "هذه الفلاتر تحكم زر التشغيل الذكي فقط، مع أقصى حجم رابط فوق. إذا ما طابق أي رابط، يشرح لك التطبيق وتقدر تختار يدويًا من القائمة دائمًا. قياس السرعة موجود في صفحة التفاصيل ويسحب عيّنة من رابط عندك بدون خدمة خارجية.",
                "These filters govern Smart Play only, together with max stream size above. If nothing matches, the app explains and manual choice always remains. The speed test lives on the detail page and samples your own stream, no external service."))
                .foregroundColor(store.palette.secondaryText)

            sectionTitle("مصادر التقييم", "Rating Sources")
            row("IMDb", "IMDb") {
                Toggle("", isOn: bind(\.showIMDbRating)).labelsHidden()
            }
            row("Rotten Tomatoes", "Rotten Tomatoes") {
                Toggle("", isOn: bind(\.showRottenTomatoesRating))
                    .labelsHidden()
            }
            row("Metacritic", "Metacritic") {
                Toggle("", isOn: bind(\.showMetacriticRating))
                    .labelsHidden()
            }
            row("Trakt", "Trakt") {
                Toggle("", isOn: bind(\.showTraktRating)).labelsHidden()
            }
            row("TMDB", "TMDB") {
                Toggle("", isOn: bind(\.showTMDBRating)).labelsHidden()
            }
            HStack(spacing: 24) {
                SecureField(store.tr("مفتاح OMDb API",
                                     "OMDb API key"),
                            text: $omdbKeyInput)
                    .frame(width: 620)
                Button(store.tr("حفظ في Keychain",
                                "Save to Keychain")) {
                    KeychainStore.save(
                        omdbKeyInput,
                        for: KeychainStore.Keys.omdbAPIKey)
                    omdbKeyInput = ""
                    statusMessage = store.tr(
                        "تم حفظ مفتاح OMDb",
                        "OMDb key saved")
                }
                Text(KeychainStore.load(
                        KeychainStore.Keys.omdbAPIKey) != nil
                     ? store.tr("مفتاح محفوظ", "Key saved")
                     : store.tr("لا يوجد مفتاح", "No key"))
                    .foregroundColor(store.palette.secondaryText)
            }
            Text(store.tr(
                "التقييمات تظهر في صفحة التفاصيل فوق القصة. IMDb من بيانات الإضافة، وTrakt عند ربط الحساب، وTMDB برمزك المحفوظ في قسم المزامنة، وRotten Tomatoes وMetacritic عبر OMDb: سوِّ مفتاحًا مجانيًا من omdbapi.com والصقه هنا — يُحفظ في Keychain فقط وما في أي مفتاح مدمج بالتطبيق. المصدر بدون بيانات يختفي.",
                "Ratings show on the detail page above the synopsis. IMDb from add-on meta, Trakt when connected, TMDB with your token from the Sync section, Rotten Tomatoes and Metacritic via OMDb: create a free key at omdbapi.com and paste it here — stored in Keychain only, no embedded key. Sources with no data are hidden."))
                .foregroundColor(store.palette.secondaryText)

            sectionTitle("قائمتي والتنبيهات", "My List & Notifications")
            row("مزامنة قائمتي مع Trakt",
                "Sync My List with Trakt") {
                Toggle("", isOn: bind(\.traktWatchlistEnabled))
                    .labelsHidden()
            }
            row("تنبيهات الحلقات الجديدة",
                "New Episode Notifications") {
                Toggle("", isOn: Binding(
                    get: { store.settings
                        .episodeNotificationsEnabled },
                    set: { enabled in
                        store.settings
                            .episodeNotificationsEnabled = enabled
                        if enabled {
                            Task {
                                let granted = await CalendarService
                                    .requestPermission()
                                if !granted {
                                    store.settings
                                        .episodeNotificationsEnabled
                                        = false
                                    statusMessage = store.tr(
                                        "إذن التنبيهات مرفوض من نظام tvOS",
                                        "Notification permission denied by tvOS")
                                }
                            }
                        }
                    })).labelsHidden()
            }
            Text(store.tr(
                "قائمتي موحّدة: ما تضيفه هنا أو من البوستر بالضغط المطول يتزامن تلقائيًا مع قائمة Trakt ويظهر في Infuse. التنبيهات محلية وتُطلب إذنها فقط عند التفعيل؛ قسم «تقويم» يعرض حلقات ١٤ يومًا القادمة.",
                "My List is unified: additions here or by long-pressing a poster sync automatically with your Trakt watchlist and appear in Infuse. Notifications are local and permission is requested only when enabled; the Calendar section lists the next 14 days."))
                .foregroundColor(store.palette.secondaryText)

            sectionTitle("الرقم السري ووضع الأطفال",
                         "PIN & Kids Mode")
            HStack(spacing: 24) {
                SecureField(store.tr("رقم سري من ٤ أرقام للملف الحالي",
                                     "4-digit PIN for current profile"),
                            text: $pinInput)
                    .frame(width: 620)
                Button(store.tr("تعيين الرقم السري", "Set PIN")) {
                    if ProfileSecurity.setPIN(
                        pinInput,
                        profileID: store.activeProfileID) {
                        pinInput = ""
                        statusMessage = store.tr(
                            "تم تعيين الرقم السري",
                            "PIN set")
                    } else {
                        statusMessage = store.tr(
                            "الرقم السري لازم يكون ٤ أرقام بالضبط",
                            "PIN must be exactly 4 digits")
                    }
                }
                if ProfileSecurity.hasPIN(
                    profileID: store.activeProfileID) {
                    Button(store.tr("إزالة الرقم السري",
                                    "Remove PIN"),
                           role: .destructive) {
                        ProfileSecurity.removePIN(
                            profileID: store.activeProfileID)
                        statusMessage = store.tr(
                            "تمت إزالة الرقم السري",
                            "PIN removed")
                    }
                }
            }
            row("ملف أطفال", "Kids Profile") {
                Toggle("", isOn: Binding(
                    get: { store.activeProfile.isKidsProfile },
                    set: { store.setKidsProfile(
                        profileID: store.activeProfileID,
                        isKids: $0) })).labelsHidden()
            }
            row("أقصى تصنيف عمري للأطفال",
                "Kids Max Certification") {
                Picker("", selection: bind(\.kidsMaxCertification)) {
                    Text("G").tag(KidsMaxCertification.g)
                    Text("PG").tag(KidsMaxCertification.pg)
                    Text("PG-13").tag(KidsMaxCertification.pg13)
                    Text("R").tag(KidsMaxCertification.r)
                }
                .labelsHidden()
            }
            Text(store.tr(
                "الرقم السري يُحفظ مشفّرًا (hash) في Keychain. ملف الأطفال: الخروج منه وفتح الإعدادات يحتاجان رقمًا سريًا من ملف غير أطفال، والعناوين ذات التصنيف العمري المعروف فوق الحد تُخفى (التصنيف غير المعروف يبقى ظاهرًا لأن أغلب الإضافات ما توفره). عيّن الرقم السري على ملفك أنت أولًا قبل تفعيل ملف الأطفال.",
                "The PIN is stored hashed in the Keychain. Kids profile: leaving it and opening Settings require a PIN from a non-kids profile, and titles with a known certification above the limit are hidden (unknown certification stays visible — most add-ons omit it). Set a PIN on your own profile before enabling a kids profile."))
                .foregroundColor(store.palette.secondaryText)
        }
    }

    private func offsetPicker(_ binding: Binding<Int>) -> some View {
        Picker("", selection: binding) {
            ForEach([-2000, -1000, -500, -250, -100, -50, 0,
                     50, 100, 250, 500, 1000, 2000], id: \.self) { ms in
                Text(ms == 0
                     ? store.tr("بدون إزاحة", "None")
                     : "\(ms) ms").tag(ms)
            }
        }
        .labelsHidden()
    }

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("حول والمصادر المفتوحة", "About & Open Source")
            Text(store.tr(
                "مشغّل الريمكس مبني على AetherEngine 7.84.0 (LGPL-3.0 مع استثناء متاجر التطبيقات): https://github.com/superuser404notfound/AetherEngine/releases/tag/7.84.0 — وFFmpeg (LGPL-2.1+) كأطر ديناميكية من FFmpegBuild، وlibdovi (MIT) © quietvoid، وAnime4K (MIT) © bloc97. التفاصيل الكاملة في ملف LICENSES.md مع المشروع.",
                "The remux player is built on AetherEngine 7.84.0 (LGPL-3.0 with App Store exception): https://github.com/superuser404notfound/AetherEngine/releases/tag/7.84.0 — FFmpeg (LGPL-2.1+) as dynamic frameworks from FFmpegBuild, libdovi (MIT) © quietvoid, Anime4K (MIT) © bloc97. Full details in LICENSES.md with the project."))
                .foregroundColor(store.palette.secondaryText)
                .font(.system(size: 24))
        }
    }

    // MARK: Import / export

    private var importExportSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("استيراد وتصدير الإعدادات", "Settings Import / Export")

            HStack(spacing: 24) {
                Button(store.tr("تصدير JSON", "Export JSON")) {
                    exportedJSON = store.exportSettingsJSON()
                    store.exportSettingsToFile()
                    statusMessage = store.tr(
                        "تم التصدير إلى wamda-settings.json",
                        "Exported to wamda-settings.json")
                }
                Button(store.tr("استيراد من الملف", "Import from File")) {
                    do {
                        try store.importSettingsFromFile()
                        statusMessage = store.tr("تم استيراد الإعدادات",
                                                 "Settings imported")
                    } catch {
                        statusMessage = store.tr(
                            "ما لقينا ملف إعدادات صالح للاستيراد",
                            "No valid settings file found to import")
                    }
                }
            }

            if let exportedJSON {
                Text(exportedJSON)
                    .font(.system(size: 20, design: .monospaced))
                    .foregroundColor(store.palette.secondaryText)
                    .padding(24)
                    .background(store.palette.surface)
                    .cornerRadius(16)
            }
        }
    }
}


/// Settings sections for the two-pane layout.
enum SettingsSection: String, CaseIterable, Identifiable {
    // Origin-like order: profiles, sync, accounts, add-ons first,
    // then appearance/layout/home/detail/playback customization.
    case profiles, sync, accounts, addons, appearance, layout,
         home, detail, playback, extras, importExport, about
    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .profiles: return "person.crop.circle.fill"
        case .appearance: return "paintpalette.fill"
        case .layout: return "rectangle.grid.2x2.fill"
        case .home: return "house.fill"
        case .detail: return "captions.bubble.fill"
        case .playback: return "play.rectangle.fill"
        case .extras: return "sparkles"
        case .sync: return "arrow.triangle.2.circlepath"
        case .accounts: return "person.badge.key.fill"
        case .addons: return "puzzlepiece.extension.fill"
        case .importExport: return "square.and.arrow.up.on.square.fill"
        case .about: return "info.circle.fill"
        }
    }

    @MainActor
    func title(_ store: AppStore) -> String {
        switch self {
        case .profiles: return store.tr("الملفات الشخصية", "Profiles")
        case .appearance: return store.tr("المظهر واللغة", "Appearance")
        case .layout: return store.tr("التخطيط والملصقات", "Layout")
        case .home: return store.tr("الصفحة الرئيسية", "Home Screen")
        case .detail: return store.tr("التفاصيل والترجمة", "Detail & Subtitles")
        case .playback: return store.tr("التشغيل", "Playback")
        case .extras: return store.tr("إضافات مميزة", "Extras")
        case .sync: return store.tr("المزامنة", "Sync")
        case .accounts: return store.tr("الحسابات", "Accounts")
        case .addons: return store.tr("الإضافات", "Add-ons")
        case .importExport: return store.tr("استيراد / تصدير", "Import / Export")
        case .about: return store.tr("حول", "About")
        }
    }
}

/// Side-list row with tvOS focus scale + accent glow.
struct SettingsSectionLabel: View {
    @Environment(\.isFocused) private var isFocused
    let symbol: String
    let title: String
    let isSelected: Bool
    let accent: Color
    let textColor: Color

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 26))
                .frame(width: 42)
            Text(title)
                .font(.system(size: 29,
                              weight: isSelected || isFocused
                                  ? .bold : .medium))
            Spacer(minLength: 0)
            if isSelected {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 20, weight: .bold))
                    .opacity(0.8)
            }
        }
        .foregroundColor(isFocused ? .black
                         : (isSelected ? accent : textColor))
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(isFocused ? accent
                      : (isSelected ? accent.opacity(0.16)
                         : Color.clear)))
        .shadow(color: isFocused ? accent.opacity(0.55) : .clear,
                radius: 18, y: 4)
        .scaleEffect(isFocused ? 1.03 : 1.0)
        .animation(.easeOut(duration: 0.18), value: isFocused)
    }
}
