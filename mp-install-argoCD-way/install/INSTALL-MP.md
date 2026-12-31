# Install the MP

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

Install TSB 1.14.3005, upgrade to 1.14.3020 at the end.
Needs `../SETUP.md` and `../PREFLIGHT.md` done. Render and test are manual, and so is the sync of the MP.
The preflight (Argo CD, automatic) runs before and does not install the MP.

Everything runs from `tsb-gitops/mp-install-argoCD-way/install/` unless a path says otherwise.

## What is in this folder

| Path | What | Edit it? |
|---|---|---|
| `versions.yaml` | the chart versions to render (1.14.3005, 1.14.3020) and which customizations go with them | yes |
| `environments/<env>/values.yaml` | Helm values of one cluster. The folder name (`in-cluster`) is the environment name. No secrets | yes |
| `customizations/` | small changes applied to every render of a version family, listed in `versions.yaml`. Now only `1.14-certissuer.yq` | rarely |
| `render.sh` | runs `helm template` and writes `manifests/` and `values/` | no |
| `test.sh` | checks inputs, the render and the safety rules, offline except for the chart download | no |
| `apply-customization.sh` | helper of `render.sh` | no |
| `manifests/<env>/<version>/` | generated: CRD, operator, ManagementPlane CR. Argo CD applies this | no, render it |
| `values/<env>/<version>.yaml` | generated: the final values of each render, for review | no, render it |
| `secrets/<env>/` | ExternalSecrets for the admin, Postgres and Elastic Secrets. Names and Vault paths only, no values | when a Vault path changes |
| `argocd/mp-application.yaml` | the Application of the MP. The version to install is in its `path` | yes, to upgrade |

`manifests/` and `values/` are committed, but they are always generated. To start them again, delete both and run `./render.sh --all`.
Never edit them by hand: `./render.sh --check` reports a changed file as stale.

The environment name is only a folder name in Git. The cluster is chosen by `destination` in the Application (`https://kubernetes.default.svc` is Argo CD's `in-cluster`).
A second cluster needs its own `environments/<name>/`, `secrets/<name>/` and Application.

## 1. Render and test (manual, on the laptop)

Argo CD applies plain YAML from Git, so the Helm chart is flattened first with `helm template`.
Needs `helm`, `yq` and `python3`.

```bash
./render.sh --all        # manifests/in-cluster/<version>/ and values/
./test.sh                # all checks, needs network for the charts
git diff                 # read it
```

Commit and push. Run `./render.sh --check` before every push (it fails if a rendered file is out of date).

Render again, then test, every time one of these changes: `environments/<env>/values.yaml`, `versions.yaml`, a file in `customizations/`, or the chart version.
The result is in `manifests/` and `values/`. They stay in Git (Argo CD reads `manifests/`, and `values/` shows in `git diff` what the final values are).
`./render.sh --all` replaces them in place, so nothing needs to be deleted first. An upgrade has no new render if both versions are listed in `versions.yaml`: only the Application path changes (section 7).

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
argocd app list                                    # all Healthy, including prereqs-root and mp-preflight
kubectl -n mp-preflight logs job/mp-preflight -c check | tail -5      # RESULT: pass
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

`mp` has no automated sync and is not part of `prereqs-root`. Argo CD applies, in this order: the CRD, the operator, then the ManagementPlane CR (after the operator is healthy).

```bash
kubectl -n tsb get pods -w
kubectl -n tsb get managementplane managementplane -o yaml | yq '.status'
```

Wait until the phase is `INSTALLED` and all pods are Running. On the lab (one node) this took about 8 to 10 minutes.
What you see on the way, and it is normal:

- The first status shows `failed to find deployment ...` for every component and `phase: INSTALLING`, until the deployments exist.
- The front envoy stays `ContainerCreating` for about three minutes (`FailedMount: secret "tsb-certs" not found`). The operator creates the `tsb-certs` Certificate later than the others. The kubelet retries, and the pod starts when cert-manager has issued it through `vault-tsb-certs`.
- A few components (`mpc`, `oap`, `tsb-operator-management-plane`, `xcp-operator-central`) restart once. On a single node the control plane can be slow under the install load (leader-election timeouts), so they restart together. It is not a TSB problem unless the count keeps rising.

When it is done:

```bash
kubectl -n tsb get managementplane managementplane -o yaml | yq '.status.phase'      # INSTALLED
kubectl -n tsb get managementplane managementplane -o yaml | yq '.status.components' # every component INSTALLED, version 1.14.3005
```

## 4. Check

Certificates, from cert-manager through Vault:

With `managed: EXTERNAL` TSB still creates its own self-signed issuer (`selfsigned-issuer-management-plane`) and the internal certificates
(`tsb-apiserver-cert`, `tsb-iam-cert`, `tsb-mpc-cert`, `tsb-oap-cert`, `xcp-central-cert`, the internal CAs).
Only `tsb-certs` comes from `vault-tsb-certs`. `istio-intermediate-ca-<cluster>` comes from `vault-istio-ca` when a control plane cluster is registered.

```bash
kubectl -n tsb get certificate                     # tsb-certs READY True
kubectl get clusterissuer                          # both READY True
kubectl -n tsb get secret tsb-certs -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -subject -issuer   # issuer: Y (the subject is empty, the name is in the SAN)
openssl s_client -connect <EXTERNAL-IP>:8443 </dev/null 2>/dev/null | openssl x509 -noout -issuer -dates                # what the front envoy serves
```

Front envoy and login:

```bash
kubectl -n tsb get svc envoy                       # EXTERNAL-IP from MetalLB
```

Open `https://<EXTERNAL-IP>:8443` and log in as `admin` with the password in Vault (`secret/tsb/admin`).
The browser shows a warning until R is trusted. R is `~/pki-R/R.crt`.

## 5. Keep checking (postflight)

After the MP is installed, apply the postflight Application once. It stays, and checks the MP every hour:

```bash
kubectl -n argocd apply -f mp-install-argoCD-way/postflight/application.yaml          # from tsb-gitops/
```

| What | How |
|---|---|
| Every hour | a CronJob (`mp-postflight` in namespace `mp-postflight`) runs the check |
| Right now | `argocd app sync mp-postflight` (a hook Job runs the same script) |
| Result | `kubectl -n mp-postflight logs job/mp-postflight-now`, `kubectl -n mp-postflight get jobs`, `kubectl -n mp-postflight get cm mp-postflight-last -o yaml` |
| Pause it | `kubectl -n mp-postflight patch cronjob mp-postflight -p '{"spec":{"suspend":true}}'` (set `false` to resume) |

What it checks: the ManagementPlane phase, every component and the version; every Deployment ready and no pod crash-looping (restarts over 5 are a WARN);
every Certificate Ready and not close to expiry (WARN under 15 days, FAIL under 3); both ClusterIssuers, the ClusterSecretStore and the ExternalSecrets of `tsb`;
Vault reachable and unsealed; the front envoy answers and its certificate verifies against Y.

It is read-only. It never reads a Secret or gets a token. It cannot log in as `admin`, because that needs the password.
A failed hourly run stays in `kubectl -n mp-postflight get jobs` (the last 5 failed, 3 successful). Argo CD does not alert on it. Add a notification later if you need one.
On an upgrade, change `EXPECTED_VERSION` in `postflight/config.yaml` together with the version in `mp-application.yaml` (`./test.sh` checks that they match).

## 6. If it does not come up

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

## 7. Upgrade to 1.14.3020

Both versions are rendered already, and the images are in the registry (the check looks them up).

1. Take a Postgres backup (not automated here).
2. In `argocd/mp-application.yaml` change the version in the path:

   ```yaml
   path: mp-install-argoCD-way/install/manifests/in-cluster/1.14.3020
   ```

3. In `../postflight/config.yaml` set `EXPECTED_VERSION` to the new version. Run `./test.sh --quick`, commit and push. Then apply the file and sync by hand (from `tsb-gitops/`):

   ```bash
   kubectl -n argocd apply -f mp-install-argoCD-way/install/argocd/mp-application.yaml
   argocd app diff mp                               # only the operator image and the chart label change
   argocd app sync mp
   kubectl -n tsb get pods -w
   ```

The CRD and the CR settings are the same in both versions. Rollback is the same change in the other direction.

## 8. Remove the MP

Only if you want to start again. Nothing here is rehearsed on the lab.

```bash
kubectl -n tsb delete managementplane managementplane      # the operator removes the components. Wait for the pods to go
argocd app delete mp                                       # no cascade: the operator and its RBAC stay, remove them next
kubectl -n tsb delete deploy,svc,sa --all
kubectl delete crd managementplanes.install.tetrate.io
```

Then the preflight can be reset (`../PREFLIGHT.md`, section 4). The namespace `tsb` and the three Secrets belong to `mp-secrets`.

## 9. Next: the Control Plane

The CP is in `../../cp-install-argoCD-way/` (`PREFLIGHT-CP.md` first).
