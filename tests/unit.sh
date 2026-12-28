#!/bin/sh
# Unit tests of the data layer: tests/unit.sh. Needs luau; runs no omp.
set -eu
root=$(CDPATH= cd -- "${0%/*}/.." && pwd)
luau-compile --null "$root"/*.luau
luau "$root/tests/model.luau"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
{
	cat <<'TERN'
local calls, payloads, store, broken = {}, {}, {}, false
local tern = {
	getenv = function() return nil end,
	fs = { exists = function() return false end },
	sha256 = function(text) return "sha:" .. text end,
	timer = function(_, run) run() end,
	kv = {
		get = function(key) return store[key] end,
		set = function(key, value)
			if broken then error("read-only") end
			store[key] = value
		end,
	},
	json = { decode = function(text)
		return payloads[tonumber(string.match(text, "^payload (%d+)$")) or error("bad JSON")]
	end },
	process = { run = function(argv, _, done) table.insert(calls, { argv = argv, done = done }) end },
}
local quota = (function()
TERN
	sed 's/^export type/type/' "$root/quota.luau"
	echo 'end)()'
	cat "$root/tests/quota.luau"
} > "$work/quota.luau"
luau "$work/quota.luau"
