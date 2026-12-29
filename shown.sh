#!/bin/sh
# Prints what Tern shows, for chat.luau. $1 is the folder of the chats' notes.

# A chat that was killed could not take its note away.
for note in "$1"/*.json; do
	pid=$(sed -n 's/.*"pid":\([0-9]\{1,\}\).*/\1/p' "$note" 2>/dev/null)
	[ -z "$pid" ] || kill -0 "$pid" 2>/dev/null || rm -f "$note"
done

# A login shell outside Tern often has no tern on its PATH, but the process that
# runs this one is Tern itself.
command -v tern >/dev/null ||
	PATH=$PATH:$(dirname "$(readlink "/proc/$PPID/exe" || ps -o comm= -p "$PPID")")
exec tern inspect --json
