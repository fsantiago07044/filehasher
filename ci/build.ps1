# ci/build.ps1 - Validates the version and publishes the self-contained FileHasher.exe.
# Called by .gitea/workflows/release.yml on the Windows runner.
# Keep this file ASCII: Windows PowerShell 5.1 misreads UTF-8 without a BOM.

$ErrorActionPreference = 'Stop'

# Validate the tag matches <Version> in the csproj (tag pipelines only).
if ($env:CI_COMMIT_TAG) {
  # Only plain release tags may publish; prerelease tags never run the pipeline.
  if ($env:CI_COMMIT_TAG -notmatch '^v[0-9]+\.[0-9]+\.[0-9]+$') {
    Write-Error "Tag '$env:CI_COMMIT_TAG' is not vMAJOR.MINOR.PATCH; refusing to build a release from it."
    exit 1
  }
  $tagVersion = $env:CI_COMMIT_TAG -replace '^v', ''
  $csproj     = Get-Content FileHasherApp/FileHasherApp.csproj -Raw
  $needle     = "<Version>$([regex]::Escape($tagVersion))</Version>"
  if ($csproj -notmatch $needle) {
    Write-Error ("Tag '{0}' (version '{1}') does not match <Version> in FileHasherApp.csproj. Bump the csproj <Version>, commit, then re-tag." -f $env:CI_COMMIT_TAG, $tagVersion)
    exit 1
  }
  Write-Host "Tag/csproj version match: $tagVersion"
  $version = $tagVersion
} else {
  $csproj = Get-Content FileHasherApp/FileHasherApp.csproj -Raw
  if ($csproj -match '<Version>([^<]+)</Version>') {
    $version = $matches[1]
  } else {
    Write-Error 'Could not read <Version> from FileHasherApp/FileHasherApp.csproj'
    exit 1
  }
}
# Job outputs, read by every later job as needs.build.outputs.*
"version=$version", "short_sha=$($env:CI_COMMIT_SHA.Substring(0, 8))" | Add-Content -Path $env:GITHUB_OUTPUT -Encoding ascii
Write-Host "Building FileHasher version: $version"

Push-Location FileHasherApp
dotnet publish `
  -c Release `
  -r win-x64 `
  --self-contained true `
  -p:PublishSingleFile=true `
  -p:EnableCompressionInSingleFile=true `
  -p:DebugType=embedded `
  -p:Version=$version `
  -p:Deterministic=true `
  -p:ContinuousIntegrationBuild=true `
  -p:PathMap="$($env:CI_PROJECT_DIR)=/_/"
$code = $LASTEXITCODE
Pop-Location
if ($code -ne 0) { exit $code }
