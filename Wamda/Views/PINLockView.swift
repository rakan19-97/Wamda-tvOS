import SwiftUI

// PIN entry lives in RootView's AttemptLimitedPINView
// (attempt-limited, per-profile). The old unlimited
// PINEntryView that used to sit here was dead code with a
// second, weaker verification path; removed.

/// Profile switcher sheet (from the profile chip in navigation):
/// "choose another profile" -- lists every OTHER profile as a
/// frosted-glass card on one transparent frosted-glass panel
/// (top-bar style), with the current profile named in the
/// header. No guest mode.
struct ProfileSwitcherView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @FocusState private var focusedProfileID: String?

    /// Every profile except the active one, unique by id
    /// (duplicate saved profiles would duplicate focus ids).
    private var otherProfiles: [Profile] {
        var seen = Set<String>()
        return store.profiles.filter {
            $0.id != store.activeProfileID
                && seen.insert($0.id).inserted
        }
    }

    var body: some View {
        VStack(spacing: 36) {
            VStack(spacing: 12) {
                Text(store.tr("اختر ملفًا آخر",
                              "Choose Another Profile"))
                    .font(.system(size: 52, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                HStack(spacing: 14) {
                    ProfileAvatarView(
                        avatar: store.activeProfile.avatar, size: 44)
                    Text(store.tr(
                        "الملف الحالي: \(store.activeProfile.name)",
                        "Current profile: \(store.activeProfile.name)"))
                        .font(.system(size: 27, weight: .medium))
                        .foregroundColor(store.palette.secondaryText)
                }
            }

            if otherProfiles.isEmpty {
                Text(store.tr(
                    "ما في ملفات ثانية بعد — أضف ملفًا جديدًا من الإعدادات ← الملفات الشخصية.",
                    "No other profiles yet — add one in Settings > Profiles."))
                    .font(.system(size: 28))
                    .foregroundColor(store.palette.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 900)
            } else {
                // Scrolls horizontally when there are more
                // profiles than fit, instead of overflowing.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 32) {
                        ForEach(otherProfiles) { profile in
                            profileCard(profile)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 12)
                }
                .focusSection()
            }

            Button(store.tr("إلغاء", "Cancel")) {
                focusedProfileID = nil
                dismiss()
            }
            .focused($focusedProfileID, equals: "cancel")
                .font(.system(size: 28, weight: .semibold))
                .foregroundColor(store.palette.primaryText)
                .padding(.horizontal, 36)
                .padding(.vertical, 16)
                .frostedGlass(cornerRadius: 16, opacity: 0.55)
        }
        .buttonStyle(WamdaFocusButtonStyle(cornerRadius: 16,
                                           scale: 1.06))
        .padding(.horizontal, 72)
        .padding(.vertical, 56)
        .padding(.horizontal, 90)
        .padding(.vertical, 60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .presentationBackground(.clear)
        .defaultFocus($focusedProfileID,
                      otherProfiles.first?.id ?? "cancel")
        .onExitCommand {
            focusedProfileID = nil
            dismiss()
        }
    }

    private func profileCard(_ profile: Profile) -> some View {
        Button {
            focusedProfileID = nil
            dismiss()
            // Deferred so the sheet dismissal and a possible PIN
            // sheet never fight over presentation in one update.
            // Guard: the profile may have been deleted meanwhile.
            DispatchQueue.main.async {
                guard store.profiles.contains(
                    where: { $0.id == profile.id }) else { return }
                store.requestSwitchProfile(to: profile.id)
            }
        } label: {
            VStack(spacing: 14) {
                ProfileAvatarView(avatar: profile.avatar, size: 150)
                Text(profile.name)
                    .font(.system(size: 30, weight: .semibold))
                HStack(spacing: 10) {
                    if profile.isKidsProfile {
                        Label(store.tr("أطفال", "Kids"),
                              systemImage: "figure.child")
                    }
                    if ProfileSecurity.hasPIN(profileID: profile.id) {
                        Image(systemName: "lock.fill")
                    }
                }
                .font(.system(size: 23))
                .foregroundColor(store.palette.secondaryText)
            }
            .foregroundColor(store.palette.primaryText)
            .padding(28)
        }
        .buttonStyle(WamdaFocusButtonStyle(
            cornerRadius: 24, scale: 1.05))
        .focused($focusedProfileID, equals: profile.id)
    }
}
