# Home map card — restore the real basemap (option 3)

**Status:** analysis done, implementation BLOCKED on one thing only — a CARTO
API key in `.env`. Written 2026-12-09.

Decision taken: option 3 of three. Get the free CARTO key, put the real dark
basemap back on the Home "Who's Leading Near You" card, and keep the PNG
snapshot cache so it stays cheap.

---

## What is already done (nothing to build)

This is the surprise of the analysis and it shrinks the job a lot.

`lib/widgets/map_tile_layer.dart` **already** reads `CARTO_API_KEY` from `.env`,
already uses the post-August-2026 `/rastertiles/dark_all/` endpoint, already
appends `?key=`, and already falls back to OpenStreetMap light tiles when the
key is missing. `.env.example` already documents the variable.

`lib/utils/home_map_snapshot.dart` is **fully intact** — all 163 lines of the
capture-once-then-serve-a-PNG cache, including the release-mode
`debugNeedsPaint` crash guard that cost a production bug in 1.1.3. It is
currently dormant with zero callers, not deleted.

So the key does not need plumbing. It needs *obtaining*.

## What the key alone changes, before any card work

The moment `CARTO_API_KEY` lands in `.env`, four maps that are live today
switch from OSM light tiles to the CARTO dark basemap **in dark mode only**:

| Screen | File |
| --- | --- |
| Full-screen cinematic map | `lib/screens/map/map_screen.dart:363` |
| Track live session | `lib/screens/track/track_live_screen.dart:320` |
| Track session detail | `lib/screens/track/track_session_detail_screen.dart:784` |
| Share-card map render | `lib/widgets/share_cards/map_share_card.dart:104` |

That is the intended improvement — a dark map inside a dark app. But it is a
visual change to four screens that currently ship light tiles, so it is not a
no-op and it wants a look on device in both themes.

The share card is the one to check hardest: it is pinned to
`Brightness.light` (`osmTileLayerForBrightness(Brightness.light)`), so it
should keep rendering OSM and **must not** go dark. Shared images have a white
layout around the map. If it darkens, the card is wrong and the cause is that
pin being ignored.

## Bug found during analysis — fix this before adding the key

`_cartoKey` guards only on empty:

```dart
if (brightness == Brightness.dark && key.isNotEmpty) { ... }
```

`.env.example` ships `CARTO_API_KEY=changeme`. Anyone who copies the example to
`.env` — the documented onboarding path, written in the example's own first
line — gets a non-empty key that is not a key. Every dark-mode tile request
then goes to CARTO with `?key=changeme` and comes back stamped **"API KEY
REQUIRED · carto.com/basemaps/apikey"**. That is precisely the defect that
shipped in 1.1.7+44 and caused this whole thread.

`observability_service.dart:274` already knows to do this and has for a while:

```dart
s.isNotEmpty && s != 'changeme' && s.length >= 8;
```

`map_tile_layer.dart` never got the same treatment. Fixed in this change set —
it is three lines, it protects the four maps above, and leaving it in place
would turn "add the key" into a regression for any fresh clone.

## The card restoration itself

Recover `_HomeMapBackground` from `24e07a1^` — the commit before the
2026-11-21 removal. It comes back as a `StatefulWidget` and is a verbatim
recovery, not a rewrite:

1. On mount, look for a cached PNG at the rounded lat/lng + brightness bucket.
2. Hit → `Image.file`, `gaplessPlayback: true`, over an opaque
   `AppColors.background` backing. Zero tiles, zero FlutterMap.
3. Miss → live `FlutterMap` in a `RepaintBoundary`, capture after 3500 ms,
   persist, swap to the PNG for the rest of the widget's life.
4. One retry at +3 s if the capture fails, then give up until the next mount.

Four pieces of the current drawn version stay or go:

- `_FallbackGradient` **stays**. It is the no-home-set background AND the
  pre-cache-resolution background. Both callers still need it.
- `_HomePin` **stays**, and goes back to getting its size from
  `Marker(width: 22, height: 22)` — which is where it got its size before, and
  whose loss caused the 180px purple disc fixed in `134bddd`. The explicit
  `SizedBox(22, 22)` from that fix should stay anyway as belt-and-braces; it
  costs nothing and it is what stops the bug recurring if the Marker is ever
  touched again.
- `_DrawnMapBackdrop` / `_MapTexturePainter` **go** — superseded. Roughly 80
  lines deleted.
- The dead `import 'package:flutter_map/flutter_map.dart'` at line 3 becomes
  live again. (It survives `flutter analyze` today only because the doc comment
  references `[FlutterMap]`, which the analyzer counts as a usage.)

Imports to restore: `dart:async`, `dart:io`, `package:latlong2/latlong.dart`,
`../../../utils/home_map_snapshot.dart`, `../../../widgets/map_tile_layer.dart`.

---

## What this could break

### Will not break

- **Android.** Nothing here is platform-conditional. Same widget, same `.env`,
  same tile helper on both platforms.
- **The tap behaviour.** The card still opens the Coming-Soon sheet when a home
  is set and the Set-Home sheet when it is not. The background is decoration
  behind an unchanged `InkWell`. The pencil's `HitTestBehavior.opaque` tap
  target is untouched.
- **The no-home state.** Still `_FallbackGradient`. A user without a home pin
  sees exactly what they see today.
- **The bottom info bar.** Entirely outside the changed subtree.
- **Migration 0068 / Supabase / xp_ledger.** No database surface at all.
- **Background isolates.** No Supabase client, so the `EmptyLocalStorage`
  session-safety rule is not in play.

### Could break — watch these

1. **Theme toggle.** The widget reads `Theme.of(context).brightness` in
   `didChangeDependencies` and re-resolves the cache per theme. Light and dark
   PNGs are cached under separate filenames so a toggle swaps rather than
   recaptures. This is the project's known
   theme-rebuild-dependency trap and the recovered code already handles it —
   but it is the single most likely place for a regression, so toggle
   light↔dark on Home twice during verification.
2. **First-mount cost on Home.** Home is the launch screen. The first visit
   after a fresh install (or after a home-location change) instantiates a live
   `FlutterMap` and downloads zoom-12 tiles. That is one-time per
   location+theme and the pre-removal build did exactly this, but it is real
   work on the app's most performance-sensitive screen. `MapPreviewCard` is
   already wrapped in a `RepaintBoundary` at `home_screen.dart:623`, which
   helps.
3. **CARTO commercial quota.** 1M tile requests/month on the commercial tier,
   and StepBattle sells a subscription so the commercial tier is the one that
   applies — not the 5M non-commercial allowance. The snapshot cache is what
   makes this safe: one capture per user per location per theme, not one per
   Home visit. If the cache ever silently fails, every Home mount becomes a
   tile fetch and the quota becomes reachable. Worth a PostHog counter on
   `homeMapSnapshot:captureFailed` before this is considered finished.
4. **Attribution.** No map in the app renders attribution today — not the four
   live ones, not this. OSM's policy and CARTO's terms both require it. This
   change does not create the deficit but it does put a basemap on the screen
   every user sees on every launch, which moves it from "four interior screens"
   to "the front door". Pre-existing, out of scope here, should not stay
   unlogged.
5. **A real map on a Coming-Soon feature.** "Who's Leading Near You" taps
   through to a Coming-Soon sheet. A drawn texture reads as a placeholder and
   sets expectations accordingly; a real basemap of the user's actual city
   reads as a working feature and makes the Coming-Soon sheet more of a letdown.
   This is a product call, not a technical one, and it is the one genuine
   argument for leaving the drawn version in place until the feature ships.

### Rollback

`git revert` of the restoration commit returns the drawn texture. Stale PNGs in
the app documents directory are then simply never read — the `_version`
constant in `HomeMapSnapshot` ('v2') exists to invalidate them if the visual
design changes again.

---

## Order of work

1. ✅ Guard `changeme` in `map_tile_layer.dart`. Done — independent of
   everything below and protects the four existing maps.
2. ⬜ **User:** get the free key at `carto.com/basemaps/apikey` and add
   `CARTO_API_KEY=<key>` to `.env`. No account needed, no card.
3. ⬜ Verify the four existing maps in both themes, especially that the share
   card stays light.
4. ⬜ Restore `_HomeMapBackground` from `24e07a1^`.
5. ⬜ `flutter analyze`, then Home on device: fresh install, theme toggle twice,
   change home location, kill and relaunch to confirm the PNG is being served
   and not recaptured.
6. ⬜ Decide item 5 above — real map on a Coming-Soon card, yes or no.
