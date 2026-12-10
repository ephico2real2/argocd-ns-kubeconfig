# Reference architecture: Argo CD in one cluster, deploying into another

Argo CD runs in one cluster and deploys into a second cluster that it does not run in. It reaches the second
cluster's API with one ServiceAccount token, and that token has `admin` only in the namespaces it is bound to.
This repository proves the design on two kind clusters before it is used on OpenShift.

| Cluster | Role | Built from |
|---|---|---|
| `argocd-hub-cluster` | runs Argo CD, standing in for the external, open-source Argo CD | `clusters/kind/argocd-hub-cluster.yaml` |
| `deploy-hub-cluster` | receives the apps, standing in for our OpenShift cluster | `clusters/kind/deploy-hub-cluster.yaml` |

Both are single-node kind clusters with non-overlapping pod and Service CIDRs. Their nodes are containers on the
Docker network `kind`, so Argo CD's pods reach `deploy-hub-cluster`'s API at its node address, port 6443. Nothing
of Argo CD is installed in `deploy-hub-cluster`: no CRDs, no agent, no Argo CD namespace.

## How the two clusters are set up

<!-- markdownlint-disable MD033 -->
<img src="diagrams/two-cluster-reference/setup.light.png" alt="The runner creates both kind clusters, installs Argo CD in argocd-hub-cluster, runs steps 1 to 3 against deploy-hub-cluster, by the runbook and then by make-argocd-kubeconfig.sh, to create the ServiceAccount, its token Secret and the RoleBindings, reads the token and CA in steps 4 to 7 to write cluster Secrets with and without caData, and applies the script's cluster Secret, the AppProject and the Applications to argocd-hub-cluster.">
<!-- markdownlint-enable MD033 -->

*The runner builds both clusters and does every setup step. `make-argocd-kubeconfig.sh` runs against
`deploy-hub-cluster`, and its output, the cluster Secret, is applied to `argocd-hub-cluster` in step ⑤; only steps
1–3 change `deploy-hub-cluster`. All of it is built and runs in CI today.*

```text
RUNNER (CI or your Mac)            ARGOCD-HUB-CLUSTER                 DEPLOY-HUB-CLUSTER
① kind create cluster, twice  -->  control-plane node                 control-plane node, API :6443
② install Argo CD             -->  namespace argocd                   (nothing of Argo CD)
   + read-only Git token           respectRBAC: normal
③ steps 1-3: runbook, script  ------------------------------------>  kube-system: SA team1-argocd-manager
   (as kind admin)                                                    + token Secret (no expiry)
                                                                      app-team-a, app-team-b:
                                                                      RoleBinding -> ClusterRole admin
④ steps 4-7: runbook, script  <------------------------------------  token and CA (read only)
   cluster Secret with caData, and without
⑤ apply the script's Secret   -->  cluster Secret + AppProject
                                   + Applications                     other-ns: nothing granted
```

| Step | Runs | Changes |
|---|---|---|
| ① | `test/kind/run.sh up` | creates both clusters; creates `app-team-a`, `app-team-b` and `other-ns` in `deploy-hub-cluster` |
| ② | `test/kind/run.sh argocd` | installs Argo CD in `argocd-hub-cluster`; sets `resource.respectRBAC: normal`; adds a repository Secret with a read-only token for this private repo |
| ③ | `manual-runbook.md` steps 1–3, then `make-argocd-kubeconfig.sh` (steps 1–3 again: no change) | in `deploy-hub-cluster`: ServiceAccount `team1-argocd-manager` and its token Secret in `kube-system`, a RoleBinding to `admin` in each target namespace |
| ④ | steps 4–7, by the runbook and by the script, in each CA mode | nothing in either cluster: reads the token and CA, writes a kubeconfig and a cluster Secret per mode, with `caData` (`--ca-file`, CA from the URL) and without it (`--insecure`) |
| ⑤ | `test/kind/run.sh deploy` | in `argocd-hub-cluster`: the script's cluster Secret (with `caData`), AppProject `team1-deploy-hub-cluster`, and the Applications `hello-world` and `forbidden-probe` |

Steps ③ and ④ run both ways the repo offers. `test/kind/extract-steps.py` takes the bash blocks out of
`manual-runbook.md` and the test runs them as written, so a change to the runbook is tested too. Then
`make-argocd-kubeconfig.sh` runs against `deploy-hub-cluster` for the same `team1`, once per CA mode, and its
cluster Secret is what ⑤ applies to `argocd-hub-cluster`: the script runs against one cluster, and its output goes
to the other.

## How Argo CD deploys into the second cluster

<!-- markdownlint-disable MD033 -->
<img src="diagrams/two-cluster-reference/runtime.light.png" alt="Argo CD's repo-server clones apps/hello-world/base from this repository. The application controller reads the cluster Secret and the AppProject, then calls deploy-hub-cluster's API on port 6443 with the bearer token and checks the API's certificate against caData. The API authenticates the token as kube-system/team1-argocd-manager, which has admin only in app-team-a and app-team-b; hello-world lands in app-team-a, and other-ns is refused.">
<!-- markdownlint-enable MD033 -->

*Argo CD runs only in `argocd-hub-cluster`; `deploy-hub-cluster` sees one ServiceAccount calling its API.
hello-world syncs into `app-team-a`, and `other-ns` is refused twice: Argo CD does not manage it, and the token has
no rights there. Built and measured in CI.*

```text
GIT (outside both)         ARGOCD-HUB-CLUSTER                         DEPLOY-HUB-CLUSTER
this repository     -->    argocd-repo-server                         kube-system
apps/hello-world/base      clones over HTTPS, renders the base          SA team1-argocd-manager
                                 | rendered manifests                        ^ authenticates as
                                 v                                           :
                           argocd-application-controller  -- HTTPS -->  kube-apiserver :6443
                             ^ credentials    ^ allowed targets            | create, patch
                             :                :                            v
                           cluster Secret     AppProject                app-team-a: RoleBinding -> admin
                           namespaces:        destinations:               hello-world Deployment,
                           app-team-a,        app-team-a,                 Service, ConfigMap
                           app-team-b         app-team-b                app-team-b: RoleBinding -> admin
                           bearerToken,       no cluster-scoped kinds   other-ns: no RoleBinding,
                           caData                                         not in the list -> refused
```

The path of one sync, in order:

1. `argocd-repo-server` clones this repository at the pushed commit, using the repository Secret's read-only
   token, and renders `apps/hello-world/base` with kustomize.
2. `argocd-application-controller` takes the Application `hello-world`, checks its destination against the
   AppProject (`app-team-a` and `app-team-b` only, no cluster-scoped kinds), and reads the cluster Secret for the
   server URL, the bearer token and `caData`.
3. It calls `deploy-hub-cluster`'s API over HTTPS and checks the API's certificate against `caData` (with
   `insecure: true` it skips that check).
4. The API authenticates the token as `system:serviceaccount:kube-system:team1-argocd-manager`. RBAC allows
   `admin` in `app-team-a` and `app-team-b` through their RoleBindings, and nothing else.
5. The controller creates the ConfigMap, Deployment and Service in `app-team-a`, then watches them;
   `selfHeal` puts back anything deleted on the cluster.
6. Because `namespaces` is set in the cluster Secret, Argo CD watches only those namespaces, and
   `resource.respectRBAC: normal` makes it skip resource types the token cannot list.

What stops an app from leaving its namespaces:

| Guard | Where | What it refuses |
|---|---|---|
| AppProject `destinations` | `argocd-hub-cluster` | an Application in that project aimed anywhere else |
| `namespaces` in the cluster Secret | `argocd-hub-cluster` | any other namespace, for every project: `forbidden-probe` uses the `default` project and still gets "namespace other-ns … is not managed" |
| `clusterResources: "false"` and `clusterResourceWhitelist: []` | `argocd-hub-cluster` | cluster-scoped kinds: CRDs, ClusterRoles, namespaces |
| RoleBindings to `admin` | `deploy-hub-cluster` | everything outside the bound namespaces, even if Argo CD were told to try |

The last guard is the one the OpenShift admins own. The first three are configuration on the Argo CD side and can
be changed by whoever runs Argo CD.

## What the test proves

`.github/workflows/argocd-two-clusters.yaml` runs each stage as its own step. Run
[48534148968](https://github.com/ephico2real2/argocd-ns-kubeconfig/actions/runs/48534148968) passed all 38
checks with Argo CD v3.6.6:

- runbook steps 1–7 with a CA file, with the CA taken from the API URL, and with `INSECURE=true`;
- `make-argocd-kubeconfig.sh` against `deploy-hub-cluster` with `--ca-file` (a Secret with `caData`), with
  `--insecure` (`"insecure": true`, no `caData`), and with the CA from the API URL, every step 6 check `ok`;
- the script's cluster Secret, with `caData`, applied to `argocd-hub-cluster` as Argo CD's only way in;
- hello-world Synced and Healthy in `app-team-a`, answering "Hello, world from Argo CD" on its Service;
- `forbidden-probe` never synced and created nothing in `other-ns`;
- a cluster Secret with a wrong `caData` cannot reach the cluster; every other Secret lets Argo CD restore a
  deleted Service: the script's with `caData` and without it (`--insecure`), the script's with the CA from the API
  URL, and the runbook's three.

## From kind to OpenShift

| In the kind test | On-prem |
|---|---|
| `argocd-hub-cluster` | the other team's cluster running open-source Argo CD |
| `deploy-hub-cluster` | our OpenShift cluster |
| API at the node IP, `172.18.0.x:6443` | `api.<cluster>.<domain>:6443`, the hostname on the custom certificate |
| the kind CA | the corporate root CA and intermediates |
| this GitHub repository | an on-prem GitLab repository |
| `docker.io/nginxinc/nginx-unprivileged` | the same image mirrored to the on-prem registry (`apps/hello-world/overlays/openshift`) |
| a Service, reached from a pod | a Route, from the OpenShift overlay |
| the runner as kind admin | `oc login` as a cluster admin |

kind cannot show OpenShift's SCCs, Routes, the corporate certificate chain, or what happens to the token Secret
across OpenShift upgrades; `manual-runbook.md` covers those.

## Diagram sources

The two figures are drawn on `docs/diagrams/two-cluster-reference/source.html` with
[diagram-kit](https://github.com/ephico2real2/diagram-kit) v0.2.6, and rendered to the PNGs beside it:

```sh
python3 -m venv .venv
.venv/bin/pip install "diagram-kit @ git+https://github.com/ephico2real2/diagram-kit@v0.2.6"
.venv/bin/playwright install chromium
.venv/bin/diagram-render docs/diagrams/two-cluster-reference/source.html docs/diagrams/two-cluster-reference setup,runtime
```

`.github/workflows/diagrams.yaml` runs the kit's checks on every page and renders the PNGs as an artifact. The
page, the PNGs and the text versions in this document change together, in one commit. The figures were drawn from
`test/kind/run.sh`, `manual-runbook.md` and the CI run above.
