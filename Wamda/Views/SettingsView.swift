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
    @ObservedObject private var trakt =
        MainActor.assumeIsolated { TraktService.shared }
    @State private var tmdbTokenInput = ""
    @State private var statusMessage: String?
    @State private var stremioEmailInput = ""
    @State private var stremioPasswordInput = ""
    @State private var isStremioBusy = false
    @State private var accountRefreshTick = 0
    @State private var realDebridKeyInput = ""
    @State private var torBoxKeyInput = ""
    @State private var debridStatus: [String: String] = [:]
    @State private var debridBusyProvider: DebridProvider?
    @State private var activePopup: SettingsPopup?
    @State private var exportStatus: String?
    @State private var isImportingAddon = false
    @State private var pinInput = ""
    @State private var omdbKeyInput = ""
    @State private var ratingTMDBInput = ""
    /// Forces rating-service status rows to re-read the Keychain
    /// after a save/remove (Keychain is not observable).
    @State private var ratingStatusTick = 0
    @State private var ratingTestText: [String: String] = [:]
    @State private var ratingTesting: String?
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

    @MainActor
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
    @MainActor
    private var settingsScroll: some View {
        HStack(alignment: .top, spacing: 0) {
            sectionList
            Divider()
                .background(Color.white.opacity(0.08))
            sectionContent
        }
        .sheet(item: $activePopup) { popup in
            popupView(popup)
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

    @MainActor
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

    @MainActor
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

    @MainActor
    private func bind<T>(_ keyPath: WritableKeyPath<CustomizationSettings, T>) -> Binding<T> {
        // Binding get/set are nonisolated closures, but SwiftUI only
        // ever calls them on the main thread; assumeIsolated keeps
        // this valid under Swift 6 concurrency checking.
        Binding(
            get: { MainActor.assumeIsolated { store.settings[keyPath: keyPath] } },
            set: { newValue in
                MainActor.assumeIsolated {
                    store.settings[keyPath: keyPath] = newValue
                }
            }
        )
    }

    /// Trailer preview delay (off / 1 / 3 / 5 s, default 3).
    /// Keeps the two legacy bools in sync so older builds reading
    /// the same save still honor an "off" choice.
    @MainActor
    private var trailerPreviewDelayBinding: Binding<TrailerPreviewDelay> {
        Binding(
            get: { MainActor.assumeIsolated { store.settings.trailerPreviewDelay } },
            set: { delay in
                MainActor.assumeIsolated {
                    store.settings.trailerPreviewDelay = delay
                    store.settings.trailerAutoplayOnFocus = delay != .off
                    store.settings.posterFocusPreviewEnabled = delay != .off
                }
            }
        )
    }

    @MainActor
    private var trailerPreviewDelayPicker: some View {
        Picker("", selection: trailerPreviewDelayBinding) {
            ForEach(TrailerPreviewDelay.allCases) { delay in
                Text(store.tr(delay.labelArabic,
                              delay.labelEnglish)).tag(delay)
            }
        }
        .labelsHidden()
    }

    @MainActor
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

    @MainActor
    private func row<Content: View>(_ arabic: String, _ english: String,
                                    description: (String, String)? = nil,
                                    @ViewBuilder content: @MainActor () -> Content) -> some View {
        HStack(alignment: .top, spacing: 32) {
            VStack(alignment: .leading, spacing: 6) {
                Text(store.tr(arabic, english))
                    .font(.system(size: 28, weight: .medium))
                    .foregroundColor(store.palette.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if let description {
                    Text(store.tr(description.0, description.1))
                        .font(.system(size: 23))
                        .foregroundColor(store.palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minWidth: 420, maxWidth: 620, alignment: .leading)
            content()
            Spacer(minLength: 0)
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

    /// Description paragraph that always wraps fully (no clipping).
    @MainActor
    private func note(_ arabic: String, _ english: String) -> some View {
        Text(store.tr(arabic, english))
            .foregroundColor(store.palette.secondaryText)
            .font(.system(size: 25))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @MainActor
    private func subheader(_ arabic: String, _ english: String) -> some View {
        Text(store.tr(arabic, english))
            .font(.system(size: 32, weight: .bold))
            .foregroundColor(store.palette.primaryText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 10)
    }

    /// Row whose value button opens a small popup with the choices
    /// (instead of an inline expanding picker).
    @MainActor
    private func popupRow(_ arabic: String, _ english: String,
                          value: String,
                          description: (String, String)? = nil,
                          popup: SettingsPopup) -> some View {
        row(arabic, english, description: description) {
            Button {
                activePopup = popup
            } label: {
                HStack(spacing: 14) {
                    Text(value)
                        .font(.system(size: 27, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 20, weight: .bold))
                }
                .foregroundColor(store.palette.primaryText)
                .padding(.horizontal, 26)
                .padding(.vertical, 16)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16,
                                             style: .continuous)
                                .stroke(store.palette.accent.opacity(0.5),
                                        lineWidth: 2)))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Profiles

    @MainActor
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

    @MainActor
    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Group chunks: ViewBuilder buildBlock caps at 10
            // children; grouping also bounds type-check time.
            Group {
            sectionTitle("المظهر واللغة", "Appearance & Language")

            row("لغة الواجهة", "UI Language") {
                Picker("", selection: bind(\.language)) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.label).tag(language)
                    }
                }
                .labelsHidden()
            }

            subheader("الثيم — لكل ثيم شخصيته", "Theme — each has its own character")
            note("الثيمات تختلف في الخلفية وحواف البطاقات وحركة المؤشر، مو بس اللون. اضغط أي معاينة لتطبيقها فورًا.",
                 "Themes differ in background, card corners and cursor motion — not just colour. Select a preview to apply it instantly.")
            HStack(alignment: .top, spacing: 24) {
                ForEach(AppTheme.allCases) { theme in
                    themePreviewCard(theme)
                }
            }
            row("أسود إضافي لشاشات OLED", "OLED Extra Black",
                description: ("خلفية سوداء حقيقية تطفئ بكسلات OLED فوق أي ثيم. الكثافة الكاملة = أسود تام.",
                              "True-black background that turns OLED pixels off, on top of any theme. Full intensity = pure black.")) {
                Toggle("", isOn: bind(\.oledExtraBlack)).labelsHidden()
            }
            if store.settings.oledExtraBlack {
                popupRow("كثافة الأسود", "Black Intensity",
                         value: oledIntensityLabel,
                         popup: .oledIntensity)
            }
            }
            Group {
            popupRow("شريط التنقل", "Navigation Bar",
                     value: navigationLabel(store.settings.navigationStyle),
                     description: ("جانبي على الطرف، أو شريط أفقي أعلى الشاشة، أو بدون شريط.",
                                   "Sidebar at the edge, a horizontal top bar, or no bar."),
                     popup: .navigation)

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

            note("لون التمييز يغيّر لون المؤشر وحلقته فقط — لون النص تحت المؤشر يبقى مثل ما هو.",
                 "The accent colour changes only the cursor and its ring — text under the cursor keeps its colour.")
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

            popupRow("خط الواجهة", "UI Font",
                     value: store.settings.fontChoice.label,
                     description: ("خطوط حقيقية من نظام tvOS، العربية أولًا. تظهر معاينة قبل التأكيد.",
                                   "Real tvOS fonts, Arabic-capable first. A preview shows before you confirm."),
                     popup: .uiFont)

            row("إظهار الساعة", "Show Clock") {
                Toggle("", isOn: bind(\.showClock)).labelsHidden()
            }
            }
            Group {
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
            }
            Group {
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
            row("حجم النص", "Text Size",
                description: ("من ٣٠٪ إلى ٢٠٠٪. حرّك المؤشر على + أو − واضغط لتكبير النص أو تصغيره، والمعاينة تحت تتغير مباشرة.",
                              "30% to 200%. Focus + or − and press to resize; the preview below updates live.")) {
                HStack(spacing: 20) {
                    Button {
                        setTextSizePercent(store.settings.textSizePercent - 10)
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 30, weight: .bold))
                            .frame(width: 76, height: 64)
                    }
                    .disabled(store.settings.textSizePercent <= 30)
                    Text("\(store.settings.textSizePercent)٪")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundColor(store.palette.primaryText)
                        .frame(width: 130)
                    Button {
                        setTextSizePercent(store.settings.textSizePercent + 10)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 30, weight: .bold))
                            .frame(width: 76, height: 64)
                    }
                    .disabled(store.settings.textSizePercent >= 200)
                    Button(store.tr("إعادة ١٠٠٪", "Reset 100%")) {
                        setTextSizePercent(100)
                    }
                }
            }
            Text(store.tr("معاينة: Wamda — أفلام ومسلسلات من إضافاتك",
                          "Preview: Wamda — movies & shows from your add-ons"))
                .font(store.settings.fontChoice.font(
                    size: 34 * store.settings.textScale, weight: .semibold))
                .foregroundColor(store.palette.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Layout & posters

    @MainActor
    private var layoutSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Group chunks: ViewBuilder buildBlock caps at 10
            // children; grouping also bounds type-check time.
            Group {
            sectionTitle("التخطيط والملصقات", "Layout & Posters")

            note("اضغط أي خيار وتفتح نافذة صغيرة بالاختيارات — بدون تمدد داخل الصفحة.",
                 "Select any option and a small popup opens with the choices — nothing expands inline.")
            popupRow("شريط التنقل", "Navigation Bar",
                     value: navigationLabel(store.settings.navigationStyle),
                     description: ("جانبي، أو أفقي أعلى الشاشة، أو بدون شريط.",
                                   "Sidebar, horizontal top bar, or none."),
                     popup: .navigation)
            popupRow("شكل الملصق", "Poster Shape",
                     value: store.settings.posterShape == .portrait
                         ? store.tr("عمودي", "Portrait")
                         : store.tr("أفقي", "Landscape"),
                     popup: .posterShape)
            popupRow("حجم الملصق", "Poster Size",
                     value: posterSizeLabel(store.settings.posterSize),
                     popup: .posterSize)
            popupRow("جودة البوسترات", "Poster Quality",
                     value: posterQualityLabel(store.settings.posterQuality),
                     popup: .posterQuality)
            row("أقصى جودة في صفحة التفاصيل",
                "Max Quality on Detail Page",
                description: ("الخلفية والبوستر وصور الحلقات تُطلب بأكبر نسخة متوفرة (TMDB original) وتُفك بحجم الشاشة. مفعّل افتراضيًا.",
                              "Backdrop, poster and episode stills request the largest variant available (TMDB original), decoded at display size. On by default.")) {
                Toggle("", isOn: bind(\.detailArtworkMaxQuality))
                    .labelsHidden()
            }
            }
            Group {
            row("إظهار اسم المحتوى تحت البوستر", "Show Title Under Poster",
                description: ("مغلق افتراضيًا لبوسترات نظيفة. فعّله إذا تبي اسم الفيلم أو المسلسل مكتوبًا تحت كل بوستر.",
                              "Off by default for clean posters. Turn on to show each title under its poster.")) {
                Toggle("", isOn: bind(\.showPosterTitle)).labelsHidden()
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
    }

    // MARK: Home rows

    @MainActor
    private var homeSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("الصفحة الرئيسية", "Home Screen")

            row("البانر الرئيسي", "Hero Banner") {
                Toggle("", isOn: bind(\.showHeroBanner)).labelsHidden()
            }
            row("معاينة الإعلان عند التركيز على البوستر",
                "Poster Focus Trailer Preview",
                description: ("إذا وقف المؤشر على بوستر أو البانر الرئيسي هذي المدة، يشتغل إعلان العمل صامتًا في البانر (روابط مباشرة فقط؛ إعلانات يوتيوب ما تشتغل داخل Wamda). يوقف أول ما يتحرك المؤشر.",
                              "When focus rests on a poster or the hero for this long, the trailer plays muted in the hero (direct streams only; YouTube trailers can't play in Wamda). It stops as soon as focus moves.")) {
                trailerPreviewDelayPicker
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
                        get: {
                            MainActor.assumeIsolated {
                                store.settings.homeRows.indices.contains(index)
                                    ? store.settings.homeRows[index].isHidden
                                    : false
                            }
                        },
                        set: { newValue in
                            MainActor.assumeIsolated {
                                guard store.settings.homeRows.indices
                                    .contains(index) else { return }
                                store.settings.homeRows[index].isHidden
                                    = newValue
                            }
                        }
                    ))
                    .frame(width: 260)
                }
            }
        }
    }

    @MainActor
    private func moveRow(from index: Int, by offset: Int) {
        let target = index + offset
        guard store.settings.homeRows.indices.contains(index),
              store.settings.homeRows.indices.contains(target) else { return }
        store.settings.homeRows.swapAt(index, target)
    }

    // MARK: Detail & subtitles

    @MainActor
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

            popupRow("خط الترجمة", "Subtitle Font",
                     value: store.settings.subtitleFontChoice.label,
                     description: ("نفس قائمة خطوط tvOS، مع معاينة سطر ترجمة عربي وإنجليزي قبل التأكيد.",
                                   "Same tvOS font list, with an Arabic + English subtitle preview before confirming."),
                     popup: .subtitleFont)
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

    @MainActor
    private var playbackSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Group chunks: ViewBuilder buildBlock caps at 10
            // children; grouping also bounds type-check time.
            Group {
            sectionTitle("المشغّل", "Player")
            note("هنا تتحكم كيف تُشغَّل الروابط: أي مشغّل، أي جودة ولغة، وكيف يتعامل التطبيق مع ملفات الريمكس الثقيلة 4K والصوت والترجمة. كل خيار مشروح تحت اسمه.",
                 "Control how streams play: which player, quality and languages, and how heavy 4K remux files, audio and subtitles are handled. Every option is explained under its name.")
            subheader("المشغّل والجودة واللغة", "Player, Quality & Language")

            row("المشغّل المفضل", "Preferred Player",
                description: ("تلقائي: Wamda تختار حسب الرابط. السريع (Apple) للروابط العادية، مشغّل الريمكس للملفات الثقيلة Dolby Vision/HDR، وInfuse مشغّل خارجي إذا مثبّت.",
                              "Auto picks per stream. Fast (Apple) for regular streams, the remux player for heavy Dolby Vision/HDR files, Infuse as external player when installed.")) {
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
                    "Infuse مثبّت على هذا الجهاز. تقدّم المشاهدة مربوط بين Wamda وInfuse عن طريق Trakt: فعّل نفس حساب Trakt في Infuse (الإعدادات ← Trakt) واربطه في قسم المزامنة تحت — المزامنة باتجاهين داخل Infuse تحتاج Infuse Pro، والمطابقة تعتمد على معرّفات IMDb/TMDB. ملاحظة: الروابط اللي تحتاج هيدرز خاصة من الإضافة ممكن ما تشتغل في Infuse. وتقدر بعد تشغّل أي رابط في Infuse من زر «تشغيل في Infuse» بصفحة التفاصيل.",
                    "Infuse is installed on this device. Progress bridges Wamda and Infuse through Trakt: enable the same Trakt account in Infuse (Settings > Trakt) and connect it in the Sync section below — two-way sync inside Infuse needs Infuse Pro, and matching depends on IMDb/TMDB ids. Note: streams needing custom add-on headers may fail in Infuse. You can also send any single stream to Infuse from the detail page.")
                 : store.tr(
                    "Infuse غير مثبّت على هذا الجهاز — ثبّته من App Store (إصدار 8.4.7 أو أحدث) عشان يشتغل خيار المشغّل الخارجي. تقدّم المشاهدة مربوط بين Wamda وInfuse عن طريق Trakt (نفس الحساب في التطبيقين؛ باتجاهين داخل Infuse تحتاج Pro). الروابط اللي تحتاج هيدرز خاصة ممكن ما تشتغل فيه.",
                    "Infuse is not installed on this device — install it from the App Store (8.4.7 or later) to use the external player. Progress bridges Wamda and Infuse through Trakt (same account in both apps; two-way inside Infuse needs Pro). Streams needing custom headers may fail there."))
                .foregroundColor(store.palette.secondaryText)

            row("بطاقة الحلقة التالية", "Next Episode Card",
                description: ("تظهر قرب نهاية الحلقة للانتقال للحلقة اللي بعدها بضغطة.",
                              "Appears near the end of an episode to jump to the next one.")) {
                Toggle("", isOn: bind(\.showNextEpisode)).labelsHidden()
            }

            row("الجودة المفضلة", "Preferred Quality",
                description: ("الجودة اللي يفضّلها التشغيل الذكي عند اختيار رابط. تلقائي = الأفضل المتوفر.",
                              "Quality Smart Play prefers when picking a stream. Auto = best available.")) {
                Picker("", selection: bind(\.preferredQuality)) {
                    ForEach(QualityPreference.allCases) { quality in
                        Text(quality.label).tag(quality)
                    }
                }
                .labelsHidden()
            }

            }
            Group {
            row("لغة الصوت المفضلة", "Preferred Audio",
                description: ("مسار الصوت اللي يُختار تلقائيًا إذا توفر بأكثر من لغة.",
                              "Audio track picked automatically when several languages exist.")) {
                languagePicker(bind(\.preferredAudioLanguage))
            }
            row("لغة الترجمة المفضلة", "Preferred Subtitles",
                description: ("لغة الترجمة اللي تُفعَّل تلقائيًا عند بدء التشغيل.",
                              "Subtitle language enabled automatically on playback.")) {
                languagePicker(bind(\.preferredSubtitleLanguage))
            }

            Text(store.tr(
                "إعدادات الريمكس 4K: ملفات ثقيلة (55–110 Mbps) مع Dolby Vision وHDR. لشاشتك LG C2: فعّل Match Content في إعدادات Apple TV (معدل الإطارات + النطاق الديناميكي) وخلِّ صيغة الإخراج 4K SDR عشان تتبدل الشاشة حسب العنوان، وفعّل HDMI Deep Color في التلفزيون.",
                "4K remux settings: heavy files (55–110 Mbps) with Dolby Vision and HDR. For your LG C2: enable Match Content on Apple TV (frame rate + dynamic range), keep output format at 4K SDR so the TV switches per title, and turn on HDMI Deep Color on the TV."))
                .foregroundColor(store.palette.secondaryText)

            subheader("ريمكس 4K والصورة", "4K Remux & Picture")
            row("حجم التخزين المؤقت (البافر)", "Buffer Size",
                description: ("كم يسبق المشغّل التحميل قبل العرض. الأكبر أثبت مع الريمكس الثقيل لكنه يستهلك مساحة وشبكة أكثر.",
                              "How far ahead the player buffers. Larger is steadier for heavy remux but uses more storage and network.")) {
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

            subheader("الصوت", "Audio")
            row("إخراج الصوت", "Audio Output",
                description: ("سماعات التلفزيون: مزج ستيريو واضح للحوار. الوضع الليلي يخفف الانفجارات. المحيطي وPCM للساوندبار أو الرسيفر.",
                              "TV speakers: clear stereo dialogue mix. Night mode tames loud peaks. Surround/PCM for a soundbar or receiver.")) {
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

            }
            Group {
            row("رفع صوت الحوار", "Dialogue Boost",
                description: ("يرفع قناة الحوار عشان الكلام يوضح على سماعات التلفزيون.",
                              "Lifts the dialogue channel so speech is clear on TV speakers.")) {
                Toggle("", isOn: bind(\.dialogueBoost)).labelsHidden()
            }
            row("توحيد مستوى الصوت", "Loudness Normalization",
                description: ("يوازن مستوى الصوت بين المشاهد الهادية والصاخبة.",
                              "Evens out volume between quiet and loud scenes.")) {
                Toggle("", isOn: bind(\.loudnessNormalization)).labelsHidden()
            }

            row("ترميز الصوت المفضل", "Preferred Audio Codec",
                description: ("إذا الملف فيه أكثر من مسار بنفس اللغة، هذا الترميز يُختار أولًا.",
                              "When a file has several tracks in the same language, this codec is picked first.")) {
                Picker("", selection: bind(\.preferredAudioCodec)) {
                    Text(store.tr("تلقائي", "Auto")).tag(AudioCodecPreference.auto)
                    Text("TrueHD").tag(AudioCodecPreference.trueHD)
                    Text("DTS / DTS-HD").tag(AudioCodecPreference.dts)
                    Text("E-AC-3").tag(AudioCodecPreference.eac3)
                }
                .labelsHidden()
            }

            subheader("الترجمة والمطابقة", "Subtitles & Matching")
            row("صيغة الترجمة المفضلة", "Preferred Subtitle Format",
                description: ("نصية (SRT/VTT) خفيفة وقابلة للتعديل، PGS صورية من أقراص Blu-ray، ASS بتنسيقات ملونة (أنمي غالبًا).",
                              "Text (SRT/VTT) is light and adjustable, PGS is bitmap from Blu-ray, ASS has styled formatting (often anime).")) {
                Picker("", selection: bind(\.subtitleFormat)) {
                    Text(store.tr("تلقائي", "Auto")).tag(SubtitleFormatPreference.auto)
                    Text(store.tr("نصية (SRT/VTT)", "Text (SRT/VTT)"))
                        .tag(SubtitleFormatPreference.text)
                    Text("PGS").tag(SubtitleFormatPreference.pgs)
                    Text("ASS").tag(SubtitleFormatPreference.ass)
                }
                .labelsHidden()
            }

            row("مطابقة المحتوى (Match Content)", "Match Content",
                description: ("تبدّل الشاشة معدل الإطارات والنطاق الديناميكي حسب العنوان. لازم تفعّلها أيضًا من إعدادات Apple TV.",
                              "Switches frame rate and dynamic range per title. Must also be enabled in Apple TV Settings.")) {
                Toggle("", isOn: bind(\.matchContentEnabled)).labelsHidden()
            }
            row("شاشتي تدعم Dolby Vision", "My TV supports Dolby Vision",
                description: ("فعّلها فقط إذا شاشتك تدعم Dolby Vision فعلًا، عشان ما ترجع ملفاته إلى HDR10.",
                              "Enable only if your TV truly supports Dolby Vision, so its files do not fall back to HDR10.")) {
                Toggle("", isOn: bind(\.panelPresentsDolbyVision)).labelsHidden()
            }

            }
            Group {
            Text(store.tr(
                "نصيحة شبكة: للريمكس فوق 80 Mbps وصّل Apple TV بسلك Ethernet. الواي فاي ممكن يقطّع مع ذروات الملف حتى لو السرعة الاسمية عالية. شاشة LG C2 لا تدعم HDR10+، فملفات HDR10+ بتشتغل بطبقة HDR10 الأساسية.",
                "Network tip: for remux above 80 Mbps, wire the Apple TV with Ethernet. Wi-Fi can stutter on bitrate spikes even at high nominal speeds. The LG C2 has no HDR10+, so HDR10+ files play their HDR10 base layer."))
                .foregroundColor(store.palette.secondaryText)
            }
        }
    }

    @MainActor
    private func languagePicker(_ selection: Binding<String>) -> some View {
        Picker("", selection: selection) {
            Text(store.tr("العربية", "Arabic")).tag("ar")
            Text("English").tag("en")
            Text(store.tr("الأصلية", "Original")).tag("original")
        }
        .labelsHidden()
    }

    // MARK: Sign-in / accounts (after the standalone sync section)

    @MainActor
    private var accountsSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            let _ = accountRefreshTick
            sectionTitle("تسجيل الدخول والحسابات", "Sign-In & Accounts")

            row("الحساب النشط", "Active Account",
                description: ("الحساب اللي تُزامَن إضافاته مع Wamda.",
                              "The account whose add-ons sync with Wamda.")) {
                Picker("", selection: bind(\.activeProvider)) {
                    ForEach(AccountProvider.allCases) { provider in
                        Text(provider.label).tag(provider)
                    }
                }
                .labelsHidden()
            }

            // MARK: Stremio — real login (official api.strem.io)
            subheader("حساب Stremio", "Stremio Account")
            let stremioState = StremioAccountService().state
            switch stremioState {
            case .connected(let label):
                note("مرتبط بحساب \(label). تقدر تستورد مجموعة إضافات حسابك الآن، وكل إضافة تنضاف برابط manifest الخاص فيها.",
                     "Connected as \(label). Import your account add-on collection now; each add-on is added by its manifest URL.")
                HStack(spacing: 24) {
                    Button(isStremioBusy
                           ? store.tr("جارٍ الاستيراد…", "Importing…")
                           : store.tr("استيراد إضافات حسابي", "Import My Add-ons")) {
                        Task { await importStremioAddons() }
                    }
                    .disabled(isStremioBusy)
                    Button(store.tr("فصل الحساب", "Disconnect"),
                           role: .destructive) {
                        Task {
                            await StremioAccountService().logout()
                            accountRefreshTick += 1
                            statusMessage = store.tr(
                                "تم فصل حساب Stremio",
                                "Stremio account disconnected")
                        }
                    }
                    .disabled(isStremioBusy)
                }
            default:
                note("سجّل دخولك بحساب Stremio الرسمي عشان تستورد مجموعة إضافاتك مباشرة. كلمة المرور تُستخدم لتسجيل الدخول فقط ولا تُحفظ أبدًا — رمز الجلسة ينحفظ في Keychain فقط.",
                     "Sign in with your official Stremio account to import your add-on collection directly. The password is used only to sign in and is never stored — the session key lives in the Keychain only.")
                HStack(spacing: 24) {
                    TextField(store.tr("البريد الإلكتروني", "Email"),
                              text: $stremioEmailInput)
                        .frame(width: 620)
                        .textContentType(.emailAddress)
                        .autocorrectionDisabled()
                    SecureField(store.tr("كلمة المرور", "Password"),
                                text: $stremioPasswordInput)
                        .frame(width: 520)
                }
                Button(isStremioBusy
                       ? store.tr("جارٍ تسجيل الدخول…", "Signing in…")
                       : store.tr("ربط حساب Stremio", "Connect Stremio")) {
                    Task { await connectStremio() }
                }
                .disabled(isStremioBusy
                          || stremioEmailInput.trimmingCharacters(
                              in: .whitespaces).isEmpty
                          || stremioPasswordInput.isEmpty)
            }

            // MARK: Nuvio — honest explanation, never a dead button
            subheader("حساب Nuvio", "Nuvio Account")
            note("Nuvio ما يوفر واجهة حسابات عامة موثقة، فما نقدر نربط حسابه بأمان ولا نخترع طريقة دخول. اضغط الزر لشرح البدائل اللي تشتغل الآن.",
                 "Nuvio offers no verifiable public account API, so we cannot connect it safely or invent a sign-in. Tap for the alternatives that work now.")
            Button(store.tr("ليش ما يرتبط Nuvio؟ وش البديل؟",
                            "Why can't Nuvio connect? Alternatives")) {
                activePopup = .nuvioExplanation
            }

            // MARK: Debrid
            debridSection
        }
    }

    @MainActor
    private func connectStremio() async {
        isStremioBusy = true
        defer { isStremioBusy = false }
        do {
            let label = try await StremioAccountService().login(
                email: stremioEmailInput, password: stremioPasswordInput)
            stremioPasswordInput = ""
            accountRefreshTick += 1
            statusMessage = store.tr(
                "تم ربط Stremio: \(label) — جارٍ استيراد إضافاتك…",
                "Stremio connected: \(label) — importing your add-ons…")
            await importStremioAddons()
        } catch {
            stremioPasswordInput = ""
            statusMessage = error.localizedDescription
        }
    }

    @MainActor
    private func importStremioAddons() async {
        isStremioBusy = true
        defer { isStremioBusy = false }
        do {
            let urls = try await StremioAccountService()
                .fetchAddonManifestURLs()
            var imported = 0
            var failed = 0
            for url in urls {
                do {
                    try await store.importAddon(manifestURL: url)
                    imported += 1
                } catch {
                    failed += 1
                }
            }
            statusMessage = store.tr(
                "استوردنا \(imported) إضافة من حساب Stremio" +
                    (failed > 0 ? "، وتعذّر استيراد \(failed)" : ""),
                "Imported \(imported) add-ons from Stremio" +
                    (failed > 0 ? ", \(failed) failed" : ""))
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    // MARK: Debrid settings (Real-Debrid / TorBox)

    @MainActor
    private var debridSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            subheader("خدمات Debrid", "Debrid Services")
            note("Debrid يحوّل روابط التورنت (infoHash) من إضافاتك إلى روابط مباشرة سريعة بمفتاح API الخاص فيك. المفاتيح تنحفظ في Keychain فقط، وما في أي مفتاح مدمج بالتطبيق.",
                 "Debrid turns torrent (infoHash) streams from your add-ons into fast direct links using your own API key. Keys live in the Keychain only; no key is bundled with the app.")
            popupRow("خدمة Debrid المستخدمة", "Debrid Provider",
                     value: store.settings.debridProvider == .none
                         ? store.tr("بدون خدمة", "None")
                         : store.settings.debridProvider.label,
                     popup: .debridProvider)
            row("تحويل الروابط تلقائيًا", "Auto-Resolve Streams",
                description: ("عند تشغيل رابط تورنت، يحوّله Debrid تلقائيًا لرابط مباشر قبل التشغيل.",
                              "When playing a torrent stream, Debrid converts it to a direct link automatically.")) {
                Toggle("", isOn: bind(\.debridAutoResolve)).labelsHidden()
            }
            debridProviderCard(.realDebrid, keyInput: $realDebridKeyInput)
            debridProviderCard(.torBox, keyInput: $torBoxKeyInput)
        }
    }

    @MainActor
    private func debridProviderCard(
        _ provider: DebridProvider,
        keyInput: Binding<String>
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 20) {
                Text(provider.label)
                    .font(.system(size: 30, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                Text(DebridService.hasKey(for: provider)
                     ? store.tr("مفتاح محفوظ في Keychain", "Key saved in Keychain")
                     : store.tr("لا يوجد مفتاح بعد", "No key yet"))
                    .foregroundColor(store.palette.secondaryText)
                Spacer()
            }
            HStack(spacing: 24) {
                SecureField(store.tr("مفتاح API الخاص فيك", "Your API key"),
                            text: keyInput)
                    .frame(width: 720)
                Button(store.tr("حفظ المفتاح", "Save Key")) {
                    DebridService.saveKey(keyInput.wrappedValue, for: provider)
                    keyInput.wrappedValue = ""
                    debridStatus[provider.rawValue] = store.tr(
                        "تم حفظ المفتاح في Keychain",
                        "Key saved to Keychain")
                    accountRefreshTick += 1
                }
                .disabled(keyInput.wrappedValue.trimmingCharacters(
                    in: .whitespaces).isEmpty)
                Button(debridBusyProvider == provider
                       ? store.tr("جارٍ الاختبار…", "Testing…")
                       : store.tr("اختبار الاتصال", "Test Connection")) {
                    Task { await testDebrid(provider) }
                }
                .disabled(debridBusyProvider != nil
                          || !DebridService.hasKey(for: provider))
                if DebridService.hasKey(for: provider) {
                    Button(store.tr("حذف المفتاح", "Delete Key"),
                           role: .destructive) {
                        DebridService.deleteKey(for: provider)
                        debridStatus[provider.rawValue] = store.tr(
                            "تم حذف المفتاح", "Key deleted")
                        accountRefreshTick += 1
                    }
                }
            }
            if let status = debridStatus[provider.rawValue] {
                Text(status)
                    .foregroundColor(store.palette.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(provider == .realDebrid
                 ? store.tr("المفتاح من حسابك في real-debrid.com ← My Account ← API Token.",
                            "Get the key from real-debrid.com > My Account > API Token.")
                 : store.tr("المفتاح من حسابك في torbox.app ← Settings ← API Key.",
                            "Get the key from torbox.app > Settings > API Key."))
                .foregroundColor(store.palette.secondaryText)
                .font(.system(size: 23))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(28)
        .background(store.palette.surface)
        .cornerRadius(store.palette.cardCornerRadius)
    }

    @MainActor
    private func testDebrid(_ provider: DebridProvider) async {
        debridBusyProvider = provider
        defer { debridBusyProvider = nil }
        do {
            debridStatus[provider.rawValue] =
                try await DebridService.testConnection(provider: provider)
        } catch {
            debridStatus[provider.rawValue] = error.localizedDescription
        }
    }

    @MainActor
    private func accountStateText(_ state: AccountConnectionState) -> String {
        switch state {
        case .disconnected:
            return store.tr("غير مرتبط", "Not connected")
        case .connected(let label):
            return store.tr("مرتبط: \(label)", "Connected: \(label)")
        case .pendingVerification:
            return store.tr("غير مرتبط", "Not connected")
        }
    }

    // MARK: Add-ons

    @MainActor
    private var addonsSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("الإضافات", "Add-ons")

            Text(store.tr(
                "Wamda تأتي فارغة. الصق رابط manifest الإضافة اللي تبيها (ينتهي بـ manifest.json) وبتظهر كتالوجاتها وروابطها في التطبيق.",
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
                            set: { newValue in
                                MainActor.assumeIsolated {
                                    store.setAddonEnabled(
                                        manifestURL: addon.manifestURL,
                                        enabled: newValue)
                                }
                            }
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

    @MainActor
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
    /// Stremio connects in Accounts; Nuvio has no public API;
    /// TMDB sync is still pending — status text says so honestly.
    @MainActor
    private var syncSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Group chunks: ViewBuilder buildBlock caps at 10
            // children; grouping also bounds type-check time.
            Group {
            sectionTitle("المزامنة", "Sync")

            Text(store.tr(
                "كل المزامنة في مكان واحد، قبل تسجيل الدخول. مزامنة Trakt تلقائية بالكامل بعد الربط: سجل التقدّم والمشاهدة مربوط بين Wamda وInfuse عن طريق Trakt بدون أي تدخل منك — تحديث عند فتح التطبيق والعناوين وقبل التشغيل وبعد الرجوع من Infuse وكل ٥ دقائق. حساب Stremio يرتبط من قسم الحسابات لاستيراد إضافاتك؛ Nuvio ما له واجهة حسابات عامة (الشرح والبدائل في قسم الحسابات)، ومزامنة TMDB لسا قيد التفعيل.",
                "All sync in one place, before sign-in. Trakt sync is fully automatic once connected: progress and watched history bridge Wamda and Infuse through Trakt with no action needed — refreshing on launch, on opening titles, before playback, after returning from Infuse, and every 5 minutes. Stremio connects from the Accounts section to import your add-ons; Nuvio has no public account API (see Accounts for alternatives), and TMDB sync is still pending."))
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
            }
            Group {
            Text(store.tr(
                "عشان يرتبط سجل التقدّم والمشاهدة بين Wamda وInfuse: ١) فعّل نفس حساب Trakt داخل Infuse (الإعدادات ← Trakt) — المزامنة باتجاهين في Infuse تحتاج Infuse Pro، والمجاني يرسل لـ Trakt. ٢) سوِّ تطبيق API خاص فيك على trakt.tv/oauth/applications وحط رابط إعادة التوجيه urn:ietf:wg:oauth:2.0:oob. ٣) الصق Client ID وClient Secret هنا واضغط ربط، ثم أدخل الرمز اللي يظهر على trakt.tv/activate. المطابقة تعتمد على معرّفات IMDb/TMDB؛ العناوين بدونها تتخطى المزامنة.",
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

            }
            Group {
            row("مزامنة TMDB", "TMDB Sync") {
                Toggle("", isOn: bind(\.tmdbSyncEnabled)).labelsHidden()
            }
            HStack(spacing: 24) {
                SecureField(store.tr("رمز TMDB", "TMDB token"), text: $tmdbTokenInput)
                    .frame(width: 620)
                Button(store.tr("حفظ في Keychain", "Save to Keychain")) {
                    KeychainStore.save(tmdbTokenInput, for: KeychainStore.Keys.tmdbToken)
                    tmdbTokenInput = ""
                    RatingsService.clearCache()
                    ratingStatusTick += 1
                    statusMessage = store.tr("تم حفظ رمز TMDB", "TMDB token saved")
                }
                Text(SyncService.hasTMDBToken()
                     ? store.tr("رمز محفوظ", "Token saved")
                     : store.tr("لا يوجد رمز", "No token"))
                    .foregroundColor(store.palette.secondaryText)
            }

            Text(store.tr(
                "مزامنة TMDB تجي في تحديث لاحق ورمزها ينحفظ في Keychain فقط. Stremio يرتبط من قسم الحسابات، وNuvio ما له واجهة حسابات عامة. بيانات Trakt ورموزه في Keychain فقط بعد، ما تنحفظ في الكود ولا الإعدادات المصدّرة.",
                "TMDB sync arrives in a later update; its token is stored in the Keychain only. Stremio connects from the Accounts section; Nuvio has no public account API. Trakt credentials and tokens also live only in the Keychain — never in code or exported settings."))
                .foregroundColor(store.palette.secondaryText)
            }
        }
        .padding(36)
        .background(store.palette.surface)
        .cornerRadius(24)
        .overlay(
            RoundedRectangle(cornerRadius: 24)
                .stroke(store.palette.accent.opacity(0.45), lineWidth: 2))
    }

    @MainActor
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

    @MainActor
    private var extrasSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Group chunks: ViewBuilder buildBlock caps at 10
            // children; grouping also bounds type-check time.
            Group {
            sectionTitle("إضافات مميزة", "Extras")
            note("«إضافات مميزة» هي ميزات اختيارية داخل Wamda نفسها — مو إضافات محتوى. هنا ترتيب الروابط والتشغيل الذكي، تخطي المقدمة والملخص والنهاية، مصادر التقييم، التنبيهات، والرقم السري ووضع الأطفال. كل مفتاح مشروح: فعّل اللي يناسبك وخلّ الباقي.",
                 "Extras are optional built-in Wamda features — not content add-ons. Stream ordering and Smart Play, intro/recap/outro skip, rating sources, notifications, PIN and kids mode live here. Every toggle is explained: enable what suits you.")
            subheader("الروابط والتشغيل الذكي", "Streams & Smart Play")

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
            }
            Group {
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
                trailerPreviewDelayPicker
            }
            }
            Group {
            Text(store.tr(
                "عند وقوف المؤشر على بوستر أو البانر أو بلاطة الكاميرا «الإعلان» في صفحة التفاصيل هذي المدة (الافتراضي ٣ ثوانٍ)، يشتغل الإعلان صامتًا، ويوقف أول ما يتحرك المؤشر. الضغط على بلاطة الإعلان يشغّله بملء الشاشة مع الصوت. الإعلانات المتوفرة على يوتيوب فقط ما تشتغل داخل التطبيق.",
                "When focus rests on a poster, the hero, or the camera Trailer tile on the detail page for this long (default 3 seconds), the trailer plays muted and stops as soon as focus moves. Selecting the trailer tile plays fullscreen with sound. YouTube-only trailers cannot play in-app."))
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
            }
            Group {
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
                "الأزرار تظهر داخل المشغّل: «تخطي الملخص» في أول الحلقة، «تخطي المقدمة» بعدها، و«تخطي النهاية» قرب الختام وتنقلك للحلقة التالية إذا وجدت. المواضع تُكتشف أولًا من فصول/علامات الملف إن وجدت، ثم من مواضع تعلّمها Wamda من تخطياتك لكل مسلسل، وإلا أزرار افتراضية (ملخص أول ٩٠ ثانية، مقدمة مبكرًا، نهاية آخر دقيقتين). الوضع التلقائي يطبق فقط المواضع المكتشفة أو المتعلمة، ما يخمّن.",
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
            }
            Group {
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

            sectionTitle("ربط خدمات التقييم", "Link Rating Services")
            note("صناديق التقييم في صفحة التفاصيل (فوق القصة) تظهر بس للخدمات المربوطة والمفعّلة هنا. IMDb وRotten Tomatoes وMetacritic ما عندهم مفاتيح مجانية مباشرة للتطبيقات، فالطريق العملي مفتاح OMDb واحد مجاني يجيب الثلاثة. Trakt يرتبط بحسابك من قسم المزامنة، وTMDB برمزك. كل المفاتيح في Keychain فقط، ما في أي مفتاح مدمج بالتطبيق.",
                 "Rating boxes on the detail page (above the synopsis) show only for services linked and enabled here. IMDb, Rotten Tomatoes and Metacritic offer no free direct API keys for apps, so one free OMDb key is the practical route to all three. Trakt links via your account in Sync; TMDB via your token. All keys live in the Keychain only — no embedded key.")
            }
            Group {
            ratingServiceRows
            // OMDb key: one key covers IMDb + RT + Metacritic.
            subheader("مفتاح OMDb (IMDb + Rotten Tomatoes + Metacritic)",
                      "OMDb Key (IMDb + Rotten Tomatoes + Metacritic)")
            note("سوِّ مفتاحًا مجانيًا من omdbapi.com (Free API Key) والصقه هنا. بدون المفتاح: IMDb يظهر من بيانات الإضافة إذا وفّرته، وRotten Tomatoes وMetacritic ما يظهرون.",
                 "Create a free key at omdbapi.com (Free API Key) and paste it here. Without it: IMDb still shows from add-on data when provided; Rotten Tomatoes and Metacritic stay hidden.")
            VStack(alignment: .leading, spacing: 18) {
              HStack(spacing: 24) {
                SecureField(store.tr("مفتاح OMDb API",
                                     "OMDb API key"),
                            text: $omdbKeyInput)
                    .frame(width: 460)
                Button(store.tr("حفظ وربط", "Save & Link")) {
                    let key = omdbKeyInput.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    guard !key.isEmpty else { return }
                    KeychainStore.save(
                        key, for: KeychainStore.Keys.omdbAPIKey)
                    omdbKeyInput = ""
                    RatingsService.clearCache()
                    ratingStatusTick += 1
                    statusMessage = store.tr(
                        "تم ربط OMDb — IMDb وRotten Tomatoes وMetacritic جاهزة",
                        "OMDb linked — IMDb, Rotten Tomatoes and Metacritic ready")
                }
                if RatingsService.isLinked(.imdb, store: store) {
                    Button(store.tr("إزالة المفتاح", "Remove Key"),
                           role: .destructive) {
                        KeychainStore.delete(
                            KeychainStore.Keys.omdbAPIKey)
                        RatingsService.clearCache()
                        ratingStatusTick += 1
                    }
                }
              }
              ratingTestButton(id: "omdb") {
                  await RatingsService.testOMDb()
              }
            }
            // TMDB token (same Keychain entry as Sync section).
            subheader("رمز TMDB", "TMDB Token")
            note("من themoviedb.org ← الإعدادات ← API: الصق رمز القراءة (Read Access Token) أو مفتاح API. نفس الرمز المستخدم في قسم المزامنة وطاقم العمل.",
                 "From themoviedb.org > Settings > API: paste the Read Access Token or API key. Same token used by Sync and cast photos.")
            VStack(alignment: .leading, spacing: 18) {
              HStack(spacing: 24) {
                SecureField(store.tr("رمز TMDB", "TMDB token"),
                            text: $ratingTMDBInput)
                    .frame(width: 460)
                Button(store.tr("حفظ وربط", "Save & Link")) {
                    let token = ratingTMDBInput
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                    guard !token.isEmpty else { return }
                    KeychainStore.save(
                        token, for: KeychainStore.Keys.tmdbToken)
                    ratingTMDBInput = ""
                    RatingsService.clearCache()
                    ratingStatusTick += 1
                    statusMessage = store.tr("تم ربط TMDB",
                                             "TMDB linked")
                }
                if RatingsService.isLinked(.tmdb, store: store) {
                    Button(store.tr("إزالة الرمز", "Remove Token"),
                           role: .destructive) {
                        KeychainStore.delete(
                            KeychainStore.Keys.tmdbToken)
                        RatingsService.clearCache()
                        ratingStatusTick += 1
                    }
                }
              }
              ratingTestButton(id: "tmdb") {
                  await RatingsService.testTMDB()
              }
            }
            // Trakt: account link lives in Sync; status + test here.
            }
            Group {
            subheader("Trakt", "Trakt")
            VStack(alignment: .leading, spacing: 18) {
                Text(trakt.isConnected
                     ? store.tr("حساب Trakt مربوط — تقييم المجتمع يظهر في التفاصيل",
                                "Trakt account linked — community rating shows on detail")
                     : store.tr("حساب Trakt غير مربوط — اربطه من قسم المزامنة",
                                "Trakt account not linked — link it in the Sync section"))
                    .foregroundColor(store.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if !trakt.isConnected {
                    Button(store.tr("فتح قسم المزامنة",
                                    "Open Sync Section")) {
                        selectedSection = .sync
                    }
                }
                HStack(spacing: 24) {
                    ratingTestButton(id: "trakt") {
                        await RatingsService.testTrakt(store: store)
                    }
                }
            }

            sectionTitle("قائمتي والتنبيهات", "My List & Notifications")
            row("مزامنة قائمتي مع Trakt",
                "Sync My List with Trakt") {
                Toggle("", isOn: bind(\.traktWatchlistEnabled))
                    .labelsHidden()
            }
            row("تنبيهات الحلقات الجديدة",
                "New Episode Notifications") {
                Toggle("", isOn: Binding(
                    get: {
                        MainActor.assumeIsolated {
                            store.settings.episodeNotificationsEnabled
                        }
                    },
                    set: { enabled in
                        MainActor.assumeIsolated {
                            store.settings
                                .episodeNotificationsEnabled = enabled
                        }
                        if enabled {
                            Task { @MainActor in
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
            }
            Group {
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
                    get: {
                        MainActor.assumeIsolated {
                            store.activeProfile.isKidsProfile
                        }
                    },
                    set: { newValue in
                        MainActor.assumeIsolated {
                            store.setKidsProfile(
                                profileID: store.activeProfileID,
                                isKids: newValue)
                        }
                    })).labelsHidden()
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
    }

    /// Per-service enable toggle + clear linked status.
    /// `ratingStatusTick` is read so rows refresh after key changes.
    @MainActor
    private var ratingServiceRows: some View {
        let _ = ratingStatusTick
        return VStack(alignment: .leading, spacing: 24) {
            ratingRow("IMDb", source: .imdb,
                      binding: bind(\.showIMDbRating),
                      linkedText: ("مربوط عبر OMDb (وإلا من بيانات الإضافة)",
                                   "Linked via OMDb (otherwise from add-on data)"),
                      unlinkedText: ("بدون مفتاح OMDb — يظهر من بيانات الإضافة فقط",
                                     "No OMDb key — add-on data only"))
            ratingRow("Rotten Tomatoes", source: .rottenTomatoes,
                      binding: bind(\.showRottenTomatoesRating),
                      linkedText: ("مربوط عبر OMDb", "Linked via OMDb"),
                      unlinkedText: ("يحتاج مفتاح OMDb تحت",
                                     "Needs the OMDb key below"))
            ratingRow("Metacritic", source: .metacritic,
                      binding: bind(\.showMetacriticRating),
                      linkedText: ("مربوط عبر OMDb", "Linked via OMDb"),
                      unlinkedText: ("يحتاج مفتاح OMDb تحت",
                                     "Needs the OMDb key below"))
            ratingRow("Trakt", source: .trakt,
                      binding: bind(\.showTraktRating),
                      linkedText: ("الحساب مربوط", "Account linked"),
                      unlinkedText: ("الحساب غير مربوط (قسم المزامنة)",
                                     "Account not linked (Sync section)"))
            ratingRow("TMDB", source: .tmdb,
                      binding: bind(\.showTMDBRating),
                      linkedText: ("الرمز محفوظ", "Token saved"),
                      unlinkedText: ("يحتاج رمز TMDB تحت",
                                     "Needs the TMDB token below"))
        }
    }

    @MainActor
    private func ratingRow(
        _ name: String, source: TitleRating.Source,
        binding: Binding<Bool>,
        linkedText: (String, String),
        unlinkedText: (String, String)) -> some View {
        let linked = RatingsService.isLinked(source, store: store)
        return row(name, name,
                   description: linked ? linkedText : unlinkedText) {
            HStack(spacing: 20) {
                Image(systemName: linked
                      ? "checkmark.circle.fill"
                      : "circle.dashed")
                    .font(.system(size: 30))
                    .foregroundColor(linked
                                     ? .green
                                     : store.palette.secondaryText)
                Toggle("", isOn: binding).labelsHidden()
            }
        }
    }

    /// «اختبار الربط» button + inline plain-language result.
    @MainActor
    private func ratingTestButton(
        id: String,
        test: @escaping () async -> RatingsService.TestResult)
        -> some View {
        HStack(spacing: 20) {
            Button(store.tr("اختبار الربط", "Test Connection")) {
                ratingTesting = id
                Task { @MainActor in
                    let result = await test()
                    ratingTesting = nil
                    switch result {
                    case .ok(let detail):
                        ratingTestText[id] = store.tr(
                            "الربط شغال ✓ (\(detail))",
                            "Connection works ✓ (\(detail))")
                    case .notLinked:
                        ratingTestText[id] = store.tr(
                            "ما في مفتاح/حساب مربوط بعد",
                            "No key/account linked yet")
                    case .failed(let reason):
                        ratingTestText[id] = store.tr(
                            "فشل الاختبار: \(reason) — تأكد من المفتاح والاتصال",
                            "Test failed: \(reason) — check the key and connection")
                    }
                }
            }
            .disabled(ratingTesting == id)
            if ratingTesting == id {
                ProgressView()
            } else if let text = ratingTestText[id] {
                Text(text)
                    .font(.system(size: 24))
                    .foregroundColor(store.palette.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @MainActor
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

    @MainActor
    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("حول Wamda", "About Wamda")
            Text("Wamda")
                .font(.system(size: 64, weight: .bold))
                .foregroundColor(store.palette.primaryText)
            Text(store.tr("الإصدار \(appVersion)", "Version \(appVersion)"))
                .font(.system(size: 28, weight: .semibold))
                .foregroundColor(store.palette.accent)
            note("Wamda مشغّل وسائط شخصي لجهاز Apple TV بواجهة عربية. التطبيق يأتي فارغًا بدون أي محتوى أو مصادر: المحتوى يجي من إضافاتك أنت، وتقدر تخصص الواجهة والثيمات والخطوط والمشغّل، وتربط حساباتك ومفاتيحك الخاصة (Stremio وTrakt وDebrid) — كلها تنحفظ في Keychain على جهازك فقط.",
                 "Wamda is a personal media player for Apple TV with an Arabic-first interface. It ships empty with no content or sources: content comes from your own add-ons. You can customise the interface, themes, fonts and player, and connect your own accounts and keys (Stremio, Trakt, Debrid) — all stored only in the Keychain on your device.")
            note("Wamda لا يستضيف ولا يوفر أي محتوى، ولا يرتبط بخدمات Stremio أو Nuvio أو Trakt أو Real-Debrid أو TorBox أو Infuse — هي خدمات مستقلة تستخدمها بحساباتك الخاصة.",
                 "Wamda hosts and provides no content, and is not affiliated with Stremio, Nuvio, Trakt, Real-Debrid, TorBox or Infuse — independent services you use with your own accounts.")
            subheader("المصادر المفتوحة", "Open Source")
            Text(store.tr(
                "مشغّل الريمكس مبني على AetherEngine 7.84.0 (LGPL-3.0 مع استثناء متاجر التطبيقات): https://github.com/superuser404notfound/AetherEngine/releases/tag/7.84.0 — وFFmpeg (LGPL-2.1+) كأطر ديناميكية من FFmpegBuild، وlibdovi (MIT) © quietvoid، وAnime4K (MIT) © bloc97. التفاصيل الكاملة في ملف LICENSES.md مع المشروع.",
                "The remux player is built on AetherEngine 7.84.0 (LGPL-3.0 with App Store exception): https://github.com/superuser404notfound/AetherEngine/releases/tag/7.84.0 — FFmpeg (LGPL-2.1+) as dynamic frameworks from FFmpegBuild, libdovi (MIT) © quietvoid, Anime4K (MIT) © bloc97. Full details in LICENSES.md with the project."))
                .foregroundColor(store.palette.secondaryText)
                .font(.system(size: 24))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?[
            "CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?[
            "CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    // MARK: Import / export

    @MainActor
    private var importExportSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("استيراد وتصدير الإعدادات", "Settings Import / Export")
            note("التصدير يحفظ إعدادات الملف الحالي في ملف JSON واحد (بدون أي كلمات مرور أو مفاتيح — الأسرار ما تطلع من Keychain أبدًا). الاستيراد يقرأ نفس الملف ويطبّق الإعدادات، والإعدادات القديمة تتوافق وتتحول تلقائيًا.",
                 "Export saves the current profile's settings to one JSON file (no passwords or keys — secrets never leave the Keychain). Import reads that file back and applies it; older settings migrate automatically.")
            note("ملاحظة نظام: tvOS ما فيه تطبيق ملفات ولا منتقي مستندات، فالملف ينحفظ داخل مساحة التطبيق (وiCloud إذا كان مفعّلًا للتطبيق) باسم wamda-settings.json، والاستيراد يقرأه من نفس المكان. ما نعرض الكود الخام على الشاشة.",
                 "System note: tvOS has no Files app or document picker, so the file is saved in the app's storage (and iCloud when enabled for the app) as wamda-settings.json, and import reads it from the same place. Raw code is never shown on screen.")
            HStack(spacing: 24) {
                Button(store.tr("تصدير الإعدادات", "Export Settings")) {
                    exportSettings()
                }
                Button(store.tr("استيراد الإعدادات", "Import Settings")) {
                    importSettings()
                }
            }
            if let exportStatus {
                Text(exportStatus)
                    .foregroundColor(store.palette.accent)
                    .font(.system(size: 26))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @MainActor
    private func exportSettings() {
        let json = store.exportSettingsJSON()
        do {
            _ = try JSONDecoder().decode(
                CustomizationSettings.self, from: Data(json.utf8))
        } catch {
            exportStatus = store.tr(
                "تعذر تجهيز ملف التصدير: \(error.localizedDescription)",
                "Could not prepare the export file: \(error.localizedDescription)")
            return
        }
        if let url = store.exportSettingsToFile() {
            let attributes = try? FileManager.default
                .attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            exportStatus = store.tr(
                "تم التصدير بنجاح: \(url.lastPathComponent) (\(size) بايت)",
                "Exported successfully: \(url.lastPathComponent) (\(size) bytes)")
        } else {
            exportStatus = store.tr(
                "فشل حفظ ملف التصدير على الجهاز",
                "Failed to save the export file on this device")
        }
    }

    @MainActor
    private func importSettings() {
        do {
            try store.importSettingsFromFile()
            exportStatus = store.tr(
                "تم استيراد الإعدادات وتطبيقها",
                "Settings imported and applied")
        } catch {
            exportStatus = store.tr(
                "ما لقينا ملف wamda-settings.json صالح للاستيراد. صدّر أولًا من نفس الجهاز أو تأكد من الملف. (\(error.localizedDescription))",
                "No valid wamda-settings.json found to import. Export first on this device or check the file. (\(error.localizedDescription))")
        }
    }
}

/// Small popups for layout/poster/font choices (item: choices open
/// in a popup on press instead of expanding inline).
enum SettingsPopup: String, Identifiable {
    case navigation, posterShape, posterSize, posterQuality
    case oledIntensity, uiFont, subtitleFont, debridProvider
    case nuvioExplanation
    var id: String { rawValue }
}

@MainActor
extension SettingsView {

    func setTextSizePercent(_ percent: Int) {
        let clamped = min(max(percent, 30), 200)
        store.settings.textSizePercent = clamped
        // Keep the legacy 3-step value in sync for views that have
        // not migrated to textScale yet.
        store.settings.textSize =
            CustomizationSettings.nearestTextSize(percent: clamped)
    }

    var oledIntensityLabel: String {
        switch store.settings.oledBlackIntensity {
        case ..<0.6: return store.tr("خفيفة ٥٠٪", "Light 50%")
        case ..<0.9: return store.tr("قوية ٧٥٪", "Strong 75%")
        default: return store.tr("أسود تام ١٠٠٪", "True black 100%")
        }
    }

    func navigationLabel(_ style: NavigationStyle) -> String {
        switch style {
        case .sidebar: return store.tr("جانبي", "Sidebar")
        case .topBar: return store.tr("شريط أفقي علوي", "Horizontal Top Bar")
        case .none: return store.tr("بدون شريط", "None")
        }
    }

    func posterSizeLabel(_ size: PosterSize) -> String {
        switch size {
        case .compact: return store.tr("مضغوط", "Compact")
        case .standard: return store.tr("قياسي", "Standard")
        case .large: return store.tr("كبير", "Large")
        }
    }

    func posterQualityLabel(_ quality: PosterQuality) -> String {
        switch quality {
        case .normal: return store.tr("عادية", "Normal")
        case .high: return store.tr("عالية", "High")
        case .uhd4k: return "4K"
        }
    }

    // MARK: Theme preview cards

    func themePreviewCard(_ theme: AppTheme) -> some View {
        let isSelected = store.settings.theme == theme
            && !store.settings.autoThemeEnabled
        var previewSettings = store.settings
        previewSettings.theme = theme
        previewSettings.autoThemeEnabled = false
        previewSettings.backgroundHex = nil
        let palette = ThemePalette(settings: previewSettings)
        return Button {
            store.settings.theme = theme
            store.settings.autoThemeEnabled = false
        } label: {
            VStack(alignment: .leading, spacing: 14) {
                ZStack(alignment: .bottomLeading) {
                    LinearGradient(colors: palette.backgroundGradient,
                                   startPoint: .topLeading,
                                   endPoint: .bottomTrailing)
                    HStack(spacing: 12) {
                        ForEach(0..<3, id: \.self) { index in
                            RoundedRectangle(
                                cornerRadius: theme.cardCornerRadius * 0.55,
                                style: .continuous)
                                .fill(palette.surface)
                                .overlay(
                                    RoundedRectangle(
                                        cornerRadius: theme.cardCornerRadius * 0.55,
                                        style: .continuous)
                                        .stroke(index == 1
                                                ? palette.focusRingColor
                                                : Color.white.opacity(0.12),
                                                lineWidth: index == 1
                                                    ? theme.focusBorderWidth
                                                    : 1))
                                .frame(width: 62, height: 92)
                                .scaleEffect(index == 1
                                             ? theme.focusScale : 1.0)
                        }
                    }
                    .padding(18)
                }
                .frame(height: 150)
                .clipShape(RoundedRectangle(
                    cornerRadius: theme.cardCornerRadius,
                    style: .continuous))
                Text(store.tr(theme.labelArabic, theme.labelEnglish))
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Text(theme.characterArabic)
                    .font(.system(size: 21))
                    .foregroundColor(store.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if isSelected {
                    Label(store.tr("الثيم الحالي", "Current theme"),
                          systemImage: "checkmark.circle.fill")
                        .foregroundColor(store.palette.accent)
                        .font(.system(size: 23, weight: .semibold))
                }
            }
            .padding(20)
            .frame(width: 318, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(store.palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 22,
                                         style: .continuous)
                            .stroke(isSelected
                                    ? store.palette.accent
                                    : Color.white.opacity(0.08),
                                    lineWidth: isSelected ? 4 : 1)))
        }
        .buttonStyle(.plain)
    }

    // MARK: Popup content

    @ViewBuilder
    func popupView(_ popup: SettingsPopup) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            switch popup {
            case .navigation:
                popupTitle("شريط التنقل", "Navigation Bar")
                choiceButton(navigationLabel(.sidebar),
                             selected: store.settings.navigationStyle == .sidebar) {
                    store.settings.navigationStyle = .sidebar
                }
                choiceButton(navigationLabel(.topBar),
                             selected: store.settings.navigationStyle == .topBar) {
                    store.settings.navigationStyle = .topBar
                }
                choiceButton(navigationLabel(.none),
                             selected: store.settings.navigationStyle == .none) {
                    store.settings.navigationStyle = .none
                }
            case .posterShape:
                popupTitle("شكل الملصق", "Poster Shape")
                choiceButton(store.tr("عمودي", "Portrait"),
                             selected: store.settings.posterShape == .portrait) {
                    store.settings.posterShape = .portrait
                }
                choiceButton(store.tr("أفقي", "Landscape"),
                             selected: store.settings.posterShape == .landscape) {
                    store.settings.posterShape = .landscape
                }
            case .posterSize:
                popupTitle("حجم الملصق", "Poster Size")
                ForEach(PosterSize.allCases) { size in
                    choiceButton(posterSizeLabel(size),
                                 selected: store.settings.posterSize == size) {
                        store.settings.posterSize = size
                    }
                }
            case .posterQuality:
                popupTitle("جودة البوسترات", "Poster Quality")
                ForEach(PosterQuality.allCases) { quality in
                    choiceButton(posterQualityLabel(quality),
                                 selected: store.settings.posterQuality == quality) {
                        store.settings.posterQuality = quality
                    }
                }
            case .oledIntensity:
                popupTitle("كثافة الأسود", "Black Intensity")
                choiceButton(store.tr("خفيفة ٥٠٪", "Light 50%"),
                             selected: store.settings.oledBlackIntensity < 0.6) {
                    store.settings.oledBlackIntensity = 0.5
                }
                choiceButton(store.tr("قوية ٧٥٪", "Strong 75%"),
                             selected: store.settings.oledBlackIntensity >= 0.6
                                 && store.settings.oledBlackIntensity < 0.9) {
                    store.settings.oledBlackIntensity = 0.75
                }
                choiceButton(store.tr("أسود تام ١٠٠٪", "True black 100%"),
                             selected: store.settings.oledBlackIntensity >= 0.9) {
                    store.settings.oledBlackIntensity = 1.0
                }
            case .uiFont:
                fontPopup(isSubtitle: false)
            case .subtitleFont:
                fontPopup(isSubtitle: true)
            case .debridProvider:
                popupTitle("خدمة Debrid", "Debrid Provider")
                choiceButton(store.tr("بدون خدمة", "None"),
                             selected: store.settings.debridProvider == .none) {
                    store.settings.debridProvider = .none
                }
                choiceButton("Real-Debrid",
                             selected: store.settings.debridProvider == .realDebrid) {
                    store.settings.debridProvider = .realDebrid
                }
                choiceButton("TorBox",
                             selected: store.settings.debridProvider == .torBox) {
                    store.settings.debridProvider = .torBox
                }
            case .nuvioExplanation:
                popupTitle("حساب Nuvio", "Nuvio Account")
                Text(store.tr(
                    "Nuvio ما يوفر واجهة حسابات عامة موثقة نقدر نربطها بأمان، فما اخترعنا طريقة دخول غير رسمية ولا نطلب كلمة مرور Nuvio.",
                    "Nuvio provides no verifiable public account API we can connect safely, so we did not invent an unofficial sign-in and never ask for your Nuvio password."))
                    .fixedSize(horizontal: false, vertical: true)
                Text(store.tr(
                    "البدائل اللي تشتغل الآن:\n١) أضف إضافاتك برابط manifest من قسم «الإضافات» — نفس الإضافات اللي تستخدمها في Nuvio.\n٢) اربط حساب Stremio من قسم الحسابات وبتستورد مجموعة إضافاتك منه مباشرة.\n٣) تقدّم المشاهدة وقائمتك يتزامنون عبر Trakt مع Infuse وغيره.",
                    "Alternatives that work now:\n1) Add your add-ons by manifest URL in the Add-ons section — the same add-ons you use in Nuvio.\n2) Connect your Stremio account in Accounts to import your collection directly.\n3) Progress and your list sync through Trakt with Infuse and others."))
                    .fixedSize(horizontal: false, vertical: true)
                Button(store.tr("تمام، فهمت", "Got it")) {
                    activePopup = nil
                }
            }
            if popup != .nuvioExplanation {
                Button(store.tr("إغلاق", "Close")) {
                    activePopup = nil
                }
                .padding(.top, 8)
            }
        }
        .padding(48)
        .frame(minWidth: 760, maxWidth: 980, alignment: .leading)
        .background(store.palette.background)
        .foregroundColor(store.palette.primaryText)
    }

    func popupTitle(_ arabic: String, _ english: String) -> some View {
        Text(store.tr(arabic, english))
            .font(.system(size: 38, weight: .bold))
            .foregroundColor(store.palette.primaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    func choiceButton(_ title: String, selected: Bool,
                      action: @escaping @MainActor () -> Void) -> some View {
        Button {
            action()
            activePopup = nil
        } label: {
            HStack(spacing: 16) {
                Image(systemName: selected
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(selected
                                     ? store.palette.accent
                                     : store.palette.secondaryText)
                Text(title)
                    .font(.system(size: 29,
                                  weight: selected ? .bold : .medium))
                    .foregroundColor(store.palette.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(selected
                          ? store.palette.accent.opacity(0.16)
                          : store.palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16,
                                         style: .continuous)
                            .stroke(selected
                                    ? store.palette.accent
                                    : Color.clear,
                                    lineWidth: 3)))
        }
        .buttonStyle(.plain)
    }

    /// Font choices with a live sample subtitle line in each font,
    /// so the user sees Arabic + English before confirming.
    @ViewBuilder
    func fontPopup(isSubtitle: Bool) -> some View {
        popupTitle(isSubtitle ? "خط الترجمة" : "خط الواجهة",
                   isSubtitle ? "Subtitle Font" : "UI Font")
        Text(store.tr(
            "الخطوط العربية أولًا. المعاينة تحت كل خط بسطر ترجمة عربي وإنجليزي — اضغط الخط للتأكيد.",
            "Arabic-capable fonts first. Each shows an Arabic + English subtitle sample — select to confirm."))
            .foregroundColor(store.palette.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
        ForEach(FontChoice.allCases) { font in
            let selected = isSubtitle
                ? store.settings.subtitleFontChoice == font
                : store.settings.fontChoice == font
            Button {
                if isSubtitle {
                    store.settings.subtitleFontChoice = font
                } else {
                    store.settings.fontChoice = font
                }
                activePopup = nil
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 14) {
                        Image(systemName: selected
                              ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(selected
                                             ? store.palette.accent
                                             : store.palette.secondaryText)
                        Text(font.label)
                            .font(.system(size: 29, weight: .bold))
                            .foregroundColor(store.palette.primaryText)
                        Text(font.supportsArabic
                             ? store.tr("يدعم العربية", "Arabic")
                             : store.tr("إنجليزي — العربية بخط النظام",
                                        "Latin — Arabic falls back"))
                            .font(.system(size: 22))
                            .foregroundColor(store.palette.secondaryText)
                        Spacer(minLength: 0)
                    }
                    Text("Wamda: الليلة نشاهد فيلمًا عظيمًا")
                        .font(font.font(size: 32, weight: .semibold))
                        .foregroundColor(store.palette.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Wamda: tonight we watch a great film")
                        .font(font.font(size: 28))
                        .foregroundColor(store.palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(selected
                              ? store.palette.accent.opacity(0.16)
                              : store.palette.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16,
                                             style: .continuous)
                                .stroke(selected
                                        ? store.palette.accent
                                        : Color.clear,
                                        lineWidth: 3)))
            }
            .buttonStyle(.plain)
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
        case .extras: return "slider.horizontal.3"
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
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if isSelected {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 20, weight: .bold))
                    .opacity(0.8)
            }
        }
        // Accent changes only the cursor (ring + glow + soft fill);
        // the text colour never flips under the cursor.
        .foregroundColor(isSelected && !isFocused ? accent : textColor)
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(isFocused ? accent.opacity(0.20)
                      : (isSelected ? accent.opacity(0.12)
                         : Color.clear))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(isFocused ? accent : Color.clear,
                                lineWidth: 4)))
        .shadow(color: isFocused ? accent.opacity(0.75) : .clear,
                radius: 18, y: 4)
        .scaleEffect(isFocused ? 1.03 : 1.0)
        .animation(.easeOut(duration: 0.18), value: isFocused)
    }
}
