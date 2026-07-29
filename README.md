# Cleanup-ADRPackage

![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-blue?logo=powershell)
![Platform](https://img.shields.io/badge/platform-Windows-lightgrey)
![License](https://img.shields.io/badge/license-MIT-green)

Remove expired and long-superseded software updates from a MECM deployment package, then refresh distribution points — all in one script.

This script was generated with the assistance of AI and was reviewed and verified by Pablo A.

## How it works

Connects to a MECM site, enumerates updates in the target deployment package, and removes any that are:

- **expired** (`IsExpired = $true`), or
- **superseded** and last revised more than `SupersededAgeDays` ago (default 90)

Automatically triggers a DP content refresh after cleanup. Works across MECM console versions by probing for supported cmdlets and falling back to WMI/CIM when needed.

## Requirements

| Requirement | Detail |
| --- | --- |
| OS | Windows |
| Shell | Windows PowerShell 5.1+ |
| Software | MECM console installed locally |
| Permissions | Read deployment packages; modify software update deployment packages |

## Parameters

| Parameter | Required | Default | Description |
| --- | --- | --- | --- |
| `SiteServer` | Yes | — | MECM provider server hostname. |
| `SiteCode` | No | auto-detect | Site code; detected from `SiteServer` if omitted. |
| `DeploymentPackageName` | Yes | — | Name of the deployment package to clean. |
| `SupersededAgeDays` | No | `90` | Minimum age (days) for a superseded update to be removed. |
| `LogPath` | No | `MECM-ADR-PackageCleanup.log` | Log file path. Relative paths resolve to the script directory. |

## Usage

```powershell
# Minimal — auto-detect site code, 90-day supersedence window
.\Cleanup-ADRPackage.ps1 -SiteServer "CM01.contoso.com" `
                         -DeploymentPackageName "Windows 11 ADR Package"

# Custom age threshold
.\Cleanup-ADRPackage.ps1 -SiteServer "CM01.contoso.com" -SiteCode "P01" `
                         -DeploymentPackageName "Windows 11 ADR Package" `
                         -SupersededAgeDays 120

# Dry run — preview removals without making changes
.\Cleanup-ADRPackage.ps1 -SiteServer "CM01.contoso.com" `
                         -DeploymentPackageName "Windows 11 ADR Package" -WhatIf

# Custom log path
.\Cleanup-ADRPackage.ps1 -SiteServer "CM01.contoso.com" `
                         -DeploymentPackageName "Windows 11 ADR Package" `
                         -LogPath "C:\Logs\Cleanup-ADRPackage.log"
```

## License

[MIT](LICENSE)
