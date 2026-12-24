// Sanitized markdown, code blocks with copy and expansion, long prompt folding, diffs.
import { marked, DOMPurify } from "js/vendor.js";
import { el, button, copyText } from "js/ui.js";
import { longContent, fileRef } from "js/model.js";

// file: links would be dropped as unsafe, so they become plain paths here and file links below.
DOMPurify.addHook("uponSanitizeAttribute", (node, data) => {
  if (node.tagName === "A" && data.attrName === "href" && /^file:/i.test(data.attrValue)) data.attrValue = fileRef(data.attrValue) || "";
});

DOMPurify.addHook("afterSanitizeAttributes", (node) => {
  if (node.tagName !== "A") return;
  node.classList.add("external");
  const ref = fileRef(node.getAttribute("href"));
  if (ref) {
    node.dataset.file = ref;
    node.classList.add("file-link");
    return;
  }
  node.setAttribute("target", "_blank");
  node.setAttribute("rel", "noopener noreferrer");
});

export function markdownHtml(text) {
  return DOMPurify.sanitize(marked.parse(text || "", { gfm: true }), { FORBID_TAGS: ["style", "form", "img"], FORBID_ATTR: ["style"] });
}

export function copyButton(label, className, text) {
  const node = button(label, className, async () => {
    try { await copyText(text()); node.textContent = "Copied"; }
    catch (_) { node.textContent = "Select text to copy"; }
    setTimeout(() => { node.textContent = label; }, 2000);
  });
  return node;
}

// Gives each pre of node a copy action, and folds long ones; view.codeOpen keeps expanded blocks by index.
export function enhanceCodeBlocks(node, view) {
  view.codeOpen ??= new Set();
  [...node.querySelectorAll("pre")].forEach((pre, position) => {
    const language = /language-([\w+#.-]+)/.exec(pre.firstElementChild?.className || "")?.[1] || "";
    const box = el("div", "code-block");
    const head = el("div", "code-head", el("span", "", language), copyButton("Copy", "code-copy", () => pre.textContent));
    pre.replaceWith(box);
    box.append(head, pre);
    if (!longContent(pre.textContent)) return;
    const expand = button("", "code-expand", () => {
      if (!view.codeOpen.delete(position)) view.codeOpen.add(position);
      draw();
    });
    const draw = () => {
      const open = view.codeOpen.has(position);
      box.classList.toggle("folded", !open);
      expand.textContent = open ? "Show less" : `Show all ${pre.textContent.trimEnd().split("\n").length} lines`;
      expand.setAttribute("aria-expanded", String(open));
    };
    draw();
    box.append(expand);
  });
  for (const table of node.querySelectorAll("table")) {
    const scroller = el("div", "table-scroll");
    table.replaceWith(scroller);
    scroller.append(table);
  }
}

// Bounds a long prompt or error to a preview; view.expanded survives re-renders.
export function foldContent(node, text, view) {
  if (!longContent(text)) return;
  const body = el("div", "", ...node.childNodes);
  const expand = button("", "fold-toggle", () => { view.expanded = !view.expanded; draw(); });
  const draw = () => {
    body.classList.toggle("content-preview", !view.expanded);
    expand.textContent = view.expanded ? "Show less" : "Show more";
    expand.setAttribute("aria-expanded", String(!!view.expanded));
  };
  draw();
  node.replaceChildren(body, expand);
}

export function diffPre(text) {
  const pre = el("pre", "diff");
  for (const line of text.replace(/\n$/, "").split("\n")) {
    const kind = line.startsWith("@@") ? "hunk"
      : line.startsWith("+") && !line.startsWith("+++") ? "add"
      : line.startsWith("-") && !line.startsWith("---") ? "del" : "";
    pre.append(el("span", kind, line + "\n"));
  }
  return pre;
}
