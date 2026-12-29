# CP values

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

What is in `install/`: only the CP values, `environments/in-cluster/values.yaml`. They are kept by hand (no render).
The CP preflight (`../PREFLIGHT-CP.md`) makes the Secrets, so no Secret and no secret value is in this file.

## Where the values come from

Start from what the MP gives:

```bash
curl -sk -u admin:<password> "https://<envoy>:8443/v2/organizations/tetrate/clusters/<name>?includeInstallTemplate=true" | jq '.installTemplate.helm.spec'
```

This makes a new key for the cluster's service account every time, so fetch it once. Use only `spec` (never `secrets`), then change:
`telemetryStore.elastic` (the Elasticsearch service instead of the front envoy), `hub`, and the customizations below.
The `spec` of the chart values is the `spec` of the ControlPlane CR.

## Customizations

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

Rules the operator applies, and `../../mp-install-argoCD-way/install/test.sh` checks (section 9):

- `isolationBoundaries` must hold the boundary `global` with the revision `default`. `default` cannot be in another boundary.
- Revision names are unique across all boundaries (lowercase letters, digits and `-`, at most 56 characters).
- The CNI `revision` must be one of the revisions.
- Every revision needs an `istio:` section (it can be `{}`).
- One `overlays` entry per object. If two entries name the same object, only the last one is applied, so put all patches of one object in one entry.

Each extra revision runs its own istiod, and the CNI is a DaemonSet. On the single lab node this adds load.

## Check

```bash
cd mp-install-argoCD-way/install && ./test.sh --quick      # section 9
```
