# ci/package-msi.ps1 - Wraps the signed exe in an MSI with WiX and runs ICE validation.
# Called by .gitea/workflows/release.yml on the Windows runner.
# Keep this file ASCII: Windows PowerShell 5.1 misreads UTF-8 without a BOM.

$ErrorActionPreference = 'Stop'

if ($env:CI_COMMIT_TAG) {
  $basename = "FileHasher-$env:VERSION"
} else {
  $basename = "FileHasher-$env:VERSION-build.$env:CI_COMMIT_SHORT_SHA"
}
$signedExe = "signed-out/$basename.exe"
if (-not (Test-Path $signedExe)) {
  Write-Error "Signed exe not found at $signedExe (sign-stage artifact missing?)"
  exit 1
}
New-Item -ItemType Directory -Force msi-out | Out-Null

# MSI ProductVersion must be purely numeric - Windows Installer rejects
# semver prerelease labels (WIX1148 / ICE24). A prerelease version maps
# to a 4th (revision) field instead: 0.5.0-beta.1 -> 0.5.0.1. The
# revision is ignored by Windows Installer's version comparisons (so beta
# and final are the SAME version to MajorUpgrade - uninstall a beta MSI
# before installing the same-numbered release), but it keeps the beta
# visibly distinct in Apps & Features / MSI properties. The full semver
# string still flows into filenames and the MSI's display strings.
#
# Only reachable from a manual "Run workflow" run, since prerelease
# tags deliberately create no pipeline at all (see the workflow rules):
# betas are built and tested by hand, and only proper release tags
# publish. On that path VERSION comes from <Version> in the csproj, so a
# csproj reading 0.5.0-beta.2 lands here.
#
# The revision is taken from the trailing number of the prerelease label
# so successive betas differ: beta.1 -> .1, beta.2 -> .2, rc.1 -> .1.
# Hardcoding .1 (as this did until 0.5.0) gave every beta of a version
# the same ProductVersion, which makes them indistinguishable in Apps &
# Features and means a later beta will not install over an earlier one.
# A label with no trailing digits falls back to .1.
$parts      = $env:VERSION -split '-', 2
$msiVersion = $parts[0]
if ($parts.Count -gt 1) {
  $rev = 1
  if ($parts[1] -match '(\d+)\s*$') { $rev = [int]$matches[1] }
  if ($rev -lt 1 -or $rev -gt 65535) {
    Write-Error "Prerelease revision $rev derived from '$($parts[1])' is outside the MSI revision range 1-65535."
    exit 1
  }
  $msiVersion = "$($parts[0]).$rev"
  Write-Host "Prerelease version $env:VERSION -> MSI ProductVersion $msiVersion"
}

Write-Host "Building MSI from installer/FileHasher.wxs"
& $env:WIX build installer/FileHasher.wxs `
  -arch x64 `
  -d Version=$msiVersion `
  -d DisplayVersion=$env:VERSION `
  -d SignedExe=$signedExe `
  -pdbtype none `
  -o "msi-out/$basename-unsigned.msi"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "Running ICE validation"
& $env:WIX msi validate "msi-out/$basename-unsigned.msi"
if ($LASTEXITCODE -ne 0) {
  Write-Error "ICE validation failed - fix installer/FileHasher.wxs before releasing."
  exit $LASTEXITCODE
}
