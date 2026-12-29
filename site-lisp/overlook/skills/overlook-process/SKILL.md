---
name: overlook-process
description: "Run long-running programs (dev servers, watchers, long test suites, REPLs, anything interactive) in the user's Emacs instead of as your own background processes, so the user sees them on their dashboard and they outlive your turn; read their output, type into them, wait for them, stop them. Use whenever you would start a background command, or are asked about a program running in the user's Emacs. Requires the `overlook-process` command and a running Emacs."
---

# overlook-process

A program you start with your own background Bash is invisible to your
user, dies with you, and no one else can read it.  `overlook-process run` starts
it in a buffer of the user's Emacs instead: it shows on their dashboard
under the project, keeps running after your turn, and the user and other
agents can read, answer and stop it.

Check that it is there:

```sh
command -v overlook-process && overlook-process ps
```

Exit status 4, or no `overlook-process` command, means no Emacs to run in: use
your own tools as usual.

## When

- Programs that keep running or take more than a minute: dev servers,
  `--watch` modes, long builds and test suites, `tail -f`, REPLs.
- Programs that ask questions on a terminal.

Commands that finish within a minute and print what you need: run them
with your own Bash, as usual.

## Run, read, stop

```sh
overlook-process ps                                    # what runs in this project already
overlook-process run --label web -- npm run dev        # a program named web
overlook-process capture web --tail 40                 # what it printed lately
overlook-process stop web                              # interrupt, like ctrl+c
```

- Look with `overlook-process ps` first, and reuse what runs: `overlook-process run` with
  a label already running the same command leaves it alone and says so,
  so two agents never start the same server twice.  A label running
  another command is refused with status 3.  Give every program a
  label that says what it is (`web`, `api`, `test`); the default, the
  program's name, makes `npm run dev` and `npm test` collide.
- One argument after `--` is a shell command line, pipes and all;
  several are quoted as words.  `--cwd DIR` runs elsewhere than here.
  It gets your shell's environment, so an activated virtualenv or nvm
  applies.
- Read a server's output with `capture` before telling your user it
  works, as you would read any output.
- Leave servers running when you are done unless asked to stop them;
  your user sees them and can stop them.  Stop what you started for a
  one-off check.

## Wait for a result

```sh
overlook-process run --label test --wait --for 20m -- go test ./...   # exits with the tests' status
overlook-process wait test --for 10m                                  # one started earlier
```

`wait` exits with the program's status and prints `NAME finished with
exit N`; it exits 124 with an `error:` line when `--for` runs out while
it still runs.  Go by what it prints: a program's status may be any
number, 2 or 3 too.  Always give `--for`, below your own command
timeout.

## Answer it

```sh
overlook-process send web 'y'          # types y, then Enter (--raw: no Enter)
overlook-process key web ctrl+c        # keys: enter tab esc backspace space up down left right ctrl+LETTER
```

## Exit status

0 done, 1 failed, 2 bad usage, 3 no such program, ambiguous (the error
lists the candidates; name one by its id from `overlook-process ps`) or its
label taken by another command, 4 Emacs not reachable, 124 wait timed
out.  Errors print a line starting with `error:` on stderr.

## Limits

`overlook-process run` runs a command as your Bash would: it is not a way around
your permissions.  Ask your user before anything you would ask about
when running it yourself.
