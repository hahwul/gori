/* Theme toggle: flip data-theme, remember the choice, and swap the TUI
   screenshots to the matching light/dark capture. */
(function () {
  /* Point every TUI screenshot at its light or dark capture. The light set
     lives under images/tui/light/; the theme gallery (theme-*.svg) is left
     alone, and any shot without a light twin falls back to the dark one. */
  function restoreDark() {
    this.onerror = null;
    this.dataset.noLight = "1";
    this.setAttribute("src", this.getAttribute("src").replace("/images/tui/light/", "/images/tui/"));
  }

  var imgs;
  function syncTuiShots() {
    var light = document.documentElement.getAttribute("data-theme") === "light";
    // The article is static. Keep the original nodes when the viewer wraps them.
    if (!imgs) {
      var candidates = document.querySelectorAll('img[src*="/images/tui/"]:not([src*="/images/tui/light/"], [src*="/images/tui/theme-"])');
      imgs = Array.from(candidates, function (img) {
        var dark = img.getAttribute("src");
        return { img: img, dark: dark, light: dark.replace("/images/tui/", "/images/tui/light/") };
      });
    }
    for (var shot of imgs) {
      var img = shot.img;
      if (img.dataset.noLight === "1") continue;
      var want = light ? shot.light : shot.dark;
      if (img.getAttribute("src") === want) continue;
      img.onerror = light ? restoreDark : null;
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
    document.removeEventListener("click", closeOutside);
    document.removeEventListener("keydown", closeOnEscape);
    window.removeEventListener("scroll", hideMenu);
    window.removeEventListener("resize", hideMenu);
  }

  function showMenu(event) {
    event.preventDefault();
    event.stopPropagation();
    if (menu.hidden) {
      menu.hidden = false;
      document.addEventListener("click", closeOutside);
      document.addEventListener("keydown", closeOnEscape);
      window.addEventListener("scroll", hideMenu, { passive: true });
      window.addEventListener("resize", hideMenu);
    }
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

  function closeOutside(event) {
    if (!menu.contains(event.target)) hideMenu();
  }
  /* Close after a download or a link choice so the menu does not linger over
     the page — including when the link lands on the page already open. */
  menu.addEventListener("click", function (event) {
    if (event.target.closest("a")) hideMenu();
  });
  function closeOnEscape(event) {
    if (event.key === "Escape") hideMenu();
  }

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
