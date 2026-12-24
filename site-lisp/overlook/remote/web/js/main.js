// Entry point: credential, router, the one stream, and which page is shown.
import { loadToken, hasToken, PROTOCOL } from "js/api.js";
import { state } from "js/state.js";
import { Stream } from "js/stream.js";
import { streamQuery } from "js/model.js";
import { $, viewState, closeModals } from "js/ui.js";
import { installRouter, currentRoute, navigate } from "js/router.js";
import { installShell, connected, connectionFailure, clearProblem, setEmacs, onRetry, onReturnDashboard, onRestartEmacs } from "js/shell.js";
import { restartEmacs } from "js/emacs.js";
import { showDashboard, leaveDashboard, dashboardEvent, saveDashboardScroll, installDashboard } from "js/dashboard.js";
import { showConversation, leaveConversation, conversationEvent, installConversation, markSeen, flushRead } from "js/conversation.js";
import { installCompose, setComposeTarget, saveCompose } from "js/compose.js";

loadToken();

const stream = new Stream({
  onEvent(name, data) {
    if (name === "hello") {
      if (String(data.protocol) !== PROTOCOL) { stream.close(); connectionFailure({ code: "protocol_mismatch" }); return; }
      setEmacs(data.emacs, data.process);
      connected();
      return;
    }
    if (name === "status") { setEmacs(data.emacs, data.process); return; }
    connected();
    if (name === "dashboard") dashboardEvent(data);
    else conversationEvent(name, data);
  },
  onError: (error) => connectionFailure(error),
});

// What the views may do with the stream. Every page follows the dashboard, a conversation page its conversation
// too, so its Back button can say who else is waiting and the list is current on return.
const live = {
  subscribe() {
    const held = state.conversations.get(state.route.conversation);
    stream.open(streamQuery({ dashboard: state.dashboard.known,
      ...(held && { conversation: held.id, after: held.seq, known: held.known, epoch: held.epoch }) }));
  },
  close: () => stream.close(),
};

function leave() {
  saveDashboardScroll();
  saveCompose();
}

// Draws the route in location: stops the old page's stream and work, then starts the new page.
function show() {
  state.generation++;
  stream.close();
  if (state.route.conversation) leaveConversation(); else leaveDashboard();
  state.route = currentRoute();
  clearProblem();
  const id = state.route.conversation;
  const home = !id && !state.route.node;
  $("app").className = home ? "home" : id ? "talk" : "group";
  $("dash").hidden = !!id;
  $("detail").hidden = !id;
  $("tabs").hidden = !home;
  $("back").hidden = home;
  $("latest").hidden = true;
  $("session-menu").hidden = true;
  $("meters").hidden = true;
  closeModals();
  setComposeTarget(id);
  if (!hasToken()) {
    (id ? $("d-feed") : $("dashboard-content")).replaceChildren(viewState("Open your personal link",
      "In Emacs, run M-x overlook-remote-url and open the generated link on this device."));
    $("compose").hidden = $("tabs").hidden = true;
    connectionFailure({ status: 401 });
    return;
  }
  if (id) showConversation(id);
  else showDashboard();
}

installShell();
installDashboard(live);
installCompose();
installConversation(live);
installRouter({ render: show, beforeLeave: leave });
onRetry(() => { if (stream.query !== null) { clearProblem(); stream.retry(); } else show(); });
onReturnDashboard(() => navigate({}, { back: true }));
onRestartEmacs(restartEmacs);
window.addEventListener("online", () => { if (!state.connection.blocked) stream.retry(); });
window.addEventListener("offline", () => connectionFailure(new TypeError("offline")));
document.addEventListener("visibilitychange", () => {
  if (document.hidden) { flushRead(); stream.pause(); }
  else if (!state.connection.blocked) { stream.resume(); markSeen(); }
});
show();
