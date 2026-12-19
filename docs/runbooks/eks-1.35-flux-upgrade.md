# Migration: EKS 1.32 → 1.35 + Flux 2.7 → 2.8+ + nodegroup restoration

**Type**: One-time cluster migration + compute-loss recovery (combined because the cluster has been at
zero worker nodes since ~Aug 2026 and the chart now hard-requires K8s ≥1.35).
**Estimated duration**: 3-5 hours wall-clock across 3 EKS minor-version hops + nodegroup restore + Flux
bump + GitOps resync. Each `cdk deploy ClusterStack` hop for a version bump is typically 20-35 min
(control plane upgrade ~10-15 min + nodegroup AMI replacement ~10-20 min when nodes exist; faster here
since there are currently no nodes to replace per hop).
**Blast radius**: The app has been fully down (zero compute) since ~Aug 2026, so there is no live
workload to protect for most of this runbook. The only things currently "live and must not break" are:
EKS control plane (API availability for `kubectl`/Flux), RDS Postgres, ElastiCache Valkey, and the ACM
cert / DNS (Cloudflare) pointing at an ALB that currently has no healthy targets. Once the nodegroup is
restored and Flux reconciles, normal app-downtime blast radius applies for subsequent changes.
**Rollback**: see the Rollback section per phase below. The control-plane version hops are the
highest-risk, hardest-to-reverse step (EKS does not support downgrading a control plane).
**Prerequisites**: `kubectl`, `aws` CLI, `cdk` CLI (`npx cdk` via the `llmsafespaces-aws-cdk` package is
fine — no need for a global install), `helm` v3, `AWS_PROFILE` or equivalent credentials for account
`572169125554` with Admin in `us-west-2`. `flux` CLI optional (install via
`curl -s https://fluxcd.io/install.sh | sudo bash` if available; otherwise all steps below have a
`kubectl`-only fallback).

## Why we're doing this

1. The app repo's Helm chart (`helm/Chart.yaml`) now declares `kubeVersion: ">=1.35.0-0"`. The live
   cluster is at 1.32. Flux's HelmRelease for `llmsafespaces` will refuse to install/upgrade against an
   incompatible `kubeVersion` once it tries to reconcile a chart version carrying that constraint.
2. The cluster has **zero worker nodes** (confirmed via `aws eks list-nodegroups` — empty list — and
   zero EC2 instances / ASGs in the account). The app has been fully down since ~Aug 2026 even though
   the EKS control plane, RDS, Valkey, and ALB have kept billing (~$40/mo control plane + RDS + Valkey +
   ALB — confirm the delta via Cost Explorer before/after).
3. `kubernetes/flux/repositories/git/llmsafespaces.yaml`'s `GitRepository` tracks `LLMSafeSpaces` branch
   `main` with no ref pin. Once Flux reconciles against a restored, healthy cluster, it will pull
   whatever is on `main` at that moment — for an actively-committed app repo, that's whatever the
   upstream maintainer has shipped since this infra was last validated, not necessarily the chart/app
   version this ops-prod repo's values were tuned against. Pin first, verify, then decide whether to
   move to tracking `main` again.

## Pre-flight findings (verified against live AWS API — read before running anything)

These were checked against the actual `572169125554` account in `us-west-2`, not assumed from the chart
or worklog text:

| Claim | Verified state |
|---|---|
| EKS 1.35 availability | **Confirmed GA.** `aws eks describe-cluster-versions` shows 1.35 (`STANDARD_SUPPORT`, released 2026-01-27, patch 1.35.9), 1.36 (released 2026-06-02), and 1.37 (released 2026-10-01, now the API's `defaultVersion`). 1.35 is not the latest available, but it is the version the chart requires and is fully supported — no fallback-version decision is needed. |
| `aws-cdk-lib` support for `KubernetesVersion.V1_35` | **Exists in current aws-cdk-lib**, but this repo's `package.json` pins `"aws-cdk-lib": "^2.170.0"` — a version that predates CDK's 1.34/1.35 enum support (1.34 support landed via aws/aws-cdk#36016, well after 2.170). **`aws-cdk-lib` must be bumped** before `eks.KubernetesVersion.V1_33/V1_34/V1_35` will resolve. Pin to a recent 2.2xx+ line and re-run `npm test` + `cdk synth` to confirm nothing else breaks on the bump (CDK minor bumps occasionally change default behaviors gated by `cdk.json` context flags — diff `cdk synth` output before/after). |
| kubectl Lambda layer packages for each hop | **Confirmed to exist on npm / Construct Hub**: `@aws-cdk/lambda-layer-kubectl-v33` (class `KubectlV33Layer`), `-v34` (`KubectlV34Layer`), `-v35` (`KubectlV35Layer`). All real, installable packages — not hypothetical. One caveat found during verification: `aws/aws-cdk#38227` reports the v35 kubectl layer ships a kubectl binary built with Go 1.25.7 with ~96 Inspector-flagged CVEs with no patch path on v35 itself (fix requires v36, Go 1.26+). Not a blocker for reaching 1.35 (v36 isn't needed until a future 1.36 hop), but note it in the worklog as a known, accepted finding rather than something to silently fix now. |
| Flux chart version for Flux 2.8+ | **Flux 2.8 is real and GA** (announced as "Flux v2.8 GA", ships Helm v4 support, compatible with K8s 1.33+ per the chart's own code comment). The `fluxcd-community/flux2` Helm chart is at `version: 2.20.0` / `appVersion: 2.10.0` on `main` as of this check — i.e. the chart has moved well past the 2.8 floor; any chart version ≥ the one that first shipped `appVersion: 2.8.x` satisfies "2.8+". Recommend pinning to the **latest released chart version at execution time** (re-check `https://github.com/fluxcd-community/helm-charts/releases` or Artifact Hub immediately before Phase 2, since this moves) rather than hard-coding a version number into this runbook that will be stale by execution time. |
| CloudFormation drift on `LlmSafeSpaces-Cluster` | `aws cloudformation detect-stack-drift` → **`IN_SYNC`, 0 drifted resources.** This does NOT mean everything is fine — CFN's resource-drift detection does not support deep-inspecting `AWS::EKS::Nodegroup` state (`list-stack-resources` shows `ClusterNodegroupNodes417D2EBB` / physical ID `llmsafespaces/ClusterNodegroupNodes417D2E-k56No6IdXWVJ` with drift status `NOT_CHECKED`). **The actual problem is sharper than "drift": `aws eks list-nodegroups --cluster-name llmsafespaces` returns an empty list — the nodegroup CloudFormation believes it created and owns no longer exists on the EKS side at all.** This is a split-brain state, not a property-level drift. A naive `cdk deploy` of `ClusterStack` with no other changes may either no-op (if CFN's change set sees no delta) or fail outright when CDK tries to reconcile a logical resource whose physical twin is gone. **Do not assume `cdk diff` will show this as a one-line change — treat the nodegroup resource as needing explicit attention in Phase order below, and if `cdk deploy` errors referencing `ClusterNodegroupNodes417D2EBB`, that's this split-brain, not a new bug.** |
| ACM cert | `arn:aws:acm:us-west-2:572169125554:certificate/8ab2fc48-ac5a-409a-91ee-e0b142fcc22d`, status `ISSUED`, SANs `safespaces.thekao.cloud` + `safespaces-grafana.thekao.cloud`, `InUse: true`. Matches the worklog. No action needed here beyond confirming CDK's `certificateArn` context value still points at this ARN before deploying PlatformStack. |
| `cluster-config` authoritative-source gap (DOMAIN, GRAFANA_HOST, TURNSTILE_SECRET_ARN, TURNSTILE_SITE_KEY) | Confirmed present in `lib/platform-stack.ts` / `lib/config.ts` as CDK-emitted context values per the session-6 worklog's own item #2 note. Re-verify these four values are still wired correctly in the CDK source (they should be, since `b74714a` — "emit DOMAIN + GRAFANA_HOST in cluster-config" — is the current HEAD of `llmsafespaces-aws-cdk`) before relying on a clean redeploy to make them authoritative; a live ConfigMap patch applied out-of-band in July will be silently overwritten by whatever CDK now emits, so confirm the CDK values **before** deploying, not after. |
| Nodegroup target sizing | `lib/config.ts` `haPostureFor('mvp')`: `nodeMinSize: 2, nodeMaxSize: 4, nodeDesiredSize: 2` (truncated grep — confirm desired=2 directly in the file before deploying). `nodeInstanceTypes` default: `['m6a.large', 'm5a.large', 't3a.large']`, `nodeSpot: true` for `mvp` tier. This matches the worklog's "2x t3a.large spot" as long as context doesn't override the instance type list — CDK will pick from all three types for Spot diversification, not force `t3a.large` exclusively, which is a reasonable and arguably better default (more Spot availability pools) than hard-pinning one type. |

## Phase 1 — Pre-flight / drift check (no changes, ~20 min)

```bash
cd ~/llmsafespaces-aws-cdk

# 1. Confirm current CDK context matches what you intend to deploy against.
cat cdk.context.json 2>/dev/null || echo "no cdk.context.json — using cdk.json defaults + -c flags"

# 2. Diff every stack against live state BEFORE any code change.
#    Run once per stack; do NOT use --all blindly since risk is asymmetric
#    (Cluster carries the version-bump risk, Data/Network should show ~zero diff).
npx cdk diff LlmSafeSpaces-Network   2>&1 | tee /tmp/diff-network.log
npx cdk diff LlmSafeSpaces-Cluster   2>&1 | tee /tmp/diff-cluster.log
npx cdk diff LlmSafeSpaces-Data      2>&1 | tee /tmp/diff-data.log
npx cdk diff LlmSafeSpaces-Platform  2>&1 | tee /tmp/diff-platform.log
npx cdk diff LlmSafeSpaces-Monitoring 2>&1 | tee /tmp/diff-monitoring.log

# 3. Specifically inspect the Cluster diff for the nodegroup resource. If
#    `cdk diff` shows NOTHING for ClusterNodegroupNodes417D2EBB despite the
#    live-side nodegroup being gone, that confirms the split-brain noted
#    above — CDK's diff is template-vs-template-plus-live-describe, and if
#    the EKS DescribeNodegroup call 404s, cdk diff behavior here is
#    unverified before you've actually run it. Capture the exact output in
#    the worklog either way.
grep -A5 -i "nodegroup" /tmp/diff-cluster.log || echo "no nodegroup line in diff — note this explicitly"
```

**Decision point**: if `cdk diff` on Cluster shows unexpected resource replacement beyond the version
bump (e.g. VPC/subnet changes bleeding in from Network), stop and reconcile Network/Cluster diffs first
in isolation before touching the EKS version.

## Phase 2 — Dependency version bumps (code changes, no live effect yet)

### 2a. `llmsafespaces-aws-cdk`

```bash
cd ~/llmsafespaces-aws-cdk

# Bump aws-cdk-lib to a version with V1_33/V1_34/V1_35 support. Check the
# actual current latest before running this — don't hardcode a stale
# version number here.
npm view aws-cdk-lib version   # record current npm latest
npm install aws-cdk-lib@latest constructs@latest

# Add the kubectl layer packages for each hop. All three installed up
# front is fine — cluster-stack.ts only imports the one matching the
# CURRENT target version at any given time; you'll swap the import as
# you move through hops in Phase 3.
npm install @aws-cdk/lambda-layer-kubectl-v33 @aws-cdk/lambda-layer-kubectl-v34 @aws-cdk/lambda-layer-kubectl-v35

npm test        # jest unit tests (test/*.test.ts per jest.config.json)
npx tsc --noEmit
npx cdk synth --quiet -c llmsafespaces:account=572169125554 -c llmsafespaces:hostname=safespaces.thekao.cloud -c llmsafespaces:adminRoleArn=<admin-role-arn> -c llmsafespaces:tier=mvp
```

Do NOT change `lib/cluster-stack.ts`'s `version: eks.KubernetesVersion.V1_32` yet — that happens
per-hop in Phase 3, one minor version at a time, each deployed and verified before moving to the next.
Making all three code edits now and deploying once would skip EKS's required sequential-upgrade
behavior and `cdk deploy` would simply fail (EKS API rejects a >1 minor-version jump).

Update the Flux chart comment + pin now, ahead of the actual version bump, since it's independent of
the EKS hops:

```ts
// lib/cluster-stack.ts — update the comment and chart version together.
// OLD:
//   // v2.17.2 ships Flux 2.7.5 which is compatible with K8s 1.32. Newer
//   // Flux versions (2.8+) require K8s 1.33+. Bump when we upgrade EKS.
//   const fluxChart = this.cluster.addHelmChart('Flux', {
//     chart: 'flux2',
//     release: 'flux2',
//     repository: 'https://fluxcd-community.github.io/helm-charts',
//     namespace: 'flux-system',
//     version: '2.17.2',
//     ...
// NEW: bump `version` to the chart release current at execution time
// (verified above to be well past the 2.8-floor; re-check immediately
// before merging since this repo moves independently of ours), and
// update the comment to reflect the new floor.
```

Do not apply this chart bump to the live cluster yet — it ships in the same `cdk deploy ClusterStack`
as the final EKS hop in Phase 3, since Flux 2.8+ needs K8s 1.33+ and we don't want Flux upgraded ahead
of the control plane that supports it.

### 2b. `llmsafespaces-ops-prod`

```bash
cd ~/llmsafespaces-ops-prod
```

Pin the GitRepository ref (do this now, as a committed change, even though it won't take effect live
until Flux is reconciling again post-nodegroup-restore):

```yaml
# kubernetes/flux/repositories/git/llmsafespaces.yaml
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata:
  name: llmsafespaces
  namespace: flux-system
spec:
  interval: 1h
  url: https://github.com/lenaxia/LLMSafeSpaces.git
  ref:
    # Pinned 2026-12-19 ahead of the EKS 1.35 + Flux 2.8 migration: the
    # cluster has had zero live workers since ~Aug 2026, so letting Flux
    # free-pull `main` on reconnect would apply ~5 months of unvalidated
    # upstream changes in one shot. Survey `git tag` on LLMSafeSpaces for
    # a deliberately-chosen recent stable point before picking the value
    # below (see Phase 5). Replace this placeholder before merging.
    tag: "<PICK-A-TAG>"   # was: branch: main
  ignore: |
    /*
    !/charts
```

Leave the actual tag value as a placeholder here and fill it in during Phase 5 (survey step), since
LLMSafeSpaces commits daily and the "right" pin should be chosen right before cutover, not days earlier
in the runbook-drafting pass.

## Phase 3 — EKS control-plane version hops (1.32 → 1.33 → 1.34 → 1.35)

EKS only allows one minor-version step per `UpdateClusterVersion` call; `cdk deploy` with a bumped
`eks.KubernetesVersion` performs exactly one such call per deploy. Repeat this block three times,
substituting `33`/`34`/`35` and the matching kubectl layer:

```bash
cd ~/llmsafespaces-aws-cdk
```

```ts
// lib/cluster-stack.ts — hop N
import { KubectlV33Layer } from '@aws-cdk/lambda-layer-kubectl-v33'; // swap per hop
// ...
    cluster = new eks.Cluster(this, 'Cluster', {
      version: eks.KubernetesVersion.V1_33, // swap per hop
      kubectlLayer: new KubectlV33Layer(this, 'KubectlLayer'), // swap per hop
```

```bash
npx cdk diff LlmSafeSpaces-Cluster 2>&1 | tee /tmp/diff-cluster-hop33.log
# Review the diff: expect exactly the cluster version + kubectl layer
# resource replacement, nothing else. If anything else shows up, stop.

npx cdk deploy LlmSafeSpaces-Cluster --require-approval never 2>&1 | tee /tmp/deploy-cluster-hop33.log

# Verify before proceeding to the next hop.
aws eks describe-cluster --name llmsafespaces --region us-west-2 \
  --query 'cluster.{version:version,status:status,platformVersion:platformVersion}'
aws eks describe-addon --cluster-name llmsafespaces --addon-name aws-ebs-csi-driver --region us-west-2 \
  --query 'addon.{status:addon.status,health:addon.health}' 2>&1
# status must be ACTIVE before the next hop. If DEGRADED persists after
# the version bump (it will, until the nodegroup is restored — see
# known state: zero nodes), that's expected and not a hop-specific
# regression; don't let it block proceeding through hops 33→34→35, but
# DO treat a NEW addon error message (vs. the existing "no nodes
# available to schedule pods") as a signal to stop.
```

**Duration per hop**: expect 10-20 min for the control-plane-only update (no nodegroup to replace yet,
since it's currently empty — this is actually faster than a normal hop with live nodes, where EKS also
walks the managed nodegroup's AMI/launch template in lockstep unless `updateConfig` says otherwise).

**Addon compatibility check at each hop**: `aws-ebs-csi-driver` is the only addon currently installed
(`aws eks list-addons` confirmed this — no `vpc-cni`/`kube-proxy` because Cilium replaced them per the
earlier cilium-migration runbook, and no `aws-load-balancer-controller` addon because it's installed via
Helm in `cluster-stack.ts`, not as an EKS-managed addon). Before each hop, check
`aws eks describe-addon-versions --addon-name aws-ebs-csi-driver --kubernetes-version <target>` to
confirm a compatible addon version exists for the target K8s version; if the currently-installed addon
version isn't listed as compatible, `aws eks update-addon` to a compatible version as part of that hop
(before or immediately after the cluster version bump — EKS generally requires the addon version to
support the new K8s version before/at the same time as the control plane moves).

## Phase 4 — Flux upgrade + final cluster-stack deploy

This rides along with the **last** EKS hop's `cdk deploy` (the 1.34→1.35 one), since Flux 2.8+ requires
K8s 1.33+ which will already be satisfied by that point — no need for a separate deploy just for Flux.
Confirm the `fluxChart` version in `lib/cluster-stack.ts` was bumped per Phase 2a before this deploy, and
re-verify the chart version is still current (re-check Artifact Hub/GitHub releases — time may have
passed since Phase 2).

```bash
# After the 1.35 cdk deploy completes:
kubectl -n flux-system get pods
flux check    # if flux CLI installed; else:
kubectl -n flux-system get deploy -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.template.spec.containers[0].image}{"\n"}{end}'
# Confirm image tags reflect the new chart's app version, not 2.7.5.
```

## Phase 5 — Nodegroup restoration

This can happen in the same `cdk deploy LlmSafeSpaces-Cluster` as the final (1.35) hop, or as a separate
deploy immediately after — separate is safer for isolating failure cause, given the split-brain nodegroup
state noted in Pre-flight. Recommend separate.

```bash
cd ~/llmsafespaces-aws-cdk

# Confirm current config.ts defaults are still what you want: mvp tier,
# 2x spot across [m6a.large, m5a.large, t3a.large], min 2 / max 4 / desired 2.
grep -A3 "nodeDesiredSize: 2" lib/config.ts

npx cdk diff LlmSafeSpaces-Cluster 2>&1 | tee /tmp/diff-cluster-nodegroup.log
# EXPECT a replacement or recreation of ClusterNodegroupNodes417D2EBB
# given the split-brain state. If cdk diff shows "no changes" for that
# resource despite list-nodegroups being empty, do NOT assume it's safe
# to skip — manually confirm post-deploy with list-nodegroups rather
# than trusting a clean diff here, since this is exactly the scenario
# where CDK's drift-blind diff can be wrong.

npx cdk deploy LlmSafeSpaces-Cluster --require-approval never 2>&1 | tee /tmp/deploy-cluster-nodegroup.log

# If the deploy fails referencing ClusterNodegroupNodes417D2EBB directly
# (e.g. "No node group found" or a ROLLBACK on that logical ID), the fix
# is almost certainly to remove and re-add the nodegroup construct so
# CDK generates a fresh logical ID rather than trying to update a
# physically-absent resource — treat this as expected troubleshooting,
# not a new unknown failure.

aws eks list-nodegroups --cluster-name llmsafespaces --region us-west-2
aws eks describe-nodegroup --cluster-name llmsafespaces --nodegroup-name <name-from-above> --region us-west-2 \
  --query 'nodegroup.{status:status,health:health,scalingConfig:scalingConfig}'
kubectl get nodes -w   # wait for 2 nodes Ready
```

### GitOps resync strategy for the pinned ref

Now that compute exists again, survey LLMSafeSpaces for a sensible pin point **before** letting Flux
reconcile anything app-side:

```bash
cd ~/LLMSafeSpaces
git fetch --tags
git tag --sort=-creatordate | head -20
# Pick a tag that: (a) is recent enough to be reasonably current, (b)
# predates any change you have reason to believe is risky/unreviewed,
# (c) ideally has a corresponding CHANGELOG.md entry you can read to
# sanity-check what's in it. Record the chosen tag and WHY in the
# worklog — this is a judgment call, not a mechanical lookup.
```

Fill in the `<PICK-A-TAG>` placeholder from Phase 2b with the chosen tag, commit, and push the
`llmsafespaces-ops-prod` branch (not yet merged to main — see Git steering note below).

## Phase 6 — CDK redeploy order for remaining stacks

Per `bin/app.ts`: `Network → Cluster → Data → Platform → Monitoring` (matches the stack instantiation /
dependency order in the file). Cluster is already handled above (Phases 3-5). Network should show no
diff (nothing in this runbook touches VPC/subnets). Deploy the rest in order:

```bash
cd ~/llmsafespaces-aws-cdk
npx cdk diff LlmSafeSpaces-Network && npx cdk deploy LlmSafeSpaces-Network --require-approval never
npx cdk diff LlmSafeSpaces-Data    && npx cdk deploy LlmSafeSpaces-Data --require-approval never
npx cdk diff LlmSafeSpaces-Platform && npx cdk deploy LlmSafeSpaces-Platform --require-approval never
npx cdk diff LlmSafeSpaces-Monitoring && npx cdk deploy LlmSafeSpaces-Monitoring --require-approval never
```

Platform's deploy is what makes `DOMAIN`, `GRAFANA_HOST`, `TURNSTILE_SECRET_ARN`, `TURNSTILE_SITE_KEY` in
`cluster-config` authoritative from CDK again (closing session-6's open item #2). Confirm post-deploy:

```bash
kubectl -n flux-system get cm cluster-config -o yaml | grep -E "DOMAIN|GRAFANA_HOST|TURNSTILE"
```

## Phase 7 — Flux reconciliation + GitOps cutover

```bash
cd ~/llmsafespaces-ops-prod
git push origin feature/eks-1.35-flux-upgrade-runbook   # or whatever branch holds the ref pin

# If the branch needs merging to main for Flux (tracking main) to see
# it — Flux's GitRepository tracks `main` per its own spec even after
# re-pointing `ref` to a tag, since the GitRepository resource itself
# still needs to be reconciled from the branch Flux's Kustomization
# sources from. Confirm which Kustomization/GitRepository combination
# actually applies kubernetes/flux/repositories/git/llmsafespaces.yaml
# — if THAT file is only ever read from main, the tag-pin change must
# land on main (via reviewed PR, not direct push) before it takes
# effect, even though downstream app reconciliation then pins to the
# chosen LLMSafeSpaces tag.

flux reconcile source git llmsafespaces-ops   # or kubectl equivalent:
kubectl -n flux-system annotate gitrepository flux-system reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite

flux get all -A
# or:
kubectl get kustomizations,helmreleases -A
```

## Phase 8 — Post-upgrade verification checklist

```bash
# 1. Flux health
flux get all -A --status-selector ready=false   # expect 0 rows

# 2. App HelmRelease
kubectl -n llmsafespaces get hr llmsafespaces -o jsonpath='{.status.conditions[-1]}'

# 3. ALB + DNS
aws elbv2 describe-load-balancers --region us-west-2 --query 'LoadBalancers[?contains(LoadBalancerName, `llmsafespaces`)]'
curl -sf https://safespaces.thekao.cloud/livez && echo "frontend OK"
curl -sf https://safespaces-grafana.thekao.cloud/api/health && echo "grafana OK"

# 4. Turnstile still enforcing (expect 401 missing_token)
curl -s -o /dev/null -w "%{http_code}\n" -X POST https://safespaces.thekao.cloud/api/v1/auth/register

# 5. RDS/Valkey connectivity from a fresh pod
kubectl -n llmsafespaces exec deploy/llmsafespaces-api -- env | grep -E "DB_HOST|VALKEY_HOST"
kubectl -n llmsafespaces logs deploy/llmsafespaces-api --tail=50 | grep -i -E "connect|error"

# 6. gVisor runtime class
kubectl get runtimeclass gvisor
kubectl get pods -A -o jsonpath='{range .items[?(@.spec.runtimeClassName=="gvisor")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}'

# 7. Cilium egress allowlist re-check (same probes as session-6 / cilium-migration.md)
POD=$(kubectl -n llmsafespaces get pods -l component=workspace -o name | head -1)
kubectl -n llmsafespaces exec "$POD" -- curl -sfm 5 https://api.openai.com/v1/models > /dev/null && echo "openai: allowed OK"
kubectl -n llmsafespaces exec "$POD" -- curl -sfm 5 https://example.com/ 2>&1 | tail -3   # expect timeout/resolve failure
kubectl -n llmsafespaces exec "$POD" -- curl -sfm 5 https://bing.com/ 2>&1 | tail -3      # expect timeout/resolve failure
```

## Rollback plan

**EKS version hop fails** (UpdateClusterVersion errors or the cluster goes `UPDATE_FAILED`): EKS control
planes cannot be downgraded. If a hop fails mid-way, the typical outcomes are (a) the update fails before
committing and the cluster stays on the prior version — re-run after fixing the root cause — or (b) it
partially applies. Check `aws eks describe-cluster --query cluster.status`; if stuck, open an AWS Support
case rather than attempting manual API-server-level intervention. Do not attempt to force a new
`cdk deploy` repeatedly against a cluster in a failed update state without understanding why it failed
first.

**Flux upgrade breaks reconciliation**: the Flux Helm chart is deployed via CDK's `addHelmChart`, which
CDK/CFN tracks as a `Custom::AWSCDK-EKS-HelmChart` resource. Roll back by reverting the chart version in
`lib/cluster-stack.ts` to `2.17.2` and redeploying — but only if K8s is still ≤1.32 at that point (Flux
2.7.5 isn't guaranteed compatible with 1.35). If Flux is broken AFTER the K8s hops are already done,
pinning back to 2.17.2 is not a safe rollback (version mismatch); instead try
`kubectl -n flux-system rollout restart deploy` for each Flux controller, or a `helm upgrade` to a known
intermediate chart version compatible with both the current K8s version and Flux 2.8+'s minimum.

**Nodegroup fails to join**: check `aws eks describe-nodegroup` health issues first (common causes: IAM
role missing a policy, security group misconfiguration, subnet capacity). Given the split-brain state
noted in Pre-flight, also check for a stale/orphaned nodegroup object blocking a new one — `aws eks
list-nodegroups` should show the new nodegroup's actual name once CDK creates it; if it doesn't appear at
all, check `aws cloudformation describe-stack-events --stack-name LlmSafeSpaces-Cluster` for the specific
EKS API error.

**GitOps resync pulls unexpected app state**: since the ref is pinned to a specific tag (not `main`)
before first reconnect per Phase 5, this should not happen. If it does anyway (e.g. the pin didn't take
effect because the change hadn't reached the branch Flux reads from — see the Phase 7 note), suspend the
HelmRelease immediately: `flux suspend helmrelease llmsafespaces -n llmsafespaces`, fix the ref, then
`flux resume helmrelease llmsafespaces -n llmsafespaces`.

## Known gotchas

1. **The nodegroup split-brain is not standard "drift."** `cdk diff`/CloudFormation drift detection will
   not reliably surface "CFN thinks this nodegroup exists but EKS says it doesn't." Verify nodegroup
   state directly with `aws eks list-nodegroups`/`describe-nodegroup`, not just `cdk diff` output.
2. **`aws-cdk-lib` must be bumped before `KubernetesVersion.V1_33+` will even compile.** The repo's
   current `^2.170.0` pin predates that enum support. Bumping `aws-cdk-lib` is a bigger change than it
   sounds — diff `cdk synth` output before/after to catch any unrelated behavior changes from newer
   default context flags.
3. **Flux's GitRepository `ref` change may need to land on `main` to take effect**, since the resource
   defining the ref pin is itself sourced from a branch Flux tracks — re-pinning the target repo's ref
   doesn't help if the pinning commit hasn't reached the branch Flux reads `kubernetes/` from. Confirm
   the actual Kustomization → GitRepository → branch chain in this repo before assuming a feature-branch
   push is sufficient.
4. **EKS cannot skip minor versions or downgrade.** Every hop here is mandatory and sequential; there is
   no shortcut from 1.32 straight to 1.35.
5. **The kubectl-v35 layer has known, currently-unpatched Inspector findings** (Go 1.25.7 stdlib CVEs;
   fix requires v36). Accepted for this migration since reaching 1.35 doesn't require v36; flag it in the
   worklog as a known, deliberately-deferred item rather than silently ignoring it.
6. **`aws-ebs-csi-driver` will likely stay `DEGRADED` until nodes exist**, independent of which K8s
   version is live. Don't treat persistent degradation through the version hops as a new failure; treat a
   *new* error message or a degradation that persists *after* the nodegroup is healthy as the real signal.
7. **This repo's app-repo upstream (`lenaxia/LLMSafeSpaces`) commits daily.** Any "latest stable tag"
   survey in Phase 5 is only valid at the moment it's run — re-run `git fetch --tags` immediately before
   picking, don't reuse a tag list captured earlier in this process.

## References

- Chart `kubeVersion` constraint: `~/LLMSafeSpaces/helm/Chart.yaml`
- CDK cluster stack: `~/llmsafespaces-aws-cdk/lib/cluster-stack.ts`
- CDK HA posture / nodegroup defaults: `~/llmsafespaces-aws-cdk/lib/config.ts`
- GitRepository source pin: `kubernetes/flux/repositories/git/llmsafespaces.yaml`
- Prior migration precedent (style + gotchas pattern followed here): [Cilium CNI swap](./cilium-migration.md)
- DR / drill precedent (style reference for verification + rollback structure): [DR RDS recovery](./dr-rds-recovery.md)
- Session-6 checkpoint (context on current `cluster-config` authoritative-source gap): `docs/worklogs/2026-07-04-session6-checkpoint.md`
- EKS version lifecycle: <https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html>
- Flux releases: <https://fluxcd.io/flux/releases/>
- `fluxcd-community/flux2` chart: <https://github.com/fluxcd-community/helm-charts/tree/main/charts/flux2>
