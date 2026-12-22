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
    /// Focus inside the content pane, addressed by stable string IDs
    /// (first control per section + text-size stepper neighbours).
    /// Lets Select on a section move focus into its content, and
    /// lets the text-size stepper hand focus back up/down.
    @FocusState private var contentFocus: String?
    /// Two-step import guard: first press arms, second confirms.
    @State private var importArmed = false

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
            .buttonStyle(WamdaFocusButtonStyle(
                cornerRadius: 16, scale: 1.04))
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
        // Every button without an explicit style inherits this:
        // focus = gentle scale + accent ring only. The tvOS default
        // big white highlight never appears in Settings, and the
        // accent touches the cursor, never the text under it.
        .buttonStyle(WamdaFocusButtonStyle(
            cornerRadius: 18, scale: 1.03))
        .sheet(item: $activePopup) { popup in
            popupView(popup)
        }
        .onAppear {
            if let requested = store.requestedSettingsSection,
               let target = SettingsSection(rawValue: requested) {
                selectedSection = target
                store.requestedSettingsSection = nil
                sideFocus = target
            } else if !didInitialSection {
                if store.addons.isEmpty {
                    // First run: land on Add-ons, the one section
                    // that makes the app show content.
                    selectedSection = .addons
                }
                sideFocus = selectedSection
            }
            // Later appearances (screensaver dismissed, auto-theme
            // tick, returning from a sheet) deliberately do NOT
            // reset focus: wherever the cursor was in Settings is
            // where it stays. Idle must never jump focus to Home
            // or back to the section list from inside Settings.
            didInitialSection = true
        }
        .onChange(of: store.requestedSettingsSection) { _, requested in
            if let requested,
               let target = SettingsSection(rawValue: requested) {
                selectedSection = target
                store.requestedSettingsSection = nil
                sideFocus = target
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
                        // Pressing a section moves focus into its
                        // content (first control), so the content
                        // pane scrolls with the arrows immediately
                        // instead of needing a lucky right-press.
                        if let first = firstContentFocusID(section) {
                            contentFocus = first
                        }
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
                if store.isGuestMode {
                    // Guest-mode end button, always reachable from
                    // the section list (item 1).
                    Button {
                        store.exitGuestMode()
                        statusMessage = store.tr(
                            "انتهى وضع الضيف",
                            "Guest mode ended")
                    } label: {
                        Label(store.tr("إنهاء وضع الضيف",
                                       "Exit Guest Mode"),
                              systemImage: "person.crop.circle.badge.xmark")
                            .font(.system(size: 27, weight: .bold))
                            .foregroundColor(store.palette.primaryText)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 16)
                            .frame(maxWidth: .infinity,
                                   alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 18,
                                                 style: .continuous)
                                    .fill(store.palette.surface))
                    }
                    .padding(.top, 18)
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
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // Scroll anchor: every section starts at its top,
                // even when focus enters mid-list on first visit.
                Color.clear.frame(height: 1)
                    .id("settingsContentTop")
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
            .padding(.vertical, 40)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(selectedSection)
        .focusSection()
        .onChange(of: selectedSection) { _, _ in
            proxy.scrollTo("settingsContentTop", anchor: .top)
        }
        }
    }

    /// First focusable control of a section, for Select-to-enter.
    /// Sections whose first control carries no tag return nil and
    /// focus simply stays in the section list.
    @MainActor
    private func firstContentFocusID(
        _ section: SettingsSection) -> String? {
        switch section {
        case .appearance: return "first.appearance"
        case .layout: return "first.layout"
        case .detail: return "first.detail"
        case .playback: return "first.playback"
        case .extras: return "first.extras"
        case .accounts: return "first.accounts"
        case .home: return "first.home"
        case .sync: return "first.sync"
        case .addons: return "first.addons"
        case .importExport: return "first.importExport"
        case .profiles, .about:
            // Profiles' first controls are the profile buttons
            // themselves (right-arrow entry); About has none.
            return nil
        }
    }

    /// Settings chrome font: chosen UI font + numeric text size.
    /// Clamped so 30% / 200% cannot make Settings itself unusable;
    /// the text-size preview line shows the exact scale.
    @MainActor
    private func scaledFont(_ base: CGFloat,
                            weight: Font.Weight = .regular) -> Font {
        let scale = min(max(store.settings.textScale, 0.65), 1.5)
        return store.settings.fontChoice.font(
            size: base * scale, weight: weight)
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

    /// Trailer-delay choice as a popup row (choices appear only
    /// after pressing the setting; current value on the row).
    @MainActor
    private func trailerPreviewDelayRow(
        description: (String, String)? = nil) -> some View {
        popupRow("معاينة الإعلان عند التركيز",
                 "Trailer Preview on Focus",
                 value: store.tr(
                    store.settings.trailerPreviewDelay.labelArabic,
                    store.settings.trailerPreviewDelay.labelEnglish),
                 description: description,
                 popup: .trailerDelay)
    }

    @MainActor
    private func sectionTitle(_ arabic: String, _ english: String) -> some View {
        HStack(spacing: 16) {
            RoundedRectangle(cornerRadius: 4)
                .fill(store.palette.accent)
                .frame(width: 8, height: 44)
            Text(store.tr(arabic, english))
                .font(scaledFont(40, weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @MainActor
    private func row<Content: View>(_ arabic: String, _ english: String,
                                    description: (String, String)? = nil,
                                    @ViewBuilder content: @MainActor () -> Content) -> some View {
        HStack(alignment: .top, spacing: 32) {
            VStack(alignment: .leading, spacing: 6) {
                Text(store.tr(arabic, english))
                    .font(scaledFont(28, weight: .medium))
                    .foregroundColor(store.palette.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if let description {
                    Text(store.tr(description.0, description.1))
                        .font(scaledFont(23))
                        .foregroundColor(store.palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minWidth: 400, maxWidth: 600, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 16)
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
            .font(scaledFont(25))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @MainActor
    private func subheader(_ arabic: String, _ english: String) -> some View {
        Text(store.tr(arabic, english))
            .font(scaledFont(31, weight: .bold))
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
                          popup: SettingsPopup,
                          focusID: String? = nil,
                          isDisabled: Bool = false) -> some View {
        row(arabic, english, description: description) {
            popupRowButton(value: value, popup: popup,
                           focusID: focusID)
                .disabled(isDisabled)
                .opacity(isDisabled ? 0.45 : 1)
        }
    }

    /// The value button on a popup row. Same size on every row so
    /// Appearance & Language (and every other section) reads as one
    /// consistent list — no oversized options. Focus is scale +
    /// accent ring (WamdaFocusButtonStyle); the resting border is
    /// neutral so the accent stays on the cursor only.
    @MainActor
    @ViewBuilder
    private func popupRowButton(value: String,
                                popup: SettingsPopup,
                                focusID: String?) -> some View {
        let button = Button {
            activePopup = popup
        } label: {
            HStack(spacing: 14) {
                Text(value)
                    .font(scaledFont(26, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundColor(store.palette.secondaryText)
            }
            .foregroundColor(store.palette.primaryText)
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .frame(minWidth: 360, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16,
                                         style: .continuous)
                            .stroke(Color.white.opacity(0.14),
                                    lineWidth: 1)))
        }
        .buttonStyle(WamdaFocusButtonStyle(
            cornerRadius: 16, scale: 1.03))
        if let focusID {
            button.focused($contentFocus, equals: focusID)
        } else {
            button
        }
    }

    // MARK: Profiles

    @MainActor
    private var profilesSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("الملفات الشخصية", "Profiles")
            if store.isGuestMode {
                // Guest-mode end button (item 1): also in the
                // section list, so it is reachable from anywhere
                // in Settings.
                HStack(spacing: 24) {
                    Label(store.tr(
                        "وضع الضيف مفعّل — ما ينحفظ تاريخ ولا قائمة ولا تقييم",
                        "Guest mode is on — no history, list, or ratings saved"),
                          systemImage: "person.crop.circle.badge.questionmark")
                        .font(scaledFont(27, weight: .semibold))
                        .foregroundColor(store.palette.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(store.tr("إنهاء وضع الضيف",
                                    "Exit Guest Mode")) {
                        store.exitGuestMode()
                        statusMessage = store.tr(
                            "انتهى وضع الضيف", "Guest mode ended")
                    }
                }
                .padding(24)
                .background(store.palette.surface)
                .cornerRadius(18)
            }
            HStack(spacing: 24) {
                ForEach(store.profiles) { profile in
                    Button {
                        store.requestSwitchProfile(to: profile.id)
                    } label: {
                        VStack(spacing: 10) {
                            ProfileAvatarView(avatar: profile.avatar, size: 88)
                            Text(profile.name)
                                .font(scaledFont(
                                    26,
                                    weight: profile.id
                                        == store.activeProfileID
                                        ? .bold : .regular))
                        }
                        // Accent stays on the cursor/selection ring,
                        // never on the name text.
                        .foregroundColor(store.palette.primaryText)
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
                Button(store.tr("OK — إضافة ملف", "OK — Add Profile")) {
                    store.addProfile(name: newProfileName)
                    newProfileName = ""
                }
                .disabled(newProfileName
                    .trimmingCharacters(in: .whitespaces).isEmpty)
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
                                                 ? store.palette.primaryText
                                                 : store.palette.secondaryText)
                        }
                        .padding(14)
                        .background(store.palette.surface)
                        .cornerRadius(18)
                    }
                    .buttonStyle(WamdaFocusButtonStyle(
                        cornerRadius: 18, scale: 1.05))
                }
            }
        }
    }

    // MARK: Appearance

    /// Appearance & Language: every choice is one consistent row
    /// showing its current value; pressing it opens a popup with
    /// the choices (item 14). No inline expanding pickers, no
    /// oversized theme cards in the list (item 4) — theme previews
    /// live inside the theme popup.
    @MainActor
    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            Group {
            sectionTitle("المظهر واللغة", "Appearance & Language")
            note("اضغط أي إعداد وتفتح نافذة صغيرة بالاختيارات — القيمة الحالية مكتوبة على الصف نفسه.",
                 "Select any setting and a small popup opens with the choices — the current value is shown on the row.")

            popupRow("لغة الواجهة", "UI Language",
                     value: store.settings.language.label,
                     popup: .language,
                     focusID: "first.appearance")
            popupRow("الثيم", "Theme",
                     value: store.settings.autoThemeEnabled
                         ? store.tr("تلقائي حسب الوقت",
                                    "Auto by time")
                         : store.tr(store.settings.theme.labelArabic,
                                    store.settings.theme.labelEnglish),
                     description: ("لكل ثيم شخصيته: الخلفية وحواف البطاقات وحركة المؤشر، مو بس اللون. المعاينات داخل النافذة.",
                                   "Each theme has its own character: background, card corners and cursor motion — not just colour. Previews are inside the popup."),
                     popup: .theme)
            popupRow("لون التمييز", "Accent Color",
                     value: accentLabel,
                     description: ("يغيّر لون المؤشر وحلقته فقط — لون النص تحت المؤشر يبقى مثل ما هو.",
                                   "Changes only the cursor and its ring — text under the cursor keeps its colour."),
                     popup: .accent)
            row("لون مخصص (Hex)", "Custom Color (Hex)") {
                HStack(spacing: 20) {
                    TextField("#FFB43C", text: $customAccentHex)
                        .frame(width: 320)
                    Button(store.tr("OK — تطبيق اللون",
                                    "OK — Apply Color")) {
                        if Color(hex: customAccentHex) != nil {
                            store.settings.accentHex = customAccentHex
                            statusMessage = store.tr("تم تطبيق اللون", "Color applied")
                        } else {
                            statusMessage = store.tr(
                                "صيغة اللون غير صالحة، مثال: #FFB43C",
                                "Invalid hex color, e.g. #FFB43C")
                        }
                    }
                    .disabled(customAccentHex
                        .trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            popupRow("لون الخلفية", "Background Color",
                     value: backgroundLabel,
                     popup: .background)
            popupRow("خط الواجهة", "UI Font",
                     value: store.settings.fontChoice.label,
                     description: ("خطوط حقيقية من نظام tvOS، العربية أولًا. تظهر معاينة قبل التأكيد.",
                                   "Real tvOS fonts, Arabic-capable first. A preview shows before you confirm."),
                     popup: .uiFont,
                     focusID: "aboveTextSize")
            }
            Group {
            // Numeric text size 30-200% (item 11): focus the pill
            // and step with the remote's left/right arrows.
            row("حجم النص", "Text Size",
                description: ("من ٣٠٪ إلى ٢٠٠٪. وقّف المؤشر على الرقم وحرّك يمين/يسار بالريموت (±٥٪)، والضغط يعيد ١٠٠٪. المعاينة تحت تتغير مباشرة.",
                              "30% to 200%. Focus the number and press left/right on the remote (±5%); select resets to 100%. The preview below updates live.")) {
                Button {
                    setTextSizePercent(100)
                } label: {
                    HStack(spacing: 22) {
                        Image(systemName: "chevron.left")
                        Image(systemName: "minus")
                        Text("\(store.settings.textSizePercent)٪")
                            .font(scaledFont(34, weight: .bold))
                            .frame(width: 130)
                        Image(systemName: "plus")
                        Image(systemName: "chevron.right")
                    }
                    .font(.system(size: 26, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 14)
                    .background(
                        RoundedRectangle(cornerRadius: 16,
                                         style: .continuous)
                            .fill(Color.white.opacity(0.08))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16,
                                                 style: .continuous)
                                    .stroke(Color.white.opacity(0.14),
                                            lineWidth: 1)))
                    // Physical left = smaller, right = bigger,
                    // regardless of RTL layout.
                    .environment(\.layoutDirection, .leftToRight)
                }
                .buttonStyle(WamdaFocusButtonStyle(
                    cornerRadius: 16, scale: 1.03))
                .focused($contentFocus, equals: "textSize")
                .onMoveCommand { direction in
                    switch direction {
                    case .left:
                        setTextSizePercent(
                            store.settings.textSizePercent - 5)
                    case .right:
                        setTextSizePercent(
                            store.settings.textSizePercent + 5)
                    case .up:
                        contentFocus = "aboveTextSize"
                    case .down:
                        contentFocus = "belowTextSize"
                    @unknown default:
                        break
                    }
                }
            }
            Text(store.tr("معاينة: Wamda — أفلام ومسلسلات من إضافاتك",
                          "Preview: Wamda — movies & shows from your add-ons"))
                .font(store.settings.fontChoice.font(
                    size: 34 * store.settings.textScale,
                    weight: .semibold))
                .foregroundColor(store.palette.primaryText)
                .fixedSize(horizontal: false, vertical: true)

            row("أسود إضافي لشاشات OLED", "OLED Extra Black",
                description: ("خلفية سوداء حقيقية تطفئ بكسلات OLED فوق أي ثيم. الكثافة الكاملة = أسود تام.",
                              "True-black background that turns OLED pixels off, on top of any theme. Full intensity = pure black.")) {
                Toggle("", isOn: bind(\.oledExtraBlack)).labelsHidden()
                    .focused($contentFocus, equals: "belowTextSize")
            }
            if store.settings.oledExtraBlack {
                popupRow("كثافة الأسود", "Black Intensity",
                         value: oledIntensityLabel,
                         popup: .oledIntensity)
            }
            popupRow("شريط التنقل", "Navigation Bar",
                     value: navigationLabel(store.settings.navigationStyle),
                     description: ("جانبي على الطرف، أو شريط أفقي أعلى الشاشة، أو بدون شريط.",
                                   "Sidebar at the edge, a horizontal top bar, or no bar."),
                     popup: .navigation)
            }
            Group {
            row("إظهار الساعة", "Show Clock") {
                Toggle("", isOn: bind(\.showClock)).labelsHidden()
            }
            if store.settings.showClock {
                popupRow("مكان الساعة", "Clock Position",
                         value: clockPositionLabel(
                            store.settings.clockPosition),
                         popup: .clockPosition)
            }
            row("الثيم التلقائي حسب الوقت", "Auto Theme by Time",
                description: ("يتجاوز اختيار الثيم اليدوي وقت تفعيله ويتبدل وحده حسب الساعة.",
                              "Overrides the manual theme while enabled and switches by the clock.")) {
                Toggle("", isOn: bind(\.autoThemeEnabled)).labelsHidden()
            }
            if store.settings.autoThemeEnabled {
                popupRow("ثيم النهار", "Day Theme",
                         value: store.tr(
                            store.settings.dayTheme.labelArabic,
                            store.settings.dayTheme.labelEnglish),
                         popup: .dayTheme)
                popupRow("يبدأ ثيم النهار الساعة", "Day Theme Starts",
                         value: hourLabel(store.settings.dayThemeStartHour),
                         popup: .dayHour)
                popupRow("ثيم المساء", "Evening Theme",
                         value: store.tr(
                            store.settings.eveningTheme.labelArabic,
                            store.settings.eveningTheme.labelEnglish),
                         popup: .eveningTheme)
                popupRow("يبدأ ثيم المساء الساعة",
                         "Evening Theme Starts",
                         value: hourLabel(
                            store.settings.eveningThemeStartHour),
                         popup: .eveningHour)
            }
            popupRow("شاشة التوقف", "Screensaver",
                     value: screensaverLabel(
                        store.settings.screensaverMinutes),
                     description: ("بعد الخمول تعرض بوسترات قائمتك ببطء مع الساعة؛ أي ضغطة بالريموت تطلع منها، وما تظهر أثناء التشغيل أبدًا. الخروج منها يرجعك لنفس مكانك في الإعدادات.",
                                   "After idle time it slowly crossfades your list posters with a clock; any remote press exits, it never appears during playback, and exiting returns you to the same place in Settings."),
                     popup: .screensaver)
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
                     popup: .navigation,
                     focusID: "first.layout")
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
                    .focused($contentFocus, equals: "first.home")
            }
            trailerPreviewDelayRow(
                description: ("إذا وقف المؤشر على بوستر أو البانر الرئيسي هذي المدة، يشتغل إعلان العمل صامتًا في البانر (روابط مباشرة فقط؛ إعلانات يوتيوب ما تشتغل داخل Wamda). يوقف أول ما يتحرك المؤشر.",
                              "When focus rests on a poster or the hero for this long, the trailer plays muted in the hero (direct streams only; YouTube trailers can't play in Wamda). It stops as soon as focus moves."))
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

            popupRow("تخطيط التفاصيل", "Detail Layout",
                     value: detailLayoutLabel(store.settings.detailLayout),
                     popup: .detailLayout,
                     focusID: "first.detail")

            row("إخفاء الحرق", "Hide Spoilers") {
                Toggle("", isOn: bind(\.hideSpoilers)).labelsHidden()
            }

            popupRow("حجم الترجمة", "Subtitle Size",
                     value: subtitleSizeLabel(store.settings.subtitleSize),
                     popup: .subtitleSize)

            popupRow("خط الترجمة", "Subtitle Font",
                     value: store.settings.subtitleFontChoice.label,
                     description: ("نفس قائمة خطوط tvOS، مع معاينة سطر ترجمة عربي وإنجليزي قبل التأكيد.",
                                   "Same tvOS font list, with an Arabic + English subtitle preview before confirming."),
                     popup: .subtitleFont)
            popupRow("لون الترجمة", "Subtitle Color",
                     value: subtitleColorLabel(
                        store.settings.subtitleColorHex),
                     popup: .subtitleColor)

            row("خلفية الترجمة", "Subtitle Background") {
                Toggle("", isOn: bind(\.subtitleBackground)).labelsHidden()
            }

            popupRow("مكان الترجمة", "Subtitle Position",
                     value: subtitlePositionLabel(
                        store.settings.subtitlePosition),
                     popup: .subtitlePosition)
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

            popupRow("المشغّل المفضل", "Preferred Player",
                     value: playerLabel(store.settings.playerPreference),
                     description: ("اضغط لعرض شرح كل مشغّل: تلقائي، السريع (Apple)، مشغّل الريمكس، أو Infuse الخارجي.",
                                   "Select for an explanation of each player: Auto, Fast (Apple), the remux player, or external Infuse."),
                     popup: .player,
                     focusID: "first.playback")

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

            popupRow("الجودة المفضلة", "Preferred Quality",
                     value: qualityLabel(store.settings.preferredQuality),
                     description: ("الجودة اللي يفضّلها التشغيل الذكي عند اختيار رابط. تلقائي = الأفضل المتوفر.",
                                   "Quality Smart Play prefers when picking a stream. Auto = best available."),
                     popup: .quality)

            }
            Group {
            popupRow("لغة الصوت المفضلة", "Preferred Audio",
                     value: languageCodeLabel(
                        store.settings.preferredAudioLanguage),
                     description: ("مسار الصوت اللي يُختار تلقائيًا إذا توفر بأكثر من لغة.",
                                   "Audio track picked automatically when several languages exist."),
                     popup: .audioLanguage)
            popupRow("لغة الترجمة المفضلة", "Preferred Subtitles",
                     value: languageCodeLabel(
                        store.settings.preferredSubtitleLanguage),
                     description: ("لغة الترجمة اللي تُفعَّل تلقائيًا عند بدء التشغيل.",
                                   "Subtitle language enabled automatically on playback."),
                     popup: .subtitleLanguage)

            Text(store.tr(
                "إعدادات الريمكس 4K: ملفات ثقيلة (55–110 Mbps) مع Dolby Vision وHDR. لشاشتك LG C2: فعّل Match Content في إعدادات Apple TV (معدل الإطارات + النطاق الديناميكي) وخلِّ صيغة الإخراج 4K SDR عشان تتبدل الشاشة حسب العنوان، وفعّل HDMI Deep Color في التلفزيون.",
                "4K remux settings: heavy files (55–110 Mbps) with Dolby Vision and HDR. For your LG C2: enable Match Content on Apple TV (frame rate + dynamic range), keep output format at 4K SDR so the TV switches per title, and turn on HDMI Deep Color on the TV."))
                .foregroundColor(store.palette.secondaryText)

            subheader("ريمكس 4K والصورة", "4K Remux & Picture")
            popupRow("حجم التخزين المؤقت (البافر)", "Buffer Size",
                     value: bufferLabel(store.settings.bufferSize),
                     description: ("كم يسبق المشغّل التحميل قبل العرض. الأكبر أثبت مع الريمكس الثقيل لكنه يستهلك مساحة وشبكة أكثر.",
                                   "How far ahead the player buffers. Larger is steadier for heavy remux but uses more storage and network."),
                     popup: .buffer)

            subheader("الصوت", "Audio")
            popupRow("إخراج الصوت", "Audio Output",
                     value: audioOutputLabel(store.settings.audioOutput),
                     description: ("سماعات التلفزيون: مزج ستيريو واضح للحوار. الوضع الليلي يخفف الانفجارات. المحيطي وPCM للساوندبار أو الرسيفر.",
                                   "TV speakers: clear stereo dialogue mix. Night mode tames loud peaks. Surround/PCM for a soundbar or receiver."),
                     popup: .audioOutput)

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

            popupRow("ترميز الصوت المفضل", "Preferred Audio Codec",
                     value: audioCodecLabel(
                        store.settings.preferredAudioCodec),
                     description: ("إذا الملف فيه أكثر من مسار بنفس اللغة، هذا الترميز يُختار أولًا.",
                                   "When a file has several tracks in the same language, this codec is picked first."),
                     popup: .audioCodec)

            subheader("الترجمة والمطابقة", "Subtitles & Matching")
            popupRow("صيغة الترجمة المفضلة",
                     "Preferred Subtitle Format",
                     value: subtitleFormatLabel(
                        store.settings.subtitleFormat),
                     description: ("نصية (SRT/VTT) خفيفة وقابلة للتعديل، PGS صورية من أقراص Blu-ray، ASS بتنسيقات ملونة (أنمي غالبًا).",
                                   "Text (SRT/VTT) is light and adjustable, PGS is bitmap from Blu-ray, ASS has styled formatting (often anime)."),
                     popup: .subtitleFormat)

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

    // MARK: Sign-in / accounts (after the standalone sync section)

    @MainActor
    private var accountsSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            let _ = accountRefreshTick
            sectionTitle("تسجيل الدخول والحسابات", "Sign-In & Accounts")

            popupRow("الحساب النشط", "Active Account",
                     value: store.settings.activeProvider.label,
                     description: ("الحساب اللي تُزامَن إضافاته مع Wamda.",
                                   "The account whose add-ons sync with Wamda."),
                     popup: .activeProvider,
                     focusID: "first.accounts")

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
                    .frame(width: 640)
                // Explicit OK/confirm (item 3): saves to Keychain,
                // makes this the active Debrid service, then tests
                // the connection and reports the result inline.
                Button(debridBusyProvider == provider
                       ? store.tr("جارٍ التأكيد والاختبار…",
                                  "Confirming & testing…")
                       : store.tr("OK — تأكيد وحفظ المفتاح",
                                  "OK — Confirm & Save Key")) {
                    let key = keyInput.wrappedValue
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                    guard !key.isEmpty else { return }
                    DebridService.saveKey(key, for: provider)
                    keyInput.wrappedValue = ""
                    store.settings.debridProvider = provider
                    accountRefreshTick += 1
                    debridStatus[provider.rawValue] = store.tr(
                        "تم حفظ المفتاح في Keychain وصارت \(provider.label) هي الخدمة المستخدمة — جارٍ اختبار الاتصال…",
                        "Key saved to Keychain and \(provider.label) is now the active service — testing connection…")
                    Task { await testDebrid(provider) }
                }
                .disabled(keyInput.wrappedValue.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty
                    || debridBusyProvider != nil)
                Button(store.tr("اختبار الاتصال", "Test Connection")) {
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
                    .focused($contentFocus, equals: "first.addons")
                Button(isImportingAddon
                       ? store.tr("جارٍ الاستيراد…", "Importing…")
                       : store.tr("OK — استيراد الإضافة",
                                  "OK — Import Add-on")) {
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
                    .focused($contentFocus, equals: "first.sync")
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
                    Button(store.tr("OK — تأكيد وحفظ بيانات Trakt",
                                    "OK — Confirm & Save Trakt Credentials")) {
                        trakt.saveCredentials(
                            clientID: traktClientIDInput,
                            clientSecret: traktClientSecretInput)
                        traktClientIDInput = ""
                        traktClientSecretInput = ""
                        statusMessage = store.tr(
                            "تم حفظ بيانات Trakt بأمان في Keychain — اضغط «ربط Trakt» للاختبار والربط",
                            "Trakt credentials saved securely in the Keychain — tap Connect Trakt to test and link")
                    }
                    .disabled(traktClientIDInput
                        .trimmingCharacters(in: .whitespaces).isEmpty
                        || traktClientSecretInput
                        .trimmingCharacters(in: .whitespaces).isEmpty)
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
                    .frame(width: 560)
                Button(store.tr("OK — تأكيد وحفظ الرمز",
                                "OK — Confirm & Save Token")) {
                    let token = tmdbTokenInput
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                    guard !token.isEmpty else { return }
                    KeychainStore.save(token, for: KeychainStore.Keys.tmdbToken)
                    tmdbTokenInput = ""
                    RatingsService.clearCache()
                    ratingStatusTick += 1
                    statusMessage = store.tr(
                        "تم حفظ رمز TMDB — جارٍ اختبار الاتصال…",
                        "TMDB token saved — testing connection…")
                    Task { @MainActor in
                        let result = await RatingsService.testTMDB()
                        switch result {
                        case .ok:
                            statusMessage = store.tr(
                                "رمز TMDB شغال ✓",
                                "TMDB token works ✓")
                        case .notLinked:
                            statusMessage = store.tr(
                                "ما في رمز TMDB محفوظ بعد",
                                "No TMDB token saved yet")
                        case .failed(let reason):
                            statusMessage = store.tr(
                                "فشل اختبار TMDB: \(reason) — تأكد من الرمز",
                                "TMDB test failed: \(reason) — check the token")
                        }
                    }
                }
                .disabled(tmdbTokenInput
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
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
            note("ميزات اختيارية داخل Wamda نفسها — مو إضافات محتوى. اضغط أي إعداد لعرض اختياراته، وفعّل اللي يناسبك وخلّ الباقي.",
                 "Optional built-in Wamda features — not content add-ons. Select any setting to see its choices; enable what suits you.")
            subheader("الروابط والتشغيل الذكي", "Streams & Smart Play")

            popupRow("ترتيب الروابط الافتراضي", "Default Stream Sort",
                     value: streamSortLabel(store.settings.streamSortOrder),
                     popup: .streamSort,
                     focusID: "first.extras")
            row("تفضيل الريمكس", "Prefer Remux") {
                Toggle("", isOn: bind(\.preferRemuxStreams))
                    .labelsHidden()
            }
            row("تفضيل Dolby Vision", "Prefer Dolby Vision") {
                Toggle("", isOn: bind(\.preferDolbyVision))
                    .labelsHidden()
            }
            popupRow("أقصى حجم رابط", "Max Stream Size",
                     value: maxStreamSizeLabel(
                        store.settings.maxStreamSizeGB),
                     popup: .maxStreamSize)
            }
            Group {
            Text(store.tr(
                "زر «تشغيل ذكي» في صفحة التفاصيل يختار أفضل رابط حسب هذه التفضيلات ولغة الصوت والجودة المفضلة، ويعرض شارات توضح سبب الاختيار.",
                "Smart Play on the detail page picks the best stream by these preferences plus preferred audio language and quality, with badges explaining the pick."))
                .foregroundColor(store.palette.secondaryText)

            popupRow("إزاحة الترجمة الافتراضية",
                     "Default Subtitle Offset",
                     value: offsetLabel(store.settings.subtitleOffsetMs),
                     popup: .subtitleOffset)
            popupRow("إزاحة الصوت الافتراضية", "Default Audio Offset",
                     value: offsetLabel(store.settings.audioOffsetMs),
                     popup: .audioOffset)
            Text(store.tr(
                "الإزاحة لكل عنوان تُضبط من أدوات المشغّل وتُحفظ له. إزاحة الصوت والترجمة المدمجة تشتغل في مشغّل الريمكس؛ المشغّل السريع (Apple) ما يدعم تأخير الصوت.",
                "Per-title offsets are set in the player tools and saved per title. Audio and embedded-subtitle offsets work in the remux player; the fast Apple player cannot delay audio."))
                .foregroundColor(store.palette.secondaryText)

            row("إظهار إحصائيات التشغيل", "Playback Stats Overlay") {
                Toggle("", isOn: bind(\.showPlaybackStats))
                    .labelsHidden()
            }
            popupRow("سرعة التشغيل الافتراضية",
                     "Default Playback Speed",
                     value: speedLabel(store.settings.defaultPlaybackSpeed),
                     popup: .playbackSpeed)
            }
            Group {
            subheader("وضع السينما وتخطي المقدمة والملخص والنهاية",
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
            popupRow("وضع تخطي المقدمة", "Skip Intro Mode",
                     value: skipModeLabel(store.settings.skipIntroMode),
                     popup: .skipIntroMode,
                     isDisabled: !store.settings.skipIntroEnabled)
            row("تخطي الملخص", "Skip Recap") {
                Toggle("", isOn: bind(\.skipRecapEnabled))
                    .labelsHidden()
            }
            }
            Group {
            popupRow("وضع تخطي الملخص", "Skip Recap Mode",
                     value: skipModeLabel(store.settings.skipRecapMode),
                     popup: .skipRecapMode,
                     isDisabled: !store.settings.skipRecapEnabled)
            row("تخطي النهاية", "Skip Outro") {
                Toggle("", isOn: bind(\.skipOutroEnabled))
                    .labelsHidden()
            }
            popupRow("وضع تخطي النهاية", "Skip Outro Mode",
                     value: skipModeLabel(store.settings.skipOutroMode),
                     popup: .skipOutroMode,
                     isDisabled: !store.settings.skipOutroEnabled)
            row("تعلم مواضع التخطي لكل مسلسل", "Learn Skip Positions") {
                Toggle("", isOn: bind(\.smartSkipEnabled))
                    .labelsHidden()
            }
            Text(store.tr(
                "الأزرار تظهر داخل المشغّل: «تخطي الملخص» في أول الحلقة، «تخطي المقدمة» بعدها، و«تخطي النهاية» قرب الختام وتنقلك للحلقة التالية إذا وجدت. المواضع تُكتشف أولًا من فصول/علامات الملف إن وجدت، ثم من مواضع تعلّمها Wamda من تخطياتك لكل مسلسل، وإلا أزرار افتراضية (ملخص أول ٩٠ ثانية، مقدمة مبكرًا، نهاية آخر دقيقتين). الوضع التلقائي يطبق فقط المواضع المكتشفة أو المتعلمة، ما يخمّن.",
                "In-player buttons: Skip Recap at the start, Skip Intro after it, Skip Outro near the credits (jumps to the next episode when available). Positions come first from stream chapter/metadata markers, then per-show timings Wamda learns from your skips, else default buttons (recap first ~90s, intro early, outro last ~2 min). Automatic mode only applies detected/learned positions — it never guesses."))
                .foregroundColor(store.palette.secondaryText)

            subheader("فلاتر التشغيل التلقائي",
                         "Auto-Play Quality Filters")
            popupRow("أقل جودة", "Minimum Quality",
                     value: qualityRankLabel(
                        store.settings.autoMinQualityRank,
                        allowNone: true),
                     popup: .autoMinQuality)
            }
            Group {
            popupRow("أقصى جودة", "Maximum Quality",
                     value: qualityRankLabel(
                        store.settings.autoMaxQualityRank,
                        allowNone: false),
                     popup: .autoMaxQuality)
            row("ريمكس 4K فقط", "Only 4K Remux") {
                Toggle("", isOn: bind(\.autoOnly4KRemux))
                    .labelsHidden()
            }
            row("استبعاد الجودة الرديئة (CAM/TS/SD)",
                "Exclude Low Quality (CAM/TS/SD)") {
                Toggle("", isOn: bind(\.autoExcludeLowQuality))
                    .labelsHidden()
            }
            popupRow("نوع HDR المفضل", "Preferred HDR",
                     value: hdrLabel(store.settings.autoPreferredHDR),
                     popup: .autoHDR)
            Text(store.tr(
                "هذه الفلاتر تحكم زر التشغيل الذكي فقط، مع أقصى حجم رابط فوق. إذا ما طابق أي رابط، يشرح لك التطبيق وتقدر تختار يدويًا من القائمة دائمًا. قياس السرعة موجود في صفحة التفاصيل ويسحب عيّنة من رابط عندك بدون خدمة خارجية.",
                "These filters govern Smart Play only, together with max stream size above. If nothing matches, the app explains and manual choice always remains. The speed test lives on the detail page and samples your own stream, no external service."))
                .foregroundColor(store.palette.secondaryText)

            subheader("ربط خدمات التقييم", "Link Rating Services")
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
                Button(store.tr("OK — تأكيد وربط المفتاح",
                                "OK — Confirm & Link Key")) {
                    let key = omdbKeyInput.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    guard !key.isEmpty else { return }
                    KeychainStore.save(
                        key, for: KeychainStore.Keys.omdbAPIKey)
                    omdbKeyInput = ""
                    RatingsService.clearCache()
                    ratingStatusTick += 1
                    statusMessage = store.tr(
                        "تم ربط OMDb — جارٍ اختبار الاتصال…",
                        "OMDb linked — testing connection…")
                    Task { @MainActor in
                        let result = await RatingsService.testOMDb()
                        switch result {
                        case .ok(let detail):
                            ratingTestText["omdb"] = store.tr(
                                "الربط شغال ✓ (\(detail))",
                                "Connection works ✓ (\(detail))")
                        case .notLinked:
                            ratingTestText["omdb"] = store.tr(
                                "ما في مفتاح مربوط بعد",
                                "No key linked yet")
                        case .failed(let reason):
                            ratingTestText["omdb"] = store.tr(
                                "فشل الاختبار: \(reason) — تأكد من المفتاح",
                                "Test failed: \(reason) — check the key")
                        }
                    }
                }
                .disabled(omdbKeyInput
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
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
                Button(store.tr("OK — تأكيد وربط الرمز",
                                "OK — Confirm & Link Token")) {
                    let token = ratingTMDBInput
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                    guard !token.isEmpty else { return }
                    KeychainStore.save(
                        token, for: KeychainStore.Keys.tmdbToken)
                    ratingTMDBInput = ""
                    RatingsService.clearCache()
                    ratingStatusTick += 1
                    statusMessage = store.tr(
                        "تم ربط TMDB — جارٍ اختبار الاتصال…",
                        "TMDB linked — testing connection…")
                    Task { @MainActor in
                        let result = await RatingsService.testTMDB()
                        switch result {
                        case .ok(let detail):
                            ratingTestText["tmdb"] = store.tr(
                                "الربط شغال ✓ (\(detail))",
                                "Connection works ✓ (\(detail))")
                        case .notLinked:
                            ratingTestText["tmdb"] = store.tr(
                                "ما في رمز مربوط بعد",
                                "No token linked yet")
                        case .failed(let reason):
                            ratingTestText["tmdb"] = store.tr(
                                "فشل الاختبار: \(reason) — تأكد من الرمز",
                                "Test failed: \(reason) — check the token")
                        }
                    }
                }
                .disabled(ratingTMDBInput
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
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

            subheader("قائمتي والتنبيهات", "My List & Notifications")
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

            subheader("الرقم السري ووضع الأطفال",
                         "PIN & Kids Mode")
            }
            Group {
            HStack(spacing: 24) {
                SecureField(store.tr("رقم سري من ٤ أرقام للملف الحالي",
                                     "4-digit PIN for current profile"),
                            text: $pinInput)
                    .frame(width: 620)
                Button(store.tr("OK — تأكيد الرقم السري",
                                "OK — Confirm PIN")) {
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
            popupRow("أقصى تصنيف عمري للأطفال",
                     "Kids Max Certification",
                     value: kidsCertLabel(
                        store.settings.kidsMaxCertification),
                     popup: .kidsCertification)
            Text(store.tr(
                "الرقم السري يُحفظ مشفّرًا (hash) في Keychain. ملف الأطفال: الخروج منه وفتح الإعدادات يحتاجان رقمًا سريًا من ملف غير أطفال، والعناوين ذات التصنيف العمري المعروف فوق الحد تُخفى (التصنيف غير المعروف يبقى ظاهرًا لأن أغلب الإضافات ما توفره). عيّن الرقم السري على ملفك أنت أولًا قبل تفعيل ملف الأطفال.",
                "The PIN is stored hashed in the Keychain. Kids profile: leaving it and opening Settings require a PIN from a non-kids profile, and titles with a known certification above the limit are hidden (unknown certification stays visible — most add-ons omit it). Set a PIN on your own profile before enabling a kids profile."))
                .foregroundColor(store.palette.secondaryText)
            }
        }
    }

    /// Rating-source toggle binding: flipping a source drops the
    /// cached ratings immediately, so the detail-page boxes
    /// reflect the new linked/enabled state on next open instead
    /// of serving a stale partial row for up to 7 days.
    @MainActor
    private func ratingBinding(
        _ keyPath: WritableKeyPath<CustomizationSettings, Bool>)
        -> Binding<Bool> {
        Binding(
            get: { MainActor.assumeIsolated {
                store.settings[keyPath: keyPath] } },
            set: { newValue in
                MainActor.assumeIsolated {
                    store.settings[keyPath: keyPath] = newValue
                    RatingsService.clearCache()
                    ratingStatusTick += 1
                }
            })
    }

    /// Per-service enable toggle + clear linked status.
    /// `ratingStatusTick` is read so rows refresh after key changes.
    @MainActor
    private var ratingServiceRows: some View {
        let _ = ratingStatusTick
        return VStack(alignment: .leading, spacing: 24) {
            ratingRow("IMDb", source: .imdb,
                      binding: ratingBinding(\.showIMDbRating),
                      linkedText: ("مربوط عبر OMDb (وإلا من بيانات الإضافة)",
                                   "Linked via OMDb (otherwise from add-on data)"),
                      unlinkedText: ("بدون مفتاح OMDb — يظهر من بيانات الإضافة فقط",
                                     "No OMDb key — add-on data only"))
            ratingRow("Rotten Tomatoes", source: .rottenTomatoes,
                      binding: ratingBinding(\.showRottenTomatoesRating),
                      linkedText: ("مربوط عبر OMDb", "Linked via OMDb"),
                      unlinkedText: ("يحتاج مفتاح OMDb تحت",
                                     "Needs the OMDb key below"))
            ratingRow("Metacritic", source: .metacritic,
                      binding: ratingBinding(\.showMetacriticRating),
                      linkedText: ("مربوط عبر OMDb", "Linked via OMDb"),
                      unlinkedText: ("يحتاج مفتاح OMDb تحت",
                                     "Needs the OMDb key below"))
            ratingRow("Trakt", source: .trakt,
                      binding: ratingBinding(\.showTraktRating),
                      linkedText: ("الحساب مربوط", "Account linked"),
                      unlinkedText: ("الحساب غير مربوط (قسم المزامنة)",
                                     "Account not linked (Sync section)"))
            ratingRow("TMDB", source: .tmdb,
                      binding: ratingBinding(\.showTMDBRating),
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
            // Honest copy: local app storage only. No iCloud claim —
            // iCloud backup is deferred to a future update, and tvOS
            // has no Files app / document picker to move the file.
            note("وين ينحفظ الملف؟ داخل مساحة التطبيق على هذا الجهاز فقط، باسم wamda-settings.json — ما في iCloud ولا تطبيق ملفات على tvOS، فالتصدير والاستيراد يشتغلون على نفس الجهاز، وما تقدر تنقل الملف لجهاز ثاني من داخل التطبيق حاليًا. ما نعرض الكود الخام على الشاشة.",
                 "Where does the file live? Inside the app's storage on this device only, as wamda-settings.json — there is no iCloud and no Files app on tvOS, so export/import work on this same device and the file cannot be moved to another device from inside the app yet. Raw code is never shown on screen.")
            HStack(spacing: 24) {
                Button(store.tr("تصدير الإعدادات", "Export Settings")) {
                    importArmed = false
                    exportSettings()
                }
                .focused($contentFocus, equals: "first.importExport")
                Button(importArmed
                       ? store.tr("OK — تأكيد الاستيراد واستبدال إعداداتي",
                                  "OK — Confirm Import & Replace My Settings")
                       : store.tr("استيراد الإعدادات", "Import Settings")) {
                    if importArmed {
                        importArmed = false
                        importSettings()
                    } else {
                        // Guard first, confirm second: never replace
                        // settings from an empty/missing file, and
                        // never on a single accidental press.
                        if let problem = importFileProblem() {
                            exportStatus = problem
                        } else {
                            importArmed = true
                            exportStatus = store.tr(
                                "لقينا ملف إعدادات صالح. الاستيراد بيستبدل إعدادات الملف الحالي — اضغط OK للتأكيد، أو صدّر أولًا إذا تبي نسخة احتياطية.",
                                "Found a valid settings file. Importing will replace the current profile's settings — press OK to confirm, or export first if you want a backup.")
                        }
                    }
                }
                if importArmed {
                    Button(store.tr("إلغاء", "Cancel")) {
                        importArmed = false
                        exportStatus = nil
                    }
                }
            }
            if let exportStatus {
                Text(exportStatus)
                    .foregroundColor(store.palette.primaryText)
                    .font(scaledFont(26))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear { importArmed = false }
    }

    /// Pre-import guard: returns a plain-language problem, or nil
    /// when wamda-settings.json exists, is non-empty, and actually
    /// contains settings. An empty JSON object ({}) would decode
    /// to factory defaults through the tolerant decoder and wipe
    /// the profile's settings, so it is rejected here.
    @MainActor
    private func importFileProblem() -> String? {
        guard let dir = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first
        else {
            return store.tr(
                "ما قدرنا نوصل لمساحة التطبيق على هذا الجهاز.",
                "Could not reach the app's storage on this device.")
        }
        let url = dir.appendingPathComponent("wamda-settings.json")
        guard let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return store.tr(
                "ما لقينا ملف wamda-settings.json للاستيراد. صدّر أولًا من نفس الجهاز — الملف ينحفظ محليًا فقط، ما في iCloud.",
                "No wamda-settings.json found to import. Export first on this device — the file is stored locally only, there is no iCloud.")
        }
        guard let object = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any] else {
            return store.tr(
                "ملف الاستيراد مو JSON صالح، فما طبّقنا أي تغيير على إعداداتك.",
                "The import file is not valid JSON, so nothing was changed.")
        }
        // Empty object, or an object with no recognised settings
        // keys, must never reset the profile to defaults.
        let knownKeys: Set<String> = [
            "language", "theme", "accentHex", "navigationStyle",
            "posterShape", "posterSize", "fontChoice",
            "textSizePercent", "playerPreference",
            "preferredQuality", "homeRows"]
        guard !object.isEmpty,
              !knownKeys.isDisjoint(with: object.keys) else {
            return store.tr(
                "ملف الاستيراد فاضي أو ما فيه إعدادات معروفة، فما طبّقنا أي تغيير — إعداداتك الحالية محفوظة مثل ما هي.",
                "The import file is empty or contains no recognised settings, so nothing was applied — your current settings are untouched.")
        }
        return nil
    }

    @MainActor
    private func exportSettings() {
        let json = store.exportSettingsJSON()
        // Empty-JSON guard: "{}" / blank must never be written as
        // a "successful" backup that later resets settings.
        let trimmed = json.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard trimmed.count > 2 else {
            exportStatus = store.tr(
                "تعذر تجهيز ملف التصدير: الإعدادات طلعت فاضية، فما كتبنا أي ملف.",
                "Could not prepare the export file: settings came out empty, so no file was written.")
            return
        }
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
                "تم التصدير بنجاح داخل التطبيق على هذا الجهاز: \(url.lastPathComponent) (\(size) بايت). ما في نسخة iCloud.",
                "Exported inside the app on this device: \(url.lastPathComponent) (\(size) bytes). There is no iCloud copy.")
        } else {
            exportStatus = store.tr(
                "فشل حفظ ملف التصدير على الجهاز",
                "Failed to save the export file on this device")
        }
    }

    @MainActor
    private func importSettings() {
        if let problem = importFileProblem() {
            exportStatus = problem
            return
        }
        do {
            try store.importSettingsFromFile()
            RatingsService.clearCache()
            exportStatus = store.tr(
                "تم استيراد الإعدادات وتطبيقها",
                "Settings imported and applied")
        } catch {
            exportStatus = store.tr(
                "تعذر استيراد الإعدادات، وإعداداتك الحالية ما تغيرت. (\(error.localizedDescription))",
                "Could not import settings; your current settings are unchanged. (\(error.localizedDescription))")
        }
    }
}

/// Small popups for every choice setting (item 14): options appear
/// only after pressing the setting; the row shows the current value.
enum SettingsPopup: String, Identifiable {
    case navigation, posterShape, posterSize, posterQuality
    case oledIntensity, uiFont, subtitleFont, debridProvider
    case nuvioExplanation
    case language, theme, accent, background, clockPosition
    case dayTheme, eveningTheme, dayHour, eveningHour, screensaver
    case trailerDelay
    case detailLayout, subtitleSize, subtitleColor, subtitlePosition
    case player, quality, audioLanguage, subtitleLanguage
    case buffer, audioOutput, audioCodec, subtitleFormat
    case activeProvider
    case streamSort, maxStreamSize, subtitleOffset, audioOffset
    case playbackSpeed, skipIntroMode, skipRecapMode, skipOutroMode
    case autoMinQuality, autoMaxQuality, autoHDR, kidsCertification
    var id: String { rawValue }
}

/// One choice inside a popup, with an optional plain-language
/// explanation under its title.
private struct SettingsChoice {
    let title: String
    var detail: String? = nil
    let selected: Bool
    let action: @MainActor () -> Void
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

    // MARK: Value labels (current value shown on each row)

    var oledIntensityLabel: String {
        switch store.settings.oledBlackIntensity {
        case ..<0.6: return store.tr("خفيفة ٥٠٪", "Light 50%")
        case ..<0.9: return store.tr("قوية ٧٥٪", "Strong 75%")
        default: return store.tr("أسود تام ١٠٠٪", "True black 100%")
        }
    }

    var accentLabel: String {
        if let preset = ColorPresets.accents.first(
            where: { $0.hex == store.settings.accentHex }) {
            return preset.name
        }
        return store.settings.accentHex
    }

    var backgroundLabel: String {
        if let preset = ColorPresets.backgrounds.first(
            where: { $0.hex == store.settings.backgroundHex }) {
            return preset.name
        }
        return store.settings.backgroundHex
            ?? store.tr("حسب الثيم", "Theme default")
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

    func clockPositionLabel(_ position: ClockPosition) -> String {
        position == .right
            ? store.tr("يمين", "Right")
            : store.tr("يسار", "Left")
    }

    func hourLabel(_ hour: Int) -> String {
        String(format: "%02d:00", min(max(hour, 0), 23))
    }

    func screensaverLabel(_ minutes: Int) -> String {
        switch minutes {
        case 2: return store.tr("دقيقتان", "2 minutes")
        case 5: return store.tr("٥ دقائق", "5 minutes")
        case 10: return store.tr("١٠ دقائق", "10 minutes")
        default: return store.tr("إيقاف", "Off")
        }
    }

    func detailLayoutLabel(_ layout: DetailLayout) -> String {
        layout == .backdropFirst
            ? store.tr("خلفية كبيرة أولًا", "Backdrop First")
            : store.tr("ملصق أولًا", "Poster First")
    }

    func subtitleSizeLabel(_ size: TextSizeChoice) -> String {
        switch size {
        case .small: return store.tr("صغير", "Small")
        case .standard: return store.tr("قياسي", "Standard")
        case .large: return store.tr("كبير", "Large")
        }
    }

    func subtitleColorLabel(_ hex: String) -> String {
        switch hex {
        case "#FFFFFF": return store.tr("أبيض", "White")
        case "#FFE45C": return store.tr("أصفر", "Yellow")
        case "#7CFC9A": return store.tr("أخضر", "Green")
        case "#7CD4FC": return store.tr("سماوي", "Sky blue")
        default: return hex
        }
    }

    func subtitlePositionLabel(_ position: SubtitlePosition) -> String {
        switch position {
        case .bottom: return store.tr("أسفل الشاشة", "Bottom")
        case .lowerThird: return store.tr("الثلث السفلي", "Lower Third")
        case .center: return store.tr("الوسط", "Center")
        }
    }

    /// Preferred player names (item 13): each option is explained
    /// in the popup, in Arabic first.
    func playerLabel(_ player: PlayerPreference) -> String {
        switch player {
        case .auto:
            return store.tr("تلقائي حسب الرابط", "Auto per stream")
        case .native:
            return store.tr("السريع (Apple)", "Fast (Apple)")
        case .wideCompat:
            return store.tr("مشغّل الريمكس (4K/Dolby Vision)",
                            "Remux player (4K/Dolby Vision)")
        case .externalInfuse:
            return store.tr("مشغّل خارجي: Infuse",
                            "External player: Infuse")
        }
    }

    func playerDetail(_ player: PlayerPreference) -> String {
        switch player {
        case .auto:
            return store.tr(
                "الموصى به: Wamda تختار المشغّل المناسب لكل رابط بنفسها — السريع للروابط العادية، ومشغّل الريمكس للملفات الثقيلة Dolby Vision/HDR.",
                "Recommended: Wamda picks the right player per stream — Fast for regular streams, the remux player for heavy Dolby Vision/HDR files.")
        case .native:
            return store.tr(
                "مشغّل Apple الأصلي: الأسرع بدءًا والأخف، مناسب للروابط العادية MP4/HLS. ما يدعم ملفات الريمكس الثقيلة ولا بعض صيغ الصوت والترجمة المدمجة.",
                "Apple's native player: fastest to start, best for regular MP4/HLS streams. No heavy remux, and some embedded audio/subtitle formats are unsupported.")
        case .wideCompat:
            return store.tr(
                "مشغّل الريمكس: للملفات الثقيلة 4K مع Dolby Vision وHDR وTrueHD/DTS وترجمة PGS المدمجة. أثقل بدءًا من السريع لكنه الأقوى للجودة القصوى.",
                "The remux player: heavy 4K files with Dolby Vision, HDR, TrueHD/DTS and embedded PGS subtitles. Slower to start than Fast, strongest for maximum quality.")
        case .externalInfuse:
            return store.tr(
                "يفتح الرابط في تطبيق Infuse الخارجي إذا كان مثبّتًا، وترجع لـ Wamda بعده. تقدّم المشاهدة يتزامن عبر Trakt. الروابط اللي تحتاج هيدرز خاصة من الإضافة ممكن ما تشتغل فيه.",
                "Opens the stream in the external Infuse app when installed, then returns to Wamda. Progress syncs via Trakt. Streams needing custom add-on headers may fail there.")
        }
    }

    func qualityLabel(_ quality: QualityPreference) -> String {
        quality == .auto
            ? store.tr("تلقائي — الأفضل المتوفر", "Auto — best available")
            : quality.label
    }

    func languageCodeLabel(_ code: String) -> String {
        switch code {
        case "ar": return store.tr("العربية", "Arabic")
        case "en": return "English"
        case "original": return store.tr("الأصلية", "Original")
        default: return code
        }
    }

    func bufferLabel(_ buffer: BufferSizeChoice) -> String {
        switch buffer {
        case .standard:
            return store.tr("قياسي (٤٠ ثانية)", "Standard (~40s)")
        case .large:
            return store.tr("كبير (دقيقتان) — موصى به للريمكس",
                            "Large (~2 min) — recommended")
        case .maximum:
            return store.tr("أقصى (٥ دقائق)", "Maximum (~5 min)")
        }
    }

    func audioOutputLabel(_ output: AudioOutputPreference) -> String {
        switch output {
        case .tvSpeakers:
            return store.tr("سماعات التلفزيون (LG C2)",
                            "TV speakers (LG C2)")
        case .tvSpeakersNight:
            return store.tr("سماعات التلفزيون — وضع ليلي",
                            "TV speakers — night mode")
        case .surround:
            return store.tr("صوت محيطي (ساوندبار/رسيفر)",
                            "Surround (soundbar/receiver)")
        case .losslessPCM:
            return store.tr("PCM بدون فقدان", "Lossless PCM")
        }
    }

    func audioCodecLabel(_ codec: AudioCodecPreference) -> String {
        switch codec {
        case .auto: return store.tr("تلقائي", "Auto")
        case .trueHD: return "TrueHD"
        case .dts: return "DTS / DTS-HD"
        case .eac3: return "E-AC-3"
        }
    }

    func subtitleFormatLabel(_ format: SubtitleFormatPreference) -> String {
        switch format {
        case .auto: return store.tr("تلقائي", "Auto")
        case .text: return store.tr("نصية (SRT/VTT)", "Text (SRT/VTT)")
        case .pgs: return "PGS"
        case .ass: return "ASS"
        }
    }

    func streamSortLabel(_ order: StreamSortOrder) -> String {
        switch order {
        case .smart: return store.tr("ذكي (حسب تفضيلاتي)", "Smart")
        case .quality: return store.tr("الجودة", "Quality")
        case .size: return store.tr("الحجم", "Size")
        case .addonOrder: return store.tr("ترتيب الإضافات", "Add-on Order")
        }
    }

    func maxStreamSizeLabel(_ gb: Double) -> String {
        gb <= 0
            ? store.tr("بدون حد", "Unlimited")
            : "\(Int(gb)) GB"
    }

    func offsetLabel(_ ms: Int) -> String {
        ms == 0
            ? store.tr("بدون إزاحة", "None")
            : "\(ms) ms"
    }

    func speedLabel(_ speed: Double) -> String {
        String(format: "%.2gx", speed)
    }

    func skipModeLabel(_ mode: SkipSegmentMode) -> String {
        mode == .manual
            ? store.tr("يدوي (زر)", "Manual (button)")
            : store.tr("تلقائي", "Automatic")
    }

    func qualityRankLabel(_ rank: Int, allowNone: Bool) -> String {
        switch rank {
        case 2: return "720p"
        case 3: return "1080p"
        case 4: return "4K"
        default:
            return allowNone
                ? store.tr("بدون حد", "No minimum")
                : "4K"
        }
    }

    func hdrLabel(_ hdr: AutoHDRPreference) -> String {
        switch hdr {
        case .any: return store.tr("أي نوع", "Any")
        case .dolbyVision: return "Dolby Vision"
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .sdr: return "SDR"
        }
    }

    func kidsCertLabel(_ cert: KidsMaxCertification) -> String {
        switch cert {
        case .g: return "G"
        case .pg: return "PG"
        case .pg13: return "PG-13"
        case .r: return "R"
        }
    }

    // MARK: Theme preview cards (inside the theme popup)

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
            activePopup = nil
        } label: {
            VStack(alignment: .leading, spacing: 12) {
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
                                .frame(width: 56, height: 82)
                                .scaleEffect(index == 1
                                             ? theme.focusScale : 1.0)
                        }
                    }
                    .padding(16)
                }
                .frame(height: 124)
                .clipShape(RoundedRectangle(
                    cornerRadius: theme.cardCornerRadius,
                    style: .continuous))
                HStack(spacing: 14) {
                    Text(store.tr(theme.labelArabic, theme.labelEnglish))
                        .font(scaledFont(28, weight: .bold))
                        .foregroundColor(store.palette.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if isSelected {
                        Label(store.tr("الثيم الحالي", "Current theme"),
                              systemImage: "checkmark.circle.fill")
                            .foregroundColor(store.palette.primaryText)
                            .font(scaledFont(23, weight: .semibold))
                    }
                }
                Text(theme.characterArabic)
                    .font(scaledFont(21))
                    .foregroundColor(store.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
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
        .buttonStyle(WamdaFocusButtonStyle(
            cornerRadius: 22, scale: 1.02))
    }

    // MARK: Popup content

    /// Scrollable popup shell: choices scroll with the arrows past
    /// the first rows (font list, hours, offsets — items 12/14).
    /// The close button sits in the header so it is always one
    /// up-press away, however long the list is.
    @ViewBuilder
    func popupView(_ popup: SettingsPopup) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 20) {
                    Spacer(minLength: 0)
                    Button {
                        activePopup = nil
                    } label: {
                        Label(store.tr("إغلاق", "Close"),
                              systemImage: "xmark.circle.fill")
                            .font(scaledFont(25, weight: .semibold))
                            .foregroundColor(store.palette.primaryText)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 14,
                                                 style: .continuous)
                                    .fill(Color.white.opacity(0.08)))
                    }
                    .buttonStyle(WamdaFocusButtonStyle(
                        cornerRadius: 14, scale: 1.04))
                }
                popupContent(popup)
            }
            .padding(44)
            .frame(minWidth: 780, maxWidth: 980, alignment: .leading)
        }
        .frame(maxHeight: 880)
        .focusSection()
        .buttonStyle(WamdaFocusButtonStyle(
            cornerRadius: 16, scale: 1.02))
        .background(store.palette.background)
        .foregroundColor(store.palette.primaryText)
    }

    /// AnyView-erased on purpose: a 45-case ViewBuilder switch
    /// builds a huge buildEither type and can stall the
    /// type checker; erasure keeps each popup independent.
    func popupContent(_ popup: SettingsPopup) -> AnyView {
        switch popup {
        case .language:
            return AnyView(Group {
                choicePopup("لغة الواجهة", "UI Language",
                    AppLanguage.allCases.map { language in
                        SettingsChoice(
                            title: language.label,
                            selected: store.settings.language == language) {
                            store.settings.language = language
                        }
                    })
            })
        case .theme:
            return AnyView(Group {
                popupTitle("الثيم — لكل ثيم شخصيته",
                           "Theme — each has its own character")
                Text(store.tr(
                    "الثيمات تختلف في الخلفية وحواف البطاقات وحركة المؤشر، مو بس اللون. اضغط أي معاينة لتطبيقها فورًا.",
                    "Themes differ in background, card corners and cursor motion — not just colour. Select a preview to apply it instantly."))
                    .font(scaledFont(24))
                    .foregroundColor(store.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(AppTheme.allCases) { theme in
                    themePreviewCard(theme)
                }
            })
        case .accent:
            return AnyView(Group {
                popupTitle("لون التمييز", "Accent Color")
                Text(store.tr(
                    "يغيّر لون المؤشر وحلقته فقط — لون النص تحت المؤشر يبقى مثل ما هو.",
                    "Changes only the cursor and its ring — text under the cursor keeps its colour."))
                    .font(scaledFont(24))
                    .foregroundColor(store.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(ColorPresets.accents) { preset in
                    swatchButton(
                        title: preset.name,
                        hex: preset.hex ?? "",
                        selected: store.settings.accentHex == preset.hex) {
                        if let hex = preset.hex {
                            store.settings.accentHex = hex
                        }
                    }
                }
            })
        case .background:
            return AnyView(Group {
                choicePopup("لون الخلفية", "Background Color",
                    ColorPresets.backgrounds.map { preset in
                        SettingsChoice(
                            title: preset.name,
                            selected: store.settings.backgroundHex
                                == preset.hex) {
                            store.settings.backgroundHex = preset.hex
                        }
                    })
            })
        case .clockPosition:
            return AnyView(Group {
                choicePopup("مكان الساعة", "Clock Position", [
                    SettingsChoice(
                        title: clockPositionLabel(.right),
                        selected: store.settings.clockPosition == .right) {
                        store.settings.clockPosition = .right
                    },
                    SettingsChoice(
                        title: clockPositionLabel(.left),
                        selected: store.settings.clockPosition == .left) {
                        store.settings.clockPosition = .left
                    }
                ])
            })
        case .dayTheme:
            return AnyView(Group {
                themeChoicePopup("ثيم النهار", "Day Theme",
                                 current: store.settings.dayTheme) { theme in
                    store.settings.dayTheme = theme
                }
            })
        case .eveningTheme:
            return AnyView(Group {
                themeChoicePopup("ثيم المساء", "Evening Theme",
                                 current: store.settings.eveningTheme) { theme in
                    store.settings.eveningTheme = theme
                }
            })
        case .dayHour:
            return AnyView(Group {
                hourChoicePopup("يبدأ ثيم النهار الساعة",
                                "Day Theme Starts",
                                current: store.settings.dayThemeStartHour) {
                    store.settings.dayThemeStartHour = $0
                }
            })
        case .eveningHour:
            return AnyView(Group {
                hourChoicePopup("يبدأ ثيم المساء الساعة",
                                "Evening Theme Starts",
                                current: store.settings.eveningThemeStartHour) {
                    store.settings.eveningThemeStartHour = $0
                }
            })
        case .screensaver:
            return AnyView(Group {
                choicePopup("شاشة التوقف", "Screensaver",
                    [0, 2, 5, 10].map { minutes in
                        SettingsChoice(
                            title: screensaverLabel(minutes),
                            selected: store.settings.screensaverMinutes
                                == minutes) {
                            store.settings.screensaverMinutes = minutes
                        }
                    })
            })
        case .trailerDelay:
            return AnyView(Group {
                choicePopup("معاينة الإعلان عند التركيز",
                            "Trailer Preview on Focus",
                    TrailerPreviewDelay.allCases.map { delay in
                        SettingsChoice(
                            title: store.tr(delay.labelArabic,
                                            delay.labelEnglish),
                            selected: store.settings.trailerPreviewDelay
                                == delay) {
                            trailerPreviewDelayBinding.wrappedValue = delay
                        }
                    })
            })
        case .navigation:
            return AnyView(Group {
                choicePopup("شريط التنقل", "Navigation Bar",
                    NavigationStyle.allCases.map { style in
                        SettingsChoice(
                            title: navigationLabel(style),
                            selected: store.settings.navigationStyle
                                == style) {
                            store.settings.navigationStyle = style
                        }
                    })
            })
        case .posterShape:
            return AnyView(Group {
                choicePopup("شكل الملصق", "Poster Shape", [
                    SettingsChoice(
                        title: store.tr("عمودي", "Portrait"),
                        selected: store.settings.posterShape == .portrait) {
                        store.settings.posterShape = .portrait
                    },
                    SettingsChoice(
                        title: store.tr("أفقي", "Landscape"),
                        selected: store.settings.posterShape == .landscape) {
                        store.settings.posterShape = .landscape
                    }
                ])
            })
        case .posterSize:
            return AnyView(Group {
                choicePopup("حجم الملصق", "Poster Size",
                    PosterSize.allCases.map { size in
                        SettingsChoice(
                            title: posterSizeLabel(size),
                            selected: store.settings.posterSize == size) {
                            store.settings.posterSize = size
                        }
                    })
            })
        case .posterQuality:
            return AnyView(Group {
                choicePopup("جودة البوسترات", "Poster Quality",
                    PosterQuality.allCases.map { quality in
                        SettingsChoice(
                            title: posterQualityLabel(quality),
                            selected: store.settings.posterQuality
                                == quality) {
                            store.settings.posterQuality = quality
                        }
                    })
            })
        case .oledIntensity:
            return AnyView(Group {
                choicePopup("كثافة الأسود", "Black Intensity", [
                    SettingsChoice(
                        title: store.tr("خفيفة ٥٠٪", "Light 50%"),
                        selected: store.settings.oledBlackIntensity < 0.6) {
                        store.settings.oledBlackIntensity = 0.5
                    },
                    SettingsChoice(
                        title: store.tr("قوية ٧٥٪", "Strong 75%"),
                        selected: store.settings.oledBlackIntensity >= 0.6
                            && store.settings.oledBlackIntensity < 0.9) {
                        store.settings.oledBlackIntensity = 0.75
                    },
                    SettingsChoice(
                        title: store.tr("أسود تام ١٠٠٪", "True black 100%"),
                        selected: store.settings.oledBlackIntensity >= 0.9) {
                        store.settings.oledBlackIntensity = 1.0
                    }
                ])
            })
        case .uiFont:
            return AnyView(Group {
                fontPopup(isSubtitle: false)
            })
        case .subtitleFont:
            return AnyView(Group {
                fontPopup(isSubtitle: true)
            })
        case .detailLayout:
            return AnyView(Group {
                choicePopup("تخطيط التفاصيل", "Detail Layout",
                    DetailLayout.allCases.map { layout in
                        SettingsChoice(
                            title: detailLayoutLabel(layout),
                            selected: store.settings.detailLayout
                                == layout) {
                            store.settings.detailLayout = layout
                        }
                    })
            })
        case .subtitleSize:
            return AnyView(Group {
                choicePopup("حجم الترجمة", "Subtitle Size",
                    TextSizeChoice.allCases.map { size in
                        SettingsChoice(
                            title: subtitleSizeLabel(size),
                            selected: store.settings.subtitleSize == size) {
                            store.settings.subtitleSize = size
                        }
                    })
            })
        case .subtitleColor:
            return AnyView(Group {
                popupTitle("لون الترجمة", "Subtitle Color")
                ForEach(["#FFFFFF", "#FFE45C", "#7CFC9A", "#7CD4FC"],
                        id: \.self) { hex in
                    swatchButton(
                        title: subtitleColorLabel(hex),
                        hex: hex,
                        selected: store.settings.subtitleColorHex == hex) {
                        store.settings.subtitleColorHex = hex
                    }
                }
            })
        case .subtitlePosition:
            return AnyView(Group {
                choicePopup("مكان الترجمة", "Subtitle Position",
                    SubtitlePosition.allCases.map { position in
                        SettingsChoice(
                            title: subtitlePositionLabel(position),
                            selected: store.settings.subtitlePosition
                                == position) {
                            store.settings.subtitlePosition = position
                        }
                    })
            })
        case .player:
            return AnyView(Group {
                choicePopup("المشغّل المفضل", "Preferred Player",
                    PlayerPreference.allCases.map { player in
                        SettingsChoice(
                            title: playerLabel(player),
                            detail: playerDetail(player),
                            selected: store.settings.playerPreference
                                == player) {
                            store.settings.playerPreference = player
                        }
                    })
            })
        case .quality:
            return AnyView(Group {
                choicePopup("الجودة المفضلة", "Preferred Quality",
                    QualityPreference.allCases.map { quality in
                        SettingsChoice(
                            title: qualityLabel(quality),
                            selected: store.settings.preferredQuality
                                == quality) {
                            store.settings.preferredQuality = quality
                        }
                    })
            })
        case .audioLanguage:
            return AnyView(Group {
                languageChoicePopup(
                    "لغة الصوت المفضلة", "Preferred Audio",
                    current: store.settings.preferredAudioLanguage) {
                    store.settings.preferredAudioLanguage = $0
                }
            })
        case .subtitleLanguage:
            return AnyView(Group {
                languageChoicePopup(
                    "لغة الترجمة المفضلة", "Preferred Subtitles",
                    current: store.settings.preferredSubtitleLanguage) {
                    store.settings.preferredSubtitleLanguage = $0
                }
            })
        case .buffer:
            return AnyView(Group {
                choicePopup("حجم التخزين المؤقت (البافر)", "Buffer Size",
                    BufferSizeChoice.allCases.map { buffer in
                        SettingsChoice(
                            title: bufferLabel(buffer),
                            selected: store.settings.bufferSize == buffer) {
                            store.settings.bufferSize = buffer
                        }
                    })
            })
        case .audioOutput:
            return AnyView(Group {
                choicePopup("إخراج الصوت", "Audio Output",
                    AudioOutputPreference.allCases.map { output in
                        SettingsChoice(
                            title: audioOutputLabel(output),
                            selected: store.settings.audioOutput
                                == output) {
                            store.settings.audioOutput = output
                        }
                    })
            })
        case .audioCodec:
            return AnyView(Group {
                choicePopup("ترميز الصوت المفضل",
                            "Preferred Audio Codec",
                    AudioCodecPreference.allCases.map { codec in
                        SettingsChoice(
                            title: audioCodecLabel(codec),
                            selected: store.settings.preferredAudioCodec
                                == codec) {
                            store.settings.preferredAudioCodec = codec
                        }
                    })
            })
        case .subtitleFormat:
            return AnyView(Group {
                choicePopup("صيغة الترجمة المفضلة",
                            "Preferred Subtitle Format",
                    SubtitleFormatPreference.allCases.map { format in
                        SettingsChoice(
                            title: subtitleFormatLabel(format),
                            selected: store.settings.subtitleFormat
                                == format) {
                            store.settings.subtitleFormat = format
                        }
                    })
            })
        case .activeProvider:
            return AnyView(Group {
                choicePopup("الحساب النشط", "Active Account",
                    AccountProvider.allCases.map { provider in
                        SettingsChoice(
                            title: provider.label,
                            selected: store.settings.activeProvider
                                == provider) {
                            store.settings.activeProvider = provider
                        }
                    })
            })
        case .debridProvider:
            return AnyView(Group {
                choicePopup("خدمة Debrid", "Debrid Provider", [
                    SettingsChoice(
                        title: store.tr("بدون خدمة", "None"),
                        selected: store.settings.debridProvider == .none) {
                        store.settings.debridProvider = .none
                    },
                    SettingsChoice(
                        title: "Real-Debrid",
                        selected: store.settings.debridProvider
                            == .realDebrid) {
                        store.settings.debridProvider = .realDebrid
                    },
                    SettingsChoice(
                        title: "TorBox",
                        selected: store.settings.debridProvider
                            == .torBox) {
                        store.settings.debridProvider = .torBox
                    }
                ])
            })
        case .streamSort:
            return AnyView(Group {
                choicePopup("ترتيب الروابط الافتراضي",
                            "Default Stream Sort",
                    StreamSortOrder.allCases.map { order in
                        SettingsChoice(
                            title: streamSortLabel(order),
                            selected: store.settings.streamSortOrder
                                == order) {
                            store.settings.streamSortOrder = order
                        }
                    })
            })
        case .maxStreamSize:
            return AnyView(Group {
                choicePopup("أقصى حجم رابط", "Max Stream Size",
                    [0.0, 20.0, 40.0, 60.0, 90.0].map { gb in
                        SettingsChoice(
                            title: maxStreamSizeLabel(gb),
                            selected: store.settings.maxStreamSizeGB == gb) {
                            store.settings.maxStreamSizeGB = gb
                        }
                    })
            })
        case .subtitleOffset:
            return AnyView(Group {
                offsetChoicePopup(
                    "إزاحة الترجمة الافتراضية",
                    "Default Subtitle Offset",
                    current: store.settings.subtitleOffsetMs) {
                    store.settings.subtitleOffsetMs = $0
                }
            })
        case .audioOffset:
            return AnyView(Group {
                offsetChoicePopup(
                    "إزاحة الصوت الافتراضية", "Default Audio Offset",
                    current: store.settings.audioOffsetMs) {
                    store.settings.audioOffsetMs = $0
                }
            })
        case .playbackSpeed:
            return AnyView(Group {
                choicePopup("سرعة التشغيل الافتراضية",
                            "Default Playback Speed",
                    [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0].map { speed in
                        SettingsChoice(
                            title: speedLabel(speed),
                            selected: store.settings.defaultPlaybackSpeed
                                == speed) {
                            store.settings.defaultPlaybackSpeed = speed
                        }
                    })
            })
        case .skipIntroMode:
            return AnyView(Group {
                skipModeChoicePopup(
                    "وضع تخطي المقدمة", "Skip Intro Mode",
                    current: store.settings.skipIntroMode) {
                    store.settings.skipIntroMode = $0
                }
            })
        case .skipRecapMode:
            return AnyView(Group {
                skipModeChoicePopup(
                    "وضع تخطي الملخص", "Skip Recap Mode",
                    current: store.settings.skipRecapMode) {
                    store.settings.skipRecapMode = $0
                }
            })
        case .skipOutroMode:
            return AnyView(Group {
                skipModeChoicePopup(
                    "وضع تخطي النهاية", "Skip Outro Mode",
                    current: store.settings.skipOutroMode) {
                    store.settings.skipOutroMode = $0
                }
            })
        case .autoMinQuality:
            return AnyView(Group {
                choicePopup("أقل جودة", "Minimum Quality",
                    [0, 2, 3, 4].map { rank in
                        SettingsChoice(
                            title: qualityRankLabel(rank, allowNone: true),
                            selected: store.settings.autoMinQualityRank
                                == rank) {
                            store.settings.autoMinQualityRank = rank
                        }
                    })
            })
        case .autoMaxQuality:
            return AnyView(Group {
                choicePopup("أقصى جودة", "Maximum Quality",
                    [2, 3, 4].map { rank in
                        SettingsChoice(
                            title: qualityRankLabel(rank, allowNone: false),
                            selected: store.settings.autoMaxQualityRank
                                == rank) {
                            store.settings.autoMaxQualityRank = rank
                        }
                    })
            })
        case .autoHDR:
            return AnyView(Group {
                choicePopup("نوع HDR المفضل", "Preferred HDR",
                    AutoHDRPreference.allCases.map { hdr in
                        SettingsChoice(
                            title: hdrLabel(hdr),
                            selected: store.settings.autoPreferredHDR
                                == hdr) {
                            store.settings.autoPreferredHDR = hdr
                        }
                    })
            })
        case .kidsCertification:
            return AnyView(Group {
                choicePopup("أقصى تصنيف عمري للأطفال",
                            "Kids Max Certification",
                    KidsMaxCertification.allCases.map { cert in
                        SettingsChoice(
                            title: kidsCertLabel(cert),
                            selected: store.settings.kidsMaxCertification
                                == cert) {
                            store.settings.kidsMaxCertification = cert
                        }
                    })
            })
        case .nuvioExplanation:
            return AnyView(Group {
                popupTitle("حساب Nuvio", "Nuvio Account")
                Text(store.tr(
                    "Nuvio ما يوفر واجهة حسابات عامة موثقة نقدر نربطها بأمان، فما اخترعنا طريقة دخول غير رسمية ولا نطلب كلمة مرور Nuvio.",
                    "Nuvio provides no verifiable public account API we can connect safely, so we did not invent an unofficial sign-in and never ask for your Nuvio password."))
                    .font(scaledFont(26))
                    .fixedSize(horizontal: false, vertical: true)
                Text(store.tr(
                    "البدائل اللي تشتغل الآن:\n١) أضف إضافاتك برابط manifest من قسم «الإضافات» — نفس الإضافات اللي تستخدمها في Nuvio.\n٢) اربط حساب Stremio من قسم الحسابات وبتستورد مجموعة إضافاتك منه مباشرة.\n٣) تقدّم المشاهدة وقائمتك يتزامنون عبر Trakt مع Infuse وغيره.",
                    "Alternatives that work now:\n1) Add your add-ons by manifest URL in the Add-ons section — the same add-ons you use in Nuvio.\n2) Connect your Stremio account in Accounts to import your collection directly.\n3) Progress and your list sync through Trakt with Infuse and others."))
                    .font(scaledFont(26))
                    .fixedSize(horizontal: false, vertical: true)
                Button(store.tr("تمام، فهمت", "Got it")) {
                    activePopup = nil
                }
                .font(scaledFont(27, weight: .semibold))
            })
        }
    }

    // MARK: Popup building blocks

    @ViewBuilder
    func choicePopup(_ arabic: String, _ english: String,
                     _ options: [SettingsChoice]) -> some View {
        popupTitle(arabic, english)
        ForEach(Array(options.enumerated()), id: \.offset) { _, option in
            choiceButton(option.title, detail: option.detail,
                         selected: option.selected,
                         action: option.action)
        }
    }

    @ViewBuilder
    func themeChoicePopup(_ arabic: String, _ english: String,
                          current: AppTheme,
                          apply: @escaping @MainActor (AppTheme) -> Void)
        -> some View {
        choicePopup(arabic, english,
            AppTheme.allCases.map { theme in
                SettingsChoice(
                    title: store.tr(theme.labelArabic,
                                    theme.labelEnglish),
                    detail: theme.characterArabic,
                    selected: current == theme) {
                    apply(theme)
                }
            })
    }

    @ViewBuilder
    func hourChoicePopup(_ arabic: String, _ english: String,
                         current: Int,
                         apply: @escaping @MainActor (Int) -> Void)
        -> some View {
        choicePopup(arabic, english,
            (0..<24).map { hour in
                SettingsChoice(
                    title: hourLabel(hour),
                    selected: current == hour) {
                    apply(hour)
                }
            })
    }

    @ViewBuilder
    func languageChoicePopup(_ arabic: String, _ english: String,
                             current: String,
                             apply: @escaping @MainActor (String) -> Void)
        -> some View {
        choicePopup(arabic, english,
            ["ar", "en", "original"].map { code in
                SettingsChoice(
                    title: languageCodeLabel(code),
                    selected: current == code) {
                    apply(code)
                }
            })
    }

    @ViewBuilder
    func offsetChoicePopup(_ arabic: String, _ english: String,
                           current: Int,
                           apply: @escaping @MainActor (Int) -> Void)
        -> some View {
        choicePopup(arabic, english,
            [-2000, -1000, -500, -250, -100, -50, 0,
             50, 100, 250, 500, 1000, 2000].map { ms in
                SettingsChoice(
                    title: offsetLabel(ms),
                    selected: current == ms) {
                    apply(ms)
                }
            })
    }

    @ViewBuilder
    func skipModeChoicePopup(_ arabic: String, _ english: String,
                             current: SkipSegmentMode,
                             apply: @escaping @MainActor (SkipSegmentMode) -> Void)
        -> some View {
        choicePopup(arabic, english,
            SkipSegmentMode.allCases.map { mode in
                SettingsChoice(
                    title: skipModeLabel(mode),
                    detail: mode == .manual
                        ? store.tr("يظهر زر داخل المشغّل وأنت تضغطه.",
                                   "A button appears in the player; you press it.")
                        : store.tr("يُطبق وحده للمواضع المكتشفة أو المتعلمة فقط — ما يخمّن.",
                                   "Applies itself only to detected/learned positions — never guesses."),
                    selected: current == mode) {
                    apply(mode)
                }
            })
    }

    func popupTitle(_ arabic: String, _ english: String) -> some View {
        Text(store.tr(arabic, english))
            .font(scaledFont(36, weight: .bold))
            .foregroundColor(store.palette.primaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Choice row: focus = scale + accent ring, no white highlight;
    /// the checkmark marks the current value.
    func choiceButton(_ title: String, detail: String? = nil,
                      selected: Bool,
                      action: @escaping @MainActor () -> Void)
        -> some View {
        Button {
            action()
            activePopup = nil
        } label: {
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: selected
                      ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 28))
                    .foregroundColor(selected
                                     ? store.palette.accent
                                     : store.palette.secondaryText)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(scaledFont(28,
                                         weight: selected
                                             ? .bold : .medium))
                        .foregroundColor(store.palette.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail {
                        Text(detail)
                            .font(scaledFont(23))
                            .foregroundColor(
                                store.palette.secondaryText)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(selected
                          ? store.palette.accent.opacity(0.14)
                          : store.palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16,
                                         style: .continuous)
                            .stroke(selected
                                    ? store.palette.accent
                                    : Color.clear,
                                    lineWidth: 3)))
        }
        .buttonStyle(WamdaFocusButtonStyle(
            cornerRadius: 16, scale: 1.02))
    }

    /// Colour swatch choice (accent / subtitle colour popups).
    func swatchButton(title: String, hex: String, selected: Bool,
                      action: @escaping @MainActor () -> Void)
        -> some View {
        Button {
            action()
            activePopup = nil
        } label: {
            HStack(spacing: 18) {
                Circle()
                    .fill(Color(hex: hex) ?? .gray)
                    .frame(width: 52, height: 52)
                    .overlay(
                        Circle().stroke(Color.white.opacity(0.35),
                                        lineWidth: 2))
                Text(title)
                    .font(scaledFont(28,
                                     weight: selected
                                         ? .bold : .medium))
                    .foregroundColor(store.palette.primaryText)
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 30))
                        .foregroundColor(store.palette.accent)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(selected
                          ? store.palette.accent.opacity(0.14)
                          : store.palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16,
                                         style: .continuous)
                            .stroke(selected
                                    ? store.palette.accent
                                    : Color.clear,
                                    lineWidth: 3)))
        }
        .buttonStyle(WamdaFocusButtonStyle(
            cornerRadius: 16, scale: 1.02))
    }

    /// Font choices with a live sample subtitle line in each font,
    /// so the user sees Arabic + English before confirming. The
    /// popup shell scrolls, so every font past the first rows is
    /// reachable with the arrows (item 12).
    @ViewBuilder
    func fontPopup(isSubtitle: Bool) -> some View {
        popupTitle(isSubtitle ? "خط الترجمة" : "خط الواجهة",
                   isSubtitle ? "Subtitle Font" : "UI Font")
        Text(store.tr(
            "الخطوط العربية أولًا. المعاينة تحت كل خط بسطر ترجمة عربي وإنجليزي — اضغط الخط للتأكيد، وحرّك الأسهم للأسفل لباقي الخطوط.",
            "Arabic-capable fonts first. Each shows an Arabic + English subtitle sample — select to confirm, and keep pressing down for the rest."))
            .font(scaledFont(24))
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
                            .font(scaledFont(28, weight: .bold))
                            .foregroundColor(store.palette.primaryText)
                        Text(font.supportsArabic
                             ? store.tr("يدعم العربية", "Arabic")
                             : store.tr("إنجليزي — العربية بخط النظام",
                                        "Latin — Arabic falls back"))
                            .font(scaledFont(22))
                            .foregroundColor(store.palette.secondaryText)
                        Spacer(minLength: 0)
                    }
                    // Subtitle preview in this exact font.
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
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(selected
                              ? store.palette.accent.opacity(0.14)
                              : store.palette.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16,
                                             style: .continuous)
                                .stroke(selected
                                        ? store.palette.accent
                                        : Color.clear,
                                        lineWidth: 3)))
            }
            .buttonStyle(WamdaFocusButtonStyle(
                cornerRadius: 16, scale: 1.02))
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
        // Accent is cursor-only (ring + glow + soft fill); the
        // text colour never flips — selected or focused.
        .foregroundColor(textColor)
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
