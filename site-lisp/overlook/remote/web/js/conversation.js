// The conversation page: header, activity feed, history paging, live answers and the read position.
import { api } from "js/api.js";
import { state, holdConversation, remember, draft, on } from "js/state.js";
import { $, el, button, patch, glyph, spinner, toast, viewState, menu, openSheet, imageStrip, messageTime, personaAvatar, confirmAction } from "js/ui.js";
import { markdownHtml, enhanceCodeBlocks, foldContent, copyButton, diffPre } from "js/markdown.js";
import { connected, connectionFailure, setEmacs } from "js/shell.js";
import { otherAgents, switcherRows, nodeOfConversation } from "js/dashboard.js";
import { nodeMenuItems, choiceClass } from "js/commands.js";
import { syncCompose, sessionAction, renderSlashCommands, focusCompose, sessionBusy } from "js/compose.js";
import { conversationFromSnapshot, applyDelta, applyHistory, sortedItems, toolRuns, statusLabel, settingValueName,
  actionLabels, randomKey, fileSize, diffStat, turnText, needsAnswer } from "js/model.js";

let live = null;
let generation = 0;
// The page shown: conversation id, rendered nodes by item id, and whether the first render happened.
let view = null;
// Disclosure state of items (expanded, open code blocks, open diffs) by conversation, kept for the page lifetime.
const itemViews = new Map();

export const shownConversation = () => view && state.conversations.get(view.id);

on("sent", (id) => {
  if (view?.id !== id) return;
  renderEchoes(state.conversations.get(id));
  scrollToBottom();
});
on("dashboard", () => { if (view) renderOthers(); });

// The Back button counts the other agents waiting for you.
function renderOthers() {
  const count = otherAgents(view.id).needs.length;
  $("back-badge").hidden = !count;
  $("back-badge").textContent = String(count);
  $("back").setAttribute("aria-label", count ? `Back, ${count} waiting for you` : "Back");
}

function renderEchoes(held) {
  if (!held) return;
  const current = draft(held.id);
  if (current.echoEpoch && current.echoEpoch !== held.epoch) {
    current.echoes = [];
    current.echoThrough = 0;
  }
  current.echoEpoch = held.epoch;
  const prompts = sortedItems(held).filter((item) => item.type === "prompt");
  current.echoes = current.echoes.filter((echo) => {
    const index = prompts.findIndex((item) => item.seq > Math.max(echo.after, current.echoThrough || 0) && item.text === echo.text);
    if (index < 0) return true;
    current.echoThrough = prompts[index].seq;
    prompts.splice(index, 1);
    return false;
  });
  $("d-feed").querySelectorAll(":scope > .local-echo").forEach((node) => node.remove());
  for (const echo of current.echoes) {
    const node = el("div", "item prompt local-echo", el("div", "bubble", echo.text));
    const status = el("span", "delivery-status");
    status.setAttribute("role", "status");
    if (echo.status === "sending") status.append(spinner(), "Sending…");
    else if (echo.status === "failed") {
      status.classList.add("error");
      status.append("Send failed · " + echo.error);
    }
    node.append(status.childNodes.length ? status : messageTime(echo.at) || "");
    $("d-feed").append(node);
  }
  if (current.echoes.length) $("d-feed").querySelector(":scope > .view-state")?.remove();
}

export function showConversation(id) {
  const mine = ++generation;
  if (!itemViews.has(id)) remember(itemViews, id, new Map(), 32);
  view = { id, generation: mine, nodes: new Map(), ready: false, loadingHistory: false, historyRevision: 0, presentedSeq: 0, headerKey: "" };
  $("d-feed").replaceChildren();
  patch($("d-live"), []);
  $("d-earlier").hidden = true;
  $("history-controls").hidden = true;
  $("persona-profile").hidden = true;
  $("heading").replaceChildren(el("span", "navigation-title", nodeOfConversation(id)?.title || "Conversation"));
  renderOthers();
  const held = state.conversations.get(id);
  if (held) {
    holdConversation(held);
    present(held, { first: true });
  } else {
    $("d-feed").setAttribute("aria-busy", "true");
    $("d-feed").replaceChildren(viewState("Loading conversation…", "", true));
  }
  loadSnapshot(mine);
}

export function leaveConversation() {
  flushRead();
  if (view && !$("detail").hidden) state.conversationScroll.set(view.id, { top: $("detail").scrollTop, pinned: atBottom() });
  for (const item of itemViews.get(view?.id)?.values() || []) { clearTimeout(item.timer); item.timer = null; }
  generation++;
  view = null;
  $("back-badge").hidden = true;
  $("back").setAttribute("aria-label", "Back");
}

async function loadSnapshot(mine, retries = 0) {
  try {
    const snapshot = await api.conversation(view.id);
    if (mine !== generation) return;
    connected();
    setEmacs(snapshot.emacs);
    reset(snapshot);
  } catch (error) {
    if (mine !== generation || connectionFailure(error)) return;
    setTimeout(() => { if (mine === generation) loadSnapshot(mine, retries + 1); }, Math.min(30000, 1000 * 2 ** Math.min(retries, 5)));
  }
}

// Replaces everything held for the conversation shown with a snapshot.
function reset(snapshot) {
  const held = holdConversation(conversationFromSnapshot(snapshot));
  const first = !view.ready;
  view.historyRevision++;
  view.loadingHistory = false;
  view.nodes.clear();
  view.presentedSeq = 0;
  $("d-feed").replaceChildren();
  present(held, { first });
  live.subscribe();
}

export function conversationEvent(name, data) {
  if (!view) return;
  if (name === "gone") {
    if (data.conversation !== view.id) return;
    live.close();
    connectionFailure({ code: "gone" });
    return;
  }
  if (name !== "conversation") return;
  if (data.reset) { reset(data); return; }
  const held = state.conversations.get(view.id);
  const touched = held ? applyDelta(held, data) : null;
  if (touched === null) {
    live.close();
    loadSnapshot(generation);
    return;
  }
  update(held, touched);
}

// First render of held (from a snapshot or memory).
function present(held, { first }) {
  $("d-feed").removeAttribute("aria-busy");
  renderHeader(held.conversation);
  renderItems(held, sortedItems(held));
  renderEarlier(held);
  renderEchoes(held);
  renderHistoryControls();
  const position = state.conversationScroll.get(held.id);
  if (first && position && !position.pinned) {
    $("detail").scrollTop = lastTop = position.top;
    pinned = atBottom();
    renderLatest();
  } else scrollToBottom();
  view.ready = true;
  markSeen();
}

function update(held, touched) {
  const bottom = atBottom(), top = $("detail").scrollTop;
  renderHeader(held.conversation);
  renderItems(held, touched.map((id) => held.items.get(id)));
  renderEarlier(held);
  renderEchoes(held);
  if (bottom && touched.length) scrollToBottom();
  else $("detail").scrollTop = top;
  markSeen();
}

function renderEarlier(held) {
  const earlier = held.earlier;
  const shown = !view.nodes.size && !!earlier?.reply;
  $("d-earlier").hidden = !shown;
  if (shown && $("d-reply").dataset.source !== earlier.reply) {
    $("d-reply").dataset.source = earlier.reply;
    $("d-reply").innerHTML = markdownHtml(earlier.reply);
    enhanceCodeBlocks($("d-reply"), itemView(0));
    $("d-transcript").textContent = earlier.transcript || "";
  }
  const empty = $("d-feed").querySelector(":scope > .view-state");
  if (view.nodes.size || earlier?.reply) { empty?.remove(); return; }
  const working = held.conversation.status === "working";
  const replacement = viewState(working ? "Working on your request" : "Start a conversation",
    working ? "The response will appear here." : "Send a message below to get started.");
  if (empty) empty.replaceWith(replacement); else $("d-feed").append(replacement);
}

function itemView(id) {
  const views = itemViews.get(view.id);
  if (!views.has(id)) views.set(id, { expanded: false, codeOpen: new Set(), drawn: 0, timer: null, diffOpen: false });
  return views.get(id);
}

// Renders items (new or changed), then regroups completed tools once.
function renderItems(held, items) {
  const regroup = items.some((item) => item.type === "tool" || !view.nodes.has(item.item));
  for (const item of items) renderItem(item);
  if (regroup) groupTools();
  view.presentedSeq = Math.max(view.presentedSeq, ...items.map((item) => item.seq || 0));
}

function renderItem(item) {
  let node = view.nodes.get(item.item);
  const fresh = !node;
  if (fresh) {
    node = el("div");
    node.itemId = item.item;
    view.nodes.set(item.item, node);
  }
  const options = itemView(item.item);
  node.item = item;
  switch (item.type) {
    case "text": node.className = "item markdown"; renderReply(node, options); break;
    case "tool": renderTool(node, item, options); break;
    case "end": renderEnd(node, item); break;
    default: {
      node.className = item.type === "prompt" ? "item prompt" : item.type === "error" ? "item error" : "item";
      const bubble = el("div", item.type === "prompt" ? "bubble" : "", item.text || item.title || "");
      foldContent(bubble, item.text, options);
      node.replaceChildren(bubble);
      if (item.images?.length) node.append(imageStrip(item.images));
      const time = item.type === "prompt" && messageTime(item.createdAt);
      if (time) node.append(time);
    }
  }
  if (fresh) {
    let nextId = Infinity, next = null;
    for (const [id, candidate] of view.nodes) {
      if (id > item.item && id < nextId) { nextId = id; next = candidate; }
    }
    if (next?.isConnected) (next.parentElement.classList.contains("tool-group") && next.parentElement.firstTool === next ? next.parentElement : next).before(node);
    else $("d-feed").append(node);
  }
}

// A reply's markdown, drawn at most four times a second while it streams.
function renderReply(node, options) {
  const wait = options.drawn + 250 - Date.now();
  if (wait > 0) {
    options.timer ??= setTimeout(() => {
      options.timer = null;
      if (!node.isConnected) return;
      const bottom = atBottom();
      renderReply(node, options);
      if (bottom) scrollToBottom();
      markSeen();
    }, wait);
    return;
  }
  const item = node.item;
  options.drawn = Date.now();
  node.innerHTML = markdownHtml(item.text);
  enhanceCodeBlocks(node, options);
  if (item.images?.length) node.append(imageStrip(item.images));
}

// The end of a turn: when it was, and the whole reply to copy.
function renderEnd(node, item) {
  const held = shownConversation();
  node.className = "item end";
  node.replaceChildren(messageTime(item.createdAt) || "", copyButton("Copy", "quiet", () => turnText(held, item.item)));
}

const toolStates = { pending: "Waiting", in_progress: "Running", completed: "Done", failed: "Failed" };

function renderTool(node, item, options) {
  node.className = "item tool " + (item.status || "");
  const mark = ["pending", "in_progress"].includes(item.status) ? spinner() : glyph(item.status === "failed" ? "cross" : "check");
  const state = el("span", "sr-only", toolStates[item.status] || item.status || "");
  const line = [el("span", "tool-mark", mark), el("span", "tool-title", item.title || item.kind || "Tool"), state];
  if (item.diff) {
    const { added, removed } = diffStat(item.diff);
    line.push(el("span", "changes", added ? el("span", "added", `+${added}`) : null, removed ? el("span", "removed", `−${removed}`) : null), glyph("chevron"));
    const details = el("details", "", el("summary", "tool-line", ...line));
    // A diff is drawn when first opened.
    const draw = () => { if (details.open && details.children.length < 2) details.append(diffPre(item.diff)); };
    details.open = options.diffOpen;
    details.addEventListener("toggle", () => { options.diffOpen = details.open; draw(); });
    draw();
    node.replaceChildren(details);
  } else node.replaceChildren(el("div", "tool-line", ...line));
  if (item.images?.length) node.append(imageStrip(item.images));
}

// Collapses runs of three or more adjacent completed tools into a disclosure.
function groupTools() {
  const feed = $("d-feed");
  const open = new Set([...feed.querySelectorAll(":scope > .tool-group[open]")].map((group) => group.firstTool));
  for (const group of [...feed.querySelectorAll(":scope > .tool-group")]) {
    group.replaceWith(...[...group.children].filter((child) => child.tagName !== "SUMMARY"));
  }
  const children = [...feed.children];
  // A tool that never reported its end is over once its turn is.
  const ended = children.findLastIndex((child) => child.item?.type === "end");
  const items = children.map(({ item = {} }, index) => index < ended && item.type === "tool" && item.status !== "failed" ? { ...item, status: "completed" } : item);
  for (const [start, length] of toolRuns(items)) {
    const run = children.slice(start, start + length);
    const group = el("details", "tool-group");
    group.firstTool = run[0];
    group.open = open.has(run[0]);
    group.append(el("summary", "tool-line", el("span", "tool-mark", glyph("check")), el("span", "tool-title", `${length} steps`), glyph("chevron")));
    run[0].before(group);
    group.append(...run);
  }
}

export function renderHistoryControls(error = "") {
  const held = shownConversation();
  const controls = $("history-controls");
  controls.replaceChildren();
  controls.hidden = !held?.history?.hasMore && !error;
  if (controls.hidden) return;
  if (held?.history?.hasMore) {
    const more = button(view.loadingHistory ? "Loading earlier messages…" : "Load earlier messages", "quiet", loadEarlier);
    more.disabled = view.loadingHistory;
    controls.append(more);
  }
  if (error) controls.append(el("p", "error", error));
}

// Prepends an older page, keeping the reading position.
export async function loadEarlier() {
  const held = shownConversation();
  if (!held || view.loadingHistory || !held.history?.hasMore) return;
  const mine = view;
  mine.loadingHistory = true;
  renderHistoryControls();
  const detail = $("detail");
  const height = detail.scrollHeight, top = detail.scrollTop;
  const revision = mine.historyRevision;
  try {
    const page = await api.history(held.id, held.history.before, held.epoch);
    if (view !== mine || revision !== mine.historyRevision) return;
    if (page.epoch !== held.epoch) throw Object.assign(new Error("Earlier messages expired."), { code: "history_expired" });
    const added = applyHistory(held, page);
    renderItems(held, added.map((id) => held.items.get(id)));
    mine.loadingHistory = false;
    renderHistoryControls();
    renderEarlier(held);
    detail.scrollTop = top + detail.scrollHeight - height;
  } catch (error) {
    if (view !== mine || revision !== mine.historyRevision) return;
    mine.loadingHistory = false;
    if (error.code === "history_expired") {
      held.history = null;
      renderHistoryControls("Earlier messages have expired from the server. Reopen this conversation to refresh.");
    } else renderHistoryControls(error.message);
    detail.scrollTop = top;
  }
}

function renderHeader(conversation) {
  const key = JSON.stringify(conversation);
  if (key === view.headerKey) return;
  const title = conversation.title || conversation.persona || "Conversation";
  const status = conversation.status || "idle";
  const full = Number.isFinite(conversation.context) ? Math.round(conversation.context) : null;
  const subtitle = el("span", "navigation-subtitle", el("i", "state-" + status),
    [statusLabel(status), conversation.persona || conversation.project].filter(Boolean).join(" · "));
  if (full !== null) {
    const context = el("span", full >= 80 ? "warning" : "", ` · ${full}%`);
    context.id = "context";
    context.title = "Context window used";
    subtitle.append(context);
  }
  const info = el("button", "navigation-info", el("span", "navigation-title", title), subtitle);
  info.setAttribute("aria-label", `${title}, ${statusLabel(status)}. Switch agent`);
  info.setAttribute("aria-haspopup", "dialog");
  info.onclick = showSwitcher;
  $("heading").replaceChildren(info);
  $("persona-profile").hidden = !conversation.persona;
  if (conversation.persona) {
    $("persona-profile").replaceChildren(personaAvatar(conversation.persona), el("h2", "", conversation.persona),
      conversation.description ? el("p", "", conversation.description) : "");
  }
  const more = $("session-menu");
  more.hidden = false;
  more.setAttribute("aria-label", "Conversation actions");
  more.onclick = sessionMenu;
  renderSlashCommands();
  renderLive(conversation);
  view.headerKey = key;
}

// The other live agents, to move between without going back to the list.
function showSwitcher() {
  const { all } = otherAgents(view.id);
  const sheet = openSheet("Switch to", { className: "tall switcher" });
  if (all.length) patch(sheet.body, switcherRows(all));
  else sheet.body.append(el("p", "empty", "No other agents are running."));
}

const destructive = ["stop", "restart", "close"];

function sessionMenu() {
  const conversation = shownConversation()?.conversation;
  if (!conversation || sessionBusy()) return;
  const id = view.id;
  const controls = conversation.controls || {};
  const settings = controls.settings || [];
  const here = (run) => () => { if (view?.id === id) run(); };
  const actions = [...(controls.steer && draft(id).text.trim() ? ["steer"] : []), ...(controls.actions || [])];
  // Settings first: they are what a running session is opened for.
  const items = [...actions.filter((action) => settings.some((item) => item.id === action)), ...actions.filter((action) => !settings.some((item) => item.id === action))]
    .map((action) => {
      const setting = settings.find((item) => item.id === action);
      if (!setting) return { text: actionLabels[action] || action, danger: destructive.includes(action), onClick: here(() => sessionAction(action, $("session-menu"))) };
      return { text: setting.label, value: settingValueName(setting), onClick: here(() => menu(setting.label, setting.choices.map((choice) => ({
        text: choice.name, checked: choice.value === setting.value,
        onClick: here(() => { if (choice.value !== setting.value) sessionAction(action, $("session-menu"), choice.value); }),
      })))) };
    });
  // What the dashboard offers for this agent, but for killing it where it can be closed.
  const node = nodeOfConversation(id);
  if (node) items.push(...nodeMenuItems({ ...node, commands: node.commands?.filter((command) => command.name !== "kill" || !actions.includes("close")) }));
  const details = el("dl", "conversation-info");
  for (const [label, value] of [["Project", conversation.project], ["Folder", conversation.folder], ["Provider", conversation.provider],
    ["Context", Number.isFinite(conversation.context) ? `${Math.round(conversation.context)}% used` : null]]) {
    if (value) details.append(el("dt", "", label), el("dd", "", value));
  }
  menu(conversation.title || conversation.persona || "Conversation", items, details);
}

// Answers in flight: feedback text by [conversation, choices] signature.
const permissionResponses = new Map();
const questionCards = new Map();
const writeKeys = new Map();

const keyFor = (signature) => writeKeys.get(signature) || remember(writeKeys, signature, randomKey(), 128);

// What happens now, under the feed: answers the agent waits for, its work, then queued prompts.
export function renderLive(conversation) {
  const bottom = atBottom();
  const parts = [];
  const id = conversation.id;
  const choices = conversation.choices || [];
  const activePermission = choices.length ? JSON.stringify([id, choices]) : null;
  for (const signature of permissionResponses.keys()) {
    if (JSON.parse(signature)[0] === id && signature !== activePermission) permissionResponses.delete(signature);
  }
  const add = (key, sig, make) => parts.push({ key, sig: JSON.stringify([id, sig]), make });
  if (conversation.queueError) {
    add("queue-error", conversation.queueError, () => {
      const retry = button("Retry delivery", "soft small", async () => {
        retry.disabled = true;
        try { await api.retry(id, keyFor(JSON.stringify(["retry", id, conversation.queueError]))); }
        catch (error) { toast(error.message, { error: true }); retry.disabled = false; }
      });
      return el("div", "item error", el("div", "", "Queued messages paused: " + conversation.queueError), retry);
    });
  }
  if (conversation.form?.answerable) add("form", conversation.form, () => questionForm(conversation));
  else if (choices.length) add("choices", [choices, conversation.brief], () => permissionCard(conversation, choices));
  else if (conversation.form || conversation.status === "waiting") {
    add("attention", [conversation.form?.message, conversation.brief], () => el("section", "card", el("h3", "", conversation.form ? "Answer in Emacs" : "Waiting for you"),
      el("p", "", conversation.form?.message || conversation.brief || "Reply below to continue."),
      conversation.form ? el("p", "", "This question can only be answered in Emacs.") : null));
  } else if (conversation.status === "working") {
    parts.push({ key: "working", sig: id, make: () => el("div", "working", spinner(), el("span")),
      update: (node) => { node.lastChild.textContent = conversation.brief || "Working…"; } });
  }
  for (const item of conversation.queue || []) add("queue:" + item.id, item, () => queuedPrompt(id, item));
  patch($("d-live"), parts);
  $("d-feed").classList.toggle("resting", conversation.status !== "working");
  syncCompose();
  if (bottom) scrollToBottom();
  else renderLatest();
}

function permissionCard(conversation, choices) {
  const id = conversation.id;
  const row = el("div", "choices");
  const feedback = el("div", "inline-feedback");
  feedback.setAttribute("role", "status");
  const signature = JSON.stringify([id, choices]);
  const previous = permissionResponses.get(signature);
  if (previous) { feedback.textContent = previous; row.dataset.pending = "true"; }
  for (const choice of choices) {
    const control = button(choice.label, choiceClass(choice, choices), async () => {
      if (row.dataset.pending) return;
      row.dataset.pending = "true";
      for (const other of row.children) other.disabled = true;
      feedback.textContent = "Sending…";
      remember(permissionResponses, signature, feedback.textContent, 64);
      try {
        await api.choose(id, choice.key, keyFor(JSON.stringify([signature, choice.key])));
        feedback.textContent = "Sent. Waiting for the agent…";
        if (permissionResponses.has(signature)) permissionResponses.set(signature, feedback.textContent);
      } catch (error) {
        feedback.textContent = "Not sent · " + error.message;
        permissionResponses.delete(signature);
        delete row.dataset.pending;
        for (const other of row.children) other.disabled = false;
      }
    });
    control.disabled = !!previous;
    row.append(control);
  }
  return el("section", "card", el("h3", "", "Permission needed"),
    el("p", "", conversation.brief || "The agent is waiting for your decision."), row, feedback);
}

// A question form keeps its card while asked, so live updates keep picks, text and focus.
function questionForm(conversation) {
  const form = conversation.form;
  const signature = JSON.stringify([conversation.id, form]);
  for (const key of questionCards.keys()) {
    if (JSON.parse(key)[0] === conversation.id && key !== signature) questionCards.delete(key);
  }
  if (questionCards.has(signature)) return questionCards.get(signature);
  const card = el("section", "card question-form");
  card.append(el("h3", "", "A question for you"));
  if (form.message) card.append(el("p", "question-description", form.message));
  const read = [];
  (form.fields || []).forEach((field, index) => {
    const set = el("fieldset");
    const name = `q-${index}-${field.key}`;
    set.append(el("legend", "", field.title + (field.required ? " *" : "")));
    if (field.description) set.append(el("p", "question-description", field.description));
    if (field.type === "single" || field.type === "multi") {
      const inputs = (field.options || []).map((option) => {
        const label = el("label", "option");
        const input = el("input");
        input.type = field.type === "single" ? "radio" : "checkbox";
        input.name = name;
        input.value = option.value;
        const text = el("span", "", option.title);
        if (option.description) text.append(el("small", "", option.description));
        label.append(input, text);
        set.append(label);
        return input;
      });
      read.push((values) => {
        const picked = inputs.filter((input) => input.checked).map((input) => input.value);
        values[field.key] = field.type === "single" ? (picked[0] || "") : picked;
      });
    } else if (field.type === "boolean") {
      const label = el("label", "option");
      const input = el("input");
      input.type = "checkbox";
      label.append(input, el("span", "", field.title));
      set.append(label);
      read.push((values) => { values[field.key] = input.checked; });
    } else if (field.type === "unsupported") {
      set.append(el("p", "question-description", "Answer this part in Emacs."));
    } else {
      const input = el(field.type === "text" ? "textarea" : "input");
      if (field.type !== "text") { input.type = "number"; if (field.type === "integer") input.step = "1"; }
      else input.rows = 2;
      input.setAttribute("aria-label", field.title);
      set.append(input);
      read.push((values) => {
        if (field.type === "text") values[field.key] = input.value;
        else if (input.value.trim() !== "") values[field.key] = Number(input.value);
      });
    }
    if (field.other) {
      const other = el("textarea");
      other.rows = 1;
      other.placeholder = field.type === "multi" ? "Other (added to your picks)" : "Other, or a note on your pick";
      other.setAttribute("aria-label", `${field.title}: other`);
      set.append(other);
      read.push((values) => { if (other.value) values[field.other] = other.value; });
    }
    card.append(set);
  });
  const actions = el("div", "form-actions");
  const submit = button("Submit", "solid", () => send("accept"));
  const decline = button("Decline", "soft", () => send("decline"));
  const feedback = el("div", "inline-feedback");
  feedback.setAttribute("role", "status");
  const send = async (action) => {
    const body = { action };
    if (action === "accept") { body.values = {}; read.forEach((fn) => fn(body.values)); }
    submit.disabled = decline.disabled = true;
    feedback.textContent = "Sending…";
    try {
      await api.answer(conversation.id, form.id, body, keyFor(JSON.stringify([signature, body])));
      feedback.textContent = "Sent. Waiting for the agent…";
    } catch (error) {
      feedback.textContent = "Not sent · " + error.message;
      submit.disabled = decline.disabled = false;
    }
  };
  actions.append(decline, submit);
  card.append(actions, feedback);
  remember(questionCards, signature, card, 16);
  return card;
}

function queuedPrompt(id, { id: queueId, text }) {
  const feedback = el("div", "inline-feedback");
  feedback.setAttribute("role", "status");
  const withdraw = async (edit) => {
    for (const control of node.querySelectorAll("button")) control.disabled = true;
    try {
      await api.withdraw(id, queueId, keyFor(JSON.stringify(["withdraw", id, queueId])));
      if (edit) {
        const target = draft(id);
        target.text = (target.text.trim() ? target.text + "\n\n" : "") + text;
        target.revision++;
        syncCompose();
        focusCompose(id);
      }
      node.remove();
    } catch (error) {
      feedback.textContent = (error.code === "already_sent" ? "Already sent · " : "Could not change queue · ") + error.message;
      for (const control of node.querySelectorAll("button")) control.disabled = false;
    }
  };
  const node = el("div", "item prompt queued", el("div", "bubble", text), el("div", "queued-actions", el("span", "", "Queued"),
    button("Edit", "quiet", () => withdraw(true)), button("Remove", "quiet", () => withdraw(false))), feedback);
  return node;
}

export function atBottom() {
  const detail = $("detail");
  return detail.scrollTop + detail.clientHeight >= detail.scrollHeight - 80;
}

export function scrollToBottom() {
  $("detail").scrollTop = $("detail").scrollHeight;
  pinned = true;
  renderLatest();
  markSeen();
}

let pinned = true, lastTop = 0;
function onScroll() {
  const top = $("detail").scrollTop;
  // Only scrolling up leaves the end: scroll anchoring also moves the page when an image arrives.
  if (atBottom()) pinned = true;
  else if (top < lastTop) pinned = false;
  lastTop = top;
  if (pinned) markSeen();
  renderLatest();
}

// The button back to the newest message; it says so when an answer is waiting there.
function renderLatest() {
  const conversation = shownConversation()?.conversation;
  $("latest").hidden = pinned || !view;
  const waiting = conversation && needsAnswer(conversation);
  $("latest").classList.toggle("needs", !!waiting);
  $("latest").querySelector("span").textContent = waiting ? "Answer needed" : "";
}

// Read positions of one conversation go at most this often while a reply streams; a held one goes on leaving or hiding.
const READ_INTERVAL = 2000;
let lastRead = { key: "", at: 0 }, heldRead = null, readTimer = null;

function sendRead({ key, id, through, epoch }) {
  clearTimeout(readTimer);
  readTimer = heldRead = null;
  if ((state.readSent.get(key) || 0) >= through) return;
  lastRead = { key, at: Date.now() };
  remember(state.readSent, key, through, 256);
  api.read(id, through, epoch).catch(() => {
    if (state.readSent.get(key) === through) state.readSent.delete(key);
  });
}

// Sends a read position held back by the interval now.
export function flushRead() {
  if (heldRead) sendRead(heldRead);
}

// Acknowledges what is shown, only while visible, at the latest message and fully drawn.
export function markSeen() {
  const held = shownConversation();
  if (!held || !view.ready || document.hidden || !atBottom() || view.loadingHistory || !view.presentedSeq) return;
  if ([...itemViews.get(view.id).values()].some((item) => item.timer)) return;
  const read = { key: `${held.epoch}:${held.id}`, id: held.id, through: view.presentedSeq, epoch: held.epoch };
  if (Math.max(state.readSent.get(read.key) || 0, held.conversation.readThrough || 0) >= read.through) return;
  const wait = lastRead.key === read.key ? lastRead.at + READ_INTERVAL - Date.now() : 0;
  if (wait <= 0) { sendRead(read); return; }
  if (heldRead && heldRead.key !== read.key) sendRead(heldRead);
  heldRead = read;
  readTimer ??= setTimeout(() => { if (heldRead) sendRead(heldRead); }, wait);
}

let fileAsked = false;

// Asks before downloading a file a reply links to, showing its size.
async function onFileLink(event) {
  const link = event.target.closest?.("a[data-file]");
  if (!link || !view) return;
  event.preventDefault();
  if (fileAsked) return;
  fileAsked = true;
  try {
    const file = await api.fileLink(view.id, link.dataset.file);
    if (!await confirmAction(`${file.name} · ${fileSize(file.size)}`, { title: "Download file?", label: "Download" })) return;
    const anchor = el("a");
    anchor.href = file.url;
    anchor.download = file.name;
    document.body.append(anchor);
    anchor.click();
    anchor.remove();
  } catch (error) {
    toast(error.message, { error: true });
  } finally {
    fileAsked = false;
  }
}

export function installConversation(liveStream) {
  live = liveStream;
  $("detail").addEventListener("scroll", onScroll, { passive: true });
  $("detail").addEventListener("click", onFileLink);
  // What is opened stays under the finger instead of being pushed up to keep the end in view.
  $("d-feed").addEventListener("click", (event) => {
    const toggle = event.target.closest("summary, .code-expand, .fold-toggle");
    if (!toggle) return;
    // A diff arrives after its row opened, so the height says nothing yet.
    const opening = toggle.matches("summary") && !toggle.parentElement.open;
    requestAnimationFrame(() => { pinned = !opening && atBottom(); renderLatest(); });
  });
  $("latest").onclick = scrollToBottom;
  // The keyboard and a growing composer shrink the feed; stay at its end when there.
  const observer = new ResizeObserver(() => { if (pinned && view?.ready) scrollToBottom(); });
  observer.observe($("detail"));
  // Images change the feed's height when they arrive.
  observer.observe($("d-feed"));
}
