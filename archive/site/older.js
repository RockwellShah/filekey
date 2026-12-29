// Only in the copy of FileKey 1.13 at v113.filekey.app: the line at the top, which leads to the current FileKey. The page loads
// this before it draws anything, so a line that was closed doesn't show up for a moment.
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
