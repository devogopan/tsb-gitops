# CP install with Argo CD (TSB 1.14.3005)

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

The Control Plane of a cluster. The MP is in `../mp-install-argoCD-way/`.

## Files
- `PREFLIGHT-CP.md`: what runs before the CP (the CP preflight), how to run it and how to start again from a clean state.
- `preflight/`: the Application `cp-preflight` (applied by hand, manual sync) with the Job that registers the cluster in TSB and makes the Secrets `mp-certs`, `es-certs` and `cluster-service-account` in `istio-system`, plus the ExternalSecret of the CP Elasticsearch login.
- `postflight/`: the check of the running CP. A CronJob runs it every hour, and a sync runs it at once (`install/INSTALL-CP.md`, section 5).
- `postflight/traffic-test/`: a test backend and route from Git and a request through the gateway. Part of the `cp-postflight` sync, after the check (`install/INSTALL-CP.md`, section 5).
- `install/`: everything for the CP install, like `../mp-install-argoCD-way/install/`: `INSTALL-CP.md` (the steps), the CP values (`environments/<cluster>/values.yaml`, kept by hand: telemetry store, Istio CNI, isolation boundaries and revisions, overlays),
  `render.sh` and `test.sh`, the rendered manifests (the CRD, the operator, the ControlPlane CR), and `argocd/` (the AppProject `cp-install` and the Application `cp`, manual sync).
- Certificates: none in Git. The Job takes the root R from Vault and the Elasticsearch CA from its TLS handshake at run time, and checks their SHA-256 fingerprints against the pins in `preflight/config.yaml`.

Rendering: `manifests/` and `values/` are generated and committed. After any change to a `values.yaml`, `versions.yaml`, a customization or a chart version, run `install/render.sh --all`, then `install/test.sh`, read `git diff`, commit and push. Argo CD applies only what is in Git. Do not edit the generated files by hand.

## Needs
- `../mp-install-argoCD-way/PREFLIGHT.md` done (cert-manager, ESO, the `vault-backend` store, issuers, images).
- The MP INSTALLED and its postflight passing (`../mp-install-argoCD-way/install/INSTALL-MP.md`).

No secret is in Git. The admin password and the Elasticsearch login come from Vault KV through ESO. The cluster key is made by TSB and goes straight into a Secret.
