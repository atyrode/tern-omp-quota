#!/bin/sh
# Both halves at work, in a Tern of its own: tests/chain.sh EXTENSION
# EXTENSION is the OMP extension that keeps the notes. Two real chats answer one
# short prompt with small models, so this uses a little of your quota. It spends
# no reset and touches no session of yours. Needs tern, jq and omp, signed in to
# Anthropic and OpenAI.
set -eu
root=$(CDPATH= cd -- "${0%/*}/.." && pwd)
extension=$(readlink -f "$1")
work=$(mktemp -d)
mkdir -p "$work/config/plugins" "$work/package"

private() {
	env -i HOME="$HOME" USER="$(id -un)" LANG=C.UTF-8 TERM=xterm-256color SHELL=/bin/sh PATH="$PATH" \
		TERN_CONFIG_DIR="$work/config" TERN_DAEMON_SOCKET="$work/d.sock" XDG_STATE_HOME="$work/state" "$@"
}
finish() {
	private tern daemon stop --socket "$work/d.sock" >/dev/null 2>&1 || true
	wait
	rm -rf "$work"
}
trap finish EXIT

# This copy also writes what the bar shows to a file.
cp "$root"/*.luau "$root"/*.sh "$root/card.css" "$root/plugin.toml" "$work/package"
sed -i 's/^return widget$/function widget.peek()\n\treturn { icon = view.icon or "", text = view.text, tone = view.tone }\nend\n\nreturn widget/' "$work/package/widget.luau"
cat >> "$work/package/host.luau" <<LUAU

local function peek()
	tern.timer(500, peek)
	tern.fs.write("$work/bar.json", tern.json.encode(widget.peek()))
end
tern.timer(500, peek)
LUAU
echo "$work/package" > "$work/config/plugins/omp-quota.path"

private tern daemon --socket "$work/d.sock" > "$work/daemon.log" 2>&1 &
for _ in $(seq 20); do
	private tern inspect --json >/dev/null 2>&1 && break
	sleep 0.5
done

chat() {
	private tern new session "$1" --cwd "$work" --keep-open -- omp --model "$2" --no-extensions -e "$extension" \
		--no-session --no-title --tools read --thinking off 'Reply with ok' >/dev/null
}
chat claude anthropic/claude-haiku-5-5
chat gpt openai-codex/gpt-6-luna
private tern new session plain >/dev/null
notes=$work/state/omp-quota/panes
for _ in $(seq 60); do
	[ "$(find "$notes" -name '*.json' 2>/dev/null | wc -l)" -ge 2 ] && break
	sleep 1
done

# Without a window, the plugin only looks every 15 seconds.
expect() {
	private tern focus "$1/@focused" >/dev/null
	for _ in $(seq 50); do
		sleep 0.5
		icon=$(jq -r .icon "$work/bar.json" 2>/dev/null) || continue
		if [ "$icon" = "$2" ]; then
			echo "$3: $(jq -r '"\(.text) (\(.tone))"' "$work/bar.json")"
			return
		fi
	done
	echo "$3: expected the icon '$2', got '${icon:-}'"
	exit 1
}
expect claude provider-anthropic "Claude chat"
expect gpt provider-openai "OpenAI chat"
expect plain gauge "no chat"
expect claude provider-anthropic "back to the Claude chat"
kill -9 "$(cat "$notes"/*.json | jq -r 'select(.provider == "anthropic") | .pid')"
expect claude gauge "after that chat was killed"
echo "chain: ok"
