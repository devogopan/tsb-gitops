# Install the CP (TSB 1.14.3005)

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

The Control Plane in the namespace `istio-system`, installed by Argo CD from rendered YAML in Git. Same flow as the MP (`../../mp-install-argoCD-way/install/INSTALL-MP.md`):
render and test by hand, the CP preflight, then a manual sync.
Everything runs from `tsb-gitops/cp-install-argoCD-way/install/` unless a path says otherwise.

## What is in this folder

| Path | What |
|---|---|
| `environments/<env>/values.yaml` | the CP values of a cluster, kept by hand. One folder per cluster. The cluster name is in the folder name |
| `versions.yaml` | the versions that are rendered (1.14.3005 install, 1.14.3020 upgrade), and the customizations per version (none) |
| `render.sh` | flattens the `controlplane` chart into `manifests/` and `values/` for every environment and version |
| `values/<env>/<version>.yaml` | generated: the environment values plus the customizations of the version |
| `manifests/<env>/<version>/` | generated, committed: the CRD, the operator, the ControlPlane CR (9 files). No Secret |
| `test.sh` | local tests, no cluster needed. `--quick` skips the chart download |
| `apply-customization.sh` | applies one customization file (same script as the MP) |
| `argocd/appproject.yaml` | the AppProject `cp-install` (only `istio-system`, the CRD and the two RBAC cluster kinds) |
| `argocd/cp-application.yaml` | the Application `cp` (manual sync) |

## 1. The values

`environments/in-cluster/values.yaml` is the `spec` of the ControlPlane CR plus the operator settings (`image`, `operator`). No secrets.
The CP preflight makes the Secrets (`mp-certs`, `es-certs`, `cluster-service-account`, `elastic-credentials`), so `secrets:` is not in the values.
`render.sh` and `test.sh` refuse a `secrets:` block.

To start from what the MP gives (it makes a new key for the cluster's service account every time, so fetch it once):

```bash
curl -sk -u admin:<password> "https://<envoy>:8443/v2/organizations/tetrate/clusters/<name>?includeInstallTemplate=true" | jq '.installTemplate.helm.spec'
```

Use only `spec` (never `secrets`), then change `telemetryStore.elastic` (the Elasticsearch service instead of the front envoy), `hub` and the customizations.

### Customizations

What the customer changes by hand in the ControlPlane CR goes in this file, so it is in Git.
Reference: <https://docs.tetrate.io/service-bridge/operations/kube-customization>.

| What | Where in `values.yaml` |
|---|---|
| Istio CNI | `spec.components.istio.kubeSpec.CNI` (`revision`, `binaryDirectory`, `configurationDirectory`, `chained`) |
| Another Istio revision, in an isolation boundary | `spec.components.xcp.isolationBoundaries[].revisions[]` (same Istio version: leave `tsbVersion` empty) |
| Isolation boundaries on | `operator.deployment.env` `ISTIO_ISOLATION_BOUNDARIES=true` |
| Anything on a revision's Istio (resources, host aliases, CNI privileged, mesh config) | `...revisions[].istio.kubeSpec.overlays[]`, an `IstioOperator` named `xcp-iop-<revision>` with `patches` (path, value) |
| A component's Deployment, Service, env | `spec.components.<component>.kubeSpec` (`deployment`, `service`, `overlays`) |

Examples are in the file (sidecar resources, privileged CNI).

Rules the operator applies, and `test.sh` checks (section 6):

- `isolationBoundaries` must hold the boundary `global` with the revision `default`. `default` cannot be in another boundary.
- Revision names are unique across all boundaries (lowercase letters, digits and `-`, at most 56 characters).
- The CNI `revision` must be one of the revisions.
- Every revision needs an `istio:` section (it can be `{}`).
- One `overlays` entry per object. If two entries name the same object, only the last one is applied, so put all patches of one object in one entry.

Each extra revision runs its own istiod, and the CNI is a DaemonSet. On the single lab node this adds load.

## 2. Render and test (by hand)

```bash
./render.sh --all          # every environment and version into manifests/ and values/
./test.sh                  # needs network (it renders again and compares). ./test.sh --quick: committed files only
git diff                   # read what changed
```

Commit and push the result. `./render.sh --check` shows a stale render without changing anything.
To add a version: add it to `versions.yaml`, run `./render.sh --all`, commit.
To add a cluster: copy `environments/in-cluster/` to `environments/<name>/` and change the values (cluster name, host, hub).

## 3. Before the sync

```bash
argocd app list                                                        # cp-preflight Healthy, the MP Applications Healthy
kubectl -n cp-preflight get cm cp-preflight-last -o yaml | yq '.data'  # result: pass
kubectl -n istio-system get secret                                     # mp-certs, cluster-service-account, elastic-credentials (es-certs if ES_TLS)
```

The CP preflight is the gate (`../PREFLIGHT-CP.md`). Nothing of the CP is installed yet. The cluster name in `values.yaml` (`managementPlane.clusterName`)
must be the `CLUSTER_NAME` of the preflight (`test.sh` checks).

## 4. Install (manual sync)

From `tsb-gitops/`:

```bash
kubectl -n argocd apply -f cp-install-argoCD-way/install/argocd/appproject.yaml
kubectl -n argocd apply -f cp-install-argoCD-way/install/argocd/cp-application.yaml
argocd app get cp                                  # OutOfSync, nothing applied
argocd app sync cp
```

`cp` has no automated sync. Argo CD applies, in this order: the CRD, the operator, then the ControlPlane CR (after the operator is healthy).

```bash
kubectl -n istio-system get pods -w
kubectl -n istio-system get controlplane controlplane -o yaml | yq '.status'
```

The status holds `phase`, `components`, `managementPlaneConnection` and `telemetryStoreConnection`. Wait until the phase is `INSTALLED`.
The cluster must show as connected in TSB:

```bash
curl -sk -u admin:<password> https://<envoy>:8443/v2/organizations/tetrate/clusters/<name> | jq '.state'
```

## 5. Keep checking (postflight)

After the CP is installed, apply the postflight Application once. It stays, and checks the CP every hour:

```bash
kubectl -n argocd apply -f cp-install-argoCD-way/postflight/application.yaml          # from tsb-gitops/
```

| When | How |
|---|---|
| Every hour | a CronJob (`cp-postflight` in namespace `cp-postflight`) runs the check |
| Right now | `argocd app sync cp-postflight` (a hook Job runs the same script) |
| Result | `kubectl -n cp-postflight logs job/cp-postflight-now`, `kubectl -n cp-postflight get cm cp-postflight-last -o yaml` |
| Pause it | `kubectl -n cp-postflight patch cronjob cp-postflight -p '{"spec":{"suspend":true}}'` (set `false` to resume) |

What it checks (read-only, no Secret is read): the ControlPlane phase, components and version (`EXPECTED_VERSION` in `postflight/config.yaml`,
the same as the `cp` Application), the connection to the Management Plane, the connection to the telemetry store, Deployments and pods in `istio-system`, the ExternalSecrets.
A FAIL fails the Job. `./test.sh` checks that `EXPECTED_VERSION` is the version in `argocd/cp-application.yaml`: change both on an upgrade.

With OAP scaled to 0 (lab), the component status of OAP makes the postflight FAIL. A lost telemetry store connection is only a WARN then.

## 6. If it does not come up

| What you see | Look at |
|---|---|
| `cp` stays OutOfSync | it is manual: `argocd app sync cp` |
| `cp` rejected by the project | the AppProject `cp-install` was not applied (section 4) |
| Operator Pending or ImagePullBackOff | the image is missing in the registry: `kubectl -n istio-system describe pod`, then the check of the MP preflight (image lists) |
| CR rejected by the webhook | the message names the field. The isolation boundary and CNI rules above are the usual cause: `kubectl -n istio-system describe controlplane` |
| Pods wait for a Secret | one of the four Secrets is missing: `kubectl -n istio-system get secret`, then `../PREFLIGHT-CP.md` |
| `managementPlaneConnection` not connected | the host, port and `mp-certs` (does it hold R), the key in `cluster-service-account`, the front envoy |
| `telemetryStoreConnection` not connected | `elastic-credentials` and the Elasticsearch service address in the values |
| Pod Pending (anti-affinity or CPU) | one node: lower replicas in the values, or remove the extra revision and the CNI while testing |
| `cp` OutOfSync only on `ControlPlane` | the operator changed a field of the CR. `argocd app diff cp` shows which one |

## 7. Upgrade to 1.14.3020

Both versions are rendered already.

1. In `argocd/cp-application.yaml` change the version in the path:

   ```yaml
   path: cp-install-argoCD-way/install/manifests/in-cluster/1.14.3020
   ```

2. Set `EXPECTED_VERSION` in `../postflight/config.yaml` to the same version. Run `./test.sh --quick`, commit and push. Then apply the file and sync by hand (from `tsb-gitops/`):

   ```bash
   kubectl -n argocd apply -f cp-install-argoCD-way/install/argocd/cp-application.yaml
   argocd app diff cp                               # only the operator image and the chart label change
   argocd app sync cp
   kubectl -n istio-system get pods -w
   ```

The MP is upgraded first (`../../mp-install-argoCD-way/install/INSTALL-MP.md`, section 7). Rollback is the same change in the other direction.

## 8. Remove the CP and start again

Only if you want to start again. Nothing here is rehearsed on the lab.

```bash
kubectl -n istio-system delete controlplane controlplane     # the operator removes the components. Wait for the pods to go
argocd app delete cp                                         # no cascade: the operator and its RBAC stay, remove them next
kubectl delete -f manifests/in-cluster/1.14.3005/ --ignore-not-found     # exactly what was rendered: operator, RBAC, the CRD
```

Also remove the postflight: `argocd app delete cp-postflight --cascade -y`, then `kubectl delete ns cp-postflight`.

Check what the operator left (`kubectl get crd | grep -E 'tetrate|istio'`) before you delete more.
Then reset the CP preflight (`../PREFLIGHT-CP.md`, section 4): it removes the Secrets, the Application `cp-preflight` and the cluster in TSB, so the next run starts clean.
The AppProject `cp-install` can stay.
