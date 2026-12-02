# Contributing (Nerdio GLE ES team)

- All changes go through a pull request; direct pushes to `main` are blocked.
- Every PR requires approval from `@Get-Nerdio/gle-es-reviewers`.
- **Never commit customer or partner data** - no logs, tenant IDs, names,
  hostnames, or unredacted screenshots. Complete the PR checklist.

## Where things go

- Each tool gets its own folder inside an area: `<area>/<Tool-Name>/`,
  for example `fslogix/Get-FSLogixHealth/Get-FSLogixHealth.ps1`.
- Area folders use lowercase-kebab-case (`golden-images`). Tool folders match
  the script name; PowerShell uses approved Verb-Noun names (`Get-FSLogixHealth`).
- Every tool folder needs a `README.md`. Copy
  [.github/TOOL_README_TEMPLATE.md](.github/TOOL_README_TEMPLATE.md) and fill it in.
- Nothing goes in the repository root except repository-level docs.
- Need an area that isn't listed? Propose it in your PR description and add it
  to the [area table in the README](README.md#using-this-repository) in the same PR.
