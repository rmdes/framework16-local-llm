#!/usr/bin/env bash
# test_catalog.sh — pinned model downloads and the router preset, on a throwaway catalog (no network, no GPU).
#   - a download whose sha256 differs from the catalog's never becomes a model file
#   - the router preset lists exactly the downloaded models, by key, with their ngl
# Run: tests/test_catalog.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/src" "$tmp/models" "$tmp/cfg"
printf 'good model' > "$tmp/src/good.gguf"; printf 'tampered' > "$tmp/src/bad.gguf"; printf 'x' > "$tmp/src/nohash.gguf"
good="$(sha256sum "$tmp/src/good.gguf" | cut -d' ' -f1)"
cat > "$tmp/catalog" <<CAT
# comment line
good|good.gguf|file://$tmp/src/good.gguf|99|a note|$good
bad|bad.gguf|file://$tmp/src/bad.gguf|44|a note|$good
nohash|nohash.gguf|file://$tmp/src/nohash.gguf|7|old five-column row
absent|absent.gguf|file://$tmp/src/absent.gguf|99|never downloaded|$good
CAT
# XDG_CONFIG_HOME: keep the machine's ~/.config/fw16-llm/config (it sets MODELS_DIR) out of the test
export CATALOG="$tmp/catalog" MODELS_DIR="$tmp/models" FW16_HOME="$tmp" XDG_CONFIG_HOME="$tmp/cfg"
fail(){ echo "FAIL: $*"; exit 1; }

"$REPO/setup.sh" model good >/dev/null 2>&1 || fail "pinned download with the right hash was refused"
[ -f "$tmp/models/good.gguf" ] || fail "good.gguf missing after download"
if "$REPO/setup.sh" model bad >/dev/null 2>&1; then fail "hash mismatch was accepted"; fi
[ ! -e "$tmp/models/bad.gguf" ] && [ ! -e "$tmp/models/bad.gguf.part" ] || fail "mismatching download left on disk"
out="$("$REPO/setup.sh" model nohash 2>&1)"   # captured, not piped to grep -q (SIGPIPE under pipefail)
case "$out" in *"not verified"*) ;; *) fail "unpinned row must download with a warning";; esac

out="$("$REPO/setup.sh" verify)" || fail "verify failed on intact files: $out"
grep -q "^ok  *good " <<<"$out" && grep -q "^unpinned  *nohash " <<<"$out" || fail "verify output: $out"
printf 'corrupted' > "$tmp/models/good.gguf"
if "$REPO/setup.sh" verify >/dev/null; then fail "verify passed a corrupted file"; fi
printf 'good model' > "$tmp/models/good.gguf"

. "$REPO/bin/_common.sh"
write_router_preset "$tmp/preset.ini"
want="version = 1

[good]
model = $tmp/models/good.gguf
ngl = 99

[nohash]
model = $tmp/models/nohash.gguf
ngl = 7"
[ "$(cat "$tmp/preset.ini")" = "$want" ] || { echo "FAIL: preset:"; cat "$tmp/preset.ini"; exit 1; }
[ "$(model_ngl bad)" = 44 ] && [ -z "$(model_sha nohash)" ] && [ "$(model_sha good)" = "$good" ] || fail "catalog field parsing"
rm "$tmp"/models/*.gguf
if (write_router_preset "$tmp/empty.ini") 2>/dev/null; then fail "preset with no downloaded model must fail"; fi
echo "ok: pinned downloads, verify, router preset"
