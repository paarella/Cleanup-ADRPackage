[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = "Medium")]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "", Scope = "Function", Target = "Invoke-PackageCleanup", Justification = "Function delegates state changes to wrappers that forward WhatIf.")]
param(
    [Parameter(Mandatory = $true)]
    [string]$SiteServer,

    [Parameter(Mandatory = $false)]
    [string]$SiteCode,

    [Parameter(Mandatory = $true)]
    [string]$DeploymentPackageName,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 3650)]
    [int]$SupersededAgeDays = 90,

    [Parameter(Mandatory = $false)]
    [string]$LogPath = "MECM-ADR-PackageCleanup.log"
)

$ErrorActionPreference = "Stop"

function Resolve-LogPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    $scriptDirectory = if ($PSCommandPath) {
        Split-Path -Path $PSCommandPath -Parent
    }
    elseif ($MyInvocation.MyCommand.Path) {
        Split-Path -Path $MyInvocation.MyCommand.Path -Parent
    }
    else {
        (Get-Location -PSProvider FileSystem).Path
    }

    return [System.IO.Path]::GetFullPath((Join-Path -Path $scriptDirectory -ChildPath $Path))
}

function Invoke-CMCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $false)]
        [hashtable]$Parameters = @{},

        [Parameter(Mandatory = $false)]
        [switch]$UseFast
    )

    $cmd = Get-Command $Name -ErrorAction Stop
    $finalParams = @{}

    foreach ($k in $Parameters.Keys) {
        $finalParams[$k] = $Parameters[$k]
    }

    if ($UseFast -and $cmd.Parameters.ContainsKey("Fast")) {
        $finalParams["Fast"] = $true
    }

    & $cmd @finalParams
}

function Remove-CMUpdatesFromDeploymentPackageCompat {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "", Justification = "Wrapper forwards WhatIf to Configuration Manager cmdlets.")]
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageName,

        [Parameter(Mandatory = $true)]
        [string]$PackageId,

        [Parameter(Mandatory = $true)]
        [int[]]$SoftwareUpdateIds
    )

    $candidateCommands = @(
        "Remove-CMSoftwareUpdateFromDeploymentPackage",
        "Remove-CMSoftwareUpdateFromPackage"
    )

    $removeCmd = $null
    foreach ($candidate in $candidateCommands) {
        $cmd = Get-Command -Name $candidate -ErrorAction SilentlyContinue
        if ($cmd) {
            $removeCmd = $cmd
            break
        }
    }

    if (-not $removeCmd) {
        $available = @(Get-Command -Name "Remove-CM*SoftwareUpdate*" -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        $availableText = if ($available.Count -gt 0) { $available -join ", " } else { "None discovered in current session" }
        throw "No compatible software update removal cmdlet found. Tried: $($candidateCommands -join ', '). Available remove cmdlets: $availableText"
    }

    $paramKeys = $removeCmd.Parameters.Keys
    $params = @{}

    # Try every known package-identifying parameter name variant.
    $pkgNameParams = @("SoftwareUpdatePackageName", "DeploymentPackageName", "PackageName", "Name", "SoftwareUpdateDeploymentPackageName")
    $pkgIdParams   = @("SoftwareUpdatePackageId",   "DeploymentPackageId",   "PackageId",   "Id",   "SoftwareUpdateDeploymentPackageId")

    $matchedPkgParam = $pkgNameParams | Where-Object { $paramKeys -contains $_ } | Select-Object -First 1
    if ($matchedPkgParam) {
        $params[$matchedPkgParam] = $PackageName
    }
    else {
        $matchedPkgParam = $pkgIdParams | Where-Object { $paramKeys -contains $_ } | Select-Object -First 1
        if ($matchedPkgParam) {
            $params[$matchedPkgParam] = $PackageId
        }
        else {
            $allParams = $paramKeys -join ", "
            throw "Cmdlet '$($removeCmd.Name)' does not expose a recognizable deployment package parameter. All available parameters: $allParams"
        }
    }

    # Try every known update-identifying parameter name variant.
    $updateIdParams = @("SoftwareUpdateId", "SoftwareUpdateCIId", "CIId", "UpdateId", "CI_ID")
    $matchedUpdateParam = $updateIdParams | Where-Object { $paramKeys -contains $_ } | Select-Object -First 1
    if ($matchedUpdateParam) {
        $params[$matchedUpdateParam] = $SoftwareUpdateIds
    }
    else {
        $allParams = $paramKeys -join ", "
        throw "Cmdlet '$($removeCmd.Name)' does not expose a recognizable software update ID parameter. All available parameters: $allParams"
    }

    if ($paramKeys -contains "Force") {
        $params["Force"] = $true
    }

    # If the cmdlet supports inline DP refresh, enable it so we don't need a separate call.
    if ($paramKeys -contains "RefreshDistributionPoint") {
        $params["RefreshDistributionPoint"] = $true
        $script:DPRefreshHandledByRemoval = $true
    }

    if ($paramKeys -contains "WhatIf") {
        $params["WhatIf"] = [bool]$WhatIfPreference
    }

    & $removeCmd @params
}

function Invoke-CMDistributionRefreshCompat {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "", Justification = "Wrapper forwards WhatIf to Configuration Manager cmdlets.")]
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageId
    )

    # Enumerate every DP currently holding this package via WMI and log them all.
    $namespace = "root\sms\site_$script:CMSiteCode"
    $dpList = @()
    try {
        $dpRows = @(Get-CimInstance -ComputerName $script:CMProviderServer -Namespace $namespace `
            -ClassName "SMS_DistributionPoint" -Filter "PackageID='$PackageId'" -ErrorAction Stop)

        foreach ($row in $dpRows) {
            # NALPath format: ["Display=\\servername\"]MSWNET:["SMS_SITE=XX"]\\servername\
            $nalPath = $row.ServerNALPath
            $serverName = if ($nalPath -match 'Display=\\\\([^"\\]+)') { $matches[1] } else { $nalPath }
            $dpList += [pscustomobject]@{
                ServerName = $serverName
                NALPath    = $nalPath
            }
        }
    }
    catch {
        Write-Log "Could not enumerate DPs via WMI: $($_.Exception.Message)" "WARN"
    }

    if ($dpList.Count -gt 0) {
        Write-Log "Found $($dpList.Count) distribution point(s) for package ${PackageId}:"
        foreach ($dp in $dpList) {
            Write-Log "  DP: $($dp.ServerName)"
        }
    }
    else {
        Write-Log "No distribution points found for package $PackageId (package may not yet be distributed)." "WARN"
    }

    $updateCmd = Get-Command -Name "Update-CMDistributionPoint" -ErrorAction SilentlyContinue
    $startCmd  = Get-Command -Name "Start-CMContentDistribution"  -ErrorAction SilentlyContinue

    # Prefer per-DP refresh so each DP is explicitly targeted and logged.
    if ($updateCmd) {
        $paramKeys   = $updateCmd.Parameters.Keys
        $pkgIdParam  = @("SoftwareUpdateDeploymentPackageId", "PackageId", "DeploymentPackageId") |
            Where-Object { $paramKeys -contains $_ } | Select-Object -First 1
        $dpNameParam = @("DistributionPointName", "DistributionPoint") |
            Where-Object { $paramKeys -contains $_ } | Select-Object -First 1

        if ($pkgIdParam -and $dpNameParam -and $dpList.Count -gt 0) {
            # Per-DP loop — each DP is explicitly targeted.
            foreach ($dp in $dpList) {
                Write-Log "  Refreshing DP: $($dp.ServerName)"
                $params = @{ $pkgIdParam = $PackageId; $dpNameParam = $dp.ServerName }
                if ($paramKeys -contains "WhatIf") { $params["WhatIf"] = [bool]$WhatIfPreference }
                & $updateCmd @params
            }
            return
        }

        if ($pkgIdParam) {
            # Package-level call — MECM queues refresh on all DPs automatically.
            Write-Log "Triggering package-level DP refresh via Update-CMDistributionPoint (targets all $($dpList.Count) DP(s))."
            $params = @{ $pkgIdParam = $PackageId }
            if ($paramKeys -contains "WhatIf") { $params["WhatIf"] = [bool]$WhatIfPreference }
            & $updateCmd @params
            return
        }
    }

    if ($startCmd) {
        $paramKeys  = $startCmd.Parameters.Keys
        $pkgIdParam = @("PackageId", "DeploymentPackageId", "SoftwareUpdateDeploymentPackageId") |
            Where-Object { $paramKeys -contains $_ } | Select-Object -First 1

        if ($pkgIdParam) {
            Write-Log "Triggering package-level DP refresh via Start-CMContentDistribution (targets all $($dpList.Count) DP(s))."
            $params = @{ $pkgIdParam = $PackageId }
            if ($paramKeys -contains "WhatIf") { $params["WhatIf"] = [bool]$WhatIfPreference }
            & $startCmd @params
            return
        }
    }

    throw "No compatible distribution refresh cmdlet found. Tried: Update-CMDistributionPoint, Start-CMContentDistribution"
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet("INFO","WARN","ERROR")]
        [string]$Level = "INFO"
    )
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Write-Host $line

    $logDirectory = Split-Path -Path $LogPath -Parent
    if ($logDirectory -and -not (Test-Path -LiteralPath $logDirectory)) {
        New-Item -Path $logDirectory -ItemType Directory -Force -WhatIf:$false | Out-Null
    }

    Add-Content -LiteralPath $LogPath -Value $line -WhatIf:$false
}

function Connect-CMSite {
    param(
        [string]$ProviderServer,
        [string]$Code
    )

    $modulePath = Join-Path (Split-Path $env:SMS_ADMIN_UI_PATH) "ConfigurationManager.psd1"
    if (-not (Test-Path $modulePath)) {
        throw "ConfigurationManager.psd1 not found. Run this on a machine with the MECM console installed."
    }

    Import-Module $modulePath -Force

    if ([string]::IsNullOrWhiteSpace($Code)) {
        $provider = Get-CimInstance -Namespace "root\sms" -ClassName SMS_ProviderLocation -ComputerName $ProviderServer |
            Where-Object { $_.ProviderForLocalSite -eq $true } |
            Select-Object -First 1

        if (-not $provider) {
            throw "Could not auto-detect SiteCode from provider server $ProviderServer."
        }

        $Code = $provider.SiteCode
    }

    if (-not (Get-PSDrive -Name $Code -PSProvider CMSite -ErrorAction SilentlyContinue)) {
        New-PSDrive -Name $Code -PSProvider CMSite -Root $ProviderServer | Out-Null
    }

    Set-Location "$Code`:\"
    $script:CMSiteCode = $Code
    $script:CMProviderServer = $ProviderServer
    return $Code
}

function Get-CIIdsFromPackageWmi {
    param(
        [string]$PackageId
    )

    $namespace = "root\sms\site_$script:CMSiteCode"
    $ciIds = [System.Collections.Generic.HashSet[int]]::new()

    # Preferred direct mapping class if available.
    try {
        $direct = Get-CimInstance -ComputerName $script:CMProviderServer -Namespace $namespace -ClassName "SMS_CIContentPackage" -Filter "PackageID='$PackageId'" -ErrorAction Stop
        foreach ($row in @($direct)) {
            if ($null -ne $row.CI_ID) {
                [void]$ciIds.Add([int]$row.CI_ID)
            }
        }
    }
    catch {
        # Class may not exist in older environments; continue with content join fallback.
    }

    if ($ciIds.Count -gt 0) {
        return @($ciIds)
    }

    # Fallback: PackageID -> ContentID -> CI_ID
    try {
        $packageContent = Get-CimInstance -ComputerName $script:CMProviderServer -Namespace $namespace -ClassName "SMS_PackageToContent" -Filter "PackageID='$PackageId'" -ErrorAction Stop
        $contentIds = @($packageContent | Where-Object { $null -ne $_.ContentID } | Select-Object -ExpandProperty ContentID -Unique)

        if ($contentIds.Count -eq 0) {
            return @()
        }

        $chunkSize = 400
        for ($i = 0; $i -lt $contentIds.Count; $i += $chunkSize) {
            $chunk = @($contentIds[$i..([Math]::Min($i + $chunkSize - 1, $contentIds.Count - 1))])
            $inClause = ($chunk | ForEach-Object { [string]$_ }) -join ","
            $query = "SELECT CI_ID FROM SMS_CIToContent WHERE ContentID IN ($inClause)"
            $ciRows = Get-CimInstance -ComputerName $script:CMProviderServer -Namespace $namespace -Query $query -ErrorAction Stop

            foreach ($row in @($ciRows)) {
                if ($null -ne $row.CI_ID) {
                    [void]$ciIds.Add([int]$row.CI_ID)
                }
            }
        }
    }
    catch {
        throw "Unable to resolve CI_ID membership for deployment package '$PackageId' via WMI/CIM fallback. $($_.Exception.Message)"
    }

    return @($ciIds)
}

function Get-SoftwareUpdateMetadataByCiIdWmi {
    param(
        [int[]]$CiIds
    )

    if (-not $CiIds -or $CiIds.Count -eq 0) {
        return @()
    }

    $namespace = "root\sms\site_$script:CMSiteCode"
    $updates = @()
    $chunkSize = 400

    for ($i = 0; $i -lt $CiIds.Count; $i += $chunkSize) {
        $chunk = @($CiIds[$i..([Math]::Min($i + $chunkSize - 1, $CiIds.Count - 1))])
        $inClause = ($chunk | ForEach-Object { [string]$_ }) -join ","
        $query = "SELECT CI_ID, IsSuperseded, IsExpired, DateRevised FROM SMS_SoftwareUpdate WHERE CI_ID IN ($inClause)"
        $rows = Get-CimInstance -ComputerName $script:CMProviderServer -Namespace $namespace -Query $query -ErrorAction Stop

        foreach ($row in @($rows)) {
            $updates += [pscustomobject]@{
                CI_ID        = [int]$row.CI_ID
                IsSuperseded = [bool]$row.IsSuperseded
                IsExpired    = [bool]$row.IsExpired
                DateRevised  = $row.DateRevised
            }
        }
    }

    return $updates
}

function Get-UpdatesInPackage {
    param(
        [string]$PackageName,
        [string]$PackageId
    )

    $cmd = Get-Command Get-CMSoftwareUpdate -ErrorAction Stop
    $paramKeys = $cmd.Parameters.Keys

    if ($paramKeys -contains "DeploymentPackageName") {
        return Invoke-CMCommand -Name "Get-CMSoftwareUpdate" -Parameters @{ DeploymentPackageName = $PackageName } -UseFast
    }

    if ($paramKeys -contains "DeploymentPackageId") {
        return Invoke-CMCommand -Name "Get-CMSoftwareUpdate" -Parameters @{ DeploymentPackageId = $PackageId } -UseFast
    }

    Write-Log "Get-CMSoftwareUpdate does not expose DeploymentPackageName/DeploymentPackageId in this console version. Using WMI/CIM fallback." "WARN"
    $ciIds = Get-CIIdsFromPackageWmi -PackageId $PackageId
    return Get-SoftwareUpdateMetadataByCiIdWmi -CiIds $ciIds
}

function Invoke-PackageCleanup {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "", Justification = "Function delegates state changes to wrappers that forward WhatIf.")]
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$PackageName,
        [int]$AgeDays
    )

    $pkg = Invoke-CMCommand -Name "Get-CMDeploymentPackage" -Parameters @{ Name = $PackageName; ErrorAction = "Stop" } -UseFast
    if (-not $pkg) {
        throw "Deployment package '$PackageName' was not found."
    }

    Write-Log "Found package: $($pkg.Name) ($($pkg.PackageID))."

    $updates = Get-UpdatesInPackage -PackageName $PackageName -PackageId $pkg.PackageID
    $updates = @($updates)

    Write-Log "Total updates currently in package: $($updates.Count)."

    $cutoff = (Get-Date).AddDays(-$AgeDays)
    Write-Log "Superseded cutoff date: $($cutoff.ToString('yyyy-MM-dd'))."

    $supersededOld = $updates | Where-Object {
        $_.IsSuperseded -eq $true -and
        $_.DateRevised -and
        ([datetime]$_.DateRevised -lt $cutoff)
    }

    $expired = $updates | Where-Object { $_.IsExpired -eq $true }

    $idsToRemove = @(
        ($supersededOld + $expired | Select-Object -ExpandProperty CI_ID -Unique)
    )

    Write-Log "Superseded older than $AgeDays days: $($supersededOld.Count)."
    Write-Log "Expired updates: $($expired.Count)."
    Write-Log "Unique updates to remove from package: $($idsToRemove.Count)."

    if ($idsToRemove.Count -eq 0) {
        Write-Log "Nothing to remove. No DP update required."
        return
    }

    # Remove in chunks to avoid very long parameter lists.
    $script:DPRefreshHandledByRemoval = $false
    $chunkSize = 250
    for ($i = 0; $i -lt $idsToRemove.Count; $i += $chunkSize) {
        $chunk = $idsToRemove[$i..([Math]::Min($i + $chunkSize - 1, $idsToRemove.Count - 1))]
        # Only request DP refresh on the last chunk to avoid redundant refreshes.
        $isLastChunk = ($i + $chunkSize -ge $idsToRemove.Count)
        if (-not $isLastChunk) {
            $script:DPRefreshHandledByRemoval = $false
        }
        if ($PSCmdlet.ShouldProcess($PackageName, "Remove $($chunk.Count) update(s) from deployment package")) {
            Remove-CMUpdatesFromDeploymentPackageCompat `
                -PackageName $PackageName `
                -PackageId $pkg.PackageID `
                -SoftwareUpdateIds $chunk
            Write-Log "Removed chunk of $($chunk.Count) updates from package."
        }
        else {
            Write-Log "Would remove chunk of $($chunk.Count) updates from package."
        }
    }

    if ($script:DPRefreshHandledByRemoval) {
        Write-Log "DP refresh was handled inline by the removal cmdlet (RefreshDistributionPoint)."
    }
    else {
        if ($PSCmdlet.ShouldProcess($pkg.PackageID, "Refresh deployment package content on all distribution points")) {
            Invoke-CMDistributionRefreshCompat -PackageId $pkg.PackageID
            Write-Log "Triggered DP update for package ID $($pkg.PackageID)."
        }
        else {
            Write-Log "Would trigger DP update for package ID $($pkg.PackageID)."
        }
    }

    Write-Log "Cleanup completed successfully."
}

try {
    $LogPath = Resolve-LogPath -Path $LogPath
    $resolvedSiteCode = Connect-CMSite -ProviderServer $SiteServer -Code $SiteCode
    Write-Log "Connected to site code $resolvedSiteCode on server $SiteServer."
    Invoke-PackageCleanup -PackageName $DeploymentPackageName -AgeDays $SupersededAgeDays
}
catch {
    Write-Log $_.Exception.Message "ERROR"
    throw
}
finally {
    # Optional: return to previous location if needed
}