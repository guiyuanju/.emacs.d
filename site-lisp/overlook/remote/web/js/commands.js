// Running what Emacs offers on a dashboard node: menus, forms, confirmations, permission answers and diffs.
import { api } from "js/api.js";
import { state, remember, draft } from "js/state.js";
import { el, button, toast, openSheet, menu, menuItem, confirmAction, actionFailure, spinner } from "js/ui.js";
import { diffPre } from "js/markdown.js";
import { openConversation } from "js/router.js";
import { findNodes, nodePath, nodeTitle, randomKey, appendDraft, agentEntries } from "js/model.js";

const formKey = (node, command) => JSON.stringify([node.id, command.name]);
const attempts = new Map();

// Runs a node command through its confirmation questions; true when it ran. The Idempotency-Key stays for one attempt.
export async function runCommand(node, command, args = {}, control = null) {
  const mine = state.generation;
  if (control?.disabled) return false;
  if (control) { control.disabled = true; control.setAttribute("aria-busy", "true"); }
  const attempt = JSON.stringify([node.id, command.name, args]);
  if (!attempts.has(attempt)) remember(attempts, attempt, randomKey(), 128);
  const key = attempts.get(attempt);
  const body = {};
  if (args.text !== undefined) body.text = args.text;
  if (args.option !== undefined) body.option = args.option;
  try {
    let result = await api.command(node.id, command.name, body, key);
    while (result?.outcome === "confirm") {
      if (mine !== state.generation) return false;
      if (!await confirmAction(result.question, { title: nodeTitle(node), label: command.label, danger: !!command.confirm })) {
        attempts.delete(attempt);
        return false;
      }
      if (mine !== state.generation) return false;
      body.confirmations = result.confirmations;
      body.confirmationToken = result.confirmationToken;
      result = await api.command(node.id, command.name, body, key);
    }
    attempts.delete(attempt);
    state.formDrafts.delete(formKey(node, command));
    if (result?.draft && result.conversation) {
      const target = draft(result.conversation);
      target.text = appendDraft(target.text, result.draft);
      target.revision++;
    }
    if (mine !== state.generation) return true;
    if (result?.conversation) openConversation(result.conversation);
    else toast(command.label + ": done");
    return true;
  } catch (error) {
    actionFailure(error, control);
    return false;
  } finally {
    if (control?.isConnected) { control.disabled = false; control.removeAttribute("aria-busy"); }
  }
}

// Starts command: at once, or through a sheet when it takes text or a choice.
export function startCommand(node, command, control, option) {
  if (command.input) openForm(node, command, option);
  else if (command.options && !command.options.includes(option)) openOptions(node, command);
  else return runCommand(node, command, command.options ? { option } : {}, control);
}

function openOptions(node, command) {
  const sheet = openSheet(command.label, { className: "menu" });
  sheet.body.append(el("div", "menu-list", ...command.options.map((option) => {
    const item = menuItem({ text: option }, async () => { if (await runCommand(node, command, { option }, item)) sheet.close(); });
    return item;
  })));
}

// One of options as a row of pills; pick(option) runs on every change.
export function pills(label, options, selected, pick) {
  const group = el("div", "pills");
  group.setAttribute("role", "radiogroup");
  group.setAttribute("aria-label", label);
  for (const option of options) {
    const pill = button(option, "pill", () => {
      for (const other of group.children) other.setAttribute("aria-checked", String(other === pill));
      pick(option);
    });
    pill.setAttribute("role", "radio");
    pill.setAttribute("aria-checked", String(option === selected));
    group.append(pill);
  }
  return group;
}

// Text typed into the sheet is kept until the command succeeds.
function openForm(node, command, option) {
  const held = state.formDrafts.get(formKey(node, command)) || { text: "" };
  if (command.options) {
    if (command.options.includes(option)) held.option = option;
    else if (!command.options.includes(held.option)) held.option = command.options[0];
  }
  remember(state.formDrafts, formKey(node, command), held, 128);
  const sheet = openSheet(command.label);
  const text = el("textarea");
  text.placeholder = command.input;
  text.rows = 4;
  text.value = held.text;
  text.setAttribute("aria-label", command.input);
  text.oninput = () => { held.text = text.value; };
  const submit = button(command.label, "solid wide", async () => {
    if (await runCommand(node, command, { text: held.text, option: held.option }, submit)) sheet.close();
  });
  sheet.body.append(el("p", "sheet-context", nodeTitle(node)), text);
  if (command.options?.length > 1) sheet.body.append(pills("Choose " + command.label, command.options, held.option, (value) => { held.option = value; }));
  sheet.body.append(submit);
  text.focus({ preventScroll: true });
}

export function nodeMenuItems(node) {
  const items = (node.commands || []).map((command) => ({ text: command.label, danger: !!command.confirm, onClick: () => startCommand(node, command) }));
  if (node.diff) items.unshift({ text: "View changes", onClick: () => showDiff(node) });
  return items;
}

export function nodeMenu(node) {
  const items = nodeMenuItems(node);
  if (items.length) menu(nodeTitle(node), items);
}

export async function showDiff(node) {
  const sheet = openSheet(nodeTitle(node), { className: "tall" });
  sheet.body.append(el("div", "view-state", spinner()));
  try {
    const { diff } = await api.diff(node.id);
    if (sheet.open) sheet.body.replaceChildren(diff ? diffPre(diff) : el("p", "empty", "No changes"));
  } catch (error) {
    sheet.close();
    toast(error.message, { error: true });
  }
}

const choicePending = new Map();

// Permission answers offered on an agent row.
export function choiceButtons(node) {
  const signature = JSON.stringify([node.conversation, node.choices]);
  const row = el("div", "choices");
  row.append(...node.choices.map((choice) => {
    const control = button(choice.label, choiceClass(choice, node.choices), async () => {
      if (choicePending.has(signature)) return;
      remember(choicePending, signature, randomKey(), 64);
      for (const other of row.children) other.disabled = true;
      control.setAttribute("aria-busy", "true");
      try { await api.choose(node.conversation, choice.key, choicePending.get(signature)); }
      catch (error) {
        choicePending.delete(signature);
        toast(error.message, { error: true });
        for (const other of row.children) other.disabled = false;
        control.removeAttribute("aria-busy");
      }
    });
    control.disabled = choicePending.has(signature);
    return control;
  }));
  return row;
}

// The first choice stands out unless it is a refusal.
export function choiceClass(choice, choices) {
  return choice === choices[0] && !/reject|deny|^no\b/i.test(choice.label) ? "solid" : "soft";
}

const ENGINE_KEY = "overlook-engine";
const newCommand = (node) => node.commands?.find((item) => ["new-agent", "new"].includes(item.name));

export function canStartAgent(sections) {
  return findNodes(sections, (node) => node.kind === "project" && !!newCommand(node)).length > 0;
}

// Starts an agent: pick the engine (the last one stays picked), then tap the project. Projects with agents come first.
export function newAgentSheet(sections) {
  const projects = findNodes(sections, (node) => node.kind === "project" && !!newCommand(node)).map((node) => {
    const group = nodePath(node.id, sections)?.at(-2);
    const shelved = group?.kind === "group" && nodePath(group.id, sections).length > 1;
    return { node, shelf: shelved ? nodeTitle(group) : "", live: !shelved && agentEntries([node]).some((entry) => entry.node.kind === "agent") };
  });
  const rank = (project) => project.live ? 0 : project.shelf ? 2 : 1;
  projects.sort((a, b) => rank(a) - rank(b));
  const engines = [...new Set(projects.flatMap(({ node }) => newCommand(node).options || []))];
  let engine = engines.includes(localStorage.getItem(ENGINE_KEY)) ? localStorage.getItem(ENGINE_KEY) : engines[0];
  const sheet = openSheet("New agent", { className: "tall menu" });
  if (engines.length > 1) {
    sheet.body.append(pills("Engine", engines, engine, (value) => { engine = value; localStorage.setItem(ENGINE_KEY, value); }));
  }
  const list = el("div", "menu-list", ...projects.map(({ node, shelf }) => {
    const item = menuItem({ text: nodeTitle(node), value: shelf }, async () => {
      const command = newCommand(node);
      if (command.input || (command.options && !command.options.includes(engine))) { sheet.close(); startCommand(node, command, null, engine); }
      else if (await runCommand(node, command, command.options ? { option: engine } : {}, item)) sheet.close();
    });
    item.setAttribute("aria-label", nodeTitle(node) + (shelf ? `, ${shelf}` : ""));
    return item;
  }));
  sheet.body.append(list);
}
