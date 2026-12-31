// The editor keeps drawings local. Only sample IDs from the static menu can
// cause a fetch. A shared drawing is plain text in the URL fragment.
(function () {
  "use strict";
  const root = document.getElementById("wallpaper-editor");
  const el = id => document.getElementById("wp-" + id);
  const sample = el("sample"), size = el("size"), name = el("name"), art = el("art");
  const preview = el("preview"), fit = el("fit"), status = el("status"), link = el("link");
  const share = el("share"), download = el("download");
  const file = el("file");
  // The download table is also the gallery. A new submission needs no JS changes.
  const samples = new Set();
  for (const entry of document.querySelectorAll(".document-body a[download]")) {
    const id = entry.pathname.match(/\/samples\/wallpapers\/([^/]+)\.txt$/)?.[1];
    if (!id || !validName(id) || samples.has(id)) continue;
    samples.add(id);
    sample.add(new Option(id, id), sample.options.length - 1);
  }
  const maxLink = 2048;
  const shareHash = /^#(sample|wallpaper)=/;
  let hasLocalDrawing = false;
  let request = 0;
  let copyRequest = 0;
  let draft = null;
  let displayedSample = "";

  // Match Settings.valid_wallpaper_name? and CustomWallpaper.parse. Test raw
  // limits before trimming edges or removing common indentation.
  function validName(value) {
    return /^[a-z0-9][a-z0-9_-]{0,63}$/.test(value) &&
      !/^(con|prn|aux|nul|com[0-9]|lpt[0-9])$/.test(value);
  }

  function parse(value) {
    // A UTF-16 code unit encodes to at most three bytes. Keep the raw
    // byte limit ahead of BOM removal, newline conversion and validation.
    const limit = 65536;
    if (value.length > limit || (value.length * 3 > limit && /[^\x00-\x7f]/.test(value) &&
        new TextEncoder().encode(value).length > limit)) return { error: "large" };
    const text = value.replace(/^\uFEFF/, "").replace(/\r\n/g, "\n");
    if (/[^\n\x20-\x7e]/.test(text)) return { error: "ascii" };
    const rows = text.replace(/\n$/, "").split("\n", 257);
    if (rows.length > 256) return { error: "large" };
    let first = rows.length, last = -1, indent = Infinity, width = 0;
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].length > 512) return { error: "large" };
      const row = rows[i].trimEnd();
      rows[i] = row;
      if (!row) continue;
      if (last === -1) first = i;
      last = i;
      width = Math.max(width, row.length);
      indent = Math.min(indent, row.search(/[^ ]/));
    }
    if (last === -1) return { error: "empty" };
    const lines = rows.slice(first, last + 1);
    if (indent) for (let i = 0; i < lines.length; i++) lines[i] = lines[i].slice(indent);
    return { lines, width: width - indent, height: lines.length };
  }

  // ProjectPicker.card_metrics for the three example terminals. A cell is
  // twice as tall as it is wide. The default companion occupies the right edge.
  const screens = { 80: [24, 5], 120: [36, 16], 160: [48, 21] };
  function placement({width, height}, w) {
    const [h, top] = screens[w], side = (w - 50) / 2 - 1;
    if (width <= side && height <= h - 3) {
      return { left: Math.floor((side - width) / 2), y: Math.floor((h - 3 - height) / 2), label: "left" };
    }
    const below = top + 16;
    if (width > w || height > h - 3 - below) return null;
    let y = below + Math.floor((h - 3 - below - height) / 2);
    let left = Math.floor((w - width) / 2);
    // Match CustomWallpaper.avoid_companion. Try beside her, then just above.
    const right = w - 12, spriteY = h - 6;
    if (y + height > spriteY && left + width > right) {
      if (width <= right) left = right - width;
      else if (spriteY - height >= below) y = spriteY - height;
      else return null;
    }
    return { left, y, label: "below" };
  }

  let artwork, showingStars = false;
  let renderedSize, currentArt, currentDrawing;
  function render(drawing) {
    const w = Number(size.value), [h, top] = screens[w], x = (w - 50) / 2;
    const resized = renderedSize !== size.value;
    const place = drawing.lines && placement(drawing, w);
    const stars = !!drawing.lines && !place;
    const label = drawing.lines
      ? drawing.width + " × " + drawing.height + " · " + fit.dataset[place?.label || "stars"]
      : "";
    if (fit.textContent !== label) fit.textContent = label;
    if (!resized && stars && showingStars) return;
    showingStars = stars;
    if (resized) {
      preview.setAttribute("viewBox", "0 0 " + w + " " + 2 * h);
      artwork = document.createElementNS(preview.namespaceURI, "g");
      preview.replaceChildren(artwork);
    } else {
      artwork.replaceChildren();
    }
    let layer = artwork;
    function node(tag, attrs) {
      const element = document.createElementNS(preview.namespaceURI, tag);
      for (const key in attrs) element.setAttribute(key, attrs[key]);
      layer.append(element);
      return element;
    }
    function line(text, col, row, color = "muted") {
      if (!text) return;
      node("text", { x: col, y: row * 2 + 1.55, "font-size": 1.65, textLength: text.length,
        lengthAdjust: "spacingAndGlyphs", fill: "var(--" + color + ")" }).textContent = text;
    }

    if (place) drawing.lines.forEach((text, i) => line(text, place.left, place.y + i, "accent"));
    else if (stars) {
      for (let i = 0; i < w; i++) line(i % 6 ? "." : "*", i * 29 % w, i * 11 % (h - 3));
    }

    if (!resized) return;
    layer = preview;
    if (w > 80) node("image", { href: preview.dataset.mark, x: w / 2 - 10, y: 2 * top - 28, width: 20, height: 20 });
    line("gori", w / 2 - 2, top - 3, "heading");
    line("Hack from the terminal.", w / 2 - 11, top - 2);
    node("rect", { x, y: 2 * top, width: 50, height: 28, rx: 0.8, fill: "var(--bg-soft)",
      stroke: "var(--line-strong)", "stroke-width": 0.16 });
    node("rect", { x: x + 1, y: 2 * top + 2, width: 48, height: 2, fill: "var(--selection)" });
    line("+ New project", x + 2, top + 1, "accent-strong");
    line("~ Temp project", x + 2, top + 2, "text");
    line("ephemeral · not saved", x + 27, top + 2);
    line("/ Search", x + 2, top + 3);
    line("─ Projects (3) " + "─".repeat(35), x, top + 4);
    ["personal", "sandbox", "demo"].forEach((title, i) => line(title, x + 2, top + 5 + i, "text"));
    line("( o.o )", w - 11, h - 5, "accent");
    line("Enter  Open      Ctrl+,  Settings      Esc  Quit", w / 2 - 24, h - 2);
  }

  let lastMessage;
  function message(key) {
    if (key === lastMessage) return;
    lastMessage = key;
    status.textContent = status.dataset[key];
    status.dataset.error = String(!["privacy", "shared"].includes(key));
  }

  function detachLink() {
    if (shareHash.test(location.hash)) {
      history.replaceState(history.state, "", location.pathname + location.search);
    }
  }

  function update(fromLink = false, drawing) {
    const source = art.value;
    drawing ??= source === currentArt ? currentDrawing : parse(source);
    hasLocalDrawing = !fromLink;
    if (hasLocalDrawing) detachLink();
    ++copyRequest;
    link.hidden = true;
    link.value = "";
    displayedSample = sample.value;
    if (!displayedSample) draft = { name: name.value, art: source, size: size.value };
    const error = drawing.error || (!validName(name.value) && "invalid");
    if (drawing !== currentDrawing || size.value !== renderedSize) {
      render(drawing);
      currentArt = source;
      currentDrawing = drawing;
      renderedSize = size.value;
    }
    if (share.disabled !== Boolean(error)) share.disabled = download.disabled = Boolean(error);
    message(error || "privacy");
  }

  // Validate before assigning to a textarea, which normalises bare CR to LF.
  // A rejected file must leave the current drawing and its filename intact.
  function openDrawing(stem, source, id = "", params = null) {
    const drawing = parse(source);
    if (drawing.error) return message(params && !id ? "link" : drawing.error);
    sample.value = id;
    name.value = stem;
    art.value = source;
    const preferredSize = params?.get("size");
    size.value = Object.hasOwn(screens, preferredSize) ? preferredSize :
      Object.keys(screens).find(w => placement(drawing, Number(w))) || "160";
    update(Boolean(params), drawing);
  }

  el("open").addEventListener("click", () => file.click());
  file.addEventListener("change", async () => {
    const selected = file.files[0];
    file.value = "";
    if (!selected) return;
    const token = ++request;
    if (!selected.name.endsWith(".txt")) return message("file");
    const stem = selected.name.slice(0, -4);
    if (!validName(stem)) return message("invalid");
    if (selected.size > 65536) return message("large");
    try {
      const bytes = await selected.arrayBuffer();
      if (token !== request) return;
      // Preserve the BOM for parse() to count and strip exactly once.
      const decoder = new TextDecoder("utf-8", {fatal: true, ignoreBOM: true});
      openDrawing(stem, decoder.decode(bytes));
    } catch {
      if (token === request) message("file");
    }
  });

  async function loadSample(id, params = null) {
    const token = ++request;
    if (!samples.has(id)) return message("link");
    // Keep any previous drawing tied to its own name until the fetch wins.
    sample.value = displayedSample;
    link.hidden = true;
    try {
      const response = await fetch(root.dataset.samples + id + ".txt");
      if (!response.ok) throw new Error();
      const source = await response.text();
      if (token !== request) return;
      openDrawing(id, source, id, params);
    } catch {
      if (token !== request) return;
      message("failed");
    }
  }

  function loadLink() {
    const hash = location.hash;
    ++request;
    if (hash.length > maxLink) return message("link");
    // Mark the entry before a sample fetch or a visit to a section heading.
    // Only the flag goes in history.state. The draft stays in memory.
    history.replaceState({...history.state, wallpaperOpened: true}, "");
    const params = new URLSearchParams(hash.slice(1));
    if (params.has("sample")) return loadSample(params.get("sample"), params);
    const stem = params.get("wallpaper"), source = params.get("art");
    if (!stem || !validName(stem) || !source) return message("link");
    openDrawing(stem, source, "", params);
  }

  sample.addEventListener("change", () => {
    if (sample.value) return loadSample(sample.value);
    ++request;
    name.value = draft.name;
    art.value = draft.art;
    size.value = draft.size;
    update();
    art.focus();
  });
  for (const input of [art, name]) input.addEventListener("input", () => {
    ++request;
    sample.value = "";
    update();
  });
  size.addEventListener("change", () => update());
  download.addEventListener("click", () => {
    const a = document.createElement("a");
    a.download = name.value + ".txt";
    a.href = URL.createObjectURL(new Blob([art.value], {type: "text/plain;charset=utf-8"}));
    a.click();
    setTimeout(() => URL.revokeObjectURL(a.href), 1000);
  });
  share.addEventListener("click", async () => {
    const token = ++copyRequest;
    const params = sample.value ? {sample: sample.value} : {wallpaper: name.value, art: art.value, size: size.value};
    const url = location.origin + location.pathname + "#" + new URLSearchParams(params);
    if (url.length > maxLink) return message("long");
    try {
      await navigator.clipboard.writeText(url);
      if (token === copyRequest) message("shared");
    } catch {
      if (token !== copyRequest) return;
      link.value = url;
      link.hidden = false;
      link.select();
    }
  });

  name.value = "my-art";
  sample.value = "";
  root.hidden = false;
  update(true);
  if (shareHash.test(location.hash)) loadLink();
  else if (samples.size) loadSample(sample.options[0].value);
  window.addEventListener("hashchange", () => {
    if (!shareHash.test(location.hash)) return;
    // Back and Forward can revisit a link after edits made under another hash.
    if (history.state?.wallpaperOpened && hasLocalDrawing) return detachLink();
    loadLink();
  });
})();
