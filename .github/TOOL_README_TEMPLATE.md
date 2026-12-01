<!--
Copy this file into your tool's folder as README.md and replace every
placeholder. Delete sections that don't apply instead of leaving them empty.
Use placeholders like <tenant-id> or <host-pool-name> in examples, never
real customer values.
-->

# Tool-Name

One or two sentences: what problem this solves and who it's for.

## What it changes

State one of these clearly:

- **Read-only.** Collects or reports information. Makes no changes.
- **Makes changes.** List exactly what it modifies (registry keys, files,
  Azure resources, permissions) and whether the change can be reversed.

## When to use it

The symptom or scenario that should lead someone here, for example
"users get a temporary profile at sign-in".

## Prerequisites

| Requirement | Details |
|---|---|
| Run on | Session host / admin workstation / NMM scripted action |
| Run as | Local admin, SYSTEM, or the Azure/Entra role required |
| PowerShell | Version, and Windows PowerShell 5.1 vs PowerShell 7 |
| Modules | Module names and minimum versions |
| Network | Any endpoints it needs to reach |

## Parameters

| Parameter | Required | Description | Example |
|---|---|---|---|
| `-ParameterName` | Yes | What it controls | `<host-pool-name>` |

## Usage

```powershell
.\Tool-Name.ps1 -ParameterName "<host-pool-name>"
```

Add a second example for the most common variation, if there is one.

## Output

What the person sees when it runs, and where any files are written.

## Rollback

How to undo the changes. Remove this section for read-only tools.

## Tested on

| Component | Version |
|---|---|
| Nerdio Manager | |
| Windows build | |
| PowerShell | |
| Last tested | YYYY-MM-DD |

## Known limitations

Anything it doesn't handle or environments it hasn't been tested in.
