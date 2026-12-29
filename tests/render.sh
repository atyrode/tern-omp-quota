#!/bin/sh
# Renders a package offscreen with made-up accounts, light and dark:
#   tests/render.sh OUT [PACKAGE [SCENARIO...]]
# Without scenarios it plays every tests/*.txt; each one's shots land in
# OUT/<name>/. A "# fixture: NAME" line in a scenario picks the reading the
# stand-in omp answers with (tests/bin/omp); the default is usage. "# chat:
# PROVIDER/ID" puts a chat on screen that uses this login. Needs tern, jq and a
# Vulkan driver (Mesa's software one will do).
set -eu
tests=$(CDPATH= cd -- "${0%/*}" && pwd)
out=$1
package=$(CDPATH= cd -- "${2:-$tests/..}" && pwd)
shift $(($# > 1 ? 2 : 1))
[ $# -gt 0 ] || set -- "$tests"/*.txt
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$out" "$work/home"
out=$(CDPATH= cd -- "$out" && pwd)
failed=0
for scenario; do
	name=${scenario##*/}
	fixture=$(sed -n 's/^# fixture: //p' "$scenario")
	chat=$(sed -n 's/^# chat: //p' "$scenario")
	panes=$work/home/.local/state/omp-quota/panes
	rm -rf "$panes"
	if [ -n "$chat" ]; then
		mkdir -p "$panes"
		printf '{"provider":"%s","credentialId":%s}' "${chat%/*}" "${chat#*/}" > "$panes/7.json"
	fi
	# The stand-in's notes: the commands it was asked to run, one per line.
	state=$out/${name%.txt}.state
	rm -rf "$state"
	mkdir -p "$state"
	# Tern asks the login shell for PATH before it runs a plugin's programs. This
	# one puts the stand-in omp first, so a render never reads real accounts.
	cat > "$work/sh" <<SHELL
#!/bin/sh
export PATH='$tests/bin/shell:$tests/bin:$PATH' OMP_QUOTA_FIXTURE='${fixture:-usage}' OMP_QUOTA_STATE='$state'
while [ "\${1:-}" = -l ] || [ "\${1:-}" = -i ]; do shift; done
exec /bin/sh "\$@"
SHELL
	chmod +x "$work/sh"
	sed "s|@PACKAGE@|$package|" "$scenario" > "$work/$name"
	# Scenarios click "Use it", so nothing here may reach a real omp: the
	# stand-in leads tern's own PATH too, and HOME holds no credentials.
	XDG_STATE_HOME='' HOME="$work/home" PATH="$tests/bin:$PATH" SHELL="$work/sh" \
		OMP_QUOTA_FIXTURE="${fixture:-usage}" OMP_QUOTA_STATE="$state" \
		tern shot "$work/$name" --out "$out" --theme both --scale 2 || failed=1
done
exit $failed
