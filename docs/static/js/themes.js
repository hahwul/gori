import { generate, groups, isDark, readTheme, warnings, writeTheme } from "./palette.js";

const byId = id => document.getElementById(id);
const notice = byId("notice");
let timeout;

function notify(key, persistent = false) {
  clearTimeout(timeout);
  notice.textContent = notice.dataset[key];
  notice.hidden = false;
  if (!persistent) timeout = setTimeout(() => { notice.hidden = true; }, 3500);
}

function paletteVars(element, colors, previous) {
  for (const [key, value] of Object.entries(colors)) {
    if (previous?.[key] === value) continue;
    element.style.setProperty("--t-" + key, value);
    if (previous) previous[key] = value;
  }
}

function switcher(selector, action) {
  const buttons = document.querySelectorAll(selector);
  for (const button of buttons) {
    button.onclick = () => {
      for (const b of buttons) b.setAttribute("aria-pressed", b === button);
      action(button.dataset);
    };
  }
}

async function copy(text, message) {
  try {
    await navigator.clipboard.writeText(text);
    notify(message);
  } catch {
    window.prompt(notice.dataset.manual, text);
  }
}

function codePoints(text) {
  // Each valid surrogate pair occupies one sample cell.
  if (!/[\uD800-\uDBFF]/.test(text)) return text.length;
  let count = 0;
  for (const point of text) count++;
  return count;
}

// Draw only the current terminal size. Colour edits reuse the frame via CSS
// variables, including when two roles started with identical RGB values.
function terminalPreview({ screens, styles, name }) {
  const terminal = byId("terminal");
  const body = terminal.querySelector(".terminal-body");
  const applied = {};
  let screen, base, custom;
  let pane = "history";

  function draw() {
    if (!screen) return;
    const frame = document.createElement("div");
    frame.id = pane;
    for (const runs of screen.panes[pane]) {
      const line = document.createElement("div");
      line.className = "terminal-line";
      let spare = 0;
      for (const [id, text] of runs) {
        const [fg, bg, bold] = styles[id];
        const span = document.createElement("span");
        span.style.color = "var(--t-" + fg + ")";
        if (bg !== "bg") span.style.backgroundColor = "var(--t-" + bg + ")";
        if (bold) span.style.fontWeight = "bold";
        if (text === "false" && runs.some(([, token]) => token === '"custom"')) {
          span.id = "custom";
          span.textContent = String(custom);
        } else {
          span.textContent = text.replace(name, base);
        }
        // Give any spare cells to the next run so punctuation stays
        // attached to a shorter value without shifting the pane border.
        const saved = text.length - span.textContent.length;
        span.style.width = (codePoints(text) - saved + spare) + "ch";
        spare = saved;
        line.append(span);
      }
      frame.append(line);
    }
    body.style.setProperty("--cols", screen.cols);
    body.replaceChildren(frame);
  }

  switcher("#terminal button", data => { pane = data.pane; draw(); });
  new ResizeObserver(([entry]) => {
    const next = screens.find(s => s.cols * 6 <= entry.contentRect.width) ?? screens.at(-1);
    if (screen === next) return;
    screen = next;
    draw();
  }).observe(terminal);

  return (theme, edited) => {
    // Theme.ink_on uses Rec. 601 luma for the focused pane label.
    if (theme.colors.focus_gold !== applied.focus_gold) {
      const rgb = parseInt(theme.colors.focus_gold.slice(1), 16);
      const light = .299 * (rgb >> 16) + .587 * ((rgb >> 8) & 255) + .114 * (rgb & 255) > .6 * 255;
      terminal.style.setProperty("--t-focus_ink", light ? "#111111" : "#fafafa");
    }
    paletteVars(terminal, theme.colors, applied);
    if (base === theme.base && custom === edited) return;
    byId("sample-base").textContent = theme.base + (edited ? " *" : "");
    // Only the pane showing the custom flag has new text on a first edit.
    const redraw = base !== theme.base || body.querySelector("#custom") !== null;
    base = theme.base;
    custom = edited;
    if (redraw) draw();
  };
}

function playground(themes) {
  let updateTerminal;
  let theme;
  let group = "surface";
  const locks = new Set();
  const base = byId("base");
  const mode = byId("mode");
  const fields = byId("fields");
  const cards = new Map();
  let selectedCard;
  const languages = document.querySelectorAll(".lang-switch a");
  const hexError = byId("hex-error");
  const serialize = () => writeTheme(theme, themes);

  // A shared link describes only the palette. Language links also carry
  // the local controls so switching languages does not discard an edit.
  function themeParams(data = serialize()) {
    return new URLSearchParams({ theme: JSON.stringify(data) });
  }

  function syncLanguages(data) {
    const params = themeParams(data);
    if (locks.size) params.set("locks", [...locks].join(","));
    params.set("mode", mode.value);
    const hash = params.toString();
    for (const link of languages) link.hash = hash;
  }

  const details = byId("contrast");
  const summary = details.querySelector("summary");
  const warningsList = details.querySelector("ul");
  let previousWarnings;

  function showWarnings(messages) {
    if (messages.length === previousWarnings?.length &&
        messages.every((message, i) => message === previousWarnings[i])) return;
    previousWarnings = messages;
    byId("contrast-ok").hidden = messages.length > 0;
    details.hidden = messages.length === 0;
    summary.textContent = "⚠ " + summary.dataset.warn + " (" + messages.length + ")";
    warningsList.replaceChildren(...messages.map(message => {
      const item = document.createElement("li");
      item.textContent = message;
      return item;
    }));
    if (!messages.length) details.open = false;
  }

  function preview(fromLink = false) {
    const data = serialize();
    const custom = Object.keys(data).length > 1;
    updateTerminal?.(theme, custom);
    showWarnings(warnings(theme.colors));
    if (mode.disabled) mode.value = isDark(theme.colors.bg) ? "dark" : "light";
    syncLanguages(data);
    if (!fromLink && location.hash.startsWith("#theme=")) {
      history.replaceState(null, "", location.pathname + location.search);
    }
  }

  function renderFields() {
    hexError.hidden = true;
    const rows = document.createDocumentFragment();
    for (const key of groups[group]) {
      const row = document.createElement("div");
      row.className = "pg-field";
      const picker = document.createElement("input");
      picker.type = "color";
      picker.id = "color-" + key;
      const label = document.createElement("label");
      label.htmlFor = picker.id;
      label.textContent = key;
      const value = document.createElement("input");
      value.type = "text";
      value.setAttribute("aria-label", key + " hex");
      value.spellcheck = false;
      // A maxlength silently turns a pasted #rrggbbaa into a valid but
      // different #rrggbb before the input handler can validate it.
      value.setAttribute("aria-describedby", "hex-error");
      value.pattern = "#?[0-9a-fA-F]{6}";
      value.required = true;
      picker.value = value.value = theme.colors[key];
      picker.oninput = () => {
        theme.colors[key] = value.value = picker.value;
        preview();
      };
      value.oninput = () => {
        hexError.hidden = value.validity.valid;
        if (!value.validity.valid) return;
        theme.colors[key] = picker.value = "#" + value.value.slice(-6).toLowerCase();
        preview();
      };
      value.onblur = () => {
        value.value = theme.colors[key];
        hexError.hidden = true;
      };
      const lock = document.createElement("button");
      lock.title = fields.dataset.lock;
      lock.setAttribute("aria-label", lock.title + " · " + key);
      lock.setAttribute("aria-pressed", locks.has(key));
      lock.innerHTML = '<svg viewBox="0 0 24 24" aria-hidden="true"><rect x="5" y="10" width="14" height="11" rx="2"/><path d="M8 10V7a4 4 0 0 1 8 0v3"/></svg>';
      lock.onclick = () => {
        if (!locks.delete(key)) locks.add(key);
        lock.setAttribute("aria-pressed", locks.has(key));
        mode.disabled = locks.has("bg");
        if (mode.disabled) mode.value = isDark(theme.colors.bg) ? "dark" : "light";
        syncLanguages();
      };
      row.append(picker, label, value, lock);
      rows.append(row);
    }
    fields.replaceChildren(rows);
  }

  function select(next, params = null) {
    theme = next;
    locks.clear();
    for (const key of params?.get("locks")?.split(",") ?? []) {
      if (Object.hasOwn(theme.colors, key)) locks.add(key);
    }
    mode.disabled = locks.has("bg");
    const requested = params?.get("mode");
    mode.value = ["dark", "light"].includes(requested) ? requested : (isDark(theme.colors.bg) ? "dark" : "light");
    base.value = theme.base;
    const nextCard = cards.get(theme.base);
    if (selectedCard !== nextCard) {
      selectedCard?.setAttribute("aria-pressed", "false");
      nextCard.setAttribute("aria-pressed", "true");
      selectedCard = nextCard;
    }
    renderFields();
    preview(params !== null);
  }

  function builtIn(name) {
    select({ base: name, colors: { ...themes[name] } });
  }

  const sample = document.createElement("span");
  sample.className = "pg-sample";
  sample.setAttribute("aria-hidden", "true");
  sample.innerHTML = '<b>GET</b> /themes <i>200</i><br><span class="key">"name"</span>: <span class="string">"gori"</span>';
  const gallery = document.createDocumentFragment();
  for (const [name, colors] of Object.entries(themes)) {
    base.add(new Option(name, name));
    const card = document.createElement("button");
    card.className = "pg-card";
    card.setAttribute("aria-pressed", "false");
    card.dataset.mode = isDark(colors.bg) ? "dark" : "light";
    paletteVars(card, colors);
    const swatches = document.createElement("span");
    swatches.className = "pg-swatches";
    for (const key of ["focus_gold", "green", "syn_header", "syn_literal", "red"]) {
      const swatch = document.createElement("span");
      swatch.style.background = colors[key];
      swatches.append(swatch);
    }
    card.append(sample.cloneNode(true), name, swatches);
    card.onclick = () => {
      builtIn(name);
      base.focus({ preventScroll: true });
      byId("main").scrollIntoView();
    };
    cards.set(name, card);
    gallery.append(card);
  }
  byId("gallery").append(gallery);
  byId("count").textContent = cards.size;
  switcher("#filters button", ({ filter }) => {
    let count = 0;
    for (const card of cards.values()) {
      card.hidden = filter !== "all" && filter !== card.dataset.mode;
      if (!card.hidden) count++;
    }
    byId("count").textContent = count;
  });
  switcher("#groups button", data => { group = data.group; renderFields(); });
  base.onchange = () => builtIn(base.value);
  mode.onchange = () => syncLanguages();
  byId("reset").onclick = () => builtIn(theme.base);
  byId("random").onclick = () => {
    const locked = Object.fromEntries([...locks].map(key => [key, theme.colors[key]]));
    theme.colors = generate(mode.value === "dark", locked);
    renderFields();
    preview();
  };

  const file = byId("file");
  byId("import").onclick = () => file.click();
  file.onchange = async () => {
    const input = file.files[0];
    if (!input) return;
    file.value = "";
    try {
      if (input.size > 65536) throw new Error("File too large");
      select(readTheme(await input.text(), themes));
    } catch {
      notify("invalid");
    }
  };
  const json = () => JSON.stringify(serialize(), null, 2) + "\n";
  byId("copy").onclick = () => copy(json(), "copied");
  byId("download").onclick = () => {
    const link = document.createElement("a");
    link.href = URL.createObjectURL(new Blob([json()], { type: "application/json" }));
    link.download = theme.base + "-custom.json";
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 1000);
  };
  byId("share").onclick = () => {
    const url = new URL(location.pathname, location.origin);
    url.hash = themeParams().toString();
    copy(url.href, "shared");
  };

  function loadLink() {
    if (!location.hash.startsWith("#theme=")) return;
    try {
      const params = new URLSearchParams(location.hash.slice(1));
      select(readTheme(params.get("theme"), themes), params);
    } catch {
      notify("invalid");
    }
  }
  window.addEventListener("hashchange", loadLink);
  if (location.hash.startsWith("#theme=")) loadLink();
  if (!theme) builtIn("goridark");
  byId("workspace").hidden = byId("actions").hidden = false;

  // The editor and downloads must still work if a preview is slow or missing.
  loadData("terminal").then(samples => {
    updateTerminal = terminalPreview(samples);
    updateTerminal(theme, Object.keys(serialize()).length > 1);
    byId("terminal").hidden = false;
  }).catch(() => {
    byId("preview-error").hidden = false;
  });
}

async function loadData(id) {
  const response = await fetch(byId(id).dataset.src);
  if (!response.ok) throw new Error(response.status);
  return response.json();
}

notify("loading", true);
try {
  const themes = await loadData("main");
  notice.hidden = true;
  playground(themes);
} catch (error) {
  console.error(error);
  notify("failed", true);
}
