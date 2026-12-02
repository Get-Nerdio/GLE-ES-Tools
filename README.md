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

## Contributing

Nerdio GLE ES team members: see [CONTRIBUTING.md](CONTRIBUTING.md) for PR rules
and where new tools go.

## Reporting a security issue

See [SECURITY.md](SECURITY.md). Do not open a public issue.
