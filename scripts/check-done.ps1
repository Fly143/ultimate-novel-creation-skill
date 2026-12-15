# ============================================================
# 章节 .done 客观核验（与 scripts/check-done.py 同口径）
# 【同步约定】规则源 = scripts/check-done-rules.json（单源）。
# 改规则只改 JSON，并跑 python .github/scripts/test-check-done.py 确认双入口一致。
# 标准：
# - 闭环只认空标记（size=0）；非空无效。
# - 章号：第NNN章 / 第N章。
# - 报告存在性校验（U 产出的全量审核报告须落盘）；人工证据包校验已移除。
# - 默认要求 chapter.done；-NoChapterDone 仅供流水线中途检查。
# - 检测层仅客观指标（禁词/句长分布/毒级句式，见 03_26 4.1b–4.1c）。
# 用法：
#   powershell -File scripts/check-done.ps1 -Project <书名目录> -Chapter 12
#   powershell -File scripts/check-done.ps1 -Project <书名> -Chapter 12 -SoftReport
#   powershell -File scripts/check-done.ps1 -Project <书名> -Chapter 12 -NoChapterDone
#   powershell -File scripts/check-done.ps1 -Project <书名> -Chapter 12 -AllowNonEmpty
#   powershell -File scripts/check-done.ps1 -Project <书名> -Chapter 12 -RequireTaskSheet
#   powershell -File scripts/check-done.ps1 -Project <书名> -Sweep   # 全量审计（不需要 -Chapter）
# 退出码：0=必需空标记齐且默认硬校验通过；1=失败。
# -AllowNonEmpty / -SoftReport / -NoChapterDone：闭环宣称禁止使用。
# -StrictReport / -IncludeChapterDone：兼容别名（默认已生效）。
# ============================================================
param(
    [Parameter(Mandatory = $true)][string]$Project,
    [string]$Chapter = '0',
    [switch]$IncludeChapterDone,
    [switch]$StrictReport,
    [switch]$SoftReport,
    [switch]$NoChapterDone,
    [switch]$AllowNonEmpty,
    [switch]$RequireTaskSheet,
    [switch]$Sweep
)

$enc = New-Object System.Text.UTF8Encoding($false)
# 控制台输出统一 UTF-8：GBK 控制台下 ✅/❌ 才不会变 '?'
try { [System.Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
# py 口径空白全集（str.strip 含 U+001C-U+001F；.NET 默认 Trim 不含 → 必须显式给集，防与 py 反向裁决）
$wsChars = [char[]]@(0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x1c, 0x1d, 0x1e, 0x1f, 0x20, 0x85, 0xa0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000)
# fail-closed：读盘/解析错误必须中止并 rc1，禁止吞错继续（目录当报告等场景不得 exit0 放行）
# 参数错误收敛：纯 ASCII 十进制（[long] 会把 "1e3"/"+5"/"0x10"/" 5"/"" 静默转换，与 py _i64 反向裁决）
if (-not $Sweep) {
    if ($Chapter -notmatch '^-?[0-9]+$') { [Console]::Out.WriteLine('❌ 参数错误：章节号须为纯 ASCII 十进制整数（对齐 py _i64）'); exit 1 }
    $ChapterRaw = $Chapter  # param([string]) 类型约束会把赋值回炉成 String，先存原值再解约束重赋
    Remove-Variable -Name Chapter -Force -ErrorAction SilentlyContinue
    $_cvtChapter = 0L
    if (-not [long]::TryParse($ChapterRaw, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$_cvtChapter)) { [Console]::Out.WriteLine('❌ 参数错误：超出 Int64 范围（对齐 py _i64）'); exit 1 }  # TryParse 收敛：裸 [long] cast 在 EAP Stop 前是非终止错误、变量落 $null fail-open（纯十进制超界静默放行分叉）
    $Chapter = $_cvtChapter
}

$ErrorActionPreference = 'Stop'

function Get-Sha256Hex([string]$Path_) {
    try {
        if (Get-Command 'Get-FileHash' -ErrorAction SilentlyContinue) {
            return ((Get-FileHash -LiteralPath $Path_ -Algorithm SHA256).Hash.ToLower())
        }
    } catch { }
    # 兜底：环境里无 Get-FileHash（CI 精简 pwsh 态）时走 .NET SHA256，口径与 py hashlib 一致
    $sha = $null
    $stream = $null
    try {
        $stream = [System.IO.File]::OpenRead($Path_)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $bytes = $sha.ComputeHash($stream)
        return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally {
        if ($stream) { $stream.Dispose() }
        if ($sha) { $sha.Dispose() }
    }
}

function Sort-OrdinalPaths {
    # 对齐 py sorted(Path)：Windows 下 py 走 normcase（小写化）+ 码点序。
    # Sort-Object Name 走当前 culture（zh-CN 拼音序会与 py 反向）；
    # 用 Sort(keys, items, Ordinal) 双数组形态（键=小写=py normcase 口径）；不走 Sort-Object Name（culture 拼音序会与 py 反向）。
    param($Items)
    $arr = [string[]]@($Items | Where-Object { $null -ne $_ -and [string]$_ -ne '' })
    if ($arr.Count -le 1) { return ,$arr }
    $keys = [string[]]@($arr | ForEach-Object { $_.ToLowerInvariant() })
    [Array]::Sort($keys, $arr, [System.StringComparer]::Ordinal)
    return ,$arr
}

function Test-MarkerState {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 'missing' }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer) { return 'nonempty' }
    if ($item.Length -eq 0) { return 'present' }
    return 'nonempty'
}

function Test-StateGate {
    # 状态单校验（single 与 sweep 共用）：last_committed_chapter 须为整数且 ≥ 本章
    param([string]$ProjectPath, [long]$Ch)
    $errs = @()
    if (-not $stateOn) { return $errs }
    if (-not $stateRequireLast) { return $errs }
    try {
        $stObj = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $lastRaw = $stObj.last_committed_chapter
        if ($null -eq $lastRaw -or -not (($lastRaw -is [int] -or $lastRaw -is [long]) -and -not ($lastRaw -is [bool]))) {
            $errs += ('状态单校验：last_committed_chapter 不是整数 → {0}' -f $stateFile)
        }
        elseif ([long]$lastRaw -lt $Ch) {
            $errs += ('状态单落后：last_committed_chapter={0} < 第{1}章（先 state_commit commit --chapter {1} 再闭环）' -f [long]$lastRaw, $Ch)
        }
    }
    catch {
        $errs += ('状态单校验：无法读取 {0}：{1}' -f $stateFile, $_.Exception.Message)
    }
    return $errs
}

function Test-ReportGates {
    # 报告门（single 与 sweep 共用）：U 产出的全量审核报告须落盘（证据包校验已移除）
    param([string]$ProjectRoot, [string]$Nnn, [long]$Ch)
    $msgs = @()
    $reportDir = Join-Path $ProjectRoot '报告'
    $reportResolved = Resolve-ChapterFile -BaseDir $reportDir -Nnn $Nnn -Ch $Ch -Suffix '_全量审核报告.md'
    if ($null -eq $reportResolved.Path -or -not (Test-Path -LiteralPath $reportResolved.Path -PathType Leaf)) {
        $expected = ($reportResolved.Candidates | ForEach-Object { Join-Path $reportDir $_ }) -join ' / '
        return @{ Status = 'missing'; Msgs = @(('报告校验：未找到审核报告：{0}' -f $expected)); Warnings = $reportResolved.Warnings }
    }
    return @{ Status = 'ok'; Msgs = $msgs; Warnings = $reportResolved.Warnings }
}

function Get-SweepChapters {
    # 扫描范围 = .done 章号 ∪ 正文章号（零填充/不填充双形名同收；解析失败跳过）
    $chs = @{}
    $doneDirSweep = Join-Path $ProjectPath '.done'
    if (Test-Path -LiteralPath $doneDirSweep -PathType Container) {
        Get-ChildItem -LiteralPath $doneDirSweep -Filter '第*章_*.done' -File -ErrorAction SilentlyContinue | ForEach-Object {
            # 任一 第N章_*.done 标记都算该章在场（不止 chapter.done）——只认 chapter.done
            # 会让「删 chapter.done+正文、留其余标记」的漂移章从 sweep 视野消失
            if ($_.Name -match '^第(\d+)章_.*\.done$') {
                $n = 0
                if ([int]::TryParse($Matches[1], [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$n) -and $n -ge 1) { $chs[$n] = $true }
            }
        }
    }
    $bodyDirSweep = Join-Path $ProjectPath '正文'
    if (Test-Path -LiteralPath $bodyDirSweep -PathType Container) {
        Get-ChildItem -LiteralPath $bodyDirSweep -File -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_.Name -match '^第(\d+)章') {
                $n = 0
                if ([int]::TryParse($Matches[1], [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$n) -and $n -ge 1) { $chs[$n] = $true }
            }
        }
    }
    return @($chs.Keys | Sort-Object)
}

function Test-ChapterGates {
    # 单章全量门禁（sweep 口径）：标记 + chapter.done + 报告 + 状态单 + 阶段/文件/内容门禁
    param([long]$Ch)
    $errs = @()
    $nnn = '{0:D3}' -f $Ch
    $required = @($rules.base_marks | ForEach-Object { [string]$_ })
    if (($Ch % 10) -eq 0) { $required += 'innovation' }
    if ($stateOn) { $required += $stateMarkName }
    $present = @()
    foreach ($mark in $required) {
        $r = Test-MarkerByChapter -DoneDir $doneDir -Nnn $nnn -Ch $Ch -Suffix ('_{0}.done' -f $mark)
        if ($r.State -eq 'missing') { $errs += ('缺 {0} .done' -f $mark) }
        elseif ($r.State -eq 'nonempty') { $errs += ('{0} .done 非空（标准=size0）' -f $mark) }
        elseif ($r.State -eq 'present') { $present += $mark }
    }
    $cs = Test-MarkerByChapter -DoneDir $doneDir -Nnn $nnn -Ch $Ch -Suffix '_chapter.done'
    if ($cs.State -eq 'missing') { $errs += '缺 chapter.done' }
    elseif ($cs.State -eq 'nonempty') { $errs += 'chapter.done 非空（标准=size0）' }
    $reportInfo = Test-ReportGates -ProjectRoot $ProjectPath -Nnn $nnn -Ch $Ch
    $errs += @($reportInfo.Msgs)
    $errs += @(Test-StateGate -ProjectPath $ProjectPath -Ch $Ch)
    $errs += @(Test-PhaseCompress -ProjectRoot $ProjectPath -Ch $Ch)
    $errs += @(Test-FileGates -ProjectRoot $ProjectPath -Ch $Ch)
    $errs += @(Test-ContentChecks -ProjectRoot $ProjectPath -Ch $Ch)
    return $errs
}

function Invoke-Sweep {
    # --sweep：全量审计所有已闭环章（事后漂移兜底：改稿/删档案/删摘要不再逃逸核验）
    # 结果经 $script:sweepRc 返回（输出走 Write-Output 正常回显；禁 exit (fn) 形态——会吞函数输出）
    $script:sweepRc = 0
    $chs = @(Get-SweepChapters)
    if ($chs.Count -eq 0) {
        Write-Output ('【check-done --sweep】项目={0} 无可扫描章节（.done 与 正文 均无章号）' -f $ProjectPath)
        return
    }
    Write-Output ('【check-done --sweep】项目={0} 扫描 {1} 章（.done ∪ 正文）' -f $ProjectPath, $chs.Count)
    $allErrs = @()
    foreach ($ch in $chs) {
        $errs = @(Test-ChapterGates -Ch $ch)
        if ($errs.Count -gt 0) {
            $allErrs += ('第{0}章：' -f $ch + ($errs -join '；'))
        }
    }
    if ($allErrs.Count -gt 0) {
        $script:sweepRc = 1
        Write-Output ('❌ sweep 发现 {0} 章异常（上限显示 50 条）：' -f $allErrs.Count)
        $shown = @($allErrs | Select-Object -First 50)
        foreach ($e in $shown) { Write-Output ('  ' + $e) }
        return
    }
    Write-Output ('✅ sweep 通过：{0} 章全部有效（标记/报告/状态单/阶段/文件/内容门禁）' -f $chs.Count)
}

if ($Chapter -lt 1 -and -not $Sweep) {
    Write-Output ('❌ 章节号无效：{0}（应为 ≥1 的整数）' -f $Chapter)
    exit 1
}

$ProjectPath = $Project
# 与 py expanduser 同口径：~ / ~\ / ~/ 前缀展开为用户主目录
if ($ProjectPath -eq '~') {
    $ProjectPath = $HOME
} elseif ($ProjectPath.StartsWith('~\') -or $ProjectPath.StartsWith('~/')) {
    $ProjectPath = Join-Path $HOME $ProjectPath.Substring(2)
}
if (-not [System.IO.Path]::IsPathRooted($ProjectPath)) {
    $ProjectPath = Join-Path (Get-Location).Path $ProjectPath
}
if (-not (Test-Path -LiteralPath $ProjectPath -PathType Container)) {
    Write-Output ('❌ 项目目录不存在：{0}' -f $ProjectPath)
    exit 1
}

$doneDir = Join-Path $ProjectPath '.done'
# .done 目录检查仅限单章模式：--sweep 不带 .done 也须能扫正文（与 py 同口径；
# sweep 的 Test-ChapterGates 对缺目录按全缺标记处理）
if (-not $Sweep -and -not (Test-Path -LiteralPath $doneDir -PathType Container)) {
    Write-Output ('❌ 缺少 .done 目录：{0}（项目可能未初始化写后流水线）' -f $doneDir)
    exit 1
}
$nnn = '{0:d3}' -f $Chapter

function Load-Rules {
    # 规则单源加载 + schema 校验（单一入口：single 模式与 --sweep 共用；失败 exit1 fail-closed）
    $rulesPath = Join-Path $PSScriptRoot 'check-done-rules.json'
    if (-not (Test-Path -LiteralPath $rulesPath -PathType Leaf)) {
        Write-Output ('❌ 缺少规则单源：{0}' -f $rulesPath)
        exit 1
    }
try {
    $rawRules = Get-Content -LiteralPath $rulesPath -Raw -Encoding UTF8 -ErrorAction Stop
} catch {
    Write-Output ('❌ 规则单源解析失败：{0}' -f $rulesPath)
    [Console]::Error.WriteLine(('解析详情：{0}' -f $_.Exception.Message))
    exit 1
}
if ([string]::IsNullOrWhiteSpace($rawRules)) {
    Write-Output ('❌ 规则单源解析失败：{0}' -f $rulesPath)
    [Console]::Error.WriteLine('解析详情：Unexpected end of input（空/仅空白文件）')
    exit 1
}
# 顶层须为 JSON 对象：原始串前缀判定（PS5.1 的 -is [pscustomobject] 对数组为 True、pwsh7 为 False，不可用作判据）
if (-not $rawRules.TrimStart().StartsWith('{')) {
    Write-Output ('❌ 规则单源解析失败：{0}（须为 JSON 对象）' -f $rulesPath)
    exit 1
}
try {
    $rules = $rawRules | ConvertFrom-Json -ErrorAction Stop
} catch {
    Write-Output ('❌ 规则单源解析失败：{0}' -f $rulesPath)
    [Console]::Error.WriteLine(('解析详情：{0}' -f $_.Exception.Message))
    exit 1
}
if ($null -eq $rules) {
    Write-Output ('❌ 规则单源解析失败：{0}（须为 JSON 对象）' -f $rulesPath)
    exit 1
}
# 必填键 schema 校验（与 check-done.py load_rules 同清单同文案，fail-closed）
$rcErrs = @()
foreach ($k in @('base_marks', 'body_globs', 'task_sheet')) {
    if ($null -eq $rules.PSObject.Properties[$k]) { $rcErrs += ('缺 {0}' -f $k) }
}
if ($null -ne $rules.PSObject.Properties['base_marks']) {
    if ($rules.base_marks -isnot [array]) { $rcErrs += 'base_marks 须为数组' }
    elseif (@($rules.base_marks | Where-Object { $_ -isnot [string] }).Count -gt 0) { $rcErrs += 'base_marks 元素须为字符串' }
}
if ($null -ne $rules.PSObject.Properties['body_globs']) {
    if ($rules.body_globs -isnot [array]) { $rcErrs += 'body_globs 须为数组' }
    elseif (@($rules.body_globs | Where-Object { $_ -isnot [string] }).Count -gt 0) { $rcErrs += 'body_globs 元素须为字符串' }
}
if ($null -ne $rules.PSObject.Properties['task_sheet']) {
    if ($rules.task_sheet -isnot [pscustomobject]) { $rcErrs += 'task_sheet 须为对象' }
    else {
        foreach ($subSpec in @(@('dirs', 'array'), @('suffix', 'string'), @('required_sections', 'array'), @('required_item_mark', 'string'))) {
            $sub = $subSpec[0]; $typ = $subSpec[1]
            $prop = $rules.task_sheet.PSObject.Properties[$sub]
            if ($null -eq $prop) { $rcErrs += ('task_sheet 缺 {0}' -f $sub); continue }
            $v = $prop.Value
            if ($typ -eq 'array') {
                if ($v -isnot [array]) { $rcErrs += ('task_sheet.{0} 类型错误' -f $sub) }
                elseif (@($v | Where-Object { $_ -isnot [string] }).Count -gt 0) { $rcErrs += ('task_sheet.{0} 元素须为字符串' -f $sub) }
            } else {
                if ($v -isnot [string]) { $rcErrs += ('task_sheet.{0} 类型错误' -f $sub) }
            }
        }
    }
}
if ($rcErrs.Count -gt 0) {
    Write-Output ('❌ 规则单源校验失败：{0}（{1}）' -f $rulesPath, ($rcErrs -join '；'))
    exit 1
}
return $rules
}

function Init-RuleGlobals {
    # 规则单源派生变量（single 模式与 --sweep 共用；$script: 前缀写脚本级作用域，供主流程与 sweep 函数读取）
    $rules = Load-Rules
    $script:rules = $rules
    $script:required = @($rules.base_marks | ForEach-Object { [string]$_ })
    if (($Chapter % 10) -eq 0) { $script:required += 'innovation' }
    $script:taskSheetDirs = @($rules.task_sheet.dirs | ForEach-Object { [string]$_ })
    $script:stateMarkName = 'state'
    $script:stateRel = '记忆系统/_state.json'
    $script:stateRequireLast = $true
    $script:stateAutoWhen = $true
    if ($rules.state_mark) {
        if ($rules.state_mark.name) { $script:stateMarkName = [string]$rules.state_mark.name }
        if ($rules.state_mark.state_file) { $script:stateRel = [string]$rules.state_mark.state_file }
        if ($null -ne $rules.state_mark.require_last_committed) { $script:stateRequireLast = [bool]$rules.state_mark.require_last_committed }
        if ($null -ne $rules.state_mark.auto_when_state_file) { $script:stateAutoWhen = [bool]$rules.state_mark.auto_when_state_file }
    }
    $script:stateFile = Join-Path $ProjectPath ($script:stateRel -replace '/', [string][char]92)
    $script:stateOn = $script:stateAutoWhen -and (Test-Path -LiteralPath $script:stateFile -PathType Leaf)
    if ($script:stateOn) { $script:required += $script:stateMarkName }
    $script:taskSheetSuffix = [string]$rules.task_sheet.suffix
    $script:taskSections = @($rules.task_sheet.required_sections | ForEach-Object { [string]$_ })
    $script:taskItemMark = [string]$rules.task_sheet.required_item_mark
    $script:phaseEnabled = $false
    $script:phaseLen = [long]10
    $script:phaseDirRel = '记忆系统/阶段'
    $script:phaseNameTpl = '阶段{n}_第{start}-{end}章.md'
    if ($rules.phase_compress) {
        if ($null -ne $rules.phase_compress.enabled) { $script:phaseEnabled = [bool]$rules.phase_compress.enabled }
        if ($null -ne $rules.phase_compress.phase_length) { $script:phaseLen = [long]$rules.phase_compress.phase_length }
        if ($rules.phase_compress.phase_dir) { $script:phaseDirRel = [string]$rules.phase_compress.phase_dir }
        if ($rules.phase_compress.phase_name_template) { $script:phaseNameTpl = [string]$rules.phase_compress.phase_name_template }
    }
    $script:fileGates = @()
    if ($rules.file_gates -and $rules.file_gates.gates) {
        foreach ($g in $rules.file_gates.gates) {
            if ($null -eq $g -or $g -isnot [pscustomobject]) { continue }
            $script:fileGates += @{
                Name = [string]$g.name
                Desc = [string]$g.desc
                Enabled = $(if ($null -ne $g.enabled) { [bool]$g.enabled } else { $true })
                EveryN = [long]$g.every_n
                PathTemplate = [string]$g.path_template
                RequireNonempty = $(if ($null -ne $g.require_nonempty) { [bool]$g.require_nonempty } else { $false })
                UseGlob = $(if ($null -ne $g.use_glob) { [bool]$g.use_glob } else { $false })
                MissingOk = $(if ($null -ne $g.missing_ok) { [bool]$g.missing_ok } else { $false })
            }
        }
    }
    $script:contentChecks = @()
    if ($rules.content_checks -and $rules.content_checks.checks) {
        foreach ($cc in $rules.content_checks.checks) {
            if ($null -eq $cc -or $cc -isnot [pscustomobject]) { continue }
            $script:contentChecks += @{
                Name = [string]$cc.name
                Desc = [string]$cc.desc
                Enabled = $(if ($null -ne $cc.enabled) { [bool]$cc.enabled } else { $true })
                EveryN = [long]$cc.every_n
                DigestFile = [string]$cc.digest_file
                RequireStateFile = $(if ($null -ne $cc.require_state_file) { [bool]$cc.require_state_file } else { $true })
                proof_file = [string]$cc.proof_file
                state_path = [string]$cc.state_path
                state_field = [string]$cc.state_field
                min_files = $(if ($null -ne $cc.min_files) { [int]$cc.min_files } else { [int]3 })
                min_extracts = $(if ($null -ne $cc.min_extracts_per_file) { [int]$cc.min_extracts_per_file } else { [int]2 })
                min_chars = $(if ($null -ne $cc.min_chars_per_extract) { [int]$cc.min_chars_per_extract } else { [int]6 })
                RequireWhenState = $(if ($null -ne $cc.require_when_state) { [bool]$cc.require_when_state } else { $false })
            }
        }
    }
}
function Get-ChapterCandidates {
    param([string]$Nnn, [long]$Ch, [string]$Suffix)
    $candidates = @(
        ('第{0}章{1}' -f $Nnn, $Suffix)
    )
    $unpadded = ('第{0}章{1}' -f $Ch, $Suffix)
    if ($candidates -notcontains $unpadded) { $candidates += $unpadded }
    return ,$candidates
}

function Resolve-ChapterFile {
    param([string]$BaseDir, [string]$Nnn, [long]$Ch, [string]$Suffix)
    $names = Get-ChapterCandidates -Nnn $Nnn -Ch $Ch -Suffix $Suffix
    $found = @()
    foreach ($name in $names) {
        $file = Join-Path $BaseDir $name
        if (Test-Path -LiteralPath $file) { $found += $file }
    }
    $warnings = @()
    if ($found.Count -gt 1) {
        $nameList = ($found | ForEach-Object { Split-Path $_ -Leaf }) -join ', '
        $warnings += ('章号命名冲突：同时存在 {0}（默认优先零填充）→ {1}' -f $nameList, $BaseDir)
    }
    $primary = $null
    if ($found.Count -gt 0) { $primary = $found[0] }
    return @{ Path = $primary; Warnings = $warnings; Candidates = $names }
}

function Test-MarkerByChapter {
    param([string]$DoneDir, [string]$Nnn, [long]$Ch, [string]$Suffix)
    $resolved = Resolve-ChapterFile -BaseDir $DoneDir -Nnn $Nnn -Ch $Ch -Suffix $Suffix
    if ($null -eq $resolved.Path) {
        return @{ State = 'missing'; Warnings = $resolved.Warnings }
    }
    return @{ State = (Test-MarkerState -Path $resolved.Path); Warnings = $resolved.Warnings }
}


function Test-PhaseCompress {
    param([string]$ProjectRoot, [long]$Ch)
    # 阶段压缩门禁：10倍数章须存在对应阶段压缩文件（与 py check_phase_compress 同文案同口径）
    if (-not $phaseEnabled) { return @() }
    if ($phaseLen -le 0) { return @() }
    if (($Ch % $phaseLen) -ne 0) { return @() }
    $n = [long][Math]::Floor($Ch / $phaseLen)
    $start = (($n - 1) * $phaseLen) + 1
    $end = $n * $phaseLen
    # 目录/文件名直拼（避免 Substring 前缀反推在 CI 路径形态下碎）
    $phaseDir = Join-Path $ProjectRoot ($phaseDirRel -replace '/', [string][char]92)
    $phaseName = $phaseNameTpl.Replace('{n}', [string]$n).Replace('{start}', [string]$start).Replace('{end}', [string]$end)
    $phasePath = Join-Path $phaseDir $phaseName
    if (-not (Test-Path -LiteralPath $phasePath -PathType Leaf)) {
        return @(('阶段压缩校验：第{0}章为{1}倍数章，缺阶段压缩文件 {2}（03_18 工作流D：每{1}章自动触发阶段压缩）' -f $Ch, $phaseLen, $phasePath))
    }
    return @()
}

function Test-FileGates {
    param([string]$ProjectRoot, [long]$Ch)
    # 通用文件门禁（P0-P3）：与 py check_file_gates 同文案同口径
    $errs = @()
    if ($fileGates.Count -eq 0) { return @() }
    $nnn = '{0:D3}' -f $Ch
    foreach ($gate in $fileGates) {
        if (-not $gate.Enabled) { continue }
        $every = [long]$gate.EveryN
        if ($every -le 0) { continue }
        if (($Ch % $every) -ne 0) { continue }
        $tpl = $gate.PathTemplate
        if ([string]::IsNullOrEmpty($tpl)) { continue }
        $period = [long][Math]::Floor($Ch / $every)
        $start = (($period - 1) * $every) + 1
        $end = $period * $every
        # 变量替换（与 py str.format 同变量集）；{nnn} 双候选：零填充 + 不填充（同 py _candidate_names 口径）
        $nnnPadded = $nnn
        $nnnUnpadded = [string]$Ch
        $rels = @()
        if ($tpl.Contains('{nnn}')) {
            $rels += $tpl.Replace('{nnn}', $nnnPadded).Replace('{ch}', [string]$Ch).Replace('{n}', [string]$period).Replace('{start}', [string]$start).Replace('{end}', [string]$end)
            $rels += $tpl.Replace('{nnn}', $nnnUnpadded).Replace('{ch}', [string]$Ch).Replace('{n}', [string]$period).Replace('{start}', [string]$start).Replace('{end}', [string]$end)
        }
        else {
            $rels += $tpl.Replace('{ch}', [string]$Ch).Replace('{n}', [string]$period).Replace('{start}', [string]$start).Replace('{end}', [string]$end)
        }
        $rels = @($rels | Select-Object -Unique)
        $paths = @()
        foreach ($rel in $rels) { $paths += (Join-Path $ProjectRoot ($rel -replace '/', [string][char]92)) }
        $gname = $gate.Name
        $gdesc = $gate.Desc
        $descSuffix = ''
        if (-not [string]::IsNullOrEmpty($gdesc)) { $descSuffix = '（' + $gdesc + '）' }
        $foundPath = $null
        $useGlob = [bool]$gate.UseGlob
        if ($useGlob) {
            foreach ($rel in $rels) {
                $absGlob = Join-Path $ProjectRoot ($rel -replace '/', [string][char]92)
                $hits = @(Get-ChildItem -Path $absGlob -File -ErrorAction SilentlyContinue)
                if ($hits.Count -gt 0) { $foundPath = $hits[0].FullName; break }
            }
        }
        else {
            foreach ($p in $paths) { if (Test-Path -LiteralPath $p -PathType Leaf) { $foundPath = $p; break } }
        }
        if ($null -eq $foundPath) {
            if ($gate.MissingOk) { continue }  # 缺失交给更专门的检测（如摘要 stale 点名），此处只查非空
            $errs += ('文件门禁 {0}：第{1}章（每{2}章触发）缺文件 {3}{4}' -f $gname, $Ch, $every, $paths[0], $descSuffix)
        }
        elseif ($gate.RequireNonempty) {
            if ((Get-Item -LiteralPath $foundPath).Length -eq 0) {
                $errs += ('文件门禁 {0}：文件为空 {1}{2}' -f $gname, $foundPath, $descSuffix)
            }
        }
    }
    return $errs
}

function Test-ContentChecks {
    param([string]$ProjectRoot, [long]$Ch)
    # 内容级门禁（P4-P5）：与 py check_content_checks 同文案同口径
    $errs = @()
    if ($contentChecks.Count -eq 0) { return @() }
    $nnn = '{0:D3}' -f $Ch
    foreach ($chk in $contentChecks) {
        if (-not $chk.Enabled) { continue }
        $every = [long]$chk.EveryN
        if ($every -le 0) { continue }
        if (($Ch % $every) -ne 0) { continue }
        $name = $chk.Name
        $desc = $chk.Desc
        $suffix = ''
        if (-not [string]::IsNullOrEmpty($desc)) { $suffix = '（' + $desc + '）' }

        if ($name -eq 'text_digest') {
            $digestRel = [string]$chk.DigestFile
            if ([string]::IsNullOrEmpty($digestRel)) { $digestRel = '.story/text-digests.json' }
            $digestPath = Join-Path $ProjectRoot ($digestRel -replace '/', [string][char]92)
            if (-not (Test-Path -LiteralPath $digestPath -PathType Leaf)) {
                # 新架构项目（存在 _state.json）+ RequireWhenState → 缺账本即硬红（防「从未跑 digest」致指纹层整体失效）
                if ($chk.RequireWhenState -and (Test-Path -LiteralPath (Join-Path $ProjectRoot '记忆系统\_state.json') -PathType Leaf)) {
                    $errs += ('内容门禁 text_digest：新架构项目（存在 _state.json）缺指纹账本 {0}（防改稿未刷指纹失去防线）→ 先跑 text_guard digest --chapter N 生成账本{1}' -f $digestPath, $suffix)
                }
                continue  # 旧架构项目无 state 文件：维持跳过（与 py 同口径）
            }
            try {
                $data = Get-Content -LiteralPath $digestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            } catch {
                $errs += ('内容门禁 text_digest：指纹文件解析失败 {0}：{1}{2}' -f $digestPath, $_.Exception.Message, $suffix)
                continue
            }
            $rec = $null
            if ($null -ne $data -and $null -ne $data.PSObject.Properties['chapters']) {
                $prop = $data.chapters.PSObject.Properties[$nnn]
                if ($null -ne $prop) { $rec = $prop.Value }
            }
            if ($null -eq $rec) {
                $errs += ('内容门禁 text_digest：第{0}章无指纹记录（先跑 text_guard digest --chapter {0}）{1}' -f $Ch, $suffix)
                continue
            }
            $bodyRel = [string]$rec.file
            if ([string]::IsNullOrEmpty($bodyRel)) {
                $errs += ('内容门禁 text_digest：正文文件缺失 {0}{1}' -f $bodyRel, $suffix)
                continue
            }
            $bodyPath = $bodyRel
            if (-not [System.IO.Path]::IsPathRooted($bodyRel)) { $bodyPath = Join-Path $ProjectRoot ($bodyRel -replace '/', [string][char]92) }
            if (-not (Test-Path -LiteralPath $bodyPath -PathType Leaf)) {
                $errs += ('内容门禁 text_digest：正文文件缺失 {0}{1}' -f $bodyRel, $suffix)
                continue
            }
            $recorded = [string]$rec.sha256
            $actual = Get-Sha256Hex $bodyPath
            if (-not [string]::IsNullOrEmpty($recorded)) {
                $recL = $recorded.ToLower()
                if (-not ($actual.StartsWith($recL) -or $recL.StartsWith($actual))) {
                    $errs += ('内容门禁 text_digest：第{0}章正文指纹不一致（记录 {1} ≠ 实际 {2}）——改稿后未重跑 digest → {3}{4}' -f $Ch, $recL.Substring(0, [Math]::Min(12, $recL.Length)), $actual.Substring(0, 12), $bodyPath, $suffix)
                }
            }
        }
        elseif ($name -eq 'state_consistency') {
            $statePath = Join-Path $ProjectRoot ('记忆系统' + [string][char]92 + '_state.json')
            $needState = $true
            if ($null -ne $chk.PSObject.Properties['RequireStateFile']) { $needState = [bool]$chk.RequireStateFile }
            if ($needState -and -not (Test-Path -LiteralPath $statePath -PathType Leaf)) { continue }
            $scScript = Join-Path $PSScriptRoot 'state_commit.ps1'
            if (-not (Test-Path -LiteralPath $scScript -PathType Leaf)) {
                $errs += ('内容门禁 state_consistency：调用失败 缺 {0}{1}' -f $scScript, $suffix)
                continue
            }
            $out = & $scScript -Command check -Project $ProjectPath 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) {
                $tail = ($out -split "`r?`n" | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 1)
                if (-not $tail) { $tail = '无输出' }
                $errs += ('内容门禁 state_consistency：state_commit check 未通过（{0}）{1}' -f $tail.Trim(), $suffix)
            }
        }
        elseif ($name -eq 'text_mechanics') {
            # v10.0 机械硬门禁：半角引号=0 + 弯引号方向配对 + 章标题行（客观可验，替代已废止的文风统计）
            $bodyRel = $null
            foreach ($pat in @(('第' + $nnn + '章_*.txt'), ('第' + "$Ch" + '章_*.txt'))) {
                $hits = @(Get-ChildItem -Path (Join-Path $ProjectRoot ('正文' + [string][char]92)) -Filter $pat -File -ErrorAction SilentlyContinue | Sort-Object Name)
                if ($hits.Count -gt 0) { $bodyRel = '正文/' + $hits[0].Name; break }
            }
            if ($null -eq $bodyRel) {
                $errs += ('内容门禁 text_mechanics：正文文件缺失（正文/第{0}章_*.txt）{1}' -f $nnn, $suffix)
                continue
            }
            $bpath = Join-Path $ProjectRoot ($bodyRel -replace '/', [string][char]92)
            try { $btxt = [System.IO.File]::ReadAllText($bpath, (New-Object System.Text.UTF8Encoding($true))) } catch { $btxt = $null }
            if ($null -eq $btxt) {
                $errs += ('内容门禁 text_mechanics：正文读取失败 {0}{1}' -f $bodyRel, $suffix)
                continue
            }
            $forbidHalf = $true
            if ($null -ne $chk.PSObject.Properties['ForbidHalfwidthQuote']) { $forbidHalf = [bool]$chk.ForbidHalfwidthQuote }
            if ($forbidHalf) {
                $halfN = [regex]::Matches($btxt, '"').Count
                if ($halfN -gt 0) {
                    $errs += ('内容门禁 text_mechanics：正文含半角双引号 {0} 个（{1}）——保存后必检：成对替换为中文弯引号后重跑 digest{2}' -f $halfN, $bodyRel, $suffix)
                }
            }
            $chkPair = $true
            if ($null -ne $chk.PSObject.Properties['CheckQuotePairing']) { $chkPair = [bool]$chk.CheckQuotePairing }
            if ($chkPair) {
                $op = [regex]::Matches($btxt, [string][char]0x201C).Count
                $cl = [regex]::Matches($btxt, [string][char]0x201D).Count
                if ($op -ne $cl) {
                    $errs += ('内容门禁 text_mechanics：弯引号方向配对不平（“={0} ”={1}，{2}）——逐行平差改正后重跑 digest{3}' -f $op, $cl, $bodyRel, $suffix)
                }
            }
            $needTitle = $true
            if ($null -ne $chk.PSObject.Properties['RequireTitleLine']) { $needTitle = [bool]$chk.RequireTitleLine }
            if ($needTitle) {
                $first = ''
                foreach ($ln in ($btxt -split "`r?`n")) { if ($ln.Trim() -ne '') { $first = $ln.Trim(); break } }
                if ($first -notmatch '^第\s*\d+\s*章') {
                    $shown = $first
                    if ($shown.Length -gt 20) { $shown = $shown.Substring(0, 20) }
                    $errs += ('内容门禁 text_mechanics：正文首行缺章标题行（实得「{0}」，{1}）——正文仅允许「标题行 + 正文」，首行须为「第NNN章 标题」{2}' -f $shown, $bodyRel, $suffix)
                }
            }
        }
        elseif ($name -eq 'read_proof') {
            $spPath = Join-Path $ProjectRoot ([string]$chk.state_path)
            $mval = $null
            if (Test-Path -LiteralPath $spPath -PathType Leaf) {
                try {
                    $sobj = (Get-Content -LiteralPath $spPath -Raw -Encoding UTF8 | ConvertFrom-Json)
                    $sf = [string]$chk.state_field
                    if ($null -ne $sobj.PSObject.Properties[$sf]) { $mval = $sobj.$sf }
                } catch { $mval = $null }
            }
            if ($null -eq $mval) { continue }
            try { $mvalInt = [int]$mval } catch { continue }
            if ($mvalInt -gt $Ch) { continue }
            $relTmpl = [string]$chk.proof_file
            $rel = $relTmpl.Replace('{nnn}', $nnn).Replace('{ch}', "$Ch")
            $proofPath = Join-Path $ProjectRoot ($rel -replace '/', [string][char]92)
            if (-not (Test-Path -LiteralPath $proofPath -PathType Leaf)) {
                $errs += ('内容门禁 read_proof：第{0}章缺读取证明文件 {1}（写作输入留证；先跑 scripts/read_proof.py --init（或 scripts/read_proof.ps1 --Init）再填写 extracts）{2}' -f $Ch, $rel, $suffix)
                continue
            }
            $rp = Join-Path $PSScriptRoot 'read_proof.ps1'
            if (-not (Test-Path -LiteralPath $rp -PathType Leaf)) {
                $errs += ('内容门禁 read_proof：缺校验工具 {0}{1}' -f $rp, $suffix)
                continue
            }
            $rpArgs = @('-Project', $ProjectPath, '-Chapter', "$Ch", '-Proof', $rel)
            if ($chk.require_prev_body) { $rpArgs += '-RequirePrevBody' }
            $out2 = & $rp @rpArgs 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) {
                $line2 = ($out2 -split "`r?`n" | Where-Object { $_.Trim() -ne '' -and $_.Trim().StartsWith([char]0xFF1D) } | Select-Object -First 1)
                if (-not $line2) { $line2 = (($out2 -split "`r?`n" | Where-Object { $_.Trim() -ne '' } | Select-Object -First 1)) }
                if (-not $line2) { $line2 = '无输出' }
                $errs += ('内容门禁 read_proof：{0}{1}' -f $line2.Trim(), $suffix)
            }
        }
    }
    return $errs
}

function Test-TaskSheet {
    param([string]$ProjectRoot, [string]$Nnn, [long]$Ch)
    $path = $null
    $expectedParts = @()
    foreach ($rel in $taskSheetDirs) {
        $dir = Join-Path $ProjectRoot $rel
        $resolved = Resolve-ChapterFile -BaseDir $dir -Nnn $Nnn -Ch $Ch -Suffix $taskSheetSuffix
        foreach ($cand in $resolved.Candidates) { $expectedParts += (Join-Path $dir $cand) }
        if ($null -ne $resolved.Path -and (Test-Path -LiteralPath $resolved.Path -PathType Leaf)) { $path = $resolved.Path; break }
    }
    if ($null -eq $path) {
        return @{ Status = 'missing'; Errors = @(('任务书校验：缺章节任务书（写前应构造、写后必须存在）：{0}' -f ($expectedParts -join ' / '))) }
    }
    $text = [System.IO.File]::ReadAllText($path, $enc)
    # 与 py text.splitlines() 同切行集合
    $lines = @($text -split '\r\n|\r|\v|\f|[\x1c-\x1e]|\x85|\u2028|\u2029|\n')
    $headings = @{}
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $stripped = $lines[$i].Trim($wsChars)
        foreach ($sec in $taskSections) {
            if (-not $headings.ContainsKey($sec) -and $stripped.StartsWith('### ' + $sec)) { $headings[$sec] = $i }
        }
    }
    $missingSecs = @()
    foreach ($sec in $taskSections) { if (-not $headings.ContainsKey($sec)) { $missingSecs += $sec } }
    if ($missingSecs.Count -gt 0) {
        $need = ($taskSections -join '/')
        return @{ Status = 'no-section'; Errors = @(('任务书校验：缺段 {0}（必需四段：{1}）→ {2}' -f ($missingSecs -join ', '), $need, $path)) }
    }
    if ($taskSections -notcontains 'MUST DO') {
        return @{ Status = 'config-error'; Errors = @('任务书校验：check-done-rules.json 的 task_sheet.required_sections 缺 MUST DO（节拍清单锚点不可移除/改名）→ 修改规则单源后需同步双实现测试') }
    }
    $start = [int]$headings['MUST DO']
    $end = $lines.Count
    for ($i = $start + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i].Trim($wsChars).StartsWith('### ')) { $end = $i; break }
    }
    $items = @()
    for ($i = $start + 1; $i -lt $end; $i++) {
        if ($lines[$i] -match ('^\s*-\s*\[([ xX])\][^\n]*' + [regex]::Escape($taskItemMark))) {
            $isDone = ($Matches[1].ToLower() -eq 'x')
            $items += @{ Done = $isDone; Label = $lines[$i].Trim($wsChars) }
        }
    }
    if ($items.Count -eq 0) {
        return @{ Status = 'no-item'; Errors = @(('MUST DO 缺「{0}」节拍清单项（不允许边写边想）→ {1}' -f $taskItemMark, $path)) }
    }
    $unchecked = @($items | Where-Object { -not $_.Done } | ForEach-Object { $_.Label })
    if ($unchecked.Count -gt 0) {
        return @{ Status = 'unchecked'; Errors = @(('任务书校验：漏必落拍 {0}/{1}（写后须全勾，否则本章判未完成）：{2}' -f $unchecked.Count, $items.Count, ($unchecked -join '；'))) }
    }
    return @{ Status = 'ok'; Errors = @() }
}

if ($Sweep) {
    $null = Init-RuleGlobals  # sweep 也走规则单源（阶段/文件/内容门禁同口径）
    Invoke-Sweep
    exit $script:sweepRc
}
$null = Init-RuleGlobals
$present = @()
$nonempty = @()
$missing = @()
$nameConflicts = @()
foreach ($mark in $required) {
    $r = Test-MarkerByChapter -DoneDir $doneDir -Nnn $nnn -Ch $Chapter -Suffix ('_{0}.done' -f $mark)
    if ($r.Warnings.Count) { $nameConflicts += $r.Warnings }
    $state = $r.State
    if ($state -eq 'present') {
        $present += $mark
    }
    elseif ($state -eq 'nonempty') {
        if ($AllowNonEmpty) { $present += $mark } else { $nonempty += $mark }
    }
    else {
        $missing += $mark
    }
}

$chapterResolved = Test-MarkerByChapter -DoneDir $doneDir -Nnn $nnn -Ch $Chapter -Suffix '_chapter.done'
if ($chapterResolved.Warnings.Count) { $nameConflicts += $chapterResolved.Warnings }
$chapterState = $chapterResolved.State
$hasChapter = ($chapterState -eq 'present') -or ($chapterState -eq 'nonempty' -and $AllowNonEmpty)
# 报告存在性校验（与 --sweep 共用 Test-ReportGates）
$reportInfo = Test-ReportGates -ProjectRoot $ProjectPath -Nnn $nnn -Ch $Chapter
if ($reportInfo.Warnings.Count) { $nameConflicts += $reportInfo.Warnings }
$reportStatus = $reportInfo.Status
$reportMsgs = @($reportInfo.Msgs)

$nnnOut = $nnn
Write-Output ('【check-done】项目={0} 章节=第{1}章' -f $ProjectPath, $nnnOut)
$chapterReqTxt = 'required'
if ($NoChapterDone) { $chapterReqTxt = 'skipped' }
$reportModeTxt = 'hard'
if ($SoftReport) { $reportModeTxt = 'soft' }
Write-Output ('必需标记数：{0}（10 倍数章含 innovation；只认空标记 size=0；chapter={1}；报告={2}）' -f $required.Count, $chapterReqTxt, $reportModeTxt)
if ($present.Count) { $presentText = $present -join ', ' } else { $presentText = '（无）' }
if ($nonempty.Count) { $nonemptyText = $nonempty -join ', ' } else { $nonemptyText = '（无）' }
if ($missing.Count) { $missingText = $missing -join ', ' } else { $missingText = '（无）' }
Write-Output ('已有（空）：{0}' -f $presentText)
Write-Output ('非空无效：{0}' -f $nonemptyText)
Write-Output ('缺失：{0}' -f $missingText)
if ($chapterState -eq 'present') {
    Write-Output 'chapter.done：存在（空）'
}
elseif ($chapterState -eq 'nonempty') {
    if ($AllowNonEmpty) { Write-Output 'chapter.done：存在（非空，已兼容放行）' }
    else { Write-Output 'chapter.done：存在但非空（无效）' }
}
else {
    Write-Output 'chapter.done：不存在'
}
Write-Output ('报告校验：{0}（{1}）' -f $reportStatus, $reportModeTxt)
$stateErrs = @(Test-StateGate -ProjectPath $ProjectPath -Ch $Chapter)
if ($stateOn) { Write-Output ('状态单：required（{0} 存在）' -f $stateRel) }
elseif (-not $stateAutoWhen) { Write-Output '状态单：skipped（auto_when_state_file=false，走旧路径）' }
else { Write-Output '状态单：skipped（无 _state.json，走旧路径）' }
$taskStatus = 'skipped'
$taskErrs = @()
if ($RequireTaskSheet) {
    $taskResult = Test-TaskSheet -ProjectRoot $ProjectPath -Nnn $nnn -Ch $Chapter
    $taskStatus = $taskResult.Status
    $taskErrs = @($taskResult.Errors)
    Write-Output ('任务书校验：{0}（require-task-sheet）' -f $taskStatus)
}
if ($nameConflicts.Count) {
    Write-Output '⚠️ 章号命名冲突：'
    $nameConflicts | ForEach-Object { Write-Output ('  ' + $_) }
}

function Write-ReportMsgs {
    param([string]$Prefix = '⚠️ 报告校验：')
    if ($reportMsgs.Count -eq 0) { return }
    Write-Output $Prefix
    $reportMsgs | ForEach-Object { Write-Output ('  ' + $_) }
}

if (($missing.Count -gt 0) -or ($nonempty.Count -gt 0)) {
    Write-Output ''
    if ($missing.Count -gt 0) {
        Write-Output ('❌ 未闭环：缺 {0} 项必需 .done：{1}' -f $missing.Count, ($missing -join ', '))
    }
    if ($nonempty.Count -gt 0) {
        Write-Output ('❌ 未闭环：{0} 项标记非空（标准=size0）：{1}' -f $nonempty.Count, ($nonempty -join ', '))
        Write-Output '修复：清空对应 .done 文件内容（保留文件名），或删除后重写'
    }
    if ($stateOn -and ($missing -contains $stateMarkName)) {
        Write-Output ('提示：缺 {0} → 先 draft --chapter N 生成事务、填 delta，再 commit --chapter N --input <事务文件>（派生一致性用 state_commit check 核验）' -f $stateMarkName)
    }
    if ($hasChapter) {
        Write-Output '异常：chapter.done 已存在但必需标记不齐/非空（疑似提前闭环/标记被删）'
    }
    if ($AllowNonEmpty) {
        Write-Output '⚠️ 已启用 -AllowNonEmpty（仅限用户调试；宿主/LLM 禁止用此开关宣称闭环）'
    }
    Write-ReportMsgs -Prefix '⚠️ 报告校验诊断：'
    Write-Output '下一步：主代理按漏步自愈矩阵补缺，或用户回复「补缺」/「写后」'
    exit 1
}

if (-not $NoChapterDone -and -not $hasChapter) {
    Write-Output ''
    Write-Output '❌ 必需标记已齐，但缺有效 chapter.done（默认要求；中途检查用 -NoChapterDone）'
    Write-ReportMsgs -Prefix '⚠️ 报告校验诊断：'
    exit 1
}

$reportFail = ($reportMsgs.Count -gt 0) -and (-not $SoftReport)
if ($reportFail) {
    Write-Output ''
    Write-Output '❌ 报告校验未通过（默认硬校验；仅调试可用 -SoftReport）：'
    $reportMsgs | ForEach-Object { Write-Output ('  ' + $_) }
    exit 1
}

if ($stateErrs.Count -gt 0) {
    Write-Output ''
    Write-Output '❌ 状态单校验未通过：'
    $stateErrs | ForEach-Object { Write-Output ('  ' + $_) }
    exit 1
}

$phaseErrs = @(Test-PhaseCompress -ProjectRoot $ProjectPath -Ch $Chapter)
if ($phaseErrs.Count -gt 0) {
    Write-Output ''
    Write-Output '❌ 阶段压缩校验未通过：'
    $phaseErrs | ForEach-Object { Write-Output ('  ' + $_) }
    exit 1
}

$fileGateErrs = @(Test-FileGates -ProjectRoot $ProjectPath -Ch $Chapter)
if ($fileGateErrs.Count -gt 0) {
    Write-Output ''
    Write-Output '❌ 文件门禁未通过（file_gates）：'
    $fileGateErrs | ForEach-Object { Write-Output ('  ' + $_) }
    exit 1
}

$contentErrs = @(Test-ContentChecks -ProjectRoot $ProjectPath -Ch $Chapter)
if ($contentErrs.Count -gt 0) {
    Write-Output ''
    Write-Output '❌ 内容门禁未通过（content_checks）：'
    $contentErrs | ForEach-Object { Write-Output ('  ' + $_) }
    exit 1
}

if ($taskErrs.Count -gt 0) {
    Write-Output ''
    Write-Output '❌ 任务书校验未通过（-RequireTaskSheet）：'
    $taskErrs | ForEach-Object { Write-Output ('  ' + $_) }
    Write-Output '修复：补写 细纲/第NNN章_细纲.md 任务书四段并勾选必落拍（模板见 templates/章节任务书模板.md）'
    exit 1
}

Write-Output ''
Write-Output ('✅ 第{0}章必需空 .done 已齐（允许称流水线闭环）' -f $nnnOut)
Write-Output '客观检测口径见 03_26 4.1b–4.1c（禁词/句长分布/毒级句式）；本脚本只核 .done 闭环'
if ($AllowNonEmpty) {
    Write-Output '⚠️ 已启用 -AllowNonEmpty（仅限用户调试；宿主/LLM 禁止用此开关宣称闭环）'
}
if ($SoftReport -and $reportMsgs.Count) {
    Write-Output '⚠️ 报告校验警告（-SoftReport 不阻断；闭环宣称禁止使用本开关）：'
    $reportMsgs | ForEach-Object { Write-Output ('  ' + $_) }
}
if ($NoChapterDone -and -not $hasChapter) {
    Write-Output '⚠️ 已启用 -NoChapterDone（仅限流水线中途检查；闭环宣称必须含 chapter.done）'
}
exit 0
