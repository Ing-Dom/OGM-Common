# This script maintains release/data/openknx-release.json, a machine readable
# description of the release next to content.xml. It is called in three steps:
#    Build-ReleaseJson.ps1 Init -AppRelease <appRelease> -EtsXml <src/xml-file>
#        from Build-Release-Preprocess.ps1, creates the file
#    Build-ReleaseJson.ps1 AddProduct -PioEnv <pio-environment> -ProductName <product-name> ...
#        from Build-Step.ps1, appends one firmware build to "binaries"
#    Build-ReleaseJson.ps1 Finish -Version <app-version>
#        from Build-Release-Postprocess.ps1, adds appId, version and build time
#    Build-ReleaseJson.ps1 Check [-EtsXml <src/xml-file>]
#        started by the developer, runs the checks of Init without a build and writes nothing:
#        for the given xml or every xml in src/ with op:ETS, AppId from op:ETS
#
# A release always belongs to one variant, identified by its AppId (MAIN_OpenKnxId << 8 |
# MAIN_ApplicationNumber in include/knxprod.h). A variant has a type ("release" or "dev") and
# is shown like in the ETS as ProductName + BuildSuffixText; buildSuffixText is taken from op:ETS
# of the ETS xml. Beta is not a variant but the state of a version, marked by ApplicationName
# ending with "-Beta" in op:ETS.
#
# If the project contains openknx-app.json, the application whose variants contain the AppId is
# embedded as "application" (without the header and without variants) and the type is taken
# from its variant, i.e.
#    "name": "RaumController", "productName": "RaumController", ...
#    "variants": { "0xA012": { "type": "release" }, "0xA011": { "type": "dev" } }
# A repository with several applications lists them in "applications" instead. Without
# openknx-app.json, or if it has errors, there is no "application": productName is taken from
# op:ETS and the type from BuildSuffix (ending with "-Dev" = dev, otherwise release), or from
# -AppRelease if op:ETS is not readable.
#
# Problems are reported as ERROR (openknx-release.json is written without "application") or
# WARNING (data is written, but contradicts op:ETS or the rules). This script never fails a build.
#
# This file does not require any changes and is project-independent.

param (
  [Parameter(Mandatory = $true, Position = 0)]
  [ValidateSet("Init", "AddProduct", "Finish", "Check")]
  [string]$Step,

  # Init, Check
  [string]$AppRelease,
  [string]$EtsXml,

  # AddProduct
  [string]$PioEnv,
  [string]$ProductName,
  [string]$Processor,
  [string]$FeatureSet,
  [string]$FirmwareDir,
  [string]$FirmwareName,
  [string]$OtaName,
  [switch]$WithIP,
  [switch]$WithTP,

  # Finish
  [string]$Version,

  [string]$ProjectDir
)

$ErrorActionPreference = "Stop"

$releaseJson = "release/data/openknx-release.json"
$buildInfo = ".pio/build/$PioEnv/openknx-build.json"
$knxprodHeader = "include/knxprod.h"
$appJson = "openknx-app.json"
$devicesDir = "lib/OGM-HardwareConfig/devices"
$srcDir = "src"
if (![string]::IsNullOrEmpty($ProjectDir)) {
  $releaseJson = Join-Path $ProjectDir $releaseJson
  $buildInfo = Join-Path $ProjectDir $buildInfo
  $knxprodHeader = Join-Path $ProjectDir $knxprodHeader
  $appJson = Join-Path $ProjectDir $appJson
  $devicesDir = Join-Path $ProjectDir $devicesDir
  $srcDir = Join-Path $ProjectDir $srcDir
  if (![string]::IsNullOrEmpty($EtsXml)) { $EtsXml = Join-Path $ProjectDir $EtsXml }
}
$appIdSource = $knxprodHeader

function Write-Warn($text) {
  Write-Host "WARNING: $text" -ForegroundColor Yellow
}

function Write-Err($text) {
  Write-Host "ERROR: $text" -ForegroundColor Red
  Write-Host "       openknx-release.json gets no application data" -ForegroundColor Red
}

function Read-ReleaseJson {
  return Get-Content -Path $releaseJson -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Write-ReleaseJson($content) {
  # UTF-8 without BOM, independent of the PowerShell version
  $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($releaseJson)
  $text = ($content | ConvertTo-Json -Depth 10) + "`n"
  [System.IO.File]::WriteAllText($path, $text, [System.Text.UTF8Encoding]::new($false))
}

# returns the numeric value of a #define from include/knxprod.h or $null
function Get-KnxprodDefine($name) {
  if (Test-Path -Path $knxprodHeader -PathType Leaf) {
    $line = Select-String -Path $knxprodHeader -Pattern "#define $name " | Select-Object -First 1
    if ($line) { return [int]$line.ToString().Split()[-1] }
  }
  return $null
}

# returns a number of op:ETS like "0xA0" or "192", $null if not set
function Get-EtsNumber($ets, $name) {
  $value = Get-EtsValue $ets $name
  if ([string]::IsNullOrEmpty($value)) { return $null }
  if ($value.StartsWith("0x", [System.StringComparison]::OrdinalIgnoreCase)) { return [Convert]::ToInt32($value.Substring(2), 16) }
  return [int]$value
}

# returns the AppId (OpenKnxId << 8 | ApplicationNumber) from include/knxprod.h, for Check from op:ETS, or $null
function Get-AppId($ets) {
  if ($Step -eq "Check") {
    $openKnxId = Get-EtsNumber $ets "OpenKnxId"
    $appNumber = Get-EtsNumber $ets "ApplicationNumber"
  }
  else {
    $openKnxId = Get-KnxprodDefine "MAIN_OpenKnxId"
    $appNumber = Get-KnxprodDefine "MAIN_ApplicationNumber"
  }
  if ($null -eq $openKnxId -or $null -eq $appNumber) { return $null }
  return ($openKnxId -shl 8) -bor $appNumber
}

# returns the attributes of op:ETS from the ETS xml as hashtable or $null
function Get-EtsAttributes {
  if ([string]::IsNullOrEmpty($EtsXml) -or !(Test-Path -Path $EtsXml -PathType Leaf)) { return $null }
  $xml = New-Object System.Xml.XmlDocument
  $xml.Load($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($EtsXml))
  $ns = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
  $ns.AddNamespace("op", "http://github.com/OpenKNX/OpenKNXproducer")
  $node = $xml.SelectSingleNode("//op:ETS", $ns)
  if ($null -eq $node) { return $null }
  $result = @{}
  foreach ($attribute in $node.Attributes) { $result[$attribute.Name] = $attribute.Value }
  return $result
}

# returns an attribute of op:ETS, "" if not set, $null if op:ETS is unknown or the value is a placeholder
function Get-EtsValue($ets, $name) {
  if ($null -eq $ets) { return $null }
  $value = $ets[$name]
  if ($null -eq $value) { return "" }
  if ($value.Contains("%")) { return $null }
  return $value
}

# returns the type derived from a BuildSuffix or appRelease: ending with "dev" = dev, otherwise release
function Get-TypeOf($text) {
  if ($text.EndsWith("dev", [System.StringComparison]::OrdinalIgnoreCase)) { return "dev" }
  return "release"
}

# returns $true if ApplicationName of op:ETS (default ProductName) ends with "-Beta", $null if unknown
function Get-BetaState($ets) {
  $applicationName = Get-EtsValue $ets "ApplicationName"
  if ($applicationName -eq "") { $applicationName = Get-EtsValue $ets "ProductName" }
  if ([string]::IsNullOrEmpty($applicationName)) { return $null }
  return $applicationName.EndsWith("-Beta", [System.StringComparison]::OrdinalIgnoreCase)
}

# returns the AppIds of the variants of an application as @{ <int> = <variant> }
function Get-Variants($application) {
  $result = @{}
  if ($application.variants) {
    foreach ($property in $application.variants.PSObject.Properties) {
      try { $result[[Convert]::ToInt32($property.Name, 16)] = $property.Value }
      catch { Write-Warn "variant '$($property.Name)' in $appJson is not an AppId like 0xA012" }
    }
  }
  return $result
}

# returns @{ type; application } for the application in openknx-app.json whose variants contain the
# AppId of include/knxprod.h, or $null after an ERROR; reports deviations from op:ETS as warnings
function Get-AppVariant($ets) {
  try { $app = Get-Content -Path $appJson -Raw -Encoding UTF8 | ConvertFrom-Json }
  catch { Write-Err "$appJson is no valid JSON: $_"; return $null }
  $applications = @($app)
  if ($null -ne $app.applications) { $applications = @($app.applications) }
  $appId = Get-AppId $ets
  if ($null -eq $appId) {
    Write-Err "OpenKnxId/ApplicationNumber not found in $appIdSource, the variant in $appJson is unknown"
    return $null
  }
  $appIdText = "0x{0:X4}" -f $appId

  # several applications: name unique, every AppId in exactly one application
  $names = @{}
  $owner = @{}
  foreach ($application in $applications) {
    if ($application.name) {
      if ($names.ContainsKey($application.name)) { Write-Err "name '$($application.name)' occurs twice in $appJson"; return $null }
      $names[$application.name] = $true
    }
    foreach ($id in (Get-Variants $application).Keys) {
      if ($owner.ContainsKey($id)) { Write-Err ("AppId 0x{0:X4} occurs in more than one application in $appJson" -f $id); return $null }
      $owner[$id] = $application
    }
  }
  if (!$owner.ContainsKey($appId)) {
    Write-Err "AppId $appIdText from $appIdSource is missing in variants of $appJson"
    return $null
  }
  $selected = $owner[$appId]
  $variant = (Get-Variants $selected)[$appId]
  foreach ($field in @("name", "productName")) {
    if ([string]::IsNullOrEmpty($selected.$field)) { Write-Err "$appJson has no $field"; return $null }
  }
  $variantType = $variant.type
  if ([string]::IsNullOrEmpty($variantType)) { Write-Err "$appJson has no type for variant $appIdText"; return $null }
  if ($variantType -eq "beta") {
    Write-Err "type 'beta' of variant $appIdText in ${appJson}: beta is not a variant, mark the version by ApplicationName ending with '-Beta' in op:ETS"
    return $null
  }
  if (@("release", "dev") -cnotcontains $variantType) { Write-Err "type '$variantType' of variant $appIdText in $appJson is not release or dev"; return $null }
  foreach ($property in $variant.PSObject.Properties) {
    if ($property.Name -cne "type") {
      Write-Warn "unknown field '$($property.Name)' of variant $appIdText in ${appJson}: name and text of a variant are BuildSuffix and BuildSuffixText in op:ETS"
    }
  }
  if ($null -eq $ets) {
    Write-Err "op:ETS not found in '$EtsXml', beta state and buildSuffixText unknown"
    return $null
  }

  # application data: everything but the header and the variants
  $application = [ordered]@{}
  foreach ($property in $selected.PSObject.Properties) {
    if (@('$schema', 'OpenKnxContentType', 'OpenKnxFormatVersion', 'variants') -notcontains $property.Name) {
      $application[$property.Name] = $property.Value
    }
  }

  # ETS shows ProductName with BuildSuffixText; BuildSuffix ends with "-Dev" exactly for type dev
  $productName = Get-EtsValue $ets "ProductName"
  if ($productName -and $productName -cne $selected.productName) {
    Write-Warn "ProductName '$productName' in $EtsXml differs from productName '$($selected.productName)' in $appJson"
  }
  $buildSuffix = Get-EtsValue $ets "BuildSuffix"
  if ($null -ne $buildSuffix -and (Get-TypeOf $buildSuffix) -ne $variantType) {
    Write-Warn "BuildSuffix '$buildSuffix' in $EtsXml does not match type '$variantType' of variant $appIdText in ${appJson}: it ends with '-Dev' exactly for type dev"
  }
  return @{ type = $variantType; application = $application }
}

# reads op:ETS of $EtsXml and openknx-app.json, checks them and returns the content of openknx-release.json
function New-Release {
  $ets = $null
  try { $ets = Get-EtsAttributes }
  catch { Write-Warn "op:ETS in '$EtsXml' could not be read: $_" }
  $variant = $null
  if (Test-Path -Path $appJson -PathType Leaf) {
    try { $variant = Get-AppVariant $ets }
    catch { $variant = $null; Write-Err "$appJson could not be evaluated: $_" }
  }
  $release = [ordered]@{ OpenKnxContentType = "OpenKNX/Release"; OpenKnxFormatVersion = "v0.1.0" }
  if ($null -eq $variant) {
    $productName = Get-EtsValue $ets "ProductName"
    if ($productName) { $release.productName = $productName }
  }
  $buildSuffix = Get-EtsValue $ets "BuildSuffix"
  if ($buildSuffix -ieq "-Beta") {
    Write-Warn "BuildSuffix '-Beta' in ${EtsXml}: beta is not a variant. Mark a beta version by ApplicationName ending with '-Beta' in op:ETS; mark a separate variant (own AppId) by BuildSuffix '-Dev' or its type in $appJson, otherwise it gets type release"
  }
  if ($variant) { $release.type = $variant.type }
  elseif ($null -ne $buildSuffix) { $release.type = Get-TypeOf $buildSuffix }
  else { $release.type = Get-TypeOf "$AppRelease" }
  $buildSuffixText = Get-EtsValue $ets "BuildSuffixText"
  if ($null -ne $buildSuffixText) { $release.buildSuffixText = $buildSuffixText }
  $beta = Get-BetaState $ets
  if ($null -ne $beta) { $release.beta = $beta }
  if ($variant) { $release.application = $variant.application }
  $release.binaries = @()
  return $release
}

try {
  switch ($Step) {
    "Init" {
      Write-ReleaseJson (New-Release)
      if (!(Test-Path -Path $devicesDir -PathType Container)) {
        Write-Host "NOTE: $devicesDir not found (older OGM-HardwareConfig), the DEVICE_IDs of the binaries are not checked"
      }
      Write-Host "Created $releaseJson" -ForegroundColor Blue
    }
    "AddProduct" {
      $product = [ordered]@{ name = $ProductName }
      # device identity as resolved by scripts/pio/prepare.py during the firmware build
      if (Test-Path -Path $buildInfo -PathType Leaf) {
        $info = Get-Content -Path $buildInfo -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($info.deviceId) { $product.deviceId = $info.deviceId }
        if ($info.deviceName) { $product.deviceName = $info.deviceName }
        if ($info.deviceNr) { $product.deviceNr = $info.deviceNr }
      }
      if (!$product.Contains("deviceId")) {
        Write-Warn "no DEVICE_ID known for $PioEnv, $ProductName is listed without deviceId in $releaseJson"
      }
      elseif ((Test-Path -Path $devicesDir -PathType Container) -and !(Test-Path -Path (Join-Path $devicesDir "$($product.deviceId).json") -PathType Leaf)) {
        Write-Warn "DEVICE_ID '$($product.deviceId)' of $ProductName ($PioEnv) is not registered in $devicesDir"
      }
      $product.processor = $Processor
      $product.featureSet = $FeatureSet
      $upload = @("usb")
      if ($WithIP) { $upload += "ota" }
      if ($WithTP) { $upload += "knx" }
      $product.upload = $upload
      $product.firmware = "$FirmwareDir/$FirmwareName"
      if ($WithIP) { $product.ota = "$FirmwareDir/$OtaName" }
      $release = Read-ReleaseJson
      $release.binaries = @($release.binaries) + @($product)
      Write-ReleaseJson $release
    }
    "Finish" {
      $json = Read-ReleaseJson
      $release = [ordered]@{ OpenKnxContentType = $json.OpenKnxContentType; OpenKnxFormatVersion = $json.OpenKnxFormatVersion }
      $appId = Get-AppId
      if ($null -ne $appId) {
        $release.appId = "0x{0:X4}" -f $appId
      }
      else {
        Write-Warn "MAIN_OpenKnxId/MAIN_ApplicationNumber not found in $knxprodHeader, $releaseJson has no appId"
      }
      foreach ($field in @("productName", "type", "buildSuffixText", "beta")) {
        if ($null -ne $json.$field) { $release.$field = $json.$field }
      }
      $release.version = $Version
      $release.built = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
      if ($null -ne $json.application) { $release.application = $json.application }
      $release.binaries = @($json.binaries)
      Write-ReleaseJson $release
      Write-Host "Finished $releaseJson" -ForegroundColor Blue
    }
    "Check" {
      $xmlFiles = @($EtsXml)
      if ([string]::IsNullOrEmpty($EtsXml)) {
        $xmlFiles = @(Get-ChildItem -Path $srcDir -Filter "*.xml" -ErrorAction SilentlyContinue | Where-Object { Select-String -Path $_.FullName -Pattern "<op:ETS" -Quiet } | ForEach-Object { "$srcDir/$($_.Name)" })
        if ($xmlFiles.Count -eq 0) { Write-Host "NOTE: no xml with op:ETS found in $srcDir" }
      }
      if (!(Test-Path -Path $appJson -PathType Leaf)) {
        Write-Host "NOTE: $appJson not found, only BuildSuffix '-Beta' is checked"
      }
      foreach ($xmlFile in $xmlFiles) {
        $EtsXml = $xmlFile
        $appIdSource = "op:ETS of $EtsXml"
        Write-Host "Checking $EtsXml" -ForegroundColor Blue
        $null = New-Release
      }
    }
  }
}
catch {
  Write-Host "WARNING: $Step of $releaseJson failed: $_" -ForegroundColor Yellow
}
