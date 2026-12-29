// How contacts get to v113.filekey.app, the kept FileKey 1.13. They were part of FileKey until then, and whoever saved some on
// filekey.app still has them in their browser, encrypted with the passkey. But a browser shows them to pages of this address only.
// So v113 opens /web/v113/, the page with this script, in an invisible frame, and gets the lists as a message.
// Safari gives such a frame an empty storage of its own. Then v113 comes here itself, and this goes straight back with the lists
// behind the # of the address. Browsers don't send that part to any server, but their history keeps it.
// v113 is the only address that gets them, and nobody else can open the page in a frame (_headers and vercel.json). v113's half is
// reference/web/older.js on the branch v113.
(function () {
  "use strict";
  var V113 = "https://v113.filekey.app";
  var lists = null;
  var seen = false; // whether there's anything of FileKey's here at all. Extensions keep things, too
  try {
    var kept = Object.keys(window.localStorage);
    lists = kept.filter(function (key) { return /^filekey\.contacts\.[0-9a-f]{32}$/.test(key); }) // each passkey has a list of its own
      .map(function (key) { return key.slice(-32) + "=" + window.localStorage.getItem(key); });
    seen = kept.some(function (key) { return key.indexOf("filekey") === 0; });
  } catch (e) {} // the browser doesn't let this page read

  if (window.parent !== window) {
    window.parent.postMessage({ seen: seen, lists: lists || [] }, V113);
    return;
  }

  // v113 brings a number that nobody else knows, and takes nothing that comes without it. Otherwise a link from a stranger could
  // put contacts into it. If the lists can't be read, or don't fit into an address (Firefox's end at 1 MB), it gets no number back,
  // so it doesn't take them for done.
  var number = window.location.hash.slice(1), answer = "";
  if (/^[0-9a-f-]{36}$/.test(number)) {
    answer = "#contacts=";
    var all = lists && [number].concat(lists).join(";");
    if (all && all.length < 1e6) answer += all;
  }
  window.location.replace(V113 + "/web/" + answer);
})();
