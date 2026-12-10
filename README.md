# Namespace-scoped kubeconfig for an external Argo CD (OpenShift as plain Kubernetes)

The step-by-step procedure lives in the runbook doc. This script runs the same
steps 1-7 in one go.

How the two test clusters relate, where Argo CD runs and how it deploys into the second cluster:
[docs/REFERENCE-ARCHITECTURE.md](docs/REFERENCE-ARCHITECTURE.md).

| Object | Where | Purpose |
|---|---|---|
| ServiceAccount `<team>-argocd-manager` | kube-system | Identity Argo CD uses |
| Secret `<team>-argocd-manager-token` (type `kubernetes.io/service-account-token`) | kube-system | Long-lived token (manually created, no expiry) |
| RoleBinding `<team>-argocd-manager-admin` -> ClusterRole `admin` | each target namespace | Admin in that namespace only |

```bash
oc login https://api.<cluster>.<domain>:6443        # cluster admin

# CA pulled from the API URL itself (default)
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b -s https://api.<cluster>.<domain>:6443

# CA from a file (corporate root + intermediates)
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b --ca-file ./ca.pem

# No CA
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b --insecure

# Print the manifests only
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b --render
```

Outputs (mode 600, both hold the non-expiring token):
- `kubeconfig-<cluster>-<team>-argocd-manager`
- `argocd-cluster-<cluster>-<team>.yaml`: the Argo CD cluster Secret, ready for the
  Argo CD team. Use `--argocd-namespace NS` if Argo CD does not run in `argocd`.

Setting `CA_FILE=/path/ca.pem` in the environment has the same effect as `--ca-file`.

Notes
- `--ca-from-server` keeps the certificates above the API's server cert. If the
  server does not send its root, the file holds intermediates only: it works, but
  add the corporate root before the intermediate rotates. Confirm the printed
  fingerprints with the PKI team.
- A kubeconfig can't carry both a CA and `insecure-skip-tls-verify`.
- Argo CD keys clusters by API URL: one cluster Secret per cluster per Argo CD instance.

## Sample app: hello-world

`apps/hello-world/base` is a small nginx (non-root, port 8080, all capabilities
dropped) that answers "Hello, world from Argo CD". It fits OpenShift's
`restricted-v2` SCC. `apps/hello-world/overlays/openshift` adds an edge Route;
uncomment its `images:` entry to pull from the SRES mirror on the BEN.

## Testing on kind

Two kind clusters, from `clusters/kind/`:

| Cluster | Role |
|---|---|
| `argocd-hub-cluster` | runs Argo CD, standing in for the external Argo CD |
| `deploy-hub-cluster` | stands in for OpenShift: `app-team-a`, `app-team-b` (managed) and `other-ns` (not managed) |

`test/kind/run.sh` runs in stages; `all` runs them in order and deletes the clusters.

| Stage | What it checks |
|---|---|
| `up` | both clusters and the target namespaces |
| `argocd` | Argo CD with `resource.respectRBAC: normal`, plus a repository credential when `GIT_TOKEN` is set |
| `onboard` | runbook steps 1-7, extracted from `RUNBOOK.md` and run as written, with a CA file, the CA from the API URL, and `INSECURE=true`; the one-shot script |
| `deploy` | hello-world synced into `app-team-a`, Healthy, and answering on its Service; an app aimed at `other-ns` never syncs and creates nothing |
| `tls` | a wrong `caData` is rejected; the CA-file, CA-from-URL and insecure cluster Secrets each let Argo CD heal a deleted Service |

Argo CD pulls hello-world from this repo at the current commit, so push app
changes before testing them. The repo is private, so give it a read token.

Run it on a Mac with colima or Docker Desktop, or on Linux:

```bash
brew install kind kubectl gh       # if missing
colima start --cpu 4 --memory 8    # or Docker Desktop
GIT_TOKEN=$(gh auth token) ./test/kind/run.sh          # all stages, about 10 minutes
GIT_TOKEN=$(gh auth token) KEEP=1 ./test/kind/run.sh   # keep the clusters to look around
./test/kind/run.sh down                                # delete them later
```

In GitHub Actions, `.github/workflows/argocd-two-clusters.yaml` runs one step
per stage on every push to these files, or by hand from the Actions tab with an
Argo CD version. `kind-e2e.yml` runs `all` in one step, by hand only. Both
upload the report and logs, never the tokens.

What kind cannot test: SCCs, Routes, the custom API certificate chain, and
OpenShift's token-Secret behaviour across upgrades. kind's API server sends
only its server certificate, so step 4A takes its pinning path; on OpenShift
it keeps whatever intermediates the API sends. The test uses the target's node
IP as the API URL because kind's certificate covers it; on OpenShift always
use the API hostname.
