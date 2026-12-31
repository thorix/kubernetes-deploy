#!/usr/bin/env bash
# Show which in-repo Helm sources render differently between a git ref and the
# working tree, mirroring argocd/templates/applicationset.yaml.
#
# Usage: scripts/render-diff.sh <base-ref> [--cluster rye]
#          [--config-repo /abs/path/to/config-repo | --no-config] [--show]
#
# The config repo defaults to ../kubernetes-config beside the repo root and must
# exist. --no-config renders without overlays. A single app's missing overlay
# file is always skipped.
#
# Output (stdout):
#   CHANGED <app>/<path>#<n>   source <n> of the app's deploy file renders differently
#   SKIP <app>/...             not rendered (external chart or repository)
#   NOISE <app>/... <n> ...    fields random on both sides, left uncompared
#   ERROR <app>/...            could not be rendered
# --show adds a unified diff of the rendered manifests after each CHANGED line.
# Manifests can hold private values: do not redirect them into a repository.
#
# Exit: 0 no differences, 1 CHANGED or ERROR, 2 usage or setup error.
# Network is used only to fetch declared chart dependencies, into a temp dir.
set -euo pipefail
# Any unhandled setup failure is exit 2: exit 1 means findings.
trap 'exit 2' ERR

usage() {
  echo "usage: render-diff.sh <base-ref> [--cluster NAME] [--config-repo DIR | --no-config] [--show]" >&2
  exit 2
}

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
base_ref=""
cluster="rye"
config_repo=""
show=0
no_config=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cluster) [[ $# -ge 2 ]] || usage; cluster="$2"; shift 2 ;;
    --config-repo) [[ $# -ge 2 ]] || usage; config_repo="$2"; shift 2 ;;
    --no-config) no_config=1; shift ;;
    --show) show=1; shift ;;
    -*) usage ;;
    *) [[ -z "$base_ref" ]] || usage; base_ref="$1"; shift ;;
  esac
done
[[ -n "$base_ref" ]] || usage

if [[ $no_config -eq 1 ]]; then
  [[ -z "$config_repo" ]] || usage
else
  config_repo="${config_repo:-$ROOT/../kubernetes-config}"
  [[ -d "$config_repo" ]] || {
    echo "render-diff: config repo not found: $config_repo (--config-repo DIR or --no-config)" >&2
    exit 2
  }
  config_repo="$(cd "$config_repo" && pwd)"
fi

commit="$(git -C "$ROOT" rev-parse --verify --quiet "${base_ref}^{commit}")" \
  || { echo "render-diff: unknown ref: $base_ref" >&2; exit 2; }

tmp="$(mktemp -d)"
# shellcheck disable=SC2317  # invoked by the EXIT trap
cleanup() {
  git -C "$ROOT" worktree remove --force "$tmp/base" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

git -C "$ROOT" worktree add --quiet --detach "$tmp/base" "$commit"

# The head side is a copy of the working tree (tracked and untracked, not
# ignored), so "helm dependency build" never writes into the checkout.
mkdir "$tmp/head"
git -C "$ROOT" ls-files -z --cached --others --exclude-standard |
  (cd "$ROOT" && while IFS= read -r -d '' f; do
    if [[ -e "$f" || -L "$f" ]]; then printf '%s\0' "$f"; fi
  done | xargs -0 -r cp -P --parents -t "$tmp/head")

rc=0
python3 -I - "$tmp" "$cluster" "$config_repo" "$show" <<'PY' || rc=$?
import difflib
import glob
import hashlib
import os
import shutil
import subprocess
import sys
import traceback


def crash(kind, value, tb):
    # Exit 2, not 1: a crash is not a finding. Messages can quote values.
    frame = traceback.extract_tb(tb)[-1]
    print(f"render-diff: internal error {kind.__name__} at line {frame.lineno}", file=sys.stderr)
    sys.stderr.flush()
    os._exit(2)


sys.excepthook = crash

import yaml

tmp, cluster, config_repo, show = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"

# Private helm state: the user's repository list and cache are left alone.


env = dict(
    os.environ,
    HELM_CACHE_HOME=f"{tmp}/helm/cache",
    HELM_CONFIG_HOME=f"{tmp}/helm/config",
    HELM_REPOSITORY_CONFIG=f"{tmp}/helm/repositories.yaml",
    HELM_REPOSITORY_CACHE=f"{tmp}/helm/repository",
    HELM_CONTENT_CACHE=f"{tmp}/helm/content",
)


def helm(*args):
    # Output is captured and never echoed on failure: helm errors quote values.
    return subprocess.run(["helm", *args], env=env, capture_output=True, text=True)


def plan(tree):
    """Return {(app, index): source info} and a list of unreadable deploy files."""
    names = ["deploy.yaml"] + (["deploy.chaos.yaml"] if cluster == "chaos" else [])
    sources, errors = {}, []
    for name in names:
        for path in sorted(glob.glob(f"{tree}/*/{name}")):
            app = os.path.basename(os.path.dirname(path))
            prefix = "" if name == "deploy.yaml" else "chaos:"
            try:
                with open(path) as fh:
                    doc = yaml.safe_load(fh)
                namespace = doc.get("namespace") or app
                for i, src in enumerate(doc.get("helm") or []):
                    chart_path = src.get("path", app)
                    external = "chart" in src or "repoURL" in src
                    label = f"{app}/{prefix}{src['chart'] if 'chart' in src else chart_path}#{i}"
                    sources[(app, f"{prefix}{i:03d}")] = dict(
                        app=app, namespace=namespace, src=src, path=chart_path,
                        external=external, label=label)
            except Exception:
                errors.append(f"{app}/{name}")
    return sources, errors


def value_files(info):
    """The ApplicationSet's valueFiles list, in order (relative to the chart)."""
    app, chart_path, src = info["app"], info["path"], info["src"]
    listed = "valuesFiles" in src
    files = list(src["valuesFiles"] or []) if listed else ["values.yaml"]
    if cluster == "rye":
        if chart_path == app:
            files.append("values.prod.yaml")
        elif chart_path.startswith(app + "/"):
            files.append("../" * (len(chart_path.split("/")) - 1) + "values.prod.yaml")
        else:
            files.append(f"../{app}/values.prod.yaml")
    if config_repo:
        if listed:
            files += [f"$config/{cluster}/{app}/{v.split('/')[-1]}" for v in src["valuesFiles"] or []]
        else:
            files.append(f"$config/{cluster}/{app}/values.yaml")
    return files


def resolve(chart_dir, ref):
    if ref.startswith("$config/"):
        return os.path.join(config_repo, ref[len("$config/"):])
    return os.path.normpath(os.path.join(chart_dir, ref))


built = {}
skipped_params = set()


def build_dependencies(chart_dir):
    """Fetch declared chart dependencies into the temp copy. True on success."""
    try:
        with open(f"{chart_dir}/Chart.yaml") as fh:
            raw = fh.read()
        deps = (yaml.safe_load(raw) or {}).get("dependencies") or []
    except (OSError, yaml.YAMLError):
        return True  # let helm template report it
    charts = f"{chart_dir}/charts"
    # A version can be a range ("5.0.x"), so match any packaged version.
    if all(os.path.isdir(f"{charts}/{d['name']}")
           or glob.glob(f"{charts}/{d['name']}-[0-9v]*.tgz")
           for d in deps):
        return True
    lock = f"{chart_dir}/Chart.lock"
    if os.path.exists(lock):
        with open(lock) as fh:
            raw += fh.read()
    key = hashlib.sha256(raw.encode()).hexdigest()
    if key in built and built[key] != charts:
        shutil.copytree(built[key], charts, dirs_exist_ok=True)
        return True
    for dep in deps:
        url = dep.get("repository", "")
        if url.startswith(("https://", "http://")):
            alias = "r" + hashlib.sha256(url.encode()).hexdigest()[:12]
            if helm("repo", "add", "--force-update", alias, url).returncode:
                return False
    if helm("dependency", "build", "--skip-refresh", chart_dir).returncode:
        return False
    built[key] = charts
    return True


def render(tree, info):
    """Return (manifest text, None) or (None, reason)."""
    chart_dir = os.path.normpath(os.path.join(tree, info["path"]))
    if not os.path.isfile(f"{chart_dir}/Chart.yaml"):
        return None, "no chart at path"
    if not build_dependencies(chart_dir):
        return None, "helm dependency build failed"
    args = ["template", info["app"], chart_dir, "-n", info["namespace"], "--include-crds"]
    for ref in value_files(info):
        path = resolve(chart_dir, ref)
        # ignoreMissingValueFiles: missing files are skipped
        if os.path.isfile(path):
            args += ["-f", path]
    for param in info["src"].get("fileParameters") or []:
        ref = param["path"]
        if ref.startswith("$config/") and not config_repo:
            if info["label"] not in skipped_params:
                skipped_params.add(info["label"])
                print(f"SKIP {info['label']} (fileParameter needs the config repo)")
            continue
        path = resolve(chart_dir, ref)
        if not os.path.isfile(path):
            return None, "fileParameters file missing"
        args += ["--set-file", f"{param['name']}={path}"]
    result = helm(*args)
    if result.returncode:
        return None, "helm template failed"
    return result.stdout, None


def flatten(node, path, out):
    if isinstance(node, dict) and node:
        for k, v in node.items():
            flatten(v, path + (str(k),), out)
    elif isinstance(node, list) and node:
        for i, v in enumerate(node):
            flatten(v, path + (i,), out)
    else:
        out[path] = repr(node)


def fields(text):
    out, seen = {}, {}
    for doc in yaml.safe_load_all(text):
        if not doc:
            continue
        meta = doc.get("metadata") or {}
        ident = tuple(str(x) for x in (
            doc.get("apiVersion"), doc.get("kind"), meta.get("namespace"), meta.get("name")))
        seen[ident] = seen.get(ident, 0) + 1
        flatten(doc, ident + (seen[ident],), out)
    return out


def compare_without_noise(base_a, base_b, head_a, head_b):
    """Compare two renders of each side. Return (same, masked field count).

    A field is masked only if it varies between renders on BOTH sides (random
    secrets). A field that was random and is now fixed, or the reverse, counts.
    """
    try:
        a, b, h, i = (fields(t) for t in (base_a, base_b, head_a, head_b))
    except Exception:
        return False, 0
    if not a.keys() == b.keys() == h.keys() == i.keys():
        return False, 0
    noise = {k for k in a if a[k] != b[k] and h[k] != i[k]}
    return all(a[k] == h[k] for k in a.keys() - noise), len(noise)


base, base_errors = plan(f"{tmp}/base")
head, head_errors = plan(f"{tmp}/head")
failed = False

for name in sorted(set(head_errors) | set(base_errors)):
    print(f"ERROR {name} (unreadable deploy file)")
    failed = True

for key in sorted(base.keys() | head.keys()):
    old, new = base.get(key), head.get(key)
    label = (new or old)["label"]
    present = [i for i in (old, new) if i]
    if all(i["external"] for i in present):
        print(f"SKIP {label} (external chart)")
        continue
    texts, reason = {}, None
    for side, tree, info in (("base", f"{tmp}/base", old), ("head", f"{tmp}/head", new)):
        if info is None or info["external"]:
            texts[side] = ""
            continue
        texts[side], why = render(tree, info)
        if why:
            reason = f"{side}: {why}"
            break
    if reason:
        print(f"ERROR {label} ({reason})")
        failed = True
        continue
    if texts["base"] == texts["head"] and old and new:
        continue
    if old and new and not old["external"] and not new["external"]:
        base_again, _ = render(f"{tmp}/base", old)
        head_again, _ = render(f"{tmp}/head", new)
        if base_again is not None and head_again is not None:
            same, masked = compare_without_noise(
                texts["base"], base_again, texts["head"], head_again)
            if masked:
                print(f"NOISE {label} {masked} field(s) masked")
            if same:
                continue
    print(f"CHANGED {label}")
    failed = True
    if show:
        sys.stdout.writelines(difflib.unified_diff(
            texts["base"].splitlines(True), texts["head"].splitlines(True),
            f"base/{label}", f"head/{label}"))

sys.exit(1 if failed else 0)
PY

# python exits 1 for findings; anything else is a setup failure.
[[ $rc -le 1 ]] || rc=2
exit "$rc"
