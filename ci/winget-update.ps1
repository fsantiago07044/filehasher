# ci/winget-update.ps1 - Submits the release to microsoft/winget-pkgs.
# Called by .gitea/workflows/release.yml on the Windows runner.
# Keep this file ASCII: Windows PowerShell 5.1 misreads UTF-8 without a BOM.

$ErrorActionPreference = 'Stop'

if (-not $env:WINGET_PAT) {
  Write-Error "WINGET_PAT is not set. It is a repository Actions secret; see ci/README.md."
  exit 1
}
if (-not (Test-Path $env:WINGETCREATE)) {
  Write-Error "wingetcreate not found at $env:WINGETCREATE - one-time install in ci/README.md section 1c."
  exit 1
}

# Self-heal a missing WinGetUtil.dll (wingetcreate's native manifest
# validator; NOT bundled into the standalone exe) by downloading it into
# the job workspace and putting that dir on PATH, which native P/Invoke
# resolution searches. A rebuilt runner missing the ci/README 1c step
# then still works. Its OTHER prerequisite, the VC++ x64 runtime, needs
# an Administrator install and cannot be self-healed here; see 1c.
$toolsDll = Join-Path (Split-Path $env:WINGETCREATE) 'WinGetUtil.dll'
if (-not (Test-Path $toolsDll)) {
  Write-Host "WinGetUtil.dll not found next to wingetcreate; fetching into job workspace"
  $v = '1.29.280'
  Invoke-WebRequest "https://api.nuget.org/v3-flatcontainer/microsoft.windowspackagemanager.utils/$v/microsoft.windowspackagemanager.utils.$v.nupkg" -OutFile wpm-utils.zip
  Expand-Archive wpm-utils.zip wpm-utils -Force
  New-Item -ItemType Directory -Force wingetutil | Out-Null
  Copy-Item wpm-utils\runtimes\win-x64\native\WinGetUtil.dll wingetutil\
  $env:Path = "$pwd\wingetutil;$env:Path"
}

$url = "https://github.com/fsantiago07044/filehasher/releases/download/v$($env:VERSION)/FileHasher-$($env:VERSION).msi"

Write-Host "Generating winget manifests for $($env:PACKAGE_ID) $($env:VERSION)"
Write-Host "Installer URL: $url"
& $env:WINGETCREATE update $env:PACKAGE_ID --version $env:VERSION --urls $url --out winget-out --token $env:WINGET_PAT
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$manifestDir = "winget-out\manifests\f\FSPProductions\FileHasher\$($env:VERSION)"
if (-not (Test-Path $manifestDir)) {
  Write-Error "Expected manifest directory not found: $manifestDir"
  exit 1
}

# Patch version-specific locale fields carried over from the previous
# version's merged manifest. ReleaseNotes is REPLACED (not dropped) with
# this release's summary from winget/release-notes.txt: the winget-pkgs
# validation bot flags a version that removes a property the published
# previous version had ("Missing property ReleaseNotes", seen on the
# v0.3.1 PR). The file's first line must be the current tag (a staleness
# gate, so a forgotten update fails loudly instead of submitting the
# previous release's notes); the remaining non-blank lines are joined
# into the single-line note. Assumes single-line manifest values, which
# is what our manifests use.
$notesFile = 'winget/release-notes.txt'
if (-not (Test-Path $notesFile)) {
  Write-Error "winget/release-notes.txt not found; it must be updated as part of every release commit (see ci/README.md, Releasing a new version)."
  exit 1
}
$nf = @(Get-Content $notesFile -Encoding UTF8 | Where-Object { $_.Trim() })
if ($nf.Count -lt 2 -or $nf[0].Trim() -ne "v$($env:VERSION)") {
  Write-Error "winget/release-notes.txt is stale: first line is '$($nf[0])', expected 'v$($env:VERSION)'. Update it as part of the release commit (see ci/README.md, Releasing a new version)."
  exit 1
}
$releaseNotes = (($nf | Select-Object -Skip 1) -join ' ') -replace "'", "''"

$locale = Join-Path $manifestDir "$($env:PACKAGE_ID).locale.en-US.yaml"
if (Test-Path $locale) {
  $patched  = @()
  $hadNotes = $false
  foreach ($line in Get-Content $locale) {
    if ($line -match '^ReleaseNotes:') {
      $patched += "ReleaseNotes: '$releaseNotes'"
      $hadNotes = $true
    } elseif ($line -match '^ReleaseNotesUrl:') {
      if (-not $hadNotes) {
        $patched += "ReleaseNotes: '$releaseNotes'"
        $hadNotes = $true
      }
      $patched += "ReleaseNotesUrl: https://github.com/fsantiago07044/filehasher/releases/tag/v$($env:VERSION)"
    } else {
      $patched += $line
    }
  }
  Set-Content -Path $locale -Value $patched -Encoding utf8
  Write-Host "Patched version-specific locale fields in $locale"
}

Write-Host "Submitting PR to microsoft/winget-pkgs"
& $env:WINGETCREATE submit --token $env:WINGET_PAT $manifestDir
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
