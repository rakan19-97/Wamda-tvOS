# Assets

Final icon: **بوابة الضوء** (doorway of light) — arched doorway with
warm orange light and a dark play triangle, cropped from concept
tile #5 of the original concepts sheet (Rakan's choice; the refined
marble version was discarded).

The repo is pushed as text only, so the icon masters live as base64
text in `Assets/icon-square.jpg.b64` (1024×1024) and
`Assets/icon-wide.jpg.b64` (1280×768). CI decodes them and uses
`sips` to generate the PNGs inside `AppIcon.brandassets`:
400×240 and 1280×768 single-layer imagestacks (the scene cannot be
cleanly separated into back/front layers), plus 1920×720 and
2320×720 Top Shelf images. `ASSETCATALOG_COMPILER_APPICON_NAME =
AppIcon` is set in the project. The generated PNGs are not committed.
