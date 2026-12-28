#!/usr/bin/env bash
# Offline render check for the llmsafespaces app Kustomization: the same
# two steps Flux runs (kustomize build, then postBuild envsubst), with no
# cluster access.
#
#   scripts/render-check.sh <cluster-config.yaml> [<chart-dir>]
#
# <cluster-config.yaml> is a ConfigMap like the CDK-created
# flux-system/cluster-config (`kubectl -n flux-system get cm cluster-config
# -o yaml`, or the fixture in scripts/testdata/). Its data is layered over
# kubernetes/flux/vars/cluster-settings.yaml, the same order as the
# Kustomization's substituteFrom.
#
# Fails when:
#   - any ${VAR} in the rendered output has no value (flux envsubst --strict);
#   - any IMAGE_FACTORY_* key the HelmRelease references is missing or empty
#     in the ConfigMap (Flux would substitute "" and the API would refuse to
#     boot with an explicit, invalid provider).
#
# With <chart-dir> (an LLMSafeSpaces helm/ checkout at the pinned tag), the
# substituted HelmRelease values are also rendered through `helm template`
# and the API ConfigMap / ServiceAccount are printed for inspection.
#
# Needs kustomize, flux, yq-free (python3 only), and helm for the chart step.
set -euo pipefail

cm=${1:?usage: render-check.sh <cluster-config.yaml> [<chart-dir>]}
chart=${2:-}
root=$(cd "$(dirname "$0")/.." && pwd)
app="$root/kubernetes/apps/llmsafespaces/llmsafespaces/app"
settings="$root/kubernetes/flux/vars/cluster-settings.yaml"

# ConfigMap data -> NAME=value lines (settings first, cluster-config wins).
cm_env() {
  python3 - "$@" <<'PY'
import sys, yaml
env = {}
for path in sys.argv[1:]:
    for doc in yaml.safe_load_all(open(path)):
        if doc and doc.get("kind") == "ConfigMap":
            for k, v in (doc.get("data") or {}).items():
                if not isinstance(v, str):
                    sys.exit(f"{path}: {k} is not a string scalar")
                env[k] = v
for k, v in env.items():
    print(f"{k}={v}")
PY
}

mapfile -t vars < <(cm_env "$settings" "$cm")

# Every IMAGE_FACTORY_* the HelmRelease references must be present and
# non-empty in the ConfigMap.
missing=0
for key in $(grep -o '\${IMAGE_FACTORY_[A-Z_]*' "$app/helm-release.yaml" | tr -d '${' | sort -u); do
  val=$(printf '%s\n' "${vars[@]}" | sed -n "s/^$key=//p")
  if [[ -z "$val" ]]; then
    echo "FAIL: $key missing or empty in $cm" >&2
    missing=1
  else
    echo "ok: $key=$val"
  fi
done
[[ $missing -eq 0 ]] || exit 1

out=$(mktemp)
trap 'rm -f "$out"' EXIT
kustomize build "$app" | env -i PATH="$PATH" "${vars[@]}" flux envsubst --strict >"$out"
echo "ok: kustomize build + flux envsubst --strict rendered $(grep -c '^kind:' "$out") objects"

if grep -n 'IMAGE_FACTORY_' "$out"; then
  echo "FAIL: unsubstituted IMAGE_FACTORY_ reference left in the output" >&2
  exit 1
fi

# The substituted image-factory values, as Helm will receive them.
python3 - "$out" <<'PY'
import sys, yaml
for doc in yaml.safe_load_all(open(sys.argv[1])):
    if doc and doc.get("kind") == "HelmRelease" and doc["metadata"]["name"] == "llmsafespaces":
        v = doc["spec"]["values"]
        f = v["imageFactory"]
        sa = v["serviceAccount"]["api"]["annotations"]
        cfg = f["providers"][f["provider"]]
        print(yaml.safe_dump({"imageFactory": f, "serviceAccount": {"api": {"annotations": sa}}}, sort_keys=False))
        empty = [k for k, x in cfg.items() if x in ("", None)]
        if not sa.get("eks.amazonaws.com/role-arn"):
            empty.append("serviceAccount.api role-arn")
        regs = v["webhooks"]["allowedImageRegistries"]
        print("webhooks.allowedImageRegistries:", regs)
        repo = cfg["repository"]
        if not any(r.endswith("/") and r != "/" and (repo + ":t").startswith(r) for r in regs):
            empty.append(f"no allowedImageRegistries prefix admits {repo}:<tag>")
        if empty:
            sys.exit(f"FAIL: empty after substitution: {empty}")
        print("ok: every substituted imageFactory/serviceAccount value is non-empty")
        break
else:
    sys.exit("FAIL: HelmRelease llmsafespaces not found")
PY

if [[ -n "$chart" ]]; then
  values=$(mktemp)
  trap 'rm -f "$out" "$values"' EXIT
  python3 - "$out" >"$values" <<'PY'
import sys, yaml
for doc in yaml.safe_load_all(open(sys.argv[1])):
    if doc and doc.get("kind") == "HelmRelease" and doc["metadata"]["name"] == "llmsafespaces":
        print(yaml.safe_dump(doc["spec"]["values"]))
PY
  helm template llmsafespaces "$chart" -n llmsafespaces -f "$values" \
    --show-only templates/configmap-api.yaml --show-only templates/serviceaccount.yaml \
    | python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if not d: continue
    if d["kind"] == "ServiceAccount" and d["metadata"]["name"].endswith("-api"):
        print("ServiceAccount", d["metadata"]["name"], d["metadata"].get("annotations"))
    if d["kind"] == "ConfigMap":
        for k, body in d["data"].items():
            c = yaml.safe_load(body)
            if isinstance(c, dict) and "imageFactory" in c:
                print("ConfigMap", d["metadata"]["name"], k, "imageFactory:")
                print(yaml.safe_dump(c["imageFactory"], sort_keys=False))
'
fi
