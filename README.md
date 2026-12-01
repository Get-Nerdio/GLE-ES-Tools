# GLE-ES-Tools

Scripts, guides, and troubleshooting resources from Nerdio's Go-Live and
Enhanced Support engineering teams.

## Disclaimer

Content in this repository is provided **as-is**, without warranty of any kind.
It is not part of Nerdio Manager and is not covered by Nerdio product support
or SLAs. Review every script before running it and test in a non-production
environment first.

## Using this repository

Tools are grouped by problem area. Each tool lives in its own folder with a
README that covers what it does, what it changes, prerequisites, how to run it,
and what it was tested on.

| Folder | What goes here |
|---|---|
| `fslogix/` | Profile containers, locked or corrupt VHDs, sizing, Cloud Cache |
| `session-hosts/` | AVD agent, host registration and health, drain and logoff |
| `golden-images/` | Image builds, sysprep, Defender and appx cleanup |
| `nmm/` | Nerdio Manager scripted actions, NMM API, configuration checks |
| `identity/` | Entra ID, AD DS, hybrid join, Kerberos |
| `networking/` | DNS, private endpoints, connectivity tests |
| `diagnostics/` | Log collection and tools that span more than one area |
| `docs/` | Guides and runbooks with no code |

Folders appear as tools are published, so not every area exists yet.

## Contributing (Nerdio GLE ES team)

- All changes go through a pull request; direct pushes to `main` are blocked.
- Every PR requires approval from `@Get-Nerdio/gle-es-reviewers`.
- **Never commit customer or partner data** - no logs, tenant IDs, names,
  hostnames, or unredacted screenshots. Complete the PR checklist.

### Where things go

- Each tool gets its own folder inside an area: `<area>/<Tool-Name>/`,
  for example `fslogix/Get-FSLogixHealth/Get-FSLogixHealth.ps1`.
- Area folders use lowercase-kebab-case (`golden-images`). Tool folders match
  the script name; PowerShell uses approved Verb-Noun names (`Get-FSLogixHealth`).
- Every tool folder needs a `README.md`. Copy
  [.github/TOOL_README_TEMPLATE.md](.github/TOOL_README_TEMPLATE.md) and fill it in.
- Nothing goes in the repository root except repository-level docs.
- Need an area that isn't listed? Propose it in your PR description and add it
  to the table above in the same PR.

## Reporting a security issue

See [SECURITY.md](SECURITY.md). Do not open a public issue.
