# Install the MP

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

Install TSB 1.14.3005, upgrade to 1.14.3020 at the end.
Needs `../SETUP.md` and `../PREFLIGHT.md` done (the check must be PASS).

Everything runs from `tsb-gitops/mp-install-argoCD-way/install/` unless a path says otherwise.

## 1. Render (manual, on the laptop)

Argo CD applies plain YAML from Git, so the Helm chart is flattened first with `helm template`.
Needs `helm`, `yq` and `python3`.

```bash
./render.sh --all        # manifests/in-cluster/<version>/, values/, crds/
./test.sh                # 83 checks, needs network for the charts
git diff                 # read it
```

Commit and push. After this, run `./render.sh --check` before every push (it fails if a rendered file is out of date).

What is rendered: the operator (Deployment, RBAC, ServiceAccount, Service) and the ManagementPlane CR.
The CR has sync-wave 10, so the operator is started first. There is no Secret in the output.

Settings are in `environments/in-cluster/values.yaml`. `certIssuer` uses the two ClusterIssuers from the preflight:

| Certificate | ClusterIssuer |
|---|---|
| `tsb-certs` (front envoy) | `vault-tsb-certs` (Y) |
| Istio intermediate CAs | `vault-istio-ca` (X) |

## 2. ManagementPlane CRD (once)

The operator cannot install its own CR definition, so apply it by hand:

```bash
kubectl apply --server-side -f crds/1.14.3005/
kubectl get crd managementplanes.install.tetrate.io
```

The operator installs the other CRDs when it starts. 1.14.3005 and 1.14.3020 have the same CRD.

## 3. Secrets

The three Secrets come from Vault KV through ESO (`secrets/in-cluster/`). Nothing secret is in Git.

| Secret | Vault KV |
|---|---|
| `admin-credentials` | `secret/tsb/admin` (password, stored as sha256 like the chart does) |
| `postgres-credentials` | `secret/tsb/postgres` |
| `elastic-credentials` | `secret/tsb/elastic` |

The values must be in Vault already (`../SETUP.md` section 5.6). Then:

```bash
kubectl -n argocd apply -f argocd/secrets-application.yaml
kubectl -n tsb get externalsecret                  # all three SecretSynced / Ready
kubectl -n tsb get secret admin-credentials postgres-credentials elastic-credentials
```

If an ExternalSecret is not Ready: `kubectl -n tsb describe externalsecret <name>`.

## 4. Install

```bash
kubectl -n argocd apply -f argocd/applicationset.yaml
argocd app get mp                                  # OutOfSync, nothing is applied yet
argocd app sync mp
```

The ApplicationSet reads `environments/in-cluster/active.yaml` (the version to run). Sync is manual.

Argo CD starts the operator first and the ManagementPlane CR after the operator is healthy.

```bash
kubectl -n tsb get pods -w
kubectl -n tsb get managementplane managementplane -o yaml | yq '.status'
```

Wait until all pods are Running (a few minutes). The `tsb` namespace should have the operator, `tsb`, `iam`, `mpc`, `oap`, `otel-collector`, `web`, `envoy` and `xcp-central`.

## 5. Check

Certificates, from cert-manager through Vault:

```bash
kubectl -n tsb get certificate                     # tsb-certs, istio-intermediate-ca-<cluster> if a CP exists: READY True
kubectl get clusterissuer                          # both READY True
kubectl -n tsb get secret tsb-certs -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -subject -issuer   # issuer: Y
```

Front envoy and login:

```bash
kubectl -n tsb get svc envoy                       # EXTERNAL-IP from MetalLB
```

Open `https://<EXTERNAL-IP>:8443` and log in as `admin` with the password in Vault (`secret/tsb/admin`).
The browser shows a warning until R is trusted. R is `~/pki-R/R.crt`.

Run the preflight check again (change `RUN_ID` in `../preflight/check/config.yaml`). The pki, ESO and Postgres lines must stay PASS.

## 6. If it does not come up

| What you see | Look at |
|---|---|
| Operator Pending or ImagePullBackOff | the image is missing in the registry: `kubectl -n tsb describe pod`, then the preflight check (image lists) |
| CR rejected by the webhook | the message names the field. `certIssuer` keys are the usual cause: `kubectl -n tsb describe managementplane` |
| ExternalSecret not Ready | Vault path or key is wrong: `kubectl -n tsb describe externalsecret <name>` |
| `tsb-certs` Certificate not Ready | `kubectl -n tsb describe certificate tsb-certs`, `kubectl get clusterissuer`, Vault log |
| Postgres or ES errors in the `tsb` or `oap` pod | the Secret content: compare with `kubectl -n tsb get secret <name> -o yaml` |
| Pod Pending (anti-affinity) | one node: the lab values already set `replicaCount: 1`. A new component may need the same |
| `mp` OutOfSync only on `ManagementPlane` | the operator changed a field of the CR. `argocd app diff mp` shows which one |

## 7. Upgrade to 1.14.3020

Both versions are rendered already, and the images are in the registry (the preflight check looks them up).

1. Take a Postgres backup (not automated here).
2. Change the version in `environments/in-cluster/active.yaml`:

   ```yaml
   version: 1.14.3020
   ```

3. Commit and push. Then:

   ```bash
   ./test.sh --quick
   argocd app get mp                                # OutOfSync
   argocd app diff mp                               # only the operator image and the chart label change
   argocd app sync mp
   kubectl -n tsb get pods -w
   ```

The CRD does not change between these two versions (`./render.sh --all` prints "CRDs: identical").
If the CRD differs in a later version, apply `crds/<version>/` by hand before the sync.

Rollback is the same change in the other direction.
