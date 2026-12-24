# C1, C2, C6: Build the reviewed 0.17.4 sources; official IME binaries never enter the package.
param([string]$Output = "$PSScriptRoot\..\..\build\windows\yiqi-runtime")
$ErrorActionPreference = 'Stop'
$Commit = '9cc96e20dc71b80876b12f689bb5863c76c2a7ed'
$Root = (Resolve-Path "$PSScriptRoot\..\..").Path
$Source = "$Root\build\src\yiqi-weasel"
function Check-Native([string]$Step) {
    if ($LASTEXITCODE -ne 0) { throw "$Step failed ($LASTEXITCODE)" }
}
if (Test-Path $Source) { throw "Use a clean source directory: $Source" }
git clone --config core.autocrlf=false --branch 0.17.4 --depth 1 https://github.com/rime/weasel.git $Source
Check-Native 'Clone Weasel'
if ((git -C $Source rev-parse HEAD).Trim() -ne $Commit) { throw 'Unexpected upstream commit' }
python "$PSScriptRoot\patch.py" $Source
Check-Native 'Patch Weasel'
Push-Location $Source
$PreviousClOptions = $env:_CL_
try {
    # C1: Fixed 1.13.1 SDKs match the upstream librime gitlink (1c23358).
    # Avoid get-rime.ps1: its dev mode can terminate the user's original Weasel.
    New-Item -ItemType Directory -Force "$Root\build\dl", "$Source\lib", "$Source\lib64", "$Source\output\Win32" | Out-Null
    $SdkRoots = @{}
    $SdkHashes = @{
        'x64' = '05fcf8cc2d058a0186dd9f04d6e021ad41687db50dc81e85cf655dfabfdf0009'
        'x86' = '22cb6288a5b30fd47e63ea56a5e0620c7198dbb178570da148cc33e4b589147f'
    }
    foreach ($Arch in @('x64', 'x86')) {
        $Name = "rime-1c23358-Windows-msvc-$Arch.7z"
        $Archive = "$Root\build\dl\$Name"
        if (-not (Test-Path $Archive)) {
            Invoke-WebRequest "https://github.com/rime/librime/releases/download/1.13.1/$Name" -OutFile $Archive
        }
        if ((Get-FileHash $Archive -Algorithm SHA256).Hash -ne $SdkHashes[$Arch]) {
            throw "librime SDK archive SHA256 mismatch: $Name"
        }
        $Sdk = "$Source\sdk-$Arch"
        7z x -y "-o$Sdk" $Archive | Out-Null
        Check-Native "Extract librime SDK $Arch"
        $SdkRoots[$Arch] = $Sdk
        $Machine = if ($Arch -eq 'x64') { '0x8664' } else { '0x14c' }
        python "$PSScriptRoot\runtime.py" check-sdk "$Sdk\dist\lib\rime.lib" $Machine
        Check-Native "Check $Arch COFF import library"
        python "$PSScriptRoot\runtime.py" check-pe "$Sdk\dist\lib\rime.dll" $Machine
        Check-Native "Check $Arch engine PE"
        if ($Arch -eq 'x64') {
            Copy-Item "$Sdk\dist\include\rime_*.h" "$Source\include\"
            Copy-Item "$Sdk\dist\lib\rime.lib" "$Source\lib64\"
            Copy-Item "$Sdk\dist\lib\rime.dll" "$Source\output\"
        } else {
            Copy-Item "$Sdk\dist\lib\rime.lib" "$Source\lib\"
            Copy-Item "$Sdk\dist\lib\rime.dll" "$Source\output\Win32\"
        }
    }
    foreach ($File in @('include\rime_api.h', 'lib\rime.lib', 'lib64\rime.lib', 'output\rime.dll')) {
        if (-not (Test-Path $File)) { throw "Missing librime SDK file: $File" }
    }
    python "$PSScriptRoot\runtime.py" check-sdk "$Source\lib\rime.lib" 0x14c
    Check-Native 'Check x86 SDK'
    python "$PSScriptRoot\runtime.py" check-sdk "$Source\lib64\rime.lib" 0x8664
    Check-Native 'Check AMD64 SDK'
    $env:BOOST_ROOT = "$Source\deps\boost_1_84_0"
    $BoostArchive = "$Root\build\dl\boost_1_84_0.7z"
    New-Item -ItemType Directory -Force "$Root\build\dl", "$Source\deps" | Out-Null
    if (-not (Test-Path $BoostArchive)) {
        Invoke-WebRequest 'https://archives.boost.io/release/1.84.0/source/boost_1_84_0.7z' -OutFile $BoostArchive
    }
    7z x -y "-o$Source\deps" $BoostArchive | Out-Null
    Check-Native 'Extract Boost'
    Push-Location $env:BOOST_ROOT
    try {
        # Boost 1.84 cannot detect VS 18; match b2's msvc-14.3 and MSBuild's v143.
        cmd /c bootstrap.bat vc143
        Check-Native 'Bootstrap Boost'
        foreach ($Bits in @(64, 32)) {
            & .\b2.exe "-j$env:NUMBER_OF_PROCESSORS" --with-filesystem --with-json --with-locale --with-regex --with-serialization --with-system --with-thread toolset=msvc-14.3 architecture=x86 "address-model=$Bits" variant=release link=static runtime-link=static define=BOOST_USE_WINAPI_VERSION=0x0603 stage
            Check-Native "Build Boost $Bits"
        }
    } finally { Pop-Location }
    $env:PLATFORM_TOOLSET = 'v143'
    $env:VERSION_MAJOR = '0'; $env:VERSION_MINOR = '17'; $env:VERSION_PATCH = '4'
    $env:PRODUCT_VERSION = '0.17.4.0'; $env:FILE_VERSION = '0.17.4.0'
    cscript.exe //nologo render.js weasel.props BOOST_ROOT PLATFORM_TOOLSET VERSION_MAJOR VERSION_MINOR VERSION_PATCH PRODUCT_VERSION FILE_VERSION
    Check-Native 'Render MSBuild properties'
    # Upstream comments/narrow strings are UTF-8 too; never inherit the runner's ACP.
    $env:_CL_ = "$PreviousClOptions /utf-8"
    foreach ($Platform in @('x64', 'Win32')) {
        # TSF and IME share .lib/.exp outputs on both architectures; serialize projects.
        msbuild.exe weasel.sln /m:1 /t:Build /p:Configuration=Release "/p:Platform=$Platform" /p:PlatformToolset=v143
        Check-Native "Build Weasel $Platform"
    }
    # Explicitly link the shipped Win32 Setup executable.
    msbuild.exe WeaselSetup/WeaselSetup.vcxproj /t:Build /p:Configuration=Release /p:Platform=Win32 /p:PlatformToolset=v143 "/p:SolutionDir=$Source\"
    Check-Native 'Link Release Win32 YiQiSetup'
    # C1: This fixed SDK engine is byte-identical to 0.17.4's AMD64 Lua engine.
    # No official IME installer is extracted or consumed by either packaging path.
    New-Item -ItemType Directory -Force $Output | Out-Null
    cl.exe /nologo /EHsc /O2 /MT /std:c++17 "$PSScriptRoot\glyph_probe.cpp" "/Fe:$Output\YiQiGlyphProbe.exe" dwrite.lib
    Check-Native 'Compile DirectWrite glyph probe'
    python "$PSScriptRoot\runtime.py" check-pe "$Output\YiQiGlyphProbe.exe" 0x8664
    Check-Native 'Validate AMD64 glyph probe'
    $Files = @{
        'WeaselServer.exe'='YiQiServer.exe'; 'WeaselDeployer.exe'='YiQiDeployer.exe';
        'WeaselSetup.exe'='YiQiSetup.exe'; 'weasel.dll'='yiqi.dll';
        'weaselx64.dll'='yiqix64.dll'; 'weasel.ime'='yiqi.ime'; 'weaselx64.ime'='yiqix64.ime'
    }
    foreach ($File in $Files.Keys) {
        if (-not (Test-Path "output\$File")) { throw "Missing custom output: $File" }
        Copy-Item "output\$File" "$Output\$($Files[$File])"
    }
    python "$PSScriptRoot\runtime.py" select-engine "$($SdkRoots['x64'])\dist\lib" "$Output\rime.dll"
    Check-Native 'Select fixed AMD64 Lua engine'
    Copy-Item "$Source\LICENSE.txt" "$Output\Weasel-LICENSE.txt"
    # C6: Consumers verify this manifest plus every runtime file, including the patched TSF.
    python "$PSScriptRoot\runtime.py" manifest $Output
    Check-Native 'Validate runtime PE architectures and write manifest'
    $ManifestPath = "$Output\yiqi-runtime.json"
    $Manifest = Get-Content -Raw $ManifestPath | ConvertFrom-Json
    $ProbeHash = (Get-FileHash "$Output\YiQiGlyphProbe.exe" -Algorithm SHA256).Hash.ToLowerInvariant()
    $Manifest.files | Add-Member -NotePropertyName 'YiQiGlyphProbe.exe' -NotePropertyValue $ProbeHash
    $Manifest | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 $ManifestPath
} finally {
    $env:_CL_ = $PreviousClOptions
    Pop-Location
}
Write-Host "Built custom YiQi runtime: $Output"
