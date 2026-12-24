# C1, C6: 构建 Windows 版「一炁输入法」安装包（dist\YiQi-Windows-Setup.exe）。
$ErrorActionPreference = "Stop"

$Root = (Resolve-Path "$PSScriptRoot\..").Path
$Version = (Get-Content "$Root\VERSION" -Raw).Trim()
$BuildDir = "$Root\build\windows"
$Stage = "$BuildDir\stage"
$Runtime = if ($env:YIQI_WEASEL_RUNTIME) { $env:YIQI_WEASEL_RUNTIME } else { "$BuildDir\yiqi-runtime" }
python "$Root\windows\inputmethod\stage.py" $Runtime "$BuildDir\runtime-check"
if ($LASTEXITCODE -ne 0) { throw "Custom YiQi runtime is required" }
if (Test-Path $Stage) { Remove-Item -Recurse -Force $Stage }

New-Item -ItemType Directory -Force -Path "$BuildDir", "$Stage\data", "$Root\build\dl", "$Root\dist" | Out-Null

# 1. 准备白霜拼音与一炁补丁（含 weasel.yaml）
$RimeIceCommit = "caa8ac9d013307670f81b71b42b53b0296d3af05"
$RimeSrc = "$Root\build\src\rime-frost"
if (-not (Test-Path "$RimeSrc\.git")) {
    git clone -q https://github.com/gaboolic/rime-frost.git $RimeSrc
}
git -C $RimeSrc fetch -q --depth 1 origin $RimeIceCommit
git -C $RimeSrc checkout -q $RimeIceCommit

$RimeOut = "$BuildDir\rime-data"
if (Test-Path $RimeOut) { Remove-Item -Recurse -Force $RimeOut }
New-Item -ItemType Directory -Force -Path $RimeOut | Out-Null
$Exclude = @(".git", ".github", "others", "README.md", "AGENTS.md", "build", "cn_dicts_wb",
    "luna_pinyin.dict.yaml", "melt_eng_t9.schema.yaml",
    "rime_frost_14key.schema.yaml", "rime_frost_t9.schema.yaml", "rime_frost_stroke_t9.schema.yaml",
    "rime_frost_double_pinyin.schema.yaml", "rime_frost_double_pinyin_14key.schema.yaml",
    "rime_frost_double_pinyin_abc.schema.yaml", "rime_frost_double_pinyin_flypy_14key.schema.yaml",
    "rime_frost_double_pinyin_mspy.schema.yaml", "rime_frost_double_pinyin_sogou.schema.yaml",
    "rime_frost_double_pinyin_ziguang.schema.yaml")
Get-ChildItem -Force $RimeSrc | Where-Object { $Exclude -notcontains $_.Name } | ForEach-Object {
    Copy-Item -Recurse -Force $_.FullName "$RimeOut\$($_.Name)"
}
Copy-Item -Recurse -Force "$Root\rime\*" $RimeOut
foreach ($pair in @("default:default", "rime_frost.schema:rime_frost", "rime_frost_double_pinyin_flypy.schema:rime_frost_double_pinyin_flypy", "weasel:weasel")) {
    $parts = $pair.Split(":")
    $target = "$RimeOut\$($parts[0]).yaml"
    if (-not (Test-Path $target)) { Set-Content -Path $target -Value "" -Encoding UTF8 }
    Add-Content -Path $target -Value "`n__patch:`n  - qi_patch:/$($parts[1])`n  - $($parts[1]).custom:/patch?`n" -Encoding UTF8
}

python "$Root\scripts\prepare_rime_data.py" $RimeOut
if ($LASTEXITCODE -ne 0) { throw "Prepare Rime dictionaries failed" }

# C1, C6: 只消费通过校验的定制输入法，不回退官方程序。
python "$Root\windows\inputmethod\stage.py" $Runtime $Stage
if ($LASTEXITCODE -ne 0) { throw "Custom YiQi runtime validation failed" }
Copy-Item -Recurse -Force "$RimeOut\*" "$Stage\data\"

# The installer recursively includes data/, but enumerates top-level executables.
Copy-Item -LiteralPath "$Runtime\YiQiGlyphProbe.exe" -Destination "$Stage\data\YiQiGlyphProbe.exe"

$Manifest = Get-Content -Raw "$Stage\yiqi-runtime.json" | ConvertFrom-Json
if ((Get-FileHash "$Stage\data\YiQiGlyphProbe.exe" -Algorithm SHA256).Hash -ne $Manifest.files.'YiQiGlyphProbe.exe') {
    throw "Glyph probe runtime hash mismatch"
}

# 3. 编译 Go 版一炁设置与剪贴板同步伴侣（YiQi.exe）
$Syso = "$Root\windows\app\rsrc_windows_amd64.syso"
if (Test-Path $Syso) { throw "Resource file already exists: $Syso" }
$GeneratedResources = $false
try {
    python "$Root\windows\gen_syso.py" "$Root\windows\icons\YiQi.ico" "$Root\windows\app\yiqi.manifest" $Syso
    if ($LASTEXITCODE -ne 0) { throw "Generate YiQi PE resources failed" }
    $GeneratedResources = $true
    Push-Location "$Root\windows\app"
    try {
        $env:GOOS = "windows"
        $env:GOARCH = "amd64"
        $env:CGO_ENABLED = "0"
        go build -ldflags "-H=windowsgui -s -w -X main.version=$Version" -o "$Stage\YiQi.exe" .
        if ($LASTEXITCODE -ne 0) { throw "Build YiQi.exe failed" }
        if (-not (Test-Path "$Stage\YiQi.exe")) { throw "YiQi.exe was not created at $Stage\YiQi.exe" }
    } finally {
        Pop-Location
    }
} finally {
    if ($GeneratedResources) { Remove-Item -LiteralPath $Syso -Force -ErrorAction SilentlyContinue }
}

# C6: 共享设置页 desktop-ui（WebView2 加载，ADR-001），不含说明文档
$UiStage = "$Stage\desktop-ui"
New-Item -ItemType Directory -Force -Path $UiStage | Out-Null
Get-ChildItem -Force "$Root\desktop-ui" | Where-Object { $_.Extension -ne ".md" } | ForEach-Object {
    Copy-Item -Recurse -Force $_.FullName "$UiStage\$($_.Name)"
}
if (-not (Test-Path "$UiStage\index.html")) { throw "desktop-ui is missing" }

# 4. 使用 NSIS 打包安装程序
makensis /INPUTCHARSET UTF8 /V2 "/DSTAGE_DIR=$Stage" "/DDIST_DIR=$Root\dist" "/DICON_FILE=$Root\windows\icons\YiQi.ico" "$Root\windows\installer\yiqi.nsi"
if ($LASTEXITCODE -ne 0) { throw "NSIS packaging failed" }
Write-Host "Built: $Root\dist\YiQi-Windows-Setup.exe"
