// Only in the copy of FileKey 1.13 at v113.filekey.app: the line at the top, which leads to the current FileKey, and the contacts
// that somebody saved at filekey.app. The page loads this before it draws anything, so a line that was closed doesn't show up for
// a moment, and nobody sees the way that the contacts take.
{
  const KEY = "filekey-older-closed";
  const close = () => document.documentElement.classList.add("older_closed");
  try { if (localStorage.getItem(KEY)) close(); } catch {}

  addEventListener("DOMContentLoaded", () => {
    document.querySelector("#older_close").addEventListener("click", () => {
      close();
      try { localStorage.setItem(KEY, "1"); } catch {} // some browsers keep nothing: then it's back the next time
    });

    // If somebody's "send me a file" link (/web/#to=...) opened this page, that part of the address goes along.
    const current = document.querySelector("#older a");
    const address = current.href;
    const follow = () => { current.href = address + (new URLSearchParams(location.hash.slice(1)).has("to") ? location.hash : ""); };
    follow();
    addEventListener("hashchange", follow);
  });
}

// A browser shows contacts saved at filekey.app to that address only. So somebody's first visit here goes to filekey.app/web/v113/
// and comes straight back with them behind the #, still encrypted with their passkey. Once is enough: since 1.14, nobody can save
// more of them there. The other half is reference/web/v113.js on main.
try {
  const KEY = "filekey-older-contacts"; // while they're on their way, a number that nobody else knows. After that, "here"
  const asked = localStorage.getItem(KEY);
  if (location.hash.startsWith("#contacts=")) {
    const [number, ...lists] = location.hash.slice("#contacts=".length).split(";");
    history.replaceState(null, "", location.pathname);
    // Without the number, it's a link from somebody else, who could have put anything into it.
    if (number.length === 36 && number === asked) {
      for (const list of lists) {
        const [, passkey, file] = list.match(/^([0-9a-f]{32})=([A-Za-z0-9+/]+=*)$/) ?? [];
        // Whoever has saved contacts here already keeps those.
        if (passkey && !localStorage.getItem("filekey.contacts." + passkey)) localStorage.setItem("filekey.contacts." + passkey, file);
      }
      localStorage.setItem(KEY, "here");
    }
  } else if (!asked && !location.hash && navigator.onLine && !document.prerendering
    && !navigator.standalone && !matchMedia("(display-mode: standalone)").matches) { // an installed copy would show filekey.app in a window of its own
    const number = crypto.randomUUID();
    localStorage.setItem(KEY, number); // first, so that it's never tried twice
    document.documentElement.classList.add("older_away");
    setTimeout(() => document.documentElement.classList.remove("older_away"), 3000); // still here? Then without them
    location.replace("https://filekey.app/web/v113/#" + number);
  }
} catch {} // a browser that keeps nothing has no contacts either
