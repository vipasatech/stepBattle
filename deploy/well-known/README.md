# `/.well-known/` files for stepbattle.fit

These two files live in **this** repo so they stay next to the app that
depends on them, but they are **served from the website**. Copy them into
the `stepbattle_web` repo at `public/.well-known/` and deploy.

Without them, shared profile links open the browser instead of the app —
and both platforms fail **silently**, with no error anywhere in the app.

---

## `apple-app-site-association`

Ready to deploy as-is.

`B333G84DWU` is the Apple Team ID; `com.vipasa.stepbattle` is the iOS
bundle id. Both are already what `ios/Runner/Runner.entitlements`
declares via `applinks:stepbattle.fit`.

Serving requirements — all four matter, and three of them are the usual
reason this silently does not work:

- served over **HTTPS with a valid certificate**
- at exactly `https://stepbattle.fit/.well-known/apple-app-site-association`
- **no `.json` extension** on the filename
- **no redirect** — not even `www` → apex, and not a trailing-slash
  redirect. Apple does not follow them
- `Content-Type: application/json`

On Vercel, add to `vercel.json` so the extensionless file is served with
the right type:

```json
{
  "headers": [
    {
      "source": "/.well-known/apple-app-site-association",
      "headers": [{ "key": "Content-Type", "value": "application/json" }]
    }
  ]
}
```

Verify after deploy:

```bash
curl -sI https://stepbattle.fit/.well-known/apple-app-site-association
# want: HTTP/2 200, content-type: application/json, and NO redirect
```

Apple also caches this through its CDN. A freshly installed app picks it
up on install; an already-installed app can take up to 24h, or reinstall
to force it.

---

## `assetlinks.json`

**Not ready — one value is still a placeholder.**

Replace `REPLACE_ME_WITH_PLAY_APP_SIGNING_SHA256` with the SHA-256 from:

> Play Console → your app → **Test and release → Setup → App signing**
> → **App signing key certificate** → SHA-256 certificate fingerprint

It must be the **app signing** fingerprint, not the **upload** key.
`android/app/upload-keystore.jks` in this repo is the *upload* key — if
Play App Signing is on (it is, for anything published since 2021), Google
re-signs the APK with a different key, and verification runs against what
is actually installed on the device. Using the upload fingerprint is the
single most common reason App Links do not work.

Format: uppercase hex, colon-separated, e.g.
`AB:CD:EF:...` (32 byte pairs).

Verify after deploy, against a **release** build installed from Play:

```bash
adb shell pm get-app-links com.stepbattle.stepbattle
# want: stepbattle.fit: verified
```

Google's own checker:
<https://digitalassetlinks.googleapis.com/v1/statements:list?source.web.site=https://stepbattle.fit&relation=delegate_permission/common.handle_all_urls>

---

## Note on `www`

The Android intent filter deliberately covers the **apex only**. On
Android 12+ every host in an `autoVerify` filter must verify or none of
them do — so adding `www` while it 301s to the apex would silently break
the apex too. `ShareLinks.host` only ever generates apex links.

If you later want `www` to work, it must serve both files itself without
redirecting, and only then should it be added to the manifest and to
`Runner.entitlements`.
