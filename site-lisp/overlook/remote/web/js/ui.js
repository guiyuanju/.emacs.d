// DOM primitives shared by every view: elements, keyed lists, sheets, dialogs, toasts and the image viewer.
import { confirmStyle } from "js/model.js";
import { imageUrl } from "js/api.js";

export const $ = (id) => document.getElementById(id);

export function el(tag, className, ...children) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (tag === "button") node.type = "button";
  node.append(...children.filter((child) => child !== null && child !== undefined && child !== "" && child !== false));
  return node;
}

export function button(label, className, onclick) {
  const node = el("button", className, label);
  node.onclick = onclick;
  return node;
}

const shapes = {
  agents: '<path d="M4 6.5A2.5 2.5 0 0 1 6.5 4h11A2.5 2.5 0 0 1 20 6.5v7a2.5 2.5 0 0 1-2.5 2.5H11l-4.5 4v-4A2.5 2.5 0 0 1 4 13.5Z"/>',
  projects: '<path d="M3.5 7A2.5 2.5 0 0 1 6 4.5h3.2l2.3 2.5H18A2.5 2.5 0 0 1 20.5 9.5V17a2.5 2.5 0 0 1-2.5 2.5H6A2.5 2.5 0 0 1 3.5 17Z"/>',
  usage: '<path d="M4 17.5a8.5 8.5 0 1 1 16 0M12 14.5l3.5-4.5"/>',
  chevron: '<path d="m9.5 6 6 6-6 6"/>',
  close: '<path d="m6.5 6.5 11 11m0-11-11 11"/>',
  check: '<path d="m5.5 12.5 4.5 4.5 8.5-10"/>',
  circle: '<circle cx="12" cy="12" r="8.5"/>',
  clock: '<circle cx="12" cy="12" r="8.5"/><path d="M12 7.5V12l3 2"/>',
  cross: '<path d="m7.5 7.5 9 9m0-9-9 9"/>',
  plus: '<path d="M12 5v14M5 12h14"/>',
  more: '<path d="M5 12h.01M12 12h.01M19 12h.01"/>',
};

// A line icon from the set above.
export function glyph(name) {
  const template = document.createElement("template");
  template.innerHTML = `<svg viewBox="0 0 24 24" aria-hidden="true">${shapes[name]}</svg>`;
  return template.content.firstChild;
}

export const spinner = () => {
  const node = el("span", "spinner");
  node.setAttribute("aria-hidden", "true");
  return node;
};

const keyed = new WeakMap();

// Makes parent's children match entries {key, sig, make, update}: an element stays while its sig does,
// so taps, focus, scrolling and animations survive live updates. update(element) runs every time.
export function patch(parent, entries) {
  const held = keyed.get(parent) || new Map();
  const next = new Map();
  const nodes = entries.map((entry) => {
    const previous = held.get(entry.key);
    const same = previous && previous.sig === entry.sig;
    const node = same ? previous.node : entry.make();
    if (previous && !same && previous.node.contains(document.activeElement)) {
      queueMicrotask(() => node.isConnected && (node.matches("button") ? node : node.querySelector("button"))?.focus({ preventScroll: true }));
    }
    entry.update?.(node);
    next.set(entry.key, { sig: entry.sig, node });
    return node;
  });
  const kept = new Set(nodes);
  for (const child of [...parent.childNodes]) if (!kept.has(child)) child.remove();
  let cursor = parent.firstChild;
  for (const node of nodes) {
    if (node === cursor) cursor = cursor.nextSibling;
    else parent.insertBefore(node, cursor);
  }
  keyed.set(parent, next);
}

let currentToast = null;
export function toast(message, { error = false } = {}) {
  currentToast?.remove();
  const node = el("div", "toast" + (error ? " error" : ""), message);
  node.setAttribute("role", error ? "alert" : "status");
  // The top layer keeps it above an open sheet.
  node.popover = "manual";
  document.body.append(node);
  node.showPopover?.();
  currentToast = node;
  setTimeout(() => { if (currentToast === node) currentToast = null; node.remove(); }, error ? 6000 : 2600);
}

const modals = new Set();

function openModal(className, label, content, onClose) {
  const dialog = el("dialog", className, content);
  dialog.setAttribute("aria-label", label);
  const focused = document.activeElement;
  const modal = {
    el: dialog,
    get open() { return modals.has(modal); },
    close({ instant = false } = {}) {
      if (!modals.delete(modal)) return;
      onClose?.();
      const finish = () => {
        dialog.close();
        dialog.remove();
        if (focused?.isConnected && !focused.matches("textarea, input")) focused.focus({ preventScroll: true });
      };
      if (instant || matchMedia("(prefers-reduced-motion: reduce)").matches) { finish(); return; }
      dialog.classList.add("closing");
      setTimeout(finish, 180);
    },
  };
  dialog.addEventListener("cancel", (event) => { event.preventDefault(); modal.close(); });
  dialog.addEventListener("click", (event) => { if (event.target === dialog) modal.close(); });
  modals.add(modal);
  document.body.append(dialog);
  dialog.showModal();
  return modal;
}

export function closeModals() {
  for (const modal of [...modals]) modal.close({ instant: true });
}

// A bottom sheet; returns {el, body, open, close(), title(text)}. Dragging its header down closes it.
export function openSheet(title, { onClose, className = "" } = {}) {
  const heading = el("h2", "", title);
  const closer = el("button", "sheet-close", glyph("close"));
  closer.setAttribute("aria-label", "Close sheet");
  const head = el("header", "sheet-head", heading, closer);
  const body = el("div", "sheet-body");
  const panel = el("div", "sheet-panel", head, body);
  // Focus the panel, not the first button or field: focusing a field would raise the keyboard.
  panel.tabIndex = -1;
  panel.autofocus = true;
  const modal = openModal("sheet " + className, title, panel, onClose);
  closer.onclick = () => modal.close();
  let start = null;
  head.addEventListener("pointerdown", (event) => {
    if (event.target.closest("button")) return;
    start = { y: event.clientY, at: event.timeStamp };
    head.setPointerCapture(event.pointerId);
    panel.style.transition = "none";
  });
  head.addEventListener("pointermove", (event) => {
    if (start) panel.style.transform = `translateY(${Math.max(0, event.clientY - start.y)}px)`;
  });
  const release = (event) => {
    if (!start) return;
    const moved = event.clientY - start.y, speed = moved / Math.max(1, event.timeStamp - start.at);
    start = null;
    panel.style.transition = "";
    if (event.type === "pointerup" && (moved > 120 || (moved > 24 && speed > 0.5))) modal.close();
    else panel.style.transform = "";
  };
  head.addEventListener("pointerup", release);
  head.addEventListener("pointercancel", release);
  return Object.assign(modal, { body, title(text) { heading.textContent = text; modal.el.setAttribute("aria-label", text); } });
}

export function menuItem({ text, value, danger, checked, disabled }, onclick) {
  const item = el("button", "menu-item" + (danger ? " danger" : ""), el("span", "menu-text", text),
    value ? el("span", "menu-value", value) : null, checked ? glyph("check") : null);
  if (checked !== undefined) item.setAttribute("aria-pressed", String(!!checked));
  item.disabled = !!disabled;
  item.onclick = onclick;
  return item;
}

// A sheet of choices {text, value, danger, checked, onClick}; footer is an optional element below them.
export function menu(title, items, footer) {
  const sheet = openSheet(title, { className: "menu" });
  sheet.body.append(el("div", "menu-list", ...items.map((item) => menuItem(item, () => { sheet.close(); item.onClick(); }))));
  if (footer) sheet.body.append(footer);
  return sheet;
}

export function confirmAction(message, { title = "Are you sure?", label, danger } = {}) {
  const style = confirmStyle(message, label, danger);
  return new Promise((resolve) => {
    let answer = false;
    const accept = button(style.label, style.danger ? "solid danger" : "solid", () => { answer = true; modal.close(); });
    const cancel = button("Cancel", "soft", () => modal.close());
    const panel = el("div", "alert-panel", el("h2", "", title), el("p", "", message), el("div", "alert-buttons", cancel, accept));
    const modal = openModal("alert", title, panel, () => resolve(answer));
    modal.el.setAttribute("role", "alertdialog");
  });
}

export function viewState(title, message, loading = false) {
  return el("div", "view-state" + (loading ? " loading" : ""), loading ? spinner() : null, el("h2", "", title), message ? el("p", "", message) : null);
}

// Shows error in the sheet that holds control, else as a toast.
export function actionFailure(error, control) {
  const message = error.message || "That did not work. Try again.";
  const body = control?.closest?.(".sheet-body");
  if (!body?.isConnected) { toast(message, { error: true }); return; }
  body.querySelector(":scope > .inline-error")?.remove();
  const node = el("p", "inline-error", message);
  node.setAttribute("role", "alert");
  body.prepend(node);
}

export function copyText(text) {
  if (navigator.clipboard?.writeText) return navigator.clipboard.writeText(text).catch(() => copyFallback(text));
  return copyFallback(text);
}

// Plain-HTTP pages have no Clipboard API; copy through a hidden textarea and restore focus and selection.
function copyFallback(text) {
  const focused = document.activeElement;
  const selection = document.getSelection();
  const ranges = Array.from({ length: selection?.rangeCount || 0 }, (_, index) => selection.getRangeAt(index).cloneRange());
  const start = focused?.selectionStart, end = focused?.selectionEnd;
  const input = el("textarea", "offscreen");
  input.value = text;
  document.body.append(input);
  input.select();
  let copied = false;
  try { copied = document.execCommand("copy"); }
  finally {
    input.remove();
    focused?.focus?.({ preventScroll: true });
    if (typeof start === "number") focused.setSelectionRange(start, end);
    selection?.removeAllRanges();
    for (const range of ranges) selection.addRange(range);
  }
  return copied ? Promise.resolve() : Promise.reject(new Error("Copy unavailable"));
}

export const iconPaths = {
  claude: '<g stroke="#d97757" stroke-width="2.4"><path d="M12 2v20M2 12h20M5 5l14 14M5 19L19 5M8 3l8 18M3 8l18 8M3 16l18-8M8 21l8-18"/></g>',
  // OpenAI mark from lobe-icons; licence in vendor/lobe-icons-LICENSE.
  codex: '<path fill="#10a37f" fill-rule="evenodd" d="M9.205 8.658v-2.26c0-.19.072-.333.238-.428l4.543-2.616c.619-.357 1.356-.523 2.117-.523 2.854 0 4.662 2.212 4.662 4.566 0 .167 0 .357-.024.547l-4.71-2.759a.797.797 0 00-.856 0l-5.97 3.473zm10.609 8.8V12.06c0-.333-.143-.57-.429-.737l-5.97-3.473 1.95-1.118a.433.433 0 01.476 0l4.543 2.617c1.309.76 2.189 2.378 2.189 3.948 0 1.808-1.07 3.473-2.76 4.163zM7.802 12.703l-1.95-1.142c-.167-.095-.239-.238-.239-.428V5.899c0-2.545 1.95-4.472 4.591-4.472 1 0 1.927.333 2.712.928L8.23 5.067c-.285.166-.428.404-.428.737v6.898zM12 15.128l-2.795-1.57v-3.33L12 8.658l2.795 1.57v3.33L12 15.128zm1.796 7.23c-1 0-1.927-.332-2.712-.927l4.686-2.712c.285-.166.428-.404.428-.737v-6.898l1.974 1.142c.167.095.238.238.238.428v5.233c0 2.545-1.974 4.472-4.614 4.472zm-5.637-5.303l-4.544-2.617c-1.308-.761-2.188-2.378-2.188-3.948A4.482 4.482 0 014.21 6.327v5.423c0 .333.143.571.428.738l5.947 3.449-1.95 1.118a.432.432 0 01-.476 0zm-.262 3.9c-2.688 0-4.662-2.021-4.662-4.519 0-.19.024-.38.047-.57l4.686 2.71c.286.167.571.167.856 0l5.97-3.448v2.26c0 .19-.07.333-.237.428l-4.543 2.616c-.619.357-1.356.523-2.117.523zm5.899 2.83a5.947 5.947 0 005.827-4.756C22.287 18.339 24 15.84 24 13.296c0-1.665-.713-3.282-1.998-4.448.119-.5.19-.999.19-1.498 0-3.401-2.759-5.947-5.946-5.947-.642 0-1.26.095-1.88.31A5.962 5.962 0 0010.205 0a5.947 5.947 0 00-5.827 4.757C1.713 5.447 0 7.945 0 10.49c0 1.666.713 3.283 1.998 4.448-.119.5-.19 1-.19 1.499 0 3.401 2.759 5.946 5.946 5.946.642 0 1.26-.095 1.88-.309a5.96 5.96 0 004.162 1.713z"/>',
  gemini: '<path fill="#4285f4" d="M12 1C11 8 8 11 1 12c7 1 10 4 11 11 1-7 4-10 11-11C16 11 13 8 12 1Z"/>',
  antigravity: '<g fill="#8b5cf6"><path d="m12 2 3 7 7 3-7 3-3 7-3-7-7-3 7-3Z"/><path d="m20 1 1 2 2 1-2 1-1 2-1-2-2-1 2-1Z"/></g>',
  deepseek: '<g fill="none" stroke="#4d6bfe" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M3 12c2-5 8-6 13-2l5-3-1 6c-1 6-11 9-16 3l-2-1m6-6 3-4 1 4"/><path d="M8 13h.01M4 19c4 2 9 2 13 0"/></g>',
};

// A provider mark, or its first letter when there is none.
export function icon(name, title = name) {
  const path = iconPaths[String(name).toLowerCase()];
  if (!path) return el("span", "icon-text", Array.from(String(name || "?"))[0].toUpperCase());
  const image = el("img", "icon");
  image.src = "data:image/svg+xml," + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">' + path + "</svg>");
  image.alt = name;
  image.title = title;
  return image;
}

export function personaAvatar(name) {
  const avatar = el("span", "persona-avatar", Array.from(name || "?")[0].toLocaleUpperCase());
  let hue = 0;
  for (const char of name || "") hue = (hue * 31 + char.codePointAt(0)) % 360;
  avatar.style.setProperty("--avatar-hue", hue);
  avatar.setAttribute("aria-hidden", "true");
  return avatar;
}

// Touch and hold, right click, or the context menu key (Shift+F10) on row call show.
export function pressMenu(row, show) {
  let timer, origin, held = false;
  const cancel = () => { clearTimeout(timer); timer = null; };
  const open = () => { cancel(); held = true; show(); };
  row.addEventListener("pointerdown", (event) => {
    if (event.button !== 0) return;
    held = false;
    origin = { x: event.clientX, y: event.clientY };
    timer = setTimeout(open, 550);
  });
  row.addEventListener("pointermove", (event) => {
    if (origin && Math.hypot(event.clientX - origin.x, event.clientY - origin.y) > 8) cancel();
  });
  for (const type of ["pointerup", "pointercancel", "pointerleave"]) row.addEventListener(type, cancel);
  row.addEventListener("contextmenu", (event) => { event.preventDefault(); if (!held) open(); });
  row.addEventListener("keydown", (event) => {
    if (event.key === "ContextMenu" || (event.shiftKey && event.key === "F10")) { event.preventDefault(); open(); }
  });
  row.addEventListener("click", (event) => {
    cancel();
    if (held) { held = false; event.preventDefault(); event.stopImmediatePropagation(); }
  }, true);
  row.setAttribute("aria-description", "Touch and hold or press Shift+F10 for actions");
}

// Shows the images of img's strip full screen, swiping between them; pinch zooms the page.
function showImages(img) {
  const images = [...(img.closest(".images")?.querySelectorAll("img") || [img])].filter((image) => image.src);
  const strip = el("div", "viewer-strip", ...images.map((image) => {
    const copy = el("img");
    copy.src = image.src;
    copy.alt = image.alt;
    return el("div", "viewer-image", copy);
  }));
  const closer = el("button", "viewer-close", glyph("close"));
  closer.setAttribute("aria-label", "Close image");
  const modal = openModal("viewer", "Image", strip);
  modal.el.append(closer);
  closer.onclick = () => modal.close();
  strip.addEventListener("click", (event) => { if (event.target.tagName !== "IMG") modal.close(); });
  strip.scrollLeft = strip.clientWidth * Math.max(0, images.indexOf(img));
}

export function zoomable(img) {
  img.addEventListener("click", (event) => {
    event.stopPropagation();
    if (img.src) showImages(img);
  });
  return img;
}

// A strip of activity images, each fetched with the token and retryable.
export function imageStrip(ids) {
  const strip = el("div", "images");
  for (const id of ids) {
    const img = zoomable(el("img"));
    img.alt = "Image";
    const retry = button("Retry image", "soft small", () => load());
    const load = async () => {
      try { img.src = await imageUrl(id); retry.remove(); }
      catch (_) { if (!retry.isConnected) strip.append(retry); }
    };
    load();
    strip.append(img);
  }
  return strip;
}

// A <time> for createdAt, or null: the time today, with the date before that.
export function messageTime(createdAt) {
  const date = new Date(createdAt || NaN);
  if (!Number.isFinite(date.getTime())) return null;
  const today = date.toDateString() === new Date().toDateString();
  const time = el("time", "message-time", (today ? "" : date.toLocaleDateString([], { month: "short", day: "numeric" }) + ", ")
    + date.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" }));
  time.dateTime = createdAt;
  time.title = date.toLocaleString();
  return time;
}
