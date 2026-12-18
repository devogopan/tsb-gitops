# MP fresh install with Argo CD (TSB 1.14.3005)

Cluster: `in-cluster` (this is the MP cluster).

Preflight (`preflight/check/`): one Job that checks the rules (versions, settings) and tests every item live:
images in the local registry, Vault (logins, signing), cert-manager, the PKI issuers, External Secrets Operator, Postgres, Elasticsearch.

## Files
- `SETUP.md`: manual setup (kind, Postgres, ES, Argo CD, registry, Vault).
- `PREFLIGHT.md`: cert-manager, ESO, PKI issuers, image-sync, the check, installed by Argo CD in waves from one root Application (`preflight/prereqs/`).
- `install/`: everything for the MP install: `INSTALL-MP.md` (the steps), render scripts, values, rendered manifests (with the CRD), the ExternalSecrets and the `mp` Application.
- `root-application.yaml`: the one Application to apply. It installs the prerequisites, the check and the MP in sync waves.
- `ROTATION.md`: how to rotate everything in Vault (passwords, certificates, X, Y, R, the reviewer token).
- `PLAN.md`: the plan.

The preflight Job fails (and the Argo CD sync with it) on any FAIL. A WARN does not fail it. Only `install/render.sh` and `install/test.sh` are run by hand.
