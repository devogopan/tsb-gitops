# CP install with Argo CD (TSB 1.14.3005)

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

The Control Plane of a cluster. The MP is in `../mp-install-argoCD-way/`.

## Files
- `PREFLIGHT-CP.md`: what runs before the CP (the CP preflight), how to run it and how to start again from a clean state.
- `preflight/`: the Application `cp-preflight` (applied by hand, manual sync) with the Job that registers the cluster in TSB and puts the cluster key in `istio-system`, and the ExternalSecret of the CP's Elasticsearch login.
- `install/environments/in-cluster/values.yaml`: the CP values (the telemetry store is the Elasticsearch service). Not rendered yet.

## Needs
- `../mp-install-argoCD-way/PREFLIGHT.md` done (cert-manager, ESO, the `vault-backend` store, issuers, images).
- The MP INSTALLED and its postflight passing (`../mp-install-argoCD-way/install/INSTALL-MP.md`).

No secret is in Git. The admin password and the Elasticsearch login come from Vault KV through ESO. The cluster key is made by TSB and goes straight into a Secret.
