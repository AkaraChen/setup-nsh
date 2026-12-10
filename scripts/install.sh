#!/usr/bin/env bash
set -euo pipefail

REPOSITORY="longbridge/nsh"

fail() {
  echo "::error::setup-nsh: $*" >&2
  exit 1
}

emit_output() {
  local key="$1"
  local value="$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$key" "$value" >> "$GITHUB_OUTPUT"
  fi
}

tag="${NSH_TAG:?NSH_TAG is required}"
asset="${NSH_ASSET:?NSH_ASSET is required}"
install_dir="${NSH_INSTALL_DIR:?NSH_INSTALL_DIR is required}"
components="${NSH_COMPONENTS:-}"
local_hit="${NSH_LOCAL_HIT:-false}"
cache_hit="${NSH_CACHE_HIT:-false}"

nsh_bin="${install_dir}/bin/nsh"

compute_sha256() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print tolower($1)}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$file" | awk '{print tolower($NF)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print tolower($1)}'
  else
    fail "no SHA-256 tool found (expected sha256sum, openssl, or shasum)"
  fi
}

if [ ! -x "$nsh_bin" ]; then
  url="https://github.com/${REPOSITORY}/releases/download/${tag}/${asset}"
  work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/setup-nsh.XXXXXX")"
  trap 'rm -rf "$work"' EXIT

  archive="${work}/${asset}"
  checksum_file="${work}/${asset}.sha256"

  curl_opts=(
    --proto '=https'
    --tlsv1.2
    -fsSL
    --retry 5
    --retry-delay 2
    --retry-connrefused
    --connect-timeout 15
  )

  echo "Downloading ${url}"
  # Fetch the tiny .sha256 concurrently with the main archive to hide its RTT.
  curl "${curl_opts[@]}" "${url}.sha256" -o "$checksum_file" &
  sha_pid=$!

  if ! curl "${curl_opts[@]}" "$url" -o "$archive"; then
    wait "$sha_pid" 2>/dev/null || true
    fail "failed to download ${url}"
  fi
  wait "$sha_pid" || fail "failed to download ${url}.sha256"

  expected="$(awk '{print tolower($1); exit}' "$checksum_file")"
  actual="$(compute_sha256 "$archive")"
  if [ -z "$expected" ] || [ "$actual" != "$expected" ]; then
    fail "SHA-256 mismatch for ${asset}: expected '${expected}', got '${actual}'"
  fi

  extract_dir="${work}/extract"
  mkdir -p "$extract_dir"
  if command -v pigz >/dev/null 2>&1; then
    pigz -dc "$archive" | tar -xf - -C "$extract_dir" || fail "failed to extract ${asset}"
  else
    tar -xzf "$archive" -C "$extract_dir" || fail "failed to extract ${asset}"
  fi

  [ -f "${extract_dir}/nsh/bin/nsh" ] || fail "${asset} does not contain nsh/bin/nsh"
  chmod +x "${extract_dir}/nsh/bin/"*

  mkdir -p "$(dirname "$install_dir")"
  rm -rf "$install_dir"
  if ! mv "${extract_dir}/nsh" "$install_dir" 2>/dev/null; then
    # Handle a concurrent runner job populating the exact same cache directory.
    if [ ! -x "$nsh_bin" ]; then
      fail "failed to install NSH into ${install_dir}"
    fi
  fi
else
  echo "Using cached NSH at ${install_dir}"
fi

if [ -n "${GITHUB_PATH:-}" ]; then
  printf '%s\n' "${install_dir}/bin" >> "$GITHUB_PATH"
fi

# Install requested components unless we got an exact cache hit (local or Actions cache).
if [ -n "$components" ] && [ "$local_hit" != "true" ] && [ "$cache_hit" != "true" ]; then
  echo "Installing NSH components: ${components}"
  # shellcheck disable=SC2086
  set -- $components
  attempt=1
  while true; do
    if "$nsh_bin" component add "$@"; then
      break
    fi
    if [ "$attempt" -ge 3 ]; then
      fail "failed to install NSH components: ${components}"
    fi
    echo "Retrying nsh component add (attempt $((attempt + 1)) of 3)..." >&2
    sleep $((attempt * 2))
    attempt=$((attempt + 1))
  done
fi

full_version="$("$nsh_bin" --version)"
echo "$full_version"

# Extract semver (second whitespace-delimited token of `nsh 0.9.0 (...)`).
short_version="$(printf '%s' "$full_version" | awk '{print $2}')"

effective_cache_hit="false"
if [ "$local_hit" = "true" ] || [ "$cache_hit" = "true" ]; then
  effective_cache_hit="true"
fi

emit_output "version" "$short_version"
emit_output "nsh-version" "$full_version"
emit_output "cache-hit" "$effective_cache_hit"
