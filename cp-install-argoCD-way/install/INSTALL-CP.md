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
Render again, then test, every time one of these changes: `environments/<env>/values.yaml`, `versions.yaml`, or the chart version.
The result is in `manifests/` and `values/`. They stay in Git (Argo CD reads `manifests/`, and `values/` shows in `git diff` what the final values are).
`./render.sh --all` replaces them in place, so nothing needs to be deleted first. An upgrade has no new render if both versions are listed in `versions.yaml`: only the Application path changes (section 7).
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

After the CP is installed, apply the postflight Application once. It stays, and checks the CP every hour (after its first sync):

```bash
kubectl -n argocd apply -f cp-install-argoCD-way/postflight/application.yaml          # from tsb-gitops/
```

| When | How |
|---|---|
| Every hour | a CronJob (`cp-postflight` in namespace `cp-postflight`) runs the check |
| First run, and every run on purpose | `argocd app sync cp-postflight` (a hook Job runs the same script, then the traffic test follows) |
| Result | `kubectl -n cp-postflight logs job/cp-postflight-now`, `kubectl -n cp-postflight get cm cp-postflight-last -o yaml` |
| Pause it | `kubectl -n cp-postflight patch cronjob cp-postflight -p '{"spec":{"suspend":true}}'` (set `false` to resume) |

What the check Job reads (read-only, no Secret is read): the ControlPlane phase, components and version (`EXPECTED_VERSION` in `postflight/config.yaml`,
the same as the `cp` Application), the connection to the Management Plane, the connection to the telemetry store, Deployments and pods in `istio-system`, the ExternalSecrets.
A FAIL fails the Job. `./test.sh` checks that `EXPECTED_VERSION` is the version in `argocd/cp-application.yaml`: change both on an upgrade.

With OAP scaled to 0 (lab, `OAP_DEPLOYMENT`), the postflight does not FAIL for it: the phase FAILED, the OAP component, the lost `managementPlaneConnection` ("failed to fetch connection status for oap") and the telemetry store are WARN. The XCP edge must still be connected, and any other component not INSTALLED is still a FAIL. With one OAP replica everything is a FAIL again.

### Traffic test (a route and a backend from Git)

It is part of the same Application: one sync of `cp-postflight` runs, in this order:

| Order | What |
|---|---|
| 1 | the check Job `cp-postflight-now` (sync wave 1) |
| 2 | the test backend (httpbin), the Certificate, the Tenant, Workspace and Group, then the Istio Gateway and VirtualService of the route zbin-0 (waves 10 to 31) |
| 3 | the traffic Job `cp-traffic` (PostSync): propagation, then a request through the gateway |

If the check Job fails, the sync stops and the test objects are not applied. In the lab the check fails while OAP is scaled to 0, so `CONTINUE_ON_FAIL` in `postflight/config.yaml`
is `"true"`: the sync Job reports the FAIL (see the log and `cp-postflight-last`) and the sync goes on. Set it to `"false"` to make the check a gate. The hourly CronJob always reports its FAIL.

```bash
argocd app sync cp-postflight
kubectl -n cp-postflight logs job/cp-postflight-now      # the check
kubectl -n cp-postflight logs job/cp-traffic             # the traffic test
kubectl -n cp-postflight get cm cp-postflight-last cp-traffic-last -o yaml
```

`postflight/traffic-test/` is a copy of `config/base` and `config/routes/zbin-0` of this repo with three changes (`config/` itself is untouched):
the TLS Secret with a private key is a cert-manager Certificate (`certs-aegle`, self-signed, no key in Git), the Workspace and Group select `cluster108` instead of `demo` and `abc`, and the duplicate `annotations:` keys are merged.
The CP GitOps component must be on (`spec.components.gitops.enabled` in the CP values, it is), because the Tenant, Workspace and Group are TSB objects applied in `tsb-config`.

The traffic Job checks, in this order:

| Step | What |
|---|---|
| propagation | the Tenant, Workspace and Group have the sync status `TSBApplySuccess` (the `SYNC STATUS` column of `kubectl get`, so the Management Plane took them), within `PROPAGATION_TIMEOUT` for all three together |
| backend | httpbin is ready and has the `istio-proxy` sidecar |
| gateway | `t2-gateway` is ready, the Certificate is Ready, the Istio Gateway and VirtualService exist |
| traffic | `curl -k --connect-to zbin-0.aegle.info:8443:t2-gateway.tier2.svc.cluster.local:<service port> https://zbin-0.aegle.info:8443/get` gives 200 from httpbin, within `TRAFFIC_TIMEOUT` |

`--connect-to` sends the request to the gateway Service and keeps the host name and the SNI, so no DNS entry or load balancer address is needed.
Settings are in `postflight/traffic-test/check-config.yaml`. Each FAIL says what is missing and for how long it waited.
The Application has a manual sync, because it creates the TSB Tenant, Workspace and Group. Nothing is applied until you run `argocd app sync cp-postflight`.

To change something (a setting, the script, a test object):

1. Edit the file in `postflight/` or `postflight/traffic-test/`. Settings: `postflight/config.yaml` (check, `CONTINUE_ON_FAIL`) and `postflight/traffic-test/check-config.yaml` (host, port, timeouts).
   Another route: copy `config/routes/zbin-N` into `traffic-test/`, add it to its `kustomization.yaml`, and set `TEST_HOST`.
2. `./test.sh --quick`, then commit and push.
3. `argocd app diff cp-postflight`, then `argocd app sync cp-postflight`. A changed Application file is applied with `kubectl -n argocd apply -f cp-install-argoCD-way/postflight/application.yaml`.

An upgrade needs `EXPECTED_VERSION` in `postflight/config.yaml` changed too (`./test.sh` checks it).
To run without the test: remove `- traffic-test` from `postflight/kustomization.yaml`. `prune` is off, so delete what is left by hand: `kubectl delete ns tier2 app-httpbin`
and the TSB objects in `tsb-config` (`kubectl -n tsb-config delete tenants.tsb.tetrate.io,workspaces.tsb.tetrate.io,groups.gateway.tsb.tetrate.io --all`).
Do not apply `argocd-config/tsb-base-application.yaml` and `tsb-routes-applicationset.yaml` at the same time: they own the same objects.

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
