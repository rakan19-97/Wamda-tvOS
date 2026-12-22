import SwiftUI

/// 4-digit PIN entry for profile switching / kids settings unlock.
/// tvOS-friendly: big digit buttons driven by the remote.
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
                            .background(store.palette.surface)
                            .cornerRadius(18)
                    }
                    digitButton("0")
                    Button {
                        store.pinChallenge = nil
                        dismiss()
                    } label: {
                        Text(store.tr("إلغاء", "Cancel"))
                            .frame(width: 150, height: 96)
                            .background(store.palette.surface)
                            .cornerRadius(18)
                    }
                }
            }
            .font(.system(size: 34, weight: .semibold))
            .foregroundColor(store.palette.primaryText)
            .buttonStyle(WamdaFocusButtonStyle(cornerRadius: 18,
                                               scale: 1.06))
        }
        .padding(.horizontal, 90)
        .padding(.vertical, 60)
        .defaultFocus($focusedDigit, "5")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(store.palette.background.ignoresSafeArea())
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
                .background(store.palette.surface)
                .cornerRadius(18)
        }
        .focused($focusedDigit, equals: digit)
    }
}

/// Profile switcher sheet (from the profile chip in navigation).
struct ProfileSwitcherView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 36) {
            Text(store.tr("بدّل الملف الشخصي", "Switch Profile"))
                .font(.system(size: 52, weight: .bold))
                .foregroundColor(store.palette.primaryText)
            HStack(spacing: 32) {
                ForEach(store.profiles) { profile in
                    Button {
                        dismiss()
                        store.requestSwitchProfile(to: profile.id)
                    } label: {
                        VStack(spacing: 14) {
                            ProfileAvatarView(avatar: profile.avatar,
                                              size: 150)
                            Text(profile.name)
                                .font(.system(size: 30, weight: .semibold))
                            HStack(spacing: 10) {
                                if profile.isKidsProfile {
                                    Label(store.tr("أطفال", "Kids"),
                                          systemImage: "figure.child")
                                }
                                if ProfileSecurity.hasPIN(
                                    profileID: profile.id) {
                                    Image(systemName: "lock.fill")
                                }
                            }
                            .font(.system(size: 23))
                            .foregroundColor(store.palette.secondaryText)
                        }
                        .foregroundColor(
                            profile.id == store.activeProfileID
                                ? store.palette.accent
                                : store.palette.primaryText)
                        .padding(28)
                        .background(store.palette.surface)
                        .cornerRadius(24)
                    }
                    .buttonStyle(WamdaFocusButtonStyle(
                        cornerRadius: 24, scale: 1.05))
                }
            }
            Button {
                dismiss()
                store.enterGuestMode()
            } label: {
                Label(store.tr(
                    "وضع الضيف — بدون حفظ تاريخ أو قائمة",
                    "Guest Mode — no history or list saved"),
                    systemImage: "person.crop.circle.badge.questionmark")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundColor(store.palette.accent)
            }
            Button(store.tr("إلغاء", "Cancel")) { dismiss() }
                .font(.system(size: 28))
        }
        .buttonStyle(WamdaFocusButtonStyle(cornerRadius: 16,
                                           scale: 1.06))
        .padding(.horizontal, 90)
        .padding(.vertical, 60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(store.palette.background.ignoresSafeArea())
    }
}
