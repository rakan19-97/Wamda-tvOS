# Assets

Final icon: **بوابة الضوء** (doorway of light) — arched doorway with
warm orange light and a dark play triangle, cropped from concept
tile #5 of the original concepts sheet (Rakan's choice; the refined
marble version was discarded).

The repo is pushed as text only, so the icon master lives as base64
text in `Assets/icon-wide.jpg.b64` (1280×768; `icon-square.jpg.b64`
1024×1024 is the agreed full-arch source). Since 2026-12-22 the wide
master shows the **whole arch and floor**, recomposed from the
square master (fitted to frame height, stone walls extended
sideways). Before that it was a zoomed centre crop with the arch cut
off, unchanged since 2026-12-20 — generation rebuilt that same image
every build, so the home-screen logo never changed across updates
even when the in-app lockup did. `Scripts/generate-icon.sh` now
deletes stale generated PNGs first, verifies the master is
1280×768, logs its SHA-256, and refuses the old master hash. The PNGs inside
`AppIcon.brandassets` are **generated on every build** by the
"Generate App Icon" build phase (`Scripts/generate-icon.sh`, first
phase of the Wamda target, before actool) and are not committed.
The icon therefore does not depend on any CI workflow step.

Catalog layout is the standard Xcode tvOS template — do not
"simplify" it back:

- `AppIcon.brandassets/Contents.json`: exactly 4 entries
  (App Icon - Large 1280x768, App Icon 400x240, Top Shelf Image Wide
  2320x720, Top Shelf Image 1920x720), **no `scale` keys at this
  level** and no duplicate entries per scale.
- Each `.imagestacklayer/Contents.json` contains only `info`; the
  images live in `Layer N.imagestacklayer/Content.imageset/`:
  home-screen layers declare `layer.png` 400×240 (@1x) and
  `layer@2x.png` 800×480 (@2x — a 4K Apple TV loads the @2x icon;
  without it the home screen shows a white placeholder), Large
  layers declare a single `layer.png` 1280×768 (no scale).
- Top Shelf imagesets declare `tv` + `tv-marketing` at @1x/@2x:
  1920×720 / 3840×1440 and 2320×720 / 4640×1440.
- The two layers of each stack duplicate the same opaque image (the
  scene cannot be cleanly separated into back/front layers).
- `ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon` (the .brandassets
  name) is set in the project; Info.plist `CFBundleIconName` is
  `App Icon` (the imagestack name) plus `TVTopShelfImage` keys.
- CI additionally runs `assetutil --info` on the built Assets.car
  and fails the build if any required rendition (incl. 800×480) is
  missing.
