# FileKey E2E differential test suite

Headless, fully automated end-to-end tests that drive the **real deployed** apps
(go.filekey.app and filekey.app) with a CDP **virtual passkey**, so there are no
fingerprints to provide. They run the suite-0x02 self-encryption change through the
actual UI + WebCrypto + WebAuthn, and diff behaviour across staging (new code) and
prod (old code).

## Run

```
cd reference/e2e
npm install            # installs playwright-core (browsers are reused from the local cache)
node run.mjs           # full suite; prints a pass/fail matrix, exit 0 if all critical cells pass
```

Standalone de-risk scripts (subsets, faster to iterate on):
`derisk-identity.mjs`, `derisk-roundtrip.mjs`, `derisk-large.mjs`, `derisk-share.mjs`.

The app is one box since 1.14; before that it was a chat. `lib.mjs` knows both, since staging can be ahead of prod.

To try builds before they're deployed, serve them and say where they are. The passkeys then belong to `localhost`, which
both share, so a build of `main` stands in for prod and the files still go both ways:

```
bun run build:web && PORT=8787 bun run serve      # in reference/ of the checkout to test
bun run build:web && PORT=8788 bun run serve      # in reference/ of a checkout of main
FILEKEY_E2E_STAGING=http://localhost:8787 FILEKEY_E2E_PROD=http://localhost:8788 node run.mjs      # in reference/e2e
```

The cells about headers, GitHub and the Microsoft Store need the real sites and fail there. On Linux, a UTF-8 locale is
needed too (`LANG=C.UTF-8`), or Chromium can't take the file with a foreign name.

Cross-engine crypto portability (Chromium + WebKit/Safari + Firefox), no WebAuthn needed:

```
npx playwright install webkit firefox            # in reference/e2e, one-time: the non-Chromium engines
bun build cross-engine-entry.js --target browser --format iife --outfile cross-engine-bundle.js
node cross-engine.mjs                             # runs suite-0x02 encrypt/decrypt + identity on all 3
```

It serves the real reference core over `http://localhost` (a secure context, so `crypto.subtle`
works) and asserts the deterministic 0x02 output + derived identity are byte-identical on every engine.
The virtual-passkey UI harness (`run.mjs`) is Chromium-only because the CDP virtual authenticator is a
Chrome feature; this script covers the crypto on the other engines instead.

## Browser

Uses the "Google Chrome for Testing" (Chromium) build that belongs to the installed Playwright. If it isn't in Playwright's
cache yet, `npx playwright install chromium` gets it. `FILEKEY_E2E_CHROME=/path/to/chromium` takes another one instead.

## What it covers (`run.mjs`)

- Static assets on staging: favicon/app icons resolve as images with the intended
  Cache-Control, and og.png serves at its declared 2000x1050.
- Site layout on staging: the homepage at `/` (no install settings), the app at `/web/`
  (`/web` redirects there; the manifest starts and stays in `/web/` with id `/`; the service
  worker precaches `/web/` and `/home.js`), and `/mac/` with an update file whose build and
  a `FileKey.dmg` whose SHA-256 match what the page prints. The suite finds the app on any
  site with `appUrl()`, so it runs against `/web/` or a site that still serves the app at `/`.
- The homepage's download by system on staging: Windows and Linux visitors get theirs, everyone
  else the Mac's, phones and tablets too, also an Android tablet that asks for the desktop site.
- Script caching on staging: `/dist/*.js`, `/sw.js`, `/home.js` and `/blog.js` come with
  `Cache-Control: no-cache`, so a deploy reaches returning visitors at once. Cloudflare's
  Browser Cache TTL can replace that header with its own max-age; if this fails that way, the
  fix is a Cloudflare Cache Rule for filekey.app and go.filekey.app only (Browser TTL: respect
  origin), not the zone-wide setting, which covers every host on the zone.
- Homepage star count (not critical): Vercel's build fills it in (`web/build-stars.ts`), so
  staging showing the fallback number committed in `web/index.html` while GitHub's count
  differs means that step didn't run.
- "Learn more" on staging (not critical): it opens below the app's first screen, and the same link closes it again.
- A new visitor's first file on staging: the file first, then the passkey, the browser's window for saving (a stand-in for it),
  and the recovery code, which then opens the file in the recovery tool, as a page of the site and as the file for keeping.
- Staging self round-trips (suite 0x02): small, empty, unicode/long filename, 65 MiB (worker path, both ways), several files,
  a folder.
- Same passkey == same identity on both sites (shared RP-ID `filekey.app`), going by the share key in the link that
  each of them gives.
- Prod emits the EXPECTED suite (default 0x02; a prod that emits 0x01 reads as a
  rollback and fails loudly). For the next staged suite rollout, run with
  `EXPECT_PROD_SUITE=0x01` to re-enable the old-prod differential assertions.
- **Forward path**: prod opens a staging 0x02 file byte-exactly (or, in staged-migration
  mode, rejects it fail-closed with no plaintext).
- **Cross-deploy compat**: staging opens a prod-made file.
- Wrong identity cannot decrypt a 0x02 self file.
- Files from someone else: a visitor without a passkey encrypts a file through the link that Bob's page gives, and Bob opens it
  (suite 0x01 HPKE). Once more with a link as they were sent in 2026: to the homepage, and with a name. Critical on purpose: once
  prod is on 0x02 this is the standing deployed-app proof that legacy 0x01 files still decrypt.

Companion scripts: `gen-icons.mjs` and `gen-og.mjs` regenerate the raster icons and the
og share card (both self-check their output); `prod-verify.mjs` polls prod post-deploy
for version liveness, assets, and a crypto smoke round-trip. It expects the version in
`web/version.json` (override with `EXPECT_VERSION`), and `EXPECT_COPY` / `FORBID_COPY`
add an optional copy gate for wording deploys. `compare.mjs` is for the move from Vercel to Cloudflare: it
compares two addresses of the site file by file, and needs no browser.

## How the virtual passkey works

The CDP virtual authenticator needs `hasPrf: true` + `ctap2Version: "ctap2_1"` to do the
WebAuthn PRF extension FileKey relies on (see `lib.mjs`). One authenticator + the shared
`filekey.app` RP-ID means a single credential is the same identity on both deployments,
which is what makes the cross-version (differential) cells meaningful.

> Note: this exercises the app with a *virtual* authenticator, not the real platform
> Touch ID path. That ceremony is unchanged by the suite-0x02 release, so it's low-risk,
> but a one-off manual unlock with a real passkey is the belt-and-suspenders check.
