#!/usr/bin/env bash
# Pure-Bash local bundler (platform-agnostic: works in any git repo or zip archive)
# Bundles src/lib/*, src/modules/*, and src/main.sh into a single self-contained dist/init.sh

set -Eeuo pipefail

ROOT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-${ROOT_DIR}/dist}"
OUT_FILE="${OUT_DIR}/init.sh"
SHA_FILE="${OUT_DIR}/init.sh.sha256"

# Determine version cleanly without assuming GitHub or even git presence
compute_version() {
    if [[ -n "${VPS_INIT_BUILD_VERSION:-}" ]]; then
        printf '%s\n' "$VPS_INIT_BUILD_VERSION"
        return 0
    fi
    if command -v git >/dev/null 2>&1 && git -C "$ROOT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        local ver
        ver="$(git -C "$ROOT_DIR" describe --tags --always 2>/dev/null || true)"
        if [[ -n "$ver" ]]; then
            printf '%s\n' "$ver"
            return 0
        fi
    fi
    printf 'zip-%s\n' "$(date -u +%Y%m%d)"
}

BUNDLE_FILES=(
    "src/lib/core.sh"
    "src/lib/validate.sh"
    "src/lib/ui.sh"
    "src/modules/01_system.sh"
    "src/modules/02_security.sh"
    "src/modules/03_network.sh"
    "src/modules/04_tools.sh"
    "src/modules/05_docker.sh"
)

VERSION="$(compute_version)"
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

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$OUT_DIR" && sha256sum "init.sh" > "$SHA_FILE")
fi

printf 'Built %s (version: %s, %s bytes)\n' "$OUT_FILE" "$VERSION" "$(wc -c < "$OUT_FILE" | xargs)"
