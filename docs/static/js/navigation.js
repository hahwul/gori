/* Theme toggle: flip data-theme, remember the choice, and swap the TUI
   screenshots to the matching light/dark capture. */
(function () {
  /* Point every TUI screenshot at its light or dark capture. The light set
     lives under images/tui/light/; the theme gallery (theme-*.svg) is left
     alone, and any shot without a light twin falls back to the dark one. */
  var imgs;
  function syncTuiShots() {
    var light = document.documentElement.getAttribute("data-theme") === "light";
    // The article is static. Keep the original nodes when the viewer wraps them.
    imgs ||= document.querySelectorAll('img[src*="/images/tui/"]:not([src*="/images/tui/light/"], [src*="/images/tui/theme-"])');
    for (var i = 0; i < imgs.length; i++) {
      var img = imgs[i];
      if (img.dataset.noLight === "1") continue;
      /* Decide from the ORIGINAL dark src, not the live one (which may already
         be swapped to the light path from a previous toggle). */
      var orig = img.dataset.darkSrc || img.getAttribute("src");
      if (!img.dataset.darkSrc) img.dataset.darkSrc = orig;
      var want = light ? orig.replace("/images/tui/", "/images/tui/light/") : orig;
      if (img.getAttribute("src") === want) continue;
      if (light) {
        img.onerror = function () { this.onerror = null; this.dataset.noLight = "1"; this.setAttribute("src", this.dataset.darkSrc); };
      } else {
        img.onerror = null;
      }
      img.setAttribute("src", want);
    }
  }

  var btn = document.getElementById("themeToggle");
  if (btn) {
    btn.addEventListener("click", function () {
      var next = document.documentElement.getAttribute("data-theme") === "light" ? "dark" : "light";
      document.documentElement.setAttribute("data-theme", next);
      try { localStorage.setItem("gori-theme", next); } catch (e) {}
      syncTuiShots();
    });
  }
  if (document.documentElement.dataset.theme === "light") syncTuiShots();
})();

/* Right-click the top-nav logo mark for brand asset downloads.
   Pattern mirrors herdr.dev: context menu at the cursor with PNG variants
   and a one-click copy of the primary logo URL. */
(function () {
  var menu = document.getElementById("logo-menu");
  var copyButton = document.getElementById("copy-logo-url");
  var logos = document.querySelectorAll(".logo-mark");
  if (!menu || !logos.length) return;

  var copyLabel = copyButton
    ? copyButton.getAttribute("data-label") || copyButton.textContent
    : "";
  var copyCopied = copyButton
    ? copyButton.getAttribute("data-copied") || "Copied"
    : "";
  var copyTimer = null;

  function hideMenu() {
    menu.hidden = true;
  }

  function showMenu(event) {
    event.preventDefault();
    event.stopPropagation();
    menu.hidden = false;
    /* Measure after unhiding so offsetWidth/Height are real. */
    var menuWidth = menu.offsetWidth;
    var menuHeight = menu.offsetHeight;
    var left = Math.min(event.clientX, window.innerWidth - menuWidth - 12);
    var top = Math.min(event.clientY, window.innerHeight - menuHeight - 12);
    menu.style.left = Math.max(12, left) + "px";
    menu.style.top = Math.max(12, top) + "px";
  }

  for (var i = 0; i < logos.length; i++) {
    logos[i].addEventListener("contextmenu", showMenu);
  }

  document.addEventListener("click", function (event) {
    if (!menu.contains(event.target)) hideMenu();
  });
  /* Close after a download or a link choice so the menu does not linger over
     the page — including when the link lands on the page already open. */
  menu.addEventListener("click", function (event) {
    if (event.target.closest("a")) hideMenu();
  });
  document.addEventListener("keydown", function (event) {
    if (event.key === "Escape") hideMenu();
  });
  window.addEventListener("scroll", hideMenu, { passive: true });
  window.addEventListener("resize", hideMenu);

  if (copyButton) {
    copyButton.addEventListener("click", function () {
      var path = copyButton.getAttribute("data-logo-url") || "/images/gori.png";
      var url = new URL(path, window.location.href).href;

      function done() {
        copyButton.textContent = copyCopied;
        if (copyTimer) clearTimeout(copyTimer);
        copyTimer = setTimeout(function () {
          copyButton.textContent = copyLabel;
        }, 1500);
      }

      function copyLegacy() {
        var ta = document.createElement("textarea");
        ta.value = url;
        ta.style.position = "fixed";
        ta.style.opacity = "0";
        document.body.appendChild(ta);
        ta.select();
        try {
          if (document.execCommand("copy")) done();
          else window.prompt(copyLabel, url);
        } catch (e) {
          window.prompt(copyLabel, url);
        }
        document.body.removeChild(ta);
      }

      if (navigator.clipboard && window.isSecureContext) {
        navigator.clipboard.writeText(url).then(done, copyLegacy);
      } else {
        copyLegacy();
      }
    });
  }
})();
