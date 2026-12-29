# CP preflight

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

Runs after the MP is installed and before the CP.
Needs `../mp-install-argoCD-way/PREFLIGHT.md` done and the MP INSTALLED (`../mp-install-argoCD-way/install/INSTALL-MP.md`, postflight passing).
Everything here is installed by Argo CD from Git, so commit and push before each apply.

## 1. What it needs

- The ClusterSecretStore `vault-backend` allows `cp-preflight` and `istio-system`
  (`../mp-install-argoCD-way/preflight/prereqs/eso-store/clustersecretstore.yaml`). Sync `prereqs-root` once after pulling this change.
- Vault KV `secret/tsb/admin` (the TSB admin password) and `secret/tsb/elastic` (`username`, `password`) exist. They are the ones from `SETUP.md`.
- The cluster name is in `preflight/config.yaml` (`CLUSTER_NAME`). The same name goes in `install/environments/in-cluster/values.yaml` (`clusterName`).
- `VAULT_ADDR` in `preflight/config.yaml` is the Vault address from `SETUP.md` section 5.
- Vault serves its CA chain with the root (`pki_tsb_certs/ca_chain`: Y, then R, as `SETUP.md` signs it). The Job takes R from there at run time.
- `MP_CA_SHA256` in `preflight/config.yaml` pins R: its SHA-256 fingerprint (public). The Job creates `mp-certs` only if R has this fingerprint.
  ```bash
  openssl x509 -in ~/pki-R/R.crt -noout -fingerprint -sha256 | sed 's/^.*=//; s/://g' | tr A-F a-f
  ```
  Empty means no pin: the Job then trusts what Vault serves and prints a WARN. Keep the pin.
- Elasticsearch with TLS: set `ES_TLS: "true"` and `ES_CA_SHA256` in `preflight/config.yaml`. The Job reads the CA from the TLS handshake of the ES service
  (the server must send its CA). In the lab Elasticsearch is plain http, so `es-certs` is not made.

## 2. Run it

```bash
kubectl -n argocd apply -f cp-install-argoCD-way/preflight/application.yaml        # from tsb-gitops/
argocd app sync cp-preflight
kubectl -n cp-preflight logs job/cp-preflight
```

`cp-preflight` has no automated sync, because it creates the Cluster in TSB. Run it on purpose.

What the Job does, in this order. It stops at the first FAIL before it changes anything in TSB:

| Step | What |
|---|---|
| 0 | Elasticsearch (the CP telemetry store) answers, and the ExternalSecret `elastic-credentials` in `istio-system` is synced |
| 1 | R is read from the Vault CA chain and must match `MP_CA_SHA256`. Y (the issuer of `tsb-certs`) must chain to R. Then the Secrets `mp-certs` (`ca.crt`) and, if `ES_TLS` is true, `es-certs` (`ca.crt`, from the ES handshake, matching `ES_CA_SHA256`) are created in `istio-system`, each only if missing |
| 2 | the Secret `cluster-service-account` does not exist yet in `istio-system`. If it exists, the Job stops with PASS: nothing more to do |
| 3 | the certificate of the front envoy verifies against the public certificate of Y. The admin password is not sent otherwise |
| 4 | admin login. The cluster is created in TSB (with its service account and key). If it exists already, a new key is made |
| 5 | the key goes through a pipe into the Secret `cluster-service-account` (`clusterFqn`, `jwk`) in `istio-system` |
| 6 | the service account is in the organization policy (WARN if not seen) |

The Application also creates the namespace `istio-system` and the ExternalSecret `elastic-credentials` (the Secret the CP uses to log in to Elasticsearch, from Vault).

The four Secrets the CP needs, all in `istio-system`, and where each one comes from:

| Secret | Keys | From | Chart value it replaces (not set) |
|---|---|---|---|
| `mp-certs` | `ca.crt` | the root R from Vault at run time, pinned by fingerprint | `secrets.tsb.cacert` |
| `es-certs` | `ca.crt` | the ES CA from the TLS handshake at run time, pinned by fingerprint, only if `ES_TLS` is true | `secrets.elasticsearch.cacert` |
| `cluster-service-account` | `clusterFqn`, `jwk` | made by TSB, written by the Job | `secrets.clusterServiceAccount` |
| `elastic-credentials` | `username`, `password` | Vault KV through ESO | `secrets.elasticsearch.username` and `password` |

A client certificate for Elasticsearch (`clientcert`, `clientkey`) is not covered: the key must come from Vault through an ExternalSecret, never from Git.

Read the result:

```bash
kubectl -n cp-preflight get cm cp-preflight-last -o yaml        # result, cluster, completedAt
kubectl -n istio-system get externalsecret,secret               # elastic-credentials, mp-certs, cluster-service-account (es-certs if ES_TLS)
```

The CP chart must not create these Secrets: `secrets` is not set in the CP values (`./test.sh` checks).

## 3. Credentials and rights

- The admin password exists only while the Job runs (ExternalSecret hook `cp-admin-creds`, deleted by the Job at the end, also after a failure).
- The Job cannot read any Secret. In `istio-system` it can only create Secrets. It checks "exists already" with a server dry run of `create`.
- The private key is never written to a file or to a command line, and never printed. Nothing goes to Git or Vault.
- `elastic-credentials` stays, because the CP uses it all the time. Rotation: `../mp-install-argoCD-way/ROTATION.md` (the Elasticsearch password).

To replace `mp-certs` or `es-certs` (the root R or the Elasticsearch CA was replaced): change the fingerprint in `preflight/config.yaml` (a list is allowed while both are valid),
commit and push, then `kubectl -n istio-system delete secret mp-certs` (or `es-certs`) and `argocd app sync cp-preflight`. The CP picks up the new certificate after a restart of its pods.

To make a new cluster key (lost key, rotation):

```bash
kubectl -n istio-system delete secret cluster-service-account
argocd app sync cp-preflight
```

The old key stays valid in TSB until it is deleted:

```bash
curl -sk -u admin:<password> https://<envoy>:8443/v2/organizations/tetrate/serviceaccounts/auto-cluster-<CLUSTER_NAME>   # keys[].id
curl -sk -u admin:<password> -X DELETE https://<envoy>:8443/v2/organizations/tetrate/serviceaccounts/auto-cluster-<CLUSTER_NAME>/keys/<id>
```

## 4. Start again from a clean state

Keeps the MP, the prerequisites (`PREFLIGHT.md` of the MP), Vault, ES and the registry.
If the CP is installed, remove it first (it has its own Application, not built yet).

```bash
# 1. the Application and what it installed (the hook Job and the ExternalSecret admin password are gone after a run)
argocd app delete cp-preflight --cascade -y
kubectl -n istio-system delete externalsecret --all --ignore-not-found
kubectl -n cp-preflight delete externalsecret --all --ignore-not-found
kubectl delete ns cp-preflight --ignore-not-found

# 2. the Secrets made by the Job (Argo CD does not remove them)
kubectl -n istio-system delete secret cluster-service-account mp-certs es-certs --ignore-not-found
```

`istio-system` was created by this Application. Delete it only if nothing else is in it: `kubectl delete ns istio-system`.
If a namespace stays in Terminating, an ExternalSecret finalizer holds it (the ESO controller must still run, or see `../mp-install-argoCD-way/PREFLIGHT.md` section 4).

To also remove the cluster from TSB, so the next run creates it new (replace the name and the envoy address):

```bash
curl -sk -u admin:<password> -X DELETE https://<envoy>:8443/v2/organizations/tetrate/clusters/<CLUSTER_NAME>
curl -sk -u admin:<password> -X DELETE https://<envoy>:8443/v2/organizations/tetrate/serviceaccounts/auto-cluster-<CLUSTER_NAME>
```

Check that nothing is left:

```bash
argocd app list | grep cp-preflight
kubectl get ns | grep -E 'cp-preflight|istio-system'
kubectl -n istio-system get secret,externalsecret 2>&1 | head         # no mp-certs, es-certs, cluster-service-account, elastic-credentials
curl -sk -u admin:<password> https://<envoy>:8443/v2/organizations/tetrate/clusters       # no cluster of this name
```

Then do section 2 again.
