# TSB install and upgrade with Argo CD: setup

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

Plan: install TSB 1.14.3005, upgrade to 1.14.3020 at the end.

## 1. Kind cluster with MetalLB

Created by hand. No steps here.

## 2. Postgres and Elasticsearch

Installed by hand. Preflight checks the connection later.

```bash
cd /Users/gopakumar/codebase/tetrate-codebase/gitops-upgrade/fresh-install-mp/manual

kubectl apply -f pg-install.yaml
kubectl apply -f es-install.yaml

kubectl -n datastores rollout status statefulset/postgres
kubectl -n datastores rollout status statefulset/elasticsearch --timeout=300s
```

Check:

```bash
kubectl -n datastores exec postgres-0 -- psql -U tsb -d tsb -c 'select 1'
kubectl -n datastores exec elasticsearch-0 -- curl -s -u elastic:es-password localhost:9200/_cluster/health
```

Postgres should return 1. Elasticsearch should be green or yellow.

## 3. Argo CD

```bash
kubectl create namespace argocd
kubectl apply -n argocd --server-side \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/v2.14.0/manifests/install.yaml

kubectl -n argocd rollout status deploy/argocd-server
kubectl -n argocd rollout status deploy/argocd-repo-server
kubectl -n argocd rollout status statefulset/argocd-application-controller
```

Login:

```bash
argocd admin initial-password -n argocd
kubectl -n argocd port-forward svc/argocd-server 8080:443 &
argocd login localhost:8080 --username admin --insecure
```

Add the repo:

```bash
argocd repo add git@github.com:devogopan/tsb-gitops.git --ssh-private-key-path ~/.ssh/id_ed25519
```

Health check for child Applications. Without it, the sync waves in the preflight do not wait for each other:

```bash
kubectl -n argocd patch configmap argocd-cm --type merge -p '{"data":{"resource.customizations.health.argoproj.io_Application":"hs = {}\nhs.status = \"Progressing\"\nhs.message = \"\"\nif obj.status ~= nil then\n  if obj.status.health ~= nil then\n    hs.status = obj.status.health.status\n    if obj.status.health.message ~= nil then\n      hs.message = obj.status.health.message\n    end\n  end\nend\nreturn hs\n"}}'
kubectl -n argocd rollout restart statefulset/argocd-application-controller
```

Create the AppProject (run from `tsb-gitops/`):

```bash
kubectl -n argocd apply -f argocd-config/appproject-tsb.yaml
```

Check:

```bash
argocd repo list          # Successful
argocd cluster list       # in-cluster
kubectl -n argocd get appproject tsb
```

## 4. Local registry

Container `local-docker-registry`. The cluster pulls from it as `localhost:5000`.
Pods reach it on the `kind` network address:

```bash
docker inspect -f '{{ .NetworkSettings.Networks.kind.IPAddress }}' local-docker-registry
```

This address can change when docker restarts.

## 5. Vault (docker) and the PKI

Vault runs in docker on the `kind` network, dev mode. If the container restarts, everything in it is lost and this section is done again.

```bash
docker run -d --name vault-lab --network kind -p 8200:8200 \
  -e VAULT_DEV_ROOT_TOKEN_ID=root hashicorp/vault:1.17

VAULT_IP=$(docker inspect -f '{{ .NetworkSettings.Networks.kind.IPAddress }}' vault-lab)
echo $VAULT_IP
v() { docker exec -i -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN=root vault-lab vault "$@"; }
```

### 5.1 Root R (on the laptop, not in Vault. R.key never goes to a cluster)

```bash
mkdir -p ~/pki-R && cd ~/pki-R && chmod 700 .
openssl genrsa -out R.key 4096
cat > R.cnf <<'EOT'
[req]
distinguished_name = dn
x509_extensions = v3_root
prompt = no
[dn]
O = Lab
CN = Lab-Root-R
[v3_root]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
EOT
openssl req -x509 -new -key R.key -sha256 -days 7300 -config R.cnf -out R.crt
```

### 5.2 Intermediate X (Istio CA), mount `pki_tsb`

```bash
v secrets enable -path=pki_tsb pki
v secrets tune -max-lease-ttl=17520h pki_tsb
v write -field=csr pki_tsb/intermediate/generate/internal \
  common_name="TSB Intermediate X" organization="Lab" \
  key_type=rsa key_bits=4096 > ~/pki-R/X.csr

cd ~/pki-R
cat > X.ext <<'EOT'
basicConstraints = critical, CA:TRUE, pathlen:1
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
EOT
openssl x509 -req -in X.csr -CA R.crt -CAkey R.key -CAcreateserial \
  -sha256 -days 1825 -extfile X.ext -out X.crt
cat X.crt R.crt | v write pki_tsb/intermediate/set-signed certificate=-
openssl verify -CAfile R.crt X.crt
```

`pathlen:1` is needed. With `pathlen:0` the workload certs fail.

### 5.3 Intermediate Y (tsb-certs, front envoy), mount `pki_tsb_certs`

```bash
v secrets enable -path=pki_tsb_certs pki
v secrets tune -max-lease-ttl=17520h pki_tsb_certs
v write -field=csr pki_tsb_certs/intermediate/generate/internal \
  common_name="TSB Server Intermediate Y" organization="Lab" \
  key_type=rsa key_bits=4096 > ~/pki-R/Y.csr

cd ~/pki-R
cat > Y.ext <<'EOT'
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
EOT
openssl x509 -req -in Y.csr -CA R.crt -CAkey R.key -CAcreateserial \
  -sha256 -days 1825 -extfile Y.ext -out Y.crt
cat Y.crt R.crt | v write pki_tsb_certs/intermediate/set-signed certificate=-
openssl verify -CAfile R.crt Y.crt

v write pki_tsb_certs/roles/tsb-server \
  allowed_domains="tetrate.io" allow_subdomains=true allow_bare_domains=true \
  allow_ip_sans=true require_cn=false server_flag=true client_flag=false \
  key_type=rsa key_bits=2048 max_ttl=8760h
```

Change `allowed_domains` if the TSB host name is not under `tetrate.io`.

### 5.4 Policies

```bash
v policy write tsb-cert-manager - <<'EOT'
path "pki_tsb/root/sign-intermediate" { capabilities = ["create", "update"] }
path "pki_tsb_certs/sign/tsb-server"  { capabilities = ["create", "update"] }
EOT

v policy write tsb-kv-read - <<'EOT'
path "secret/data/tsb/*" { capabilities = ["read"] }
EOT
```

### 5.5 Kubernetes auth (no tokens in the cluster)

```bash
kubectl -n kube-system create serviceaccount vault-auth
kubectl create clusterrolebinding vault-auth --clusterrole=system:auth-delegator --serviceaccount=kube-system:vault-auth
JWT=$(kubectl -n kube-system create token vault-auth --duration=8760h)
NODE_IP=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > /tmp/kube-ca.crt

v auth enable kubernetes
v write auth/kubernetes/config kubernetes_host=https://$NODE_IP:6443 \
  kubernetes_ca_cert=@/dev/stdin token_reviewer_jwt="$JWT" disable_iss_validation=true < /tmp/kube-ca.crt

v write auth/kubernetes/role/cert-manager \
  bound_service_account_names=cert-manager bound_service_account_namespaces=cert-manager \
  audience=vault policies=tsb-cert-manager ttl=1h

v write auth/kubernetes/role/eso \
  bound_service_account_names=external-secrets bound_service_account_namespaces=external-secrets \
  audience=vault policies=tsb-kv-read ttl=1h
```

The ClusterIssuers and the ClusterSecretStore must ask for the audience `vault`.

### 5.6 Passwords in Vault KV

Same values as in `pg-install.yaml` and `es-install.yaml`. Put your own Tetrate username and API key.

```bash
v kv put secret/tsb/postgres username=tsb password=tsb-postgres-password
v kv put secret/tsb/elastic username=elastic password=es-password
v kv put secret/tsb/admin password=<tsb-admin-password>
v kv put secret/tsb/tetrate username=<tetrate-username> apikey=<tetrate-apikey>
```

Check from the laptop (the preflight checks it from the cluster later):

```bash
curl -s http://localhost:8200/v1/sys/health | jq '.initialized, .sealed'
```

Next: `PREFLIGHT.md` (cert-manager, ESO, PKI issuers, images and the checks are installed by Argo CD).
