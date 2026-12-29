#!/bin/sh
# Runs service mode against the daemon of the checkout in $OVERLOOKD and its fake agent.
# $EMACSLOADPATH, by default elpaca's builds, has agent-shell and the rest.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
OVERLOOK=$(cd "$here/../.." && pwd)
OVERLOOKD=${OVERLOOKD:-$HOME/workspace/me/projects/overlookd/overlookd}
[ -d "$OVERLOOKD" ] || { echo "no daemon at $OVERLOOKD: skipped"; exit 0; }
if [ -z "${EMACSLOADPATH:-}" ]; then
  EMACSLOADPATH=$OVERLOOK:
  for dir in "$OVERLOOK"/../../elpaca/builds/*/; do EMACSLOADPATH=${dir%/}:$EMACSLOADPATH; done
  export EMACSLOADPATH
fi
DIR=$(mktemp -d /tmp/emXXXXXX) # short, for the socket
BIN=$DIR/bin
export DIR BIN
pid=
cleanup() {
  status=$?
  [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
  pkill -f "$DIR/agents" || true
  [ $status = 0 ] || cat "$DIR/log"
  rm -rf "$DIR"
}
trap cleanup EXIT
mkdir -p "$BIN" "$DIR/ws/projects/shop" "$DIR/ws/projects/far" "$DIR/ws/personas/owl"
(cd "$OVERLOOKD" && go build -o "$BIN/" ./cmd/fakeacp ./cmd/overlook-sessiond)
ln -s overlook-sessiond "$BIN/overlook"
for id in shop far; do printf -- '---\nid: %s\nstatus: active\n---\n' $id >"$DIR/ws/projects/$id/project.md"; done
printf -- '---\nengine: fake\n---\nYou watch.\n' >"$DIR/ws/personas/owl/persona.md"
printf '{"agents": {"fake": {"command": ["%s"]}}, "workspaces": ["%s"]}' "$BIN/fakeacp" "$DIR/ws" >"$DIR/config.json"
printf '{"claude": {"home": {"CLAUDE_CODE_OAUTH_TOKEN": "x"}}}' >"$DIR/accounts.json"
FAKEACP_LOAD=1 SHELL=/bin/sh "$BIN/overlook-sessiond" serve -socket "$DIR/s" 2>"$DIR/log" &
pid=$!
for _ in $(seq 100); do [ -S "$DIR/s" ] && break; sleep 0.05; done
${EMACS:-emacs} -Q --batch -l "$here/service.el"
