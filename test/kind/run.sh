#!/usr/bin/env bash
# End-to-end test of manual-runbook.md on two kind clusters.
#
#   argocd-hub-cluster : runs Argo CD (stands in for the external Argo CD)
#   deploy-hub-cluster : stands in for the OpenShift cluster; namespaces
#                        app-team-a, app-team-b (managed) and other-ns (not managed)
#
# Usage: run.sh [all|up|argocd|onboard|deploy|tls|diag|down]
#   all      every stage in order, then delete the clusters (KEEP=1 keeps them)
#   up       create both clusters from clusters/kind/*.yaml and the target namespaces;
#            install the sealed-secrets controller in deploy-hub-cluster
#   argocd   install Argo CD in argocd-hub-cluster (respectRBAC=normal, repo credential)
#   onboard  against deploy-hub-cluster: manual-runbook.md steps 1-7 as written, then
#            make-argocd-kubeconfig.sh in each CA mode (--ca-file, --insecure, default)
#   deploy   apply the script's cluster Secret (with caData) to argocd-hub-cluster,
#            deploy hello-world, check namespace scoping; Argo CD applies a Role that
#            grants bitnami.com rights and a SealedSecret, the controller unseals it
#   tls      wrong caData is rejected; every cluster Secret works: the script's with
#            caData, without caData (--insecure) and with the CA from the URL, and the
#            runbook's three
#   diag     print Argo CD state and save the controller log
#   down     delete both clusters
#
# Needs: docker (Docker Desktop, colima or a Linux daemon), kind, kubectl, python3,
#        openssl, git, and internet access for images and the Argo CD manifest.
# Env:   ARGOCD_VERSION (default stable)
#        SEALED_SECRETS_VERSION (default v0.39.1): controller.yaml and kubeseal release
#        APP_REPO / APP_REVISION: where Argo CD pulls apps/hello-world from
#          (default: this repo's origin at the current commit; GITHUB_REPOSITORY / GITHUB_SHA in CI)
#        GIT_TOKEN: read token for a private APP_REPO (CI: github.token; locally: $(gh auth token))
#        KIND_NODE_IMAGE: optional node image for both clusters
#        KEEP=1 with `all` keeps the clusters afterwards
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT="$HERE/out"
HUB=argocd-hub-cluster
TARGET=deploy-hub-cluster
HUB_CTX="kind-${HUB}"
TGT_CTX="kind-${TARGET}"
TEAM=team1
CLUSTER_NAME="$TARGET"
PROJECT="${TEAM}-${CLUSTER_NAME}"
APP=hello-world
APP_PATH=apps/hello-world/base
ARGOCD_VERSION="${ARGOCD_VERSION:-stable}"
SEALED_SECRETS_VERSION="${SEALED_SECRETS_VERSION:-v0.39.1}"
SEALED_RELEASES="https://github.com/bitnami/sealed-secrets/releases/download/${SEALED_SECRETS_VERSION}"
KUBESEAL="${KUBESEAL:-}"
HARNESS_IMAGE="${HARNESS_IMAGE:-alpine:3.20}"
CURL_IMAGE="${CURL_IMAGE:-curlimages/curl:8.10.1}"
KEEP="${KEEP:-0}"

log()  { echo; echo "=== $*"; }
pass() { echo "PASS  $*" | tee -a "$OUT/report.txt"; }
fail() { echo "FAIL  $*" | tee -a "$OUT/report.txt"; FAILS=$((FAILS + 1)); }
hub()  { kubectl --context "$HUB_CTX" "$@"; }
tgt()  { kubectl --context "$TGT_CTX" "$@"; }
FAILS=0
mkdir -p "$OUT/steps" "$OUT/work"; touch "$OUT/report.txt"

default_repo() {
  if [ -n "${GITHUB_REPOSITORY:-}" ]; then echo "https://github.com/${GITHUB_REPOSITORY}.git"; return; fi
  local u; u="$(git -C "$ROOT" remote get-url origin)"
  case "$u" in git@*) u="${u#git@}"; u="https://${u/://}";; esac   # git@github.com:o/r.git -> https://github.com/o/r.git
  echo "$u"
}
APP_REPO="${APP_REPO:-$(default_repo)}"
APP_REVISION="${APP_REVISION:-${GITHUB_SHA:-$(git -C "$ROOT" rev-parse HEAD)}}"

target_api_url() {
  local ip
  ip="$(docker inspect -f '{{with index .NetworkSettings.Networks "kind"}}{{.IPAddress}}{{end}}' "${TARGET}-control-plane")"
  [ -n "$ip" ] || { echo "no address for ${TARGET}-control-plane on the kind network" >&2; return 1; }
  echo "https://${ip}:6443"   # kind's API cert covers the node IP; on OpenShift always use the API hostname
}

wait_app() {   # app, jsonpath field, wanted value, seconds
  local v=""
  for _ in $(seq 1 $(( $4 / 5 ))); do
    v="$(hub -n argocd get application "$1" -o jsonpath="{.status.$2.status}" 2>/dev/null)"
    [ "$v" = "$3" ] && return 0
    sleep 5
  done
  echo "  $1 $2: ${v:-none}"; return 1
}
wait_exists() {   # seconds, kubectl args...
  local t=$1; shift
  for _ in $(seq 1 $(( t / 5 ))); do tgt "$@" >/dev/null 2>&1 && return 0; sleep 5; done
  return 1
}

# One curl from a throwaway pod, read from its logs. `kubectl run --rm -i` can lose the
# output when the pod ends before the attach connects; waiting for the pod and then
# reading its log does not. Tries up to 3 times; prints the body (or nothing).
pod_curl() {   # hub|tgt, curl args...
  local ctx="$1"; shift
  local name try body=""
  for try in 1 2 3; do
    name="curl-$$-$try"
    "$ctx" run "$name" --restart=Never --image="$CURL_IMAGE" -- curl -s -m 10 "$@" >/dev/null 2>&1 || true
    for _ in $(seq 1 60); do   # until the pod ends, either way (2 minutes at most)
      case "$("$ctx" get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null)" in Succeeded|Failed) break ;; esac
      sleep 2
    done
    body="$("$ctx" logs "pod/$name" 2>/dev/null || true)"
    "$ctx" delete pod "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    [ -n "$body" ] && break
    sleep 5
  done
  printf '%s' "$body"
}

# ---------------------------------------------------------------------------
stage_up() {
  log "up: $HUB and $TARGET"
  local c img=()
  [ -n "${KIND_NODE_IMAGE:-}" ] && img=(--image "$KIND_NODE_IMAGE")
  for c in "$HUB" "$TARGET"; do
    if kind get clusters 2>/dev/null | grep -qx "$c"; then echo "$c already exists"
    else kind create cluster --config "$ROOT/clusters/kind/${c}.yaml" "${img[@]}" --wait 180s; fi
  done
  for ns in app-team-a app-team-b other-ns; do
    tgt create namespace "$ns" --dry-run=client -o yaml | tgt apply -f - >/dev/null
  done
  pass "kind clusters $HUB and $TARGET up; $TARGET has app-team-a, app-team-b, other-ns"

  log "up: sealed-secrets ${SEALED_SECRETS_VERSION} controller in $TARGET"
  tgt apply -f "${SEALED_RELEASES}/controller.yaml" >/dev/null
  if tgt -n kube-system rollout status deploy/sealed-secrets-controller --timeout=300s; then
    pass "sealed-secrets ${SEALED_SECRETS_VERSION} controller running in $TARGET (kube-system)"
  else fail "sealed-secrets controller in $TARGET"; return 1; fi
}

ensure_kubeseal() {   # kubeseal on PATH, or the release binary in $OUT/bin
  if [ -z "$KUBESEAL" ] && command -v kubeseal >/dev/null 2>&1; then KUBESEAL=kubeseal; fi
  [ -n "$KUBESEAL" ] && return 0
  KUBESEAL="$OUT/bin/kubeseal"
  [ -x "$KUBESEAL" ] && return 0
  local os arch
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; arm64|aarch64) arch=arm64 ;; *) arch="$(uname -m)" ;; esac
  mkdir -p "$OUT/bin"
  curl -fsSL "${SEALED_RELEASES}/kubeseal-${SEALED_SECRETS_VERSION#v}-${os}-${arch}.tar.gz" | tar -xz -C "$OUT/bin" kubeseal
  chmod +x "$KUBESEAL"
}

stage_argocd() {
  log "argocd: Argo CD ${ARGOCD_VERSION} in $HUB"
  hub create namespace argocd --dry-run=client -o yaml | hub apply -f - >/dev/null
  hub -n argocd apply --server-side --force-conflicts \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null
  hub -n argocd patch configmap argocd-cm --type merge -p '{"data":{"resource.respectRBAC":"normal"}}' >/dev/null
  if [ -n "${GIT_TOKEN:-}" ]; then
    hub -n argocd create secret generic repo-hello-world \
      --from-literal=type=git --from-literal=url="$APP_REPO" \
      --from-literal=username=x-access-token --from-literal=password="$GIT_TOKEN" \
      --dry-run=client -o yaml | hub apply -f - >/dev/null
    hub -n argocd label secret repo-hello-world argocd.argoproj.io/secret-type=repository --overwrite >/dev/null
    echo "repository credential added for $APP_REPO"
  else
    echo "no GIT_TOKEN: $APP_REPO must be public"
  fi
  hub -n argocd rollout restart statefulset/argocd-application-controller >/dev/null
  local d
  for d in argocd-server argocd-repo-server argocd-redis; do
    hub -n argocd rollout status "deploy/$d" --timeout=300s
  done
  hub -n argocd rollout status statefulset/argocd-application-controller --timeout=300s
  echo "Argo CD image: $(hub -n argocd get deploy argocd-server -o jsonpath='{.spec.template.spec.containers[0].image}')"
  pass "Argo CD running in $HUB with resource.respectRBAC=normal"
}

stage_onboard() {
  log "onboard: runbook steps 1-7 from manual-runbook.md against $TARGET"
  local api_url code
  api_url="$(target_api_url)"
  echo "API_URL=$api_url"
  code="$(pod_curl hub -k -o /dev/null -w '%{http_code}' "$api_url/version")"
  if [[ "$code" =~ (200|401|403) ]]; then pass "$HUB pods reach the $TARGET API ($code)"
  else fail "$HUB pods reach the $TARGET API (got '$code')"; return 1; fi

  python3 "$HERE/extract-steps.py" "$ROOT/manual-runbook.md" "$OUT/steps"
  kind get kubeconfig --name "$TARGET" --internal > "$OUT/work/admin.kubeconfig"
  docker exec "${TARGET}-control-plane" cat /etc/kubernetes/pki/ca.crt > "$OUT/work/kind-ca.crt"
  cp "$HERE/oc-shim" "$OUT/work/oc"
  cp "$HERE/in-container.sh" "$ROOT/make-argocd-kubeconfig.sh" "$OUT/work/"
  chmod +x "$OUT/work/oc"

  set +e
  docker run --rm --network kind -v "$OUT:/out" \
    -e API_URL="$api_url" -e TEAM="$TEAM" -e CLUSTER_NAME="$CLUSTER_NAME" \
    -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
    --entrypoint sh "$HARNESS_IMAGE" -c '
      set -e
      apk add --no-cache bash openssl curl coreutils >/dev/null
      arch=$(uname -m); case $arch in x86_64) arch=amd64;; aarch64) arch=arm64;; esac
      ver=$(curl -fsSL https://dl.k8s.io/release/stable.txt)
      curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${ver}/bin/linux/${arch}/kubectl"
      chmod +x /usr/local/bin/kubectl
      exec bash /out/work/in-container.sh' 2>&1 | tee "$OUT/harness.log"
  local rc=${PIPESTATUS[0]}
  set -e
  cat "$OUT/harness-results.txt" >> "$OUT/report.txt" 2>/dev/null || true
  [ "$rc" -eq 0 ] || { fail "runbook steps (see $OUT/harness.log)"; return 1; }
}

stage_deploy() {
  log "deploy: apply make-argocd-kubeconfig.sh's cluster Secret (caData) to $HUB, deploy $APP"
  local api_url; api_url="$(target_api_url)"
  echo "app source: $APP_REPO @ ${APP_REVISION:0:12} ($APP_PATH)"
  hub apply -f "$OUT/work/secret-script-cafile.yaml" >/dev/null
  pass "script's cluster Secret (with caData) applied to $HUB"
  cat <<EOF | hub apply -f - >/dev/null
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: ${PROJECT}
  namespace: argocd
spec:
  sourceRepos:
  - ${APP_REPO}
  destinations:
  - server: ${api_url}
    namespace: app-team-a
  - server: ${api_url}
    namespace: app-team-b
  clusterResourceWhitelist: []
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: ${APP}
  namespace: argocd
spec:
  project: ${PROJECT}
  source:
    repoURL: ${APP_REPO}
    path: ${APP_PATH}
    targetRevision: ${APP_REVISION}
  destination:
    server: ${api_url}
    namespace: app-team-a
  syncPolicy:
    automated: {prune: true, selfHeal: true}
---
# 'default' project allows any destination, so only the cluster Secret's
# namespaces list and the token's RBAC stand between this app and other-ns.
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: forbidden-probe
  namespace: argocd
spec:
  project: default
  source:
    repoURL: ${APP_REPO}
    path: ${APP_PATH}
    targetRevision: ${APP_REVISION}
  destination:
    server: ${api_url}
    namespace: other-ns
  syncPolicy:
    automated: {prune: true, selfHeal: true}
EOF

  if wait_app "$APP" sync Synced 300; then pass "$APP synced into app-team-a"
  else fail "$APP synced into app-team-a"; return 1; fi
  if wait_app "$APP" health Healthy 240; then pass "$APP Healthy (Deployment rolled out under runAsNonRoot, all capabilities dropped)"
  else fail "$APP Healthy"; fi

  local body
  body="$(pod_curl tgt "http://${APP}.app-team-a.svc:8080/")"
  if echo "$body" | grep -q 'Hello, world from Argo CD'; then pass "$APP answers on its Service: \"$(echo "$body" | tr -d '\r\n')\""
  else fail "$APP answers on its Service (got '${body}')"; fi

  sleep 30
  local fs left
  fs="$(hub -n argocd get application forbidden-probe -o jsonpath='{.status.sync.status}' 2>/dev/null)"
  left="$(tgt -n other-ns get deploy,svc,cm -l app.kubernetes.io/name=hello-world -o name 2>/dev/null)"
  if [ "$fs" != "Synced" ] && [ -z "$left" ]; then
    pass "forbidden-probe cannot deploy to other-ns (sync status: ${fs:-none}, nothing created)"
  else fail "forbidden-probe reached other-ns (status $fs, objects: $left)"; fi
  hub -n argocd get application forbidden-probe \
    -o jsonpath='{range .status.conditions[*]}  condition {.type}: {.message}{"\n"}{end}' 2>/dev/null || true

  sealed_check
}

# Argo CD, with the script's token, applies apps/sealed-secrets-probe into app-team-a: a
# Role granting every bitnami.com type (passes the RBAC escalation check only because the
# token holds "*" on bitnami.com) and a SealedSecret sealed here, at run time, with this
# cluster's controller key. The controller must unseal it to the same value.
sealed_check() {
  log "deploy: SealedSecret and a Role granting bitnami.com rights, applied by Argo CD into app-team-a"
  ensure_kubeseal
  echo "kubeseal: $("$KUBESEAL" --version 2>&1 | head -1)"
  local api_url plain enc got
  api_url="$(target_api_url)"
  plain="probe-$(openssl rand -hex 8)"
  "$KUBESEAL" --context "$TGT_CTX" --controller-namespace kube-system \
    --controller-name sealed-secrets-controller --fetch-cert > "$OUT/work/sealed-cert.pem"
  enc="$(printf '%s' "$plain" | "$KUBESEAL" --raw --from-file=/dev/stdin \
    --namespace app-team-a --name probe-secret --cert "$OUT/work/sealed-cert.pem")"
  [ -n "$enc" ] || { fail "kubeseal sealed a value for app-team-a/probe-secret"; return 1; }
  cat <<EOF | hub apply -f - >/dev/null
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: sealed-secrets-probe
  namespace: argocd
spec:
  project: ${PROJECT}
  source:
    repoURL: ${APP_REPO}
    path: apps/sealed-secrets-probe
    targetRevision: ${APP_REVISION}
    helm:
      valuesObject:
        encryptedPassword: "${enc}"
  destination:
    server: ${api_url}
    namespace: app-team-a
  syncPolicy:
    automated: {prune: true, selfHeal: true}
EOF
  if wait_app sealed-secrets-probe sync Synced 300; then
    pass "sealed-secrets-probe synced: Argo CD applied the SealedSecret and Role sealed-secrets-modifier (bitnami.com \"*\")"
  else
    fail "sealed-secrets-probe synced"
    hub -n argocd get application sealed-secrets-probe \
      -o jsonpath='{.status.operationState.message}{"\n"}{range .status.conditions[*]}  {.type}: {.message}{"\n"}{end}' 2>/dev/null || true
    return 1
  fi
  if tgt -n app-team-a get role sealed-secrets-modifier >/dev/null 2>&1; then
    pass "Role sealed-secrets-modifier exists in app-team-a"
  else fail "Role sealed-secrets-modifier exists in app-team-a"; fi
  if wait_exists 120 -n app-team-a get secret probe-secret; then
    got="$(tgt -n app-team-a get secret probe-secret -o jsonpath='{.data.password}' | base64 -d)"
    if [ "$got" = "$plain" ]; then pass "the controller unsealed probe-secret in app-team-a, with the value sealed by the test"
    else fail "probe-secret value does not match what was sealed"; fi
  else
    fail "the controller unsealed probe-secret in app-team-a"
    tgt -n app-team-a get sealedsecret probe-secret -o yaml 2>/dev/null | sed -n '/^status:/,$p' || true
  fi
}

# For each credential variant: swap the cluster Secret, delete the Service on
# the target, ask Argo CD for a sync, and check that it recreates the Service
# through the new connection. A wrong CA must NOT be able to. An explicit sync,
# not selfHeal: Argo CD backs off repeated self-heals of one app, and the 7th
# deleted Service in 8 minutes waited past 3 minutes (run 48531959559, the app
# OutOfSync with no connection error).
heal_check() {   # label, expect(heal|noheal)
  sleep 15   # let Argo CD drop the cluster cache built with the previous Secret
  tgt -n app-team-a delete svc "$APP" --ignore-not-found --wait=true >/dev/null
  hub -n argocd annotate application "$APP" argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  hub -n argocd patch application "$APP" --type merge \
    -p '{"operation":{"initiatedBy":{"username":"kind-test"},"sync":{"prune":true}}}' >/dev/null
  if [ "$2" = heal ]; then
    if wait_exists 180 -n app-team-a get svc "$APP"; then pass "$1: Argo CD healed the deleted Service"
    else fail "$1: Argo CD healed the deleted Service"; fi
  else
    sleep 60
    if tgt -n app-team-a get svc "$APP" >/dev/null 2>&1; then fail "$1: Service was healed (TLS not enforced?)"
    else pass "$1: Argo CD could not reach the cluster, as expected"; fi
  fi
}

stage_tls() {
  log "tls: wrong caData rejected, then every cluster Secret in turn"
  local bogus v
  bogus="$(openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -days 1 -subj /CN=bogus-ca 2>/dev/null | base64 | tr -d '\n')"
  sed -E "s|\"caData\": \"[^\"]+\"|\"caData\": \"${bogus}\"|" "$OUT/work/secret-script-cafile.yaml" > "$OUT/work/secret-wrongca.yaml"
  hub apply -f "$OUT/work/secret-wrongca.yaml" >/dev/null
  heal_check "wrong CA" noheal
  local v name
  for v in script-insecure script-server cafile insecure server script-cafile; do
    case "$v" in
      script-insecure) name="script, without caData (--insecure)" ;;
      script-server)   name="script, CA from the API URL" ;;
      cafile)          name="manual runbook, CA file" ;;
      insecure)        name="manual runbook, INSECURE=true" ;;
      server)          name="manual runbook, CA from the API URL" ;;
      script-cafile)   name="script, with caData (--ca-file), again" ;;
    esac
    hub apply -f "$OUT/work/secret-${v}.yaml" >/dev/null
    heal_check "$name" heal
  done
}

stage_diag() {
  log "diagnostics"
  hub -n argocd get applications -o wide || true
  local a
  for a in "$APP" forbidden-probe; do
    echo "--- $a conditions"
    hub -n argocd get application "$a" \
      -o jsonpath='{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}' 2>/dev/null || true
  done
  tgt -n app-team-a get deploy,pods,svc -o wide 2>/dev/null || true
  hub -n argocd logs statefulset/argocd-application-controller --tail=120 > "$OUT/controller.log" 2>&1 || true
  echo "(controller log tail saved to $OUT/controller.log)"
}

stage_down() {
  kind delete cluster --name "$HUB" >/dev/null 2>&1 || true
  kind delete cluster --name "$TARGET" >/dev/null 2>&1 || true
  echo "deleted $HUB and $TARGET"
}

finish() {   # exit status of a stage: non-zero if it recorded a FAIL
  [ "$FAILS" -eq 0 ] || { echo "$FAILS check(s) failed in this stage"; exit 1; }
}

for bin in docker kind kubectl python3 openssl git; do
  command -v "$bin" >/dev/null || { echo "missing: $bin" >&2; exit 1; }
done

case "${1:-all}" in
  up)      stage_up; finish ;;
  argocd)  stage_argocd; finish ;;
  onboard) stage_onboard; finish ;;
  deploy)  stage_deploy; finish ;;
  tls)     stage_tls; finish ;;
  diag)    stage_diag ;;
  down)    stage_down ;;
  all)
    : > "$OUT/report.txt"
    on_exit() {
      local rc=$?
      [ $rc -ne 0 ] && stage_diag
      if [ "$KEEP" = "1" ]; then echo "KEEP=1: clusters left running (test/kind/run.sh down)"; else stage_down; fi
      echo; echo "=== report ($OUT/report.txt)"; cat "$OUT/report.txt"
      exit $rc
    }
    trap on_exit EXIT
    stage_up; stage_argocd; stage_onboard; stage_deploy; stage_tls
    if [ "$FAILS" -gt 0 ] || grep -q '^FAIL' "$OUT/report.txt"; then echo "SOME CHECKS FAILED"; exit 1; fi
    echo "ALL CHECKS PASSED"
    ;;
  *) sed -n '2,25p' "$0"; exit 2 ;;
esac
