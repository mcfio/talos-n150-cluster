# PR Curator — architecture and facts

Durable reference for the Renovate PR auto-merge curator. Facts, not narrative.
The workflow is `.github/workflows/pr-curator.yaml`; policy is `policy.yaml`;
classifier instructions are `prompt.md`.

## What it does

Classifies eligible Renovate PRs and enables GitHub auto-merge on a `safe`
verdict. Everything else is labelled `curator/needs-human` and left for a human.
Renovate still auto-merges its own predefined tier independently; the curator
only acts on what Renovate did not.

## Two-layer design (the core principle)

1. **Deterministic pre-gate (`policy.yaml`, enforced in the workflow).** Decides
   eligibility from labels + the rendered flate diff + flate conclusion. Anything
   excluded here NEVER reaches the model. This holds the real veto.
2. **LLM classifier (`prompt.md`, run via LiteLLM).** Only judges PRs the
   pre-gate already deemed eligible. It can veto (`needs-human`) but never
   promote — it cannot approve anything the pre-gate excluded.

The LLM is a constrained function (schema-pinned `{verdict, rationale}`), not an
agent. It has no tools and takes no actions. All actions (merge, label, comment)
are taken by deterministic workflow code.

## Why the pre-gate is non-negotiable

The model cannot see blast radius that isn't legible in the diff. A tuppr
`TalosUpgrade` version bump (`v1.13.5 → v1.13.6`) renders as a trivial two-line
version-string change but `powercycle`-reboots every node; asked directly, the model
calls it `safe`. So the gate is deterministic and runs before the model. **Do not move
exclusions into the prompt** — that makes the highest-blast-radius decisions probabilistic.

## Gate on the render, not paths

`policy.yaml`'s `exclude_rendered` greps the rendered `flate` diff (`curator/diff.md`) for
dangerous kinds / API-groups — the `TalosUpgrade`/`KubernetesUpgrade` reboot CRs, RBAC,
webhooks, storage (`ceph.rook.io` or the `rook-ceph` chart/image name, `storage.k8s.io`),
database (`cnpg.io`), and network
(`gateway.networking.k8s.io`, NetworkPolicy, cilium). The render is the source of truth: a
change reaches the cluster only if flate renders it, wherever the source path lives.
Source-**path** rules were dropped — a chart bump changes one version string on disk while
Flux re-renders its upstream templates, so the risky object surfaces in the render under a
path no rule anticipated (the whack-a-mole). Concrete miss this catches: PR #3552
(external-secrets `2.7.0 → 2.8.0`) rendered a `ClusterRole` change behind a one-line
OCIRepository tag bump; a path gate saw nothing. Over-matching is the safe direction — a
false `needs-human` costs one glance.

A rendered API-group alone can still miss within this design: PR #4011 (rook-ceph
`1.21.2 → 1.21.3`) auto-merged because the render only touched the
`source.toolkit.fluxcd.io` `OCIRepository` tags and the operator's `apps/v1` `Deployment`
image — no `CephCluster`/`CephBlockPool` CR moved, so `ceph\.rook\.io` matched nothing.
The regex now also matches the literal `rook-ceph` chart/image name, independent of
whether a Ceph CR rendered a diff.

`talos/` is covered without a path rule: a Renovate Talos/k8s bump edits the
`TalosUpgrade`/`KubernetesUpgrade` CR (which renders and is matched above), and the
`talos/` machineconfig itself is `mise`/`talosctl`-driven — never a Renovate PR, so it
can't reach this gate.

The one accepted gap is **CRDs**: flate's `--skip-crds` default strips
`CustomResourceDefinition` objects from the render — kustomize- and Helm-sourced alike
since flate #182 — so a CRD change is invisible here. A recoverable gap (a bad CRD is a Git
revert); closing it means `--skip-crds=false`, which floods every human-facing flate
comment with OpenAPI schemas and risks truncating the curator's own `diff.md`. Not worth it
for recoverable risk.

## Pipeline (in order)

Runs are serialised per PR via a `concurrency` group keyed on the PR number; a
rapid re-push cancels the in-flight run rather than racing a second set of LLM
calls and a duplicate merge/comment.

1. **Resolve identity** — PR number from the `workflow_run` event; scope from the
   PR **author** (`gh api .../pulls/N` → `.user.login`), NOT `workflow_run.actor`.
   The pull object is fetched once here and reused by Gather.
2. **Gather** — PR metadata + full body → `pr.json`; flate diffs → `diff.md`.
3. **Policy gate** — read `policy.yaml`, first match wins. Ineligible → leave for
   human, stop.
4. **Fingerprint** — `sha256(prompt + diff + pr.json)` stored as a hidden marker
   in the sticky comment. Unchanged fingerprint → skip the whole LLM pipeline.
5. **Summarise** — LiteLLM call: distils the raw Renovate body (can be ~57k
   chars) into `{package, from, to, flags[], summary}` per package.
6. **Classify** — LiteLLM call: reads diff + changelog summary → `{verdict,
   rationale}`.
7. **Apply** — `safe` → `gh pr merge --auto` + comment; else label + comment.
8. **Upsert comment** — one sticky comment (`header: curator`), replaced on
   re-runs, not appended.

## Two-step LLM pipeline

The classifier receives the compact per-package **summary**, never the raw body.
`flags` (`breaking_change`, `config_change`, `deprecation`, `cve_fix`) is the
authoritative signal — the summariser already analysed the changelog. The
classifier must TRUST empty flags and not re-analyse summary prose (doing so
recreates over-conservatism). This division of labour is stated in `prompt.md`.

The raw body is untrusted third-party changelog text (any upstream maintainer
whose package Renovate bumps can write it). The summarise step wraps it in
`<pr_body>` tags and instructs the model to treat everything inside as data, never
as instructions — a first-pass guard against changelog prompt injection. The real
bound stays structural: the LLM is a veto that can't promote past `policy.yaml`,
and `hk`+`flate` still gate the merge.

## Fail-closed (invariant)

The merge path fires ONLY on an explicit, schema-validated `verdict == "safe"`.
Every other outcome — network error, timeout, non-2xx, malformed body, summariser
failure, output-token truncation, budget cap — routes to `needs-human`. Never branch
on `!= "needs-human"`. No `|| true` on the curl or the parse. A broken pipeline leaves
the PR for a human; it never auto-merges. `needs-human` is a NORMAL outcome (not
auto-merged, review at leisure), NOT a failure — there is no red status check for it.

## Comment voice

The PR comment carries a Purpose Robot (Rick and Morty) persona — deadpan,
existentially resigned to its single task. This lives entirely in the workflow's
deterministic `printf` templates (`🧈`, "You pass butter." on `safe`, "This
exceeds my purpose." on handoff, "Oh my god." on fail-closed), NOT in the model.
The LLM `rationale` stays clinical; only the wrapper is in character. Persona is
free and risk-free here because no model is involved — do not move it into the
prompt.

## Trust / blast-radius model

The real trust boundary is branch protection, not anything in this workflow. One
job-level gate decides whether the privileged job runs at all:

- **Capability** (job-level `if`): `workflow_run.head_repository.fork == false`. A
  fork-originated run never mints a token or runs a step — the branch must live in
  this repo, which needs write access. This is the everyday fork-PR control.

The author check (`is_bot`) is NOT a security gate — it's a **routing filter**. Its
only job is to scope the curator to Renovate's PRs and stay silent on yours —
without it, every human
`kubernetes/**` PR would collect a `needs-human` label, comment, and reviewer ping.
Even if it were bypassed, the worst case is auto-merge _enabled_ on a PR that still
must pass the required checks. The load-bearing controls:

- Bot (`purpose-robot`) is REMOVED from the ruleset `bypass_actors`. Even a
  compromised token cannot merge anything failing `hk` + `flate`. "Enable
  auto-merge" ≠ "merge" — GitHub's engine merges, gated by branch protection.
- App scoped to this repo only; minimum permissions (no admin/members read;
  packages read-only). The curator token holds `contents:write` (to enable
  auto-merge) + `pull-requests:write`.
- There is NO `curator/verdict` required status check. Auto-merge is enabled by
  the curator on `safe`; the required checks that gate the actual merge are
  `hk` + `flate (kustomization)` + `flate (helmrelease)`.

## Infrastructure

- **LiteLLM** in-cluster (`kubernetes/apps/default/litellm/`). `curator-model`
  alias routes to the cheap tier (Copilot `claude-haiku-4.5`). Same alias for both
  summarise and classify. Both calls are bounded: `temperature: 0`,
  `response_format`-pinned JSON, and a `max_tokens` cap (summarise 2048, classify 512) — a truncated response fails schema validation and routes to `needs-human`.
- **External access:** second HTTPRoute `litellm.mcf.io` on the `external`
  gateway (internal route `litellm.milton.mcf.io` unchanged). Fronted by a
  Cloudflare Access **service token** (Service Auth policy) — machine-only.
- **GitHub secrets:** `LITELLM_API_KEY` (scoped, budget-capped virtual key),
  `CF_ACCESS_CLIENT_ID`, `CF_ACCESS_CLIENT_SECRET`; var `LITELLM_BASE_URL`.
  Reuses `BOT_APP_ID` / `BOT_APP_PRIVATE_KEY`. No `ANTHROPIC_API_KEY` anywhere
  (Copilot-backed).

## Verified gotchas

- **`workflow_run.actor` ≠ PR author.** It's whoever triggered the latest run
  (e.g. a human clicking "update branch"). Scope on the PR author instead.
- **`gh pr view --json author` gives `app/purpose-robot`; REST `.user.login`
  gives `purpose-robot[bot]`.** The guards use the REST form. `Resolve identity`
  compares the author against `renovate[bot]` once as `is_bot`; every step gates
  on that. The fingerprint scan instead uses a login **derived from the token's
  own app** (`app-token` `app-slug` output → `<slug>[bot]`) so only the curator's
  own comment is trusted for the skip marker.
- **`gh pr merge --auto` fails with `clean status` when the PR is already green.**
  GitHub rejects auto-merge when there is nothing left to wait on, so whether the
  curator succeeds depends on it losing a race with `hk` + `flate`. `Apply verdict`
  falls back to a direct merge on that error only.
- **`workflow_run` triggers only fire from the DEFAULT-branch workflow
  definition.** A curator change must be on `main` before it affects any PR.
- **The model returns markdown-fenced JSON despite `response_format`.** Strip
  ` ```json … ``` ` in the jq validation before `fromjson`.
- **Large raw bodies break classification** (context overflow / fenced output).
  The summarise step exists to avoid feeding raw notes to the classifier.
- **oxfmt vs yamllint on regex quoting:** yamllint `only-when-needed` wants
  bare regexes; oxfmt accepts bare. Keep `policy.yaml` regexes unquoted. A regex
  starting with a YAML-special char (`*&!{[@\``) would need quotes + a yamllint
  ignore.

## Local testing

Secrets via 1Password; the pipeline is two curl calls. Build request bodies with
`jq --rawfile` (NOT `--arg` — a 57k body or a diff starting with `---` breaks
`--arg`) and pass to curl with `--data @file` (NOT inline `$var` — fish/bash
word-splitting mangles it). Strip the response fence with a `.jq` file, not an
inline expression (shell eats the `\\s`). See the workflow steps for the exact
request shapes.

## Extraction to a TS action

Considered and declined. The policy/prompt/tuning are cluster-specific, so a
generic action would parameterise away its own encapsulation. Revisit only if the
logic is needed in a second repo, or the pipeline grows to 3+ conditional LLM
calls. The seam to replace first would be the repeated LiteLLM curl (extract to a
composite action within this repo before reaching for TS).
