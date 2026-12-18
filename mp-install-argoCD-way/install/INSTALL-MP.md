# Install the MP

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

Install TSB 1.14.3005, upgrade to 1.14.3020 at the end.
Needs `../SETUP.md` done. The rest is installed by Argo CD from one root Application.
Only render and test are manual.

Everything runs from `tsb-gitops/mp-install-argoCD-way/install/` unless a path says otherwise.

## 1. Render and test (manual, on the laptop)

Argo CD applies plain YAML from Git, so the Helm chart is flattened first with `helm template`.
Needs `helm`, `yq` and `python3`.

```bash
./render.sh --all        # manifests/in-cluster/<version>/ and values/
./test.sh                # 95 checks, needs network for the charts
git diff                 # read it
```

Commit and push. Run `./render.sh --check` before every push (it fails if a rendered file is out of date).

What is rendered for each version (`manifests/in-cluster/<version>/`):

| File | Sync wave |
|---|---|
| `crd.yaml` (ManagementPlane CRD, the operator cannot install its own) | -5 |
| operator: Deployment, RBAC, ServiceAccount, Service | 0 |
| `mpcr.yaml` (ManagementPlane CR) | 10 |

The ExternalSecrets for the three Secrets (`secrets/in-cluster/`) are at wave -1, so the Secrets exist before the operator starts.
There is no Secret in the rendered output.

Settings are in `environments/in-cluster/values.yaml`. `certIssuer` uses the two ClusterIssuers from the preflight:

| Certificate | ClusterIssuer |
|---|---|
| `tsb-certs` (front envoy) | `vault-tsb-certs` (Y) |
| Istio intermediate CAs | `vault-istio-ca` (X) |

## 2. Before the first sync

- Vault KV has the values (`../SETUP.md` section 5.6): `secret/tsb/admin` (password), `secret/tsb/postgres`, `secret/tsb/elastic`.
- The addresses in `../PREFLIGHT.md` section 1 are filled in.
- The Application health patch is applied (`../SETUP.md` section 3).

## 3. Install

One file starts everything, from `tsb-gitops/`:

```bash
kubectl -n argocd apply -f argocd-config/appproject-tsb.yaml
kubectl -n argocd apply -f mp-install-argoCD-way/preflight/prereqs/appproject.yaml
kubectl -n argocd apply -f mp-install-argoCD-way/root-application.yaml
```

`mp-install-root` syncs its child Applications in waves and waits for each wave to be Healthy:

| Wave | Application | What |
|---|---|---|
| 0 | `cert-manager`, `external-secrets` | cert-manager, ESO and the Vault store |
| 1 | `pki` | ClusterIssuers `vault-tsb-certs` and `vault-istio-ca` |
| 2 | `image-sync` | TSB images to the local registry |
| 3 | `mp-install-check` | the check of everything above (`../PREFLIGHT.md`) |
| 4 | `mp` | the Management Plane |

A failed check stops the install: `mp` does not start.

Inside `mp`, Argo CD applies the CRD first, then the three Secrets, then the operator, then the ManagementPlane CR.

```bash
argocd app list
kubectl -n tsb get externalsecret                  # all three Ready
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
| `mp-install-root` stuck at a wave | `argocd app list`: the first Application that is not Healthy. `argocd app get <name>` |
| `mp` does not start | the check failed: `kubectl -n preflight logs job/mp-install-check -c check` |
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
2. In `argocd/apps/mp.yaml` change the version in the first path:

   ```yaml
   path: mp-install-argoCD-way/install/manifests/in-cluster/1.14.3020
   ```

3. Run `./test.sh --quick`, commit and push. `mp` syncs by itself (the root applies the change, `mp` has automated sync).

   ```bash
   argocd app diff mp                               # only the operator image and the chart label change
   kubectl -n tsb get pods -w
   ```

The CRD and the CR settings are the same in both versions. Rollback is the same change in the other direction.
