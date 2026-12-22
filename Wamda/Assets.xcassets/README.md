# Assets

Final icon: **بوابة الضوء** (doorway of light) — arched doorway with
warm orange light and a dark play triangle, cropped from concept
tile #5 of the original concepts sheet (Rakan's choice; the refined
marble version was discarded).

The repo is pushed as text only, so the icon masters live as base64
text in `Assets/icon-square.jpg.b64` (1024×1024) and
`Assets/icon-wide.jpg.b64` (1280×768). CI decodes them and uses
`sips` to generate the PNGs inside `AppIcon.brandassets`:
400×240 (@1x + 800×480 @2x) and 1280×768 imagestacks (the scene
cannot be cleanly separated into back/front layers), plus
1920×720 / 3840×1440 and 2320×720 / 4640×1440 Top Shelf images.
The brandassets top-level Contents.json MUST declare the 2x
entries (size in points, scale 2x) and CI MUST generate the
@2x PNGs -- a 4K Apple TV loads the 2x icon variant, and
without it the home screen shows a white placeholder. `ASSETCATALOG_COMPILER_APPICON_NAME =
AppIcon` is set in the project. The generated PNGs are not committed.
