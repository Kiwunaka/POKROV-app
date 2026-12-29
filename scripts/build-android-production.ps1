[CmdletBinding()]
param(
  [string]$SigningDirectory = (Join-Path ([Environment]::GetFolderPath("LocalApplicationData")) "POKROV\android-signing"),
  [string]$ApiBaseUrl = "https://app.pokrov.space",
  [string]$MtsBootstrapBoard = "",
  [string]$MtsBootstrapPublicKey = "",
  [string]$SupportSigningKeyId = $env:POKROV_SUPPORT_SIGNING_KEY_ID,
  [string]$SupportSigningPublicKey = $env:POKROV_SUPPORT_SIGNING_PUBLIC_KEY_B64,
  [string]$TransportTrustDefinesFile,
  [string]$PrivateClientDefinesFile,
  [string]$CoreRoot,
  [string]$RuntimeArtifactsPath,
  [string]$WindowsReleasePath,
  [string]$CoreArtifactDirectory,
  [string]$CandidateRankerModelPath,
  [switch]$SyncRuntime,
  [switch]$Arm64Only
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

if (-not $TransportTrustDefinesFile) {
  throw 'Android builds require -TransportTrustDefinesFile for the signed routing catalog.'
}

$transportTrustArguments = @()
if ($TransportTrustDefinesFile) {
  $transportTrustPath = (Resolve-Path -LiteralPath $TransportTrustDefinesFile -ErrorAction Stop).Path
  $transportTrustDefines = [IO.File]::ReadAllText($transportTrustPath) | ConvertFrom-Json
  $dnsIp = $null
  if (-not [Net.IPAddress]::TryParse([string]$transportTrustDefines.POKROV_WINDOWS_DNS_ADDRESS, [ref]$dnsIp) -or
      [string]$transportTrustDefines.POKROV_WINDOWS_DNS_SERVER_NAME -notmatch '^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$') {
    throw 'Android builds require the owned DNS address and TLS server name in the transport trust defines.'
  }
  $transportTrustArguments = @("--dart-define-from-file=$transportTrustPath")
}

$privateClientArguments = @()
if ($PrivateClientDefinesFile) {
  $privateClientPath = (Resolve-Path -LiteralPath $PrivateClientDefinesFile -ErrorAction Stop).Path
  $privateClientDefines = [IO.File]::ReadAllText($privateClientPath) | ConvertFrom-Json -AsHashtable
  if ($privateClientDefines['POKROV_PRIVATE_CLIENT'] -ne $true -and $privateClientDefines['POKROV_PRIVATE_CLIENT'] -ne 'true') {
    throw 'Private client defines must enable POKROV_PRIVATE_CLIENT.'
  }
  foreach ($name in @('INSTALL_ID', 'ACCOUNT_ID', 'ACCESS_TOKEN', 'REFRESH_TOKEN')) {
    if ([string]::IsNullOrWhiteSpace([string]$privateClientDefines["POKROV_PRIVATE_$name"])) {
      throw "Private client defines are missing $name."
    }
  }
  $privateClientArguments = @("--dart-define-from-file=$privateClientPath")
}

$SupportSigningKeyId = [string]$SupportSigningKeyId
$SupportSigningPublicKey = [string]$SupportSigningPublicKey
. (Join-Path $PSScriptRoot 'support-signing-pin.ps1')
$supportSigningPin = Resolve-PokrovSupportSigningPin `
  -RepositoryRoot (Split-Path -Parent $PSScriptRoot) `
  -ProvidedKeyId $SupportSigningKeyId `
  -ProvidedPublicKeyB64Url $SupportSigningPublicKey
$SupportSigningKeyId = $supportSigningPin.key_id
$SupportSigningPublicKey = $supportSigningPin.public_key_b64url
function Resolve-AndroidBuildTool {
  param([Parameter(Mandatory = $true)][string]$FileName)

  $sdkRoot = if ($env:ANDROID_SDK_ROOT) {
    $env:ANDROID_SDK_ROOT
  } elseif ($env:ANDROID_HOME) {
    $env:ANDROID_HOME
  } else {
    Join-Path ([Environment]::GetFolderPath("LocalApplicationData")) "Android\Sdk"
  }
  $buildToolsRoot = Join-Path $sdkRoot "build-tools"
  if (-not (Test-Path -LiteralPath $buildToolsRoot -PathType Container)) {
    throw "Android SDK build-tools directory was not found."
  }
  $candidates = Get-ChildItem -LiteralPath $buildToolsRoot -Directory | Sort-Object {
    try { [version]$_.Name } catch { [version]"0.0" }
  } -Descending
  foreach ($candidate in $candidates) {
    $path = Join-Path $candidate.FullName $FileName
    if (Test-Path -LiteralPath $path -PathType Leaf) {
      return $path
    }
  }
  throw "$FileName was not found in Android SDK build-tools."
}

function Set-ProcessEnvironmentValue {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [AllowNull()][string]$Value
  )
  [Environment]::SetEnvironmentVariable($Name, $Value, "Process")
}

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $RuntimeArtifactsPath) {
  $RuntimeArtifactsPath = Join-Path $repoRoot "config/runtime-artifacts.android.json"
}
. (Join-Path $PSScriptRoot 'candidate-ranker-asset.ps1')
$rankerAssetPath = Sync-PokrovCandidateRankerAsset -ModelPath $CandidateRankerModelPath -RepositoryRoot $repoRoot
$rankerAssetHash = (Get-FileHash -LiteralPath $rankerAssetPath -Algorithm SHA256).Hash
$versionParityArguments = @{ Platforms = @("android") }
if ($CoreRoot) { $versionParityArguments.CoreRoot = $CoreRoot }
if ($RuntimeArtifactsPath) { $versionParityArguments.RuntimeArtifactsPath = $RuntimeArtifactsPath }
if ($WindowsReleasePath) { $versionParityArguments.WindowsReleasePath = $WindowsReleasePath }
# A manifest also validates an already installed runtime; copying is explicit.
if ($SyncRuntime -or $CoreArtifactDirectory) {
  $syncArguments = @{ Platforms = @("android") }
  if ($CoreRoot) { $syncArguments.CoreRoot = $CoreRoot }
  if ($RuntimeArtifactsPath) { $syncArguments.RuntimeArtifactsPath = $RuntimeArtifactsPath }
  if ($CoreArtifactDirectory) { $syncArguments.CoreArtifactDirectory = $CoreArtifactDirectory }
  & (Join-Path $PSScriptRoot "sync-pokrov-core-runtime.ps1") @syncArguments
}
& (Join-Path $PSScriptRoot "check-client-version-parity.ps1") @versionParityArguments
$androidRoot = Join-Path $repoRoot "apps\android_shell"
if (-not $PrivateClientDefinesFile) {
  $googleServices = Join-Path $androidRoot 'android\app\google-services.json'
  if (-not (Test-Path -LiteralPath $googleServices -PathType Leaf)) {
    $firebaseSource = Join-Path ([Environment]::GetFolderPath("LocalApplicationData")) 'POKROV\push\firebase\google-services.json'
    if (-not (Test-Path -LiteralPath $firebaseSource -PathType Leaf)) {
      throw "Public builds require the Android Firebase configuration in the protected POKROV push folder."
    }
    [IO.File]::Copy($firebaseSource, $googleServices, $false)
  }
}
$pubspecPath = Join-Path $androidRoot "pubspec.yaml"
$pubspecText = Get-Content -Raw -LiteralPath $pubspecPath
$versionMatch = [regex]::Match($pubspecText, "(?m)^version:\s*([^\s]+)\s*$")
if (-not $versionMatch.Success) {
  throw "Could not read the Android package version from pubspec.yaml."
}
$declaredVersionParts = $versionMatch.Groups[1].Value.Split("+", 2)
if ($declaredVersionParts.Count -ne 2 -or $declaredVersionParts[1] -notmatch '^[1-9][0-9]*$') {
  throw "Android pubspec.yaml must declare a positive numeric build number."
}
$declaredVersionName = $declaredVersionParts[0]
$declaredVersionCode = $declaredVersionParts[1]
$clientRevision = ([string](& git -C $repoRoot rev-parse HEAD 2>&1)).Trim()
if ($LASTEXITCODE -ne 0 -or $clientRevision -notmatch '^[0-9a-fA-F]{40}$') {
  throw "Could not bind Android diagnostics to the client revision."
}
& git -C $repoRoot diff --quiet HEAD --
if ($LASTEXITCODE -ne 0) {
  throw "Commit tracked client changes before building revision-bound Android diagnostics."
}
$clientRevision = $clientRevision.ToLowerInvariant()
$outputDirectory = Join-Path $androidRoot "build\app\outputs\flutter-apk"
$resolvedSigningDirectory = [System.IO.Path]::GetFullPath($SigningDirectory)
$keystorePath = Join-Path $resolvedSigningDirectory "pokrov-production.p12"
$secretPath = Join-Path $resolvedSigningDirectory "pokrov-production.password.dpapi"
$metadataPath = Join-Path $resolvedSigningDirectory "pokrov-production.metadata.json"

foreach ($path in @($keystorePath, $secretPath, $metadataPath)) {
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
    throw "Android production signing is not fully configured. Missing a required local signing file."
  }
}

$metadata = Get-Content -Raw -LiteralPath $metadataPath | ConvertFrom-Json
if ($metadata.package_name -ne "space.pokrov.pokrov_android_shell" -or -not $metadata.key_alias) {
  throw "Android signing metadata does not match the canonical POKROV package."
}

$securePassword = Get-Content -Raw -LiteralPath $secretPath | ConvertTo-SecureString
$plainPassword = [System.Net.NetworkCredential]::new("", $securePassword).Password
$environmentNames = @(
  "ANDROID_SIGNING_KEY",
  "ANDROID_SIGNING_STORE_PASSWORD",
  "ANDROID_SIGNING_KEY_PASSWORD",
  "ANDROID_SIGNING_KEY_ALIAS",
  "POKROV_ALLOW_INTERNAL_BETA_DEBUG_SIGNING"
)
$previousEnvironment = @{}
foreach ($name in $environmentNames) {
  $previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, "Process")
}

try {
  Set-ProcessEnvironmentValue -Name "ANDROID_SIGNING_KEY" -Value $keystorePath
  Set-ProcessEnvironmentValue -Name "ANDROID_SIGNING_STORE_PASSWORD" -Value $plainPassword
  Set-ProcessEnvironmentValue -Name "ANDROID_SIGNING_KEY_PASSWORD" -Value $plainPassword
  Set-ProcessEnvironmentValue -Name "ANDROID_SIGNING_KEY_ALIAS" -Value ([string]$metadata.key_alias)
  Set-ProcessEnvironmentValue -Name "POKROV_ALLOW_INTERNAL_BETA_DEBUG_SIGNING" -Value $null

  Push-Location $androidRoot
  try {
    $commonBuildArguments = @(
      "build",
      "apk",
      "--release",
      "--flavor", "direct",
      "--target-platform", $(if ($Arm64Only) { "android-arm64" } else { "android-arm,android-arm64,android-x64" }),
      "--android-project-arg=pokrov.singleVersionSplitApks=true",
      "--dart-define=POKROV_API_BASE_URL=$ApiBaseUrl",
      "--dart-define=POKROV_MTS_BOOTSTRAP_BOARD=$MtsBootstrapBoard",
      "--dart-define=POKROV_MTS_BOOTSTRAP_PUBLIC_KEY=$MtsBootstrapPublicKey",
      "--dart-define=POKROV_APP_VERSION=$declaredVersionName",
      "--dart-define=POKROV_BUILD_NUMBER=$declaredVersionCode",
      "--dart-define=POKROV_GIT_REVISION=$clientRevision",
      "--dart-define=POKROV_SUPPORT_SIGNING_KEY_ID=$SupportSigningKeyId",
      "--dart-define=POKROV_SUPPORT_SIGNING_PUBLIC_KEY_B64=$SupportSigningPublicKey"
    )
    & flutter @commonBuildArguments @transportTrustArguments @privateClientArguments
    if ($LASTEXITCODE -ne 0) {
      throw "Flutter production universal and ABI APK build failed with exit code $LASTEXITCODE."
    }

  } finally {
    Pop-Location
  }
} finally {
  foreach ($name in $environmentNames) {
    Set-ProcessEnvironmentValue -Name $name -Value $previousEnvironment[$name]
  }
  $plainPassword = $null
  $securePassword = $null
}

$apksigner = Resolve-AndroidBuildTool -FileName "apksigner.bat"
$expectedFingerprint = ([string]$metadata.certificate_sha256).Replace(":", "").ToUpperInvariant()
$aapt = Resolve-AndroidBuildTool -FileName "aapt.exe"
if (-not $PrivateClientDefinesFile) {
  $aapt2 = Resolve-AndroidBuildTool -FileName "aapt2.exe"
}
$artifacts = @(
  [ordered]@{
    path = Join-Path $outputDirectory "app-direct-release.apk"
    abi = "universal"
  },
  [ordered]@{
    path = Join-Path $outputDirectory "app-arm64-v8a-direct-release.apk"
    abi = "arm64-v8a"
  },
  [ordered]@{
    path = Join-Path $outputDirectory "app-armeabi-v7a-direct-release.apk"
    abi = "armeabi-v7a"
  },
  [ordered]@{
    path = Join-Path $outputDirectory "app-x86_64-direct-release.apk"
    abi = "x86_64"
  }
)
if ($Arm64Only) {
  $artifacts = @($artifacts | Where-Object { $_.abi -in @("universal", "arm64-v8a") })
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
foreach ($artifact in $artifacts) {
  $apkPath = [string]$artifact.path
  if (-not (Test-Path -LiteralPath $apkPath -PathType Leaf)) {
    throw "An expected production APK was not produced."
  }

  if (-not $PrivateClientDefinesFile) {
    $resources = @(& $aapt2 dump resources $apkPath 2>&1 | Select-String -Pattern 'string/(google_app_id|gcm_defaultSenderId|google_api_key|project_id)\b' |
      ForEach-Object { $_.Matches[0].Groups[1].Value } | Sort-Object -Unique)
    if ($LASTEXITCODE -ne 0 -or $resources.Count -ne 4) {
      throw "The Android package is missing Firebase resources. Do not distribute this APK."
    }
  }
  $archive = [IO.Compression.ZipFile]::OpenRead($apkPath)
  try {
    $modelEntry = $archive.GetEntry('assets/flutter_assets/packages/pokrov_app_shell/assets/models/candidate-ranker-v1.bin')
    if ($null -eq $modelEntry -or $modelEntry.Length -ne 3734808) {
      throw 'Production APK is missing the bounded v1 shadow model.'
    }
    $modelStream = $modelEntry.Open()
    $digest = [Security.Cryptography.SHA256]::Create()
    try {
      $packagedHash = ([BitConverter]::ToString($digest.ComputeHash($modelStream))).Replace('-', '')
      if ($packagedHash -ne $rankerAssetHash) {
        throw 'APK shadow model differs from the selected input.'
      }
    } finally { $digest.Dispose(); $modelStream.Dispose() }
  } finally { $archive.Dispose() }

  $verificationOutput = @(& $apksigner verify --verbose --print-certs $apkPath 2>&1 | ForEach-Object { [string]$_ })
  if ($LASTEXITCODE -ne 0) {
    throw "apksigner rejected a production APK."
  }
  $verificationText = $verificationOutput -join "`n"
  if ($verificationText -match "Android Debug") {
    throw "A production APK is still signed with the Android Debug certificate."
  }
  $fingerprintMatch = [regex]::Match(
    $verificationText,
    "certificate SHA-256 digest:\s*([0-9a-fA-F]{64})"
  )
  if (-not $fingerprintMatch.Success) {
    throw "Could not read a production signer fingerprint from apksigner output."
  }
  $artifactFingerprint = $fingerprintMatch.Groups[1].Value.ToUpperInvariant()
  if ($artifactFingerprint -ne $expectedFingerprint) {
    throw "A production APK signer does not match the configured POKROV production certificate."
  }

  $badgingOutput = @(& $aapt dump badging $apkPath 2>&1 | ForEach-Object { [string]$_ })
  if ($LASTEXITCODE -ne 0) {
    throw "aapt could not inspect a production APK manifest."
  }
  $badgingText = $badgingOutput -join "`n"
  if ($badgingText -match "(?m)^application-debuggable") {
    throw "A production APK manifest is debuggable."
  }
  $packageMatch = [regex]::Match(
    $badgingText,
    "(?m)^package:\s+name='([^']+)'\s+versionCode='([^']+)'\s+versionName='([^']+)'"
  )
  if (-not $packageMatch.Success) {
    throw "Could not read a production APK package and version from aapt."
  }
  $artifactPackage = $packageMatch.Groups[1].Value
  $versionCode = $packageMatch.Groups[2].Value
  $versionName = $packageMatch.Groups[3].Value
  $nativeCodeMatch = [regex]::Match($badgingText, "(?m)^native-code:\s*(.+)$")
  $nativeAbis = @(
    [regex]::Matches($nativeCodeMatch.Groups[1].Value, "'([^']+)'") |
      ForEach-Object { $_.Groups[1].Value }
  )
  $expectedPackage = [string]$metadata.package_name + $(if ($PrivateClientDefinesFile) { '.private' } else { '' })
  if ($artifactPackage -ne $expectedPackage) {
    throw "A production APK package does not match the configured signing identity."
  }
  if ($versionName -ne $declaredVersionName) {
    throw "A production APK version does not match apps/android_shell/pubspec.yaml."
  }
  if ($versionCode -ne $declaredVersionCode) {
    throw "A production APK version code does not match apps/android_shell/pubspec.yaml."
  }
  $expectedNativeAbis = if ($Arm64Only) {
    @("arm64-v8a")
  } elseif ($artifact.abi -eq "universal") {
    @("armeabi-v7a", "arm64-v8a", "x86_64")
  } else {
    @([string]$artifact.abi)
  }
  if (@(Compare-Object -ReferenceObject $expectedNativeAbis -DifferenceObject $nativeAbis).Count -ne 0) {
    throw "A production APK native ABI set does not match its artifact label."
  }

  $apk = Get-Item -LiteralPath $apkPath
  $artifactHash = (Get-FileHash -LiteralPath $apkPath -Algorithm SHA256).Hash
  Write-Host "Android production APK built and verified." -ForegroundColor Green
  Write-Host "ABI: $($artifact.abi)"
  Write-Host "APK: $apkPath"
  Write-Host "Size: $($apk.Length) bytes"
  Write-Host "APK SHA-256: $artifactHash"
  Write-Host "Certificate SHA-256: $artifactFingerprint"
}
