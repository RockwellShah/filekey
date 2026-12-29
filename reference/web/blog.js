// FileKey site theme switch: the one script on the static pages (home, legal, product pages).
// Loaded synchronously in <head> so a saved choice applies before first paint (no flash).
// No tracking, no network, no cookies. The preference lives in localStorage under the SAME key the
// app uses ("filekey-theme": "light" | "dark" | "auto"), so a choice made in the app or on any page
// carries across the whole site. With no saved choice (or "auto") the page follows the OS through its
// CSS prefers-color-scheme rules, and switches live if the OS does.
// The button is a two-way toggle: it always flips to the opposite of what is on screen, so every tap
// makes a visible change. (The earlier auto -> light -> dark cycle had two states that looked the
// same on most machines, which read as a broken switch.)
// It also wires the Mac page's video (.film-box) and the Windows page's download menu (.dl-pick): see wireFilm
// and wireMenus below.
(function () {
  var el = document.documentElement;
  var KEY = "filekey-theme", LEGACY = "fk-theme"; // LEGACY: the blog's old key, read once as a fallback
  var mem = null; // in-memory choice, so the switch still works when storage is blocked (private mode)
  function saved() {
    if (mem) return mem;
    try {
      var v = localStorage.getItem(KEY) || localStorage.getItem(LEGACY);
      return v === "light" || v === "dark" ? v : null;
    } catch (e) { return null; }
  }
  function osDark() { return matchMedia("(prefers-color-scheme: dark)").matches; }
  function current() { return saved() || (osDark() ? "dark" : "light"); }
  function apply(t) {
    if (t) el.setAttribute("data-theme", t); else el.removeAttribute("data-theme");
    // The pages carry a light + a dark theme-color meta, each on a media query. An explicit choice
    // pins both to that theme so the mobile chrome matches the page, not the OS.
    var metas = document.querySelectorAll('meta[name="theme-color"]');
    for (var i = 0; i < metas.length; i++) {
      if (t) { metas[i].removeAttribute("media"); metas[i].content = t === "dark" ? "#0c0c0e" : "#ffffff"; }
      else if (!metas[i].hasAttribute("media")) metas[i].content = osDark() ? "#0c0c0e" : "#ffffff";
    }
  }
  apply(saved()); // before paint

  // The icon shows the theme that is on; the label says what a tap does.
  var ICON = {
    light: '<svg viewBox="0 0 24 24" width="16" height="16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M4.93 19.07l1.41-1.41M17.66 6.34l1.41-1.41"/></svg>',
    dark: '<svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/></svg>'
  };

  function wire() {
    var btn = document.getElementById("themeBtn");
    if (!btn) return;
    function render() {
      var t = current();
      btn.innerHTML = ICON[t];
      btn.setAttribute("aria-label", t === "dark" ? "Switch to light theme" : "Switch to dark theme");
    }
    render();
    btn.addEventListener("click", function () {
      var next = current() === "dark" ? "light" : "dark";
      mem = next;
      try { localStorage.setItem(KEY, next); localStorage.removeItem(LEGACY); } catch (e) {}
      apply(next); render();
    });
    // Following the OS: keep the icon in step if the OS theme flips while the page is open.
    var mql = matchMedia("(prefers-color-scheme: dark)");
    var onOs = function () { if (!saved()) { apply(null); render(); } };
    if (mql.addEventListener) mql.addEventListener("change", onOs); else if (mql.addListener) mql.addListener(onOs);
    // A choice made in another tab (the app's Light / Dark / Auto menu, or another page) applies here too.
    addEventListener("storage", function (e) { if (e.key === KEY || e.key === LEGACY) { mem = null; apply(saved()); render(); } });
  }

  // The film on the homepage and the Mac page. The markup gives it native controls and a hidden Watch button, so with
  // no script it still plays. Here the Watch button stands in for the controls (nothing downloads before it's pressed:
  // preload="none"), and the film starts without them: an iPhone shades the whole picture for as long as they show.
  // A tap on the film brings them, and so does a mouse that moves over it, a key, or a stop halfway. From then on the
  // browser shows and hides them by itself. At the end it goes back to the poster.
  function wireFilm() {
    var boxes = document.querySelectorAll(".film-box");
    for (var i = 0; i < boxes.length; i++) (function (box) {
      var v = box.querySelector("video"), b = box.querySelector(".film-play");
      if (!v || !b) return;
      var start = null; // the click that started the film, while it's on
      function bare() { return start && !v.controls; }
      function show() { box.classList.add("playing"); v.controls = true; }
      v.controls = false;
      b.hidden = false;
      b.addEventListener("click", function (e) {
        start = e;
        box.classList.add("starting"); // the button stays until the film has loaded
        v.tabIndex = 0; // so that it takes keys without its controls, too
        if (!e.detail) show(); // pressed with the keyboard or a screen reader, which only reach controls that are there
        var p = v.play();
        if (p && p.catch) p.catch(show); // a failed start leaves the native controls to retry with
        try { v.focus({ preventScroll: true }); } catch (e) {} // keyboard users land on the playing video
      });
      v.addEventListener("playing", function () { if (start) box.classList.add("playing"); });
      var finger = false; // an iPhone calls the click of a finger a mouse's (WebKit bug 282988), but not what comes before it
      v.addEventListener("pointerdown", function (e) { finger = e.pointerType !== "mouse"; });
      v.addEventListener("click", function (e) {
        if (!bare()) return;
        if (e.pointerType === "mouse" && !finger) v.pause(); // as a click does once the controls are there
        else show();
      });
      v.addEventListener("pointermove", function (e) {
        if (!bare() || e.pointerType !== "mouse") return;
        // Not for a twitch of the hand that just clicked Watch.
        if (Math.abs(e.clientX - start.clientX) + Math.abs(e.clientY - start.clientY) > 8) show();
      });
      v.addEventListener("keydown", function (e) {
        if (!bare()) return;
        if (e.key === " ") { e.preventDefault(); v.pause(); } // so does the space bar
        show();
      });
      v.addEventListener("pause", function () { if (bare() && !v.ended) show(); });
      v.addEventListener("ended", function () {
        var had = document.activeElement === v;
        start = null;
        box.classList.remove("starting", "playing");
        v.controls = false;
        v.removeAttribute("tabindex");
        v.load(); // back to the poster
        if (had) try { b.focus({ preventScroll: true }); } catch (e) {}
      });
    })(boxes[i]);
  }

  // The Windows page's download menu. It's a native details element, so with no script it still opens. Here a click
  // anywhere else, a choice from it or Escape closes it, as home.js does for the homepage's. A download starts
  // without leaving the page, so a choice can also open the question that says what comes next (data-then="#its-id").
  function wireMenus() {
    function close(but) {
      var open = document.querySelectorAll(".dl-pick[open]");
      for (var i = 0; i < open.length; i++) if (open[i] !== but) open[i].open = false;
    }
    document.addEventListener("click", function (e) {
      var t = e.target;
      if (!t.closest) return;
      var choice = t.closest(".dl-opt");
      close(choice ? null : t.closest(".dl-pick"));
      var then = choice && choice.getAttribute("data-then");
      var answer = then && document.querySelector(then), question = answer && answer.closest("details");
      if (!question) return;
      question.open = true;
      question.querySelector("summary").focus({ preventScroll: true });
      answer.scrollIntoView();
    });
    document.addEventListener("keydown", function (e) {
      var open = e.key === "Escape" && document.querySelector(".dl-pick[open]");
      if (open) { open.open = false; open.querySelector("summary").focus(); }
    });
  }

  function init() { wire(); wireFilm(); wireMenus(); }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", init);
  else init();
})();
