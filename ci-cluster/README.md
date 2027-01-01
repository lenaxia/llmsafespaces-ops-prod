# ci-cluster/ — Flux tree for the CI-only runner cluster `llmsafespaces-ci`

Reconciled only by the CI cluster's own Flux (GitRepository `ci-ops`,
Kustomization `ci-cluster` → `./ci-cluster/flux`, created by
`llmsafespaces-aws-cdk` `lib/ci/cluster-stack.ts`). **The prod cluster never
reads this directory**: its Flux root is `./kubernetes/flux/config`.

Design, threat model and cost: `llmsafespaces-aws-cdk` `docs/ci-runners/DESIGN.md`.
Nothing here is deployed until the owner approves the cost (hard gate).

| path | what |
|---|---|
| `flux/` | root: OCI HelmRepository for ARC + the child Kustomizations |
| `infrastructure/namespaces` | `arc-systems` (restricted), `arc-runners` (privileged, DinD), `ci-cache` (restricted) |
| `infrastructure/karpenter` | EC2NodeClass `ci-runners` (IMDSv2, hop limit 1). The Spot NodePool was removed 2027-01-01 when ARC moved to the owner's home cluster; no job nodes can start. |
| `apps/arc-controller` | arc-systems NetworkPolicy only. The `gha-runner-scale-set-controller` HelmRelease was removed 2027-01-01 (ARC moved to the owner's home cluster). |
| `apps/arc-runners` | runner NetworkPolicies only. The `llmsafespaces-ci` scale set HelmRelease was removed 2027-01-01 (ARC moved to the owner's home cluster); the `arc-github-app` Secret is left in place. |
| `apps/ci-cache` | zot (Docker Hub mirror, read-only) + Athens (GOPROXY), cache NetworkPolicies |
| `canary/` | canary + security self-test workflow for the app repo |

`${VARS}` are substituted from ConfigMap `flux-system/ci-cluster-vars`
(written by CDK: cluster name, node role, ECR pull-through prefix, CIDRs,
fixed ClusterIPs).

## Runbook after the owner's go

1. `cdk deploy` the CI app (`bin/ci.ts`) — see the CDK repo README/DESIGN.
2. `aws eks update-kubeconfig --name llmsafespaces-ci --role-arn <admin role>`;
   wait for `flux get kustomizations -A` (or `kubectl -n flux-system get ks`) Ready.
3. Owner creates the GitHub App (DESIGN §7). Create the Secret from files,
   never from shell history, and never commit it:
   ```bash
   kubectl -n arc-runners create secret generic arc-github-app \
     --from-file=github_app_id=./app_id \
     --from-file=github_app_installation_id=./installation_id \
     --from-file=github_app_private_key=./app.pem
   shred -u ./app.pem
   ```
4. Set `suspend: false` in `apps/arc-runners/helm-release.yaml` (PR), then
   confirm the runner scale set shows online in
   https://github.com/lenaxia/LLMSafeSpaces/settings/actions/runners
5. Add `canary/ci-runner-canary.yml` to the app repo and dispatch it with the EKS endpoint hostname (`aws eks describe-cluster --name llmsafespaces-ci --query cluster.endpoint`, without https://); record results.
6. Only then: the workspace agent sets `vars.CI_RUNNER=llmsafespaces-ci`.

## Rollback

`vars.CI_RUNNER` back to empty/`ubuntu-latest` (instant), then suspend the
`arc-runners` HelmRelease. To remove billable resources: `cdk destroy` the CI app.
