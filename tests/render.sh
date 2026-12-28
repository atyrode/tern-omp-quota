#!/bin/sh
# Renders a package offscreen with made-up accounts: tests/render.sh OUT [PACKAGE [SCENARIO...]]
# Set OMP_QUOTA_FIXTURE to a name in tests/fixtures for another state. Needs
# tern, jq and a Vulkan driver (Mesa's software one will do).
set -eu
tests=$(CDPATH= cd -- "${0%/*}" && pwd)
out=$1
package=$(CDPATH= cd -- "${2:-$tests/..}" && pwd)
shift $(($# > 1 ? 2 : 1))
[ $# -gt 0 ] || set -- "$tests/card.txt"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Tern asks the login shell for PATH before it runs a plugin's programs. This
# one puts the stand-in omp first, so a render never reads real accounts.
cat > "$work/sh" <<SHELL
#!/bin/sh
export PATH='$tests/bin:$PATH' OMP_QUOTA_FIXTURE='${OMP_QUOTA_FIXTURE:-usage}'
while [ "\${1:-}" = -l ] || [ "\${1:-}" = -i ]; do shift; done
exec /bin/sh "\$@"
SHELL
chmod +x "$work/sh"
mkdir -p "$out"
for scenario; do
	sed "s|@PACKAGE@|$package|" "$scenario" > "$work/${scenario##*/}"
	SHELL="$work/sh" tern shot "$work/${scenario##*/}" --out "$out" --theme both --scale 2
done
