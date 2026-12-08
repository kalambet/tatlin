# Tatlin icon artwork

## Current Mac app icon

Debug and Release use [TatlinGlass.icon](../../Tatlin/TatlinGlass.icon). Open it in Icon Composer to edit the two SVG layers and the Light and Dark palettes. The spiral receives the glass treatment and the tower supports use a matte finish. macOS selects the appearance.

## Original tower and menu-bar artwork

The icon is **authored as code** (parametric SVG of Tatlin's *Monument to the Third
International* — a leaning double-helix truss cone), not drawn by hand. This keeps the
geometry exact and lets us re-render at any size on demand.

## Files

| File | Role |
|------|------|
| `gen5.py` | Generator for the original tower design. |
| `icon5.svg` / `icon5_512.png` | Lead candidate output (constructivist red + black on cream). |
| `gen.py`…`gen4.py`, `icon*.svg/png` | Earlier iterations, kept for history. |

## Render pipeline (all tools already installed)

```bash
python3 gen5.py                                   # writes icon5.svg
rsvg-convert -w 1024 -h 1024 icon5.svg -o out.png # SVG -> PNG at any size
# sips        : resize / format-convert
# iconutil    : .iconset -> .icns
```

## Regenerate legacy and menu-bar assets

`tower.py` emits the per-slot SVG variants; render them into the catalog with:

```bash
python3 tower.py                                  # writes tower-*.svg + menubar-*.svg
AC=../../Tatlin/Assets.xcassets
# macOS ladder (squircle): 16/32/128/256/512 @1x+@2x -> $AC/AppIcon.appiconset/
# iOS 1024 square: universal / dark / tinted
# menubar PDFs: rsvg-convert -f pdf menubar-idle.svg -o $AC/MenuBarTower.imageset/...
```
(exact rsvg-convert size list is in git history of this folder / the M3.7 commit).

## Status — M3.7 (done 2026-06-22)

- [x] Direction locked: lattice/engineering truss, constructivist red on cream (icon5).
- [x] Full macOS ladder (16→1024 @1x/@2x) rendered into `AppIcon.appiconset`,
      baked Apple squircle with transparent margins.
- [x] iOS 1024 universal + dark + tinted variants wired into the catalog.
- [x] Monochrome **menubar template** PDFs (idle + recording) as `MenuBarTower` /
      `MenuBarTowerRecording` imagesets (`template-rendering-intent: template`),
      driving `AppModel.menuBarIcon`. Processing state keeps SF Symbol `hourglass`.
- [x] Verified: `BUILD SUCCEEDED`, no asset warnings; compiled `AppIcon.icns` confirmed.
