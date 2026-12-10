# Custom icons — drop point

Item 3 of the 2026-12-08 batch is waiting on these three files. Flaticon
serves them from a page, not a direct link, and the free tier requires
attribution, so they need downloading by hand.

Save each as **PNG, 512 px**, with exactly these filenames:

| File | Flaticon page | Replaces |
|---|---|---|
| `mission.png` | https://www.flaticon.com/free-icon/mission_1628579 | `Icons.flag_rounded` on the Featured card **and** `Icons.directions_walk` on Today's card — you asked for the same mission icon in both |
| `run.png` | https://www.flaticon.com/free-icon/running-man_5073994 | `Icons.directions_run`, the Track tab in the bottom nav |
| `sneaker.png` | https://www.flaticon.com/free-icon/sneaker_8160075 | *probably unused* — see note |

**On `sneaker.png`:** you first asked for it on the date chip, then said
"use the same updated mission icon for todays and featured as well",
which takes that slot. Download it anyway if you want it somewhere; say
where and I'll wire it. Otherwise skip it.

Once the files are here, tell me and I'll do the rest: the `pubspec.yaml`
asset entry, the three swaps, and tinting them to `AppColors.primary`
so they still follow the light/dark theme the way the current
`Icon` widgets do.

**Attribution.** Flaticon's free licence needs a visible credit. The
natural home is Settings → About, next to the existing licence text —
I'll add it in the same change.

## Wired — 2026-12-08

All three are declared in `pubspec.yaml` (file by file, so this README
isn't bundled into the APK) and rendered through
`lib/widgets/app_icon.dart`.

| Asset | Mounted at |
|---|---|
| `mission.png` | Today's Mission card, Featured Missions card |
| `running-man.png` | Track tab, bottom nav |
| `sneaker.png` | Today's cell in the Home streak strip (mounted 2026-12-10) |

Credits for all three live in Settings → Support & About → Icon credits
(`lib/sheets/icon_credits_sheet.dart`). Mounting a new asset means adding
its `_Credit` entry in the same change — the free licence wants the credit
visible in the product, not just in this file.

### Optical sizing — why `AppIcon` exists

A Material glyph draws into a 20dp live area inside a 24dp box (~83%).
Flaticon art has no such convention. Measured alpha bounding boxes:

| Asset | Content box | Fills |
|---|---|---|
| `mission.png` | 512×512 at (0,0) | **100%** |
| `running-man.png` | 483×486 at (13,13) | 95% |
| `sneaker.png` | 448×415 at (32,49) | 88% |

So dropping `mission.png` in at the same nominal size as the
`Icons.flag_rounded` it replaced would render ~20% larger and read as
heavier than its neighbours. `AppIcon` keeps the LAYOUT box at the
nominal size — nothing reflows — and scales the artwork inside it to
`0.833 / fillRatio`.

**If you replace any of these files, re-measure** and update
`fillRatio` in `AppIconAsset`:

```bash
python -c "
from PIL import Image
im = Image.open('assets/icons/mission.png').convert('RGBA')
b = im.getchannel('A').getbbox()
print('fills', max(b[2]-b[0], b[3]-b[1]) / im.size[0])
"
```

### ⚠️ Attribution is incomplete — needs you

Flaticon's free licence wants **"Icon made by \<author> from
www.flaticon.com"**, and I could not get the author names: Flaticon
returns HTTP 403 to automated requests on all three pages.

Settings → Support & About → **Icon credits** is live and credits
Flaticon with a link per icon, so the credit is visible in-product. But
each entry currently reads "Icon from Flaticon" rather than naming the
designer.

To finish it: open each page in a browser (or check the download's
licence file), then set `author:` in the `_credits` list in
`lib/sheets/icon_credits_sheet.dart` — the field already exists and the
sheet switches to "Icon by \<name>, from Flaticon" as soon as it's
non-null. One word per icon.

I deliberately left it null rather than writing a plausible-looking
name; a wrong attribution is worse than an incomplete one.
