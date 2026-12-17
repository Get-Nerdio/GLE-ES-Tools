# Remove-NerdioManager

Removes Nerdio Manager for MSP (NMM) from an Azure environment in the order set by the
Nerdio KB [Remove Nerdio Manager from the Azure environment](https://nmmhelp.getnerdio.com/hc/en-us/articles/26125623595149).
It finds every NMM component first and shows you the full list. Nothing is removed until a person
has approved that list.

## What it changes

**Makes changes, only after approval.** The changes are permanent and can't be undone. Once
approved, it:

- removes resource locks on the NMM resources, and puts them back afterwards on anything that is kept
- stops the NMM App Service, then deletes the Nerdio managed application (KB step 1)
- removes the Entra directory roles (Global Administrator) and Azure RBAC assignments (Owner) held
  by the NMM enterprise app and by the managed identities of the NMM resources
- deletes the enterprise application (KB step 2), the NMM resources and the app registration (KB step 3)
- deletes the NMM resource group, but only if it is empty, unless you pass `-DeleteEntireResourceGroup`
- with `-Purge`: purges Key Vaults (unless purge protection is on), force-deletes Log Analytics, and
  purges the app registration and enterprise app from Entra Deleted items

It never deletes VMs, disks, AVD objects, backup vaults or NetApp, or any resource group that holds
them. Host pools stay exactly as they are and are no longer managed.

## When to use it

A partner is offboarding from NMM, or moving NMM to another subscription, and needs the old
install removed completely and in the right order.

## How approval works

1. **Discover (read-only).** It finds the App Service (`nmw-app-*`), the Nerdio managed application,
   the resources in the NMM resource group, locks, app registrations, and the role assignments held
   by the NMM identities. It writes `NMM-Offboard-<stamp>-inventory.json`.
2. **Plan.** Every item is printed on its own line:
   - each lock and its scope
   - each role assignment: role, principal and scope
   - each resource
   - what the managed resource group contains
   - each app registration and why it was selected
3. **Approve.** You go through the plan one section at a time. Press Enter to approve a section, type
   numbers to exclude single items, or press Q to abort. The approved plan is printed again, you
   type the resource group name, and the plan is saved as `NMM-Offboard-<stamp>-approved.json`.
4. **Remove and validate.** Only approved items are touched. Every item is checked again afterwards
   and logged as PASS or FAIL.

Excluding a resource also keeps the permissions of its managed identity, the locks on it, and its
resource group.

**Ownership check.** A resource is proposed for deletion only if its type is one NMM creates *and*
its name contains `nmw` or `nerdio`. Resources of those types without NMM naming are listed in their
own section and left alone unless you include them. Use `-IncludeResourceId` for installs with
customised names.

**Unattended runs** (`-Force`) need `-InventoryPath`, a plan someone has already checked. The run
discovers again and acts only on items that are in that file. Anything new is listed and left alone.

## Prerequisites

| Requirement | Details |
|---|---|
| Run on | Azure Cloud Shell (PowerShell) |
| Run as | Owner (or Contributor + User Access Administrator) on the NMM subscription; Global Administrator, or Privileged Role Administrator + Application/Cloud Application Administrator, in Entra ID. Activate PIM roles first. |
| PowerShell | 7.2 or later |
| Modules | None. Uses the Azure CLI (2.50.0+), pre-installed in Cloud Shell |
| Network | Azure Resource Manager and Microsoft Graph endpoints for the signed-in cloud |

## Parameters

| Parameter | Required | Description | Example |
|---|---|---|---|
| `-DiscoverOnly` | No | Discover and print the plan, then stop. No changes. | |
| `-WhatIf` | No | Log every action without making changes. | |
| `-SubscriptionId` | No | Limit discovery to one subscription. | `<subscription-id>` |
| `-ResourceGroupName` | No | Use this RG as the NMM install RG (custom names). | `<nmm-resource-group>` |
| `-AppId` | No | App registration(s) to remove when they can't be confirmed by redirect URI. | `<app-id>` |
| `-IncludeResourceId` | No | Resource ID(s) to treat as NMM's despite the name. Still shown for approval. | `<resource-id>` |
| `-InventoryPath` | With `-Force` | An approved or reviewed plan. The run touches only items in it. | `<path-to-approved.json>` |
| `-Purge` | No | Make removal permanent where Azure soft-deletes. | |
| `-DeleteEntireResourceGroup` | No | Delete the NMM RG with its networking/unclassified leftovers. Refused while anything not approved remains. | |
| `-KeepResourceGroup` | No | Never delete the NMM RG. | |
| `-SkipAvdAdvisory` | No | Skip the read-only check for hosts in drain mode / not Available. | |
| `-CustomerTenantCleanup` | No | Customer-tenant mode: remove the NMM app registration, enterprise app and their role assignments from the tenant you are signed in to. | |
| `-CustomerAppId` | No | Customer-tenant mode: pre-select these app IDs. | `<app-id>` |
| `-Force` | No | No prompts. Requires `-InventoryPath`. | |
| `-LogDirectory` | No | Where logs go. Default `~/clouddrive/NMM-Offboarding`. | |

## Usage

Recommended: look first, then run interactively and approve each section.

```powershell
./Remove-NerdioManager.ps1 -DiscoverOnly
./Remove-NerdioManager.ps1 -Purge
```

Unattended, on exactly the list someone checked:

```powershell
./Remove-NerdioManager.ps1 -SubscriptionId "<subscription-id>" -ResourceGroupName "<nmm-resource-group>" -DiscoverOnly
# review NMM-Offboard-<stamp>-inventory.json; remove anything that should stay
./Remove-NerdioManager.ps1 -SubscriptionId "<subscription-id>" -ResourceGroupName "<nmm-resource-group>" `
    -Purge -Force -InventoryPath "<path-to-inventory.json>"
```

Customer tenants keep their own NMM app registration. Sign in to each one and run:

```powershell
az login --tenant "<customer-tenant-id>"
./Remove-NerdioManager.ps1 -CustomerTenantCleanup
```

## Output

Console output plus these files in the log directory, one set per run:

- `NMM-Offboard-<stamp>.log` - full log
- `NMM-Offboard-<stamp>-inventory.json` - everything discovered
- `NMM-Offboard-<stamp>-approved.json` - the plan you approved (interactive runs)
- `NMM-Offboard-<stamp>-results.csv` - one row per action and validation check
- `NMM-Offboard-<stamp>-transcript.txt` - PowerShell transcript

Exit codes: `0` success, `1` one or more steps failed, `2` aborted before removal.

## Rollback

None. Deleting the managed application, the app registration and the SQL database makes the NMM
instance unrecoverable (KB warning). Before running, record any auto-scale settings and integrations
you need (KB *Move the Nerdio Manager Application to a Different Subscription*), and back up the NMM
configuration if you might reinstall. Locks this run removed are put back on anything that is kept.

## Tested on

| Component | Version |
|---|---|
| Nerdio Manager | Not yet tested |
| Host | Azure Cloud Shell (PowerShell) |
| PowerShell | 7.2+ |
| Last tested | Not yet tested |

## Known limitations

- Not yet run against a live environment. Run `-DiscoverOnly` and `-WhatIf` first.
- Role assignments at management-group scope, and customer subscriptions reached through
  Lighthouse, are not discovered.
- `-Purge` does not force-delete a Log Analytics workspace inside the managed resource group.
  Deleting the managed application soft-deletes it, and the name stays reserved for 14 days.
- Settings with no Azure API, such as auto-scale settings and integrations, must be recorded in the
  NMM console first.
- The AVD advisory checks up to 200 host pools and doesn't page through session hosts.
