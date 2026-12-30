#!/usr/bin/env bash
# Pure-Bash local bundler (platform-agnostic: works in any git repo or zip archive)
# Bundles src/lib/*, src/modules/*, and src/main.sh into a single self-contained dist/init.sh

set -Eeuo pipefail

ROOT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-${ROOT_DIR}/dist}"
OUT_FILE="${OUT_DIR}/init.sh"
SHA_FILE="${OUT_DIR}/init.sh.sha256"

# A tracked artifact cannot embed the hash of the commit that contains it.
VERSION="${VPS_INIT_BUILD_VERSION:-$(cat "$ROOT_DIR/VERSION")}"
[[ "$VERSION" =~ ^[A-Za-z0-9._+-]+$ ]] || { echo "Invalid version" >&2; exit 1; }
if command -v sha256sum >/dev/null 2>&1; then
    SHA_COMMAND=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
    SHA_COMMAND=(shasum -a 256)
else
    echo "Need sha256sum or shasum to build the release." >&2
    exit 1
fi

BUNDLE_FILES=(
    "src/lib/core.sh"
    "src/lib/validate.sh"
    "src/lib/ssh.sh"
    "src/lib/ui.sh"
    "src/modules/01_system.sh"
    "src/modules/02_security.sh"
    "src/modules/03_network.sh"
    "src/modules/04_tools.sh"
    "src/modules/05_docker.sh"
)

mkdir -p "$OUT_DIR"

TMP_BUNDLE="$(mktemp)"
TMP_OUT="$(mktemp)"
trap 'rm -f "$TMP_BUNDLE" "$TMP_OUT"' EXIT

# Assemble bundled libraries & modules in deterministic order
for rel in "${BUNDLE_FILES[@]}"; do
    full="${ROOT_DIR}/${rel}"
    [[ -f "$full" ]] || { printf 'Missing source file: %s\n' "$full" >&2; exit 1; }
    {
        printf '# ============================================================================\n'
        printf '# BUNDLED: %s\n' "$rel"
        printf '# ============================================================================\n'
        # Strip leading shebang or shellcheck file-header line to keep output tidy
        awk 'NR == 1 && (/^#!/ || /^# shellcheck shell=bash/) { next } { print }' "$full"
        printf '\n'
    } >> "$TMP_BUNDLE"
done

# Inject bundled code into src/main.sh between @@VPS_INIT_BUNDLE_START@@ and @@VPS_INIT_BUNDLE_END@@
awk -v version="$VERSION" -v bundle_file="$TMP_BUNDLE" '
    /^VPS_INIT_VERSION=/ {
        printf "VPS_INIT_VERSION=\"${VPS_INIT_VERSION:-%s}\"\n", version
        next
    }
    /# @@VPS_INIT_BUNDLE_START@@/ {
        while ((getline line < bundle_file) > 0) print line
        close(bundle_file)
        skip = 1
        next
    }
    /# @@VPS_INIT_BUNDLE_END@@/ {
        skip = 0
        next
    }
    !skip { print }
' "${ROOT_DIR}/src/main.sh" > "$TMP_OUT"

# Syntax-check before committing output
bash -n "$TMP_OUT"

mv "$TMP_OUT" "$OUT_FILE"
chmod 0755 "$OUT_FILE"

(cd "$OUT_DIR" && "${SHA_COMMAND[@]}" init.sh) > "$SHA_FILE"

printf 'Built %s (version: %s, %s bytes)\n' "$OUT_FILE" "$VERSION" "$(wc -c < "$OUT_FILE" | xargs)"
