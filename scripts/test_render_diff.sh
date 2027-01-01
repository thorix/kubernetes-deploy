#!/usr/bin/env bash
# Tests for scripts/render-diff.sh.
# Usage: scripts/test_render_diff.sh
# Some charts only render with the private overlays, so a config repo is needed:
# CONFIG_REPO=/abs/path, or a kubernetes-config checkout beside this repo (or
# beside the main checkout when run from a worktree).
# Needs helm; charts with remote dependencies need network access.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

config="${CONFIG_REPO:-}"
if [[ -z "$config" ]]; then
  main="$(dirname "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)")"
  for dir in "$ROOT/../kubernetes-config" "$main/../kubernetes-config"; do
    if [[ -d "$dir" ]]; then config="$dir"; break; fi
  done
fi
if [[ ! -d "$config" ]]; then
  echo "test_render_diff: no config repo found, set CONFIG_REPO" >&2
  exit 2
fi
extra=(--config-repo "$(cd "$config" && pwd)")

fail() {
  echo "FAIL: $1"
  grep -E '^(CHANGED|ERROR)' "$TMP/out" || true
  exit 1
}

# (a) working tree against HEAD: nothing changed
if [[ -n "$(git -C "$ROOT" status --porcelain -- . ':!scripts')" ]]; then
  echo "note: charts have uncommitted changes, case (a) expects none"
fi
before="$(git -C "$ROOT" worktree list)"
rc=0
"$ROOT/scripts/render-diff.sh" HEAD "${extra[@]}" >"$TMP/out" || rc=$?
[[ $rc -eq 0 ]] || fail "(a) expected exit 0, got $rc"
if grep -q '^CHANGED' "$TMP/out"; then fail "(a) unexpected CHANGED"; fi
grep -q '^SKIP ' "$TMP/out" || fail "(a) external charts should be listed as SKIP"
[[ "$(git -C "$ROOT" worktree list)" == "$before" ]] || fail "(a) temp worktree left behind"
echo "ok (a) HEAD renders unchanged"

# (b) a label change in simple-service is reported for its consumers
git clone -q --local --no-hardlinks "$ROOT" "$TMP/repo"
mkdir -p "$TMP/repo/scripts"
cp "$ROOT/scripts/render-diff.sh" "$ROOT/scripts/value_files.py" "$TMP/repo/scripts/"
sed -i '0,/^  labels:$/s//  labels:\n    render-diff-test: "1"/' "$TMP/repo/simple-service/templates/service.yaml"
grep -q render-diff-test "$TMP/repo/simple-service/templates/service.yaml" || fail "(b) could not edit service.yaml"
rc=0
"$TMP/repo/scripts/render-diff.sh" HEAD "${extra[@]}" >"$TMP/out" || rc=$?
[[ $rc -eq 1 ]] || fail "(b) expected exit 1, got $rc"
grep -q '^CHANGED litellm/' "$TMP/out" || fail "(b) no CHANGED line for litellm"
if grep -q '^ERROR' "$TMP/out"; then fail "(b) unexpected ERROR"; fi
echo "ok (b) label change reported"

# (c) --show prints the rendered diff
rc=0
"$TMP/repo/scripts/render-diff.sh" HEAD --show "${extra[@]}" >"$TMP/out" || rc=$?
[[ $rc -eq 1 ]] || fail "(c) expected exit 1, got $rc"
grep -q '^+.*render-diff-test' "$TMP/out" || fail "(c) diff does not show the added label"
echo "ok (c) --show prints the diff"

# (d) a bad ref is a usage error, not a clean result
rc=0
"$ROOT/scripts/render-diff.sh" no-such-ref "${extra[@]}" >"$TMP/out" 2>&1 || rc=$?
[[ $rc -eq 2 ]] || fail "(d) expected exit 2, got $rc"
grep -q 'unknown ref' "$TMP/out" || fail "(d) wrong reason for exit 2"
echo "ok (d) bad ref rejected"

# (e) a chart with a remote dependency can be re-rendered and reports a change
git -C "$TMP/repo" checkout -q -- simple-service
cat >"$TMP/repo/haystack/templates/render-diff-test.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: render-diff-test
YAML
rc=0
"$TMP/repo/scripts/render-diff.sh" HEAD "${extra[@]}" >"$TMP/out" 2>"$TMP/err" || rc=$?
[[ $rc -eq 1 ]] || fail "(e) expected exit 1, got $rc"
grep -q '^CHANGED haystack/' "$TMP/out" || fail "(e) no CHANGED line for haystack"
echo "ok (e) dependency chart change reported"

# (f) a missing config repo is an error unless --no-config is given.
# $TMP/repo has no ../kubernetes-config, so the default does not exist.
git -C "$TMP/repo" clean -qfd -- haystack
for args in "" "--config-repo $TMP/no-such-dir"; do
  rc=0
  # shellcheck disable=SC2086  # split into flag and value on purpose
  "$TMP/repo/scripts/render-diff.sh" HEAD $args >"$TMP/out" 2>"$TMP/err" || rc=$?
  [[ $rc -eq 2 ]] || fail "(f) expected exit 2 for '${args:-default}', got $rc"
  grep -q 'config repo not found' "$TMP/err" || fail "(f) wrong reason for '${args:-default}'"
done
rc=0
"$TMP/repo/scripts/render-diff.sh" HEAD --no-config >"$TMP/out" 2>"$TMP/err" || rc=$?
[[ $rc -ne 2 ]] || fail "(f) --no-config should render"
grep -q '^SKIP ' "$TMP/out" || fail "(f) --no-config produced no results"
echo "ok (f) missing config repo rejected"

# (g) random fields are masked and reported; random-to-fixed is a change
probe="$TMP/repo/simple-service/templates/render-diff-random.yaml"
cat >"$probe" <<'YAML'
{{- if eq .Release.Name "echo" }}
{{- $password := randAlphaNum 24 }}
apiVersion: v1
kind: Secret
metadata:
  name: render-diff-random
  annotations:
    checksum/password: {{ $password | sha256sum }}
stringData:
  password: {{ $password | quote }}
{{- end }}
YAML
git -C "$TMP/repo" add simple-service/templates/render-diff-random.yaml
TZ=UTC git -C "$TMP/repo" -c user.name=test -c user.email=test@example.com \
  -c core.hooksPath=/dev/null commit -qm probe
rc=0
"$TMP/repo/scripts/render-diff.sh" HEAD "${extra[@]}" >"$TMP/out" || rc=$?
[[ $rc -eq 0 ]] || fail "(g) random on both sides: expected exit 0, got $rc"
grep -q '^NOISE echo/simple-service#0 2 field(s) masked$' "$TMP/out" || fail "(g) masking not reported"
sed -i 's/randAlphaNum 24/print "fixed-value"/' "$probe"
rc=0
"$TMP/repo/scripts/render-diff.sh" HEAD "${extra[@]}" >"$TMP/out" || rc=$?
[[ $rc -eq 1 ]] || fail "(g) random to fixed: expected exit 1, got $rc"
grep -q '^CHANGED echo/' "$TMP/out" || fail "(g) random to fixed not reported"
echo "ok (g) random fields masked, random to fixed reported"

# (values) value file order, asserted directly
python3 -I - "$ROOT/scripts" <<'PY' || { echo "FAIL: (values) value file order"; exit 1; }
import sys

sys.path.insert(0, sys.argv[1])
sys.dont_write_bytecode = True
from value_files import value_files

listed = {"valuesFiles": ["values.yaml", "../x/extra.yaml"]}
cases = [
    # chart is the app directory, below it, or elsewhere
    (("a", "a", {}, "rye", True),
     ["values.yaml", "values.prod.yaml", "$config/rye/a/values.yaml"]),
    (("a", "a/sub/chart", {}, "rye", True),
     ["values.yaml", "../../values.prod.yaml", "$config/rye/a/values.yaml"]),
    (("a", "shared", listed, "rye", True),
     ["values.yaml", "../x/extra.yaml", "../a/values.prod.yaml",
      "$config/rye/a/values.yaml", "$config/rye/a/extra.yaml"]),
    (("a", "shared", listed, "rye", False),
     ["values.yaml", "../x/extra.yaml", "../a/values.prod.yaml"]),
    (("a", "a", {}, "chaos", True), ["values.yaml", "$config/chaos/a/values.yaml"]),
    (("a", "shared", {"valuesFiles": ["../a/values.yaml"]}, "chaos", True),
     ["../a/values.yaml", "$config/chaos/a/values.yaml"]),
]
for args, want in cases:
    got = value_files(*args)
    if got != want:
        sys.exit(f"{args}: {got} != {want}")
PY
echo "ok (values) value file order"

# (h) validate.sh picks up the second cluster's deploy.chaos.yaml. Only the
# report line is checked: the kubectl step has no cluster to talk to on purpose.
KUBECONFIG=/dev/null "$ROOT/scripts/validate.sh" parakeet >"$TMP/out" 2>&1 || true
grep -q 'Deploy file: deploy\.chaos\.yaml' "$TMP/out" || fail "(h) validate.sh did not validate parakeet/deploy.chaos.yaml"
echo "ok (h) validate.sh finds deploy.chaos.yaml"

# (h2) naming an app bypasses find_apps, so also check that a run with no
# argument lists an app that has only deploy.chaos.yaml.
[[ ! -e "$ROOT/parakeet/deploy.yaml" ]] || fail "(h2) parakeet has a deploy.yaml, pick another app"
KUBECONFIG=/dev/null "$ROOT/scripts/validate.sh" >"$TMP/out" 2>&1 || true
grep -q 'Validating: parakeet ' "$TMP/out" || fail "(h2) validate.sh with no argument did not list parakeet"
echo "ok (h2) validate.sh with no argument lists chaos-only apps"

# (chaos-glob) deploy-chaos.sh has a fixed app list, so the set of
# deploy.chaos.yaml files must be exactly these apps.
want="nvidia-device-plugin/deploy.chaos.yaml
ollama-nvidia/deploy.chaos.yaml
parakeet/deploy.chaos.yaml
vault-secrets-operator/deploy.chaos.yaml"
got="$(git -C "$ROOT" ls-files '*deploy.chaos.yaml' | LC_ALL=C sort)"
if [[ "$got" != "$want" ]]; then
  echo "FAIL: (chaos-glob) tracked deploy.chaos.yaml files differ (< expected, > tracked)"
  diff <(echo "$want") <(echo "$got") || true
  exit 1
fi
echo "ok (chaos-glob) only the expected apps have deploy.chaos.yaml"
