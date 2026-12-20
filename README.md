# ومضة | Wamda

تطبيق Apple TV شخصي لمتابعة واكتشاف الأفلام والمسلسلات، بفكرة قريبة من
Stremio Origin لكن مع خيارات تخصيص واجهة أوسع. التطبيق يأتي **فارغًا**:
بدون أي إضافات أو مصادر محتوى مدمجة — أنت تربط حساباتك (Stremio وNuvio)
وإضافاتك بنفسك. الواجهة عربية افتراضيًا مع دعم RTL، وقابلة للتبديل
للإنجليزية.

A personal tvOS movie/TV tracking & discovery app in the Origin style, with
deep UI customization. **Ships empty** — no bundled add-ons or content
sources; you bring your own Stremio/Nuvio accounts and add-ons. Arabic-first
UI (RTL), English switchable. Full spec: [SPEC.md](SPEC.md).

## STATUS — read this first

This scaffold was authored in a Linux environment **without Xcode**.
**The code has not been compiled yet.** The first GitHub Actions macOS run is
the compile test; expect a small fix-up round after it.

### Implemented
- SwiftUI tvOS app shell (tvOS 17.4+), Arabic-first + RTL, English switch
- Complete customization settings model + settings UI, persisted per profile:
  themes (dark/OLED/glass/cinematic), accent & background colors, navigation
  style (sidebar/top/none), poster size & shape, badge toggles, fonts, text
  size, home-row order/visibility, hero banner, detail layout, spoiler
  hiding, subtitle styling options, skip intro/recap/outro toggles with
  manual/automatic modes, next-episode toggle,
  quality/audio/subtitle preferences, profiles, settings import/export (JSON)
- Generic Stremio add-on protocol client (manifest / catalog / meta / stream /
  subtitles) per the public protocol spec; manifest-URL import
- Home rows from add-on catalogs, Discover, Library, Search, Detail page with
  episodes and streams aggregated across installed add-ons
- Dual player: AVPlayer fast path (HLS/MP4, DV P5/P8.1) + **AetherEngine
  7.84.0 remux engine** for heavy 4K UHD remux (MKV, Dolby Vision P7 FEL
  curve-fold, HDR10/HLG, TrueHD/DTS decoded internally + TV-speaker
  downmix with dialogue lift/night mode, PGS/ASS subtitles, deep forward
  buffer). Auto-selection per stream, manual override, one-shot fallback
  to the other engine on load failure. Tuned for Rakan's LG C2 OLED
  (no HDR10+ → HDR10 base layer; no DTS decode → internal decode)
- **Standalone sync section before sign-in** in Settings: Stremio/Nuvio
  add-on & library sync status, Trakt, TMDB, last-sync state
- **Trakt sync bridging Wamda and Infuse**: device-code OAuth with the
  user's own Trakt API app (Client ID/Secret + tokens in Keychain only,
  nothing embedded), scrobbling from both internal players
  (start/pause/stop, throttled), watched marks pushed to Trakt history,
  and fully automatic pull of Trakt playback/watched merged
  newest-wins into continue-watching — on launch, scenePhase active,
  entering Home, opening a detail page, before internal playback,
  before sending a stream to Infuse (latest Trakt position passed as
  resume), immediately on returning from Infuse, and every 5 minutes
  while active (debounced, 429-aware; زامن الآن is only a fallback).
  Strict IMDb/TMDB id mapping; unmapped
  titles are skipped and noted. Enable the same Trakt account in
  Infuse (two-way sync there needs Infuse Pro)
- **20 built-in profile avatars** — striking miniature cinematic
  poster scenes, no characters (sky castle, desert sun, storm wave,
  volcano, aurora, moon castle, canyon train, speed race, cinema palace,
  storm ship, space station, jungle temple, bamboo gate, dawn
  balloons, lighthouse, golden field, ocean depths, neon motorcycle,
  western town, mythic library). Real scene images embedded as base64
  JPEGs (480×480, ≈1.04 MB total) in generated
  `Models/ProfileAvatarImages.swift` — text-only for GitHub pushes,
  decoded lazily/cached, gradient + symbol fallback. Auto-assigned to
  new profiles, picker grid with Arabic names in Profiles settings;
  avatar IDs from both earlier sets migrate by index
- **External player: Infuse** — default-player preference plus a
  per-stream "تشغيل في Infuse" action via Infuse's x-callback-url API
  (resume position from latest Trakt pull, filename, first subtitle
  passed; wamda:// return triggers a Trakt pull). Proxy headers cannot
  be passed — the UI says so; Infuse 8.4.7+ must be installed
- **Smart stream ranking** (parse quality/DV/remux/codec/audio/size,
  sort + filters, one-click تشغيل with reason badges), subtitle/audio
  offsets per title, sleep timer + playback speed, live stats overlay
- **قائمتي** unified local list + Trakt watchlist (automatic both
  ways), long-press posters to add/remove, sort options
- **Clean posters** (no badges by default) + **multi-source ratings**
  above the synopsis (IMDb / Rotten Tomatoes / Metacritic via user
  OMDb key / Trakt / TMDB, each toggleable, cached, never fabricated)
- **Trailer camera tile**: focus-autoplay muted inline preview,
  select for fullscreen with sound; YouTube-only trailers noted
  honestly. Detail layout follows Rakan's reference photo (title over
  backdrop, meta + ratings, synopsis, actions, season chips,
  horizontal episode cards)
- **Optional clock** (يمين/يسار), **poster quality up to 4K**
  (largest variant the add-on offers), تقويم calendar + opt-in
  episode notifications, profile PIN + kids mode, viewing stats +
  Trakt recommendations, Top Shelf continue-watching extension
- **Final icon بوابة الضوء** generated in CI from base64 masters in
  `Assets/` into tvOS brand assets (400×240, 1280×768, Top Shelf
  sizes); no placeholder
- Keychain store for secrets; account-service abstraction for Stremio/Nuvio
- CI workflow producing an **unsigned** IPA artifact

### Stubbed / pending verification
- **Stremio & Nuvio account login/sync**: no endpoints invented; service
  stubs report "pending verification" until each provider's auth flow is
  verified against official documentation. Manifest-URL import works today.
- **Remux playback is integrated but not device-verified yet.** It is
  written against AetherEngine's documented public API; DV P7 handling,
  PGS rendering, downmix quality and buffer behaviour need a first run
  on the Apple TV + LG C2. Height channels (TrueHD Atmos/DTS:X) are not
  rendered — TV speakers, traits deliberately off (see SPEC.md).
- **Trakt sync**: engine implemented (see above) but **unverified
  live** until Rakan connects his Trakt account and tests the Infuse
  bridge on device. **TMDB sync**: settings + Keychain token storage
  only, no sync engine yet.
- Continue-watching progress, subtitle application in-player, collections
  editing UI: modeled, partially wired.
- Top Shelf extension + App Group: implemented, but Signulous
  re-signing may strip app-group entitlements (then Top Shelf is
  empty; app unaffected). Highest first-CI risk.
- iCloud backup: **deferred to future updates** (Rakan's decision),
  not implemented.

## Build (unsigned IPA)

CI does it: push to GitHub, run **Actions → Build unsigned IPA**, download
the `Wamda-unsigned` artifact (`Wamda-unsigned.ipa`). The workflow runs on
GitHub's **`xcode-27`** runner image because AetherEngine requires
Xcode 27 / Swift 6.4 (macos-latest stops at Xcode 26.6).

Locally on a Mac with Xcode 27:

```sh
xcodebuild -project Wamda.xcodeproj -scheme Wamda -configuration Release \
  -sdk appletvos -destination 'generic/platform=tvOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build SYMROOT=build
mkdir -p Payload
cp -R build/Release-appletvos/Wamda.app Payload/
zip -r Wamda-unsigned.ipa Payload
```

## Signing & installing (Signulous)

1. Download `Wamda-unsigned.ipa` from the CI artifact.
2. Sign it with Signulous using your certificate, as with your other IPAs.
3. Install the signed IPA on your Apple TV the way you normally do.
4. First launch: go to **الإعدادات ← الإضافات** and import your add-on
   manifest URLs (account sync for Stremio/Nuvio lands in v0.2 — see STATUS).

Bundle ID: `com.rakan.wamda` (change in the Xcode project if Signulous
needs a different one).

## Notes

- No add-ons, catalogs, or stream sources are bundled, recommended, or
  hardcoded anywhere in this codebase. Content only ever comes from
  add-ons the user installs.
- Secrets live in the Keychain, never in code or UserDefaults.
- `NSAllowsArbitraryLoads` is on so user add-ons served over plain HTTP
  work in this personal sideloaded build.

## 4K remux / LG C2 notes

- Wired Gigabit Ethernet is strongly recommended for remux above
  ~80 Mbps (files spike past 110 Mbps); Wi-Fi may stutter on spikes.
- Apple TV: Format **4K SDR**, Match Content (Dynamic Range + Frame
  Rate) **on**. LG C2: HDMI Deep Color **on**, Cinema mode for Dolby
  Vision, Filmmaker Mode for HDR10/SDR.
- The C2 has no HDR10+ (files play their HDR10 base layer) and does not
  decode DTS (Wamda decodes TrueHD/DTS internally and downmixes for the
  TV speakers, with dialogue boost and an optional night mode).
- Open-source attributions: [LICENSES.md](LICENSES.md).

## New in the approved batches

Cast & crew + person works, قد يعجبك أيضًا, personal star rating
(Trakt-synced), Arabic-subtitle badge, Home focus trailer preview,
voice-search guidance, Discover filters, smart lists, screensaver,
auto theme; cinema mode, وش أشوف الليلة؟, explicit تخطي المقدمة /
تخطي الملخص / تخطي النهاية (per-segment toggle + يدوي/تلقائي mode;
chapter markers > learned per-show timings > default buttons;
automatic never guesses; outro jumps to the next episode), pause card, ينتهي الساعة finish time, stream speed test,
server memory, finale badges, server comparison table, guest mode,
and auto-play quality filters; subtitle sync (مزامنة الترجمة) with
«تمت/فشلت مزامنة الترجمة» toast, اختيار ملف الترجمة picker beside
server selection and in player controls (external files + embedded
tracks, remembered per title), manual re-sync — selection + saved
offset + load verification, not audio-based auto-alignment.
See SPEC.md for honest limits
(TMDB token for cast photos, direct-stream-only trailers, tvOS
dictation, speed sampled from your own stream). iCloud backup is
deferred to a future update.
