// Pure colour and file operations shared by the playground and its Node tests.
export const groups = {
  surface: ["bg", "panel", "elevated", "border", "border_focus", "focus_gold", "accent_bg", "selection_dim"],
  text: ["text", "text_bright", "muted", "accent", "green", "yellow", "red", "orange"],
  syntax: ["syn_header", "syn_string", "syn_number", "syn_literal", "syn_comment", "syn_keyword"]
};

export function readTheme(json, themes) {
  const data = JSON.parse(json);
  if (!data || typeof data !== "object" || Array.isArray(data)) throw new Error("Expected a theme object");
  const { base = "goridark", ...changes } = data;
  if (typeof base !== "string" || !Object.hasOwn(themes, base)) throw new Error("base");
  for (const [field, value] of Object.entries(changes)) {
    if (!Object.hasOwn(themes[base], field) || typeof value !== "string" || !/^#?[\da-f]{6}$/i.test(value)) {
      throw new Error(field);
    }
    changes[field] = "#" + value.slice(-6).toLowerCase();
  }
  return { base, colors: { ...themes[base], ...changes } };
}

export function writeTheme({ base, colors }, themes) {
  const data = { base };
  for (const field of Object.keys(themes[base])) {
    if (colors[field] !== themes[base][field]) data[field] = colors[field];
  }
  return data;
}

function linear(byte) {
  const v = byte / 255;
  return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4;
}

// Preview contrast and colour generation both start with 8-bit sRGB.
const intensity = Float64Array.from({ length: 256 }, (_, byte) => linear(byte));

function luminance(hex) {
  const rgb = parseInt(hex.slice(1), 16);
  return 0.2126 * intensity[rgb >> 16] + 0.7152 * intensity[(rgb >> 8) & 255] + 0.0722 * intensity[rgb & 255];
}

const darkThreshold = 0.179;
export const isDark = bg => luminance(bg) < darkThreshold;

function contrast(x, y) {
  return Math.max(x, y) / Math.min(x, y);
}

// Keep these floors in sync with spec/tui/theme_spec.cr.
const limits = { muted: 3.5, syn_comment: 3.5, focus_gold: 4, accent_bg: 1.3 };
const checks = [...groups.text, ...groups.syntax, "focus_gold", "accent_bg"]
  .map(key => [key, "bg", limits[key] ?? 4.5]);
// The preview also draws text on panels, headers and selection bands.
// A legible canvas can still hide the selected row entirely.
const surfaces = {
  panel: ["text", "muted", "accent", "green", "orange", "focus_gold"],
  elevated: ["text_bright", "muted"],
  accent_bg: ["text_bright", "green", "muted", "accent"],
  selection_dim: ["text_bright", "green", "muted"]
};
for (const [surface, fields] of Object.entries(surfaces)) {
  for (const key of fields) checks.push([key, surface, key === "text_bright" ? 4.5 : 3]);
}

// Each paint call needs the same set of backgrounds across generations.
const constraints = new Map();
for (const [key, back, min] of checks) {
  if (!constraints.has(key)) constraints.set(key, { surfaces: [] });
  const rule = constraints.get(key);
  if (back === "bg") rule.canvasMin = min;
  else rule.surfaces.push([back, min]);
}

export function warnings(colors) {
  const messages = [];
  const values = Object.create(null);
  for (const [key, background, min] of checks) {
    const ink = values[key] ??= luminance(colors[key]) + 0.05;
    const paper = values[background] ??= luminance(colors[background]) + 0.05;
    const ratio = contrast(ink, paper);
    if (ratio >= min) continue;
    // Rounding up could display an apparent contradiction like 4.50 < 4.5.
    const shown = (Math.floor(ratio * 100) / 100).toFixed(2);
    messages.push(key + " / " + background + "  " + shown + " < " + min);
  }
  return messages;
}

// OKLCH to sRGB, using the CSS Color 4 OKLab matrices. Clamp after converting
// to linear RGB so the editor, terminal and exported hex share the same gamut.
function hueVector(hue) {
  const angle = hue * Math.PI / 180;
  return [Math.cos(angle), Math.sin(angle)];
}

function channel(v) {
  const s = v <= 0.0031308 ? 12.92 * v : 1.055 * v ** (1 / 2.4) - 0.055;
  return Math.round(255 * Math.max(0, Math.min(1, s))).toString(16).padStart(2, "0");
}

function hex(l, c, [cos, sin]) {
  // At the limits, only neutral black and white are in gamut. Fade
  // chroma toward both ends so mid-tone locked backgrounds stay legible.
  c = Math.min(c, l, 1 - l);
  const a = c * cos, b = c * sin;
  const x = (l + 0.3963377774 * a + 0.2158037573 * b) ** 3;
  const y = (l - 0.1055613458 * a - 0.0638541728 * b) ** 3;
  const z = (l - 0.0894841775 * a - 1.2914855480 * b) ** 3;
  return "#" + channel(4.0767416621 * x - 3.3077115913 * y + 0.2309699292 * z)
    + channel(-1.2684380046 * x + 2.6097574011 * y - 0.3413193965 * z)
    + channel(-0.0041960863 * x - 0.7034186147 * y + 1.7076147010 * z);
}

export function generate(dark, locked, random = Math.random) {
  const hue = random() * 360;
  const accent = hue + 60 + random() * 240;
  const tint = 0.01 + random() * 0.031;
  const primary = hueVector(hue);
  const bg = locked.bg ?? hex(dark ? 0.14 + random() * 0.11 : 0.94 + random() * 0.05, tint, primary);
  const canvas = luminance(bg);
  dark = canvas < darkThreshold;
  const colors = { bg };
  const direction = dark ? 1 : -1;

  // Adjust lightness only. Locks win over contrast correction, including
  // conflicting user colours, which the editor reports separately.
  function paint(key, lightness, chroma, angle = hue) {
    if (locked[key]) {
      colors[key] = locked[key];
      return;
    }
    const vector = angle === hue ? primary : hueVector(angle);
    const rule = constraints.get(key);
    // Light surfaces need less separation from white than dark ones need
    // from black. Keep chromatic text away from black to preserve its hue.
    const start = dark ? lightness : 1.2 - lightness;
    if (!rule) {
      colors[key] = hex(start, chroma, vector);
      return;
    }
    const { canvasMin } = rule;
    const onSurface = rule.surfaces.map(([back, min]) => [luminance(colors[back]) + 0.05, min]);
    // A locked band may be lighter than the canvas or vice versa. Search
    // both ways from the intended shade. If no shade works on every surface,
    // keep the canvas readable and get as close as possible to the weakest
    // remaining contrast target. The editor still reports any shortfall.
    let best = 0;
    for (let i = 0; i <= 100; i++) {
      for (const sign of i ? [direction, -direction] : [direction]) {
        const l = start + sign * i / 100;
        if (l <= -0.01 || l >= 1.01) continue;
        const candidate = hex(Math.max(0, Math.min(1, l)), chroma, vector);
        const ink = luminance(candidate) + 0.05;
        if (canvasMin && contrast(ink, canvas + 0.05) < canvasMin) continue;
        let score = 1;
        for (const [back, min] of onSurface) {
          score = Math.min(score, contrast(ink, back) / min);
        }
        if (score > best) {
          colors[key] = candidate;
          best = score;
        }
        if (score === 1) return;
      }
    }
  }

  paint("panel", 0.27, tint);
  paint("elevated", 0.31, tint);
  paint("border", 0.37, tint);
  paint("border_focus", 0.50, tint * 1.5);
  paint("selection_dim", 0.29, tint * 1.5);
  paint("accent_bg", 0.34, tint * 1.6, accent);
  paint("focus_gold", 0.80, 0.14, accent);
  paint("accent", 0.85, 0.12, accent);
  paint("text", 0.85, 0.018);
  paint("text_bright", 0.96, 0.009);
  paint("muted", 0.61, 0.025);
  paint("syn_comment", 0.62, 0.045);
  for (const [key, angle] of Object.entries({ green: 150, yellow: 94, red: 25, orange: 58 })) {
    paint(key, 0.74, 0.155, angle + random() * 10 - 5);
  }
  ["syn_header", "syn_string", "syn_number", "syn_literal", "syn_keyword"].forEach((key, i) => {
    paint(key, 0.76 + random() * 0.07, 0.11, accent + i * 72);
  });
  return colors;
}
