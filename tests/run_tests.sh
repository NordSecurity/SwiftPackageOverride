#!/bin/bash
#
# Behaviour tests for swift-package-override. They run the tool against a throwaway project that depends on
# throwaway git packages, all inside a temporary directory, so nothing outside it is touched.
#
# Requires git and a Swift toolchain (`swift package`).
#
# Usage: tests/run_tests.sh [path/to/swift-package-override]

set -u

TOOL="${1:-$(cd "$(dirname "$0")/.." && pwd)/swift-package-override}"
WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/swift-package-override-tests.XXXXXX")" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

PROJECT="$WORK/project"
PACKAGE_DIR="Tuist"
CHECKOUTS="$PROJECT/$PACKAGE_DIR/.build/checkouts"

PASSED=0
FAILED=0
OUTPUT=""
STATUS=0

pass() {
	PASSED=$((PASSED + 1))
	echo "ok   $1"
}

fail() {
	FAILED=$((FAILED + 1))
	echo "FAIL $1"
	echo "$OUTPUT" | sed 's/^/     | /'
}

# Creates a git package with a 1.0.0 tag and one more commit on top, so an override differs from the pinned version.
make_package_repo() {
	local NAME="$1"; shift
	local DIR="$WORK/repos/$NAME"

	mkdir -p "$DIR/Sources/$NAME"
	cat > "$DIR/Package.swift" << PACKAGE
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "$NAME", products: [.library(name: "$NAME", targets: ["$NAME"])], targets: [.target(name: "$NAME")])
PACKAGE
	echo 'public let version = 1' > "$DIR/Sources/$NAME/$NAME.swift"
	git -C "$DIR" init -q -b main
	git -C "$DIR" add -A
	git -C "$DIR" -c user.name=test -c user.email=test@example.com commit -q -m "1.0.0"
	git -C "$DIR" tag 1.0.0
	echo 'public let version = 2' > "$DIR/Sources/$NAME/$NAME.swift"
	git -C "$DIR" -c user.name=test -c user.email=test@example.com commit -q -a -m "After 1.0.0"
}

# Writes the tool configuration of the project. $1 is SWIFTPM_OVERRIDE_CONFIG__CREATE_CHECKOUTS_SYMLINK.
write_config() {
	local CREATE_CHECKOUTS_SYMLINK="$1"; shift

	mkdir -p "$PROJECT/.swiftpm_override"
	cat > "$PROJECT/.swiftpm_override/config" << CONFIG
SWIFTPM_OVERRIDE_CONFIG__VERSION=1
SWIFTPM_OVERRIDE_CONFIG__PACKAGE_DIR=$PACKAGE_DIR
SWIFTPM_OVERRIDE_CONFIG__BUILD_DIR=$PACKAGE_DIR/.build
SWIFTPM_OVERRIDE_CONFIG__CREATE_CHECKOUTS_SYMLINK=$CREATE_CHECKOUTS_SYMLINK
SWIFTPM_OVERRIDE_CONFIG__PROJECT_IMPORT_ON_OVERRIDE=0
SWIFTPM_OVERRIDE_CONFIG__SET_ENV_VAR=TEST_OVERRIDES
CONFIG
}

# Recreates the project with a resolved dependency graph. $1 is SWIFTPM_OVERRIDE_CONFIG__CREATE_CHECKOUTS_SYMLINK.
fresh_project() {
	local CREATE_CHECKOUTS_SYMLINK="$1"; shift

	rm -rf "$PROJECT"
	mkdir -p "$PROJECT/$PACKAGE_DIR"
	cat > "$PROJECT/$PACKAGE_DIR/Package.swift" << PACKAGE
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "Project", dependencies: [
	.package(url: "file://$WORK/repos/PkgA", exact: "1.0.0"),
	.package(url: "file://$WORK/repos/PkgB", exact: "1.0.0"),
])
PACKAGE
	write_config "$CREATE_CHECKOUTS_SYMLINK"
	(cd "$PROJECT/$PACKAGE_DIR" && swift package resolve > /dev/null 2>&1) || {
		echo "Error: failed to resolve the test project in $PROJECT" >&2
		exit 1
	}
}

# Runs the tool from the project root with TEST_OVERRIDES=$1. Sets OUTPUT and STATUS.
run_tool() {
	local OVERRIDES="$1"; shift
	OUTPUT=`cd "$PROJECT" && env TEST_OVERRIDES="$OVERRIDES" "$TOOL" "$@" 2>&1`
	STATUS=$?
}

is_override_link() {
	local NAME="$1"; shift
	[ -L "$CHECKOUTS/$NAME" ] && [ "`readlink "$CHECKOUTS/$NAME"`" == "../../Packages/$NAME" ]
}

make_package_repo PkgA
make_package_repo PkgB
SHA_A=`git -C "$WORK/repos/PkgA" rev-parse main`
SHA_B=`git -C "$WORK/repos/PkgB" rev-parse main`

echo "Testing $TOOL"

# With CREATE_CHECKOUTS_SYMLINK

fresh_project 1
run_tool "PkgA $SHA_A PkgB $SHA_B" set-env-var
if [ $STATUS -eq 0 ] && is_override_link PkgA && is_override_link PkgB; then
	pass "set links the checkout of every overridden package"
else
	fail "set links the checkout of every overridden package"
fi

run_tool "PkgA $SHA_A PkgB $SHA_B" check
if [ $STATUS -eq 0 ] && echo "$OUTPUT" | grep -q "Verification result: PASS"; then
	pass "check passes after set"
else
	fail "check passes after set"
fi

rm -f "$CHECKOUTS/PkgB"
run_tool "PkgA $SHA_A PkgB $SHA_B" check
if [ $STATUS -ne 0 ] && echo "$OUTPUT" | grep -q "Verification result: FAIL"; then
	pass "check fails when an override's checkouts symlink is missing"
else
	fail "check fails when an override's checkouts symlink is missing"
fi

ln -s "../../Packages/PkgA" "$CHECKOUTS/PkgB"
run_tool "PkgA $SHA_A PkgB $SHA_B" check
if [ $STATUS -ne 0 ] && echo "$OUTPUT" | grep -q "Verification result: FAIL"; then
	pass "check fails when an override's checkouts symlink points elsewhere"
else
	fail "check fails when an override's checkouts symlink points elsewhere"
fi

fresh_project 1
run_tool "PkgA $SHA_A PkgB $SHA_B" set-env-var
rm -f "$PROJECT/.swiftpm_override/manifest"
run_tool "PkgA $SHA_A PkgB $SHA_B" check
if [ $STATUS -ne 0 ] && echo "$OUTPUT" | grep -q "No manifest found"; then
	pass "check fails when the manifest is missing"
else
	fail "check fails when the manifest is missing"
fi

fresh_project 1
run_tool "PkgA $SHA_A Absent? 1.0.0" set-env-var
if [ $STATUS -eq 0 ] && grep -q "^PkgA " "$PROJECT/.swiftpm_override/manifest" && [ ! -e "$CHECKOUTS/Absent" ] && [ ! -L "$CHECKOUTS/Absent" ]; then
	pass "set skips an absent optional package when SWIFTPM_OVERRIDE_CONFIG__PACKAGE_DIR is set"
else
	fail "set skips an absent optional package when SWIFTPM_OVERRIDE_CONFIG__PACKAGE_DIR is set"
fi

# Without CREATE_CHECKOUTS_SYMLINK

fresh_project 0
run_tool "PkgA $SHA_A PkgB $SHA_B" set-env-var
if [ $STATUS -eq 0 ] && [ ! -L "$CHECKOUTS/PkgA" ] && [ ! -L "$CHECKOUTS/PkgB" ]; then
	pass "set creates no checkouts symlinks when the option is disabled"
else
	fail "set creates no checkouts symlinks when the option is disabled"
fi

run_tool "PkgA $SHA_A PkgB $SHA_B" check
if [ $STATUS -eq 0 ] && echo "$OUTPUT" | grep -q "Verification result: PASS" && ! echo "$OUTPUT" | grep -q "linked from checkouts"; then
	pass "check does not verify symlinks when the option is disabled"
else
	fail "check does not verify symlinks when the option is disabled"
fi

# Pins in Package.resolved

# Recreates the project with PkgC tracked by branch and pinned in Package.resolved, then rewrites the branch so that the
# pinned commit no longer exists, as after a force push. Sets SHA_C_OLD and SHA_C_NEW.
stale_branch_pin_project() {
	local DIR="$WORK/repos/PkgC"

	rm -rf "$DIR" "$PROJECT"
	mkdir -p "$DIR/Sources/PkgC" "$PROJECT/$PACKAGE_DIR"
	cat > "$DIR/Package.swift" << PACKAGE
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "PkgC", products: [.library(name: "PkgC", targets: ["PkgC"])], targets: [.target(name: "PkgC")])
PACKAGE
	echo 'public let version = 1' > "$DIR/Sources/PkgC/PkgC.swift"
	git -C "$DIR" init -q -b feature
	git -C "$DIR" add -A
	git -C "$DIR" -c user.name=test -c user.email=test@example.com commit -q -m "Before force push"
	SHA_C_OLD=`git -C "$DIR" rev-parse feature`

	cat > "$PROJECT/$PACKAGE_DIR/Package.swift" << PACKAGE
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "Project", dependencies: [
	.package(url: "file://$DIR", branch: "feature"),
])
PACKAGE
	write_config 1
	# --disable-dependency-cache keeps the pinned commit out of the shared SwiftPM cache, where `set` would find it
	(cd "$PROJECT/$PACKAGE_DIR" && swift package resolve --disable-dependency-cache > /dev/null 2>&1) &&
		grep -q "$SHA_C_OLD" "$PROJECT/$PACKAGE_DIR/Package.resolved" || {
		echo "Error: failed to pin PkgC in $PROJECT" >&2
		exit 1
	}
	# Keep only the committed lockfile, as in a fresh clone of the project
	rm -rf "$PROJECT/$PACKAGE_DIR/.build"

	echo 'public let version = 2' > "$DIR/Sources/PkgC/PkgC.swift"
	git -C "$DIR" -c user.name=test -c user.email=test@example.com commit -q -a --amend -m "After force push"
	SHA_C_NEW=`git -C "$DIR" rev-parse feature`
	git -C "$DIR" reflog expire --expire=now --all
	git -C "$DIR" gc -q --prune=now
	if git -C "$DIR" cat-file -e "$SHA_C_OLD^{commit}" 2> /dev/null; then
		echo "Error: the pinned commit of PkgC still exists" >&2
		exit 1
	fi
}

stale_branch_pin_project
run_tool "PkgC $SHA_C_NEW" set-env-var
if [ $STATUS -eq 0 ] && [ "`git -C "$PROJECT/$PACKAGE_DIR/Packages/PkgC" rev-parse HEAD 2> /dev/null`" == "$SHA_C_NEW" ] && is_override_link PkgC; then
	pass "set overrides a package whose branch pin no longer exists"
else
	fail "set overrides a package whose branch pin no longer exists"
fi

stale_branch_pin_project
run_tool "PkgC? $SHA_C_NEW" set-env-var
if [ $STATUS -eq 0 ] && grep -q "^PkgC " "$PROJECT/.swiftpm_override/manifest" 2> /dev/null; then
	pass "set overrides an optional package whose branch pin no longer exists"
else
	fail "set overrides an optional package whose branch pin no longer exists"
fi

fresh_project 0
SHA_A_PINNED=`git -C "$WORK/repos/PkgA" rev-parse "1.0.0^{commit}"`
run_tool "PkgA $SHA_A" set-env-var
if [ $STATUS -eq 0 ] && grep -q "$SHA_A_PINNED" "$PROJECT/$PACKAGE_DIR/Package.resolved" && ! grep -q "$SHA_A" "$PROJECT/$PACKAGE_DIR/Package.resolved"; then
	pass "set leaves a version pin unchanged"
else
	fail "set leaves a version pin unchanged"
fi

echo
echo "$PASSED passed, $FAILED failed"
[ $FAILED -eq 0 ]
