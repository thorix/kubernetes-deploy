#!/usr/bin/env bash
# Behaviour tests for the ollama-nvidia auth proxy. The nginx template and image
# come from the rendered chart. A stub upstream (a second container of the same
# image, sharing the proxy's network namespace) logs what reaches 127.0.0.1:11434.
# The proxy is published on the host loopback only.
# Needs helm, docker, curl, python3 with PyYAML.
# Usage: bash ollama-nvidia/tests/proxy.test.sh
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
PROXY="ollama-proxy-test-$$"
STUB="ollama-stub-test-$$"
cleanup() {
  docker rm -f "$STUB" "$PROXY" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

helm template ollama-nvidia "$REPO/simple-service" -f "$REPO/ollama-nvidia/values.yaml" \
  -n ollama-nvidia >"$TMP/rendered.yaml"
mkdir "$TMP/templates"
mkdir "$TMP/guard"
# Prints: image, guard script mount path, ConfigMap file mode (octal).
read -r IMAGE GUARD_PATH MODE <<<"$(python3 -I -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
cm = next(d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "ollama-nvidia")
for name, body in cm["data"].items():
    open(sys.argv[2] + "/" + name, "w").write(body)
dep = next(d for d in docs if d["kind"] == "Deployment")
spec = dep["spec"]["template"]["spec"]
proxy = next(c for c in spec["containers"] if c["name"] == "proxy")
mount = next((m for m in proxy["volumeMounts"] if m.get("subPath") == "05-require-key.sh"), None)
mode = next(v for v in spec["volumes"] if v["name"] == "config")["configMap"].get("defaultMode", 0o644)
if mount:
    open(sys.argv[3] + "/guard.sh", "w").write(cm["data"][mount["subPath"]])
else:
    open(sys.argv[3] + "/guard.sh", "w").write("#!/bin/sh\n")
print(proxy["image"], mount["mountPath"] if mount else "/docker-entrypoint.d/05-missing.sh", "%o" % mode)
' "$TMP/rendered.yaml" "$TMP/templates" "$TMP/guard")"
# The same file mode the kubelet would set; the entrypoint skips non-executables.
chmod "$MODE" "$TMP/guard/guard.sh"
# Lay the files out as a ConfigMap volume does: symlinks into a hidden directory.
(
  cd "$TMP/templates"
  mkdir ..ts
  for f in *; do
    mv "$f" "..ts/$f"
    ln -s "..data/$f" "$f"
  done
  ln -s ..ts ..data
)
chmod 755 "$TMP" "$TMP/templates" "$TMP/templates/..ts"
chmod 644 "$TMP/templates/..ts"/*

# Ephemeral test key. Never printed, never on a command line.
KEY="test$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
export OLLAMA_PROXY_KEY="$KEY"

# Same settings the pod uses: non-root image, writable conf.d, filtered envsubst.
run_args=(-e OLLAMA_PROXY_KEY -e 'NGINX_ENVSUBST_FILTER=^OLLAMA_PROXY_KEY$'
  --cap-drop ALL --security-opt no-new-privileges
  -v "$TMP/templates:/etc/nginx/templates:ro"
  -v "$TMP/guard/guard.sh:$GUARD_PATH:ro"
  --tmpfs /etc/nginx/conf.d:mode=1777)

fails=0
total=0
report() { # result description
  total=$((total + 1))
  if [[ "$1" == 0 ]]; then
    echo "ok   $2"
  else
    echo "FAIL $2"
    fails=$((fails + 1))
  fi
}

docker run --rm "${run_args[@]}" "$IMAGE" nginx -t >"$TMP/nginx-t.log" 2>&1 && rc=0 || rc=1
report $rc "nginx -t on the rendered template"
[[ $rc == 0 ]] || { grep -v -F "$KEY" "$TMP/nginx-t.log"; exit 1; }

cat >"$TMP/stub.conf" <<'CONF'
log_format stub 'UPSTREAM $request_method $request_uri host=$http_host auth=[$http_authorization]';
server {
    listen 127.0.0.1:11434;
    access_log /dev/stdout stub;
    location / { return 200 "stub\n"; }
}
CONF
chmod 644 "$TMP/stub.conf"

start_proxy() {
  docker run -d --name "$PROXY" -p 127.0.0.1::11435 "${run_args[@]}" "$IMAGE" >/dev/null
  PORT="$(docker port "$PROXY" 11435/tcp | head -1)"
  PORT="${PORT##*:}"
  for _ in $(seq 50); do
    [[ "$(status /)" == 401 ]] && return 0
    sleep 0.2
  done
  echo "proxy did not start" >&2
  exit 1
}

# status PATH [curl args...]; headers come in through -H @<(...) so the key
# never shows in argv.
status() {
  local path="$1"
  shift
  curl -s -o /dev/null --noproxy '*' --max-time 10 --path-as-is -w '%{http_code}' "$@" \
    "http://127.0.0.1:${PORT}${path}" || true
}
# expect WANT DESCRIPTION PATH [curl args...]
expect() {
  local want="$1" desc="$2" got
  shift 2
  got="$(status "$@")"
  if [[ "$got" =~ ^($want)$ ]]; then report 0 "$got $desc"; else report 1 "$desc: want $want, got $got"; fi
}
auth() { printf 'Authorization: Bearer %s\n' "$KEY"; }
hdr() { printf '%s\n' "$1"; }

start_proxy
docker run -d --name "$STUB" --network "container:$PROXY" \
  -v "$TMP/stub.conf:/etc/nginx/conf.d/default.conf:ro" "$IMAGE" >/dev/null
for _ in $(seq 50); do
  docker exec "$PROXY" nc -z 127.0.0.1 11434 2>/dev/null && break
  sleep 0.2
done

upstream_log() { docker logs "$STUB" 2>/dev/null | grep '^UPSTREAM' || true; }

# Rejected requests: none of these may reach the upstream.
before="$(upstream_log | wc -l)"
body='{"messages":[{"role":"user","content":"SECRET-TRANSCRIPT"}]}'
expect 401 "no key /api/chat" /api/chat
expect 401 "no key, POST with body" /api/chat -d "$body"
expect 401 "no key /v1/chat/completions, POST with body" /v1/chat/completions -d "$body"
expect 401 "no key /api/pull (auth before routing)" /api/pull
expect 401 "no key /" /
expect 401 "no key OPTIONS /api/chat" /api/chat -X OPTIONS
expect 401 "wrong key" /api/chat -H @<(hdr "Authorization: Bearer wrong")
expect 401 "key plus suffix" /api/chat -H @<(hdr "Authorization: Bearer ${KEY}x")
expect 401 "key prefix" /api/chat -H @<(hdr "Authorization: Bearer ${KEY%?}")
expect 401 "key upper-cased" /api/chat -H @<(hdr "Authorization: Bearer ${KEY^^}")
expect 401 "scheme 'bearer'" /api/chat -H @<(hdr "Authorization: bearer $KEY")
expect 401 "scheme 'BEARER'" /api/chat -H @<(hdr "Authorization: BEARER $KEY")
expect 401 "two spaces after Bearer" /api/chat -H @<(hdr "Authorization: Bearer  $KEY")
expect 401 "space inside the scheme" /api/chat -H @<(hdr "Authorization: Bear er $KEY")
expect 401 "bare key, no scheme" /api/chat -H @<(hdr "Authorization: $KEY")
expect 401 "key in a query string" "/api/chat?key=wrong"
expect 401 "key in X-Authorization" /api/chat -H @<(hdr "X-Authorization: Bearer $KEY")
expect '400|401' "two Authorization headers, wrong first" /api/chat \
  -H @<(hdr "Authorization: Bearer wrong"; auth)
expect '400|401' "two Authorization headers, right first" /api/chat \
  -H @<(auth; hdr "Authorization: Bearer wrong")
for p in /api/pull /api/delete /api/push /api/create /api/copy /api/generate /api/embed \
  /api/ps /api/version /v1/models /v1/completions /v1/embeddings / \
  /api/pull/ /API/PULL /API/CHAT /api/chat/ /api/chatx '/api/chat;x' \
  /api/chat/../pull '/api/chat%2F..%2Fpull' '/api/chat/%2e%2e/pull' '/api/chat%3F' '/api//pull'; do
  expect 403 "key $p" "$p" -H @<(auth)
done
expect 403 "key POST /api/pull with body" /api/pull -H @<(auth) -d '{"model":"x"}'
expect 403 "key DELETE /api/delete" /api/delete -H @<(auth) -X DELETE -d '{"model":"x"}'
expect 400 "key /../api/chat (above root)" /../api/chat -H @<(auth)
expect 400 "key /api/chat%00" '/api/chat%00' -H @<(auth)
if [[ "$(upstream_log | wc -l)" == "$before" ]]; then
  report 0 "no rejected request reached the upstream"
else
  report 1 "a rejected request reached the upstream"
fi

# Allowed requests, and exactly what the upstream receives: always a canonical
# path, a loopback Host (Ollama checks it) and no Authorization header.
# forwards DESCRIPTION PATH UPSTREAM_URI [curl args...]
forwards() {
  local desc="$1" path="$2" uri="$3" line want
  shift 3
  expect 200 "$desc" "$path" -H @<(auth) "$@"
  sleep 0.2
  line="$(upstream_log | tail -1)"
  # ${line#* * } drops "UPSTREAM <method> "
  want="$uri host=127.0.0.1:11434 auth=[-]"
  if [[ "${line#* * }" == "$want" ]]; then
    report 0 "upstream got $uri, loopback Host, no key"
  else
    report 1 "$desc: upstream got '${line//$KEY/<key>}'"
  fi
}
forwards "key /api/chat" /api/chat /api/chat -d "$body"
forwards "key /api/show" /api/show /api/show -d '{"model":"x"}'
forwards "key /api/tags" /api/tags /api/tags
forwards "key /v1/chat/completions" /v1/chat/completions /v1/chat/completions -d "$body"
forwards "key /v1/chat/completions?x=1" '/v1/chat/completions?x=1' '/v1/chat/completions?x=1'
forwards "key //api//chat (merged)" //api//chat /api/chat
forwards "key /api/pull%2F..%2Fchat (normalized)" '/api/pull%2F..%2Fchat' /api/chat
forwards "key /api/pull/../chat (normalized)" /api/pull/../chat /api/chat
expect 200 "lower-case header name" /api/chat -H @<(hdr "authorization: Bearer $KEY")

# Body limits and logs.
head -c 600000 /dev/zero | tr '\0' a >"$TMP/big"
expect 200 "600 kB body" /api/chat -H @<(auth) --data-binary "@$TMP/big"
head -c 1100000 /dev/zero | tr '\0' a >"$TMP/big"
expect 413 "1.1 MB body" /api/chat -H @<(auth) --data-binary "@$TMP/big"
docker rm -f "$STUB" >/dev/null
expect 502 "upstream down" /api/chat -H @<(auth) -d "$body"
docker logs "$PROXY" >"$TMP/proxy.log" 2>&1
# absent DESCRIPTION grep-args...
absent() {
  local desc="$1"
  shift
  if grep -q "$@" "$TMP/proxy.log"; then report 1 "$desc"; else report 0 "$desc"; fi
}
absent "key not in proxy logs" -F "$KEY"
absent "body text not in proxy logs" -F SECRET-TRANSCRIPT
absent "no request body spilled to disk" -F 'buffered to a temporary file'
absent "no access log lines" -E '"(GET|POST|DELETE|OPTIONS) [^"]*" [0-9]{3} '

# Without a usable key nginx must never start. The stub owns the network
# namespace here, so it outlives the proxy and records anything proxied.
docker rm -f "$PROXY" >/dev/null
docker run -d --name "$STUB" -p 127.0.0.1::11435 \
  -v "$TMP/stub.conf:/etc/nginx/conf.d/default.conf:ro" "$IMAGE" >/dev/null
PORT="$(docker port "$STUB" 11435/tcp | head -1)"
PORT="${PORT##*:}"
# start_with_key: run the proxy in the stub's namespace with OLLAMA_PROXY_KEY as
# set by the caller.
start_with_key() {
  docker rm -f "$PROXY" >/dev/null 2>&1 || true
  docker run -d --name "$PROXY" --network "container:$STUB" "${run_args[@]}" "$IMAGE" >/dev/null
}
# refuses DESCRIPTION: the container exits non-zero and nothing reaches upstream.
refuses() {
  local desc="$1" code
  code="$(timeout 20 docker wait "$PROXY" 2>/dev/null || echo running)"
  if [[ "$code" =~ ^[1-9][0-9]*$ ]]; then
    report 0 "$desc: proxy exited $code"
  else
    report 1 "$desc: want a non-zero exit, got $code"
  fi
  expect 000 "$desc: 'Bearer ' request not served" /api/chat -H @<(hdr "Authorization: Bearer ")
  expect 000 "$desc: no header request not served" /api/chat
  if [[ -z "$(upstream_log)" ]]; then
    report 0 "$desc: nothing proxied"
  else
    report 1 "$desc: a request reached the upstream"
  fi
}
OLLAMA_PROXY_KEY="" start_with_key
refuses "empty key"
(
  unset OLLAMA_PROXY_KEY
  start_with_key
)
refuses "unset key"
OLLAMA_PROXY_KEY="${KEY:0:31}" start_with_key
refuses "31 character key"
KEY="${KEY:0:32}"
OLLAMA_PROXY_KEY="$KEY" start_with_key
got=000
for _ in $(seq 50); do
  got="$(status /api/chat -H @<(auth))"
  [[ "$got" == 200 ]] && break
  sleep 0.2
done
if [[ "$got" == 200 ]]; then report 0 "200 32 character key starts"; else report 1 "32 character key: got $got"; fi

echo "$((total - fails))/$total passed"
[[ $fails == 0 ]]
