// Live markdown preview page for `iuiw-markdown-live-preview'.
// Emacs only sends the buffer's raw text over impatient-mode's long poll;
// markdown, highlighting and d2 / mermaid diagrams all render here.

import markdownit from "https://esm.sh/markdown-it@14";
import taskLists from "https://esm.sh/markdown-it-task-lists@2";
import footnote from "https://esm.sh/markdown-it-footnote@4";
import hljs from "https://cdn.jsdelivr.net/npm/@highlightjs/cdn-assets@11/es/highlight.min.js";

const { buffer } = JSON.parse(document.getElementById("config").textContent);
const article = document.querySelector("article");
const banner = document.getElementById("banner");

const md = markdownit({
  html: true,
  linkify: true,
  highlight(code, lang) {
    if (lang && hljs.getLanguage(lang)) {
      try {
        return hljs.highlight(code, { language: lang, ignoreIllegals: true }).value;
      } catch (_) {}
    }
    return "";
  },
})
  .use(taskLists, { label: true })
  .use(footnote);

const fence = md.renderer.rules.fence;
md.renderer.rules.fence = (tokens, idx, options, env, self) => {
  const token = tokens[idx];
  const lang = token.info.trim();
  if (lang in engines) {
    const src = md.utils.escapeHtml(token.content);
    return `<div class="diagram" data-lang="${lang}" data-src="${src}"></div>\n`;
  }
  return fence(tokens, idx, options, env, self);
};

const dark = matchMedia("(prefers-color-scheme: dark)");

// Each engine is several MB, so only documents with that kind of diagram
// load it.
const lazy = (load) => {
  let p;
  return () => (p ??= load());
};
const d2Engine = lazy(() => import("https://esm.sh/@d2lang/d2").then((m) => new m.D2()));
const mermaidEngine = lazy(() =>
  import("https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.esm.min.mjs").then((m) => {
    // Without this mermaid appends its bomb-icon error SVG to <body>.
    m.default.initialize({ startOnLoad: false, suppressErrorRendering: true });
    return m.default;
  }),
);
let mermaidSeq = 0;

// d2 writes prefers-color-scheme into its SVG; mermaid bakes one theme in,
// so its cache key includes the scheme.
const engines = {
  d2: {
    key: (src) => `d2\n${src}`,
    render: async (src) => (await d2Engine()).renderSVG(src, { darkThemeID: 200 }),
  },
  mermaid: {
    key: (src) => `mermaid\n${dark.matches}\n${src}`,
    render: async (src) => {
      const m = await mermaidEngine();
      m.initialize({
        startOnLoad: false,
        suppressErrorRendering: true,
        theme: dark.matches ? "dark" : "default",
      });
      return (await m.render(`mermaid-${++mermaidSeq}`, src)).svg;
    },
  },
};

const keyOf = (el) => engines[el.dataset.lang].key(el.dataset.src);

// Unchanged diagrams never re-render while typing elsewhere.
const svgCache = new Map();
// Last good diagram per position, shown while an edited block is re-rendering
// or does not parse yet, so the page height does not jump.
let lastShown = [];

function fill(el, i) {
  const hit = svgCache.get(keyOf(el));
  if (hit?.svg) lastShown[i] = hit.svg;
  const svg = hit?.svg ?? lastShown[i];
  el.innerHTML = svg ?? "";
  if (hit?.error) {
    const pre = document.createElement("pre");
    pre.className = "diagram-error";
    pre.textContent = hit.error;
    el.append(pre);
  }
}

let diagramTimer;
function renderDiagrams() {
  const blocks = [...article.querySelectorAll(".diagram")];
  blocks.forEach(fill);
  if (blocks.every((el) => svgCache.has(keyOf(el)))) return;
  clearTimeout(diagramTimer);
  diagramTimer = setTimeout(async () => {
    for (const el of article.querySelectorAll(".diagram")) {
      const key = keyOf(el);
      if (svgCache.has(key)) continue;
      try {
        svgCache.set(key, { svg: await engines[el.dataset.lang].render(el.dataset.src) });
      } catch (e) {
        svgCache.set(key, { error: String(e?.message ?? e) });
      }
      // Show each diagram as it finishes so a slow engine does not hold up
      // the others.
      article.querySelectorAll(".diagram").forEach(fill);
    }
    if (svgCache.size > 200) {
      const live = new Set([...article.querySelectorAll(".diagram")].map(keyOf));
      for (const key of svgCache.keys()) if (!live.has(key)) svgCache.delete(key);
    }
    article.querySelectorAll(".diagram").forEach(fill);
  }, 300);
}

dark.addEventListener("change", () => {
  lastShown = [];
  renderDiagrams();
});

function render(text) {
  // denote 的 YAML front matter 不是正文。
  text = text.replace(/^---\r?\n[\s\S]*?\r?\n---\r?\n/, "");
  article.innerHTML = md.render(text);
  renderDiagrams();
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// impatient-mode holds the request until the buffer's state differs from id.
let id = "-1";
for (;;) {
  try {
    const res = await fetch(`/imp/buffer/${encodeURIComponent(buffer)}?id=${id}`, {
      cache: "no-store",
    });
    if (!res.ok) {
      banner.textContent = `${buffer} 的预览已关闭（impatient-mode 未开或 buffer 已关）。`;
      banner.hidden = false;
      await sleep(3000);
      continue;
    }
    banner.hidden = true;
    id = res.headers.get("X-Imp-Count");
    render(await res.text());
  } catch (_) {
    banner.textContent = "连不上 Emacs，重试中…";
    banner.hidden = false;
    await sleep(3000);
  }
}
