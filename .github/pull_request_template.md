<!--
Thank you for the pull request. An automated staged review reads this
description, and maintainers decide from it, so clear facts here save rounds.
Remove HTML comments once filled in.
-->

## Summary

<!-- Concrete problem or need, what this PR changes, and linked issue(s) if any. -->

## Verification

<!--
Commands run (`make check`, `make harness`, `make old-runtime`, `make deb-all`)
and observed results. For on-device daemon/worker/toolchain/packaging/UI changes,
state the device model, iOS/iPadOS version, bootstrap flavor (roothide or
rootless), what was exercised, and what happened. Attach before/after screenshots
(or recordings for motion) for visible UI changes. State plainly what could not
be tested.
-->

## AI assistance

<!-- Harness and model, e.g. "Claude Code, Claude Opus ..."; "unknown" if your session does not tell you; "None" if no AI was used. -->

## Self Agent Review Report

<!--
Required for every pull request (enforced by the PR hygiene check).
Complete a staged self-review following .github/prompts/auto-code-review.md
before opening or updating the PR.
-->

### Stage 1: Requirement

<!-- Why this change is needed (fix vs addition), whether existing code already covers it, and why the scope is minimal. -->

### Stage 2: Implementation approach

<!-- Why this mechanism addresses the root cause, key Apelin invariants checked (roothide/rootless isolation, on-demand apelind, entitlements/sandbox, packaging/localizations), and what on-device or UI evidence is attached or pending. -->

### Stage 3: Code & Verification

<!-- Result of reviewing the full merge-base diff: edge cases, concurrency/memory/cleanup checks, tests run, and known limitations or remaining risks. -->
