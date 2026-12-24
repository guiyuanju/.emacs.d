// End-to-end page tests in emulated phones against the fake daemon (server.mjs).
import nodeTest, { before, after } from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { start, TOKEN } from "./server.mjs";

const require = createRequire(import.meta.url);
const { launch, unavailable } = require("./browser.cjs");
const skip = unavailable();
const test = (name, fn) => nodeTest(name, { skip: skip ?? false }, fn);
const shots = process.env.OVERLOOK_SCREENSHOTS || path.join(os.tmpdir(), "overlook-webtest");
const ALPHA = "conversation-06f8144e9a2601385f737f5cb6540bf9f5df039c802afaa355a3296461e4b160";
const SCOUT = "conversation-349c8502002011158b3153878ac92b09a436c595bccf86abb64a4b8c49b85d65";
const PNG = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a7X8AAAAASUVORK5CYII=", "base64");

let browser, devices;
before(async () => { if (!skip) ({ browser, devices } = await launch()); });
after(async () => { await browser?.close(); });

// A fresh fake daemon and page in an emulated device; problems collects page errors and CSP violations.
async function open(t, { device = "iPhone 13", theme = "light", route = "", token = TOKEN, reducedMotion = "no-preference" } = {}) {
  const server = await start(0, { coalesceMs: 40 });
  const context = await browser.newContext({ ...devices[device], colorScheme: theme, reducedMotion });
  await context.grantPermissions(["clipboard-read", "clipboard-write"], { origin: server.url.replace(/\/overlook\/$/, "") });
  const page = await context.newPage();
  page.setDefaultTimeout(8000);
  const problems = [];
  page.on("pageerror", (error) => problems.push("pageerror: " + error.message));
  page.on("console", (message) => { if (message.type() === "error" && !message.text().startsWith("Failed to load resource")) problems.push("console: " + message.text()); });
  await page.addInitScript(() => document.addEventListener("securitypolicyviolation",
    (event) => console.error(`CSP ${event.violatedDirective} ${event.blockedURI}`)));
  const base = server.url.replace(/\/overlook\/$/, "");
  const ctl = async (name, body = {}) => (await fetch(base + "/__test/" + name, { method: "POST", body: JSON.stringify(body) })).json();
  const log = async () => (await fetch(base + "/__test/log")).json();
  t.after(async () => { await context.close(); await server.close(); });
  await page.goto(server.url + route + (token ? "#" + token : ""));
  const settled = () => page.waitForFunction(() => !document.documentElement.dataset.nav);
  const shot = (name) => page.screenshot({ path: `${shots}/${device.replaceAll(" ", "-")}-${theme}-${name}.png` });
  return { page, server, ctl, log, problems, settled, shot, device: devices[device] };
}

// A closing sheet still covers the tab bar while it slides away.
async function showTab(page, name) {
  await page.locator("dialog").waitFor({ state: "detached" });
  await page.locator("#tabs .tab").filter({ has: page.getByText(name, { exact: true }) }).click();
}

const textEvent = (conversation, text, type = "text", extra = {}) => ({ method: "agent.event",
  params: { conversation, at: new Date().toISOString(), type, text, ...extra } });

test("sending echoes show progress, failure and retry without duplicates", async (t) => {
  const { page, settled, problems } = await open(t, { route: "?conversation=" + ALPHA });
  await settled();
  await page.locator("#d-feed .item").first().waitFor();
  let respond;
  let requestReady;
  let requested = new Promise((resolve) => { requestReady = resolve; });
  await page.route("**/prompts", (route) => new Promise((resolve) => {
    respond = async (status, body) => {
      await route.fulfill({ status, contentType: "application/json", body: JSON.stringify(body) });
      resolve();
    };
    requestReady();
  }));
  await page.locator("#text").fill("Echo while the request is still pending");
  await page.locator("#send").click();
  const echo = page.locator("#d-feed .local-echo");
  await echo.locator(".delivery-status .spinner").waitFor();
  await page.locator("#send .spinner").waitFor();
  await echo.getByText("Sending…", { exact: true }).waitFor();
  await requested;
  await respond(503, { detail: "Connection unavailable" });
  await echo.getByText("Send failed · Connection unavailable", { exact: true }).waitFor();
  assert.equal(await echo.locator(".spinner").count(), 0);
  requested = new Promise((resolve) => { requestReady = resolve; });
  await page.getByRole("button", { name: "Retry send", exact: true }).click();
  await echo.locator(".spinner").waitFor();
  assert.equal(await echo.count(), 1);
  await requested;
  await respond(200, { delivery: "sent" });
  await echo.locator(".delivery-status").waitFor({ state: "detached" });
  assert.equal(await page.locator("#send .spinner").isVisible(), false);
  assert.equal(await page.locator(".toast").count(), 0);
  assert.equal(await echo.count(), 1);
  assert.deepEqual(problems, []);
});

test("reopening a cached conversation refreshes completion before subscribing", async (t) => {
  const { page, ctl, settled, problems } = await open(t);
  await page.locator("#dashboard-content .agent-row").first().waitFor();
  await page.evaluate(async (id) => (await import("js/router.js")).openConversation(id), ALPHA);
  await page.locator("#d-feed .item").first().waitFor();
  const snapshot = await (await fetch(page.url().split("?")[0] + "api/conversations/" + ALPHA,
    { headers: { Authorization: "Bearer " + TOKEN } })).json();
  const conversation = { ...snapshot.conversation, status: "working", choices: [], form: null };
  await ctl("message", { method: "conversation.set", params: { conversation } });
  await page.locator("#d-live .working").waitFor();
  await page.locator("#back").click();
  await settled();
  await page.locator("#dashboard-content .agent-row").first().waitFor();
  await ctl("message", { method: "conversation.set", params: { conversation: { ...conversation, status: "idle" } } });
  await ctl("message", textEvent(ALPHA, "Finished while the conversation was closed"));
  // Hold the detail stream so only the entry snapshot can refresh the cached page.
  await page.route("**/api/stream?*", (route) => new URL(route.request().url()).searchParams.has("conversation")
    ? route.fulfill({ status: 200, contentType: "text/event-stream", body: ": waiting\n\n" }) : route.continue());
  await page.goForward();
  await settled();
  await page.locator("#d-feed .markdown").filter({ hasText: "Finished while the conversation was closed" }).waitFor();
  assert.equal(await page.locator("#d-live .working").count(), 0);
  assert.deepEqual(problems, []);
});

test("sent messages appear before stream events and merge with their prompt", async (t) => {
  const { page, ctl, settled, problems } = await open(t, { route: "?conversation=" + ALPHA });
  await settled();
  await page.locator("#d-feed .item").first().waitFor();
  await page.route("**/prompts", (route) => route.fulfill({
    status: 200, contentType: "application/json", headers: { "X-Overlook-Protocol": "1" },
    body: JSON.stringify({ delivery: "sent" }),
  }));
  const text = "Show this before the agent replies";
  await page.locator("#text").fill(text);
  await page.locator("#send").click();
  await page.locator("#d-feed .local-echo").filter({ hasText: text }).waitFor();
  await page.waitForFunction(() => document.getElementById("text").value === "");
  assert.equal(await page.locator("#text").inputValue(), "");
  await page.locator("#text").fill(text);
  await page.locator("#send").click();
  await page.waitForFunction(() => document.querySelectorAll("#d-feed .local-echo").length === 2);
  await ctl("message", textEvent(ALPHA, text, "prompt"));
  await page.waitForFunction(() => document.querySelectorAll("#d-feed .local-echo").length === 1);
  await ctl("message", textEvent(ALPHA, "Still working"));
  await page.locator("#d-feed .markdown").filter({ hasText: "Still working" }).waitFor();
  assert.equal(await page.locator("#d-feed .local-echo").count(), 1);
  await ctl("message", textEvent(ALPHA, text, "prompt"));
  await page.locator("#d-feed .local-echo").waitFor({ state: "detached" });
  assert.equal(await page.locator("#d-feed > .prompt").filter({ hasText: text }).count(), 2);
  assert.deepEqual(problems, []);
});

for (const [device, theme] of [["iPhone 13", "light"], ["iPhone 13", "dark"], ["iPhone SE", "light"], ["Pixel 5", "dark"]]) {
  test(`dashboard layout on ${device} ${theme}`, async (t) => {
    const { page, problems, shot, device: spec } = await open(t, { device, theme });
    await page.locator("#dashboard-content .agent-row").first().waitFor();
    const titles = () => page.locator("#dashboard-content > .section > h2").evaluateAll((nodes) => nodes.map((node) => node.querySelector("span").textContent));
    assert.deepEqual(await titles(), ["Needs you", "New replies", "Personas", "Saved"]);
    assert.deepEqual(await page.locator("#tabs .tab-label").allTextContents(), ["Agents", "Projects", "Usage"]);
    assert.equal(await page.locator("#heading h1").innerText(), "Agents");
    assert.equal(await page.getByRole("button", { name: "New agent", exact: true }).count(), 1);
    const bar = await page.locator("#tabs").boundingBox();
    assert(Math.abs(bar.y + bar.height - spec.viewport.height) < 1, "the tab bar sits at the bottom");
    assert.match(await page.locator(".needs .row-sub").first().innerText(), /overlook/);
    const ids = await page.locator(".agent-row").evaluateAll((rows) => rows.map((row) => row.dataset.nodeId));
    assert(ids.length >= 2);
    assert.equal(new Set(ids).size, ids.length);
    const ink = await page.locator("body").evaluate((node) => getComputedStyle(node).color);
    assert.equal(ink, theme === "dark" ? "rgb(237, 235, 230)" : "rgb(27, 26, 24)");
    assert.equal(await page.locator(".persona-chip").count(), 2);
    assert.match(await page.locator(".persona-chip").first().getAttribute("aria-label"), /completed/);
    assert.match(await page.locator(".persona-chip").nth(1).getAttribute("aria-label"), /not started/);
    await page.getByRole("button", { name: /^Saved/ }).click();
    assert(await page.locator(".agent-row.state-saved").count() > 0);
    assert.match(await page.locator("#meters").getAttribute("aria-label"), /Claude 81%/);
    const small = await page.locator("button:visible").evaluateAll((nodes) => nodes.map((node) => [node.getAttribute("aria-label") || node.textContent, node.getBoundingClientRect().height]).filter(([, height]) => height < 40));
    assert.deepEqual(small, [], "every target is tall enough to tap");
    await shot("agents");
    await page.locator("#meters").click();
    assert.equal(await page.locator("#heading h1").innerText(), "Usage");
    const bars = page.locator(".usage-window .usage-bar");
    assert.equal(await bars.count(), 6);
    assert.equal(await bars.first().getAttribute("aria-valuenow"), "42.5");
    assert.equal(await page.locator(".usage-window.warning").count(), 1);
    assert.equal(await page.getByText("2h 10m", { exact: true }).count(), 1);
    const boxes = await bars.evaluateAll((els) => els.map((node) => node.getBoundingClientRect().toJSON()));
    assert(boxes.every((box) => box.left === boxes[0].left && box.right < spec.viewport.width), "bars line up across accounts");
    await showTab(page, "Projects");
    assert.equal(new URL(page.url()).searchParams.get("tab"), "projects");
    assert.equal(await page.locator("#dashboard-content .usage-row").count(), 0);
    assert.equal(await page.locator("#dashboard-content").getByText("overlook", { exact: true }).count(), 1);
    assert(await page.evaluate(() => document.body.scrollWidth <= innerWidth));
    await shot("dashboard");
    assert.deepEqual(problems, []);
  });
}

test("dashboard menus, attention, project pages, commands and diffs", async (t) => {
  const { page, log, problems, settled, shot } = await open(t);
  await page.locator("#dashboard-content .agent-row").first().waitFor();
  assert.equal(await page.title(), "(1) Overlook", "the title counts rows waiting for a choice");
  await showTab(page, "Usage");
  await page.locator(".usage-row button").first().click();
  await page.locator(".menu .menu-item").getByText("Use for new agents", { exact: true }).waitFor();
  await page.getByRole("button", { name: "Close sheet", exact: true }).click();
  await showTab(page, "Agents");
  await page.locator(".persona-chip").first().dispatchEvent("contextmenu");
  await page.locator(".menu .menu-item").getByText("New conversation", { exact: true }).waitFor();
  await page.keyboard.press("Escape");
  await page.locator("dialog").waitFor({ state: "detached" });
  assert.equal(await page.locator("#tabs .tab-badge").innerText(), "1");
  assert.equal(await page.locator(".needs .choices button").count(), 4);

  await showTab(page, "Projects");
  await page.locator("#dashboard-content").getByText("overlook", { exact: true }).click();
  await settled();
  await page.getByRole("heading", { name: "Agents", exact: true }).waitFor();
  assert.match(page.url(), /\?node=[0-9a-f]{16}&tab=projects#test-token$/);
  assert(Number(await page.locator(".agent-row .unread").first().innerText()) > 0);
  await shot("project");
  assert.equal(await page.locator(".todo-check").count(), 3, "tasks show without opening their group");
  const today = new Date().toLocaleDateString("sv");
  assert.equal(await page.locator(".todo-due.overdue").count(), ["2026-11-13", "2026-11-10"].filter((due) => due < today).length);
  await page.getByRole("button", { name: "Complete: Measure bytes vs. the old server", exact: true }).click();
  await page.locator(".toast").getByText("Done: done").waitFor();
  const done = (await log()).find((entry) => entry.path.endsWith("/commands/done"));
  assert.match(done.key, /^[0-9a-f]{32}$/);
  assert.equal(done.protocol, "3");

  await page.locator("#session-menu").click();
  await page.locator(".menu-item").filter({ hasText: "New conversation" }).click();
  const form = page.locator(".sheet").filter({ has: page.locator("textarea") });
  await form.locator("textarea").fill("Port the page");
  await form.getByRole("radio", { name: "codex", exact: true }).click();
  await form.getByRole("button", { name: "Close sheet", exact: true }).click();
  await page.locator("dialog").waitFor({ state: "detached" });
  await page.getByRole("button", { name: "New conversation in overlook", exact: true }).click();
  assert.equal(await form.locator("textarea").inputValue(), "Port the page");
  assert.equal(await form.getByRole("radio", { name: "codex", exact: true }).getAttribute("aria-checked"), "true");
  await form.getByRole("button", { name: "Close sheet", exact: true }).click();
  await page.locator("dialog").waitFor({ state: "detached" });

  const closeProject = async () => {
    await page.locator("#session-menu").click();
    await page.locator(".menu-item").filter({ hasText: "Close project" }).click();
    await page.locator(".alert").getByText("Close project overlook? Its agents keep running.").waitFor();
  };
  await closeProject();
  await page.locator(".alert").getByRole("button", { name: "Cancel", exact: true }).click();
  await page.locator("dialog").waitFor({ state: "detached" });
  await closeProject();
  await page.locator(".alert").getByRole("button", { name: "Close project", exact: true }).click();
  await page.locator(".toast").getByText("Close project: done").waitFor();
  const closes = (await log()).filter((entry) => entry.path.endsWith("/commands/close"));
  assert.equal(closes.length, 3);
  assert.notEqual(closes[0].key, closes[1].key, "a cancelled attempt is forgotten");
  assert.equal(closes[1].key, closes[2].key, "confirmation re-sends with the same key");
  assert.deepEqual(closes[2].body.confirmations, ["Close project overlook? Its agents keep running."]);
  assert.match(closes[2].body.confirmationToken, /^token-/);

  await page.locator(".file-row").getByText("README.md", { exact: true }).click();
  await page.locator(".sheet pre.diff .add").first().waitFor();
  assert.match(await page.locator(".sheet pre.diff").innerText(), /overlook-remoted/);
  await page.getByRole("button", { name: "Close sheet", exact: true }).click();
  await page.locator("dialog").waitFor({ state: "detached" });
  await page.getByRole("button", { name: "New conversation in overlook", exact: true }).click();
  await form.getByRole("button", { name: "New conversation", exact: true }).click();
  await page.waitForURL((url) => url.searchParams.get("agent") === ALPHA);
  await page.locator("#d-feed .markdown").first().waitFor();
  const created = (await log()).find((entry) => entry.path.endsWith("/commands/new"));
  assert.deepEqual(created.body, { text: "Port the page", option: "codex" });
  assert.deepEqual(problems, []);
});

test("live updates keep the rows they do not change, and other agents show behind a conversation", async (t) => {
  const { page, ctl, server, problems, settled } = await open(t);
  const row = page.locator(".agent-row").filter({ hasText: "Brotli vs gzip" });
  await row.waitFor();
  await row.evaluate((node) => { node.kept = true; });
  await ctl("message", textEvent(ALPHA, "", "end"));
  await ctl("message", textEvent(ALPHA, "Something new"));
  await page.waitForFunction(() => document.querySelector(".needs .unread")?.textContent === "5");
  assert.equal(await row.evaluate((node) => node.kept), true);
  await row.locator("button").first().click();
  await settled();
  await page.locator("#d-feed .markdown").first().waitFor();
  assert.equal(await page.locator("#back-badge").innerText(), "1");
  await page.locator("#heading .navigation-info").click();
  await page.locator(".switcher .agent-row button").filter({ hasText: "Rewrite remote" }).click();
  await page.waitForURL((url) => url.searchParams.get("agent") === ALPHA);
  await page.locator("#back-badge").waitFor({ state: "hidden" });
  await page.locator("#back").click();
  await settled();
  assert.equal(new URL(page.url()).search, "", "Back leads to the list, not the previous conversation");
  await ctl("message", { method: "dashboard.set", params: { sections: server.daemon.fx.sync.dashboard.slice(0, 1) } });
  await page.getByText("No agents running").waitFor();
  assert.deepEqual(problems, []);
});

test("New agent picks an engine and a project, then runs its command", async (t) => {
  const { page, log, problems } = await open(t);
  await page.locator("#dashboard-content .agent-row").first().waitFor();
  await page.getByRole("button", { name: "New agent", exact: true }).click();
  await page.getByRole("radio", { name: "codex", exact: true }).click();
  await page.locator(".sheet").getByRole("button", { name: "overlook", exact: true }).click();
  const sheet = page.locator(".sheet").filter({ has: page.locator("textarea") });
  await sheet.locator("textarea").fill("Split the dashboard");
  assert.equal(await sheet.getByRole("radio", { name: "codex", exact: true }).getAttribute("aria-checked"), "true", "the picked engine carries over");
  await sheet.getByRole("button", { name: "New conversation", exact: true }).click();
  await page.waitForURL((url) => url.searchParams.get("agent") === ALPHA);
  const created = (await log()).find((entry) => entry.path.endsWith("/commands/new"));
  assert.deepEqual(created.body, { text: "Split the dashboard", option: "codex" });
  assert.deepEqual(problems, []);
});

test("conversation reading: feed, folding, copy, tools, images, info, history and read position", async (t) => {
  const { page, ctl, log, problems, settled, shot, server } = await open(t, { route: "?agent=" + ALPHA });
  await page.locator("#d-feed .markdown").first().waitFor();
  await settled();
  assert.equal(await page.locator("#heading .navigation-title").innerText(), "Rewrite remote as a Go daemon");
  assert.equal(await page.locator("#heading .navigation-subtitle").innerText(), "Needs attention · overlook · 64%");
  assert(await page.locator("#d-feed .message-time").count() > 2);
  assert.equal(await page.locator("#d-feed .tool.failed").count(), 1);
  assert.equal(await page.locator("#d-feed .end").count(), 1);
  await page.waitForFunction(() => document.querySelectorAll("#d-feed img[src^='blob:']").length >= 2);
  // A taller image arriving above keeps the page at its end.
  await page.locator("#d-feed img").first().evaluate((img) => { img.style.height = "200px"; });
  await page.waitForFunction(() => { const d = document.getElementById("detail"); return document.getElementById("latest").hidden && d.scrollTop + d.clientHeight >= d.scrollHeight - 2; });
  // What is opened at the end stays under the finger, and closing it follows the end again.
  const phone = page.viewportSize();
  const below = await page.evaluate(() => document.getElementById("detail").scrollHeight - document.getElementById("detail").scrollTop
    - [...document.querySelectorAll("#d-feed summary")].at(-1).getBoundingClientRect().top);
  await page.setViewportSize({ width: phone.width, height: Math.max(phone.height, Math.round(below) + 400) });
  await page.waitForFunction(() => { const d = document.getElementById("detail"); return [...document.querySelectorAll("#d-feed summary")].at(-1).getBoundingClientRect().top > 60 && d.scrollTop > 0 && d.scrollTop + d.clientHeight >= d.scrollHeight - 2; });
  const tapped = await page.evaluate(async () => {
    const detail = document.getElementById("detail"), box = detail.getBoundingClientRect();
    const summary = [...document.querySelectorAll("#d-feed summary")].find((node) => {
      const { top, bottom } = node.getBoundingClientRect();
      return bottom > top && top >= box.top && bottom <= box.bottom && !node.parentElement.open;
    });
    const settle = () => new Promise((resolve) => setTimeout(resolve, 200));
    // Chrome keeps the scroll anchor of the smaller viewport until the next scroll.
    detail.scrollTop -= 100; await settle();
    detail.scrollTop = detail.scrollHeight; await settle();
    const top = summary.getBoundingClientRect().top, height = detail.scrollHeight;
    summary.click(); await settle();
    const opened = [detail.scrollHeight > height, Math.round(summary.getBoundingClientRect().top - top)];
    summary.click(); await settle();
    return [...opened, document.getElementById("latest").hidden];
  });
  assert.deepEqual(tapped, [true, 0, true]);
  await page.setViewportSize(phone);
  await page.locator("#d-feed .tool details summary").first().click();
  await page.locator("#d-feed pre.diff .add").first().waitFor();
  await page.locator("#d-feed .code-copy").first().click();
  await page.locator("#d-feed").getByRole("button", { name: "Copied", exact: true }).waitFor();
  assert.match(await page.evaluate(() => navigator.clipboard.readText()), /type Store struct/);

  await page.locator("#d-feed .markdown img").first().click();
  await page.locator(".viewer img").first().waitFor();
  await page.getByRole("button", { name: "Close image", exact: true }).click();
  await page.locator(".viewer").waitFor({ state: "detached" });

  await page.locator("#session-menu").click();
  await page.locator(".conversation-info").waitFor();
  assert.match(await page.locator(".conversation-info").innerText(), /64% used/);
  assert.match(await page.locator(".conversation-info").innerText(), /overlook-remote-go/);
  await page.getByRole("button", { name: "Close sheet", exact: true }).click();
  await page.locator("dialog").waitFor({ state: "detached" });

  await ctl("message", textEvent(ALPHA, "", "end"));
  await ctl("message", textEvent(ALPHA, "Files: [report](docs/report.pdf#L2), [gone](file:///tmp/missing.txt) and [site](https://example.com)."));
  await ctl("message", textEvent(ALPHA, "", "end"));
  const files = page.locator("#d-feed .markdown").filter({ hasText: "Files:" });
  await files.waitFor();
  assert.equal(await files.locator("a[href^='https:']").getAttribute("target"), "_blank");
  await page.context().route("https://example.com/", (route) => route.fulfill({ contentType: "text/html", body: "External website" }));
  const conversationURL = page.url();
  const popupOpened = page.waitForEvent("popup");
  await files.getByText("site", { exact: true }).click();
  const popup = await popupOpened;
  await popup.waitForLoadState();
  assert.equal(popup.url(), "https://example.com/");
  assert.equal(await popup.evaluate(() => window.opener), null);
  assert.equal(page.url(), conversationURL);
  await popup.close();
  assert.equal(await files.locator("a.file-link[data-file='/tmp/missing.txt']").count(), 1);
  await files.getByText("report", { exact: true }).click();
  await page.locator(".alert").getByText("report.pdf · 2.0 KB").waitFor();
  const download = page.waitForEvent("download");
  await page.locator(".alert button").filter({ hasText: "Download" }).click();
  assert.equal((await download).suggestedFilename(), "report.pdf");
  assert.deepEqual((await log()).filter((entry) => entry.path.endsWith("/files")).map((entry) => entry.body), [{ path: "docs/report.pdf" }]);
  await files.getByText("gone", { exact: true }).click();
  await page.locator(".toast").getByText("That file is not in this conversation or no longer exists").waitFor();
  assert.equal(await page.locator(".alert").count(), 0);

  await ctl("message", textEvent(ALPHA, "Long response ".repeat(250) + "\n\n```js\n" + "const value = 1;\n".repeat(30) + "```"));
  for (let i = 0; i < 3; i++) await ctl("message", textEvent(ALPHA, undefined, "tool", { id: "t" + i, title: "Read file " + i, status: "completed", kind: "read" }));
  await page.locator(".tool-group summary").getByText("3 steps").waitFor();
  const long = page.locator("#d-feed .markdown").filter({ hasText: "Long response" });
  await long.getByRole("button", { name: "Show all 30 lines", exact: true }).click();
  await ctl("message", textEvent(ALPHA, "", "end"));
  await ctl("message", textEvent(ALPHA, undefined, "tool", { id: "t1", title: "Read file 1", status: "completed", kind: "read" }));
  await page.locator(".tool-group summary").click();
  assert.equal(await page.locator(".tool-group[open] .tool").count(), 3);
  assert.equal(await long.locator(".folded").count(), 0, "expanded code stays expanded");
  await page.waitForFunction(() => document.querySelectorAll("#d-feed .end").length === 4);
  await page.locator("#d-feed .end").last().getByRole("button", { name: "Copy", exact: true }).click();
  await page.locator("#d-feed .end").last().getByRole("button", { name: "Copied", exact: true }).waitFor();
  assert.match(await page.evaluate(() => navigator.clipboard.readText()), /^Long response/);

  await page.evaluate(() => { const detail = document.getElementById("detail"); detail.scrollTop = 0; detail.dispatchEvent(new Event("scroll")); });
  await page.getByRole("button", { name: "Jump to latest message" }).click();
  await page.waitForFunction(() => document.getElementById("latest").hidden);
  await page.waitForFunction(() => { const d = document.getElementById("detail"); return d.scrollTop + d.clientHeight >= d.scrollHeight - 80; });
  await shot("conversation");

  const reads = (await log()).filter((entry) => entry.method === "PUT" && entry.path.endsWith("/read"));
  assert(reads.length > 0);
  assert.equal(reads.at(-1).body.epoch, "e1");
  const latest = Math.max(...server.daemon.conversations.get(ALPHA).items.map((item) => item.seq));
  await page.waitForFunction(async (seq) => true, latest);
  assert.equal(server.daemon.conversations.get(ALPHA).readThrough > 0, true);

  for (let i = 0; i < 60; i++) await ctl("message", textEvent(SCOUT, "Question " + i, "prompt"));
  await page.locator("#back").click();
  await settled();
  await page.goto(server.url + "?agent=" + SCOUT + "#" + TOKEN);
  await page.getByRole("button", { name: "Load earlier messages", exact: true }).waitFor();
  await page.waitForTimeout(300);
  await page.getByRole("button", { name: "Load earlier messages", exact: true }).scrollIntoViewIfNeeded();
  const firstPrompt = page.locator("#d-feed > .prompt").first();
  const [anchor, before] = await firstPrompt.evaluate((el) => [el.itemId, el.getBoundingClientRect().top]);
  await page.getByRole("button", { name: "Load earlier messages", exact: true }).click();
  await page.locator("#history-controls").waitFor({ state: "hidden" });
  const moved = await page.evaluate((id) => [...document.querySelectorAll("#d-feed .item")].find((el) => el.itemId === id).getBoundingClientRect().top, anchor);
  assert(Math.abs(before - moved) < 2, `history moved the reading position ${before} -> ${moved}`);
  assert.equal(await page.locator("#d-feed > .prompt").first().innerText().then((text) => text.split("\n")[0]), "Is brotli worth it for an SSE stream of small JSON deltas?");
  assert.equal(await page.locator("#persona-profile h2").innerText(), "Scout");
  assert.equal(await page.locator("#text").getAttribute("placeholder"), "Message Scout");
  assert.deepEqual(problems, []);
});

test("composer: drafts, send, retry, queue, uploads, settings, steer and stop", async (t) => {
  const { page, ctl, log, problems, settled } = await open(t, { route: "?agent=" + ALPHA });
  await page.locator("#d-feed .markdown").first().waitFor();
  assert.equal(await page.locator("#send").isDisabled(), true);
  await page.locator("#text").fill("保留这个草稿");
  await page.locator("#back").click();
  await settled();
  await page.locator("#dashboard-content").getByText("Brotli vs gzip for SSE", { exact: true }).click();
  await settled();
  await page.locator("#d-feed .markdown").first().waitFor();
  assert.equal(await page.locator("#text").inputValue(), "", "drafts are per conversation");
  await page.locator("#text").fill("Scout draft");
  await page.locator("#back").click();
  await settled();
  await page.locator(".needs .agent-row button").first().click();
  await settled();
  assert.equal(await page.locator("#text").inputValue(), "保留这个草稿");
  await page.locator("#send").click();
  await page.waitForFunction(() => document.getElementById("text").value === "");
  assert.equal(await page.locator(".toast").count(), 0);
  const sent = (await log()).filter((entry) => entry.path.endsWith("/prompts") && entry.method === "POST");
  assert.equal(sent.at(-1).body.text, "保留这个草稿");
  await page.locator(".queued").filter({ hasText: "保留这个草稿" }).waitFor();

  await ctl("fail", { method: "POST", path: "/prompts$", status: 503, code: "emacs_offline", detail: "Emacs is not connected" });
  await page.locator("#text").fill("Keep this retry draft");
  await page.locator("#send").click();
  await page.getByText("Not sent · Emacs is not connected", { exact: true }).waitFor();
  assert.equal(await page.locator("#text").inputValue(), "Keep this retry draft");
  await page.getByRole("button", { name: "Retry send", exact: true }).click();
  await page.waitForFunction(() => document.getElementById("text").value === "");
  const retried = (await log()).filter((entry) => entry.path.endsWith("/prompts") && entry.method === "POST").slice(-2);
  assert.equal(retried[0].key, retried[1].key, "a retry reuses the Idempotency-Key");

  await page.locator("#text").fill("Existing draft");
  await ctl("fail", { method: "DELETE", path: "/prompts/queued-1$", status: 409, code: "already_sent", detail: "That prompt was sent already" });
  const queued = page.locator(".queued").filter({ hasText: "After that, run go vet." });
  await queued.getByRole("button", { name: "Edit", exact: true }).click();
  await page.getByText("Already sent · That prompt was sent already", { exact: true }).waitFor();
  assert.equal(await page.locator("#text").inputValue(), "Existing draft");
  await queued.getByRole("button", { name: "Edit", exact: true }).click();
  await page.waitForFunction(() => document.getElementById("text").value === "Existing draft\n\nAfter that, run go vet.");
  await page.locator(".queued").filter({ hasText: "After that, run go vet." }).waitFor({ state: "detached" });
  await page.locator(".queued").filter({ hasText: "Then summarize the diff." }).getByRole("button", { name: "Remove", exact: true }).click();
  await page.locator(".queued").filter({ hasText: "Then summarize the diff." }).waitFor({ state: "detached" });
  assert.equal(await page.locator("#text").inputValue(), "Existing draft\n\nAfter that, run go vet.");

  await ctl("fail", { method: "POST", path: "/attachments$", status: 503, code: "emacs_offline", detail: "Upload interrupted" });
  await page.locator("#files").setInputFiles({ name: "pixel.png", mimeType: "image/png", buffer: PNG });
  await page.locator(".attachment").getByText("Upload interrupted", { exact: true }).waitFor();
  assert.equal(await page.locator("#send").isDisabled(), true);
  await page.locator(".attachment").getByRole("button", { name: "Retry", exact: true }).click();
  await page.locator(".attachment").getByText("Attached", { exact: true }).waitFor({ state: "attached" });
  assert.match(await page.locator("#text").inputValue(), /phone-20261113-081500-123\.png/);
  const uploads = (await log()).filter((entry) => entry.path.endsWith("/attachments"));
  assert.equal(uploads.length, 2);
  assert.equal(uploads[1].type, "image/png");
  assert.equal(uploads[1].body, PNG.length, "raw bytes, not base64 JSON");
  assert.equal(uploads[0].key, uploads[1].key);
  await page.getByRole("button", { name: "Remove pixel.png", exact: true }).click();
  assert.doesNotMatch(await page.locator("#text").inputValue(), /phone-/);

  await page.getByRole("button", { name: "Conversation actions" }).click();
  const labels = (await page.locator(".menu .menu-item").allInnerTexts()).map((text) => text.replace(/\s+/g, " "));
  for (const label of ["Adjust with current draft", "Model Opus", "Effort High", "Stop", "Close agent"]) assert(labels.includes(label), label);
  await page.locator(".menu-item").filter({ hasText: "Opus" }).click();
  await page.locator(".menu-item[aria-pressed=true]").filter({ hasText: "Opus" }).waitFor();
  await page.locator(".menu-item").filter({ hasText: "Sonnet" }).click();
  await page.locator(".toast").getByText("Changing model…").waitFor();
  const model = (await log()).filter((entry) => entry.path.endsWith("/actions")).at(-1);
  assert.deepEqual(model.body, { action: "model", text: "sonnet" });

  const working = structuredClone((await (await fetch(page.url().split("?")[0] + "api/conversations/" + ALPHA, { headers: { Authorization: "Bearer " + TOKEN } })).json()).conversation);
  working.status = "working";
  delete working.choices; delete working.form; delete working.unreadCount; delete working.readThrough;
  await ctl("message", { method: "conversation.set", params: { conversation: working } });
  await page.locator("#compose-status").getByText("Sends when this turn ends").waitFor();
  await page.locator("#d-live .working .spinner").waitFor();
  await page.locator("#compose-status").getByRole("button", { name: "Adjust now", exact: true }).click();
  await page.waitForFunction(() => document.getElementById("text").value === "");
  await page.locator(".toast").getByText("Sent to the running turn").waitFor();
  const steer = (await log()).filter((entry) => entry.path.endsWith("/actions")).at(-1);
  assert.deepEqual(steer.body, { action: "steer", text: "Existing draft\n\nAfter that, run go vet." });
  await page.waitForTimeout(750);
  await page.locator("#compose").getByRole("button", { name: "Stop", exact: true }).click();
  await page.locator(".toast").getByText("Stopping…").waitFor();

  await page.locator("#text").fill("/");
  assert.deepEqual(await page.locator("#slash-commands .command-name").allInnerTexts(), ["/compact", "/review", "/clear"]);
  await page.locator("#text").fill("/re");
  await page.locator("#slash-commands button").click();
  assert.equal(await page.locator("#text").inputValue(), "/review ");
  await page.locator("#text").press("Control+Enter");
  await page.waitForFunction(() => document.getElementById("text").value === "");
  assert.deepEqual(problems, []);
});

test("answers: question form, then permission choices", async (t) => {
  const { page, log, problems } = await open(t, { route: "?agent=" + ALPHA });
  const form = page.locator(".question-form");
  await form.waitFor();
  await form.getByText("Split by concern").click();
  await form.getByText("Table tests").click();
  await form.getByRole("textbox", { name: "Store layout: other" }).fill("keep it small");
  await form.getByRole("textbox", { name: "Anything else?" }).fill("no");
  await form.locator("label.option").filter({ hasText: "Fail on unknown fields" }).click();
  await form.getByRole("spinbutton", { name: "Items retained" }).fill("300");
  await form.getByRole("button", { name: "Submit", exact: true }).click();
  const choices = page.locator(".card:not(.question-form) .choices");
  await choices.waitFor();
  const answer = (await log()).find((entry) => entry.path.includes("/forms/form-17"));
  assert.deepEqual(answer.body, { action: "accept", values: { layout: "split", layout_note: "keep it small", extras: ["tests"], note: "no", strict: true, limit: 300 } });
  await choices.getByRole("button", { name: "Allow once", exact: true }).click();
  await choices.waitFor({ state: "detached" });
  await page.locator(".card").getByText("Waiting for you").waitFor();
  const choice = (await log()).find((entry) => entry.path.endsWith("/choice"));
  assert.deepEqual(choice.body, { key: "allow_once" });
  assert.match(choice.key, /^[0-9a-f]{32}$/);
  assert.deepEqual(problems, []);
});

test("live updates, Emacs offline, gone, missing and credentials", async (t) => {
  const { page, ctl, problems, server } = await open(t, { route: "?agent=" + ALPHA });
  await page.locator("#d-feed .markdown").first().waitFor();
  await ctl("live", { speed: 0.2 });
  await page.locator("#d-feed").getByText("Done. Items are now kept per conversation, and the test passes. 🎉").waitFor();
  await page.locator("#d-feed").getByText("Run go vet ./...").waitFor();
  await ctl("emacs", { emacs: "offline" });
  await page.locator("#connection").getByText(/Emacs is not connected/).waitFor();
  assert.equal(await page.locator("#reconnect").isVisible(), false);
  await ctl("emacs", { emacs: "online" });
  await page.locator("#connection").waitFor({ state: "hidden" });
  await ctl("message", { method: "conversation.remove", params: { conversation: ALPHA } });
  await page.locator("#connection").getByText(/This conversation has ended/).waitFor();
  await page.locator("#return-dashboard").click();
  await page.locator("#dashboard-content .agent-row").first().waitFor();
  await page.goto(server.url + "?agent=nope#" + TOKEN);
  await page.locator("#d-feed .view-state").getByText("Conversation ended").waitFor();
  await page.goto(server.url + "#wrong");
  await page.locator("#dashboard-content .view-state").getByText("Open your personal link").waitFor();
  assert.deepEqual(problems.filter((text) => !/401|404/.test(text)), []);
});

test("stream reconnects with its cursors after a drop", async (t) => {
  const { page, ctl, log, server } = await open(t);
  await page.locator("#dashboard-content .agent-row").first().waitFor();
  for (const client of server.daemon.streams) client.res.destroy();
  await page.locator("#connection").getByText(/Reconnecting/).waitFor();
  await page.locator("#connection").waitFor({ state: "hidden", timeout: 5000 });
  const streams = (await log()).filter((entry) => entry.path === "/stream");
  assert.equal(streams.length, 2);
  assert.equal(streams[1].query.dashboard, streams[0].query.dashboard, "unchanged cursor, nothing resent");
  await ctl("message", { method: "dashboard.set", params: { sections: server.daemon.fx.sync.dashboard.slice(0, 2) } });
  await page.locator(".persona-chip").first().waitFor({ state: "detached" });
});

test("Close agent confirms, then returns to the group; deep links and reduced motion", async (t) => {
  const { page, log, server, settled } = await open(t, { reducedMotion: "reduce" });
  await page.locator("#dashboard-content .agent-row").first().waitFor();
  await showTab(page, "Projects");
  await page.locator("#dashboard-content").getByText("overlook", { exact: true }).click();
  assert.equal(await page.evaluate(() => document.documentElement.dataset.nav), undefined);
  const node = new URL(page.url()).searchParams.get("node");
  await page.locator(".agent-row button").first().click();
  await page.locator("#d-feed .markdown").first().waitFor();
  await page.getByRole("button", { name: "Conversation actions", exact: true }).click();
  await page.locator(".menu-item").filter({ hasText: "Close agent" }).click();
  await page.locator(".alert").getByRole("button", { name: "Close agent", exact: true }).click();
  await page.waitForURL((url) => !url.searchParams.has("agent"));
  assert.equal(new URL(page.url()).searchParams.get("node"), node);
  await page.locator(".toast").getByText("Agent closed").waitFor();
  const closes = (await log()).filter((entry) => entry.path.endsWith("/actions"));
  assert.equal(closes.length, 2);
  assert.equal(closes[0].key, closes[1].key);
  assert.match(closes[1].body.confirmationToken, /^token-/);
  await page.goto(server.url + "?node=" + node + "#" + TOKEN);
  await page.getByRole("heading", { name: "To do", exact: true }).waitFor();
  await page.locator("#back").click();
  await settled();
  await page.locator("#dashboard-content .agent-row").first().waitFor();
  assert.equal(new URL(page.url()).search, "");
});

test("layout around the composer and header", async (t) => {
  const { page } = await open(t, { route: "?agent=" + SCOUT });
  await page.locator("#d-feed .markdown").first().waitFor();
  const layout = await page.evaluate(() => {
    const rect = (id) => document.getElementById(id).getBoundingClientRect().toJSON();
    return { compose: rect("compose"), detail: rect("detail"), text: rect("text"), title: rect("heading"), back: rect("back"), menu: rect("session-menu"),
      height: innerHeight, width: innerWidth, body: document.body.scrollWidth };
  });
  assert(layout.compose.bottom <= layout.height + 1);
  assert(layout.detail.bottom <= layout.compose.top + 1);
  assert(layout.text.width > 70);
  assert(layout.body <= layout.width);
  assert(layout.title.left >= layout.back.right - 1);
  assert(layout.title.right <= layout.menu.left + 1);
});

test("sheets and dialogs rise once from the bottom, without scrolling their box", async (t) => {
  const { page, settled, problems } = await open(t, { route: "?agent=" + ALPHA });
  await settled();
  await page.locator("#d-feed .item").first().waitFor();
  const track = (selector) => page.evaluate(async (selector) => {
    document.querySelector(selector).click();
    const dialog = document.querySelector("dialog"), panel = dialog.firstElementChild, tops = [];
    let scrolled = 0;
    for (const end = performance.now() + 500; performance.now() < end;) {
      tops.push(panel.getBoundingClientRect().top);
      scrolled = Math.max(scrolled, dialog.scrollTop, document.scrollingElement.scrollTop, document.body.scrollTop);
      await new Promise(requestAnimationFrame);
    }
    return { scrolled, frames: tops.length, backwards: tops.filter((top, index) => index && top > tops[index - 1] + 1).length,
      above: Math.round(tops.at(-1) - Math.min(...tops)), focused: dialog.contains(document.activeElement) };
  }, selector);
  for (const target of ["#session-menu", "#heading button"]) {
    const { frames, ...motion } = await track(target);
    assert(frames > 5);
    assert.deepEqual(motion, { scrolled: 0, backwards: 0, above: 0, focused: true }, target);
    await page.getByRole("button", { name: "Close sheet", exact: true }).click();
    await page.locator("dialog").waitFor({ state: "detached" });
  }
  assert.deepEqual(problems, []);
});
