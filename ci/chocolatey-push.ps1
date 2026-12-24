# ci/chocolatey-push.ps1 - Packs and pushes the release to the Chocolatey Community Repository.
# Called by .gitea/workflows/release.yml on the Windows runner.
# Keep this file ASCII: Windows PowerShell 5.1 misreads UTF-8 without a BOM.

$ErrorActionPreference = 'Stop'

if (-not $env:CHOCO_API_KEY) {
  Write-Error "CHOCO_API_KEY is not set. It is a repository Actions secret holding the community.chocolatey.org push key; see ci/README.md section 1d."
  exit 1
}
if (-not (Get-Command choco -ErrorAction SilentlyContinue)) {
  Write-Error "The Chocolatey CLI is not on PATH; one-time install in ci/README.md section 1d."
  exit 1
}

$tag     = "v$($env:VERSION)"
$msiName = "FileHasher-$($env:VERSION).msi"
$base    = "https://github.com/$($env:GITHUB_REPO)/releases/download/$tag"

# Pin the checksum to the bytes actually published, and cross-check the
# sidecar that ships next to them. Invoke-WebRequest renders a progress
# bar even to a non-interactive host, at a large cost on a 60 MB
# download, so silence it first.
$ProgressPreference = 'SilentlyContinue'
Write-Host "Downloading $base/$msiName"
# A bare Invoke-WebRequest failure here surfaces as a raw WebException
# that names no URL, and GitHub's 404 for a missing asset can arrive as
# the misleading "connection was closed unexpectedly", so say what was
# being fetched and what it usually means.
function Get-ReleaseAsset($url, $out) {
  try {
    Invoke-WebRequest $url -OutFile $out -UseBasicParsing
  } catch {
    Write-Error "Could not download $url ($($_.Exception.Message)). The GitHub Release for $tag must exist with all six assets before this job runs; mirror-github creates it, so check that job first."
    exit 1
  }
}
Get-ReleaseAsset "$base/$msiName"        $msiName
Get-ReleaseAsset "$base/$msiName.sha256" "$msiName.sha256"

$computed = (Get-FileHash $msiName -Algorithm SHA256).Hash.ToLower()
# Sidecar is `sha256sum -b` format: "<hash> *<filename>".
$sidecar  = ((Get-Content "$msiName.sha256" -TotalCount 1) -split '\s+')[0].ToLower()
if ($computed -ne $sidecar) {
  Write-Error "SHA256 mismatch on the published MSI. Sidecar says $sidecar, the downloaded file hashes to $computed."
  exit 1
}
Write-Host "SHA256 $computed (matches the published sidecar)"
# The MSI itself is not part of the package; drop the 60 MB now that it
# has been hashed.
Remove-Item $msiName, "$msiName.sha256" -Force

# Release notes, shared with winget-update. Same first-line staleness
# gate so a forgotten update fails loudly instead of publishing the
# previous release's notes.
$notesFile = 'winget/release-notes.txt'
if (-not (Test-Path $notesFile)) {
  Write-Error "winget/release-notes.txt not found; it must be updated as part of every release commit (see ci/README.md, Releasing a new version)."
  exit 1
}
$nf = @(Get-Content $notesFile -Encoding UTF8 | Where-Object { $_.Trim() })
if ($nf.Count -lt 2 -or $nf[0].Trim() -ne $tag) {
  Write-Error "winget/release-notes.txt is stale: first line is '$($nf[0])', expected '$tag'. Update it as part of the release commit (see ci/README.md, Releasing a new version)."
  exit 1
}
$prose = ($nf | Select-Object -Skip 1) -join ' '
$notes = "$prose`n`nFull release notes: https://github.com/$($env:GITHUB_REPO)/releases/tag/$tag"
# The notes land inside a nuspec element, so escape XML metacharacters.
$notes = $notes.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;')

# Stage the package: templates from chocolatey/, plus the repo's own
# LICENSE (copied rather than duplicated in the tree, so it can't drift).
if (Test-Path chocolatey-out) { Remove-Item chocolatey-out -Recurse -Force }
New-Item -ItemType Directory -Force chocolatey-out | Out-Null
Copy-Item chocolatey/* chocolatey-out -Recurse -Force
Remove-Item chocolatey-out/README.md -Force -ErrorAction SilentlyContinue

foreach ($f in Get-ChildItem chocolatey-out -Recurse -File) {
  $text = Get-Content $f.FullName -Raw -Encoding UTF8
  $text = $text.Replace('{VERSION}', $env:VERSION).Replace('{SHA256}', $computed).Replace('{RELEASE_NOTES}', $notes)
  Set-Content -Path $f.FullName -Value $text -Encoding utf8   # CPMR0054: the nuspec must be UTF-8
}

# Nothing may reach the repository with a placeholder still in it
# (CPMR0019 rejects templated values, and a stale URL would install the
# wrong version).
$left = Select-String -Path (Get-ChildItem chocolatey-out -Recurse -File).FullName -Pattern '\{VERSION\}|\{SHA256\}|\{RELEASE_NOTES\}'
if ($left) {
  $left | ForEach-Object { Write-Host $_.Line }
  Write-Error "Unsubstituted placeholders remain in the staged package."
  exit 1
}

# Catch a substitution that breaks the XML before choco pack reports it
# as a bare parser error with a line number and no context. An
# unescaped character in the release notes is the likely culprit.
try { [xml](Get-Content chocolatey-out\filehasher.nuspec -Raw) | Out-Null }
catch {
  Write-Error "The rendered nuspec is not well-formed XML: $($_.Exception.Message). Check the substituted releaseNotes for characters that need escaping."
  exit 1
}

Write-Host "Packing $($env:PACKAGE_ID) $($env:VERSION)"
choco pack chocolatey-out\filehasher.nuspec --output-directory chocolatey-out
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$nupkg = "chocolatey-out\$($env:PACKAGE_ID).$($env:VERSION).nupkg"
if (-not (Test-Path $nupkg)) {
  Write-Error "Expected package not found: $nupkg"
  exit 1
}

# Skip the push only when this version is already APPROVED, so a retry is
# a no-op rather than a 409. A version still in moderation is listed here
# too and must stay pushable: Chocolatey's documented way to deliver a
# reviewer's requested change is to push the SAME version again.
$q = "https://community.chocolatey.org/api/v2/Packages(Id='$($env:PACKAGE_ID)',Version='$($env:VERSION)')"
$published = $false
try {
  $resp = Invoke-WebRequest $q -UseBasicParsing
  if ($resp.Content -match '<d:IsApproved[^>]*>true</d:IsApproved>') {
    $published = $true
  } else {
    Write-Host "$($env:PACKAGE_ID) $($env:VERSION) is on the repository but not approved (under moderation); re-pushing the same version."
  }
} catch {
  $code = $_.Exception.Response.StatusCode.value__
  if ($code -eq 404) {
    Write-Host "$($env:PACKAGE_ID) $($env:VERSION) is not on the repository yet; pushing."
  } else {
    Write-Host "Could not determine whether $($env:PACKAGE_ID) $($env:VERSION) is published (HTTP $code); pushing anyway. A 409 from the push means it already is."
  }
}
if ($published) {
  Write-Host "$($env:PACKAGE_ID) $($env:VERSION) is already on community.chocolatey.org; skipping the push. The packed nupkg is in this job's artifacts."
  exit 0
}

choco push $nupkg --source $env:CHOCO_SOURCE --api-key $env:CHOCO_API_KEY
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
Write-Host "Pushed. Watch the review at https://community.chocolatey.org/packages/$($env:PACKAGE_ID)/$($env:VERSION)"
