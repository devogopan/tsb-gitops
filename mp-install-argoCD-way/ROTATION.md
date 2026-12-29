# Rotation

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

Everything that lives in Vault, and how to replace it. `v` is the helper from `SETUP.md` section 5 (`vault` inside the `vault-lab` container).

## What, how often, who

| Item | Where | Lifetime | Rotation |
|---|---|---|---|
| admin, Postgres, ES passwords | Vault KV `secret/tsb/*` | no expiry | manual, on schedule or leak (sections 1 to 3) |
| Tetrate API key | Vault KV `secret/tsb/tetrate` | set by Tetrate | manual (section 4) |
| `tsb-certs` (front envoy) | cert-manager, signed by Y | 90 days (cert-manager default), renewed after 60 | automatic. Force: section 5 |
| `istio-intermediate-ca-<cluster>` | cert-manager, signed by X | cert-manager default (90 days), renewed after 60 | automatic. Force: section 5 |
| Y (`pki_tsb_certs`) and X (`pki_tsb`) | Vault, signed by R | 1825 days in the lab | manual, before expiry (section 6) |
| Root R | laptop only, `~/pki-R` | 7300 days in the lab | emergency only (section 7) |
| Vault reviewer token | Vault `auth/kubernetes/config` | 1 year (`--duration=8760h`) | manual, yearly (section 8) |

## Check what expires

```bash
openssl x509 -in ~/pki-R/R.crt -noout -enddate
v read -field=certificate pki_tsb/cert/ca        | openssl x509 -noout -enddate      # X
v read -field=certificate pki_tsb_certs/cert/ca  | openssl x509 -noout -enddate      # Y
kubectl -n tsb get certificate                   # READY, and the expiry with: kubectl -n tsb get certificate -o wide
```

## 1. admin password

```bash
v kv patch secret/tsb/admin password='<new>'
kubectl -n tsb annotate externalsecret admin-credentials force-sync=$(date +%s) --overwrite
kubectl -n tsb rollout restart deploy
```

Without the annotation ESO copies it within the hour (`refreshInterval`).
Check: log in to the UI with the new password.

## 2. Postgres password

Order matters. Running pods keep their connections, so a new Secret does no harm until they restart.

```bash
v kv patch secret/tsb/postgres password='<new>'
kubectl -n tsb annotate externalsecret postgres-credentials force-sync=$(date +%s) --overwrite
kubectl -n datastores exec postgres-0 -- psql -U tsb -d tsb -c "ALTER USER tsb PASSWORD '<new>'"
kubectl -n tsb rollout restart deploy
```

Check: pods Ready, no connection errors in the `tsb` pod log, and the preflight check (Postgres lines) is PASS.
Do the last two commands back to back. Only the restart reconnects with the new password.

## 3. Elasticsearch password

Same order as Postgres.

```bash
v kv patch secret/tsb/elastic password='<new>'
kubectl -n tsb annotate externalsecret elastic-credentials force-sync=$(date +%s) --overwrite
kubectl -n datastores exec elasticsearch-0 -- curl -s -u elastic:<old> -X POST -H 'Content-Type: application/json' \
  localhost:9200/_security/user/elastic/_password -d '{"password":"<new>"}'
kubectl -n tsb rollout restart deploy
```

A CP in `istio-system` has its own copy (`elastic-credentials`): run the `annotate` with `-n istio-system` too, then restart the CP pods that log in to ES (`oap`).

Check: pods Ready, the `oap` pod shows no 401, preflight ES lines PASS.

## 4. Tetrate API key

```bash
v kv patch secret/tsb/tetrate apikey='<new>'
```

The next `image-sync` run uses it. It is only needed when images are copied.

## 5. Force a new `tsb-certs` or Istio CA certificate

cert-manager renews both before they expire. To force it now, delete the Secret. cert-manager issues it again:

```bash
kubectl -n tsb delete secret tsb-certs
kubectl -n tsb get certificate tsb-certs -w                    # READY True
kubectl -n tsb rollout restart deploy/envoy                    # the front envoy loads the new one

kubectl -n tsb delete secret istio-intermediate-ca-<cluster>   # same for the Istio CA of a cluster
```

Check: `kubectl -n tsb get secret tsb-certs -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -issuer -enddate`.
The issuer is Y, and the date is new.

## 6. Replace Y or X (before they expire)

R stays, so clusters and clients keep trusting the chain. Y is shown. For X use `pki_tsb` and a `pathlen:1` extension file (`SETUP.md` 5.2).

```bash
v write -field=csr pki_tsb_certs/intermediate/generate/internal \
  common_name="TSB Server Intermediate Y2" organization="Lab" key_type=rsa key_bits=4096 > ~/pki-R/Y2.csr
cd ~/pki-R
openssl x509 -req -in Y2.csr -CA R.crt -CAkey R.key -CAcreateserial -sha256 -days 1825 -extfile Y.ext -out Y2.crt
cat Y2.crt R.crt | v write pki_tsb_certs/intermediate/set-signed certificate=-
v list pki_tsb_certs/issuers                                    # the new issuer id
v write pki_tsb_certs/config/issuers default=<new-issuer-id>
```

Then force the new certificates (section 5). Check: the issuer of `tsb-certs` is `Y2`, and the preflight check passes (it signs a test certificate with the default issuer).
Keep the old issuer until every certificate it signed has expired, then delete it (`v delete pki_tsb_certs/issuer/<old-id>`).

## 7. Replace root R

Not routine. Replacing R means every cluster must trust the new root. Plan it as a project:

1. Create R2, sign new X and Y with R2.
2. Add R2 next to R in the trust of every cluster (trust bundle). For a CP, `mp-certs` must hold both certificates during the overlap. The Job writes only the one root
   Vault serves, so make the bundle by hand (public certificates): `kubectl -n istio-system create secret generic mp-certs --from-file=ca.crt=bundle.pem` (after deleting the old one),
   restart the CP pods, and later move to R2 alone: put its fingerprint in `MP_CA_SHA256` in `cp-install-argoCD-way/preflight/config.yaml`, delete `mp-certs`, sync `cp-preflight`.
3. Move to the new X and Y (section 6), then remove R.

Keep `~/pki-R` off any cluster and off Vault. If `R.key` leaks, this is the emergency path.

## 8. Vault reviewer token (yearly)

Vault uses it to ask the Kubernetes API who a service account is. When it expires, cert-manager and ESO cannot log in.

```bash
JWT=$(kubectl -n kube-system create token vault-auth --duration=8760h)
NODE_IP=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > /tmp/kube-ca.crt
v write auth/kubernetes/config kubernetes_host=https://$NODE_IP:6443 \
  kubernetes_ca_cert=@/dev/stdin token_reviewer_jwt="$JWT" disable_iss_validation=true < /tmp/kube-ca.crt
```

Roles and policies stay as they are. Check: the preflight check (Vault logins, ESO store Ready).
If the cluster is recreated, this changes anyway: redo `SETUP.md` section 5.5.

## After any rotation

Run the preflight check again (change `RUN_ID` in `preflight/check/config.yaml`). It tests the logins, the signing, the issuers and the database connections.
