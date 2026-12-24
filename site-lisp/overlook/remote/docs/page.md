# Remote page

The page is plain ES modules, one stylesheet and browser elements (`<dialog>`
sheets, view transitions), without a UI framework or a build step; the only
dependencies, served locally, render markdown. Business objects and
capabilities come from protocol 3; presentation and navigation state belong to
the browser.

Colour always means something: amber needs you, blue is live or unread, red
failed, green done. Everything else is ink on paper, light or dark with the
system.

| Module | Holds |
|---|---|
| `main.js`, `router.js`, `shell.js` | entry and the one stream; URL and transitions; connection banner and keyboard fitting |
| `dashboard.js`, `usage.js` | the three tabs, and the page of one project, persona or group |
| `conversation.js`, `compose.js`, `markdown.js` | the feed, the composer, replies and diffs |
| `commands.js` | menus, forms, confirmations and answers for what Emacs offers on a node |
| `ui.js` | elements, keyed lists (`patch`), sheets, toasts, image viewer |
| `api.js`, `stream.js`, `sse.js`, `state.js`, `model.js` | requests, stream, held state, and pure functions over it |

Lists are updated by key and signature: a row whose data did not change keeps
its element, so taps, focus and scrolling survive live updates.

## Dashboard

Three tabs, Agents, Projects and Usage, and a + that starts an agent. The tab
is in the URL (`?tab=`); switching adds no history entry, and tapping the
current tab scrolls to the top. Rings in the header show the fullest window of
up to three usage accounts and open Usage. ⋯ in the header restarts Emacs, when the daemon
supervises it.

**Agents** answers "what needs me?" first. Agents of all projects are listed
once each under Needs you (waiting or failed), Working, New replies and Idle.
Permission choices are buttons on the row. Personas follow as a strip of
avatars: one opens its only conversation, starts it, or lists its
conversations. Saved conversations are folded at the end; tapping one resumes
it. The tab's badge counts agents waiting for you.

**+** opens one sheet: pick the engine (the last one stays picked, in
`localStorage`), then tap the project. Projects with agents come first; those
in a nested group, such as later or done, come last with its name. A project's
own form follows when its command takes text.

**Projects** starts with every section without a place of its own, such as
the goal and the inbox, with + to add to it, then active projects, the others,
and nested groups folded. A row shows the project's agents as dots, open tasks
and changed lines. Emacs leaves out sections named in
`overlook-remote-bridge-hidden-sections`, by default Keys.

**A project's page** lists its agents, saved conversations, tasks and changed
files, the files by checkout. Tapping a task's circle completes it; tapping a
file shows its diff. Task dates distinguish today and overdue.

Touch and hold, right click or Shift+F10 on a row shows its commands; ⋯ on a
project's or persona's page has the same. A command that loses something asks
first, with a button that names the action. A running single-instance persona
offers Kill there; a multiple-instance one offers it on each conversation.

### Usage

Each account is one row: the provider icon, then its windows with a bar, the
consumed percentage and the remaining time to reset. The account name is in
the icon's label; touch and hold for its actions. A successful remote sync
does not prove the underlying provider usage data is fresh.

Consumption analytics below the account meters share period (7/30/90 days),
provider, project and token-component filters. Daily stacked bars include today;
tapping a day shows exact components. The weekday × two-hour heatmap averages
available logs over completed calendar days since the first matching record,
excluding today. Empty cells do not establish zero usage. Provider/project bars
filter the whole report; session rows and long rankings expand for details.
Filters survive dashboard updates and tab changes. Visible analytics refresh
once a minute; pending and failed requests identify the filters of the last
successful report while retaining the requested controls and offering Retry. Token comparisons
measure workload, not subscription charges or efficiency. Consumption is backed
by the daemon’s SQLite ledger; database query failures return an API error and
the page retains its last successful report.

## Conversations

The header shows the title and, below it, the state, project or persona, and context used.
Tapping the title lists the other agents, those that need you first, and
switches to one in place, so Back still leads to the list. Back's badge counts
the other agents waiting for you. ⋯ holds the model and reasoning effort with
their current values, the session's actions, and its details; a new
value shows once the agent confirms it.

The feed gives replies the full width and no bubble. A tool call is one line;
with an edit, it opens its diff. Three or more adjacent completed calls
collapse into "N steps"; running and failed ones stay visible. A turn ends
with its time and a Copy of the whole reply. Replies are shown whole; long
code blocks and long prompts have a preview with an expansion control, and
copying always takes the complete text, also on HTTP pages without the
Clipboard API.

The feed follows its end while you are there: through new messages, late
images and the keyboard. Scrolling up, or opening something, stops that; a
button leads back and says when an answer is needed. Returning to a
conversation restores its reading position; returning to a list restores its
scroll position. Held content appears at once; each entry fetches a fresh
snapshot before subscribing to changes.

### Composer

One button: it sends; while the agent works it queues what you typed, and
with an empty box it stops the turn. It ignores taps just after turning into
Stop, so a double tap on Send stops nothing. While something is typed during
a turn, Adjust now sends it into the running turn when the backend supports it.

Messages appear as soon as Send is pressed, with a spinner until confirmed.
A failed send keeps the draft and offers a retry with the same request
identity; matching prompt items replace the local echoes one at a time.
Typing meanwhile and drafts of other conversations are preserved.

Queued prompts can be removed or moved back to the draft. Editing first waits
for a successful server withdrawal, then appends the text to any existing draft.
A prompt already delivered by the server cannot be withdrawn.

Permission choices show their context and submission feedback. While a choice
is being submitted or awaiting the next agent update, duplicate buttons stay
disabled. A later permission request is enabled after the previous one clears.

Close Agent is separate from stopping the current response. Closing requires
confirmation and terminates the live agent; resumable sessions retain a saved
entry. Pending remote prompts are discarded. Agents without a resumable session
cannot be restored through that entry.

Session confirmation responses include the complete `confirmations` array bound
to their token. Clients replace their previous array with this value after
accepting the question, so a state change can restart the confirmation sequence.

Activity items carry UTC creation and update timestamps. The browser formats
message times locally. Unread counts come from the backend and count assistant
reply items still retained by Remote, rather than tokens or tool updates. A
streaming reply counts once and becomes unread again if updated beyond the
acknowledged sequence. Read
positions are shared by remote clients within the current Emacs lifetime.
Only a visible conversation at its latest messages acknowledges the received
sequence; opening a hidden tab or reading older messages does not clear it.

The initial activity snapshot is paged. Loading earlier messages prepends a
page while preserving the reading position. History is limited to activity
retained by Remote; it does not reconstruct messages from before Remote began
recording, and discarded history cannot be loaded.

Links in replies that name files (paths, `~/`, relative to the root,
`file://`) do not navigate: tapping one asks the daemon for the file, shows its
name and size in a confirmation, and only then downloads it. Web links open in
a new tab.

Image uploads retain failed previews for retry or removal; the viewer can browse
multiple images. Attachments still use the server's existing returned-text
protocol. Removing an in-flight preview ignores its response; it cannot cancel
the server upload or delete an already uploaded server file.

Pending agent questions appear as forms supporting single or multiple choices,
free text, booleans and numbers, including an Other response. Submit or decline
the whole form; input stays intact across live updates. Unsupported question
types direct you to Emacs. Permission requests retain every offered option,
including options with the same permission kind.

## Feedback and state

Connection problems appear in a banner while loaded content remains
available. Missing conversations, expired credentials and incompatible protocol
versions offer distinct explanations. Loading and empty conversations have
explicit states. A failed initial request replaces the loading state with a
reconnection explanation while automatic retries continue. Resource command
errors appear beside their controls.

Action sheets offer simple commands, sheets hold forms, and confirmation
buttons name the action. Unfinished form input is retained until successful
submission. Drafts, disclosure state and reading positions are memory-only;
reloading or closing the page clears them.

Navigation uses query-string routes and browser history; the launch hash
carries the credential. The in-app Back button and links slide with a view
transition, except with reduced motion. Safari's own edge swipe is left alone.

The UI does not infer provider freshness from display strings. Message times,
unread counts and history pages use explicit backend fields.
Real iPhone keyboard and gesture behavior still require device testing;
Chromium mobile emulation only verifies viewport and browser interactions.

## Transport

The page loads a snapshot, then keeps one event stream open for what it
shows: the dashboard, and on a conversation page that conversation too. Leaving
a page closes its stream and opens the next one with the cursors it holds, so
nothing unchanged is sent again. An unchanged Home Screen reopen revalidates
the page and fetches only the dashboard; scripts and styles come from the
browser cache.

## Read positions

Reading a streaming reply acknowledges it at most every two seconds; leaving
the conversation, or hiding the page, sends the latest position at once, so a
list never shows an unread badge for what was just read.

## Emacs and daemon

Emacs disconnecting shows "Emacs is not connected" while the dashboard and
conversations stay readable; writes fail with the same explanation. When the
daemon restarts, the page reconnects with its cursors and receives only what
changed meanwhile (the daemon restores its state file); a conversation without
retained activity shows its last reply and transcript tail, as before.
