// FileKey homepage (filekey.app/). Loaded in the page's head, so its first part runs before anything is drawn:
// - A launch from a home screen or an installed app window goes straight to the app at /web/. Copies installed
//   before the app moved there still start at /, and iPhones never update that; on an iPhone any site can be
//   added to the home screen as a web app, so this also covers a copy added from the homepage.
// - An old "send me a file" link (filekey.app/#to=...) goes to the app too, keeping the # part.
// - Ordinary visits stay on the homepage, which offers Windows and Linux visitors the app for their system.
// The rest runs the download menu (a native details element, so it works without this script; this only
// closes it on an outside click or Escape). No network, no storage.
(function () {
  "use strict";
  var installed = window.navigator.standalone === true ||
    (window.matchMedia && window.matchMedia("(display-mode: standalone)").matches);
  if (installed || /^#to=/.test(window.location.hash)) {
    window.location.replace("/web/" + window.location.search + window.location.hash);
    return;
  }

  // The visitor's system, for the page's styles: they show the Mac's download unless this says Windows or Linux.
  // Android calls itself Linux too, but phones and tablets get the Mac's. A big Android tablet asks for desktop
  // sites and then leaves "Android" out, so there it's the touch screen that tells it from a Linux computer.
  var ua = window.navigator.userAgent;
  var touch = window.matchMedia && window.matchMedia("(pointer: coarse)").matches;
  var os = /Windows NT/.test(ua) ? "windows" : /Linux/.test(ua) && !/Android/.test(ua) && !touch ? "linux" : null;
  if (os) document.documentElement.setAttribute("data-os", os);

  function closeMenus(keep) {
    Array.prototype.forEach.call(document.querySelectorAll(".dl-pick[open]"), function (d) {
      if (d !== keep) d.open = false;
    });
  }
  document.addEventListener("click", function (e) {
    var t = e.target;
    if (!t.closest) return;
    // A click anywhere else closes an open download menu; picking a download from it closes it too.
    closeMenus(t.closest(".dl-opt[href]") ? null : t.closest(".dl-pick"));
  });
  document.addEventListener("keydown", function (e) {
    if (e.key !== "Escape") return;
    var open = document.querySelector(".dl-pick[open]");
    if (open) { open.open = false; open.querySelector("summary").focus(); }
  });
})();
