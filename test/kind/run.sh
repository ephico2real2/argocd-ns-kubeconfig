#!/usr/bin/env bash
# End-to-end test of RUNBOOK.md on two kind clusters.
#
#   argocd-hub : runs Argo CD (stands in for the external Argo CD)
#   target     : stands in for the OpenShift cluster; namespaces app-team-a,
#                app-team-b (managed) and other-ns (not managed)
#
# What it proves:
#   - runbook steps 1-7, taken from RUNBOOK.md, work as written
#   - Argo CD syncs into a managed namespace and cannot touch other-ns
#   - the cluster Secret works with a CA file, a CA pulled from the API URL,
#     and insecure mode; a wrong CA is rejected
#
# Needs: docker (Docker Desktop, colima or a Linux daemon), kind, kubectl,
#        python3, openssl, and internet access for images and the Argo CD manifest.
# Env:   ARGOCD_VERSION (default stable), KEEP=1 to keep the clusters afterwards.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT="$HERE/out"
HUB=argocd-hub
TARGET=target
HUB_CTX="kind-${HUB}"
TGT_CTX="kind-${TARGET}"
TEAM=team1
CLUSTER_NAME=kind-target
PROJECT="${TEAM}-${CLUSTER_NAME}"
ARGOCD_VERSION="${ARGOCD_VERSION:-stable}"
HARNESS_IMAGE="${HARNESS_IMAGE:-alpine:3.20}"
CURL_IMAGE="${CURL_IMAGE:-curlimages/curl:8.10.1}"
APP_REPO="${APP_REPO:-https://github.com/argoproj/argocd-example-apps.git}"
KEEP="${KEEP:-0}"

log()  { echo; echo "=== $*"; }
pass() { echo "PASS  $*" | tee -a "$OUT/report.txt"; }
fail() { echo "FAIL  $*" | tee -a "$OUT/report.txt"; }
hub()  { kubectl --context "$HUB_CTX" "$@"; }
tgt()  { kubectl --context "$TGT_CTX" "$@"; }

diagnostics() {
  log "diagnostics"
  hub -n argocd get applications -o wide || true
  for a in guestbook forbidden-probe; do
    echo "--- $a conditions"
    hub -n argocd get application "$a" -o jsonpath='{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}' 2>/dev/null || true
  done
  hub -n argocd logs statefulset/argocd-application-controller --tail=80 > "$OUT/controller.log" 2>&1 || true
  echo "(controller log tail saved to $OUT/controller.log)"
}

cleanup() {
  local rc=$?
  [ $rc -ne 0 ] && diagnostics
  if [ "$KEEP" != "1" ]; then
    kind delete cluster --name "$HUB" >/dev/null 2>&1 || true
    kind delete cluster --name "$TARGET" >/dev/null 2>&1 || true
  else
    echo "KEEP=1: clusters left running (kind delete cluster --name $HUB / $TARGET)"
  fi
  echo
  echo "=== report ($OUT/report.txt)"
  cat "$OUT/report.txt" 2>/dev/null || true
  exit $rc
}
trap cleanup EXIT

for bin in docker kind kubectl python3 openssl; do
  command -v "$bin" >/dev/null || { echo "missing: $bin" >&2; exit 1; }
done
rm -rf "$OUT"; mkdir -p "$OUT/steps" "$OUT/work"; : > "$OUT/report.txt"

# ---------------------------------------------------------------------------
log "1/8 kind clusters"
for c in "$HUB" "$TARGET"; do
  kind get clusters 2>/dev/null | grep -qx "$c" || kind create cluster --name "$c" --wait 180s
done
pass "kind clusters $HUB and $TARGET up"

# ---------------------------------------------------------------------------
log "2/8 Argo CD ${ARGOCD_VERSION} in $HUB"
hub create namespace argocd --dry-run=client -o yaml | hub apply -f - >/dev/null
hub -n argocd apply --server-side --force-conflicts \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null
hub -n argocd patch configmap argocd-cm --type merge -p '{"data":{"resource.respectRBAC":"normal"}}' >/dev/null
hub -n argocd rollout restart statefulset/argocd-application-controller >/dev/null
for d in argocd-server argocd-repo-server argocd-redis; do
  hub -n argocd rollout status "deploy/$d" --timeout=300s
done
hub -n argocd rollout status statefulset/argocd-application-controller --timeout=300s
pass "Argo CD running with resource.respectRBAC=normal"

# ---------------------------------------------------------------------------
log "3/8 target namespaces and network path"
for ns in app-team-a app-team-b other-ns; do
  tgt create namespace "$ns" --dry-run=client -o yaml | tgt apply -f - >/dev/null
done
TARGET_IP="$(docker inspect -f '{{with index .NetworkSettings.Networks "kind"}}{{.IPAddress}}{{end}}' "${TARGET}-control-plane")"
[ -n "$TARGET_IP" ] || { fail "target control-plane IP on the kind network"; exit 1; }
# kind's API cert covers the node IP; the runbook's hostname rule is for OpenShift.
API_URL="https://${TARGET_IP}:6443"
echo "API_URL=$API_URL"
code="$(hub run nettest-$$ --rm -i --restart=Never --quiet --image="$CURL_IMAGE" -- \
        curl -sk -o /dev/null -w '%{http_code}' "$API_URL/version" 2>/dev/null || true)"
if [[ "$code" =~ (200|401|403) ]]; then pass "hub pods reach the target API ($code)"
else fail "hub pods reach the target API (got '$code')"; exit 1; fi

# ---------------------------------------------------------------------------
log "4/8 runbook steps 1-7 from RUNBOOK.md"
python3 "$HERE/extract-steps.py" "$ROOT/RUNBOOK.md" "$OUT/steps"
kind get kubeconfig --name "$TARGET" --internal > "$OUT/work/admin.kubeconfig"
docker exec "${TARGET}-control-plane" cat /etc/kubernetes/pki/ca.crt > "$OUT/work/kind-ca.crt"
cp "$HERE/oc-shim" "$OUT/work/oc"
cp "$HERE/in-container.sh" "$ROOT/make-argocd-kubeconfig.sh" "$OUT/work/"
chmod +x "$OUT/work/oc"

set +e
docker run --rm --network kind -v "$OUT:/out" \
  -e API_URL="$API_URL" -e TEAM="$TEAM" -e CLUSTER_NAME="$CLUSTER_NAME" \
  -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
  --entrypoint sh "$HARNESS_IMAGE" -c '
    set -e
    apk add --no-cache bash openssl curl coreutils >/dev/null
    arch=$(uname -m); case $arch in x86_64) arch=amd64;; aarch64) arch=arm64;; esac
    ver=$(curl -fsSL https://dl.k8s.io/release/stable.txt)
    curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${ver}/bin/linux/${arch}/kubectl"
    chmod +x /usr/local/bin/kubectl
    exec bash /out/work/in-container.sh' 2>&1 | tee "$OUT/harness.log"
harness_rc=${PIPESTATUS[0]}
set -e
cat "$OUT/harness-results.txt" >> "$OUT/report.txt" 2>/dev/null || true
[ "$harness_rc" -eq 0 ] || { fail "runbook steps (see $OUT/harness.log)"; exit 1; }

# ---------------------------------------------------------------------------
log "5/8 register the target with Argo CD (CA file) and deploy"
hub apply -f "$OUT/work/secret-cafile.yaml" >/dev/null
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
  - server: ${API_URL}
    namespace: app-team-a
  - server: ${API_URL}
    namespace: app-team-b
  clusterResourceWhitelist: []
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: guestbook
  namespace: argocd
spec:
  project: ${PROJECT}
  source:
    repoURL: ${APP_REPO}
    path: guestbook
    targetRevision: HEAD
  destination:
    server: ${API_URL}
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
    path: guestbook
    targetRevision: HEAD
  destination:
    server: ${API_URL}
    namespace: other-ns
  syncPolicy:
    automated: {prune: true, selfHeal: true}
EOF

wait_synced() {   # app, seconds
  local s=""
  for _ in $(seq 1 $(( $2 / 5 ))); do
    s="$(hub -n argocd get application "$1" -o jsonpath='{.status.sync.status}' 2>/dev/null)"
    [ "$s" = "Synced" ] && return 0
    sleep 5
  done
  echo "  $1 sync status: ${s:-none}"; return 1
}
wait_exists() {   # seconds, kubectl args...
  local t=$1; shift
  for _ in $(seq 1 $(( t / 5 ))); do tgt "$@" >/dev/null 2>&1 && return 0; sleep 5; done
  return 1
}

if wait_synced guestbook 300 && tgt -n app-team-a get deploy/guestbook-ui svc/guestbook-ui >/dev/null; then
  pass "guestbook synced into app-team-a (Deployment + Service on target)"
else fail "guestbook synced into app-team-a"; exit 1; fi
echo "  guestbook health: $(hub -n argocd get application guestbook -o jsonpath='{.status.health.status}')"

sleep 45
fs="$(hub -n argocd get application forbidden-probe -o jsonpath='{.status.sync.status}' 2>/dev/null)"
left="$(tgt -n other-ns get deploy,svc -o name 2>/dev/null)"
if [ "$fs" != "Synced" ] && [ -z "$left" ]; then
  pass "forbidden-probe cannot deploy to other-ns (sync status: ${fs:-none}, nothing created)"
else fail "forbidden-probe reached other-ns (status $fs, objects: $left)"; fi
hub -n argocd get application forbidden-probe \
  -o jsonpath='{range .status.conditions[*]}  condition {.type}: {.message}{"\n"}{end}' 2>/dev/null || true

# ---------------------------------------------------------------------------
# For each credential variant: swap the cluster Secret, delete the Service on
# the target, and check that Argo CD (selfHeal) recreates it through the new
# connection. A wrong CA must NOT be able to heal it.
heal_check() {   # label, expect(heal|noheal)
  sleep 15   # let Argo CD drop the cluster cache built with the previous Secret
  tgt -n app-team-a delete svc guestbook-ui --ignore-not-found --wait=true >/dev/null
  hub -n argocd annotate application guestbook argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  if [ "$2" = heal ]; then
    if wait_exists 180 -n app-team-a get svc guestbook-ui; then pass "$1: Argo CD healed the deleted Service"
    else fail "$1: Argo CD healed the deleted Service"; fi
  else
    sleep 60
    if tgt -n app-team-a get svc guestbook-ui >/dev/null 2>&1; then fail "$1: Service was healed (TLS not enforced?)"
    else pass "$1: Argo CD could not reach the cluster, as expected"; fi
  fi
}

log "6/8 wrong CA is rejected"
BOGUS="$(openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -days 1 -subj /CN=bogus-ca 2>/dev/null | base64 | tr -d '\n')"
sed -E "s|\"caData\": \"[^\"]+\"|\"caData\": \"${BOGUS}\"|" "$OUT/work/secret-cafile.yaml" > "$OUT/work/secret-wrongca.yaml"
hub apply -f "$OUT/work/secret-wrongca.yaml" >/dev/null
heal_check "wrong CA" noheal

log "7/8 credential variants"
for v in cafile insecure server; do
  hub apply -f "$OUT/work/secret-${v}.yaml" >/dev/null
  heal_check "Secret variant '${v}'" heal
done

# ---------------------------------------------------------------------------
log "8/8 result"
if grep -q '^FAIL' "$OUT/report.txt"; then echo "SOME CHECKS FAILED"; exit 1; fi
echo "ALL CHECKS PASSED"
