# Install the MP

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

Install TSB 1.14.3005, upgrade to 1.14.3020 at the end.
Needs `../SETUP.md` and `../PREFLIGHT.md` done. Render and test are manual, and so is the sync of the MP.
The preflight (Argo CD, automatic) runs before and does not install the MP.

Everything runs from `tsb-gitops/mp-install-argoCD-way/install/` unless a path says otherwise.

## 1. Render and test (manual, on the laptop)

Argo CD applies plain YAML from Git, so the Helm chart is flattened first with `helm template`.
Needs `helm`, `yq` and `python3`.

```bash
./render.sh --all        # manifests/in-cluster/<version>/ and values/
./test.sh                # all checks, needs network for the charts
git diff                 # read it
```

Commit and push. Run `./render.sh --check` before every push (it fails if a rendered file is out of date).

What is rendered for each version (`manifests/in-cluster/<version>/`):

| File | Sync wave |
|---|---|
| `crd.yaml` (ManagementPlane CRD, the operator cannot install its own) | -5 |
| operator: Deployment, RBAC, ServiceAccount, Service | 0 |
| `mpcr.yaml` (ManagementPlane CR) | 10 |

There is no Secret in the rendered output. The three Secrets come from ESO (`secrets/in-cluster/`, Application `mp-secrets`).

Settings are in `environments/in-cluster/values.yaml`. `certIssuer` uses the two ClusterIssuers from the preflight:

| Certificate | ClusterIssuer |
|---|---|
| `tsb-certs` (front envoy) | `vault-tsb-certs` (Y) |
| Istio intermediate CAs | `vault-istio-ca` (X) |

## 2. Before the sync

The preflight is the gate. Look at it yourself:

```bash
argocd app list                                    # all Healthy, including mp-install-root and mp-install-check
kubectl -n preflight logs job/mp-install-check -c check | tail -5      # RESULT: pass
kubectl -n tsb get externalsecret,secret           # admin-credentials, postgres-credentials, elastic-credentials
```

The Secrets already exist (Application `mp-secrets`). Nothing of the MP is installed yet.

## 3. Install (manual sync)

From `tsb-gitops/`:

```bash
kubectl -n argocd apply -f mp-install-argoCD-way/install/argocd/mp-application.yaml
argocd app get mp                                  # OutOfSync, nothing applied
argocd app sync mp
```

`mp` has no automated sync and is not part of `mp-install-root`. Argo CD applies, in this order: the CRD, the operator, then the ManagementPlane CR (after the operator is healthy).

```bash
kubectl -n tsb get pods -w
kubectl -n tsb get managementplane managementplane -o yaml | yq '.status'
```

Wait until all pods are Running (a few minutes).

## 4. Check

Certificates, from cert-manager through Vault:

```bash
kubectl -n tsb get certificate                     # tsb-certs READY True
kubectl get clusterissuer                          # both READY True
kubectl -n tsb get secret tsb-certs -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -subject -issuer   # issuer: Y
```

Front envoy and login:

```bash
kubectl -n tsb get svc envoy                       # EXTERNAL-IP from MetalLB
```

Open `https://<EXTERNAL-IP>:8443` and log in as `admin` with the password in Vault (`secret/tsb/admin`).
The browser shows a warning until R is trusted. R is `~/pki-R/R.crt`.

## 5. If it does not come up

| What you see | Look at |
|---|---|
| `mp` stays OutOfSync | it is manual: `argocd app sync mp` |
| Operator Pending or ImagePullBackOff | the image is missing in the registry: `kubectl -n tsb describe pod`, then the check (image lists) |
| CR rejected by the webhook | the message names the field. `certIssuer` keys are the usual cause: `kubectl -n tsb describe managementplane` |
| ExternalSecret not Ready | Vault path or key is wrong: `kubectl -n tsb describe externalsecret <name>` |
| `tsb-certs` Certificate not Ready | `kubectl -n tsb describe certificate tsb-certs`, `kubectl get clusterissuer`, Vault log |
| Postgres or ES errors in the `tsb` or `oap` pod | the Secret content: compare with `kubectl -n tsb get secret <name> -o yaml` |
| Pod Pending (anti-affinity) | one node: the lab values already set `replicaCount: 1`. A new component may need the same |
| `mp` OutOfSync only on `ManagementPlane` | the operator changed a field of the CR. `argocd app diff mp` shows which one |

## 6. Upgrade to 1.14.3020

Both versions are rendered already, and the images are in the registry (the check looks them up).

1. Take a Postgres backup (not automated here).
2. In `argocd/mp-application.yaml` change the version in the path:

   ```yaml
   path: mp-install-argoCD-way/install/manifests/in-cluster/1.14.3020
   ```

3. Run `./test.sh --quick`, commit and push. Then apply the file and sync by hand (from `tsb-gitops/`):

   ```bash
   kubectl -n argocd apply -f mp-install-argoCD-way/install/argocd/mp-application.yaml
   argocd app diff mp                               # only the operator image and the chart label change
   argocd app sync mp
   kubectl -n tsb get pods -w
   ```

The CRD and the CR settings are the same in both versions. Rollback is the same change in the other direction.

## 7. Remove the MP

Only if you want to start again. Nothing here is rehearsed on the lab.

```bash
kubectl -n tsb delete managementplane managementplane      # the operator removes the components. Wait for the pods to go
argocd app delete mp                                       # no cascade: the operator and its RBAC stay, remove them next
kubectl -n tsb delete deploy,svc,sa --all
kubectl delete crd managementplanes.install.tetrate.io
```

Then the preflight can be reset (`../PREFLIGHT.md`, section 4). The namespace `tsb` and the three Secrets belong to `mp-secrets`.
