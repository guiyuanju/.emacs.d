// Query-string navigation over browser history, animated with view transitions.
import { $ } from "js/ui.js";
import { state } from "js/state.js";
import { parseRoute, formatRoute, nodePath } from "js/model.js";

let render = () => {};
let beforeLeave = () => {};
let depth = history.state?.overlookDepth || 0;
let ownBack = false;
let running = null;
let shownSearch = location.search;

export const currentRoute = () => parseRoute(location.search);

// render() draws the route in location; beforeLeave() saves the reading position of the page leaving.
export function installRouter(options) {
  ({ render, beforeLeave } = options);
  $("back").onclick = goBack;
  window.addEventListener("popstate", (event) => {
    const target = event.state?.overlookDepth || 0;
    const back = target < depth;
    depth = target;
    // The edge swipe already animates; only the page's own Back button animates here.
    const animate = ownBack && back;
    ownBack = false;
    transition(back, animate);
  });
}

function write(route, method) {
  history[method]({ overlookDepth: depth }, "", location.pathname + formatRoute(route) + location.hash);
}

export function navigate(route, { back = false, replace = false } = {}) {
  depth = replace ? Math.max(0, depth - 1) : depth + 1;
  write(route, replace ? "replaceState" : "pushState");
  transition(back, true);
}

export const openConversation = (id) => navigate({ ...currentRoute(), conversation: id });
export const openGroup = (id) => navigate({ node: id, tab: currentRoute().tab });

// Shows another conversation in place of this one, so Back still leads to the list.
export function switchConversation(id) {
  write({ ...currentRoute(), conversation: id }, "replaceState");
  transition(false, false);
}

// Switches the dashboard tab in place: no history entry and no new stream.
export function replaceRoute(route) {
  write(route, "replaceState");
  shownSearch = location.search;
}

export function goBack() {
  if (depth > 0) { ownBack = true; history.back(); return; }
  const route = currentRoute();
  if (route.conversation) route.conversation = null;
  else {
    const path = nodePath(route.node, state.dashboard.sections || []);
    route.node = path?.length > 2 ? path.at(-2).id : null;
  }
  navigate(route, { back: true, replace: true });
}

const rowFor = (id) => [...document.querySelectorAll("[data-node-id]")].find((node) => node.dataset.nodeId === id);

function restoreFocus(back) {
  const id = back && state.focus.get(location.search);
  const target = (id && rowFor(id)?.querySelector("button")) || $("heading");
  if (target === $("heading")) target.tabIndex = -1;
  target.focus({ preventScroll: true });
}

function transition(back, animate) {
  beforeLeave();
  const row = document.activeElement?.closest?.("[data-node-id]");
  if (row) state.focus.set(shownSearch, row.dataset.nodeId);
  const update = () => {
    render();
    shownSearch = location.search;
    restoreFocus(back);
  };
  const root = document.documentElement;
  running?.skipTransition();
  if (!animate || !document.startViewTransition || matchMedia("(prefers-reduced-motion: reduce)").matches) { update(); return; }
  root.dataset.nav = back ? "back" : "forward";
  const current = document.startViewTransition(update);
  running = current;
  // Skipping one transition for the next rejects ready; that is expected.
  current.ready.catch(() => {});
  const done = () => { if (running === current) { running = null; delete root.dataset.nav; } };
  current.finished.then(done, done);
}
