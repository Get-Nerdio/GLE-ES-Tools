#Requires -Version 7.2
<#
.SYNOPSIS
    Discovers and removes Nerdio Manager for MSP (NMM) from an Azure environment, in the order
    defined by Nerdio KB 26125623595149 "Remove Nerdio Manager from the Azure environment".

.DESCRIPTION
    Built for Azure Cloud Shell (PowerShell) using the Azure CLI (az) that is pre-installed and
    pre-authenticated there. No Az / Microsoft.Graph PowerShell modules are required.

    THE SCRIPT RUNS IN FOUR STAGES. NOTHING IS CHANGED UNTIL STAGE 3 IS APPROVED.
      1. DISCOVER (read-only) - finds every NMM component and writes an inventory JSON.
      2. PLAN                 - prints every item it will touch, one per line: each lock and its
                                scope, each role assignment (role, principal, scope), each
                                resource, the contents of the managed resource group, each app
                                registration and why it was selected.
      3. APPROVE              - you go through the plan one section at a time. Approve a section,
                                exclude single items, or abort. The approved plan is printed
                                again, you type the resource group name, and it is saved as
                                NMM-Offboard-<stamp>-approved.json.
      4. REMOVE + VALIDATE    - removes ONLY the approved items, in order, then re-checks each one
                                and logs PASS/FAIL for every step.

    UNATTENDED RUNS act only on a plan a person has already checked: -Force requires
    -InventoryPath (an approved.json from an interactive run, or an inventory.json from
    -DiscoverOnly that you reviewed). The script discovers again and touches only items that are
    in that file. Anything new is listed and left alone.

    REMOVAL ORDER (KB step -> script phase)
      Pre   NME KB "delete the resource locks before you start"  -> Phase 1  Remove locks
      Pre   (added) stop the App Service so NMM stops acting      -> Phase 2  Stop NMM App Service
      KB 1  Delete the managed application                         -> Phase 3  Managed application
      KB 2  Delete the enterprise application                      -> Phase 4  Entra directory roles
            KB 3 "Global Administrator permissions"                             ("GA permissions"),
            KB 3 "Subscription Owner permissions"                               Azure RBAC ("Owner"),
                                                                                then enterprise app (SP)
      KB 3  Runbooks -> Automation account -> Key Vault ->         -> Phase 5  Remaining resources
            SQL / Log Analytics / Communication Services /                      (dependency-safe order)
            App Services / Storage accounts
      KB 3  The App Registration                                   -> Phase 6  App registration(s)
      KB 1  note: delete the resource group if nothing else uses it -> Phase 7 Resource groups
                                                                     Phase 8  Validation

    Deliberate deviation from the KB's literal order: role assignments are removed BEFORE the
    enterprise app (service principal) is deleted, not after. Once the SP is gone its Entra role
    memberships can't be queried and its RBAC assignments become "Identity not found" orphans.
    The end state is identical to the KB.

    SAFETY
      * Discovery is read-only. -DiscoverOnly stops after the plan. -WhatIf logs every action
        without making changes.
      * Only approved items are touched. Excluding a resource also keeps the Entra/RBAC
        permissions of its managed identity, the locks on it, and its resource group.
      * Nothing is deleted outside the NMM resource group(s), except role assignments and Entra
        objects that belong to the NMM identities.
      * A resource is proposed for deletion only if its type is one NMM creates AND its name
        contains "nmw" or "nerdio" (or you pass its ID with -IncludeResourceId). Resources of
        those types without NMM naming are listed separately and left alone unless you include
        them at the approval step.
      * App registrations are proposed only if (a) a redirect URI points at the NMM App Service
        (confirmed), (b) you pass -AppId, or (c) you pick them at the interactive prompt.
        A name match alone ("nerdio"/"nmw") is never enough.
      * VMs, disks, AVD objects, Recovery Services / Backup vaults, and NetApp are never deleted.
        A resource group holding any of them is never deleted (NME KB warning).
      * Flagged for manual review, never deleted: App Services in the NMM RG that are not NMM's
        (plus the App Service plans next to them), and storage accounts without "nmw" in the
        name that hold Azure Files shares (could be FSLogix profiles).
      * -DeleteEntireResourceGroup removes networking and unclassified leftovers with the RG, but
        is refused while the RG still holds anything protected, flagged for review, not
        NMM-named, excluded by you, or created after discovery.
      * Resources inside the managed application's managed resource group are never touched
        directly (Azure protects that RG with a deny assignment); deleting the managed
        application removes them. They are listed under the managed application in the plan.
      * Subscription-level locks stop the run; they are never removed automatically.
      * Locks are removed only where approved work needs it, and put back afterwards on
        anything that still exists.
      * Purge steps report success only after seeing the object in the soft-deleted list and
        purging it.
      * Re-running is safe: resources that are already gone are logged ALREADY_ABSENT.

    WHAT THIS DOES NOT DO (no Azure API exists for these; do them in the NMM console first)
      * Record auto-scale / Settings > Integrations settings (see KB "Move the Nerdio Manager
        Application to a Different Subscription").
      * Disable auto-scaling or destroy customer accounts. The KB states auto-scaling stops
        immediately once NMM is removed, and host pools are left exactly as they are. Hosts that
        are in drain mode or powered off at that moment stay that way, so the AVD advisory in
        discovery lists them for you to fix before removal.
      * Customer tenants: each linked customer tenant holds its own NMM app registration
        (Global Administrator in standard mode, plus Owner on the subscription). Removing NMM
        from the MSP tenant leaves those in place. Run this script again with
        -CustomerTenantCleanup while signed in to each customer tenant.

.PARAMETER SubscriptionId
    Limit discovery to one subscription. Default: every enabled subscription in the signed-in tenant.

.PARAMETER ResourceGroupName
    Target this resource group as the NMM install RG (use when NMM resource names were customised).
    Uses -SubscriptionId, or the current az subscription when that is omitted.

.PARAMETER AppId
    Application (client) ID(s) of NMM app registrations to remove. Required under -Force when the
    app registration can't be confirmed via its redirect URI (for example, on a re-run after the
    App Service is already gone).

.PARAMETER IncludeResourceId
    Full resource ID(s) in the NMM resource group to treat as NMM's even though the name has no
    "nmw"/"nerdio" (for installs with customised names). They still appear in the plan for approval.
    Storage accounts that hold file shares stay flagged for review even if listed here.

.PARAMETER InventoryPath
    A plan a person has already checked: the approved.json saved by an interactive run, or an
    inventory.json from -DiscoverOnly. The run touches only items in this file. Required with -Force.
    To leave an item out of an unattended run, remove it from the file's lists.

.PARAMETER DeleteEntireResourceGroup
    Delete the NMM resource group outright, including networking and unclassified resources.
    Refused if the RG contains VMs, disks, AVD objects, backup vaults or NetApp, or anything flagged
    for review, not NMM-named, excluded at approval, or created after discovery.

.PARAMETER KeepResourceGroup
    Never delete the NMM resource group, even when it ends up empty.

.PARAMETER SkipAvdAdvisory
    Skip the read-only check for session hosts in drain mode or not Available.

.PARAMETER CustomerTenantCleanup
    Customer-tenant mode. Removes the NMM app registration / enterprise app, its Entra role
    assignments, and its Azure RBAC assignments from the tenant you are signed in to. No Azure
    resources are deleted in this mode.

.PARAMETER CustomerAppId
    Customer-tenant mode: application (client) ID(s) to remove. Required with -Force.

.PARAMETER DiscoverOnly
    Run discovery, print the plan, write the inventory, then stop. Makes no changes.

.PARAMETER Purge
    Make removal permanent where Azure soft-deletes: purge the Key Vault (unless purge protection
    is on), force-delete the Log Analytics workspace, and hard-delete the app registration and
    enterprise app from Entra "Deleted applications".

.PARAMETER Force
    No interactive prompts (unattended run). Requires -InventoryPath, so only a plan that was
    already checked is executed. Not needed with -DiscoverOnly or -WhatIf.

.PARAMETER LogDirectory
    Where logs go. Default: ~/clouddrive/NMM-Offboarding (persists in Cloud Shell), else ~/NMM-Offboarding.

.EXAMPLE
    ./Remove-NerdioManager.ps1 -DiscoverOnly
    Inventory and plan only.

.EXAMPLE
    ./Remove-NerdioManager.ps1 -WhatIf
    Full dry run: logs every action that would be taken.

.EXAMPLE
    ./Remove-NerdioManager.ps1 -Purge
    Discover, approve section by section, then remove NMM permanently (interactive run).

.EXAMPLE
    ./Remove-NerdioManager.ps1 -SubscriptionId <sub> -ResourceGroupName <rg> -DiscoverOnly
    ./Remove-NerdioManager.ps1 -SubscriptionId <sub> -ResourceGroupName <rg> -Purge -Force `
        -InventoryPath ~/clouddrive/NMM-Offboarding/NMM-Offboard-<stamp>-inventory.json
    Unattended removal of exactly the items in an inventory someone has checked.

.EXAMPLE
    az login --tenant <customerTenantId>
    ./Remove-NerdioManager.ps1 -CustomerTenantCleanup
    Remove the NMM app registration from a customer tenant (you select it from a list).

.NOTES
    Source KBs: nmmhelp 26125623595149 (Remove NMM), nmehelp 26124394362381 (locks, "nmw-app-",
    "nerdio-nmw"), nmmhelp 26125597704205 (default resources), nmmhelp 26125608873229 (permissions),
    nmmhelp 26125607503117 (move subscription / pre-steps), Microsoft Learn "Azure Resource Manager
    resource group and resource deletion".
    Required rights: Owner (or Contributor + User Access Administrator) on the NMM subscription;
    Global Administrator, or Privileged Role Administrator + Application/Cloud Application
    Administrator, in Entra ID.
    Exit codes: 0 = success, 1 = one or more steps failed, 2 = aborted before removal (including at approval).
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium', DefaultParameterSetName = 'Msp')]
param(
    [Parameter(ParameterSetName = 'Msp')]
    [ValidatePattern('^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string]$SubscriptionId,

    [Parameter(ParameterSetName = 'Msp')]
    [ValidateNotNullOrEmpty()]
    [string]$ResourceGroupName,

    [Parameter(ParameterSetName = 'Msp')]
    [ValidatePattern('^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string[]]$AppId,

    [Parameter(ParameterSetName = 'Msp')]
    [ValidatePattern('^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/.+')]
    [string[]]$IncludeResourceId,

    [Parameter(ParameterSetName = 'Msp')]
    [switch]$DeleteEntireResourceGroup,

    [Parameter(ParameterSetName = 'Msp')]
    [switch]$KeepResourceGroup,

    [Parameter(ParameterSetName = 'Msp')]
    [switch]$SkipAvdAdvisory,

    [Parameter(ParameterSetName = 'Customer', Mandatory = $true)]
    [switch]$CustomerTenantCleanup,

    [Parameter(ParameterSetName = 'Customer')]
    [ValidatePattern('^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string[]]$CustomerAppId,

    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$InventoryPath,

    [switch]$DiscoverOnly,
    [switch]$Purge,
    [switch]$Force,
    [string]$LogDirectory
)

#region ---------------------------------------------------------------- Initialisation
Set-StrictMode -Version 1.0
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

if ($DeleteEntireResourceGroup -and $KeepResourceGroup) {
    throw '-DeleteEntireResourceGroup and -KeepResourceGroup cannot be used together.'
}
if ($Force -and -not $InventoryPath -and -not $DiscoverOnly -and -not $WhatIfPreference) {
    throw '-Force needs -InventoryPath: a plan someone has already checked (the approved.json from an interactive run, or an inventory.json from -DiscoverOnly). Unattended runs never remove anything nobody has looked at.'
}

$script:Cmdlet       = $PSCmdlet
$script:Results      = [System.Collections.Generic.List[object]]::new()
$script:FailCount    = 0
$script:RunStamp     = Get-Date -Format 'yyyyMMdd-HHmmss'
$script:Interactive  = (-not $Force) -and [Environment]::UserInteractive
$script:Mode         = if ($CustomerTenantCleanup) { 'CustomerTenant' } else { 'MSP' }
$script:CallerObjectId = $null
$script:RemovedLocks = [System.Collections.Generic.List[object]]::new()
$script:RgDeleteAttempted = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

if (-not $LogDirectory) {
    $cloudDrive   = Join-Path $HOME 'clouddrive'
    $LogDirectory = if (Test-Path -LiteralPath $cloudDrive) { Join-Path $cloudDrive 'NMM-Offboarding' } else { Join-Path $HOME 'NMM-Offboarding' }
}
$null = [System.IO.Directory]::CreateDirectory($LogDirectory)
$script:LogFile        = Join-Path $LogDirectory "NMM-Offboard-$($script:RunStamp).log"
$script:CsvFile        = Join-Path $LogDirectory "NMM-Offboard-$($script:RunStamp)-results.csv"
$script:InventoryFile  = Join-Path $LogDirectory "NMM-Offboard-$($script:RunStamp)-inventory.json"
$script:TranscriptFile = Join-Path $LogDirectory "NMM-Offboard-$($script:RunStamp)-transcript.txt"
$script:ApprovedFile   = Join-Path $LogDirectory "NMM-Offboard-$($script:RunStamp)-approved.json"

# Name test for "this resource is NMM's". Type alone is not enough: the NMM RG may hold other workloads.
$script:NmmNamePattern = '(?i)nmw|nerdio'

# Approved plan (-InventoryPath): the run acts only on items in it
$script:ApprovedInventory = $null
if ($InventoryPath) {
    try { $script:ApprovedInventory = Get-Content -LiteralPath $InventoryPath -Raw | ConvertFrom-Json -Depth 100 }
    catch { throw "Could not read -InventoryPath '$InventoryPath': $($_.Exception.Message)" }
    if ([string]$script:ApprovedInventory.Mode -ne $script:Mode) {
        throw "-InventoryPath was written in '$($script:ApprovedInventory.Mode)' mode; this run is '$($script:Mode)' mode."
    }
}
# Resources treated as NMM's despite their name: -IncludeResourceId plus resources in the approved plan
$script:IncludeIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($id in @($IncludeResourceId)) { if ($id) { $null = $script:IncludeIds.Add([string]$id) } }
# App IDs in the approved plan count as explicitly selected
$script:ApprovedAppIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
if ($script:ApprovedInventory) {
    foreach ($t in @($script:ApprovedInventory.DeleteTargets)) { if ($t -and $t.Id) { $null = $script:IncludeIds.Add([string]$t.Id) } }
    foreach ($a in @($script:ApprovedInventory.AppRegistrations) + @($script:ApprovedInventory.ServicePrincipals)) {
        if ($a -and $a.AppId) { $null = $script:ApprovedAppIds.Add([string]$a.AppId) }
    }
}

# Azure built-in role definition GUIDs, used for readable log lines
$script:KnownRoleIds = @{
    '8e3af657-a8ff-443c-a75c-2fe8c4bcb635' = 'Owner'
    'b24988ac-6180-42a0-ab88-20f7382dd24c' = 'Contributor'
    'acdd72a7-3385-48ef-bd42-f606fba81ae7' = 'Reader'
    '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9' = 'User Access Administrator'
}

# Resource types NMM creates, with the order they are deleted in (lower = earlier).
# Ordering follows KB step 3 (runbook -> automation account -> key vault -> other resources),
# adjusted only where Azure dependencies require it (private endpoints first, sites before plans,
# alert rules before App Insights, Communication Services before Email Services, DBs before server).
$script:KnownTypeOrder = @{
    'microsoft.network/privateendpoints'                 = 10
    'microsoft.automation/automationaccounts/runbooks'   = 15
    'microsoft.automation/automationaccounts'            = 20
    'microsoft.keyvault/vaults'                          = 30
    'microsoft.web/sites'                                = 40
    'microsoft.web/certificates'                         = 46
    'microsoft.web/serverfarms'                          = 48
    'microsoft.alertsmanagement/smartdetectoralertrules' = 50
    'microsoft.insights/metricalerts'                    = 50
    'microsoft.insights/scheduledqueryrules'             = 50
    'microsoft.insights/activitylogalerts'               = 50
    'microsoft.insights/actiongroups'                    = 55
    'microsoft.insights/components'                      = 60
    'microsoft.communication/communicationservices'      = 70
    'microsoft.communication/emailservices/domains'      = 75
    'microsoft.communication/emailservices'              = 78
    'microsoft.sql/servers/databases'                    = 80
    'microsoft.sql/servers'                              = 85
    'microsoft.storage/storageaccounts'                  = 90
    'microsoft.operationsmanagement/solutions'           = 94
    'microsoft.operationalinsights/workspaces'           = 95
    'microsoft.managedidentity/userassignedidentities'   = 98
}
$script:ProtectedTypePattern = '^microsoft\.(compute|desktopvirtualization|recoveryservices|dataprotection|netapp)/'
$script:NetworkTypePattern   = '^microsoft\.network/'
$script:ManagedAppType       = 'microsoft.solutions/applications'
#endregion

#region ---------------------------------------------------------------- Logging helpers
function Write-Log {
    param(
        [Parameter(Mandatory, Position = 0)]
        [ValidateSet('INFO', 'STEP', 'OK', 'WARN', 'FAIL', 'SKIP', 'WHATIF')]
        [string]$Level,
        [Parameter(Mandatory, Position = 1)]
        [AllowEmptyString()]
        [string]$Message
    )
    $line = '{0} [{1,-6}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    [System.IO.File]::AppendAllText($script:LogFile, $line + [Environment]::NewLine)
    $color = switch ($Level) {
        'STEP'   { 'Cyan' }
        'OK'     { 'Green' }
        'WARN'   { 'Yellow' }
        'FAIL'   { 'Red' }
        'SKIP'   { 'DarkGray' }
        'WHATIF' { 'Magenta' }
        default  { 'Gray' }
    }
    Write-Host $line -ForegroundColor $color
}

function Write-Phase {
    param([Parameter(Mandatory)][string]$Title)
    Write-Log STEP ''
    Write-Log STEP ('=' * 90)
    Write-Log STEP $Title
    Write-Log STEP ('=' * 90)
}

function Add-Result {
    param(
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string]$Action,
        [Parameter(Mandatory)][ValidateSet('OK', 'ALREADY_ABSENT', 'FAIL', 'WARN', 'SKIP', 'WHATIF', 'PASS')][string]$Result,
        [string]$Detail = ''
    )
    $script:Results.Add([pscustomobject]@{
        Timestamp = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
        Phase     = $Phase
        Target    = $Target
        Action    = $Action
        Result    = $Result
        Detail    = $Detail
    })
    if ($Result -eq 'FAIL') { $script:FailCount++ }
}
#endregion

#region ---------------------------------------------------------------- az CLI helpers
function Invoke-Az {
    <# Runs az with the given arguments. Never throws. Returns Success/Data/Raw/Error. #>
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$NoJson
    )
    $ErrorActionPreference = 'Continue'
    $argList = [System.Collections.Generic.List[string]]::new()
    foreach ($a in $Arguments) { $argList.Add([string]$a) }
    $argList.Add('--only-show-errors')
    if (-not $NoJson) { $argList.Add('--output'); $argList.Add('json') }
    $argArray = $argList.ToArray()

    $raw  = & az @argArray 2>&1
    $exit = $LASTEXITCODE

    $errLines = [System.Collections.Generic.List[string]]::new()
    $outLines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @($raw)) {
        if ($line -is [System.Management.Automation.ErrorRecord]) { $errLines.Add($line.ToString()) }
        elseif ($null -ne $line) { $outLines.Add([string]$line) }
    }
    $text = ($outLines -join "`n").Trim()
    $data = $null
    if (-not $NoJson -and $exit -eq 0 -and $text) {
        try { $data = $text | ConvertFrom-Json -Depth 100 }
        catch { $errLines.Add("Could not parse az JSON output: $($_.Exception.Message)") }
    }
    [pscustomobject]@{
        Success  = ($exit -eq 0)
        ExitCode = $exit
        Data     = $data
        Raw      = $text
        Error    = ((($errLines -join ' ') -replace '\s+', ' ').Trim())
    }
}

function Test-NotFound {
    param([string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { return $false }
    # Never treat permission problems or a wrong subscription as "already gone"
    if ($Message -match '(?i)AuthorizationFailed|Forbidden|InsufficientPrivileges|Authorization_RequestDenied|SubscriptionNotFound|InvalidSubscriptionId') { return $false }
    # Covers ResourceNotFound, ResourceGroupNotFound, ParentResourceNotFound, RoleAssignmentNotFound,
    # LockNotFound, DeletedVaultNotFound, Request_ResourceNotFound (Graph), and plain 404 text
    return ($Message -match '(?i)NotFound|Not Found|was not found|could not be found|does not exist|\b404\b')
}

function Test-Transient {
    param([string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { return $false }
    return ($Message -match '(?i)\bConflict\b|\b409\b|\b429\b|TooManyRequests|InternalServerError|\b50[0234]\b|ServiceUnavailable|GatewayTimeout|timed out|AnotherOperationInProgress|another operation|OperationNotAllowed.*in progress|RetryableError|Please retry|try again')
}

function Invoke-RemovalStep {
    <#
      Runs one destructive az call with WhatIf support, retries on transient errors, treats
      "not found" as already removed, and logs the outcome. Returns $true when the target is gone
      (or would be, under -WhatIf).
    #>
    param(
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string]$Action,
        [Parameter(Mandatory)][string[]]$AzArguments,
        [int]$MaxAttempts = 3,
        [switch]$NonCritical,
        # For purge steps: "not found" means nothing was purged, so it must not count as success
        [switch]$NotFoundIsFailure
    )
    if (-not $script:Cmdlet.ShouldProcess($Target, $Action)) {
        if ($WhatIfPreference) {
            Write-Log WHATIF "$Action :: $Target"
            Add-Result -Phase $Phase -Target $Target -Action $Action -Result 'WHATIF'
            return $true
        }
        # Answered No at a -Confirm prompt: nothing was done
        Write-Log SKIP "$Action :: $Target - declined at the -Confirm prompt"
        Add-Result -Phase $Phase -Target $Target -Action $Action -Result 'SKIP' -Detail 'Declined at -Confirm prompt'
        return $false
    }
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        Write-Log INFO "$Action :: $Target (attempt $attempt of $MaxAttempts)"
        $r = Invoke-Az -Arguments $AzArguments -NoJson
        if ($r.Success) {
            Write-Log OK "$Action :: $Target"
            Add-Result -Phase $Phase -Target $Target -Action $Action -Result 'OK'
            return $true
        }
        if (-not $NotFoundIsFailure -and (Test-NotFound $r.Error)) {
            Write-Log OK "$Action :: $Target - already absent"
            Add-Result -Phase $Phase -Target $Target -Action $Action -Result 'ALREADY_ABSENT' -Detail $r.Error
            return $true
        }
        if ($attempt -lt $MaxAttempts -and (Test-Transient $r.Error)) {
            $wait = 30 * $attempt
            Write-Log WARN "Transient error, retrying in $wait s: $($r.Error)"
            Start-Sleep -Seconds $wait
            continue
        }
        if ($NonCritical) {
            Write-Log WARN "$Action :: $Target :: $($r.Error)"
            Add-Result -Phase $Phase -Target $Target -Action $Action -Result 'WARN' -Detail $r.Error
        }
        else {
            Write-Log FAIL "$Action :: $Target :: $($r.Error)"
            Add-Result -Phase $Phase -Target $Target -Action $Action -Result 'FAIL' -Detail $r.Error
        }
        return $false
    }
    return $false
}

function Wait-ForAzObject {
    <# Polls a read-only az call until it succeeds. $true = found, $false = still not found at the deadline, $null = other error. #>
    param(
        [Parameter(Mandatory)][string[]]$AzArguments,
        [Parameter(Mandatory)][string]$What,
        [int]$TimeoutSeconds = 180,
        [int]$IntervalSeconds = 15
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        $r = Invoke-Az -Arguments $AzArguments
        if ($r.Success) { return $true }
        if (-not (Test-NotFound $r.Error)) { Write-Log WARN "Could not check $What : $($r.Error)"; return $null }
        if ((Get-Date) -ge $deadline) { return $false }
        Write-Log INFO "Waiting for $What (next check in $IntervalSeconds s)..."
        Start-Sleep -Seconds $IntervalSeconds
    }
}

function Invoke-SoftDeletePurge {
    <#
      Purges a soft-deleted object only after seeing it in the soft-deleted list. Never reports success
      for an object it did not find: if the object is still live it is a FAIL; if it is neither live nor
      soft-deleted it was already purged (ALREADY_ABSENT).
    #>
    param(
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string]$Action,
        [Parameter(Mandatory)][string[]]$ShowDeletedArgs,
        [Parameter(Mandatory)][string[]]$ShowLiveArgs,
        [Parameter(Mandatory)][string[]]$PurgeArgs,
        [int]$TimeoutSeconds = 180,
        [switch]$NonCritical
    )
    if ($WhatIfPreference) { $null = Invoke-RemovalStep -Phase $Phase -Target $Target -Action $Action -AzArguments $PurgeArgs; return }
    $inBin = Wait-ForAzObject -AzArguments $ShowDeletedArgs -What "$Target to appear in the soft-deleted list" -TimeoutSeconds $TimeoutSeconds
    if ($inBin -eq $true) {
        $null = Invoke-RemovalStep -Phase $Phase -Target $Target -Action $Action -AzArguments $PurgeArgs -NotFoundIsFailure -NonCritical:$NonCritical
        return
    }
    $live = Invoke-Az -Arguments $ShowLiveArgs
    if ($live.Success) {
        Write-Log FAIL "$Action :: $Target - still exists (it was not deleted), so it can't be purged"
        Add-Result -Phase $Phase -Target $Target -Action $Action -Result 'FAIL' -Detail 'Still exists; not deleted'
    }
    elseif ($null -eq $inBin -or -not (Test-NotFound $live.Error)) {
        Write-Log WARN "$Action :: $Target - state could not be determined; check it manually"
        Add-Result -Phase $Phase -Target $Target -Action $Action -Result 'WARN' -Detail 'Could not determine soft-delete state'
    }
    else {
        Write-Log OK "$Action :: $Target - not live and not in the soft-deleted list (already purged)"
        Add-Result -Phase $Phase -Target $Target -Action $Action -Result 'ALREADY_ABSENT' -Detail 'Not in soft-deleted list'
    }
}

function Get-GraphCollection {
    <# GET a Microsoft Graph collection through az rest, following @odata.nextLink. Throws on error. #>
    param([Parameter(Mandatory)][string]$Url)
    $items = [System.Collections.Generic.List[object]]::new()
    $next  = $Url
    while ($next) {
        $r = Invoke-Az -Arguments @('rest', '--method', 'get', '--url', $next)
        if (-not $r.Success) { throw "Graph GET failed [$next]: $($r.Error)" }
        foreach ($v in @($r.Data.value)) { if ($null -ne $v) { $items.Add($v) } }
        $next = $r.Data.'@odata.nextLink'
    }
    return $items.ToArray()
}

function Invoke-ArgQuery {
    <# Azure Resource Graph query through az rest (no resource-graph extension needed). Pages with $skipToken. #>
    param(
        [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][string[]]$Subscriptions
    )
    $rows = [System.Collections.Generic.List[object]]::new()
    $url  = $script:ArmBase + '/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01'
    for ($i = 0; $i -lt $Subscriptions.Count; $i += 1000) {
        $chunk     = @($Subscriptions[$i..([Math]::Min($i + 999, $Subscriptions.Count - 1))])
        $skipToken = $null
        do {
            $options = @{ '$top' = 1000 }
            if ($skipToken) { $options['$skipToken'] = $skipToken }
            $body    = @{ subscriptions = $chunk; query = $Query; options = $options } | ConvertTo-Json -Depth 10 -Compress
            $tmpFile = [System.IO.Path]::GetTempFileName()
            try {
                [System.IO.File]::WriteAllText($tmpFile, $body)
                $r = Invoke-Az -Arguments @('rest', '--method', 'post', '--url', $url, '--body', "@$tmpFile")
            }
            finally { [System.IO.File]::Delete($tmpFile) }
            if (-not $r.Success) { throw "Resource Graph query failed: $($r.Error)" }
            foreach ($row in @($r.Data.data)) { if ($null -ne $row) { $rows.Add($row) } }
            $skipToken = $r.Data.'$skipToken'
        } while ($skipToken)
    }
    return $rows.ToArray()
}

function Get-RoleName {
    param([string]$RoleDefinitionId, [string]$Fallback)
    if ($Fallback) { return $Fallback }
    $guid = ($RoleDefinitionId -split '/')[-1]
    if ($script:KnownRoleIds.ContainsKey($guid)) { return $script:KnownRoleIds[$guid] }
    return $guid
}

$script:DirRoleNameCache = @{}
function Get-DirectoryRoleName {
    param([string]$RoleDefinitionId)
    if ($script:DirRoleNameCache.ContainsKey($RoleDefinitionId)) { return $script:DirRoleNameCache[$RoleDefinitionId] }
    $r = Invoke-Az -Arguments @('rest', '--method', 'get', '--url', ($script:GraphBase + '/roleManagement/directory/roleDefinitions/' + $RoleDefinitionId))
    $name = if ($r.Success -and $r.Data.displayName) { [string]$r.Data.displayName } else { $RoleDefinitionId }
    $script:DirRoleNameCache[$RoleDefinitionId] = $name
    return $name
}

function Read-Selection {
    <# Asks the user to pick items by number. Returns the selected indexes. #>
    param([Parameter(Mandatory)][string]$Prompt, [Parameter(Mandatory)][int]$Count)
    $answer = Read-Host $Prompt
    $picked = [System.Collections.Generic.List[int]]::new()
    foreach ($token in ($answer -split '[,\s]+' | Where-Object { $_ })) {
        $n = 0
        if ([int]::TryParse($token, [ref]$n) -and $n -ge 1 -and $n -le $Count -and -not $picked.Contains($n - 1)) { $picked.Add($n - 1) }
        else { Write-Log WARN "Ignored invalid selection '$token'." }
    }
    return $picked.ToArray()
}
#endregion

#region ---------------------------------------------------------------- Pre-flight
function Initialize-AzContext {
    Write-Phase 'PRE-FLIGHT: Azure CLI, sign-in, cloud endpoints, caller permissions'

    if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw 'Azure CLI (az) not found. Run this in Azure Cloud Shell (PowerShell).' }
    if ($IsWindows) { Write-Log WARN 'Running on Windows. az.cmd can mangle arguments that contain & or %. Azure Cloud Shell (PowerShell) is the supported host.' }

    $ver = Invoke-Az -Arguments @('version')
    if ($ver.Success -and $ver.Data.'azure-cli') {
        $cliVersion = [version]$ver.Data.'azure-cli'
        Write-Log INFO "Azure CLI version $cliVersion"
        if ($cliVersion -lt [version]'2.50.0') { throw "Azure CLI $cliVersion is too old. Need 2.50.0 or later (az upgrade)." }
    }
    else { Write-Log WARN "Could not read the Azure CLI version: $($ver.Error)" }

    $acct = Invoke-Az -Arguments @('account', 'show')
    if (-not $acct.Success) { throw "Not signed in to Azure CLI. Run 'az login' first. $($acct.Error)" }
    $script:TenantId          = [string]$acct.Data.tenantId
    $script:CurrentSubId      = [string]$acct.Data.id
    $script:CallerName        = [string]$acct.Data.user.name
    $script:CallerType        = [string]$acct.Data.user.type
    Write-Log INFO "Signed in as $($script:CallerName) ($($script:CallerType)) in tenant $($script:TenantId)"

    $cloud = Invoke-Az -Arguments @('cloud', 'show')
    if (-not $cloud.Success) { throw "az cloud show failed: $($cloud.Error)" }
    $script:CloudName = [string]$cloud.Data.name
    $script:ArmBase   = ([string]$cloud.Data.endpoints.resourceManager).TrimEnd('/')
    $graphRoot        = [string]$cloud.Data.endpoints.microsoftGraphResourceId
    if (-not $graphRoot) { $graphRoot = 'https://graph.microsoft.com/' }
    $script:GraphBase = $graphRoot.TrimEnd('/') + '/v1.0'
    Write-Log INFO "Cloud: $($script:CloudName) | ARM: $($script:ArmBase) | Graph: $($script:GraphBase)"

    $subs = Invoke-Az -Arguments @('account', 'list', '--all')
    if (-not $subs.Success) { throw "az account list failed: $($subs.Error)" }
    $script:TenantSubs = @($subs.Data | Where-Object { $_.tenantId -eq $script:TenantId -and $_.state -eq 'Enabled' })
    Write-Log INFO "Enabled subscriptions visible in this tenant: $($script:TenantSubs.Count)"
    if ($script:TenantSubs.Count -eq 0) { throw 'No enabled subscriptions visible in the signed-in tenant.' }

    # Caller permissions: warnings only (PIM or group-based access can't always be seen from here)
    if ($script:CallerType -eq 'user') {
        $me = Invoke-Az -Arguments @('ad', 'signed-in-user', 'show')
        if ($me.Success) {
            $script:CallerObjectId = [string]$me.Data.id
            try {
                $dirRoles = @(Get-GraphCollection -Url ($script:GraphBase + '/me/memberOf/microsoft.graph.directoryRole') | ForEach-Object { [string]$_.displayName })
                Write-Log INFO ("Active Entra roles: " + $(if ($dirRoles.Count) { $dirRoles -join ', ' } else { '(none active)' }))
                $hasGa      = $dirRoles -contains 'Global Administrator'
                $hasPra     = $dirRoles -contains 'Privileged Role Administrator'
                $hasAppAdm  = ($dirRoles -contains 'Application Administrator') -or ($dirRoles -contains 'Cloud Application Administrator')
                if (-not ($hasGa -or ($hasPra -and $hasAppAdm))) {
                    Write-Log WARN 'Caller does not show Global Administrator (or Privileged Role Administrator + Application Administrator) as active. Entra steps may fail. Activate PIM roles first if you use PIM.'
                }
            }
            catch { Write-Log WARN "Could not read Entra role membership: $($_.Exception.Message)" }
        }
        else { Write-Log WARN "Could not resolve signed-in user: $($me.Error)" }
    }
    else { Write-Log WARN 'Signed in as a service principal. Entra role checks are skipped.' }
}

function Test-CallerRbac {
    param([Parameter(Mandatory)][string]$SubId)
    if (-not $script:CallerObjectId) { return }
    $ra = Invoke-Az -Arguments @('role', 'assignment', 'list', '--assignee', $script:CallerObjectId, '--include-inherited', '--include-groups', '--scope', "/subscriptions/$SubId")
    if (-not $ra.Success) { Write-Log WARN "Could not read caller role assignments on $SubId : $($ra.Error)"; return }
    $roles = @($ra.Data | ForEach-Object { [string]$_.roleDefinitionName } | Sort-Object -Unique)
    Write-Log INFO ("Caller Azure roles on subscription $SubId : " + $(if ($roles.Count) { $roles -join ', ' } else { '(none found)' }))
    $canDelete = ($roles -contains 'Owner') -or ($roles -contains 'Contributor')
    $canRbac   = ($roles -contains 'Owner') -or ($roles -contains 'User Access Administrator') -or ($roles -contains 'Role Based Access Control Administrator')
    if (-not ($canDelete -and $canRbac)) {
        Write-Log WARN "Caller may lack Owner (or Contributor + User Access Administrator) on $SubId. Resource or role-assignment deletion may fail."
    }
}
#endregion

#region ---------------------------------------------------------------- Shared identity discovery
function Get-ServicePrincipalsForApp {
    param([Parameter(Mandatory)][string]$ApplicationId)
    $r = Invoke-Az -Arguments @('ad', 'sp', 'list', '--filter', "appId eq '$ApplicationId'")
    if (-not $r.Success) { Write-Log WARN "Service principal lookup failed for appId $ApplicationId : $($r.Error)"; return }
    return @($r.Data | Where-Object { $null -ne $_ })
}

function Get-DirectoryRoleAssignments {
    param([Parameter(Mandatory)][string]$PrincipalId, [string]$Label)
    $out = [System.Collections.Generic.List[object]]::new()
    try {
        $items = Get-GraphCollection -Url ($script:GraphBase + "/roleManagement/directory/roleAssignments?`$filter=principalId eq '$PrincipalId'")
        foreach ($a in $items) {
            $out.Add([pscustomobject]@{
                Id             = [string]$a.id
                PrincipalId    = $PrincipalId
                PrincipalLabel = $Label
                RoleName       = (Get-DirectoryRoleName -RoleDefinitionId ([string]$a.roleDefinitionId))
                Scope          = [string]$a.directoryScopeId
            })
        }
    }
    catch { Write-Log WARN "Directory role lookup failed for $Label ($PrincipalId): $($_.Exception.Message)" }
    return $out.ToArray()
}

function Get-RbacAssignments {
    <# All Azure RBAC assignments, in every given subscription, held by any of the principal IDs. #>
    param([string[]]$PrincipalIds, [hashtable]$Labels, [string[]]$SubIds)
    $out = [System.Collections.Generic.List[object]]::new()
    if (-not $PrincipalIds -or $PrincipalIds.Count -eq 0) { return $out.ToArray() }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($s in $SubIds) {
        $r = Invoke-Az -Arguments @('role', 'assignment', 'list', '--all', '--subscription', $s, '--fill-principal-name', 'false')
        if (-not $r.Success) { Write-Log WARN "Could not list role assignments in subscription $s : $($r.Error)"; continue }
        foreach ($ra in @($r.Data)) {
            if ($null -eq $ra) { continue }
            if (($PrincipalIds -contains [string]$ra.principalId) -and $seen.Add([string]$ra.id)) {
                $out.Add([pscustomobject]@{
                    Id             = [string]$ra.id
                    PrincipalId    = [string]$ra.principalId
                    PrincipalLabel = [string]$Labels[[string]$ra.principalId]
                    RoleName       = (Get-RoleName -RoleDefinitionId ([string]$ra.roleDefinitionId) -Fallback ([string]$ra.roleDefinitionName))
                    Scope          = [string]$ra.scope
                })
            }
        }
    }
    return $out.ToArray()
}

function Get-AllAppRegistrations {
    Write-Log INFO 'Listing app registrations in the tenant (can take a minute in large tenants)...'
    $r = Invoke-Az -Arguments @('ad', 'app', 'list', '--all', '--query', '[].{id:id,appId:appId,displayName:displayName,created:createdDateTime,web:web.redirectUris,spa:spa.redirectUris,pub:publicClient.redirectUris}')
    if (-not $r.Success) { throw "az ad app list failed: $($r.Error)" }
    return @($r.Data | Where-Object { $null -ne $_ })
}
#endregion

#region ---------------------------------------------------------------- MSP discovery
function Find-NmmInstallation {
    Write-Phase 'DISCOVERY 1/6: Locate the Nerdio Manager installation (App Service "nmw-app-*" + Nerdio managed application)'

    $subIds = if ($SubscriptionId) {
        if (-not ($script:TenantSubs.id -contains $SubscriptionId)) { throw "Subscription $SubscriptionId is not an enabled subscription in tenant $($script:TenantId)." }
        @($SubscriptionId)
    } else { @($script:TenantSubs | ForEach-Object { [string]$_.id }) }

    $qWeb = @'
resources
| where type =~ 'microsoft.web/sites'
| where name startswith 'nmw-app'
| project id, name, resourceGroup, subscriptionId, location, kind
'@
    $qMa = @'
resources
| where type =~ 'microsoft.solutions/applications'
| extend publisher = tostring(plan.publisher), product = tostring(plan.product)
| where publisher =~ 'nerdio' or name contains 'nerdio'
| project id, name, resourceGroup, subscriptionId, publisher, product, managedResourceGroupId = tostring(properties.managedResourceGroupId)
'@
    $webApps     = @(Invoke-ArgQuery -Query $qWeb -Subscriptions $subIds)
    $managedApps = @(Invoke-ArgQuery -Query $qMa  -Subscriptions $subIds)
    Write-Log INFO "Found $($webApps.Count) App Service(s) named nmw-app-* and $($managedApps.Count) Nerdio managed application(s)."
    foreach ($w in $webApps)     { Write-Log INFO "  App Service : $($w.name) | RG $($w.resourceGroup) | sub $($w.subscriptionId)" }
    foreach ($m in $managedApps) { Write-Log INFO "  Managed app : $($m.name) | RG $($m.resourceGroup) | plan $($m.publisher)/$($m.product) | managed RG $($m.managedResourceGroupId)" }

    # Group into installation candidates keyed by subscription + RG
    $candidates = [System.Collections.Generic.List[object]]::new()
    if ($ResourceGroupName) {
        $sub = if ($SubscriptionId) { $SubscriptionId } else { $script:CurrentSubId }
        $g = Invoke-Az -Arguments @('group', 'show', '--name', $ResourceGroupName, '--subscription', $sub)
        if (-not $g.Success) { throw "Resource group '$ResourceGroupName' not found in subscription $sub : $($g.Error)" }
        $candidates.Add([pscustomobject]@{
            SubscriptionId = $sub
            ResourceGroup  = [string]$g.Data.name
            WebApps        = @($webApps | Where-Object { $_.subscriptionId -eq $sub -and $_.resourceGroup -eq $ResourceGroupName })
            ManagedApps    = @()
        })
    }
    else {
        foreach ($grp in @($webApps | Group-Object -Property { "$($_.subscriptionId)|$($_.resourceGroup)".ToLowerInvariant() })) {
            $first = $grp.Group[0]
            $candidates.Add([pscustomobject]@{
                SubscriptionId = [string]$first.subscriptionId
                ResourceGroup  = [string]$first.resourceGroup
                WebApps        = @($grp.Group)
                ManagedApps    = @()
            })
        }
    }

    # Attach managed apps: same RG as the install, or the install RG is the managed app's managed RG
    foreach ($m in $managedApps) {
        $mrgName  = if ($m.managedResourceGroupId) { ([string]$m.managedResourceGroupId -split '/')[-1] } else { '' }
        $attached = $false
        foreach ($c in $candidates) {
            if ($c.SubscriptionId -eq $m.subscriptionId -and ($c.ResourceGroup -eq $m.resourceGroup -or ($mrgName -and $c.ResourceGroup -eq $mrgName))) {
                $c.ManagedApps = @($c.ManagedApps) + $m
                $attached = $true
            }
        }
        if (-not $attached -and $ResourceGroupName) {
            Write-Log WARN "Managed application $($m.name) (RG $($m.resourceGroup)) is not in -ResourceGroupName '$ResourceGroupName' and will NOT be deleted (KB step 1). Re-run without -ResourceGroupName, or delete it in the portal."
        }
        if (-not $attached -and -not $ResourceGroupName) {
            # Single install in the same subscription: the managed app belongs to it
            $sameSub = @($candidates | Where-Object { $_.SubscriptionId -eq $m.subscriptionId })
            if ($sameSub.Count -eq 1 -and $candidates.Count -eq 1) {
                $sameSub[0].ManagedApps = @($sameSub[0].ManagedApps) + $m
            }
            else {
                $candidates.Add([pscustomobject]@{
                    SubscriptionId = [string]$m.subscriptionId
                    ResourceGroup  = [string]$m.resourceGroup
                    WebApps        = @()
                    ManagedApps    = @($m)
                })
            }
        }
    }

    # Approved plan: use the installation it was approved for, and nothing else
    if ($script:ApprovedInventory -and $script:ApprovedInventory.Installation -and $candidates.Count -gt 0) {
        $ai    = $script:ApprovedInventory.Installation
        $match = @($candidates | Where-Object { $_.SubscriptionId -eq [string]$ai.SubscriptionId -and $_.ResourceGroup -eq [string]$ai.ResourceGroup })
        if ($match.Count -eq 0) {
            throw [System.OperationCanceledException]::new("The installation in -InventoryPath (sub $($ai.SubscriptionId), RG $($ai.ResourceGroup)) was not found. Nothing will be removed.")
        }
        return $match[0]
    }

    if ($candidates.Count -eq 0) {
        Write-Log WARN 'No Nerdio Manager installation found (no nmw-app-* App Service and no Nerdio managed application).'
        Write-Log WARN 'Continuing in identity-only mode: app registrations matched by -AppId or by name (with your confirmation).'
        return $null
    }
    if ($candidates.Count -eq 1) { return $candidates[0] }

    Write-Log WARN "Found $($candidates.Count) possible Nerdio Manager installations:"
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $c = $candidates[$i]
        Write-Log WARN ("  [{0}] sub {1} | RG {2} | App Services: {3} | managed apps: {4}" -f ($i + 1), $c.SubscriptionId, $c.ResourceGroup, (@($c.WebApps.name) -join ', '), (@($c.ManagedApps.name) -join ', '))
    }
    if (-not $script:Interactive) {
        throw [System.OperationCanceledException]::new('More than one installation found. Re-run with -SubscriptionId and -ResourceGroupName to choose one.')
    }
    $pick = @(Read-Selection -Prompt 'Enter the number of the installation to remove' -Count $candidates.Count)
    if ($pick.Count -ne 1) { throw [System.OperationCanceledException]::new('Exactly one installation must be selected.') }
    return $candidates[$pick[0]]
}

function Get-ResourceCategory {
    <# Classifies one resource inside the primary NMM resource group. #>
    param([Parameter(Mandatory)]$Resource)
    $type = ([string]$Resource.type).ToLowerInvariant()
    if ($type -eq $script:ManagedAppType) { return 'ManagedApp' }
    if ($type -match $script:ProtectedTypePattern) { return 'Protected' }
    if ($type -eq 'microsoft.sql/servers/databases' -and ([string]$Resource.name) -like '*/master') { return 'Child' }
    if ($type -eq 'microsoft.storage/storageaccounts' -and ([string]$Resource.name) -notmatch '(?i)nmw') {
        # Not NMM-named: if it holds Azure Files shares it may be FSLogix profile storage. Never auto-delete it.
        $saSub  = ([string]$Resource.id -split '/')[2]
        $shares = Invoke-Az -Arguments @('storage', 'share-rm', 'list', '--storage-account', [string]$Resource.name, '--resource-group', [string]$Resource.resourceGroup, '--subscription', $saSub)
        if (-not $shares.Success -or @($shares.Data | Where-Object { $_ }).Count -gt 0) { return 'Review' }
    }
    if ($script:KnownTypeOrder.ContainsKey($type)) {
        # A type NMM creates is not proof NMM created it: require NMM naming, or an explicit include
        if (([string]$Resource.name -match $script:NmmNamePattern) -or $script:IncludeIds.Contains([string]$Resource.id)) { return 'Known' }
        return 'Unmatched'
    }
    if (($type -split '/').Count -gt 2) { return 'Child' }
    if ($type -eq 'microsoft.network/networkinterfaces') {
        $nic = Invoke-Az -Arguments @('resource', 'show', '--ids', [string]$Resource.id)
        if ($nic.Success -and $nic.Data.properties.privateEndpoint.id) { return 'Child' }
    }
    if ($type -match $script:NetworkTypePattern) { return 'Network' }
    return 'Unclassified'
}

function Get-MspInventory {
    $inv = [ordered]@{
        Mode               = 'MSP'
        GeneratedUtc       = (Get-Date).ToUniversalTime().ToString('o')
        TenantId           = $script:TenantId
        Caller             = $script:CallerName
        Cloud              = $script:CloudName
        Installation       = $null
        ResourceGroups     = @()
        WebApps            = @()
        HostNames          = @()
        ManagedApps        = @()
        Resources          = @()
        PrimaryRgDeletable = $false
        PrimaryRgBlockers  = @()
        DeleteTargets      = @()
        UnmatchedResources = @()
        Locks              = @()
        SubscriptionLocks  = @()
        AppRegistrations   = @()
        ServicePrincipals  = @()
        ManagedIdentities  = @()
        DirectoryRoles     = @()
        RbacAssignments    = @()
        KeyVaults          = @()
        AllKeyVaults       = @()
        AvdAdvisory        = @()
    }

    $install = Find-NmmInstallation
    $inv.Installation = $install

    $principalLabels = @{}
    if ($install) {
        Test-CallerRbac -SubId $install.SubscriptionId

        # ---- Resource groups and their roles
        Write-Phase 'DISCOVERY 2/6: Resource groups and resources'
        $rgs = [System.Collections.Generic.List[object]]::new()
        $mrgNames = @($install.ManagedApps | Where-Object { $_.managedResourceGroupId } | ForEach-Object { ([string]$_.managedResourceGroupId -split '/')[-1] })
        $primaryRole = if ($mrgNames -contains $install.ResourceGroup) { 'MRG' } else { 'Primary' }
        $rgs.Add([pscustomobject]@{ SubscriptionId = $install.SubscriptionId; Name = $install.ResourceGroup; Role = $primaryRole; Keep = $false })
        foreach ($m in $install.ManagedApps) {
            if (-not ($rgs | Where-Object { $_.SubscriptionId -eq $m.subscriptionId -and $_.Name -eq $m.resourceGroup })) {
                $rgs.Add([pscustomobject]@{ SubscriptionId = [string]$m.subscriptionId; Name = [string]$m.resourceGroup; Role = 'ManagedAppHost'; Keep = $false })
            }
            if ($m.managedResourceGroupId) {
                $mrgSub  = ([string]$m.managedResourceGroupId -split '/')[2]
                $mrgName = ([string]$m.managedResourceGroupId -split '/')[-1]
                if (-not ($rgs | Where-Object { $_.SubscriptionId -eq $mrgSub -and $_.Name -eq $mrgName })) {
                    $rgs.Add([pscustomobject]@{ SubscriptionId = $mrgSub; Name = $mrgName; Role = 'MRG'; Keep = $false })
                }
            }
        }
        $inv.ResourceGroups = $rgs.ToArray()
        $inv.ManagedApps    = @($install.ManagedApps)
        foreach ($rg in $rgs) { Write-Log INFO "  RG $($rg.Name) | sub $($rg.SubscriptionId) | role $($rg.Role)" }
        if ($primaryRole -eq 'MRG') { Write-Log INFO 'NMM resources sit in the managed resource group; deleting the managed application removes them (KB step 1).' }

        # ---- Resources (authoritative ARM listing, not the Resource Graph cache)
        $resources     = [System.Collections.Generic.List[object]]::new()
        $deleteTargets = [System.Collections.Generic.List[object]]::new()
        foreach ($rg in $rgs) {
            $list = Invoke-Az -Arguments @('resource', 'list', '--resource-group', $rg.Name, '--subscription', $rg.SubscriptionId)
            if (-not $list.Success) {
                if (Test-NotFound $list.Error) { Write-Log INFO "  RG $($rg.Name) does not exist."; continue }
                throw "Could not list resources in $($rg.Name): $($list.Error)"
            }
            foreach ($res in @($list.Data)) {
                if ($null -eq $res) { continue }
                $type = ([string]$res.type).ToLowerInvariant()
                $cat  = switch ($rg.Role) {
                    'MRG'            { 'RemovedWithManagedApp' }
                    'ManagedAppHost' { if ($type -eq $script:ManagedAppType) { 'ManagedApp' } else { 'NotNmm' } }
                    default          { Get-ResourceCategory -Resource $res }
                }
                $principal = if ($res.identity -and $res.identity.principalId) { [string]$res.identity.principalId } else { '' }
                $item = [pscustomobject]@{
                    Id                  = [string]$res.id
                    Name                = [string]$res.name
                    Type                = $type
                    Location            = [string]$res.location
                    ResourceGroup       = $rg.Name
                    SubscriptionId      = $rg.SubscriptionId
                    RgRole              = $rg.Role
                    Category            = $cat
                    Order               = $(if ($script:KnownTypeOrder.ContainsKey($type)) { $script:KnownTypeOrder[$type] } else { 999 })
                    IdentityPrincipalId = $principal
                }
                $resources.Add($item)
            }
        }

        # -ResourceGroupName with customised names: every App Service in that RG is treated as NMM's
        if ($ResourceGroupName -and @($install.WebApps).Count -eq 0) {
            $install.WebApps = @($resources | Where-Object { $_.Type -eq 'microsoft.web/sites' -and $_.RgRole -eq 'Primary' } | ForEach-Object { [pscustomobject]@{ id = $_.Id; name = $_.Name } })
        }
        # The NMM App Service(s) are NMM's whatever their name; any other App Service in the RG is not:
        # keep it, and keep the App Service plans with it
        $nmmSiteIds = @($install.WebApps | ForEach-Object { [string]$_.id })
        foreach ($site in @($resources | Where-Object { $_.Type -eq 'microsoft.web/sites' -and $_.Category -eq 'Unmatched' -and ($nmmSiteIds -contains $_.Id) })) { $site.Category = 'Known' }
        $foreignSites = @($resources | Where-Object { $_.Type -eq 'microsoft.web/sites' -and $_.Category -in @('Known', 'Unmatched') -and -not ($nmmSiteIds -contains $_.Id) })
        foreach ($fs in $foreignSites) { $fs.Category = 'Review' }
        if ($foreignSites.Count -gt 0) {
            foreach ($plan in @($resources | Where-Object { $_.Type -eq 'microsoft.web/serverfarms' -and $_.Category -in @('Known', 'Unmatched') })) { $plan.Category = 'Review' }
        }

        foreach ($item in $resources) {
            Write-Log INFO ("  [{0,-21}] {1} ({2})" -f $item.Category, $item.Name, $item.Type)
            switch ($item.Category) {
                'Known'     { $deleteTargets.Add($item) }
                'Unmatched' { Write-Log WARN "  NMM resource type but no NMM naming; NOT deleted unless you include it: $($item.Name)" }
                'Protected' { Write-Log WARN "  Protected resource in NMM RG (never deleted; RG will be kept): $($item.Name)" }
                'Review'    { Write-Log WARN "  Needs manual review, not deleted: $($item.Name) (non-NMM App Service / its plan, or storage account with file shares)" }
            }
        }
        foreach ($id in @($IncludeResourceId | Where-Object { $_ })) {
            if (-not ($resources | Where-Object { $_.Id -eq $id })) { Write-Log WARN "  Included resource ID not found in the NMM resource group(s): $id" }
        }

        # Runbooks enumerated straight from the Automation API too (KB: "the runbook under the Automation account")
        foreach ($aa in @($resources | Where-Object { $_.Type -eq 'microsoft.automation/automationaccounts' -and $_.Category -eq 'Known' })) {
            $rb = Invoke-Az -Arguments @('rest', '--method', 'get', '--url', ($script:ArmBase + $aa.Id + '/runbooks?api-version=2023-11-01'))
            if (-not $rb.Success) { Write-Log WARN "Could not list runbooks in $($aa.Name): $($rb.Error)"; continue }
            foreach ($runbook in @($rb.Data.value)) {
                if ($null -eq $runbook) { continue }
                if (-not ($deleteTargets | Where-Object { $_.Id -eq [string]$runbook.id })) {
                    $item = [pscustomobject]@{
                        Id = [string]$runbook.id; Name = "$($aa.Name)/$($runbook.name)"; Type = 'microsoft.automation/automationaccounts/runbooks'
                        Location = $aa.Location; ResourceGroup = $aa.ResourceGroup; SubscriptionId = $aa.SubscriptionId; RgRole = $aa.RgRole
                        Category = 'Known'; Order = $script:KnownTypeOrder['microsoft.automation/automationaccounts/runbooks']; IdentityPrincipalId = ''
                    }
                    $resources.Add($item); $deleteTargets.Add($item)
                    Write-Log INFO ("  [{0,-21}] {1} (runbook)" -f 'Known', $item.Name)
                }
            }
        }
        $inv.Resources          = $resources.ToArray()
        $inv.DeleteTargets      = @($deleteTargets | Sort-Object -Property Order, Name)
        $inv.UnmatchedResources = @($resources | Where-Object { $_.Category -eq 'Unmatched' } | Sort-Object -Property Order, Name)
        $inv.WebApps            = @($install.WebApps)

        # Key Vault details (location + purge protection), needed for the purge step.
        # AllKeyVaults is the pool; KeyVaults is narrowed to the vaults actually being deleted.
        $kvs = [System.Collections.Generic.List[object]]::new()
        foreach ($kv in @($resources | Where-Object { $_.Type -eq 'microsoft.keyvault/vaults' -and $_.Category -in @('Known', 'Unmatched', 'RemovedWithManagedApp') })) {
            $k = Invoke-Az -Arguments @('resource', 'show', '--ids', $kv.Id)
            $pp = $false
            if ($k.Success) { $pp = [bool]$k.Data.properties.enablePurgeProtection }
            else { Write-Log WARN "Could not read Key Vault $($kv.Name): $($k.Error)" }
            $kvs.Add([pscustomobject]@{ Id = $kv.Id; Name = $kv.Name; Location = $kv.Location; SubscriptionId = $kv.SubscriptionId; ResourceGroup = $kv.ResourceGroup; PurgeProtection = $pp; Category = $kv.Category })
            Write-Log INFO "  Key Vault $($kv.Name): purge protection = $pp"
        }
        $inv.AllKeyVaults = $kvs.ToArray()
        $inv.KeyVaults    = $kvs.ToArray()

        # Managed identities on NMM resources (system-assigned + user-assigned). SourceId / SourceMrg tie each
        # identity to its resource, so excluding the resource also keeps the identity's permissions.
        $mis = [System.Collections.Generic.List[object]]::new()
        foreach ($res in @($resources | Where-Object { $_.Category -in @('Known', 'RemovedWithManagedApp') })) {
            $srcMrg = if ($res.Category -eq 'RemovedWithManagedApp') { "$($res.SubscriptionId)|$($res.ResourceGroup)" } else { '' }
            if ($res.IdentityPrincipalId) {
                $mis.Add([pscustomobject]@{ PrincipalId = $res.IdentityPrincipalId; Label = "MI of $($res.Name)"; SourceId = $res.Id; SourceMrg = $srcMrg })
            }
            if ($res.Type -eq 'microsoft.managedidentity/userassignedidentities') {
                $u = Invoke-Az -Arguments @('resource', 'show', '--ids', $res.Id)
                if ($u.Success -and $u.Data.properties.principalId) { $mis.Add([pscustomobject]@{ PrincipalId = [string]$u.Data.properties.principalId; Label = "UAMI $($res.Name)"; SourceId = $res.Id; SourceMrg = $srcMrg }) }
            }
        }
        $inv.ManagedIdentities = $mis.ToArray()
        foreach ($mi in $mis) { $principalLabels[$mi.PrincipalId] = $mi.Label; Write-Log INFO "  Managed identity: $($mi.Label) ($($mi.PrincipalId))" }

        # ---- Locks
        Write-Phase 'DISCOVERY 3/6: Resource locks'
        $locks = [System.Collections.Generic.List[object]]::new()
        foreach ($rg in @($rgs | Where-Object { $_.Role -ne 'MRG' })) {
            $l = Invoke-Az -Arguments @('lock', 'list', '--resource-group', $rg.Name, '--subscription', $rg.SubscriptionId)
            if (-not $l.Success) { if (-not (Test-NotFound $l.Error)) { Write-Log WARN "Could not list locks in $($rg.Name): $($l.Error)" }; continue }
            foreach ($lock in @($l.Data)) {
                if ($null -eq $lock) { continue }
                $lockId  = [string]$lock.id
                $rgLevel = $lockId -match '^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Authorization/locks/[^/]+$'
                $scope   = $lockId -replace '/providers/Microsoft\.Authorization/locks/[^/]+$', ''
                # Remove is decided in Update-DerivedInventory from what is approved; Excluded = operator said no
                $locks.Add([pscustomobject]@{
                    Id = $lockId; Name = [string]$lock.name; Level = [string]$lock.level; Notes = [string]$lock.notes
                    ResourceGroup = $rg.Name; SubscriptionId = $rg.SubscriptionId; RgRole = $rg.Role; RgLevel = [bool]$rgLevel
                    Scope = $scope; Excluded = $false; Remove = $false
                })
                Write-Log INFO ("  Lock {0} ({1}) on {2}" -f $lock.name, $lock.level, $scope)
            }
        }
        $inv.Locks = $locks.ToArray()
        $subLocks = [System.Collections.Generic.List[object]]::new()
        foreach ($sid in @($rgs.SubscriptionId | Sort-Object -Unique)) {
            $sl = Invoke-Az -Arguments @('lock', 'list', '--subscription', $sid)
            if ($sl.Success) {
                foreach ($lock in @($sl.Data | Where-Object { $_ -and ([string]$_.id -match '^/subscriptions/[^/]+/providers/Microsoft\.Authorization/locks/[^/]+$') })) {
                    $subLocks.Add([pscustomobject]@{ Id = [string]$lock.id; Name = [string]$lock.name; Level = [string]$lock.level; SubscriptionId = $sid })
                    Write-Log WARN "  SUBSCRIPTION-LEVEL lock $($lock.name) ($($lock.level)) on $sid - blocks deletion; this script will not remove it."
                }
            }
        }
        $inv.SubscriptionLocks = $subLocks.ToArray()

        # ---- Host names of the NMM App Service(s), used to confirm the app registration
        $hostNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($w in @($install.WebApps)) {
            $ws = Invoke-Az -Arguments @('webapp', 'show', '--ids', [string]$w.id)
            if ($ws.Success) {
                foreach ($h in @($ws.Data.enabledHostNames) + @($ws.Data.hostNames) + @($ws.Data.defaultHostName)) { if ($h) { $null = $hostNames.Add([string]$h) } }
            }
            else { Write-Log WARN "Could not read App Service $($w.name): $($ws.Error)" }
        }
        $inv.HostNames = @($hostNames)
        Write-Log INFO ("  NMM host names: " + $(if ($hostNames.Count) { @($hostNames) -join ', ' } else { '(none)' }))
    }
    else { $hostNames = [System.Collections.Generic.HashSet[string]]::new() }

    # ---- App registrations
    Write-Phase 'DISCOVERY 4/6: App registration(s) and enterprise application(s)'
    $apps     = Get-AllAppRegistrations
    $selected = [System.Collections.Generic.List[object]]::new()
    $maybe    = [System.Collections.Generic.List[object]]::new()
    foreach ($a in $apps) {
        $uris = @(@($a.web) + @($a.spa) + @($a.pub) | Where-Object { $_ })
        $confirmedBy = $null
        foreach ($u in $uris) {
            try { $h = ([uri][string]$u).Host } catch { $h = $null }
            if ($h -and $hostNames.Contains($h)) { $confirmedBy = "redirect URI $u"; break }
        }
        $explicit = ($AppId -and ($AppId -contains [string]$a.appId))
        $entry = [pscustomobject]@{
            ObjectId = [string]$a.id; AppId = [string]$a.appId; DisplayName = [string]$a.displayName; Reason = ''
            Created = [string]$a.created; RedirectUris = @($uris)
        }
        if ($explicit)        { $entry.Reason = 'Explicit -AppId'; $selected.Add($entry) }
        elseif ($confirmedBy) { $entry.Reason = "Confirmed: $confirmedBy"; $selected.Add($entry) }
        elseif ($script:ApprovedAppIds.Contains([string]$a.appId)) { $entry.Reason = 'In approved plan (-InventoryPath)'; $selected.Add($entry) }
        elseif ([string]$a.displayName -match '(?i)nerdio|nmw') { $entry.Reason = 'Name match only'; $maybe.Add($entry) }
    }
    foreach ($id in @($AppId)) {
        if ($id -and -not ($selected | Where-Object { $_.AppId -eq $id })) { Write-Log WARN "-AppId $id was not found as an app registration in this tenant (may already be deleted)." }
    }
    foreach ($s in $selected) { Write-Log INFO "  SELECTED   $($s.DisplayName) | appId $($s.AppId) | $($s.Reason)" }
    foreach ($m in $maybe)    { Write-Log WARN "  CANDIDATE  $($m.DisplayName) | appId $($m.AppId) | name match only, not confirmed" }

    if ($maybe.Count -gt 0) {
        if ($script:Interactive -and -not $script:ApprovedInventory) {
            for ($i = 0; $i -lt $maybe.Count; $i++) {
                $c = $maybe[$i]
                $uriText = if (@($c.RedirectUris).Count) { (@($c.RedirectUris) | Select-Object -First 3) -join ', ' } else { '(no redirect URIs)' }
                Write-Host ("  [{0}] {1}  (appId {2}, created {3})" -f ($i + 1), $c.DisplayName, $c.AppId, $(if ($c.Created) { $c.Created } else { 'unknown' })) -ForegroundColor Yellow
                Write-Host ("       redirect URIs: {0}" -f $uriText) -ForegroundColor DarkYellow
            }
            $pick = @(Read-Selection -Prompt 'Numbers of the candidate app registrations that ARE part of this NMM install (comma-separated, Enter for none)' -Count $maybe.Count)
            foreach ($p in $pick) { $maybe[$p].Reason = 'Selected interactively'; $selected.Add($maybe[$p]); Write-Log INFO "  SELECTED   $($maybe[$p].DisplayName) (interactive)" }
        }
        else {
            foreach ($m in $maybe) { Write-Log SKIP "  Not removing unconfirmed app registration $($m.DisplayName) ($($m.AppId)). Pass -AppId, or select it in an interactive run, to include it." }
        }
    }
    if ($selected.Count -eq 0) { Write-Log WARN 'No NMM app registration selected.' }
    $inv.AppRegistrations = $selected.ToArray()

    $sps = [System.Collections.Generic.List[object]]::new()
    foreach ($s in $selected) {
        foreach ($sp in @(Get-ServicePrincipalsForApp -ApplicationId $s.AppId)) {
            $sps.Add([pscustomobject]@{ ObjectId = [string]$sp.id; AppId = [string]$sp.appId; DisplayName = [string]$sp.displayName })
            $principalLabels[[string]$sp.id] = "Enterprise app $($sp.displayName)"
            Write-Log INFO "  Enterprise app (service principal): $($sp.displayName) | objectId $($sp.id)"
        }
    }
    $inv.ServicePrincipals = $sps.ToArray()

    # ---- Permissions held by the NMM identities
    Write-Phase 'DISCOVERY 5/6: Permissions held by NMM identities (Entra roles = "Global Administrator permissions", Azure RBAC = "Subscription Owner permissions")'
    $dir = [System.Collections.Generic.List[object]]::new()
    foreach ($sp in $sps) { foreach ($d in @(Get-DirectoryRoleAssignments -PrincipalId $sp.ObjectId -Label $principalLabels[$sp.ObjectId])) { $dir.Add($d) } }
    foreach ($mi in @($inv.ManagedIdentities)) { foreach ($d in @(Get-DirectoryRoleAssignments -PrincipalId $mi.PrincipalId -Label $mi.Label)) { $dir.Add($d) } }
    $inv.DirectoryRoles = $dir.ToArray()
    foreach ($d in $dir) { Write-Log INFO "  Entra role : $($d.RoleName) -> $($d.PrincipalLabel)" }

    $principalIds = @($principalLabels.Keys)
    $rbac = @(Get-RbacAssignments -PrincipalIds $principalIds -Labels $principalLabels -SubIds @($script:TenantSubs | ForEach-Object { [string]$_.id }))
    $inv.RbacAssignments = $rbac
    foreach ($r in $rbac) { Write-Log INFO "  Azure RBAC : $($r.RoleName) on $($r.Scope) -> $($r.PrincipalLabel)" }
    if ($sps.Count -gt 0 -and -not ($rbac | Where-Object { $_.RoleName -eq 'Owner' })) {
        Write-Log INFO '  No Owner assignment found for the NMM enterprise app (already removed, or held at management-group scope).'
    }

    # ---- AVD advisory (read-only)
    if (-not $SkipAvdAdvisory) {
        Write-Phase 'DISCOVERY 6/6: AVD advisory (read-only) - hosts that will be left "frozen" in their current state'
        try {
            $hps = @(Invoke-ArgQuery -Query "resources | where type =~ 'microsoft.desktopvirtualization/hostpools' | project id, name, resourceGroup, subscriptionId" -Subscriptions @($script:TenantSubs | ForEach-Object { [string]$_.id }))
            Write-Log INFO "Host pools visible in this tenant: $($hps.Count)"
            $adv = [System.Collections.Generic.List[object]]::new()
            foreach ($hp in ($hps | Select-Object -First 200)) {
                $sh = Invoke-Az -Arguments @('rest', '--method', 'get', '--url', ($script:ArmBase + [string]$hp.id + '/sessionHosts?api-version=2022-09-09'))
                if (-not $sh.Success) { Write-Log WARN "Could not read session hosts of $($hp.name): $($sh.Error)"; continue }
                $hosts   = @($sh.Data.value | Where-Object { $_ })
                $drain   = @($hosts | Where-Object { $_.properties.allowNewSession -eq $false })
                $notAvail= @($hosts | Where-Object { $_.properties.status -and $_.properties.status -ne 'Available' })
                $adv.Add([pscustomobject]@{ HostPool = [string]$hp.name; SubscriptionId = [string]$hp.subscriptionId; Hosts = $hosts.Count; DrainMode = $drain.Count; NotAvailable = $notAvail.Count })
                $lvl = if ($drain.Count -or $notAvail.Count) { 'WARN' } else { 'INFO' }
                Write-Log $lvl ("  {0}: {1} hosts, {2} in drain mode, {3} not Available" -f $hp.name, $hosts.Count, $drain.Count, $notAvail.Count)
            }
            if ($hps.Count -gt 200) { Write-Log WARN 'More than 200 host pools; only the first 200 were checked.' }
            $inv.AvdAdvisory = $adv.ToArray()
            Write-Log INFO 'Customer host pools in customer tenants are not visible from the MSP tenant. Check them in the NMM console before removal.'
        }
        catch { Write-Log WARN "AVD advisory skipped: $($_.Exception.Message)" }
    }

    return [pscustomobject]$inv
}
#endregion

#region ---------------------------------------------------------------- Customer-tenant discovery
function Get-CustomerInventory {
    Write-Phase 'DISCOVERY (customer tenant): Nerdio Manager app registration / enterprise app'
    $inv = [ordered]@{
        Mode              = 'CustomerTenant'
        GeneratedUtc      = (Get-Date).ToUniversalTime().ToString('o')
        TenantId          = $script:TenantId
        Caller            = $script:CallerName
        AppRegistrations  = @()
        ServicePrincipals = @()
        DirectoryRoles    = @()
        RbacAssignments   = @()
    }

    $apps = Get-AllAppRegistrations
    $candApps = @($apps | Where-Object { ([string]$_.displayName -match '(?i)nerdio|nmw|nmm') -or ($CustomerAppId -and ($CustomerAppId -contains [string]$_.appId)) })

    # Enterprise apps from another tenant (multi-tenant registrations) that look like Nerdio
    $candSps = [System.Collections.Generic.List[object]]::new()
    $seenSp  = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $filters = @("startswith(displayName,'nerdio')", "startswith(displayName,'Nerdio')", "startswith(displayName,'nmw')", "startswith(displayName,'nmm')")
    foreach ($id in @($CustomerAppId)) { if ($id) { $filters += "appId eq '$id'" } }
    foreach ($f in $filters) {
        $r = Invoke-Az -Arguments @('ad', 'sp', 'list', '--filter', $f)
        if (-not $r.Success) { Write-Log WARN "SP lookup failed ($f): $($r.Error)"; continue }
        foreach ($sp in @($r.Data)) { if ($sp -and $seenSp.Add([string]$sp.id)) { $candSps.Add($sp) } }
    }
    $homeAppIds = @($candApps | ForEach-Object { [string]$_.appId })
    $foreignSps = @($candSps | Where-Object { -not ($homeAppIds -contains [string]$_.appId) -and ([string]$_.appOwnerOrganizationId -ne $script:TenantId) })

    $choices = [System.Collections.Generic.List[object]]::new()
    foreach ($a in $candApps)   { $choices.Add([pscustomobject]@{ Kind = 'AppRegistration'; AppId = [string]$a.appId; ObjectId = [string]$a.id; DisplayName = [string]$a.displayName }) }
    foreach ($s in $foreignSps) { $choices.Add([pscustomobject]@{ Kind = 'ForeignEnterpriseApp'; AppId = [string]$s.appId; ObjectId = [string]$s.id; DisplayName = [string]$s.displayName }) }

    if ($choices.Count -eq 0) { Write-Log WARN 'No Nerdio-looking app registrations or enterprise apps found in this tenant.' }
    for ($i = 0; $i -lt $choices.Count; $i++) { Write-Log INFO ("  [{0}] {1,-22} {2} | appId {3}" -f ($i + 1), $choices[$i].Kind, $choices[$i].DisplayName, $choices[$i].AppId) }

    $selected = [System.Collections.Generic.List[object]]::new()
    if ($CustomerAppId -or $script:ApprovedInventory) {
        # Explicit IDs and/or the approved plan decide; nothing else is selected
        foreach ($c in $choices) {
            if (($CustomerAppId -and ($CustomerAppId -contains $c.AppId)) -or $script:ApprovedAppIds.Contains($c.AppId)) { $selected.Add($c) }
        }
        foreach ($id in @($CustomerAppId | Where-Object { $_ })) { if (-not ($selected | Where-Object { $_.AppId -eq $id })) { Write-Log WARN "-CustomerAppId $id not found in this tenant (may already be deleted)." } }
    }
    elseif ($script:Interactive -and $choices.Count -gt 0) {
        $pick = @(Read-Selection -Prompt 'Numbers of the entries to REMOVE (comma-separated, Enter for none)' -Count $choices.Count)
        foreach ($p in $pick) { $selected.Add($choices[$p]) }
    }
    elseif ($choices.Count -gt 0) {
        throw [System.OperationCanceledException]::new('Unattended customer-tenant cleanup needs -CustomerAppId. Nothing selected.')
    }

    $appRegs = @($selected | Where-Object { $_.Kind -eq 'AppRegistration' } | ForEach-Object { [pscustomobject]@{ ObjectId = $_.ObjectId; AppId = $_.AppId; DisplayName = $_.DisplayName; Reason = 'Selected' } })
    $spList  = [System.Collections.Generic.List[object]]::new()
    $labels  = @{}
    foreach ($s in $selected) {
        foreach ($sp in @(Get-ServicePrincipalsForApp -ApplicationId $s.AppId)) {
            if (-not ($spList | Where-Object { $_.ObjectId -eq [string]$sp.id })) {
                $spList.Add([pscustomobject]@{ ObjectId = [string]$sp.id; AppId = [string]$sp.appId; DisplayName = [string]$sp.displayName })
                $labels[[string]$sp.id] = "Enterprise app $($sp.displayName)"
            }
        }
    }
    $dir = [System.Collections.Generic.List[object]]::new()
    foreach ($sp in $spList) { foreach ($d in @(Get-DirectoryRoleAssignments -PrincipalId $sp.ObjectId -Label $labels[$sp.ObjectId])) { $dir.Add($d) } }
    $rbac = @(Get-RbacAssignments -PrincipalIds @($labels.Keys) -Labels $labels -SubIds @($script:TenantSubs | ForEach-Object { [string]$_.id }))
    foreach ($d in $dir)  { Write-Log INFO "  Entra role : $($d.RoleName) -> $($d.PrincipalLabel)" }
    foreach ($r in $rbac) { Write-Log INFO "  Azure RBAC : $($r.RoleName) on $($r.Scope) -> $($r.PrincipalLabel)" }

    $inv.AppRegistrations  = $appRegs
    $inv.ServicePrincipals = $spList.ToArray()
    $inv.DirectoryRoles    = $dir.ToArray()
    $inv.RbacAssignments   = $rbac
    return [pscustomobject]$inv
}
#endregion

#region ---------------------------------------------------------------- Derived state, plan, approval
function Update-DerivedInventory {
    <#
      Recomputes everything that depends on what is approved: which locks must go, which Key Vaults are
      purged, which managed-identity permissions are removed, whether a managed resource group goes, and
      whether the primary RG may be deleted outright. Call it after every change to the approved items.
    #>
    param([Parameter(Mandatory)]$Inv)
    if ($Inv.Mode -ne 'MSP') { return }
    $cmp = [System.StringComparer]::OrdinalIgnoreCase

    $targetIds = [System.Collections.Generic.HashSet[string]]::new($cmp)
    foreach ($t in @($Inv.DeleteTargets)) { if ($t) { $null = $targetIds.Add([string]$t.Id) } }
    $maIds        = [System.Collections.Generic.HashSet[string]]::new($cmp)
    $approvedMrgs = [System.Collections.Generic.HashSet[string]]::new($cmp)
    foreach ($m in @($Inv.ManagedApps)) {
        if (-not $m) { continue }
        $null = $maIds.Add([string]$m.id)
        if ($m.managedResourceGroupId) {
            $parts = ([string]$m.managedResourceGroupId) -split '/'
            $null = $approvedMrgs.Add("$($parts[2])|$($parts[-1])")
        }
    }

    # A managed resource group goes only together with its managed application
    foreach ($rg in @($Inv.ResourceGroups | Where-Object { $_ -and $_.Role -eq 'MRG' })) {
        $rg.Keep = -not $approvedMrgs.Contains("$($rg.SubscriptionId)|$($rg.Name)")
    }

    # Key Vaults to purge: only vaults that are actually being deleted
    $Inv.KeyVaults = @($Inv.AllKeyVaults | Where-Object { $_ -and (($_.Category -ne 'RemovedWithManagedApp' -and $targetIds.Contains([string]$_.Id)) -or ($_.Category -eq 'RemovedWithManagedApp' -and $approvedMrgs.Contains("$($_.SubscriptionId)|$($_.ResourceGroup)"))) })

    # Permissions held by a managed identity are removed only if its resource is being deleted
    $allMi      = [System.Collections.Generic.HashSet[string]]::new($cmp)
    $miRemoving = [System.Collections.Generic.HashSet[string]]::new($cmp)
    foreach ($mi in @($Inv.ManagedIdentities)) {
        if (-not $mi) { continue }
        $null = $allMi.Add([string]$mi.PrincipalId)
        if ($targetIds.Contains([string]$mi.SourceId) -or ($mi.SourceMrg -and $approvedMrgs.Contains([string]$mi.SourceMrg))) {
            $null = $miRemoving.Add([string]$mi.PrincipalId)
        }
    }
    $Inv.DirectoryRoles  = @($Inv.DirectoryRoles  | Where-Object { $_ -and -not ($allMi.Contains([string]$_.PrincipalId) -and -not $miRemoving.Contains([string]$_.PrincipalId)) })
    $Inv.RbacAssignments = @($Inv.RbacAssignments | Where-Object { $_ -and -not ($allMi.Contains([string]$_.PrincipalId) -and -not $miRemoving.Contains([string]$_.PrincipalId)) })

    # May the primary RG be deleted outright (-DeleteEntireResourceGroup)? Not while it holds anything
    # protected, flagged for review, or an NMM-type resource that is not approved for deletion.
    $blockers = @($Inv.Resources | Where-Object { $_ -and $_.RgRole -eq 'Primary' -and (($_.Category -in @('Protected', 'Review')) -or ($_.Category -in @('Known', 'Unmatched') -and -not $targetIds.Contains([string]$_.Id))) })
    $primary  = @($Inv.ResourceGroups | Where-Object { $_ -and $_.Role -eq 'Primary' })
    $Inv.PrimaryRgBlockers  = @($blockers | ForEach-Object { if ($_.Category -in @('Known', 'Unmatched')) { "$($_.Name) ($($_.Type)) [not approved for deletion]" } else { "$($_.Name) ($($_.Type)) [$($_.Category)]" } })
    $Inv.PrimaryRgDeletable = ($primary.Count -gt 0) -and ($blockers.Count -eq 0) -and (@($primary | Where-Object { $_.Keep }).Count -eq 0)

    # Locks: remove only where approved work needs it
    $rgWork = [System.Collections.Generic.HashSet[string]]::new($cmp)
    foreach ($t in @($Inv.DeleteTargets)) { if ($t) { $null = $rgWork.Add("$($t.SubscriptionId)|$($t.ResourceGroup)") } }
    foreach ($m in @($Inv.ManagedApps))   { if ($m) { $null = $rgWork.Add("$($m.subscriptionId)|$($m.resourceGroup)") } }
    if (-not $KeepResourceGroup) {
        foreach ($rg in @($Inv.ResourceGroups | Where-Object { $_ -and $_.Role -ne 'MRG' -and -not $_.Keep })) { $null = $rgWork.Add("$($rg.SubscriptionId)|$($rg.Name)") }
    }
    $workIds = @($targetIds) + @($maIds)
    $oic     = [System.StringComparison]::OrdinalIgnoreCase
    foreach ($l in @($Inv.Locks)) {
        if (-not $l) { continue }
        $needed = $false
        if ($l.RgLevel) {
            $needed = $rgWork.Contains("$($l.SubscriptionId)|$($l.ResourceGroup)")
        }
        else {
            $scope = [string]$l.Scope
            foreach ($id in $workIds) {
                # Lock on the target, on a child of it, or on its parent all block the delete
                if ($scope -ieq $id -or $scope.StartsWith($id + '/', $oic) -or $id.StartsWith($scope + '/', $oic)) { $needed = $true; break }
            }
            if (-not $needed -and $DeleteEntireResourceGroup -and $l.RgRole -eq 'Primary' -and $Inv.PrimaryRgDeletable) { $needed = $true }
        }
        $l.Remove = [bool]($needed -and -not $l.Excluded)
    }
}

function Get-PlanLabel {
    <# One plan item as text: the first line is the item, any further lines are details. #>
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)]$Item, [Parameter(Mandatory)]$Inv)
    switch ($Key) {
        'Locks' { "{0} [{1}] on {2}" -f $Item.Name, $Item.Level, $Item.Scope }
        'WebApps' { "{0}  ({1})" -f $Item.name, $Item.id }
        'ManagedApps' {
            $mrgName = ''; $mrgSub = ''
            if ($Item.managedResourceGroupId) {
                $mrgName = ([string]$Item.managedResourceGroupId -split '/')[-1]
                $mrgSub  = ([string]$Item.managedResourceGroupId -split '/')[2]
            }
            $inside = @($Inv.Resources | Where-Object { $_ -and $_.Category -eq 'RemovedWithManagedApp' -and $_.SubscriptionId -eq $mrgSub -and $_.ResourceGroup -eq $mrgName })
            "{0} | RG {1} | plan {2}/{3} | managed RG {4}" -f $Item.name, $Item.resourceGroup, $Item.publisher, $Item.product, $(if ($mrgName) { $mrgName } else { '(none)' })
            if ($inside.Count -gt 0) {
                "deleting it also deletes these $($inside.Count) resource(s) in the managed RG:"
                foreach ($r in $inside) { "  - {0} ({1})" -f $r.Name, $r.Type }
            }
            elseif ($mrgName) { 'the managed RG is empty or could not be listed' }
        }
        'DirectoryRoles' { "{0} -> {1} (principal {2}, scope {3})" -f $Item.RoleName, $Item.PrincipalLabel, $Item.PrincipalId, $Item.Scope }
        'RbacAssignments' { "{0} on {1} -> {2} (principal {3})" -f $Item.RoleName, $Item.Scope, $Item.PrincipalLabel, $Item.PrincipalId }
        'ServicePrincipals' { "{0} | objectId {1} | appId {2}" -f $Item.DisplayName, $Item.ObjectId, $Item.AppId }
        { $_ -in @('DeleteTargets', 'Unmatched') } {
            "{0} ({1}) | RG {2}" -f $Item.Name, $Item.Type, $Item.ResourceGroup
            if ($Purge -and $Item.Type -eq 'microsoft.keyvault/vaults') {
                $kv = @($Inv.AllKeyVaults | Where-Object { $_ -and $_.Id -eq $Item.Id })[0]
                if ($kv -and $kv.PurgeProtection) { 'purge protection is on: deleted, but it cannot be purged (name stays reserved)' }
                else { 'then purged permanently (-Purge)' }
            }
            if ($Purge -and $Item.Type -eq 'microsoft.operationalinsights/workspaces') { 'force-deleted with no recovery (-Purge)' }
        }
        'AppRegistrations' {
            "{0} | appId {1} | {2}" -f $Item.DisplayName, $Item.AppId, $Item.Reason
            if ($Purge) { 'then purged from Deleted applications (-Purge)' }
        }
        'ResourceGroups' {
            $fate = 'deleted only if empty after the steps above'
            if ($KeepResourceGroup -or $Item.Keep) { $fate = 'kept' }
            elseif ($DeleteEntireResourceGroup -and $Item.Role -eq 'Primary') {
                if ($Inv.PrimaryRgDeletable) { $fate = 'deleted with everything left in it (-DeleteEntireResourceGroup)' }
                else { $fate = 'deleted only if empty (-DeleteEntireResourceGroup is blocked; see below)' }
            }
            "{0} (sub {1}, {2}) -> {3}" -f $Item.Name, $Item.SubscriptionId, $Item.Role, $fate
        }
    }
}

function Get-PlanSections {
    <# The plan as ordered sections of items, in execution order. #>
    param([Parameter(Mandatory)]$Inv)
    $out = [System.Collections.Generic.List[object]]::new()
    $msp = ($Inv.Mode -eq 'MSP')
    if ($msp) {
        $out.Add([pscustomobject]@{ Key = 'Locks'; OptIn = $false; Title = 'Remove resource locks (put back afterwards on anything that still exists)'; Items = @($Inv.Locks | Where-Object { $_ -and $_.Remove }) })
        $out.Add([pscustomobject]@{ Key = 'WebApps'; OptIn = $false; Title = 'Stop the NMM App Service(s)'; Items = @($Inv.WebApps | Where-Object { $_ }) })
        $out.Add([pscustomobject]@{ Key = 'ManagedApps'; OptIn = $false; Title = 'KB step 1 - Delete the managed application(s), with everything in their managed resource group'; Items = @($Inv.ManagedApps | Where-Object { $_ }) })
    }
    $out.Add([pscustomobject]@{ Key = 'DirectoryRoles'; OptIn = $false; Title = 'Remove Entra directory role assignments ("Global Administrator permissions")'; Items = @($Inv.DirectoryRoles | Where-Object { $_ }) })
    $out.Add([pscustomobject]@{ Key = 'RbacAssignments'; OptIn = $false; Title = 'Remove Azure RBAC assignments ("Subscription Owner permissions"), all subscriptions in the tenant'; Items = @($Inv.RbacAssignments | Where-Object { $_ }) })
    $out.Add([pscustomobject]@{ Key = 'ServicePrincipals'; OptIn = $false; Title = 'KB step 2 - Delete the enterprise application(s)'; Items = @($Inv.ServicePrincipals | Where-Object { $_ }) })
    if ($msp) {
        $out.Add([pscustomobject]@{ Key = 'DeleteTargets'; OptIn = $false; Title = 'KB step 3 - Delete NMM resources, in this order'; Items = @($Inv.DeleteTargets | Where-Object { $_ }) })
        $out.Add([pscustomobject]@{ Key = 'Unmatched'; OptIn = $true; Title = 'NMM resource types WITHOUT NMM naming - left alone unless you include them'; Items = @($Inv.UnmatchedResources | Where-Object { $_ }) })
    }
    $out.Add([pscustomobject]@{ Key = 'AppRegistrations'; OptIn = $false; Title = 'KB step 3 - Delete the app registration(s)'; Items = @($Inv.AppRegistrations | Where-Object { $_ }) })
    if ($msp) {
        $out.Add([pscustomobject]@{ Key = 'ResourceGroups'; OptIn = $false; Title = 'Resource group(s)'; Items = @($Inv.ResourceGroups | Where-Object { $_ -and $_.Role -ne 'MRG' }) })
    }
    return $out.ToArray()
}

function Show-Plan {
    param([Parameter(Mandatory)]$Inv, [string]$Title = 'REMOVAL PLAN (every item, in the order it runs)')
    Write-Phase $Title
    $n = 0
    foreach ($sec in @(Get-PlanSections -Inv $Inv)) {
        $n++
        $items = @($sec.Items)
        Write-Log STEP ("{0,2}. {1} [{2}]" -f $n, $sec.Title, $items.Count)
        if ($items.Count -eq 0) { Write-Log STEP '      (none)'; continue }
        for ($i = 0; $i -lt $items.Count; $i++) {
            $lines = @(Get-PlanLabel -Key $sec.Key -Item $items[$i] -Inv $Inv)
            Write-Log STEP ("      {0,3}) {1}" -f ($i + 1), $lines[0])
            foreach ($extra in @($lines | Select-Object -Skip 1)) { Write-Log STEP ("           {0}" -f $extra) }
        }
    }
    if ($Inv.Mode -eq 'MSP') {
        $left = @($Inv.Resources | Where-Object { $_ -and $_.Category -in @('Network', 'Unclassified', 'Protected', 'Review') })
        if ($left.Count -gt 0) {
            Write-Log STEP '    Left in place (never deleted one by one):'
            foreach ($s in $left) {
                $fate = 'NOT deleted'
                if ($DeleteEntireResourceGroup -and $Inv.PrimaryRgDeletable -and $s.RgRole -eq 'Primary' -and $s.Category -in @('Network', 'Unclassified')) { $fate = 'removed with the resource group' }
                Write-Log SKIP ("      {0}: {1} ({2}) [{3}]" -f $fate, $s.Name, $s.Type, $s.Category)
            }
        }
        if ($DeleteEntireResourceGroup -and -not $Inv.PrimaryRgDeletable -and @($Inv.PrimaryRgBlockers).Count -gt 0) {
            Write-Log WARN '    -DeleteEntireResourceGroup will NOT delete the NMM resource group while these remain:'
            foreach ($b in @($Inv.PrimaryRgBlockers)) { Write-Log WARN "      $b" }
        }
        if (@($Inv.SubscriptionLocks).Count -gt 0) { Write-Log WARN '    Subscription-level lock(s) found: a real run stops until you remove them yourself.' }
    }
    Write-Log STEP ("{0,2}. Validate every item above and write the results file" -f (++$n))
}

function Read-SectionDecision {
    <# Asks about one plan section. Returns Abort, and Keep = indexes of the items to act on. #>
    param([Parameter(Mandatory)][int]$Count, [switch]$OptIn)
    $prompt = "Enter = approve all $Count | numbers to EXCLUDE (e.g. 2,5 or 3-6) | N = exclude all | Q = abort"
    if ($OptIn) { $prompt = 'Numbers to INCLUDE for deletion (e.g. 1,3 or 2-4) | Enter = none | Q = abort' }
    while ($true) {
        $answer = ([string](Read-Host $prompt)).Trim()
        if ($answer -match '^(?i)q(uit)?$') { return [pscustomobject]@{ Abort = $true; Keep = [int[]]@() } }
        if (-not $answer) {
            if ($OptIn) { return [pscustomobject]@{ Abort = $false; Keep = [int[]]@() } }
            return [pscustomobject]@{ Abort = $false; Keep = [int[]]@(0..($Count - 1)) }
        }
        if (-not $OptIn -and $answer -match '^(?i)n(one)?$') { return [pscustomobject]@{ Abort = $false; Keep = [int[]]@() } }

        $picked = [System.Collections.Generic.HashSet[int]]::new()
        $bad    = $false
        foreach ($token in @($answer -split '[,\s]+' | Where-Object { $_ })) {
            if ($token -match '^(\d{1,6})-(\d{1,6})$') {
                $from = [int]$Matches[1]; $to = [int]$Matches[2]
                if ($from -lt 1 -or $to -gt $Count -or $from -gt $to) { $bad = $true; Write-Host "  '$token' is not a range within 1-$Count." -ForegroundColor Yellow; continue }
                foreach ($k in $from..$to) { $null = $picked.Add($k - 1) }
            }
            elseif ($token -match '^\d{1,6}$' -and [int]$token -ge 1 -and [int]$token -le $Count) { $null = $picked.Add([int]$token - 1) }
            else { $bad = $true; Write-Host "  '$token' is not a number from 1 to $Count." -ForegroundColor Yellow }
        }
        if ($bad) { continue }
        if ($OptIn) { return [pscustomobject]@{ Abort = $false; Keep = [int[]]@($picked) } }
        return [pscustomobject]@{ Abort = $false; Keep = [int[]]@(0..($Count - 1) | Where-Object { -not $picked.Contains($_) }) }
    }
}

function Set-SectionItems {
    <# Applies one section decision to the inventory. Excluded items are left untouched by the run. #>
    param([Parameter(Mandatory)]$Inv, [Parameter(Mandatory)][string]$Key, [object[]]$Items, [int[]]$Keep)
    $kept    = [System.Collections.Generic.List[object]]::new()
    $dropped = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt @($Items).Count; $i++) { if (@($Keep) -contains $i) { $kept.Add($Items[$i]) } else { $dropped.Add($Items[$i]) } }

    if ($Key -eq 'Unmatched') {
        # Opt-in section: the chosen ones become delete targets, the rest stay untouched
        foreach ($k in $kept) {
            $k.Category = 'Known'
            Write-Log INFO "  Included by operator: $($k.Name) ($($k.Type))"
            Add-Result -Phase 'Approval' -Target "$($k.Name) ($($k.Type))" -Action 'Included (not NMM-named)' -Result 'OK'
        }
        $Inv.DeleteTargets      = @(@($Inv.DeleteTargets) + @($kept) | Where-Object { $_ } | Sort-Object -Property Order, Name)
        $Inv.UnmatchedResources = $dropped.ToArray()
        return
    }

    foreach ($d in $dropped) {
        $label = @(Get-PlanLabel -Key $Key -Item $d -Inv $Inv)[0]
        Write-Log INFO "  Excluded by operator [$Key]: $label"
        Add-Result -Phase 'Approval' -Target $label -Action "Excluded ($Key)" -Result 'SKIP'
    }
    switch ($Key) {
        'Locks'          { foreach ($d in $dropped) { $d.Excluded = $true } }
        'ResourceGroups' { foreach ($d in $dropped) { $d.Keep = $true } }
        default          { $Inv.$Key = $kept.ToArray() }
    }
}

function Invoke-PlanReview {
    <# Section-by-section approval. Returns $false if the operator aborts. #>
    param([Parameter(Mandatory)]$Inv)
    Write-Phase 'APPROVAL: check each section. Anything you exclude is left exactly as it is.'
    Write-Host "Full detail of everything found: $($script:InventoryFile)" -ForegroundColor Gray
    $order = @('DirectoryRoles', 'RbacAssignments', 'ServicePrincipals', 'AppRegistrations')
    if ($Inv.Mode -eq 'MSP') {
        # Resources first: what you keep decides which identity permissions and locks are still needed
        $order = @('ManagedApps', 'DeleteTargets', 'Unmatched', 'DirectoryRoles', 'RbacAssignments', 'ServicePrincipals', 'AppRegistrations', 'WebApps', 'ResourceGroups', 'Locks')
    }
    foreach ($key in $order) {
        if ($key -in @('DirectoryRoles', 'Locks')) { Update-DerivedInventory -Inv $Inv }
        $sec = @(Get-PlanSections -Inv $Inv | Where-Object { $_.Key -eq $key })[0]
        if (-not $sec) { continue }
        $items = @($sec.Items)
        if ($items.Count -eq 0) { continue }
        Write-Host ''
        Write-Host ("=== {0} ({1}) ===" -f $sec.Title, $items.Count) -ForegroundColor Cyan
        if ($key -eq 'Locks') { Write-Host '    Only locks that block approved work are listed.' -ForegroundColor Gray }
        if ($key -eq 'Unmatched') { Write-Host '    These match a type NMM creates but not its naming. They may belong to something else.' -ForegroundColor Gray }
        for ($i = 0; $i -lt $items.Count; $i++) {
            $lines = @(Get-PlanLabel -Key $key -Item $items[$i] -Inv $Inv)
            Write-Host ("  {0,3}) {1}" -f ($i + 1), $lines[0])
            foreach ($extra in @($lines | Select-Object -Skip 1)) { Write-Host ("        {0}" -f $extra) -ForegroundColor Gray }
        }
        $optIn = [bool]$sec.OptIn
        $d = Read-SectionDecision -Count $items.Count -OptIn:$optIn
        if ($d.Abort) { Write-Log WARN 'Aborted at the approval step. No changes made.'; return $false }
        Set-SectionItems -Inv $Inv -Key $key -Items $items -Keep $d.Keep
        Write-Log INFO ("Approval - {0}: {1} of {2} {3}" -f $sec.Title, @($d.Keep).Count, $items.Count, $(if ($optIn) { 'included' } else { 'approved' }))
    }
    Update-DerivedInventory -Inv $Inv
    return $true
}

function Limit-InventoryToApproved {
    <# -InventoryPath: keep only items that are in the approved plan. Anything found now that is not in it is left alone. #>
    param([Parameter(Mandatory)]$Inv, [Parameter(Mandatory)]$Approved)
    Write-Phase "APPROVED PLAN: limiting this run to the items in $InventoryPath"
    if ([string]$Approved.TenantId -ne [string]$Inv.TenantId) {
        throw [System.OperationCanceledException]::new("-InventoryPath is for tenant $($Approved.TenantId), but you are signed in to $($Inv.TenantId).")
    }
    if ($Inv.Mode -eq 'MSP') {
        $aKey = if ($Approved.Installation) { "$($Approved.Installation.SubscriptionId)|$($Approved.Installation.ResourceGroup)" } else { '(none)' }
        $cKey = if ($Inv.Installation) { "$($Inv.Installation.SubscriptionId)|$($Inv.Installation.ResourceGroup)" } else { '(none)' }
        if ($aKey -ine $cKey) { throw [System.OperationCanceledException]::new("Installation differs from the approved plan (approved $aKey, found $cKey). Nothing will be removed.") }
    }
    $cmp      = [System.StringComparer]::OrdinalIgnoreCase
    $sections = [ordered]@{ ManagedApps = 'id'; WebApps = 'id'; DirectoryRoles = 'Id'; RbacAssignments = 'Id'; ServicePrincipals = 'ObjectId'; DeleteTargets = 'Id'; AppRegistrations = 'AppId' }
    foreach ($name in @($sections.Keys)) {
        if ($Inv.Mode -ne 'MSP' -and $name -in @('ManagedApps', 'WebApps', 'DeleteTargets')) { continue }
        $prop  = $sections[$name]
        $ok    = [System.Collections.Generic.HashSet[string]]::new($cmp)
        $found = [System.Collections.Generic.HashSet[string]]::new($cmp)
        foreach ($x in @($Approved.$name)) { if ($x -and $x.$prop) { $null = $ok.Add([string]$x.$prop) } }
        $keep = [System.Collections.Generic.List[object]]::new()
        foreach ($x in @($Inv.$name)) {
            if ($null -eq $x) { continue }
            $null = $found.Add([string]$x.$prop)
            if ($ok.Contains([string]$x.$prop)) { $keep.Add($x); continue }
            $label = @(Get-PlanLabel -Key $name -Item $x -Inv $Inv)[0]
            Write-Log WARN "  Found now but NOT in the approved plan; left alone [$name]: $label"
            Add-Result -Phase 'Approval' -Target $label -Action "Not in approved plan ($name)" -Result 'SKIP'
        }
        foreach ($k in $ok) { if (-not $found.Contains($k)) { Write-Log INFO "  In the approved plan but not found now (already removed?) [$name]: $k" } }
        $Inv.$name = $keep.ToArray()
    }
    if ($Inv.Mode -eq 'MSP') {
        $okLocks = [System.Collections.Generic.HashSet[string]]::new($cmp)
        foreach ($l in @($Approved.Locks)) { if ($l -and $l.Id -and [bool]$l.Remove) { $null = $okLocks.Add([string]$l.Id) } }
        foreach ($l in @($Inv.Locks)) { if ($l -and -not $okLocks.Contains([string]$l.Id)) { $l.Excluded = $true } }
        foreach ($rg in @($Inv.ResourceGroups | Where-Object { $_ -and $_.Role -ne 'MRG' })) {
            $match = @($Approved.ResourceGroups | Where-Object { $_ -and [string]$_.SubscriptionId -eq $rg.SubscriptionId -and [string]$_.Name -eq $rg.Name })
            if ($match.Count -eq 0 -or [bool]$match[0].Keep) { $rg.Keep = $true }
        }
    }
    Update-DerivedInventory -Inv $Inv
}

function Confirm-Removal {
    param([Parameter(Mandatory)]$Inv)
    if ($WhatIfPreference) { Write-Log INFO '-WhatIf: no approval needed; no changes will be made.'; return $true }
    if ($Force) {
        Write-Log WARN "-Force: no prompts. Acting only on the items of the approved plan $InventoryPath, as listed above."
        return $true
    }
    if (-not $script:Interactive) { Write-Log FAIL 'Non-interactive session without -Force -InventoryPath. Aborting.'; return $false }

    if (-not (Invoke-PlanReview -Inv $Inv)) { return $false }
    Show-Plan -Inv $Inv -Title 'APPROVED PLAN (only these items will be touched, in this order)'

    $actionable = 0
    foreach ($sec in @(Get-PlanSections -Inv $Inv)) {
        if ($sec.OptIn) { continue }
        if ($sec.Key -eq 'ResourceGroups') { if (-not $KeepResourceGroup) { $actionable += @($sec.Items | Where-Object { -not $_.Keep }).Count } }
        else { $actionable += @($sec.Items).Count }
    }
    if ($actionable -eq 0) { Write-Log WARN 'Nothing is left to do after your review. No changes made.'; return $false }

    Write-Host ''
    Write-Host 'WARNING: These actions are permanent and make this Nerdio Manager instance unrecoverable (KB 26125623595149).' -ForegroundColor Red
    $expected = if ($Inv.Mode -eq 'MSP' -and $Inv.Installation) { [string]$Inv.Installation.ResourceGroup } else { 'REMOVE' }
    $answer   = ([string](Read-Host "Check the APPROVED PLAN above. Type '$expected' to run it (anything else aborts)")).Trim()
    if ($answer -ne $expected) { Write-Log WARN 'Confirmation text did not match. Aborted. No changes made.'; return $false }

    Write-Log INFO "Approved plan confirmed by operator ($($script:CallerName))."
    try {
        [System.IO.File]::WriteAllText($script:ApprovedFile, ($Inv | ConvertTo-Json -Depth 20))
        Write-Log INFO "Approved plan saved: $($script:ApprovedFile)"
        Write-Log INFO "  To re-run exactly this plan unattended: -Force -InventoryPath '$($script:ApprovedFile)'"
    }
    catch { Write-Log WARN "Could not save the approved plan: $($_.Exception.Message)" }
    return $true
}
#endregion

#region ---------------------------------------------------------------- Removal phases
function Remove-IdentityPermissions {
    param([Parameter(Mandatory)]$Inv, [Parameter(Mandatory)][string]$PhasePrefix)

    Write-Phase "$PhasePrefix-a: Remove Entra directory role assignments (KB step 3: Global Administrator permissions)"
    if (@($Inv.DirectoryRoles).Count -eq 0) { Write-Log INFO 'None found.' }
    foreach ($d in @($Inv.DirectoryRoles)) {
        $null = Invoke-RemovalStep -Phase 'DirectoryRoles' -Target "$($d.RoleName) -> $($d.PrincipalLabel)" -Action 'Remove Entra role assignment' `
            -AzArguments @('rest', '--method', 'delete', '--url', ($script:GraphBase + '/roleManagement/directory/roleAssignments/' + $d.Id))
    }

    Write-Phase "$PhasePrefix-b: Remove Azure RBAC assignments (KB step 3: Subscription Owner permissions)"
    if (@($Inv.RbacAssignments).Count -eq 0) { Write-Log INFO 'None found.' }
    foreach ($r in @($Inv.RbacAssignments)) {
        $null = Invoke-RemovalStep -Phase 'RBAC' -Target "$($r.RoleName) on $($r.Scope) -> $($r.PrincipalLabel)" -Action 'Remove Azure role assignment' `
            -AzArguments @('role', 'assignment', 'delete', '--ids', $r.Id)
    }

    Write-Phase "$PhasePrefix-c: Delete enterprise application(s) (KB step 2)"
    if (@($Inv.ServicePrincipals).Count -eq 0) { Write-Log INFO 'None found.' }
    foreach ($sp in @($Inv.ServicePrincipals)) {
        $null = Invoke-RemovalStep -Phase 'EnterpriseApp' -Target "$($sp.DisplayName) ($($sp.ObjectId))" -Action 'Delete enterprise application' `
            -AzArguments @('ad', 'sp', 'delete', '--id', $sp.ObjectId)
    }
}

function Remove-AppRegistrations {
    param([Parameter(Mandatory)]$Inv, [Parameter(Mandatory)][string]$PhaseTitle)
    Write-Phase $PhaseTitle
    if (@($Inv.AppRegistrations).Count -eq 0) { Write-Log INFO 'None selected.' }
    foreach ($a in @($Inv.AppRegistrations)) {
        $null = Invoke-RemovalStep -Phase 'AppRegistration' -Target "$($a.DisplayName) (appId $($a.AppId))" -Action 'Delete app registration' `
            -AzArguments @('ad', 'app', 'delete', '--id', $a.AppId)
    }
    if ($Purge) {
        # Purge only after the object shows up in Deleted items (Entra replication can take minutes)
        foreach ($a in @($Inv.AppRegistrations)) {
            $deletedUrl = $script:GraphBase + '/directory/deletedItems/' + $a.ObjectId
            Invoke-SoftDeletePurge -Phase 'AppRegistration' -Target "$($a.DisplayName) (objectId $($a.ObjectId))" -Action 'Purge app registration from Deleted applications' `
                -ShowDeletedArgs @('rest', '--method', 'get', '--url', $deletedUrl) `
                -ShowLiveArgs @('ad', 'app', 'show', '--id', $a.AppId) `
                -PurgeArgs @('rest', '--method', 'delete', '--url', $deletedUrl) -TimeoutSeconds 180 -NonCritical
        }
        foreach ($sp in @($Inv.ServicePrincipals)) {
            $deletedUrl = $script:GraphBase + '/directory/deletedItems/' + $sp.ObjectId
            Invoke-SoftDeletePurge -Phase 'EnterpriseApp' -Target "$($sp.DisplayName) (objectId $($sp.ObjectId))" -Action 'Purge enterprise app from Deleted items' `
                -ShowDeletedArgs @('rest', '--method', 'get', '--url', $deletedUrl) `
                -ShowLiveArgs @('ad', 'sp', 'show', '--id', $sp.ObjectId) `
                -PurgeArgs @('rest', '--method', 'delete', '--url', $deletedUrl) -TimeoutSeconds 180 -NonCritical
        }
    }
}

function Invoke-KeyVaultPurge {
    param([Parameter(Mandatory)]$KeyVault, [int]$TimeoutSeconds = 120)
    if ($KeyVault.PurgeProtection) {
        Write-Log SKIP "Key Vault $($KeyVault.Name) has purge protection; it can't be purged. The name stays reserved until the retention period ends."
        Add-Result -Phase 'Resources' -Target $KeyVault.Name -Action 'Purge Key Vault' -Result 'SKIP' -Detail 'Purge protection enabled'
        return
    }
    Invoke-SoftDeletePurge -Phase 'Resources' -Target $KeyVault.Name -Action 'Purge soft-deleted Key Vault' `
        -ShowDeletedArgs @('keyvault', 'show-deleted', '--name', $KeyVault.Name, '--subscription', $KeyVault.SubscriptionId) `
        -ShowLiveArgs @('keyvault', 'show', '--name', $KeyVault.Name, '--subscription', $KeyVault.SubscriptionId) `
        -PurgeArgs @('keyvault', 'purge', '--name', $KeyVault.Name, '--location', $KeyVault.Location, '--subscription', $KeyVault.SubscriptionId) `
        -TimeoutSeconds $TimeoutSeconds
}

function Restore-RemovedLocks {
    <# Puts back every lock this run removed whose scope still exists. #>
    if ($script:RemovedLocks.Count -eq 0) { return }
    Write-Log INFO 'Putting back removed locks on anything that still exists...'
    foreach ($l in $script:RemovedLocks) {
        $lockArgs = $null
        if ($l.RgLevel) {
            $ex = Invoke-Az -Arguments @('group', 'exists', '--name', $l.ResourceGroup, '--subscription', $l.SubscriptionId)
            if (-not $ex.Success) {
                Write-Log WARN "Could not check RG $($l.ResourceGroup); lock $($l.Name) NOT re-applied: $($ex.Error)"
                Add-Result -Phase 'Locks' -Target "$($l.Name) on $($l.Scope)" -Action 'Re-apply lock' -Result 'WARN' -Detail 'Could not check scope'
                continue
            }
            if (-not [bool]$ex.Data) { Write-Log INFO "  RG $($l.ResourceGroup) is gone; lock $($l.Name) not needed."; continue }
            $lockArgs = @('lock', 'create', '--name', $l.Name, '--lock-type', $l.Level, '--resource-group', $l.ResourceGroup, '--subscription', $l.SubscriptionId)
        }
        else {
            $sh = Invoke-Az -Arguments @('resource', 'show', '--ids', $l.Scope)
            if (-not $sh.Success) {
                if (Test-NotFound $sh.Error) { Write-Log INFO "  $($l.Scope) is gone; lock $($l.Name) not needed."; continue }
                Write-Log WARN "Could not check $($l.Scope); lock $($l.Name) NOT re-applied: $($sh.Error)"
                Add-Result -Phase 'Locks' -Target "$($l.Name) on $($l.Scope)" -Action 'Re-apply lock' -Result 'WARN' -Detail 'Could not check scope'
                continue
            }
            $lockArgs = @('lock', 'create', '--name', $l.Name, '--lock-type', $l.Level, '--resource', $l.Scope)
        }
        if ($l.Notes) { $lockArgs += @('--notes', $l.Notes) }
        $null = Invoke-RemovalStep -Phase 'Locks' -Target "$($l.Name) on $($l.Scope)" -Action 'Re-apply lock' -AzArguments $lockArgs -NonCritical
    }
}

function Invoke-MspRemoval {
    param([Parameter(Mandatory)]$Inv)
    # ---- Phase 1: locks
    Write-Phase 'PHASE 1: Remove resource locks (NME KB: delete the resource locks before you start)'
    $toRemove = @($Inv.Locks | Where-Object { $_.Remove })
    if ($toRemove.Count -eq 0) { Write-Log INFO 'No locks to remove.' }
    foreach ($l in $toRemove) {
        $ok = Invoke-RemovalStep -Phase 'Locks' -Target "$($l.Name) [$($l.Level)] $($l.Id)" -Action 'Delete lock' -AzArguments @('lock', 'delete', '--ids', $l.Id)
        # Only locks this run actually removed are put back later (not ones that were already gone)
        if ($ok -and -not $WhatIfPreference -and $script:Results[$script:Results.Count - 1].Result -eq 'OK') { $script:RemovedLocks.Add($l) }
    }
    if ($toRemove.Count -gt 0 -and -not $WhatIfPreference) { Write-Log INFO 'Waiting 30 s for lock removal to propagate...'; Start-Sleep -Seconds 30 }

    # ---- Phase 2: stop the app
    Write-Phase 'PHASE 2: Stop the Nerdio Manager App Service (stops auto-scale and scheduled jobs during teardown)'
    if (@($Inv.WebApps).Count -eq 0) { Write-Log INFO 'No App Service found.' }
    foreach ($w in @($Inv.WebApps)) {
        $null = Invoke-RemovalStep -Phase 'StopApp' -Target ([string]$w.name) -Action 'Stop App Service' -AzArguments @('webapp', 'stop', '--ids', [string]$w.id) -MaxAttempts 2 -NonCritical
    }

    # ---- Phase 3: managed application
    Write-Phase 'PHASE 3: KB step 1 - Delete the managed application (also removes its managed resource group)'
    if (@($Inv.ManagedApps).Count -eq 0) { Write-Log INFO 'No Nerdio managed application found.' }
    foreach ($m in @($Inv.ManagedApps)) {
        $null = Invoke-RemovalStep -Phase 'ManagedApp' -Target ([string]$m.name) -Action 'Delete managed application' -AzArguments @('resource', 'delete', '--ids', [string]$m.id)
    }

    # ---- Phase 4: permissions + enterprise app
    Remove-IdentityPermissions -Inv $Inv -PhasePrefix 'PHASE 4'

    # ---- Phase 5: remaining resources
    Write-Phase 'PHASE 5: KB step 3 - Delete remaining NMM resources (runbooks, Automation account, Key Vault, App Service, SQL, Log Analytics, Communication Services, Storage)'
    if (@($Inv.DeleteTargets).Count -eq 0) { Write-Log INFO 'No resources to delete in the NMM resource group.' }
    foreach ($t in @($Inv.DeleteTargets | Sort-Object -Property Order, Name)) {
        $target = "$($t.Name) ($($t.Type))"
        if ($t.Type -eq 'microsoft.operationalinsights/workspaces') {
            $lawArgs = @('monitor', 'log-analytics', 'workspace', 'delete', '--resource-group', $t.ResourceGroup, '--workspace-name', $t.Name, '--subscription', $t.SubscriptionId, '--yes')
            if ($Purge) { $lawArgs += @('--force', 'true') }
            $null = Invoke-RemovalStep -Phase 'Resources' -Target $target -Action $(if ($Purge) { 'Force-delete Log Analytics workspace' } else { 'Delete Log Analytics workspace' }) -AzArguments $lawArgs
            continue
        }
        $deleted = Invoke-RemovalStep -Phase 'Resources' -Target $target -Action 'Delete resource' -AzArguments @('resource', 'delete', '--ids', $t.Id)

        if ($t.Type -eq 'microsoft.keyvault/vaults' -and $Purge -and $deleted) {
            $kv = @($Inv.KeyVaults | Where-Object { $_.Id -eq $t.Id })[0]
            if ($kv) { Invoke-KeyVaultPurge -KeyVault $kv -TimeoutSeconds 120 }
        }
    }

    if ($Purge) {
        # Vaults in a managed RG: soft-deleted when the managed app teardown finishes, which can take minutes
        $maNotDone = [bool](@($script:Results | Where-Object { $_.Phase -eq 'ManagedApp' -and $_.Result -in @('FAIL', 'SKIP') }).Count)
        foreach ($kv in @($Inv.KeyVaults | Where-Object { $_.Category -eq 'RemovedWithManagedApp' })) {
            if ($maNotDone -and -not $WhatIfPreference) {
                Write-Log SKIP "Key Vault $($kv.Name) (managed RG) not purged: a managed application was not deleted."
                Add-Result -Phase 'Resources' -Target $kv.Name -Action 'Purge Key Vault' -Result 'SKIP' -Detail 'Managed application not deleted'
                continue
            }
            Invoke-KeyVaultPurge -KeyVault $kv -TimeoutSeconds 600
        }
    }

    # ---- Phase 6: app registration(s)
    Remove-AppRegistrations -Inv $Inv -PhaseTitle 'PHASE 6: KB step 3 - Delete the App Registration(s)'

    # ---- Phase 7: resource groups
    Write-Phase 'PHASE 7: Resource group(s) (KB step 1 note: delete the RG if it is not used for anything else)'
    # With -DeleteEntireResourceGroup, everything still in the RG must have been shown in the plan as
    # "removed with the resource group" or approved for deletion. Anything else blocks the RG delete.
    $rgDeleteOk = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($r in @($Inv.Resources | Where-Object { $_ -and $_.Category -in @('Network', 'Unclassified', 'Child') })) { $null = $rgDeleteOk.Add([string]$r.Id) }
    foreach ($t in @($Inv.DeleteTargets)) { if ($t) { $null = $rgDeleteOk.Add([string]$t.Id) } }

    foreach ($rg in @($Inv.ResourceGroups)) {
        if ($rg.Role -eq 'MRG') {
            Write-Log INFO "Managed RG $($rg.Name) is removed by the managed application deletion; checked in validation."
            continue
        }
        if ($rg.Keep) {
            Write-Log SKIP "Keeping RG $($rg.Name) (not approved for deletion)."
            continue
        }
        $ex = Invoke-Az -Arguments @('group', 'exists', '--name', $rg.Name, '--subscription', $rg.SubscriptionId)
        if ($ex.Success -and $ex.Data -eq $false) { Write-Log OK "RG $($rg.Name) no longer exists."; continue }

        $remaining = @()
        $lr = Invoke-Az -Arguments @('resource', 'list', '--resource-group', $rg.Name, '--subscription', $rg.SubscriptionId)
        if ($lr.Success) { $remaining = @($lr.Data | Where-Object { $_ }) }
        else { Write-Log WARN "Could not list $($rg.Name): $($lr.Error)" }
        $listOk = $lr.Success
        $protected = @($remaining | Where-Object { ([string]$_.type).ToLowerInvariant() -match $script:ProtectedTypePattern })

        $deleteRg = $false
        if ($KeepResourceGroup) {
            Write-Log SKIP "Keeping RG $($rg.Name) (-KeepResourceGroup)."
        }
        elseif (-not $listOk) {
            Write-Log WARN "RG $($rg.Name) could not be listed; it will NOT be deleted."
        }
        elseif ($protected.Count -gt 0) {
            Write-Log WARN "RG $($rg.Name) holds $($protected.Count) VM/AVD/backup resource(s); it will NOT be deleted."
        }
        elseif ($WhatIfPreference) {
            $deleteRg = ($DeleteEntireResourceGroup -and $rg.Role -eq 'Primary' -and $Inv.PrimaryRgDeletable)
            if (-not $deleteRg) { Write-Log INFO "RG $($rg.Name) would be deleted only if it is empty after the steps above (can't be predicted under -WhatIf)." }
        }
        elseif ($remaining.Count -eq 0) {
            $deleteRg = $true
        }
        elseif ($DeleteEntireResourceGroup -and $rg.Role -eq 'Primary') {
            $rgBlockers = @($remaining | Where-Object { -not $rgDeleteOk.Contains([string]$_.id) })
            if ($rgBlockers.Count -eq 0) { $deleteRg = $true }
            else {
                Write-Log WARN "-DeleteEntireResourceGroup: RG $($rg.Name) will NOT be deleted. These resources were not approved for deletion (excluded, flagged for review, not NMM-named, or created after discovery):"
                foreach ($x in $rgBlockers) { Write-Log WARN "    $($x.name) ($($x.type))" }
            }
        }
        else {
            Write-Log WARN "RG $($rg.Name) still holds $($remaining.Count) resource(s); it will NOT be deleted:"
            foreach ($x in $remaining) { Write-Log WARN "    $($x.name) ($($x.type))" }
        }

        if ($deleteRg) {
            $null = $script:RgDeleteAttempted.Add("$($rg.SubscriptionId)|$($rg.Name)")
            $null = Invoke-RemovalStep -Phase 'ResourceGroup' -Target "$($rg.Name) (sub $($rg.SubscriptionId))" -Action 'Delete resource group' `
                -AzArguments @('group', 'delete', '--name', $rg.Name, '--subscription', $rg.SubscriptionId, '--yes')
        }
    }

    # Locks this run removed go back on whatever still exists (kept RGs, excluded or failed resources)
    Restore-RemovedLocks
}
#endregion

#region ---------------------------------------------------------------- Validation
function Test-Absent {
    <# $true = confirmed gone, $false = still present, $null = could not determine. #>
    param([Parameter(Mandatory)][string[]]$AzArguments)
    $r = Invoke-Az -Arguments $AzArguments
    if ($r.Success) { return $false }
    if (Test-NotFound $r.Error) { return $true }
    return $null
}

function Add-ValidationResult {
    param([string]$Target, [string]$Check, $Absent)
    if ($null -eq $Absent) {
        Write-Log WARN "VALIDATE $Check :: $Target - could not determine"
        Add-Result -Phase 'Validation' -Target $Target -Action $Check -Result 'WARN' -Detail 'Indeterminate'
        return
    }
    $pass = [bool]$Absent
    if ($pass) {
        Write-Log OK "VALIDATE $Check :: $Target - PASS"
        Add-Result -Phase 'Validation' -Target $Target -Action $Check -Result 'PASS'
    }
    else {
        Write-Log FAIL "VALIDATE $Check :: $Target - still present"
        Add-Result -Phase 'Validation' -Target $Target -Action $Check -Result 'FAIL' -Detail 'Still present after removal'
    }
}

function Invoke-Validation {
    param([Parameter(Mandatory)]$Inv)
    Write-Phase 'PHASE 8: Validation - re-check every item directly against ARM and Microsoft Graph'
    if ($WhatIfPreference) { Write-Log INFO '-WhatIf: validation skipped (nothing was changed).'; return }

    foreach ($d in @($Inv.DirectoryRoles)) {
        Add-ValidationResult -Target "$($d.RoleName) -> $($d.PrincipalLabel)" -Check 'Entra role assignment removed' `
            -Absent (Test-Absent -AzArguments @('rest', '--method', 'get', '--url', ($script:GraphBase + '/roleManagement/directory/roleAssignments/' + $d.Id)))
    }
    foreach ($r in @($Inv.RbacAssignments)) {
        Add-ValidationResult -Target "$($r.RoleName) on $($r.Scope) -> $($r.PrincipalLabel)" -Check 'Azure role assignment removed' `
            -Absent (Test-Absent -AzArguments @('rest', '--method', 'get', '--url', ($script:ArmBase + $r.Id + '?api-version=2022-04-01')))
    }
    foreach ($sp in @($Inv.ServicePrincipals)) {
        Add-ValidationResult -Target $sp.DisplayName -Check 'Enterprise application deleted' -Absent (Test-Absent -AzArguments @('ad', 'sp', 'show', '--id', $sp.ObjectId))
    }
    foreach ($a in @($Inv.AppRegistrations)) {
        Add-ValidationResult -Target $a.DisplayName -Check 'App registration deleted' -Absent (Test-Absent -AzArguments @('ad', 'app', 'show', '--id', $a.AppId))
        if ($Purge) {
            Add-ValidationResult -Target $a.DisplayName -Check 'App registration purged from Deleted applications' `
                -Absent (Test-Absent -AzArguments @('rest', '--method', 'get', '--url', ($script:GraphBase + '/directory/deletedItems/' + $a.ObjectId)))
        }
    }
    if ($Purge) {
        foreach ($sp in @($Inv.ServicePrincipals)) {
            Add-ValidationResult -Target $sp.DisplayName -Check 'Enterprise application purged from Deleted items' `
                -Absent (Test-Absent -AzArguments @('rest', '--method', 'get', '--url', ($script:GraphBase + '/directory/deletedItems/' + $sp.ObjectId)))
        }
    }

    if ($Inv.Mode -ne 'MSP') { return }

    foreach ($m in @($Inv.ManagedApps)) {
        Add-ValidationResult -Target ([string]$m.name) -Check 'Managed application deleted' -Absent (Test-Absent -AzArguments @('resource', 'show', '--ids', [string]$m.id))
    }
    foreach ($t in @($Inv.DeleteTargets)) {
        Add-ValidationResult -Target "$($t.Name) ($($t.Type))" -Check 'Resource deleted' -Absent (Test-Absent -AzArguments @('resource', 'show', '--ids', $t.Id))
    }
    if ($Purge) {
        foreach ($kv in @($Inv.KeyVaults | Where-Object { -not $_.PurgeProtection })) {
            # Purged = neither live nor soft-deleted (show-deleted alone also "passes" for a vault never deleted)
            $notDeleted = Test-Absent -AzArguments @('keyvault', 'show-deleted', '--name', $kv.Name, '--subscription', $kv.SubscriptionId)
            $notLive    = Test-Absent -AzArguments @('keyvault', 'show', '--name', $kv.Name, '--subscription', $kv.SubscriptionId)
            $purged     = $null
            if ($null -ne $notDeleted -and $null -ne $notLive) { $purged = ($notDeleted -and $notLive) }
            Add-ValidationResult -Target $kv.Name -Check 'Key Vault deleted and purged' -Absent $purged
        }
    }
    foreach ($rg in @($Inv.ResourceGroups)) {
        if ($rg.Keep) {
            Write-Log INFO "RG $($rg.Name) kept (not approved for deletion)."
            Add-Result -Phase 'Validation' -Target $rg.Name -Action 'Resource group state' -Result 'SKIP' -Detail 'Not approved for deletion'
            continue
        }
        $ex = Invoke-Az -Arguments @('group', 'exists', '--name', $rg.Name, '--subscription', $rg.SubscriptionId)
        if (-not $ex.Success) { Add-ValidationResult -Target $rg.Name -Check 'Resource group state' -Absent $null; continue }
        $exists = [bool]$ex.Data
        $maFailed = [bool](@($script:Results | Where-Object { $_.Phase -eq 'ManagedApp' -and $_.Result -eq 'FAIL' }).Count)
        if ($rg.Role -eq 'MRG' -and $exists -and -not $maFailed) {
            # Managed RG teardown can finish a few minutes after the managed app delete returns
            for ($poll = 1; $poll -le 20 -and $exists; $poll++) {
                Write-Log INFO "Managed RG $($rg.Name) still being removed; re-checking in 30 s ($poll/20)..."
                Start-Sleep -Seconds 30
                $ex = Invoke-Az -Arguments @('group', 'exists', '--name', $rg.Name, '--subscription', $rg.SubscriptionId)
                if ($ex.Success) { $exists = [bool]$ex.Data }
            }
        }
        if ($rg.Role -eq 'MRG') {
            Add-ValidationResult -Target $rg.Name -Check 'Managed resource group deleted' -Absent (-not $exists)
        }
        elseif ($exists -and $script:RgDeleteAttempted.Contains("$($rg.SubscriptionId)|$($rg.Name)")) {
            Add-ValidationResult -Target $rg.Name -Check 'Resource group deleted' -Absent $false
        }
        elseif ($exists) {
            Write-Log INFO "RG $($rg.Name) still exists (kept by design, or not empty). See Phase 7."
            Add-Result -Phase 'Validation' -Target $rg.Name -Action 'Resource group state' -Result 'SKIP' -Detail 'Kept'
        }
        else {
            Write-Log OK "VALIDATE Resource group deleted :: $($rg.Name) - PASS"
            Add-Result -Phase 'Validation' -Target $rg.Name -Action 'Resource group deleted' -Result 'PASS'
        }
    }
}
#endregion

#region ---------------------------------------------------------------- Main
function Invoke-Main {
    Write-Log INFO "Nerdio Manager offboarding | mode $($script:Mode) | run $($script:RunStamp)"
    Write-Log INFO "Log: $($script:LogFile)"
    Write-Log INFO ("Switches: DiscoverOnly={0} WhatIf={1} Purge={2} Force={3} DeleteEntireRG={4} KeepRG={5} InventoryPath={6}" -f [bool]$DiscoverOnly, [bool]$WhatIfPreference, [bool]$Purge, [bool]$Force, [bool]$DeleteEntireResourceGroup, [bool]$KeepResourceGroup, $(if ($InventoryPath) { $InventoryPath } else { '(none)' }))

    Initialize-AzContext

    $inventory = if ($script:Mode -eq 'MSP') { Get-MspInventory } else { Get-CustomerInventory }
    Update-DerivedInventory -Inv $inventory
    if ($script:ApprovedInventory) { Limit-InventoryToApproved -Inv $inventory -Approved $script:ApprovedInventory }
    [System.IO.File]::WriteAllText($script:InventoryFile, ($inventory | ConvertTo-Json -Depth 20))
    Write-Log INFO "Inventory written: $($script:InventoryFile)"

    Show-Plan -Inv $inventory

    $nothingToDo = (@($inventory.AppRegistrations).Count + @($inventory.ServicePrincipals).Count + @($inventory.RbacAssignments).Count + @($inventory.DirectoryRoles).Count) -eq 0
    if ($script:Mode -eq 'MSP') { $nothingToDo = $nothingToDo -and -not $inventory.Installation }
    if ($nothingToDo) { Write-Log WARN 'Nothing to remove was found.'; return }

    if ($DiscoverOnly) {
        Write-Log INFO '-DiscoverOnly: stopping here. No changes made.'
        Write-Log INFO "Next: check the plan above / $($script:InventoryFile), then either run interactively (you approve each section),"
        Write-Log INFO "      or run unattended on exactly this list with -Force -InventoryPath '$($script:InventoryFile)'."
        Write-Log INFO '      To leave an item out of an unattended run, remove it from the file first.'
        return
    }

    if ($script:Mode -eq 'MSP' -and @($inventory.SubscriptionLocks).Count -gt 0 -and $WhatIfPreference) {
        Write-Log WARN 'Subscription-level lock(s) found. A real run will stop here until they are removed.'
    }
    elseif ($script:Mode -eq 'MSP' -and @($inventory.SubscriptionLocks).Count -gt 0) {
        throw [System.OperationCanceledException]::new('Subscription-level lock(s) found (see discovery). They block deletion and this script never removes them. Remove them yourself, then re-run.')
    }

    if (-not (Confirm-Removal -Inv $inventory)) { $script:ExitCode = 2; return }

    if ($script:Mode -eq 'MSP') {
        Invoke-MspRemoval -Inv $inventory
    }
    else {
        Remove-IdentityPermissions -Inv $inventory -PhasePrefix 'CUSTOMER'
        Remove-AppRegistrations -Inv $inventory -PhaseTitle 'CUSTOMER: Delete the Nerdio Manager app registration(s)'
    }

    Invoke-Validation -Inv $inventory

    if ($script:Mode -eq 'MSP' -and -not $WhatIfPreference) {
        Write-Log WARN 'NEXT: each linked customer tenant still holds its own Nerdio Manager app registration (Global Administrator / subscription Owner in standard mode).'
        Write-Log WARN '      Sign in to each customer tenant (az login --tenant <id>) and run: ./Remove-NerdioManager.ps1 -CustomerTenantCleanup'
    }
}

$script:ExitCode = 0
$null = Start-Transcript -Path $script:TranscriptFile -Append -WhatIf:$false -Confirm:$false
try {
    Invoke-Main
}
catch [System.OperationCanceledException] {
    Write-Log FAIL "Aborted before making changes: $($_.Exception.Message)"
    $script:ExitCode = 2
}
catch {
    Write-Log FAIL "Unhandled error: $($_.Exception.Message)"
    Write-Log FAIL ($_.ScriptStackTrace -replace '\r?\n', ' | ')
    Add-Result -Phase 'Script' -Target 'Remove-NerdioManager.ps1' -Action 'Run' -Result 'FAIL' -Detail $_.Exception.Message
}
finally {
    try {
        if ($script:Results.Count -gt 0) {
            [System.IO.File]::WriteAllLines($script:CsvFile, [string[]]@($script:Results | ConvertTo-Csv -NoTypeInformation))
        }
        Write-Phase 'SUMMARY'
        foreach ($g in @($script:Results | Group-Object -Property Result | Sort-Object -Property Name)) { Write-Log INFO ("{0,-15} {1}" -f $g.Name, $g.Count) }
        foreach ($f in @($script:Results | Where-Object { $_.Result -eq 'FAIL' })) { Write-Log FAIL "  [$($f.Phase)] $($f.Action) :: $($f.Target) :: $($f.Detail)" }
        Write-Log INFO "Log        : $($script:LogFile)"
        Write-Log INFO "Results CSV: $($script:CsvFile)"
        Write-Log INFO "Inventory  : $($script:InventoryFile)"
        Write-Log INFO "Transcript : $($script:TranscriptFile)"
        if ($script:ExitCode -eq 0 -and $script:FailCount -gt 0) { $script:ExitCode = 1 }
        switch ($script:ExitCode) {
            0 { Write-Log OK 'Completed with no failures.' }
            1 { Write-Log FAIL "Completed with $($script:FailCount) failure(s). Fix the cause and re-run; finished items are logged ALREADY_ABSENT." }
            2 { Write-Log WARN 'Aborted. No removal steps were run.' }
        }
    }
    finally {
        try { $null = Stop-Transcript } catch { }
    }
}
exit $script:ExitCode
#endregion
