#!/usr/bin/env bash
# Deploy the chaos cluster's apps with Helm. That cluster runs no Argo CD: rerun
# this after merging a chaos change.
#
# Usage: scripts/deploy-chaos.sh [--config-repo PATH] [--dry-run] [APP...]
#
# The config repo defaults to ../kubernetes-config beside the repo root and must
# exist, with chaos/<app>/values.yaml for every app being deployed: the base
# values alone would overwrite a working install. Each app is read from
# <app>/deploy.chaos.yaml. With no APP, all are deployed. --dry-run only reports
# which apps differ from the cluster.
#
# Rendered manifests, diffs, chart notes and the errors of helm template and
# upgrade are never printed, since they can hold private values. A failure prints
# the command to rerun by hand.
#
# Exit: 0 done, 1 an app failed, 2 usage or setup error.
set -euo pipefail

# Hard-coded on purpose: every helm and kubectl call names this context.
readonly CONTEXT=k3s-chaos
# Install order. The device plugin creates the dictation-critical PriorityClass
# and advertises the GPU; vault-secrets-operator brings CRDs the apps use.
readonly APPS=(nvidia-device-plugin vault-secrets-operator parakeet ollama-nvidia)

# These would point helm at another cluster despite --kube-context.
unset HELM_KUBEAPISERVER HELM_KUBETOKEN HELM_KUBECAFILE HELM_KUBETLS_SERVER_NAME \
  HELM_KUBEINSECURE_SKIP_TLS_VERIFY HELM_KUBEASUSER HELM_KUBEASGROUPS

usage() {
  echo "usage: deploy-chaos.sh [--config-repo PATH] [--dry-run] [APP...]" >&2
  echo "apps: ${APPS[*]}" >&2
  exit 2
}

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
config_repo="$ROOT/../kubernetes-config"
dry_run=0
wanted=" "
while [[ $# -gt 0 ]]; do
  case "$1" in
    --config-repo) [[ $# -ge 2 ]] || usage; config_repo="$2"; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    -*) usage ;;
    *)
      [[ " ${APPS[*]} " == *" $1 "* ]] || { echo "deploy-chaos: unknown app: $1" >&2; usage; }
      wanted+="$1 "
      shift
      ;;
  esac
done
[[ -d "$config_repo" ]] || { echo "deploy-chaos: config repo not found: $config_repo" >&2; exit 2; }
config_repo="$(cd "$config_repo" && pwd)"

selected=()
for app in "${APPS[@]}"; do
  if [[ "$wanted" == " " || "$wanted" == *" $app "* ]]; then selected+=("$app"); fi
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

# Private helm repository state: the user's repository list is left alone.
dependency_helm() {
  HELM_CACHE_HOME="$tmp/helm/cache" HELM_CONFIG_HOME="$tmp/helm/config" \
    HELM_REPOSITORY_CONFIG="$tmp/helm/repositories.yaml" \
    HELM_REPOSITORY_CACHE="$tmp/helm/repository" HELM_CONTENT_CACHE="$tmp/helm/content" \
    helm "$@" --kube-context "$CONTEXT"
}

# Read one app's deploy file. Prints: namespace, chart directory, dependency
# repository URLs ("-" for no dependencies), then the value files that exist.
plan() {
  python3 -I - "$ROOT" "$config_repo" "$1" <<'PY'
import os
import sys

import yaml

root, config_repo, app = sys.argv[1:]
sys.path.insert(0, f"{root}/scripts")
sys.dont_write_bytecode = True
from value_files import value_files


def die(reason):
    sys.exit(f"deploy-chaos: {app}: {reason}")


# Without it the base values (deny-all network policy, default Vault address)
# would replace a working install.
if not os.path.isfile(f"{config_repo}/chaos/{app}/values.yaml"):
    die(f"missing overlay {config_repo}/chaos/{app}/values.yaml")


with open(f"{root}/{app}/deploy.chaos.yaml") as fh:
    doc = yaml.safe_load(fh)
sources = doc.get("helm") or []
# One Helm release per app, so one in-repo chart per app.
if len(sources) != 1 or {"chart", "repoURL", "fileParameters"} & sources[0].keys():
    die("deploy.chaos.yaml needs exactly one in-repo chart source, without fileParameters")
src = sources[0]
chart_path = src.get("path", app)
chart_dir = os.path.normpath(f"{root}/{chart_path}")
try:
    with open(f"{chart_dir}/Chart.yaml") as fh:
        deps = yaml.safe_load(fh).get("dependencies") or []
except OSError:
    die("no chart at path")
urls = [d.get("repository", "") for d in deps]
print(doc.get("namespace") or app)
print(chart_dir)
print(" ".join(u for u in urls if u.startswith(("https://", "http://"))) if deps else "-")
for ref in value_files(app, chart_path, src, "chaos", True):
    if ref.startswith("$config/"):
        path = f"{config_repo}/{ref[len('$config/'):]}"
    else:
        path = os.path.normpath(f"{chart_dir}/{ref}")
    # Missing value files are skipped, as the ApplicationSet does.
    if os.path.isfile(path):
        print(path)
PY
}

# Read every deploy file and overlay before helm or kubectl runs at all.
declare -A namespace chart source_chart repos
for app in "${selected[@]}"; do
  plan "$app" >"$tmp/$app.plan" || exit 2
  mapfile -t lines <"$tmp/$app.plan"
  namespace[$app]="${lines[0]}"
  chart[$app]="${lines[1]}"
  source_chart[$app]="${lines[1]}"
  repos[$app]="${lines[2]}"
  : >"$tmp/$app.values"
  for file in "${lines[@]:3}"; do printf -- '-f\n%s\n' "$file" >>"$tmp/$app.values"; done
done

for app in "${selected[@]}"; do
  if [[ "${repos[$app]}" != "-" ]]; then
    # Build in a copy, so nothing is written into the checkout.
    cp -R "${chart[$app]}" "$tmp/$app.chart"
    chart[$app]="$tmp/$app.chart"
    read -ra urls <<<"${repos[$app]}"
    n=0
    for url in "${urls[@]}"; do
      n=$((n + 1))
      dependency_helm repo add --force-update "dep$n" "$url" >/dev/null \
        || { echo "ERROR $app (helm repo add failed)" >&2; exit 1; }
    done
    dependency_helm dependency build "${chart[$app]}" >/dev/null \
      || { echo "ERROR $app (helm dependency build failed)" >&2; exit 1; }
  fi
done

# The helm command to run by hand when debugging. Its output is not filtered.
# It names the chart in the checkout, since the temp copy is removed on exit.
manual() {
  local verb="$1" app="$2" dir="${source_chart[$2]}" values cmd
  mapfile -t values <"$tmp/$app.values"
  if [[ "$verb" == upgrade ]]; then
    cmd=(helm upgrade --install "$app" "$dir" -n "${namespace[$app]}" --create-namespace
      --kube-context "$CONTEXT" --wait --timeout 5m "${values[@]}")
  else
    cmd=(helm template "$app" "$dir" -n "${namespace[$app]}" --no-hooks
      --kube-context "$CONTEXT" "${values[@]}")
  fi
  if [[ "${repos[$app]}" != "-" ]]; then
    printf 'helm dependency build %q && ' "$dir"
  fi
  printf '%q ' "${cmd[@]}"
}

hint() {
  echo "to see why, run: $1" >&2
}

# Print CHANGED or UNCHANGED for one app. Returns 1 if it cannot tell.
drift() {
  local app="$1" ns="${namespace[$1]}" values found rc=0
  mapfile -t values <"$tmp/$app.values"
  # Helm errors quote values, so they are not echoed.
  helm template "$app" "${chart[$app]}" -n "$ns" --no-hooks --kube-context "$CONTEXT" \
    "${values[@]}" >"$tmp/$app.yaml" 2>/dev/null \
    || { echo "ERROR $app (helm template failed)"; hint "$(manual template "$app")"; return 1; }
  found="$(kubectl --context "$CONTEXT" get namespace "$ns" --ignore-not-found -o name)" \
    || { echo "ERROR $app (cannot reach the cluster)"; return 1; }
  # kubectl diff cannot dry-run into a namespace that does not exist yet.
  if [[ -z "$found" ]]; then
    echo "CHANGED $app"
    return 0
  fi
  kubectl --context "$CONTEXT" -n "$ns" diff -f - <"$tmp/$app.yaml" >/dev/null 2>&1 || rc=$?
  case $rc in
    0) echo "UNCHANGED $app" ;;
    1) echo "CHANGED $app" ;;
    *)
      echo "ERROR $app (kubectl diff failed)"
      hint "$(manual template "$app")| kubectl --context $CONTEXT -n $ns diff -f -"
      return 1
      ;;
  esac
}

failed=0
for app in "${selected[@]}"; do
  drift "$app" || failed=1
done
if [[ $dry_run -eq 1 ]]; then exit "$failed"; fi

# A failed preview does not block: on a new cluster, a diff can fail on CRDs that
# an earlier app in this run installs.
for app in "${selected[@]}"; do
  mapfile -t values <"$tmp/$app.values"
  echo "deploying $app"
  # Chart notes on stdout can quote values.
  helm upgrade --install "$app" "${chart[$app]}" -n "${namespace[$app]}" --create-namespace \
    --kube-context "$CONTEXT" --wait --timeout 5m "${values[@]}" >/dev/null 2>&1 \
    || { echo "ERROR $app (helm upgrade failed)" >&2; hint "$(manual upgrade "$app")"; exit 1; }
  echo "deployed $app"
done
