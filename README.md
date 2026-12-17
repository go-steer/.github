# go-steer/.github

Org-wide defaults for [go-steer](https://github.com/go-steer).

GitHub treats a repository named `.github` in an organization specially:
community health files here (`CONTRIBUTING.md`, `SECURITY.md`, issue and PR
templates) apply to every go-steer repo that has none of its own, a
`profile/README.md` would appear on the organization page, and files in
`workflow-templates/` show up under Actions → New workflow.

## What lives here

| Path | What | Status |
|---|---|---|
| `surveyor.yaml` | Organisation review rules for [surveyor](https://github.com/go-steer/surveyor), the AI code reviewer, applied to every go-steer repo. Repos add rules, and replace or turn off the overridable ones, in their own `.github/surveyor.yaml`. Code-owned | Ready |
| `.github/surveyor.yaml` | The November draft of org defaults (`defaults:`/`locked:`). surveyor doesn't read these keys | Draft |
| `.github/workflows/review-gate.yml` | Shared check: a pull request that changes code must carry the author's adversarial review in its description (at least 80 characters under "## Adversarial review"; for a fix, that its test fails without it). Bots on an explicit list are exempt while they authored every commit. Tests: `review-gate/test.sh`, run by checks | Ready |
| `.github/workflows/go-baseline.yml` | Shared checks each repo calls: actionlint, zizmor, shellcheck; for Go, govulncheck, deadcode and go-licenses (the last two report-only by default) | Ready |
| `.github/workflows/shipyard.yml` | Creates new repos with the baseline applied, after the maintainer approves ([`shipyard/`](./shipyard/README.md)) | Needs the shipyard App and environment |
| `.github/workflows/ruleset-drift.yml` | Nightly: flags repos whose rulesets differ from [`shipyard/rulesets/`](./shipyard/rulesets/) | Ready |
| `.github/workflows/go-version-drift.yml` | Nightly: flags repos whose Go is behind the latest patch of its minor (or on an unsupported minor), Dockerfiles that disagree with their go.mod or whose `golang` digest is a different Go than its tag, and workflow Go pins that differ from go.mod; keeps one "Go version drift report" issue | Ready |
| `.github/workflows/checks.yml` | This repo's own CI: the baseline (no Go), shipyard tests, and review-gate tests | Ready |

Design and decisions: [surveyor `docs/DESIGN.md`](https://github.com/go-steer/surveyor/blob/main/docs/DESIGN.md)
and [`docs/agent-identity.md`](https://github.com/go-steer/surveyor/blob/main/docs/agent-identity.md).

## Calling the shared workflows

Pin to a full commit SHA, as every go-steer workflow pins its actions:

```yaml
jobs:
  baseline:
    uses: go-steer/.github/.github/workflows/go-baseline.yml@<commit-sha>
```

## Changes here

Everything under `.github/` is code-owned: changes need the maintainer's
review, not just surveyor's. Merges are rebase-only.
