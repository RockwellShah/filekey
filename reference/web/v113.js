// How contacts get to v113.filekey.app, the kept FileKey 1.13. They were part of FileKey until then, and whoever saved some on
// filekey.app still has them in their browser. But a browser shows them to this address only, so on somebody's first visit, v113
// comes by /web/v113/, the page with this script, and goes straight back with them.
// They travel behind the # of the address, which browsers don't send to any server. The browser's history keeps the address, but
// the lists in it are what this browser had before: encrypted with the passkey.
// v113 brings a number that nobody else knows, and takes nothing that comes without it: otherwise a link from a stranger could
// put contacts into it. Its half of this is reference/web/older.js on the branch v113. Without this page, first visits there end
// in "Page not found".
(function () {
  "use strict";
  var back = "https://v113.filekey.app/web/";
  var number = window.location.hash.slice(1);
  if (/^[0-9a-f-]{36}$/.test(number)) {
    back += "#contacts=" + number;
    try {
      Object.keys(window.localStorage).forEach(function (key) {
        var passkey = /^filekey\.contacts\.([0-9a-f]{32})$/.exec(key); // each passkey has a list of its own
        if (passkey) back += ";" + passkey[1] + "=" + window.localStorage.getItem(key);
      });
    } catch (e) {} // this browser keeps nothing
  }
  window.location.replace(back);
})();
