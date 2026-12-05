#!/bin/bash
# AI-generated (Claude)
# TEST ONLY - temporary helper for the prefer-downloaded-cylinders test runs on
# macOS. Remove before any PR.
#
# Usage, from anywhere:
#   bash ~/src/subsurface/packaging/macosx/cyltest-rebuild-run.sh [-full] [original.ssrf]
#
#  1. Pulls the latest test branch into ~/src/subsurface.
#  2. Deletes the previous test's report and logs (never a dive log).
#  3. Rebuilds: 'make' in the build directory, or with -full (or if there is no
#     build yet) the whole homebrew-local-build.sh.
#  4. If a dive log is given, copies it to a new dated test copy next to it and
#     opens that copy, so the original is never changed.
#  5. Starts Subsurface, with its debug output saved to ~/src/subsurface-run.log.

# The whole script is one function, so that bash has read all of it before
# 'git pull' can change this file.
main() {
set -u
SRC="$HOME/src"
REPO="$SRC/subsurface"
BUILDDIR="$REPO/build"
APP="$BUILDDIR/Subsurface.app"
REPORT="$HOME/subsurface-cylinder-report.txt"
RUNLOG="$SRC/subsurface-run.log"
BUILDLOG="$SRC/build.log"

FULL=0
DIVELOG=""
while [[ $# -gt 0 ]]; do
	case "$1" in
	-full) FULL=1 ;;
	-h|--help) sed -n '2,15p' "$0"; exit 0 ;;
	*) DIVELOG="$1" ;;
	esac
	shift
done

die() {
	echo "ERROR: $*" >&2
	exit 1
}

[ -d "$REPO/.git" ] || die "no git checkout at $REPO"
if [ -n "$DIVELOG" ] && [ ! -f "$DIVELOG" ]; then
	die "dive log not found: $DIVELOG"
fi

echo "== Updating the test branch"
git -C "$REPO" pull --ff-only || die "git pull failed - are there local changes in $REPO?"
git -C "$REPO" log --oneline -1

echo "== Clearing the previous test's report and logs"
rm -f "$REPORT" "$RUNLOG" "$BUILDLOG"

echo "== Building, output in $BUILDLOG (this can take a while)"
if [ "$FULL" = 1 ] || [ ! -d "$BUILDDIR" ]; then
	(cd "$SRC" && bash subsurface/packaging/macosx/homebrew-local-build.sh) > "$BUILDLOG" 2>&1
else
	(cd "$BUILDDIR" && make -j"$(sysctl -n hw.ncpu)" && codesign --force --deep --sign - Subsurface.app) > "$BUILDLOG" 2>&1
fi
status=$?
if [ "$status" != 0 ] || [ ! -x "$APP/Contents/MacOS/Subsurface" ]; then
	tail -n 30 "$BUILDLOG"
	die "the build failed, see $BUILDLOG"
fi
echo "Build OK"

ARGS=()
if [ -n "$DIVELOG" ]; then
	COPY="${DIVELOG%.*}-cyltest-$(date +%Y%m%d-%H%M%S).ssrf"
	cp "$DIVELOG" "$COPY" || die "could not copy $DIVELOG"
	echo "== Opening a fresh test copy: $COPY"
	ARGS=("$COPY")
fi

cat <<EOF

== Starting Subsurface. Before re-downloading, check:
   - Preferences > Equipment: the tank gas guess is ticked
   - Download dialog: "Force download of all dives" and
     "Always prefer downloaded dives" are ticked
   When you quit Subsurface, send:
   - $REPORT
   - $RUNLOG

EOF

"$APP/Contents/MacOS/Subsurface" -v -v "${ARGS[@]+"${ARGS[@]}"}" 2>&1 | tee "$RUNLOG"

echo
if [ -f "$REPORT" ]; then
	echo "== $(wc -l < "$REPORT" | tr -d ' ') changed dives in $REPORT"
else
	echo "== No cylinder report was written (no dives changed, or no re-download)"
fi
}

main "$@"
exit
