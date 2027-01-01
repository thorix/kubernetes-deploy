#!/usr/bin/env bash
# Tests for scripts/deploy-chaos.sh. No cluster and no network: helm and kubectl
# are stubs that record their arguments.
# Usage: scripts/test_deploy_chaos.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
LOG="$TMP/calls"
export LOG

mkdir -p "$TMP/bin" "$TMP/config/chaos/parakeet"
echo "replicaCount: 1" >"$TMP/config/chaos/parakeet/values.yaml"

cat >"$TMP/bin/helm" <<'STUB'
#!/usr/bin/env bash
echo "helm $*" >>"$LOG"
case "$1" in
  template) echo "secret-marker-in-manifest" ;;
  upgrade)
    echo "secret-marker-in-notes"
    [[ "$3" != "${HELM_FAIL:-}" ]] || exit 1
    ;;
esac
STUB
cat >"$TMP/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >>"$LOG"
case " $* " in
  *" get namespace "*) [[ -n "${NO_NAMESPACE:-}" ]] || echo "namespace/x" ;;
  *" diff "*)
    cat >/dev/null
    echo "secret-marker-in-diff"
    exit "${DIFF_RC:-0}"
    ;;
esac
STUB
chmod +x "$TMP/bin/helm" "$TMP/bin/kubectl"
export PATH="$TMP/bin:$PATH"

APPS="nvidia-device-plugin vault-secrets-operator parakeet ollama-nvidia"

fail() {
  echo "FAIL: $1"
  cat "$TMP/out" 2>/dev/null || true
  exit 1
}

# run <expected exit> <args...>
run() {
  local want="$1" rc=0
  shift
  : >"$LOG"
  "$ROOT/scripts/deploy-chaos.sh" "$@" >"$TMP/out" 2>&1 || rc=$?
  [[ $rc -eq $want ]] || fail "expected exit $want, got $rc for: $*"
  if grep -q secret-marker "$TMP/out"; then fail "manifest, diff or notes were printed"; fi
}

installed() { awk '$1 == "helm" && $2 == "upgrade" { print $4 }' "$LOG" | xargs; }

contexts_pinned() {
  # dependency and repo commands do not talk to a cluster but carry it too
  if grep '^helm ' "$LOG" | grep -v -- '--kube-context k3s-chaos' | grep -q .; then
    fail "helm call without --kube-context k3s-chaos"
  fi
  if grep '^kubectl ' "$LOG" | grep -v -- '--context k3s-chaos' | grep -q .; then
    fail "kubectl call without --context k3s-chaos"
  fi
}

status_before="$(git -C "$ROOT" status --porcelain --ignored)"

# (a) all apps, in order, on the chaos context only
run 0 --config-repo "$TMP/config"
[[ "$(installed)" == "$APPS" ]] || fail "(a) install order: $(installed)"
contexts_pinned
grep -q '^helm upgrade --install parakeet .* -n parakeet --create-namespace .*--wait --timeout 5m' "$LOG" \
  || fail "(a) upgrade flags"
first_upgrade="$(grep -n '^helm upgrade' "$LOG" | head -1 | cut -d: -f1)"
last_diff="$(grep -n '^kubectl .* diff ' "$LOG" | tail -1 | cut -d: -f1)"
[[ -n "$last_diff" && $last_diff -lt $first_upgrade ]] || fail "(a) diff must run before any install"
grep -q '^helm dependency build ' "$LOG" || fail "(a) no dependency build"
if grep '^helm dependency build ' "$LOG" | grep -qF " $ROOT/"; then fail "(a) dependency build in the checkout"; fi
echo "ok (a) install order and context"

# (b) value files: source file first, then the chaos overlay, no prod file
line="$(grep '^helm upgrade --install parakeet ' "$LOG")"
[[ "$line" == *"-f $ROOT/parakeet/values.yaml -f $TMP/config/chaos/parakeet/values.yaml"* ]] \
  || fail "(b) value file order: $line"
if grep -q 'values\.prod\.yaml' "$LOG"; then fail "(b) prod values used"; fi
echo "ok (b) value file order"

# (c) selected apps keep the install order, whatever order they are named in
run 0 --config-repo "$TMP/config" parakeet nvidia-device-plugin
[[ "$(installed)" == "nvidia-device-plugin parakeet" ]] || fail "(c) order: $(installed)"
echo "ok (c) selected apps"

# (d) usage errors call nothing
run 2 --config-repo "$TMP/no-such-dir"
[[ ! -s "$LOG" ]] || fail "(d) missing config repo still ran commands"
run 2 --config-repo "$TMP/config" parakeet no-such-app
[[ ! -s "$LOG" ]] || fail "(d) unknown app still ran commands"
run 2 --config-repo "$TMP/config" --kube-context other
[[ ! -s "$LOG" ]] || fail "(d) context flag accepted"
echo "ok (d) usage errors"

# (e) --dry-run never installs, and reports drift
run 0 --config-repo "$TMP/config" --dry-run
[[ -z "$(installed)" ]] || fail "(e) dry run installed"
contexts_pinned
for app in $APPS; do grep -qx "UNCHANGED $app" "$TMP/out" || fail "(e) no UNCHANGED $app"; done
DIFF_RC=1 run 0 --config-repo "$TMP/config" --dry-run parakeet
grep -qx 'CHANGED parakeet' "$TMP/out" || fail "(e) no CHANGED"
DIFF_RC=2 run 1 --config-repo "$TMP/config" --dry-run parakeet
grep -q '^ERROR parakeet' "$TMP/out" || fail "(e) diff error not reported"
NO_NAMESPACE=1 run 0 --config-repo "$TMP/config" --dry-run parakeet
grep -qx 'CHANGED parakeet' "$TMP/out" || fail "(e) new app should be CHANGED"
echo "ok (e) dry run"

# (f) a diff error does not block an install, a failed install stops the run
DIFF_RC=2 run 0 --config-repo "$TMP/config" parakeet
[[ "$(installed)" == "parakeet" ]] || fail "(f) install skipped after diff error"
HELM_FAIL=vault-secrets-operator run 1 --config-repo "$TMP/config"
[[ "$(installed)" == "nvidia-device-plugin vault-secrets-operator" ]] || fail "(f) did not stop: $(installed)"
echo "ok (f) failures"

[[ "$(git -C "$ROOT" status --porcelain --ignored)" == "$status_before" ]] || fail "(g) checkout was written to"
echo "ok (g) checkout untouched"
