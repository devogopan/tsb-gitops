#!/usr/bin/env bash
# Applies the tasks of mp-customization.yaml to a values file.
#
#   ./apply-customization.sh <mp-customization.yaml> <values-file>
#
# The customization file is Visa's Ansible task list. Each task is a `yq eval ... -i {{ mp_cr_file }}` command that edits
# the ManagementPlane CR. In this repo the CR is the top-level `spec:` of the Helm values file, so the same yq paths
# work on the values file and `mp_cr_file` is simply that file.
#
# Variables used by the tasks come from the environment (leave unset to skip the tasks that need them):
#   OPENSEARCH_INSTANCE         host:port of OpenSearch, e.g. opensearch.example.com:9200
#   OPENSEARCH_MTLS_CLIENT_CN   client certificate CN when OpenSearch uses mTLS
#
# Only the Ansible/Jinja constructs that appear in the file are understood. Anything else stops the script, so a
# change in the customization file can never be silently ignored.
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: $0 <mp-customization.yaml> <values-file>" >&2; exit 2; }
CUSTOM=$1
VALUES=$2
for t in yq python3; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done
[ -f "$CUSTOM" ] || { echo "no such file: $CUSTOM" >&2; exit 1; }
[ -f "$VALUES" ] || { echo "no such file: $VALUES" >&2; exit 1; }
[ "$(yq 'documentIndex' "$VALUES" | sort -u | wc -l | tr -d ' ')" = "1" ] || {
  echo "$VALUES has more than one YAML document; yq would edit each of them" >&2; exit 1; }

TASKS_JSON=$(yq -o=json '.' "$CUSTOM")
export TASKS_JSON VALUES
python3 -I - <<'PY'
import json, os, re, subprocess, sys

tasks = json.loads(os.environ["TASKS_JSON"])
values = os.environ["VALUES"]
variables = {
    "opensearch_instance": os.environ.get("OPENSEARCH_INSTANCE", "").strip(),
    "opensearch_mtls_client_cn": os.environ.get("OPENSEARCH_MTLS_CLIENT_CN", "").strip(),
}
SAFE = re.compile(r"^[A-Za-z0-9._:-]+$")
for k, v in variables.items():
    if v and not SAFE.match(v):
        sys.exit("value of %s has characters that are not allowed: %r" % (k, v))

def when_ok(expr):
    if expr is None:
        return True
    m = re.fullmatch(r"(\w+) is defined and \1 \| trim != ''", expr.strip())
    if not m or m.group(1) not in variables:
        sys.exit("unsupported 'when' expression: %r" % expr)
    return variables[m.group(1)] != ""

def render(text):
    def sub(m):
        e = m.group(1).strip()
        if e == "mp_cr_file":
            return "'" + values + "'"
        if e in variables:
            return variables[e]
        s = re.fullmatch(r'(\w+)\.split\(":"\)\[(\d)\]', e)
        if s and s.group(1) in variables:
            parts = variables[s.group(1)].split(":")
            i = int(s.group(2))
            if i >= len(parts):
                sys.exit("%s needs host:port, got %r" % (s.group(1), variables[s.group(1)]))
            return parts[i]
        sys.exit("unsupported expression {{ %s }}" % e)
    return re.sub(r"\{\{(.*?)\}\}", sub, text)

applied = skipped = 0
for t in tasks:
    if not isinstance(t, dict) or "shell" not in t or "name" not in t:
        sys.exit("unsupported task (needs name and shell): %r" % (t,))
    unknown = set(t) - {"name", "shell", "when"}
    if unknown:
        sys.exit("unsupported task keys %s in %r" % (sorted(unknown), t["name"]))
    if not when_ok(t.get("when")):
        print("skip   %s" % t["name"].split("{{")[0].strip())
        skipped += 1
        continue
    print("apply  %s" % render(t["name"]))
    r = subprocess.run(["bash", "-euo", "pipefail", "-c", render(t["shell"])])
    if r.returncode != 0:
        sys.exit("task failed: %s" % t["name"])
    applied += 1
print("customization: %d applied, %d skipped" % (applied, skipped))
PY
