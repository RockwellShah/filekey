// Only in the copy of FileKey 1.13 at v113.filekey.app: the line at the top, which leads to the current FileKey, and the contacts
// that somebody saved at filekey.app. The page loads this before it draws anything, so a line that was closed doesn't show up for
// a moment, and nobody sees how the contacts get here.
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

// A browser shows contacts saved at filekey.app to pages of that address only. So the first visit here asks one of those for them,
// /web/v113/, in an invisible frame. They come as a message, still encrypted with the passkey. In Safari such a frame sees an empty
// storage of its own. Then this goes to filekey.app itself and comes straight back, with them behind the # of the address. Once is
// enough: since 1.14, nobody can save more of them there. The other half is reference/web/v113.js on main.
try {
  const SITE = "https://filekey.app";
  const KEY = "filekey-older-contacts"; // "here", or how often this went to filekey.app, and a number that nobody else knows
  const [trips, number] = (localStorage.getItem(KEY) ?? "0").split(" ");

  /** Keeps the lists as they are. Whoever has saved contacts here already keeps those. */
  const take = (lists) => {
    for (const list of lists) {
      const [, passkey, file] = list.match(/^([0-9a-f]{32})=([A-Za-z0-9+/]+=*)$/) ?? [];
      if (passkey && !localStorage.getItem("filekey.contacts." + passkey)) localStorage.setItem("filekey.contacts." + passkey, file);
    }
    localStorage.setItem(KEY, "here"); // last, so that the next visit tries again if a list didn't fit
  };

  if (location.hash.startsWith("#contacts=")) {
    const [back, ...lists] = location.hash.slice("#contacts=".length).split(";");
    history.replaceState(null, "", location.pathname);
    // Without the number, it's a link from somebody else, who could have put anything into it.
    if (back && back === number) take(lists);
  } else if (trips < 3 && !location.hash && navigator.onLine) { // "here" isn't less than 3
    // The page stays hidden until they're here: 1.13 reads them when somebody unlocks, and not again after that.
    const { classList } = document.documentElement;
    const show = () => classList.remove("older_waiting");
    classList.add("older_waiting");

    const loaded = new Promise((done) => addEventListener("DOMContentLoaded", done));
    const frame = document.createElement("iframe");
    frame.hidden = true;
    frame.src = SITE + "/web/v113/";
    new Promise((answer) => {
      addEventListener("message", (event) => { if (event.source === frame.contentWindow && event.origin === SITE) answer(event.data); });
      frame.onload = () => setTimeout(answer, 200); // a page with an error says nothing
      setTimeout(answer, 3000);
      document.documentElement.append(frame);
    }).then(async (got) => {
      frame.remove();
      // An installed copy would open filekey.app in a window of its own. In Safari it also has nothing from there.
      const installed = navigator.standalone || matchMedia("(display-mode: standalone)").matches;
      if (got && !got.seen && !installed) {
        await loaded; // a browser stops building a page that's about to go
        const number = crypto.randomUUID();
        localStorage.setItem(KEY, `${+trips + 1} ${number}`);
        setTimeout(() => { stop(); show(); }, 3000); // still here? Then without them
        return location.replace(`${SITE}/web/v113/#${number}`);
      }
      if (got) take(got.lists);
      show();
    }).catch(show);
  }
} catch {} // a browser that keeps nothing has no contacts either
