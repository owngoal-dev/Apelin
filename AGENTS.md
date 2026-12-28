# Apelin

On-device iOS 16.0+ jailbroken IDE for roothide and rootless bootstraps (`apelind` thin on-demand proxy -> `apelind-session` -> workers).

## Commands

- `make check` — static project, packaging, string, accessibility, and source checks
- `make harness` — macOS host and SwiftPM tests
- `make format` — run `swiftformat`
- `Scripts/audit-objc-selectors.sh <products-dir>` — ObjC selector audit

## PR Review & Hygiene

- Every pull request must include `## AI assistance` and `## Self Agent Review Report` covering Stage 1 (Requirement), Stage 2 (Implementation approach), and Stage 3 (Code & Verification), enforced by `.github/workflows/pr-hygiene.yml` (see `.github/pull_request_template.md`).
- Automated staged PR reviews run via `.github/workflows/pr-review.yml` following `.github/prompts/auto-code-review.md` and publish advisory feedback signed `*Apelin Bot*` with `auto-code-review:*` verdict labels.
