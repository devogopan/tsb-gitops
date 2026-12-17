# MP fresh install with Argo CD (TSB 1.14.3005)

Cluster: `in-cluster` (this is the MP cluster).

Preflight (`preflight/`): one Job, six checks, read-only:
images in the local registry, Vault reachable, external cert-manager, External Secrets Operator, Postgres, Elasticsearch.

## Files
- `SETUP.md`: manual setup (kind, Postgres, ES, Argo CD, registry, Vault).
- `PREFLIGHT.md`: cert-manager, ESO, image-sync and the checks, all installed by Argo CD.
- `preflight/verify/`: independent Job that tests every preflight item live (see PREFLIGHT.md, section 5).
- `PLAN.md`: the plan.

The preflight Job fails (and the Argo CD sync with it) on any FAIL. A WARN does not fail it.
