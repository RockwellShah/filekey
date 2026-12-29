// De-risk #1 (codex's top risk): does ONE virtual passkey yield the SAME FileKey identity
// on both go.filekey.app and filekey.app (shared RP-ID), driving the REAL app headlessly?
// create+unlock on staging -> read its share key; navigate prod (same context) -> unlock -> read
// its share key; assert equal. Diagnostics so failures are debuggable.
import { launch, newSession, gotoAndAuth, shareKey, STAGING, PROD } from "./lib.mjs";

const log = (...a) => console.log("[derisk]", ...a);

(async () => {
  const browser = await launch();
  try {
    const { page, client, authenticatorId } = await newSession(browser, log);
    page.on("console", (m) => { if (m.type() === "error") log("console.error:", m.text()); });
    const passkeys = async () => (await client.send("WebAuthn.getCredentials", { authenticatorId })).credentials.length;

    log("== STAGING ==", STAGING);
    await gotoAndAuth(page, STAGING, { create: true });
    const onStaging = await shareKey(page);
    log("share key:", onStaging, "passkeys on the authenticator:", await passkeys());

    log("== PROD ==", PROD);
    await gotoAndAuth(page, PROD, { create: false });
    const onProd = await shareKey(page);
    log("share key:", onProd, "passkeys on the authenticator:", await passkeys());

    const same = onStaging === onProd;
    console.log("DERISK_IDENTITY: " + (same ? "PASS (one passkey = same identity on both sites)" : "FAIL"));
    process.exitCode = same ? 0 : 1;
  } catch (e) {
    console.error("HARNESS_ERROR:", (e && e.stack) || e);
    process.exitCode = 2;
  } finally {
    await browser.close();
  }
})();
