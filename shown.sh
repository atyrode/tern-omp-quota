#!/bin/sh
# Prints what Tern shows, for chat.luau. $1 is the folder of the chats' notes, $2
# the key of the window to ask about.

# A chat that was killed could not take its note away. Its number can belong to
# another program by now.
if command -v ps >/dev/null; then
	for note in "$1"/*.json; do
		pid=$(sed -n 's/.*"pid":\([0-9]\{1,\}\).*/\1/p' "$note" 2>/dev/null)
		[ -n "$pid" ] || continue
		case $(ps -ww -o comm= -p "$pid") in
		omp | */omp) ;;
		*) rm -f "$note" ;;
		esac
	done
fi

# A login shell outside Tern often has no tern on its PATH, but the process that
# runs this one is Tern itself.
command -v tern >/dev/null ||
	PATH=$PATH:$(dirname "$(readlink "/proc/$PPID/exe" || ps -o comm= -p "$PPID")")
exec tern inspect --json --window "$2"
