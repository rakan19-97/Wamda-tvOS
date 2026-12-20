import SwiftUI

/// 4-digit PIN entry for profile switching / kids settings unlock.
/// tvOS-friendly: big digit buttons driven by the remote.
struct PINEntryView: View {
    @EnvironmentObject private var store: AppStore
    let challenge: AppStore.PINChallenge
    @Environment(\.dismiss) private var dismiss

    @State private var pin = ""
    @State private var showError = false

    var body: some View {
        VStack(spacing: 36) {
            Image(systemName: "lock.fill")
                .font(.system(size: 64))
                .foregroundColor(store.palette.accent)
            Text(store.tr(challenge.titleArabic, challenge.titleEnglish))
                .font(.system(size: 40, weight: .bold))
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
                    Button(store.tr("مسح", "Clear")) {
                        pin = ""
                        showError = false
                    }
                    .frame(width: 150)
                    digitButton("0")
                    Button(store.tr("إلغاء", "Cancel")) {
                        store.pinChallenge = nil
                        dismiss()
                    }
                    .frame(width: 150)
                }
            }
            .font(.system(size: 34, weight: .semibold))
        }
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(store.palette.background.ignoresSafeArea())
    }

    private func digitButton(_ digit: String) -> some View {
        Button(digit) {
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
        }
        .frame(width: 150, height: 96)
        .background(store.palette.surface)
        .cornerRadius(18)
        .foregroundColor(store.palette.primaryText)
    }
}

/// Profile switcher sheet (from the profile chip in navigation).
struct ProfileSwitcherView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 36) {
            Text(store.tr("بدّل الملف الشخصي", "Switch Profile"))
                .font(.system(size: 44, weight: .bold))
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
                        .cornerRadius(22)
                    }
                    .buttonStyle(.plain)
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
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(store.palette.background.ignoresSafeArea())
    }
}
