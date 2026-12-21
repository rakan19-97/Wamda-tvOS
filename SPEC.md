# ومضة | Wamda — Specification

Personal tvOS (Apple TV) movie/TV tracking & discovery app for Rakan.
Origin-style model: **the app ships empty**. It bundles no add-ons, no catalogs,
and no content sources. The user connects his own Stremio / Nuvio accounts and
add-ons; Wamda renders whatever those add-ons return.

- Target device: latest Apple TV, 4th generation (as stated by Rakan)
- Distribution: unsigned IPA, signed by Rakan with **Signulous**
- UI language: Arabic by default (RTL), English switchable in settings
- Display: **LG C2 OLED** with the TV's built-in speakers (no soundbar/receiver)
- Top priority: smooth playback of heavy **4K UHD remux** files with Dolby Vision + HDR
- Build: GitHub Actions `xcode-27` runner (AetherEngine needs Xcode 27; this scaffold was authored on Linux,
  no Xcode available — **not yet compiled**; first CI run is the compile test)

## Decisions (confirmed with Rakan, 2026-12-20)

| Area | Decision |
|---|---|
| Concept | Like Stremio Origin, with more UI customization |
| Add-ons | User's own only; app ships empty |
| Accounts | Stremio **and** Nuvio, switchable |
| Language | Arabic default, RTL; English switchable |
| Name | ومضة / Wamda |
| Player | Dual internal (fast native AVPlayer + **AetherEngine remux player**, auto-selected per stream) + **external Infuse** option (default preference or per-stream action), manual override in settings |
| Display/audio | LG C2 OLED, TV speakers; DV/HDR10/HLG target, no HDR10+, DTS decoded internally + stereo downmix |
| Customization | **All** options (see below) |
| Signing | Signulous → deliverable is an **unsigned** IPA |

## Customization surface (all of it)

- Themes: dark, OLED black, glass, cinematic; accent color presets + custom hex;
  background color presets + custom hex
- Navigation: sidebar / top bar / none (remote-driven section switcher)
- Posters: portrait / landscape, large / standard / compact
- Badges on posters, individually toggleable: rating, year, quality, duration
- Fonts: system / rounded / serif; text size: small / standard / large
- Home: row reordering, row hiding, custom rows (any add-on catalog),
  hero banner on/off, custom collections
- Detail page: layout (backdrop-first / poster-first), spoiler hiding for
  unwatched episodes
- Subtitles: size, color, background on/off, vertical position
- Playback: explicit skip options for المقدمة (intro), الملخص (recap)
  and النهاية (outro) — per-segment toggle + يدوي (button) / تلقائي
  mode — next-episode card, preferred quality,
  preferred audio language, preferred subtitle language
- Profiles: multiple, each with its own theme/settings, library and collections;
  **20 built-in avatars** — striking miniature cinematic poster scenes,
  no characters (قلعة السحاب، شمس الصحراء، موجة العاصفة، البركان، الشفق
  القطبي، قلعة القمر، قطار الوادي، سباق السرعة، قصر السينما، سفينة
  العاصفة، محطة الفضاء، معبد الغابة، بوابة الخيزران، منطاد الفجر، المنارة،
  حقل الذهب، أعماق المحيط، دراجة النيون، بلدة الغرب، مكتبة الأساطير).
  The actual scene images are embedded as base64 JPEGs (480×480, ≈1.04 MB
  total) in the generated `Models/ProfileAvatarImages.swift`, decoded
  lazily/cached to `UIImage` — text-only, so GitHub snapshot pushes stay
  binary-free; gradient + SF Symbol fallback if decoding fails. Shown
  fill-cropped in a rounded square with subtle border/glow,
  auto-assigned to new profiles (next unused), changeable from a picker
  grid with Arabic names; avatar IDs from both earlier sets migrate by
  index, legacy `avatarSymbol` profiles migrate tolerantly
- Sync: **standalone sync section before the sign-in section** in Settings
  (Stremio/Nuvio add-on & library sync status, Trakt, TMDB, last-sync state).
  **Trakt engine is implemented** (see Trakt sync below); Stremio/Nuvio/TMDB
  engines remain pending verification, status text says so. All secrets in
  Keychain only
- Settings import/export as JSON

## Architecture

```
Wamda/
  WamdaApp.swift          App entry, injects AppStore
  Localization.swift      Arabic-first strings, tr(ar,en) helper
  Models/
    Settings.swift        CustomizationSettings + all customization enums,
                          HomeRowConfig, Collection, Profile, palette/hex color
    AddonModels.swift     Stremio addon protocol models (manifest, catalog,
                          meta, video, stream, subtitles) — tolerant decoding
    ProfileAvatarImages.swift  GENERATED: 20 cinematic scene avatars as
                          base64 JPEGs, lazy decode + cache
  Services/
    AppStore.swift        ObservableObject: profiles, settings persistence
                          (UserDefaults JSON), installed add-ons, library,
                          collections, import/export
    AddonClient.swift     Generic HTTP client for the Stremio addon protocol
    AccountServices.swift Stremio/Nuvio account abstraction + Keychain store
    TraktService.swift    Trakt OAuth (device code), scrobble, pull/push
                          sync bridging Wamda <-> Trakt <-> Infuse
  Player/
    PlayerEngine.swift    Dual-engine host: AVPlayer (native) +
                          AetherEngine (remux), auto-selection,
                          one-shot fallback ladder, custom transport UI,
                          host-drawn text/PGS subtitle overlay
  Views/
    RootView.swift        Navigation chrome per settings, RTL environment
    HomeView.swift        Hero + configurable rows from add-on catalogs
    BrowseViews.swift     Discover / Library / Search
    DetailView.swift      Meta, episodes, aggregated streams, play
    SettingsView.swift    Full customization UI, profiles, accounts, add-ons
    Components.swift      Poster cards, badges, section headers
    CalendarStatsViews.swift  تقويم upcoming episodes + viewing statistics
    PINLockView.swift     PIN entry + profile switcher sheets
  Services/ (continued)
    StreamRanking.swift   Stream title parser + ranking/smart-play scoring
    RatingsService.swift  Multi-source detail ratings + 7-day cache
    Artwork.swift         Poster/backdrop URL upgrading + downsampling cache
    CalendarService.swift Upcoming episodes + local notifications
    ProfileSecurity.swift Salted-hash profile PINs in Keychain
    TopShelfShared.swift  App-group continue-watching (app + extension)
WamdaTopShelf/            Top Shelf extension target (TVServices)
Assets/icon-*.jpg.b64     Icon masters as base64 text for CI generation
```

### Add-on protocol

Implemented per the public spec:
https://stremio.github.io/stremio-addon-sdk/protocol.html

- `GET {base}/manifest.json`
- `GET {base}/catalog/{type}/{id}.json` (+ `/{extraArgs}.json`, e.g. `search=…&skip=…`)
- `GET {base}/meta/{type}/{id}.json`
- `GET {base}/stream/{type}/{videoId}.json`
- `GET {base}/subtitles/{type}/{id}.json` (+ extra args)

Decoding is tolerant: unknown fields ignored, `resources` accepts both string
and object forms, numeric fields accept string-or-number where add-ons vary.

**No add-on is bundled, recommended, or hardcoded.** The only way content
appears is a manifest URL the user imports, or (later) his account's add-ons.

### Accounts (Stremio / Nuvio) — honest status

Neither account-sync API is documented in a stable public spec we could verify
from this environment, so **no endpoints were invented**. The scaffold provides:

- `AccountService` protocol + `StremioAccountService` / `NuvioAccountService`
  stubs that report `.pendingVerification`
- Keychain-backed credential/token storage design (nothing in code/UserDefaults)
- Manifest-URL import as the working path today
- Account switching UI (active provider stored per profile)

Next step: verify each provider's current auth flow (e.g. QR/device login vs
email) against official docs or the providers' own clients, then implement.

### Dual player

- **Native engine**: `AVPlayerViewController` — fast path for HLS/MP4/MOV,
  Dolby Vision Profile 5 / 8.1 and E-AC-3 Atmos where the stream supports
  it. AVKit drives Match Content on this path.
- **Remux engine**: **AetherEngine 7.84.0** (exact-version pin, SwiftPM),
  FFmpeg demux + VideoToolbox decode + AVPlayer presentation. Unlike
  VLCKit/libmpv it keeps Apple's Dolby Vision / HDR / Match Content
  handling instead of tone-mapping around it — the reason it was chosen
  for the 4K remux priority. Package traits enabled:
  `DolbyVisionFelCurves` + `DolbyVisionStillReshaping` only.
  `TrueHDObjectAudio` / `DTSXObjectAudio` / `DualLayerDolbyVision` are
  deliberately **off**: Rakan uses TV speakers (no height channels to
  feed), and upstream recommends the FEL curve fold over the dual-layer
  composer for hosts without a Dolby Vision licence. The optional
  components may need third-party patent licences; enabling them later
  is a deliberate, documented decision.
- **Auto-selection**: HLS → native; MKV/TS/ISO/etc. → remux; remux hints
  in the stream title (remux/TrueHD/DTS-HD/P7 FEL/PGS/UHD…) → remux even
  without a file extension; MP4/MOV → native; unknown direct links →
  remux (debrid-style links are usually MKV). Manual override in
  settings (`auto` / `native` / `remux`). On a load failure the host
  falls back **once** to the other engine at the resume position, then
  explains in Arabic instead of looping.
- Add-on proxy headers (`behaviorHints.proxyHeaders.request`) are passed
  to both engines (AVURLAsset options / `LoadOptions.httpHeaders`).
- Streams without a direct URL (e.g. torrent info-hash only) are listed
  but marked unplayable — Wamda has no torrent engine and none is planned.

### External player (Infuse)

- Player preference adds **external Infuse** alongside auto/native/remux,
  and every stream row on the detail page has a **تشغيل في Infuse**
  action regardless of the default.
- Uses Infuse's documented x-callback-url API (Firecore support,
  Apple TV, Infuse 8.4.7+):
  `infuse://x-callback-url/play?url=<encoded>&position=<seconds>&filename=<name>&sub=<encoded subtitle URL>&x-success=wamda://success&x-error=wamda://error`.
  All query values are percent-encoded; resume position is sent when
  stored progress × runtime is known, filename from the stream title,
  first preferred-language subtitle URL when available.
- `wamda://` URL scheme registered in Info.plist; `infuse` declared in
  `LSApplicationQueriesSchemes` for availability checks; success/error
  returns show a banner in the app.
- Honest limitations: add-on proxy headers cannot be passed to Infuse,
  so header-gated streams may fail there (the UI warns when a stream
  carries headers); Infuse must be installed (Arabic message if not).
  Progress/watched state bridges through Trakt (below), not the URL API.

### Trakt sync (Wamda <-> Trakt <-> Infuse)

Infuse syncs watched history/playback progress with Trakt natively
(two-way needs Infuse Pro; free sends to Trakt), so Wamda is a full
Trakt citizen and progress flows Wamda <-> Trakt <-> Infuse. The user
enables the **same Trakt account in Infuse** (Settings > Trakt) and
connects it in Wamda's Sync section.

- **Auth**: user creates his own Trakt API app
  (trakt.tv/oauth/applications, redirect `urn:ietf:wg:oauth:2.0:oob`)
  and enters Client ID + Secret in the Sync section (Keychain only,
  never code/UserDefaults/exported settings; no embedded credentials).
  Device-code OAuth: `POST /oauth/device/code`, user_code shown for
  trakt.tv/activate, poll `POST /oauth/device/token` respecting
  interval/expiry (429 slows polling), access+refresh tokens in
  Keychain, auto-refresh via `POST /oauth/token` before expiry,
  disconnect clears tokens. API `https://api.trakt.tv`, headers
  `trakt-api-version: 2`, `trakt-api-key: <client_id>`,
  `Authorization: Bearer …`.
- **Identity mapping is strict**: IMDb `tt…` and `tmdb:…` ids from
  add-on meta/video ids, incl. episode ids `tt…:season:episode`.
  No mappable id → skipped and noted in sync status; never
  title-guessed.
- **Scrobbling** from both internal engines: `/scrobble/start` on
  play, `/scrobble/pause` checkpoints at most every 60 s and on exit,
  `/scrobble/stop` on finish/exit at >=90% (Trakt treats >=90% stop
  as watched; below that stop/pause saves playback progress).
  "Mark watched" pushes `POST /sync/history`. 429 → backoff, no spam.
- **Pull (fully automatic, مزامنة تلقائية)**: `GET /sync/playback`,
  `GET /sync/watched/movies`, `GET /sync/watched/shows` merged
  newest-wins (`paused_at` vs local write time) into
  continue-watching/watched. Auto-triggers, no user action once
  connected: app launch, scenePhase becoming active, Home appearing,
  opening a detail page, before internal playback (latest position
  seeds the player resume), before sending a stream to Infuse
  (latest Trakt position passed as Infuse resume), immediately on
  return from Infuse (`wamda://success`), and a 5-minute refresh
  timer while the app is active (stopped in background). Debounced
  (1/min throttle unless forced pre-playback/return) and rate-limit
  aware (429 backoff). The زامن الآن button remains only as a small
  fallback; UI copy presents sync as automatic with last-sync time.
- **UI**: Sync section shows connection status, connect/disconnect,
  device code, last sync time, last error (Arabic), skipped-unmapped
  note, and toggles for scrobble / pull / push-watched.
- **Honest status**: engine implemented against Trakt API v2 but
  **unverified live** until Rakan connects his account; the Infuse
  side depends on his Infuse Trakt setting and Pro for two-way sync.

### Remux support matrix (AetherEngine 7.84.0, per upstream docs)

| Area | Support |
|---|---|
| Containers | MKV, MP4, WebM, MPEG-TS/M2TS, AVI, WMV, DVD/Blu-ray ISO & folders, DASH |
| Video | HEVC/H.264/AV1 hardware decode (VideoToolbox/dav1d), software fallback for the rest of FFmpeg's codecs |
| Dolby Vision | P5, P8.1, P8.4 native; **P7 (UHD Blu-ray) converted to 8.1 with the FEL enhancement layer folded into the RPU curves** (`DolbyVisionFelCurves`); AV1 P10. Real TV mode switch via Match Content |
| HDR | HDR10, HLG presented natively; HDR10+ metadata stripped (`hdr10PlusHandling = .strip`) so HDR10+ files present their HDR10 base layer on the C2 |
| Audio decode | TrueHD, DTS, DTS-HD MA, E-AC-3, AC-3, FLAC, AAC… decoded internally (the LG C2 cannot decode DTS) |
| Audio output (default) | Stereo downmix for TV speakers + dialogue lift (+6 dB), optional night-mode compression and loudness normalization; surround/lossless-PCM bridge presets kept for a future soundbar |
| Heights | TrueHD Atmos / DTS:X height channels are **not** rendered (traits off, TV speakers); the lossless 7.1 bed is downmixed instead. No raw TrueHD/DTS:X bitstream passthrough — tvOS does not offer it on the normal route, and there is no receiver to passthrough to |
| Subtitles | Embedded text (SRT/ASS/WebVTT…), **PGS bitmap** (drawn as images), DVB/DVD/teletext, external sidecars from add-ons; styled per Wamda settings |
| Buffering | Forward buffer presets ≈40 s / ≈120 s (default) / ≈300 s with session-cache byte budgets (0.5 / 1.5 / 4 GiB), bounded by free disk |

Honest limits: P7 FEL via curve fold loses the enhancement layer's local
detail (12-bit refinement/grain) versus full dual-layer composition;
HDR10+ dynamic metadata is not shown on the C2 (base layer only);
height channels are folded into the downmix, not reproduced; playback
smoothness on Rakan's network/device is **not yet verified** — that
needs the first IPA on his Apple TV.

### LG C2 profile & recommended settings

The LG C2 supports Dolby Vision (incl. IQ), HDR10 and HLG, 4× HDMI 2.1,
and has **no HDR10+** and **no DTS decoding**. Wamda defaults assume this
panel (`panelPresentsDolbyVision = true`, HDR10+ stripped to base layer,
internal DTS/TrueHD decode + TV-speaker downmix).

Recommended setup:
- **Apple TV** → Settings → Video and Audio: Format **4K SDR** (so the UI
  stays SDR and titles switch the TV per format), Match Content:
  **Dynamic Range ON, Frame Rate ON**. Chroma 4:4:4 if the cable allows.
- **LG C2** → HDMI Deep Color **ON** for the Apple TV input; picture mode
  **Cinema** for Dolby Vision, **Filmmaker Mode** for HDR10/HLG/SDR;
  TruMotion / motion interpolation off for film content.
- **Network**: UHD remuxes average 55–90 Mbps with spikes above
  110 Mbps. **Wired Gigabit Ethernet to the Apple TV is strongly
  recommended** above ~80 Mbps; Wi-Fi can stutter on bitrate spikes even
  with high nominal speed, and the deep buffer only hides short dips —
  it cannot fix a link slower than the file.

### Licensing (remux engine)

AetherEngine is LGPL-3.0 with an App Store exception; FFmpeg ships as
dynamic `AetherLib*` frameworks (LGPL-2.1+) and must stay dynamically
embedded. libdovi (MIT, © quietvoid) and Anime4K (MIT, © bloc97) notices
are in `LICENSES.md` and the in-app About section. Exact tag pinned:
7.84.0. Estimated size impact ≈ +11 MB (one adopter's measurement);
confirm from the first CI artifact.

### Persistence & privacy

- Settings/profiles/library/add-on list: JSON in UserDefaults (per profile).
- Secrets (account tokens, Trakt/TMDB tokens): Keychain only.
- No analytics, no tracking, no network calls except to add-ons the user
  installed and (later) the account/sync services the user connects.

### Feature batch (2026-12-20, all requested items except iCloud)

- **Stream sorting/filtering + smart play**: titles parsed for quality,
  DV/HDR10+/HDR10, remux, codec, audio, size, language hints. Ranking
  preferences (prefer remux/DV, max size, preferred quality/audio
  language/codec) drive sort orders, quality/HDR filters, and the
  one-click تشغيل button, which shows badges explaining the pick and
  respects the chosen player including Infuse.
- **Subtitle sync (مزامنة الترجمة)**: on playback start Wamda
  automatically selects the preferred-language subtitle (chosen file
  first, else embedded/external), applies the saved per-title/global
  offset, and verifies the file/track loads, showing a non-blocking
  top toast «تمت مزامنة الترجمة» / «فشلت مزامنة الترجمة» (~3 s).
  اختيار ملف الترجمة picker sits beside server selection on the
  detail page and in player controls, listing external add-on files
  (language · format · source) plus embedded tracks; the chosen file
  is remembered per title (server memory). Manual إعادة مزامنة
  الترجمة in the player subtitle menu re-runs sync with the same
  toast. Honest scope: this is preferred-track selection + offset
  application + load verification — NOT audio-based auto-alignment,
  and external files cannot attach on the native AVPlayer path
  (embedded legible track is selected/verified there instead).
- **Subtitle/audio offsets**: ±5 s in 50/500 ms steps in player tools,
  persisted per title with global defaults. Host-drawn subtitles and
  remux audio delay apply them; the native AVPlayer path cannot delay
  audio or embedded subtitles (stated in UI).
- **قائمتي / My List**: dedicated navigation section; local library and
  Trakt watchlist are one unified list, synced automatically both ways
  on the same triggers as progress. Add/remove from detail and by
  long-pressing any poster; sort by recently added/title/year/rating.
- **Clean posters + multi-source ratings**: no rating badge on posters
  (all poster overlays off by default). Detail page ratings row sits
  with the meta line above the synopsis: IMDb (add-on meta), Rotten
  Tomatoes + Metacritic (OMDb, user key in Keychain), Trakt community
  (when connected), TMDB vote (user token). Each source toggleable;
  missing data hides the source; scores are never fabricated; cached
  7 days per title.
- **Trailer camera tile**: بلاطة الإعلان on detail; focus for ~600 ms
  starts a muted inline preview in the backdrop (toggleable, default
  on), focus away/leaving/playback stops it, select plays fullscreen
  with sound (no progress/Trakt recording). Direct trailer URLs from
  add-on meta only; YouTube-only trailers show an honest note.
- **Detail layout** (reference photo): title large over backdrop with
  gradient scrim, genres • duration • year + ratings, synopsis, action
  row (تشغيل / اختيار السيرفر / إضافة للقائمة / الإعلان), season chips
  (الموسم 1…), horizontal landscape episode cards with still, number +
  title, air date, overview, watched check/progress, spoiler hiding.
- **Clock**: optional إظهار الساعة toggle + يمين/يسار position; top-corner
  overlay across the app, explicit physical side regardless of RTL,
  updates every minute, locale 12/24h format.
- **Poster quality** عادية/عالية/4K (default عالية): known-CDN URL
  upgrading (TMDB w500/w780 → w1280/original, Metahub, generic size
  segments), highest variant for backdrops/hero in 4K, NSCache +
  ImageIO downsampling at display size. Actual resolution depends on
  what the add-on provides — 4K requests the largest offered variant.
- **Live playback stats** overlay toggle: bitrate (labelled estimate
  when derived), resolution, codec, HDR, buffer seconds, dropped
  frames where the engine exposes them (native access log; remux
  shows — rather than inventing a number).
- **Sleep timer** 15/30/45/60/90/end-of-episode + **playback speed**
  0.5–2x in player tools, both engines.
- **تقويم calendar**: next 14 days from Trakt calendar + followed
  shows' episode release dates; opt-in local notifications (permission
  requested only when enabled; tvOS has no notification centre).
- **Profile PIN + kids mode**: 4-digit PIN, salted SHA-256 hash in
  Keychain; gates switching into a profile, leaving a kids profile,
  and Settings/add-on management from kids. Optional max certification
  filter; unknown certification stays visible (most add-ons omit it).
  No PIN anywhere = nothing locked (no lockout trap).
- **Top Shelf extension**: continue-watching via App Group
  `group.com.rakan.wamda`, deep-linking `wamda://title/<type>/<id>`.
  **Signulous caveat**: app-group entitlements may be stripped or
  rejected by re-signing depending on the certificate; then the Top
  Shelf is simply empty and the app is unaffected. Hand-written
  pbxproj target — highest first-CI risk in this batch.
- **Viewing stats + recommendations**: local hours/completed/top
  genres + Trakt stats when connected; Trakt recommendations row on
  Home with posters resolved via add-on meta by IMDb/TMDB id.
- **Final icon بوابة الضوء**: original doorway concept tile #5 cropped
  and upscaled; masters stored as base64 text
  (`Assets/icon-square.jpg.b64` 1024², `Assets/icon-wide.jpg.b64`
  1280×768); CI decodes and `sips`-resizes into
  `AppIcon.brandassets` (400×240 + 1280×768 single-layer imagestacks,
  1920×720 + 2320×720 Top Shelf images). No placeholder generation.
- **iCloud backup: explicitly deferred to future updates** at Rakan's
  request — not implemented in this batch.

## Roadmap

### v0.1 MVP (this scaffold → first IPA)
- [x] Project, CI unsigned-IPA workflow, Arabic-first shell
- [x] Full customization settings model + UI, persisted per profile
- [x] Add-on manifest import, catalog rows on Home, Discover, Search
- [x] Detail page with meta/episodes, stream aggregation across add-ons
- [x] AVPlayer + AetherEngine remux playback, auto-selection, fallback ladder
- [ ] First macOS CI compile; fix whatever it finds
- [ ] Install on Rakan's Apple TV via Signulous; remote/focus QA pass

### v0.2
- Stremio + Nuvio account login & add-on/library sync (after API verification)
- Continue-watching with real playback progress; watched state sync
- Subtitle styling applied in the native player (remux overlay already styled)
- Skip-intro / next-episode behavior wired to playback

### v0.3
- Remux tuning from on-device testing (buffer defaults, seek behaviour,
  PGS rendering position/scale, dialogue/night presets)
- TMDB sync engine (Trakt engine implemented; live verification pending)
- Collections editing UI, custom-row picker UI (model already supports both)

## Known limitations

- **Not compiled yet** (Linux authoring environment). Expect first CI run to
  surface small Swift/SwiftUI issues. Deployment target is now tvOS 17.4+
  (AetherEngine floor) and CI runs on the `xcode-27` runner image
  (Xcode 27 / Swift 6.4); macos-latest stops at Xcode 26.6 and cannot
  build the engine.
- Stremio/Nuvio account sync and TMDB sync: stubbed, see above.
- Trakt sync: implemented, unverified live until Rakan connects his
  account and tests the Infuse bridge on device.
- Remux playback is integrated against AetherEngine's documented public
  API but **not verified on device**; DV P7, PGS, downmix quality and
  buffer behaviour need Rakan's Apple TV + LG C2 to confirm.
- App icon: final بوابة الضوء doorway (concept tile #5) as single-layer
  brand assets generated in CI from base64 masters (see below); layered
  separation was not feasible from the concept tile.
- `NSAllowsArbitraryLoads` is enabled so user add-ons/streams over plain HTTP
  work in this personal sideloaded build. Revisit if this ever targets the
  App Store (it currently does not).

## Approved feature batches (2026-12-20, batches 1+2)

Batch 1: cast & crew row (add-on names; TMDB photos/roles/filmography
with user token; person works page with add-on search fallback),
قد يعجبك أيضًا similar row (add-on recommendations → TMDB → genre-matched
catalogs), personal star rating synced to Trakt /sync/ratings
(POST/DELETE + pull; 1-5 stars ↔ Trakt 2-10), Arabic-subtitle
availability badge (ترجمة عربية متوفرة/غير مؤكدة, cached 24 h,
non-blocking), Home poster-focus trailer preview (~800 ms dwell,
muted, hero area, direct streams only, toggle default on), voice
search guidance (tvOS dictation/Siri Remote mic, Arabic+English),
Discover filters (type/genre/min rating/year range/sort, client-side
plus genre extra where declared), smart lists (أعلى تقييم في قائمتي /
لم أشاهده بعد / أكمل المشاهدة / جديد هذا الأسبوع, toggleable rows),
screensaver (off default, 2/5/10 min idle, crossfading list posters +
clock, any press exits, never during playback), auto theme by time
(day/evening theme + start hours).

Batch 2: cinema mode (deep buffer preset, stats/clock off during
playback, dimmed chrome, session-only restore; settings + player
tools toggle), وش أشوف الليلة؟ (time + mood picker over قائمتي,
runtime/genre/rating scoring, reshuffle), explicit skip segments — تخطي المقدمة / تخطي الملخص / تخطي النهاية —
each with its own settings toggle and يدوي/تلقائي mode, in-player
buttons in both engines, detection priority: stream chapter/metadata
markers (AVFoundation chapters; MKV chapters are not exposed by
AetherEngine to the host) > learned per-show marks (recap/intro/outro
learned separately from user skip/seek actions, averaged, persisted
per show) > sensible defaults (recap button first ~90s, intro button
early jumping ~85s, outro button last ~2 min). Automatic mode only
applies chapter/learned positions, never defaults; outro skip jumps
to the next episode (auto-playing its best stream) when available, pause card (title,
remaining, expected finish), ينتهي الساعة finish badge (updates with
seek/speed), network speed test (range-sample download from a stream
URL the user already has, ~12 MB/8 s cap, Mbps + remux suitability;
no third-party speed-test service), server memory (last stream
signature + audio/subtitle choice per title, auto-restored in smart
pick when available again), finale alerts (آخر حلقة بالموسم /
نهاية المسلسل from episode data + show status), server comparison
table (quality/size/audio/HDR/subtitles side by side, parsed from
stream names), guest mode (temporary session: no history/list/
ratings/offsets writes, no Trakt scrobble/sync; clean exit), auto-play
quality filters (min/max quality, only-4K-remux, exclude CAM/TS/SD,
preferred HDR, max file size; smart pick respects them and explains
when nothing matches, manual list always available).

Honest limits: cast photos/filmography and best similar results need
the user's TMDB token; Arabic-subtitle negative state is "unconfirmed"
(add-ons may not declare subtitles per episode/server); focus preview
and trailer tile only play direct trailer streams (YouTube-only
trailers cannot play in-app); voice dictation is tvOS's, not custom
speech recognition; Discover/smart-list quality depends on catalog
metadata (year/rating/genre/added date); screensaver idle detection
resets on section/playback changes (no global remote-event monitor);
speed test measures the chosen stream's server path, not raw ISP
speed, and some servers reject range samples; skip-segment learning
needs a few episodes per show and default buttons are approximations
until chapters or learned marks exist; guest mode still uses the active
profile's settings/add-ons read-only. iCloud backup remains deferred
to a future update per Rakan. Not compiled yet.

## Round: Rakan device feedback (build #7, 2026-12-21)
48 items + additions implemented in code (not yet built/tested): focus/play/search/back core fixes, RTL row focus both directions, full-screen rotating hero on Home+Discover (Discover filter row removed), detail layout per reference (poster left, meta/synopsis/cast, icon-only actions, like/dislike replacing stars, season chips from 1, episode still fallbacks + watched eye), max-quality detail artwork (ceiling = add-on source), poster morph-to-landscape + shine + 3s muted trailer preview (off/1/3/5 setting), add-to-list fly animation, screensaver idle fix (focus-movement resets, posters from add-ons), themes with distinct character, accent affects focus only, glass clock capsule, text size 30-200%, new fonts with subtitle preview, layout/poster popups, player + featured-add-ons sections reworked, real JSON import/export, professional About, stats layout, Trakt calendar, My List sort bar removed + home-rows bug fix, clean posters (badges/title default off), Origin-style ratings boxes + rating-services linking section (IMDb/RT/Metacritic via OMDb key, TMDB, Trakt), OLED extra black, name = Wamda (no ✨), icon: CFBundleIcons added + @2x renditions restored.
Accounts: real Stremio login via api.strem.io (authKey Keychain, addon collection import); Nuvio has no verifiable public API — clear explanation + manifest alternative. Debrid: Real-Debrid + TorBox key connect/test + infoHash resolve via his own keys. iCloud still deferred.
