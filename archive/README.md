# FileKey 1.13, kept at v113.filekey.app

This branch is the web app as filekey.app had it before 1.14: version 1.13.2, from `main` at `be7638b` (December 28, 2026). It's for people who still need it, for example for its contacts and share keys. It stays as it is, and it isn't meant to be merged.

- [`site/`](site) is everything that v113.filekey.app serves. The three files that do the work, `dist/app.js`, `dist/worker.js` and `recover.html`, are the ones that filekey.app had that day, byte for byte.
- What differs from 1.13.2 is in `git diff be7638b -- reference`: a line at the top that leads to the current version and can be closed, the name "FileKey 1.13", no homepage or downloads, and a request to search engines to stay away.
- The same passkeys work there and on filekey.app, because FileKey asks for them under `filekey.app` on every address that ends in it. Contacts and settings don't come along: browsers keep them for each address by itself. Under Contacts, 1.13 has Export and Import.

## Where it runs

On Cloudflare, with no code of ours on the server:

- The Worker `filekey-v113` holds the files of `site/`. Its addresses at workers.dev are off.
- The Worker route `v113.filekey.app/*` leads to it.
- The DNS record `v113` (AAAA `100::`, proxied) is there because a route needs one. It leads nowhere by itself.
- The redirect rule "v113.filekey.app: http to https" is there because a Worker answers over http too. Browsers never use http for an address that ends in .app, so it's for everything else.

The zone's own certificate for `*.filekey.app` covers the address.

## Changing it

Only if a security hole in 1.13.2 turns up, or a browser stops running it.

1. In `reference/`, with Bun 1.3.14: `bun install --frozen-lockfile`, make the change, then `bun test && bun run build:web && bun ../archive/build.ts`. If one of the three files above changes, `build.ts` stops and wants its new SHA-256.
2. In `archive/`, signed in to Cloudflare: `npx wrangler@4.177.0 deploy`. It only replaces the files. The route, the DNS record and the redirect rule stay as they are.
3. `check.mjs` tries it with made-up passkeys, next to filekey.app and the version on staging: the same keys, files that open in every direction, sharing, the recovery code, no connection. Its first lines say what it needs, also for trying a change before step 2.

To take it down, delete the route first, then the DNS record, the redirect rule and the Worker.
