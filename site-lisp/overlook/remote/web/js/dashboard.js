// The three tabs (agents, projects, usage) and the page of one project, persona or group.
import { api } from "js/api.js";
import { usageAnalytics } from "js/usage.js";
import { state, setDashboard, remember } from "js/state.js";
import { $, el, button, glyph, patch, menu, viewState, icon, personaAvatar, pressMenu, spinner } from "js/ui.js";
import { openConversation, openGroup, switchConversation, replaceRoute } from "js/router.js";
import { connected, connectionFailure, setEmacs } from "js/shell.js";
import { restartEmacs } from "js/emacs.js";
import { runCommand, startCommand, nodeMenu, nodeMenuItems, showDiff, choiceButtons, newAgentSheet, canStartAgent } from "js/commands.js";
import { Stale, expandNodes, findNodes, nodePath, nodeTitle, statusLabel, unit, stableProjects, isPersonaSection, sectionTab, TABS,
  dueLabel, resetLabel, personaStatus, agentEntries, agentBuckets, needsAnswer, changeGroups, todoEntries } from "js/model.js";

let live = null;
let generation = 0;
let pendingScroll = null;

const onDashboard = () => !state.route.conversation;

// Starts the dashboard page: held sections at once, a snapshot only when none are held, then the stream.
export function showDashboard() {
  const mine = ++generation;
  pendingScroll = state.dashboardScroll.get(state.route.node || "") || 0;
  if (state.dashboard.sections) {
    renderDashboard();
    live.subscribe();
    return;
  }
  renderTabs([]);
  $("heading").replaceChildren(el("h1", "", state.route.node ? "" : tabTitle()));
  $("dashboard-content").setAttribute("aria-busy", "true");
  patch($("dashboard-content"), [{ key: "loading", sig: "", make: () => viewState("Loading…", "", true) }]);
  loadSnapshot(mine);
}

export function leaveDashboard() { generation++; }

async function loadSnapshot(mine, retries = 0) {
  try {
    const snapshot = await api.dashboard();
    if (mine !== generation) return;
    connected();
    setEmacs(snapshot.emacs);
    setDashboard(snapshot.known, expandNodes(snapshot.sections, new Map()));
    renderDashboard();
    live.subscribe();
  } catch (error) {
    if (mine !== generation || connectionFailure(error)) return;
    setTimeout(() => { if (mine === generation) loadSnapshot(mine, retries + 1); }, Math.min(30000, 1000 * 2 ** Math.min(retries, 5)));
  }
}

// Takes a dashboard stream event; an unknown {same} hash asks for the whole dashboard again.
export function dashboardEvent(data) {
  let sections;
  try { sections = expandNodes(data.sections, state.dashboard.byHash); }
  catch (error) {
    if (!(error instanceof Stale)) throw error;
    state.dashboard = { known: "", sections: state.dashboard.sections, byHash: new Map() };
    live.subscribe();
    return;
  }
  setDashboard(data.known, sections);
  if (onDashboard()) renderDashboard();
}

export function saveDashboardScroll() {
  if (!$("dash").hidden) state.dashboardScroll.set(state.route.node || "", $("dash").scrollTop);
}

const currentTab = () => state.route.tab || TABS[0].id;
const tabTitle = () => TABS.find((tab) => tab.id === currentTab()).title;

export function renderDashboard() {
  const sections = state.dashboard.sections || [];
  const group = state.route.node;
  const needs = agentEntries(sections).filter(({ node }) => node.kind !== "saved" && needsAnswer(node));
  document.title = needs.length ? `(${needs.length}) Overlook` : "Overlook";
  const path = group ? nodePath(group, sections) : null;
  const selected = path?.at(-1);
  renderHeader(selected, sections);
  if (!group) renderTabs(needs);
  const entries = group
    ? selected ? groupPage(selected) : [note("gone", "This page is no longer available.")]
    : { agents: agentsTab, projects: projectsTab, usage: usageTab }[currentTab()](sections);
  // Keys carry the page, so one page never reuses another's rows.
  const page = group || currentTab();
  patch($("dashboard-content"), entries.map((entry) => ({ ...entry, key: page + ":" + entry.key })));
  if (pendingScroll !== null) {
    $("dash").scrollTop = pendingScroll;
    pendingScroll = null;
  }
}

function renderHeader(selected, sections) {
  const title = state.route.node ? (selected ? nodeTitle(selected) : "") : tabTitle();
  const held = $("heading").querySelector("h1");
  if (held && $("heading").children.length === 1) held.textContent = title;
  else $("heading").replaceChildren(el("h1", "", title));
  const more = $("session-menu");
  if (state.route.node) {
    more.hidden = !selected || !nodeMenuItems(selected).length;
    more.setAttribute("aria-label", "Actions for " + title);
    more.onclick = () => nodeMenu(selected);
    $("meters").hidden = true;
    return;
  }
  more.hidden = !state.connection.process?.canRestart;
  more.setAttribute("aria-label", "More");
  more.onclick = () => {
    const at = state.connection.lastSync;
    menu("Overlook", [{ text: "Restart Emacs", danger: true, onClick: restartEmacs }],
      at && el("p", "sheet-note", "Updated " + at.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })));
  };
  renderMeters(sections);
}

const numeric = (value) => typeof value === "number" && Number.isFinite(value);
const clamp = (value) => Math.min(100, Math.max(0, value));
const accountName = (node) => {
  const provider = node.provider || node.title || "Usage";
  return provider[0].toUpperCase() + provider.slice(1) + (node.account ? " · " + node.account : "");
};

// Each account's fullest window as a ring in the header; tapping them opens Usage.
function renderMeters(sections) {
  const accounts = findNodes(sections, (node) => node.kind === "usage").map((node) => ({ node,
    value: Math.max(-1, ...(node.windows || []).map((item) => numeric(item.value) ? clamp(item.value) : -1)) }))
    .filter(({ value }) => value >= 0).slice(0, 3);
  const meters = $("meters");
  meters.hidden = currentTab() === "usage" || !accounts.length;
  if (meters.hidden) return;
  meters.setAttribute("aria-label", "Usage: " + accounts.map(({ node, value }) => `${accountName(node)} ${Math.floor(value)}%`).join(", "));
  meters.onclick = () => selectTab("usage");
  patch(meters, accounts.map(({ node, value }) => ({ key: node.id, sig: `${node.provider}:${Math.floor(value)}`, make: () => {
    const ring = el("span", "meter" + (value >= 80 ? " warning" : ""), icon(node.provider || node.title));
    ring.style.setProperty("--value", value + "%");
    return ring;
  } })));
}

function renderTabs(needs) {
  patch($("tab-list"), TABS.map((tab) => {
    const count = tab.id === "agents" ? needs.length : 0;
    return { key: tab.id, sig: String(count), make: () => {
      const node = el("button", "tab", glyph(tab.id), el("span", "tab-label", tab.title), count ? el("span", "tab-badge", String(count)) : null);
      node.setAttribute("role", "tab");
      if (count) node.setAttribute("aria-label", `${tab.title}, ${count} waiting for you`);
      node.onclick = () => selectTab(tab.id);
      return node;
    }, update: (node) => node.setAttribute("aria-selected", String(tab.id === currentTab())) };
  }));
  $("new").hidden = !canStartAgent(state.dashboard.sections || []);
}

function selectTab(tab) {
  if (currentTab() === tab) { $("dash").scrollTo({ top: 0, behavior: "smooth" }); return; }
  state.route = { ...state.route, tab: tab === TABS[0].id ? null : tab };
  replaceRoute(state.route);
  renderDashboard();
  $("dash").scrollTop = 0;
}

const note = (key, text) => ({ key, sig: text, make: () => el("p", "empty", text) });

// A titled list of row entries. fold makes the title a disclosure, closed until opened; limit hides the rest behind a button.
function section(key, title, rows, { fold = false, limit = 0, action = null, className = "" } = {}) {
  const id = `${state.route.node || currentTab()}:${key}`;
  const open = !fold || !!state.disclosures.get(id);
  const all = !limit || rows.length <= limit + 1 || !!state.disclosures.get(id + ":all");
  const toggle = (name) => { remember(state.disclosures, name, !state.disclosures.get(name)); renderDashboard(); };
  return { key, sig: JSON.stringify([title, fold]), make: () => {
    const box = el("section", "section " + className);
    if (title) {
      box.append(fold ? el("h2", "", el("button", "fold", el("span", "", title), el("span", "count"), glyph("chevron")))
        : el("h2", "", el("span", "", title), el("span", "count")));
    }
    box.append(el("div", "rows"), el("button", "show-more"));
    return box;
  }, update: (box) => {
    const count = box.querySelector(".count");
    if (count) count.textContent = fold ? String(rows.length) : "";
    const folder = box.querySelector(".fold");
    if (folder) { folder.setAttribute("aria-expanded", String(open)); folder.onclick = () => toggle(id); }
    const head = box.querySelector(":scope > h2");
    head?.querySelector(".section-action")?.remove();
    if (action) head?.append(action());
    patch(box.querySelector(".rows"), open ? (all ? rows : rows.slice(0, limit)) : []);
    const more = box.querySelector(".show-more");
    more.hidden = !open || !limit || rows.length <= limit + 1;
    more.textContent = all ? "Show less" : `Show all ${rows.length}`;
    more.onclick = () => toggle(id + ":all");
  } };
}

const some = (...entries) => entries.filter(Boolean);
const filled = (key, title, rows, options) => rows.length ? section(key, title, rows, options) : null;

// ---- Agents

function agentsTab(sections) {
  const buckets = agentBuckets(agentEntries(sections));
  const row = (entry) => agentRow(entry);
  const personas = sections.filter(isPersonaSection).flatMap((item) => item.children).filter((node) => node.kind === "persona" || node.persona);
  const saved = buckets.saved.filter((entry) => !entry.persona);
  const entries = some(
    filled("needs", "Needs you", buckets.needs.map(row), { className: "needs" }),
    filled("working", "Working", buckets.working.map(row)),
    filled("fresh", "New replies", buckets.fresh.map(row)),
    filled("idle", "Idle", buckets.idle.map(row)),
    personas.length ? section("personas", "Personas", personas.map(personaChip), { className: "personas" }) : null,
    filled("saved", "Saved", saved.map(row), { fold: true }));
  if (!["needs", "working", "fresh", "idle"].some((name) => buckets[name].length)) {
    entries.unshift({ key: "empty", sig: "", make: () => viewState("No agents running", "Tap + to start one in a project.") });
  }
  return entries;
}

const singleLine = (text) => (text || "").replace(/\s+/g, " ").trim();

// The provider's mark in a ring that turns while working and is coloured by any other state worth seeing.
function agentMark(node) {
  const mark = el("span", "mark state-" + (node.status || "idle"), icon(node.provider || node.persona || "agent"));
  if (node.status === "working") mark.append(spinner());
  return mark;
}

function unreadBadge(count) {
  const badge = el("span", "unread", count > 99 ? "99+" : String(count));
  badge.setAttribute("aria-label", `${count} unread`);
  return badge;
}

// here leaves out the project or persona the page is already about; onOpen replaces opening the conversation.
export function agentRow(entry, { here = "", onOpen } = {}) {
  const { node, project, persona, branch } = entry;
  const place = [project, persona].filter((name) => name && name !== here).join(" · ")
    || (branch && !["main", "master", here].includes(branch) ? branch : "");
  const saved = node.kind === "saved";
  return { key: node.id, sig: JSON.stringify([node.hash, place, saved]), make: () => {
    const box = el("div", `row agent-row state-${node.status || "idle"}`);
    box.dataset.nodeId = node.id;
    const unread = Number(node.unreadCount) || 0;
    const brief = saved && node.subtitle === "Saved conversation" ? "" : singleLine(node.subtitle);
    const state = needsAnswer(node) ? statusLabel(node.status) : "";
    const row = el("button", "row-main", agentMark(node), el("span", "row-text",
      el("span", "row-title", nodeTitle(node)),
      el("span", "row-sub", state ? el("span", "row-state", state) : null, place ? el("span", "row-place", place) : null, brief ? el("span", "", brief) : null),
      node.note ? el("span", "row-note", node.note) : null), unread ? unreadBadge(unread) : null);
    const label = [nodeTitle(node), statusLabel(node.status), place, brief].filter(Boolean).join(", ");
    row.setAttribute("aria-label", unread ? `${label}, ${unread} unread` : label);
    row.onclick = () => {
      if (onOpen) { onOpen(node); return; }
      if (node.conversation) { openConversation(node.conversation); return; }
      const resume = node.commands?.find((command) => command.name === "resume");
      if (resume) startCommand(node, resume, row);
      else nodeMenu(node);
    };
    if (nodeMenuItems(node).length) pressMenu(row, () => nodeMenu(node));
    box.append(row);
    if (node.conversation && node.choices?.length && !onOpen) box.append(choiceButtons(node));
    return box;
  } };
}

// Other live agents while reading one conversation, for its title's switcher.
export function otherAgents(id) {
  const entries = agentEntries(state.dashboard.sections || []).filter(({ node }) => node.conversation && node.conversation !== id);
  const { needs, working, fresh, idle } = agentBuckets(entries);
  return { needs, all: [...needs, ...fresh, ...working, ...idle] };
}

export const switcherRows = (entries) => entries.map((entry) => agentRow(entry, { onOpen: (node) => switchConversation(node.conversation) }));

export const nodeOfConversation = (id) => findNodes(state.dashboard.sections || [], (node) => node.conversation === id)[0];

function personaChip(node) {
  const status = personaStatus(node);
  return { key: node.id, sig: node.hash, make: () => {
    const name = node.persona || nodeTitle(node);
    const chip = el("button", "persona-chip state-" + status, personaAvatar(name), el("span", "", name));
    chip.dataset.nodeId = node.id;
    chip.setAttribute("aria-label", `${name}, ${status === "idle" ? "available" : statusLabel(status).toLowerCase()}`);
    chip.onclick = () => {
      const conversations = findNodes([node], (item) => !!item.conversation);
      const start = node.commands?.find((command) => ["start", "new", "open"].includes(command.name));
      if (conversations.length === 1 && !start) openConversation(conversations[0].conversation);
      else if (conversations.length || node.children?.length) openGroup(node.id);
      else if (start) startCommand(node, start, chip);
      else nodeMenu(node);
    };
    if (node.commands?.length) pressMenu(chip, () => nodeMenu(node));
    return chip;
  } };
}

// ---- Projects

const commandButton = (node, command, className) => () => {
  const control = el("button", className, glyph("plus"));
  control.setAttribute("aria-label", `${command.label} to ${nodeTitle(node)}`);
  control.onclick = () => startCommand(node, command, control);
  return control;
};

function projectsTab(sections) {
  const mine = sections.filter((item) => sectionTab(item) === "projects");
  const entries = [];
  for (const item of mine) {
    const projects = stableProjects(item.children || []).filter((node) => node.kind === "project");
    if (!projects.length) continue;
    const active = projects.filter((node) => agentEntries([node]).some((entry) => entry.node.kind === "agent"));
    const rest = projects.filter((node) => !active.includes(node));
    if (active.length) entries.push(section(item.id + ":active", "Active", active.map(projectRow)));
    if (rest.length) entries.push(section(item.id + ":rest", active.length ? "Other projects" : "", rest.map(projectRow)));
    for (const shelf of item.children.filter((node) => node.kind !== "project")) {
      const shelved = stableProjects(findNodes(shelf.children, (node) => node.kind === "project"));
      entries.push(shelved.length ? section(shelf.id, titled(shelf), shelved.map(projectRow), { fold: true }) : section(shelf.id, "", [plainRow(shelf)]));
    }
  }
  // Everything else Emacs shows, such as the inbox and today's goal, first: it is short and changes daily.
  const others = mine.filter((item) => !findNodes([item], (node) => node.kind === "project").length).map((item) => {
    const add = item.commands?.find((command) => command.input) || item.commands?.[0];
    const todos = todoEntries(item.children);
    const rows = [...todos.map(todoRow), ...(item.children || []).filter((node) => !["todo", "tasks"].includes(node.kind)).map(plainRow)];
    return section(item.id, titled(item), rows.length ? rows : [note("none", "Nothing here.")],
      { limit: 4, action: add ? commandButton(item, add, "section-action") : null });
  });
  return entries.length || others.length ? [...others, ...entries] : [note("none", "No projects yet.")];
}

const titled = (node) => nodeTitle(node)[0].toUpperCase() + nodeTitle(node).slice(1);

function changeCount(added, removed) {
  if (!added && !removed) return null;
  return el("span", "changes", added ? el("span", "added", `+${added}`) : null, removed ? el("span", "removed", `−${removed}`) : null);
}

function projectRow(node) {
  return { key: node.id, sig: node.hash, make: () => {
    const box = el("div", "row project-row");
    box.dataset.nodeId = node.id;
    const agents = agentEntries([node]).filter((entry) => entry.node.kind === "agent").map((entry) => entry.node);
    const tasks = todoEntries(node.children).length;
    const files = findNodes(node.children, (child) => child.kind === "file");
    const sum = (key) => files.reduce((total, file) => total + (file[key] || 0), 0);
    const dots = agents.length ? el("span", "dots", ...agents.map((agent) => el("i", "state-" + (agent.status || "idle")))) : null;
    const row = el("button", "row-main", el("span", "row-text", el("span", "row-title", nodeTitle(node))),
      changeCount(sum("added"), sum("removed")), tasks ? el("span", "tasks", glyph("circle"), String(tasks)) : null, dots, glyph("chevron"));
    row.setAttribute("aria-label", [nodeTitle(node), ...agents.map((agent) => `${nodeTitle(agent)} ${statusLabel(agent.status)}`),
      tasks && unit(tasks, "task"), files.length && unit(files.length, "changed file")].filter(Boolean).join(", "));
    row.onclick = () => openGroup(node.id);
    if (node.commands?.length) pressMenu(row, () => nodeMenu(node));
    box.append(row);
    return box;
  } };
}

function todoRow({ node, depth }) {
  return { key: node.id, sig: node.hash + depth, make: () => {
    const box = el("div", "row todo-row");
    box.dataset.nodeId = node.id;
    box.style.setProperty("--depth", Math.min(depth, 3));
    const done = node.commands?.find((command) => command.name === "done");
    const mark = glyph(node.status === "waiting" ? "clock" : "circle");
    let check = el("span", "todo-check", mark);
    if (done) {
      check = el("button", "todo-check", mark);
      check.setAttribute("aria-label", "Complete: " + nodeTitle(node));
      check.onclick = () => runCommand(node, done, {}, check);
    }
    const others = nodeMenuItems(node).length > (done ? 1 : 0);
    const due = node.due ? dueLabel(node.due) : null;
    const text = el(others ? "button" : "div", "row-main", el("span", "row-text", el("span", "row-title", nodeTitle(node)),
      due ? el("span", "todo-due" + (due.overdue ? " overdue" : ""), due.label) : null));
    if (others) text.onclick = () => nodeMenu(node);
    box.append(check, text);
    return box;
  } };
}

// Any node without a design of its own: its text, opening whatever it has.
function plainRow(node) {
  return { key: node.id, sig: node.hash, make: () => {
    const box = el("div", "row");
    box.dataset.nodeId = node.id;
    const opens = node.children?.length > 0;
    const acts = opens || nodeMenuItems(node).length > 0;
    const row = el(acts ? "button" : "div", "row-main", el("span", "row-text", el("span", "row-title", nodeTitle(node)),
      node.subtitle ? el("span", "row-sub", el("span", "", node.subtitle)) : null), opens ? glyph("chevron") : null);
    if (acts) row.onclick = () => opens ? openGroup(node.id) : node.diff ? showDiff(node) : nodeMenu(node);
    if (opens && node.commands?.length) pressMenu(row, () => nodeMenu(node));
    box.append(row);
    return box;
  } };
}

// ---- One project, persona or group

function groupPage(selected) {
  const persona = selected.kind === "persona";
  const here = persona ? selected.persona || nodeTitle(selected) : nodeTitle(selected);
  const buckets = agentBuckets(agentEntries(selected.children));
  const agents = [...buckets.needs, ...buckets.working, ...buckets.fresh, ...buckets.idle];
  const row = (entry) => agentRow(entry, { here });
  const start = selected.commands?.find((command) => ["new-agent", "new", "start"].includes(command.name));
  const known = ["agent", "saved", "todo", "tasks", "repo", "folder", "file", "project"];
  const projects = stableProjects((selected.children || []).filter((node) => node.kind === "project"));
  const rest = (selected.children || []).filter((node) => !known.includes(node.kind) && !node.diff);
  const entries = some(
    persona && selected.description ? { key: "about", sig: selected.description, make: () => el("p", "about", selected.description) } : null,
    start ? { key: "start", sig: JSON.stringify(start), make: () => {
      const control = button("New conversation", "soft wide start", () => startCommand(selected, start, control));
      control.setAttribute("aria-label", "New conversation in " + nodeTitle(selected));
      return control;
    } } : null,
    filled("agents", "Agents", agents.map(row)),
    filled("saved", "Saved", buckets.saved.map(row), { fold: agents.length > 0 }),
    filled("todo", "To do", todoEntries(selected.children).map(todoRow), { limit: 6 }),
    ...changeGroups(selected).map(changeSection),
    filled("projects", "", projects.map(projectRow)),
    filled("rest", "", rest.map(plainRow)));
  return entries.some((entry) => !["about", "start"].includes(entry.key)) ? entries : [...entries, note("none", "Nothing here yet.")];
}

function changeSection({ node, files }) {
  const branch = node.branch && node.branch !== nodeTitle(node) ? ` · ${node.branch}` : "";
  const title = node.kind === "project" ? "Changes" : `${nodeTitle(node)}${branch}`;
  const actions = node.kind !== "project" && nodeMenuItems(node).length;
  return section("changes:" + node.id, title, files.map(fileRow), { limit: 8, className: "code", action: actions ? () => {
    const more = el("button", "section-action", glyph("more"));
    more.setAttribute("aria-label", "Actions for " + nodeTitle(node));
    more.onclick = () => nodeMenu(node);
    return more;
  } : null });
}

function fileRow({ node, folder }) {
  return { key: node.id, sig: node.hash, make: () => {
    const box = el("div", "row file-row");
    box.dataset.nodeId = node.id;
    const row = el(node.diff ? "button" : "div", "row-main", el("span", "row-text", el("span", "row-title", nodeTitle(node)),
      folder ? el("span", "row-sub", el("span", "", folder)) : null), changeCount(node.added, node.removed));
    if (node.diff) row.onclick = () => showDiff(node);
    if (node.commands?.length) pressMenu(row, () => nodeMenu(node));
    box.append(row);
    return box;
  } };
}

// ---- Usage

function usageTab(sections) {
  const accounts = sections.filter((item) => sectionTab(item) === "usage").flatMap((item) => findNodes([item], (node) => node.kind === "usage"));
  return some(filled("limits", "Limits", accounts.map(usageRow)),
    { key: "analytics", sig: "", make: usageAnalytics, update: usageAnalytics });
}

function usageRow(node) {
  const windows = (node.windows || []).map((item) => ({ ...item, left: item.reset ? resetLabel(item.reset) : "" }));
  return { key: node.id, sig: JSON.stringify([node.hash, windows.map((item) => item.left)]), make: () => {
    const name = accountName(node);
    const box = el("div", "row usage-row");
    box.dataset.nodeId = node.id;
    const row = el(node.commands?.length ? "button" : "div", "usage-content", icon(node.provider || node.title, name), el("span", "usage-windows",
      node.account ? el("span", "usage-account", node.account) : null,
      ...windows.map((item) => {
        const number = numeric(item.value);
        const line = el("span", "usage-window" + (number && item.value >= 80 ? " warning" : ""), el("span", "usage-label", item.label));
        const bar = el("span", number ? "usage-bar" : "");
        if (number) {
          bar.setAttribute("role", "progressbar");
          bar.setAttribute("aria-label", `${name} ${item.label} used`);
          bar.setAttribute("aria-valuemin", "0");
          bar.setAttribute("aria-valuemax", "100");
          bar.setAttribute("aria-valuenow", String(clamp(item.value)));
          bar.style.setProperty("--value", clamp(item.value) + "%");
        }
        line.append(bar, el("span", "usage-value", number ? `${Math.floor(item.value)}%` : String(item.value || "—")), el("span", "usage-reset", item.left));
        return line;
      })));
    if (node.commands?.length) row.onclick = () => nodeMenu(node);
    box.append(row);
    return box;
  } };
}

export function installDashboard(liveStream) {
  live = liveStream;
  $("new").onclick = () => newAgentSheet(state.dashboard.sections || []);
}
