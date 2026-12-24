// Connection banner and the viewport fitting around the iOS keyboard.
import { $, viewState } from "js/ui.js";
import { state, setConnection } from "js/state.js";
import { processBanner } from "js/model.js";

let retryHandler = () => {};
let restartHandler = () => {};
let dashboardHandler = () => {};

export function onRetry(fn) { retryHandler = fn; }
export function onReturnDashboard(fn) { dashboardHandler = fn; }
export function onRestartEmacs(fn) { restartHandler = fn; }

function problemOf(error) {
  if (error.status === 401 || error.code === "unauthorized") return "auth";
  if (error.code === "protocol_mismatch") return "version";
  if (error.code === "conversation_missing" || error.code === "gone") return "missing";
  if (navigator.onLine === false) return "offline";
  return "retry";
}

// The title and text of a page that could not load; the banner shows the text.
const messages = {
  auth: ["Open your personal link", "Open a fresh link in Emacs with M-x overlook-remote-url. Keep this page open to retain your unsent draft."],
  version: ["Update available", "The app has been updated. Refresh to continue."],
  missing: ["Conversation ended", "This conversation has ended. Your unsent draft is still available on this page."],
  offline: ["Unable to load", "You’re offline. Reconnecting when a network is available."],
  retry: ["Unable to load", "Reconnecting…"],
  emacs: ["", "Emacs is not connected. Showing the last update; sending resumes when Emacs is back."],
};

// Data arrived: hide connection problems.
export function connected() {
  setConnection({ problem: "", blocked: false, lastSync: new Date() });
  $("dashboard-content").removeAttribute("aria-busy");
  renderBanner();
}

// Takes emacs ("online"/"offline") and, when the daemon supervises Emacs, its process status.
export function setEmacs(emacs, process) {
  const change = {};
  if (emacs && state.connection.emacs !== emacs) change.emacs = emacs;
  if (process && JSON.stringify(process) !== JSON.stringify(state.connection.process)) change.process = process;
  if (!Object.keys(change).length) return;
  setConnection(change);
  renderBanner();
}

// Shows why loading failed; returns true when retrying cannot help.
export function connectionFailure(error) {
  const problem = problemOf(error);
  const blocked = ["auth", "version", "missing"].includes(problem);
  setConnection({ problem, blocked });
  renderBanner();
  const target = state.route.conversation ? $("d-feed") : $("dashboard-content");
  target.querySelector(".view-state.loading")?.replaceWith(viewState(messages[problem][0], messages[problem][1]));
  target.removeAttribute("aria-busy");
  return blocked;
}

export function clearProblem() {
  setConnection({ problem: "", blocked: false });
  renderBanner();
}

function renderBanner() {
  const { problem, emacs, process } = state.connection;
  const about = problem ? null : processBanner(process, emacs);
  // Without a supervised process there is only whether Emacs is connected.
  const shown = problem || (about || (!process && emacs === "offline") ? "emacs" : "");
  const banner = $("connection");
  banner.hidden = !shown;
  if (!shown) { banner.removeAttribute("data-error"); return; }
  const message = about ? about.message : messages[shown][1];
  if (banner.dataset.error !== shown || $("connection-message").textContent !== message) {
    $("connection-message").textContent = message;
    banner.dataset.error = shown;
  }
  $("return-dashboard").hidden = shown !== "missing";
  $("reconnect").hidden = ["auth", "missing", "emacs"].includes(shown);
  $("reconnect").textContent = shown === "version" ? "Refresh" : "Retry";
  $("restart-emacs").hidden = !about?.action;
  $("restart-emacs").textContent = about?.action === "start" ? "Start Emacs" : "Restart Emacs";
}

export function installShell() {
  $("reconnect").onclick = () => state.connection.problem === "version" ? location.reload() : retryHandler();
  $("return-dashboard").onclick = () => dashboardHandler();
  $("restart-emacs").onclick = () => restartHandler();
  // iOS never resizes the layout for the keyboard, so the page fits the visual viewport and only its content scrolls.
  const viewport = window.visualViewport;
  if (viewport) {
    viewport.addEventListener("resize", fitShell);
    viewport.addEventListener("scroll", fitShell);
  }
  fitShell();
  // With the keyboard up iOS pans the page on any drag that nothing inside can absorb.
  document.addEventListener("touchmove", (event) => {
    if (!keyboardOpen()) return;
    const scroller = event.target.closest?.("main, textarea, #slash-commands, .sheet-body, .viewer-strip");
    if (!scroller || scroller.scrollHeight <= scroller.clientHeight) event.preventDefault();
  }, { passive: false });
}

export function fitShell() {
  const viewport = window.visualViewport;
  if (!viewport || viewport.scale > 1) return;
  // Sheets and dialogs sit in the same box as the body.
  document.documentElement.style.setProperty("--view-height", viewport.height + "px");
  document.documentElement.style.setProperty("--view-top", Math.max(0, viewport.offsetTop) + "px");
  document.documentElement.classList.toggle("keyboard", keyboardOpen());
}

export function keyboardOpen() {
  const viewport = window.visualViewport;
  return !!viewport && !(viewport.scale > 1) && innerHeight - viewport.height >= 1;
}
