#!/bin/sh
# Unit tests: tests/unit.sh. They need luau, run the real modules against a
# stand-in for Tern's host API, and never call omp.
set -eu
root=$(CDPATH= cd -- "${0%/*}/.." && pwd)
luau-compile --null "$root"/*.luau
luau "$root/tests/model.luau"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/host" <<'TERN'
local calls, payloads, store, handlers, broken, clock, offered = {}, {}, {}, {}, false, 0, nil
local agyInstalled = false
-- OMP's account rules; nil when it cannot tell them.
local policies = {}
local later = {}
local env, files = {}, {}
local tern = {
	getenv = function(name) return env[name] end,
	fs = {
		exists = function(path) return files[path] ~= nil end,
		read = function(path) return files[path] or error("gone") end,
		list = function(path) return files[path] end,
	},
	log = { warn = function() end },
	now = function() return clock end,
	on = function(name, handler) handlers[name] = handler end,
	-- Not an encryption, but nothing of the text is left to read.
	sha256 = function(text)
		local a, b = 5381, 52711
		for index = 1, #text do
			a = (a * 33 + string.byte(text, index)) % 4294967296
			b = (b * 31 + string.byte(text, index)) % 4294967296
		end
		return string.rep(string.format("%08x%08x", a, b), 4)
	end,
	-- Only what is due at once runs.
	timer = function(ms, run) if ms == 0 then run() else table.insert(later, run) end end,
	chrome = { refresh = function() end, widget = function(_, spec) offered = spec end },
	kv = {
		get = function(key) return store[key] end,
		set = function(key, value)
			if broken then error("read-only") end
			store[key] = value
		end,
	},
	json = {
		decode = function(text)
			return payloads[tonumber(string.match(text, "^payload (%d+)$")) or error("bad JSON")]
		end,
		encode = function(value)
			table.insert(payloads, value)
			return "payload " .. #payloads
		end,
		array = function(value) return value end,
	},
	process = { run = function(argv, options, done)
		if argv[1] == "agy" and not agyInstalled then error("no such program") end
		if argv[2] == "config" and argv[3] == "get" then
			table.insert(payloads, { value = policies })
			done({ status = 0, stdout = "payload " .. #payloads, stderr = "", timed_out = false })
			return
		end
		table.insert(calls, { argv = argv, done = done, env = options and options.env })
	end },
}
local modules = {}
local require = function(path) return modules[path] end
TERN
module() {
	echo "modules['./$1'] = (function()"
	sed 's/^export type/type/; s/\(quota\|model\)\.\(Outcome\|Change\|Account\|Window\|SavedReset\)/any/g; /^type [A-Za-z]* = any$/!b' "$root/$1.luau"
	echo "end)()"
	echo "local $1 = modules['./$1']"
}
for name in quota widget chat; do
	{
		cat "$work/host"
		module quota
		[ $name != widget ] || { module model; module widget; }
		[ $name != chat ] || module chat
		cat "$root/tests/$name.luau"
	} > "$work/$name.luau"
	luau "$work/$name.luau"
done

{
	cat "$work/host"
	module window
	cat "$root/tests/window.luau"
} > "$work/window.luau"
luau "$work/window.luau"

# shown.sh where the login shell has no tern: it stands beside the program that
# runs the script. The note of a chat that was killed goes, the others stay.
mkdir "$work/bin" "$work/app" "$work/notes"
for tool in sh sed dirname readlink ps rm; do
	ln -s "$(command -v $tool)" "$work/bin/$tool"
done
cp "$(readlink -f "$(command -v sh)")" "$work/app/daemon"
printf '#!/bin/sh\necho "asked $*"\n' > "$work/app/tern"
chmod +x "$work/app/tern"
gone=$(sh -c 'echo $$')
echo '{"provider":"anthropic","credentialId":1,"pid":'"$gone"'}' > "$work/notes/1.json"
cp "$work/app/daemon" "$work/app/omp"
"$work/app/omp" -c 'while :; do sleep 1; done' &
running=$!
trap 'kill $running; rm -rf "$work"' EXIT
echo '{"provider":"anthropic","credentialId":2,"pid":'"$running"'}' > "$work/notes/2.json"
# The number of a chat that is gone, now of another program.
echo '{"provider":"anthropic","credentialId":4,"pid":'$$'}' > "$work/notes/4.json"
echo '{"provider":"anthropic","credentialId":3}' > "$work/notes/3.json"
asked=$(PATH=$work/bin "$work/app/daemon" -c 'sh "$1" "$2" 2; exit $?' daemon "$root/shown.sh" "$work/notes")
[ "$asked" = "asked inspect --json --window 2" ] || { echo "shown.sh: got '$asked'"; exit 1; }
left=$(cd "$work/notes" && echo *)
[ "$left" = "2.json 3.json" ] || { echo "shown.sh: left '$left'"; exit 1; }
echo "shown: ok"
