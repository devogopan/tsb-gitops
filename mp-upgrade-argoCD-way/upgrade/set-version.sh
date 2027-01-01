#!/usr/bin/env bash
# Sets the version of the MP upgrade in every place that names it, then renders and tests. You type the version once.
#
#   ./set-version.sh 1.14.3025              edit the five places, delete the old render, render.sh --all, every test.sh
#   ./set-version.sh 1.14.3025 --no-render  only edit the five places (no network; the tests will fail until you render)
#
# The five places (the tests check that they agree):
#   upgrade/versions.yaml                                        the one version
#   upgrade/argocd/mp-upgrade-application.yaml                   the path of the Application
#   image-sync/clusters/in-cluster/config.yaml                   VERSION
#   preflight/clusters/in-cluster/config.yaml                    TSB_VERSION (version-skew-config). MP_VERSION and CP_VERSIONS are what runs now: NOT touched
#   postflight/clusters/in-cluster/config.yaml                   TARGET_VERSION
# Another cluster: the same edit in its clusters/<name>/ folders (the script does in-cluster only, and says so if there are others).
# It changes files only. Review "git diff", then commit and push.
set -euo pipefail
cd "$(dirname "$0")"
NEW="${1:-}"; MODE="${2:-}"
[ -n "$NEW" ] || { sed -n '2,13p' "$0" >&2; exit 2; }
case "$MODE" in ""|--no-render) ;; *) echo "unknown option $MODE" >&2; exit 2 ;; esac
printf '%s' "$NEW" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || { echo "'$NEW' is not a version x.y.z" >&2; exit 2; }
command -v yq >/dev/null || { echo "missing tool: yq" >&2; exit 1; }

OLD="$(yq -r '.versions[0]' versions.yaml)"
echo "version: $OLD -> $NEW"

# Each file is edited with one anchored replacement, which must match exactly once. ALL five are checked before ANY is changed.
O=${OLD//./\\.}
FILES=(versions.yaml argocd/mp-upgrade-application.yaml ../image-sync/clusters/in-cluster/config.yaml ../preflight/clusters/in-cluster/config.yaml ../postflight/clusters/in-cluster/config.yaml)
PATS=("^(versions:\\n  - )$O\$" "^(    path: mp-upgrade-argoCD-way/upgrade/manifests/in-cluster/)$O\$" "^(  VERSION: \")$O(\")\$" "^(  TSB_VERSION: )$O\$" "^(  TARGET_VERSION: \")$O(\")\$")
REPS=("\${1}$NEW" "\${1}$NEW" "\${1}$NEW\${2}" "\${1}$NEW" "\${1}$NEW\${2}")
bad=0
for k in 0 1 2 3 4; do
  n=$(perl -0ne 'my $c = 0; $c++ while m{'"${PATS[$k]}"'}mg; print $c' "${FILES[$k]}")
  [ "$n" = 1 ] || { echo "${FILES[$k]}: expected 1 place to change, found $n (it should name $OLD)" >&2; bad=1; }
done
[ "$bad" = 0 ] || { echo "nothing was changed" >&2; exit 1; }
for k in 0 1 2 3 4; do
  perl -0pi -e 's{'"${PATS[$k]}"'}{'"${REPS[$k]}"'}m' "${FILES[$k]}"
  echo "  edited ${FILES[$k]}"
done

others=$(ls -d ../preflight/clusters/*/ ../postflight/clusters/*/ ../image-sync/clusters/*/ 2>/dev/null | grep -v '/in-cluster/' || true)
[ -z "$others" ] || { echo "NOTE: other clusters are not edited by this script, do the same edit there:"; echo "$others" | sed 's/^/  /'; }

if [ "$MODE" = "--no-render" ]; then echo "edited only (--no-render). Next: ./render.sh --all, then every test.sh"; exit 0; fi

if [ "$OLD" != "$NEW" ]; then
  /bin/rm -rf "manifests/in-cluster/$OLD" "values/in-cluster/$OLD.yaml"
fi
./render.sh --all
echo "== tests"
fail=0
for t in ./test.sh ../image-sync/test.sh ../preflight/test.sh ../postflight/test.sh; do
  printf '%-28s' "$t"; if out=$($t 2>&1); then echo "$(echo "$out" | tail -1)"; else echo "FAILED"; echo "$out" | grep -A2 '  FAIL' | sed 's/^/    /'; fail=1; fi
done
[ "$fail" = 0 ] && echo "done. Review 'git diff', commit, push." || { echo "a test failed: fix it before you commit" >&2; exit 1; }
