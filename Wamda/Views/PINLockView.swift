import SwiftUI

/// 4-digit PIN entry for profile switching / kids settings unlock.
/// tvOS-friendly: big digit buttons driven by the remote.
/// Presented as a transparent frosted-glass card (top-bar style)
/// over the current screen, never an opaque black sheet.
struct PINEntryView: View {
    @EnvironmentObject private var store: AppStore
    let challenge: AppStore.PINChallenge
    @Environment(\.dismiss) private var dismiss

    @State private var pin = ""
    @State private var showError = false
    /// Default focus: the centre of the pad ("5"), so the first
    /// remote press starts from the middle, not a corner.
    @FocusState private var focusedDigit: String?

    var body: some View {
        VStack(spacing: 36) {
            Image(systemName: "lock.fill")
                .font(.system(size: 64))
                .foregroundColor(store.palette.accent)
            Text(store.tr(challenge.titleArabic, challenge.titleEnglish))
                .font(.system(size: 52, weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .multilineTextAlignment(.center)

            HStack(spacing: 20) {
                ForEach(0..<4, id: \.self) { index in
                    Circle()
                        .fill(index < pin.count
                              ? store.palette.accent
                              : Color.white.opacity(0.2))
                        .frame(width: 30, height: 30)
                }
            }

            if showError {
                Text(store.tr("الرقم السري غير صحيح، جرّب مرة ثانية",
                              "Incorrect PIN, try again"))
                    .foregroundColor(.red)
                    .font(.system(size: 27))
            }

            VStack(spacing: 18) {
                ForEach([[1, 2, 3], [4, 5, 6], [7, 8, 9]], id: \.self) {
                    row in
                    HStack(spacing: 18) {
                        ForEach(row, id: \.self) { digit in
                            digitButton("\(digit)")
                        }
                    }
                }
                HStack(spacing: 18) {
                    Button {
                        pin = ""
                        showError = false
                    } label: {
                        Text(store.tr("مسح", "Clear"))
                            .frame(width: 150, height: 96)
                            .frostedGlass(cornerRadius: 18,
                                          opacity: 0.55)
                    }
                    digitButton("0")
                    Button {
                        store.pinChallenge = nil
                        dismiss()
                    } label: {
                        Text(store.tr("إلغاء", "Cancel"))
                            .frame(width: 150, height: 96)
                            .frostedGlass(cornerRadius: 18,
                                          opacity: 0.55)
                    }
                }
            }
            .font(.system(size: 34, weight: .semibold))
            .foregroundColor(store.palette.primaryText)
            .buttonStyle(WamdaFocusButtonStyle(cornerRadius: 18,
                                               scale: 1.06))
        }
        .padding(.horizontal, 72)
        .padding(.vertical, 56)
        .frostedGlass(cornerRadius: 32, opacity: 0.72)
        .padding(.horizontal, 90)
        .padding(.vertical, 60)
        .defaultFocus($focusedDigit, "5")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .presentationBackground(.clear)
    }

    private func digitButton(_ digit: String) -> some View {
        Button {
            guard pin.count < 4 else { return }
            pin += digit
            showError = false
            if pin.count == 4 {
                if store.verifyPINChallenge(pin) {
                    dismiss()
                } else {
                    showError = true
                    pin = ""
                }
            }
        } label: {
            Text(digit)
                .frame(width: 150, height: 96)
                .frostedGlass(cornerRadius: 18, opacity: 0.55)
        }
        .focused($focusedDigit, equals: digit)
    }
}

/// Profile switcher sheet (from the profile chip in navigation):
/// "choose another profile" -- lists every OTHER profile as a
/// frosted-glass card on one transparent frosted-glass panel
/// (top-bar style), with the current profile named in the
/// header. No guest mode.
struct ProfileSwitcherView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    /// Every profile except the active one.
    private var otherProfiles: [Profile] {
        store.profiles.filter { $0.id != store.activeProfileID }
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

            Button(store.tr("إلغاء", "Cancel")) { dismiss() }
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
        .frostedGlass(cornerRadius: 32, opacity: 0.72)
        .padding(.horizontal, 90)
        .padding(.vertical, 60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .presentationBackground(.clear)
    }

    private func profileCard(_ profile: Profile) -> some View {
        Button {
            dismiss()
            // Deferred so the sheet dismissal and a possible PIN
            // sheet never fight over presentation in one update.
            DispatchQueue.main.async {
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
            .frostedGlass(cornerRadius: 24, opacity: 0.55)
        }
        .buttonStyle(WamdaFocusButtonStyle(
            cornerRadius: 24, scale: 1.05))
    }
}
