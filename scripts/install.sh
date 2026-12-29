#!/usr/bin/env bash
# scripts/install.sh — Pure user-space bootstrapper for Yggdrasil (ygg) on Unix/Linux/macOS
set -euo pipefail

echo "==> Installing Yggdrasil (ygg)..."

# 1. Ensure user-space directory ~/.local/bin exists and is in PATH
mkdir -p "$HOME/.local/bin"
export PATH="$HOME/.local/bin:$PATH"

# 2. Check or install mise (user-space polyglot runtime manager)
if ! command -v mise >/dev/null 2>&1; then
    echo "==> mise not found, installing mise (user-space)..."
    curl -fsSL https://mise.run | sh
fi

# Activate mise shims in current subshell
if command -v mise >/dev/null 2>&1; then
    eval "$(mise activate bash --shims 2>/dev/null || true)"
elif [ -x "$HOME/.local/bin/mise" ]; then
    eval "$("$HOME/.local/bin/mise" activate bash --shims 2>/dev/null || true)"
fi

# 3. Ensure nushell is installed via mise
if ! command -v nu >/dev/null 2>&1; then
    echo "==> Installing nushell via mise..."
    mise use -g nushell
    eval "$(mise activate bash --shims 2>/dev/null || true)"
fi

if ! command -v nu >/dev/null 2>&1; then
    echo "Error: failed to install or locate nushell ('nu')." >&2
    exit 1
fi

# 4. Install or update ygg engine in ~/.ygg/.engine
#    YGG_CHANNEL=stable (default): latest v<semver> release archive verified with SHA256
#    YGG_CHANNEL=main: tip of main branch (git clone / fast-forward)
YGG_DIR="${YGG_HOME:-$HOME/.ygg}"
ENGINE_DIR="${YGG_DIR}/.engine"
YGG_REPO="gidragir/ygg"
YGG_CHANNEL="${YGG_CHANNEL:-stable}"
case "$YGG_CHANNEL" in
    stable|main) ;;
    *) echo "Error: YGG_CHANNEL must be 'stable' or 'main' (got '$YGG_CHANNEL')." >&2; exit 1 ;;
esac

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        echo "Error: sha256sum or shasum is required to verify release checksums." >&2
        exit 1
    fi
}

mkdir -p "$YGG_DIR"
if [ -d "${ENGINE_DIR}/.git" ] && [ -n "$(git -C "${ENGINE_DIR}" status --porcelain --untracked-files=no)" ]; then
    echo "==> ${ENGINE_DIR} has uncommitted changes, leaving the engine as is." >&2
    YGG_CHANNEL=keep
fi

if [ "$YGG_CHANNEL" = "stable" ]; then
    if [ -n "${YGG_VERSION:-}" ]; then
        YGG_TAG="v${YGG_VERSION#v}"
    else
        YGG_TAG="$(curl -fsSL "https://api.github.com/repos/${YGG_REPO}/releases/latest" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)"
    fi
    if [ -z "$YGG_TAG" ]; then
        echo "Error: failed to resolve latest stable ygg release tag." >&2
        exit 1
    fi

    ASSET="ygg-${YGG_TAG}.tar.gz"
    BASE_URL="https://github.com/${YGG_REPO}/releases/download/${YGG_TAG}"
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT

    echo "==> Downloading ygg ${YGG_TAG} and checksums.txt..."
    curl -fsSL "${BASE_URL}/${ASSET}" -o "${TMP_DIR}/${ASSET}"
    curl -fsSL "${BASE_URL}/checksums.txt" -o "${TMP_DIR}/checksums.txt"

    EXPECTED_SHA="$(awk -v f="$ASSET" '$2 == f || $2 == ("*" f) { print tolower($1); exit }' "${TMP_DIR}/checksums.txt")"
    if [ -z "$EXPECTED_SHA" ]; then
        echo "Error: checksum entry for '${ASSET}' not found in checksums.txt." >&2
        exit 1
    fi
    ACTUAL_SHA="$(sha256_file "${TMP_DIR}/${ASSET}" | tr '[:upper:]' '[:lower:]')"
    if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
        echo "Error: SHA256 verification failed for ${ASSET} (expected ${EXPECTED_SHA}, got ${ACTUAL_SHA})." >&2
        exit 1
    fi
    echo "==> SHA256 verified (${ACTUAL_SHA})"

    EXTRACT_DIR="${TMP_DIR}/extract"
    mkdir -p "$EXTRACT_DIR"
    tar -xzf "${TMP_DIR}/${ASSET}" -C "$EXTRACT_DIR" --strip-components=1
    rm -rf "${ENGINE_DIR}"
    mv "$EXTRACT_DIR" "${ENGINE_DIR}"
elif [ "$YGG_CHANNEL" = "main" ]; then
    if [ ! -d "${ENGINE_DIR}/.git" ]; then
        echo "==> Cloning ygg engine to ${ENGINE_DIR}..."
        rm -rf "${ENGINE_DIR}"
        git clone --quiet "https://github.com/${YGG_REPO}.git" "${ENGINE_DIR}"
    else
        echo "==> Updating existing ygg engine in ${ENGINE_DIR}..."
        git -C "${ENGINE_DIR}" fetch --quiet --tags --force origin
    fi
    echo "==> Using ygg main branch"
    git -C "${ENGINE_DIR}" checkout --quiet main
    git -C "${ENGINE_DIR}" merge --quiet --ff-only origin/main
fi

# 5. Create user-space shim in ~/.local/bin/ygg
echo "==> Creating shim in $HOME/.local/bin/ygg..."
chmod +x "${ENGINE_DIR}/bin/ygg"
ln -sfn "${ENGINE_DIR}/bin/ygg" "$HOME/.local/bin/ygg"

echo ""
echo "✅ Yggdrasil installed successfully!"
echo "Make sure '$HOME/.local/bin' is in your PATH."
