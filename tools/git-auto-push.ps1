#Requires -Version 5.1
<#
.SYNOPSIS
自动检查改动、提交并快速推送到 Git。

.DESCRIPTION
默认只同步仓库根目录的 Markdown 文件（*.md），适合小说文稿的日常保存。
图片、视频、压缩包、工具脚本和子目录里的改动会跳过，并显示跳过数量。
需要同步全部改动时使用 -All；只同步指定路径时使用 -Paths。
-All 默认阻止大于 20MB 的文件，避免误把大素材推上仓库；确实需要时加 -Force。

.PARAMETER All
暂存全部改动（git add -A）。默认会检查大文件。

.PARAMETER Paths
只处理指定路径或路径通配符，可以传多个。与 -All 不能同时使用。

.PARAMETER Watch
常驻监听模式。每隔几秒检查一次，改动稳定后自动提交并推送；按 Ctrl+C 退出。

.PARAMETER DryRun
只预览会提交和推送什么，不修改索引、不提交、不推送。

.PARAMETER Force
允许 -All 或 -Paths 提交超过 MaxFileMB 的文件。

.PARAMETER Message
自定义提交信息；不传时自动生成 "auto: sync yyyy-MM-dd HH:mm"。

.PARAMETER Remote
远端名称，默认 origin。

.PARAMETER MaxFileMB
单个文件大小上限，默认 20MB。

.PARAMETER IntervalSeconds
监听模式下每隔多少秒检查一次，默认 3 秒。

.PARAMETER DebounceSeconds
监听模式下改动需要连续稳定多少秒才提交，默认 3 秒。

.EXAMPLE
.\tools\git-auto-push.ps1
默认同步根目录 Markdown。

.EXAMPLE
.\tools\git-auto-push.ps1 -DryRun
预览默认范围会提交哪些文件。

.EXAMPLE
.\tools\git-auto-push.ps1 -All
同步全部改动（大文件会被拦截）。

.EXAMPLE
.\tools\git-auto-push.ps1 -Paths '第十章.md','tools\git-auto-push.ps1'
只同步指定的两个路径。

.EXAMPLE
.\tools\git-auto-push.ps1 -Watch
监听根目录 Markdown，保存稳定后自动提交并推送。
#>
[CmdletBinding()]
param(
    [switch]$All,
    [string[]]$Paths,
    [switch]$Watch,
    [switch]$DryRun,
    [switch]$Force,
    [string]$Message,
    [string]$Remote = 'origin',
    [int]$MaxFileMB = 20,
    [int]$IntervalSeconds = 3,
    [int]$DebounceSeconds = 3
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Info {
    param([string]$Text)
    Write-Host "[git-push] $Text" -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Text)
    Write-Host "[git-push] $Text" -ForegroundColor Green
}

function Write-Warn2 {
    param([string]$Text)
    Write-Host "[git-push] $Text" -ForegroundColor Yellow
}

function Write-Err {
    param([string]$Text)
    Write-Host "[git-push] $Text" -ForegroundColor Red
}

function Invoke-Git {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [switch]$Silent,
        [switch]$AllowFail
    )

    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $output = & git -C $script:RepoRoot @Arguments 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $oldEap
    $text = (($output | ForEach-Object { "$_" }) -join "`n").TrimEnd()

    if ($code -ne 0 -and -not $AllowFail) {
        throw "git $($Arguments -join ' ') 失败（退出码 $code）`n$text"
    }
    if (-not $Silent -and $text) {
        Write-Host $text
    }

    return [pscustomobject]@{
        ExitCode = $code
        Output   = $text
    }
}

function Get-StatusEntries {
    param([string[]]$PathSpec)

    $gitArgs = @('-c', 'core.quotepath=false', 'status', '--porcelain=v1', '--untracked-files=all')
    if ($PathSpec -and $PathSpec.Count -gt 0) {
        $gitArgs += '--'
        $gitArgs += $PathSpec
    }

    $res = Invoke-Git -Arguments $gitArgs -Silent -AllowFail
    if ($res.ExitCode -ne 0) {
        throw "读取 git status 失败：`n$($res.Output)"
    }

    $list = New-Object System.Collections.Generic.List[object]
    foreach ($line in ($res.Output -split "`r?`n")) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.Length -lt 4) { continue }

        $x = $line.Substring(0, 1)
        $y = $line.Substring(1, 1)
        $rest = $line.Substring(3)
        $path = $rest

        if (($x -eq 'R' -or $y -eq 'R' -or $x -eq 'C' -or $y -eq 'C') -and ($rest -match ' -> ')) {
            $path = ($rest -split ' -> ', 2)[1]
        }

        if ($path.Length -ge 2 -and $path.StartsWith('"') -and $path.EndsWith('"')) {
            $path = $path.Substring(1, $path.Length - 2)
            $path = $path.Replace('\"', '"').Replace('\\', '\')
        }

        $list.Add([pscustomobject]@{
            Code = "$x$y"
            Path = $path
            Raw  = $line
        }) | Out-Null
    }

    return $list
}

function Get-ScopeEntries {
    $allEntries = @(Get-StatusEntries)

    if ($All) {
        return [pscustomobject]@{
            All      = $allEntries
            Selected = $allEntries
        }
    }

    if ($Paths -and $Paths.Count -gt 0) {
        $selected = @(Get-StatusEntries -PathSpec $Paths)
        return [pscustomobject]@{
            All      = $allEntries
            Selected = $selected
        }
    }

    $selected = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $allEntries) {
        if ($entry.Path -notmatch '[\\/]' -and $entry.Path -match '\.md$') {
            $selected.Add($entry) | Out-Null
        }
    }

    return [pscustomobject]@{
        All      = $allEntries
        Selected = $selected
    }
}

function Get-HeadBranch {
    $res = Invoke-Git -Arguments @('symbolic-ref', '--quiet', '--short', 'HEAD') -Silent -AllowFail
    if ($res.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($res.Output)) {
        throw '当前不在任何分支上（detached HEAD），已停止。'
    }
    return $res.Output.Trim()
}

function Assert-RemoteExists {
    $res = Invoke-Git -Arguments @('remote', 'get-url', $Remote) -Silent -AllowFail
    if ($res.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($res.Output)) {
        throw "找不到远端 '$Remote'，请先配置 git remote。"
    }
}

function Assert-NoGitOperationInProgress {
    $names = @('MERGE_HEAD', 'REBASE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply')
    foreach ($name in $names) {
        $res = Invoke-Git -Arguments @('rev-parse', '--git-path', $name) -Silent -AllowFail
        if ($res.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($res.Output)) { continue }

        $path = $res.Output.Trim()
        if (-not [System.IO.Path]::IsPathRooted($path)) {
            $path = Join-Path $script:RepoRoot $path
        }
        if (Test-Path -LiteralPath $path) {
            throw "检测到未完成的 Git 操作（$name），请先处理完再运行自动推送。"
        }
    }
}

function Test-HasStagedChanges {
    $res = Invoke-Git -Arguments @('diff', '--cached', '--quiet') -Silent -AllowFail
    if ($res.ExitCode -gt 1) {
        throw "检查暂存区失败：`n$($res.Output)"
    }
    return ($res.ExitCode -ne 0)
}

function Get-AheadCount {
    param([string]$Branch)

    $remoteRef = "refs/remotes/$Remote/$Branch"
    $check = Invoke-Git -Arguments @('show-ref', '--verify', '--quiet', $remoteRef) -Silent -AllowFail
    if ($check.ExitCode -ne 0) {
        return -1
    }

    $res = Invoke-Git -Arguments @('rev-list', '--count', "$Remote/$Branch..HEAD") -Silent -AllowFail
    if ($res.ExitCode -ne 0) { return 0 }

    try {
        return [int]$res.Output.Trim()
    }
    catch {
        return 0
    }
}

function Get-LargeFiles {
    param($Entries)

    $maxBytes = [int64]$MaxFileMB * 1MB
    $large = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $Entries) {
        $fullPath = Join-Path $script:RepoRoot $entry.Path
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { continue }

        $item = Get-Item -LiteralPath $fullPath
        if ($item.Length -gt $maxBytes) {
            $large.Add([pscustomobject]@{
                Path   = $entry.Path
                SizeMB = [math]::Round($item.Length / 1MB, 1)
            }) | Out-Null
        }
    }
    return $large
}

function Get-ConflictFiles {
    param($Entries)

    $bad = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $Entries) {
        if ($entry.Path -notmatch '\.md$') { continue }

        $fullPath = Join-Path $script:RepoRoot $entry.Path
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { continue }

        $hasMarker = $false
        try {
            foreach ($line in (Get-Content -LiteralPath $fullPath -Encoding UTF8 -ErrorAction Stop)) {
                if ($line -match '^(<<<<<<<|=======|>>>>>>>)(\s|$)') {
                    $hasMarker = $true
                    break
                }
            }
        }
        catch {
            continue
        }

        if ($hasMarker) {
            $bad.Add($entry.Path) | Out-Null
        }
    }
    return $bad
}

function Assert-SafeToCommit {
    param(
        $Entries,
        [switch]$SkipSizeCheck
    )

    if (-not $SkipSizeCheck) {
        $large = @(Get-LargeFiles -Entries $Entries)
        if ($large.Count -gt 0) {
            if ($Force) {
                Write-Warn2 "以下文件超过 $MaxFileMB MB，因指定了 -Force 仍会提交："
                foreach ($item in ($large | Sort-Object SizeMB -Descending)) {
                    Write-Warn2 ("  {0}  {1} MB" -f $item.Path, $item.SizeMB)
                }
            }
            else {
                $lines = New-Object System.Collections.Generic.List[string]
                foreach ($item in ($large | Sort-Object SizeMB -Descending | Select-Object -First 10)) {
                    $lines.Add(("  {0}  {1} MB" -f $item.Path, $item.SizeMB)) | Out-Null
                }
                throw ("以下文件超过 $MaxFileMB MB，已停止提交：`n{0}`n如确实需要提交，请加 -Force，或先把它们加入 .gitignore。" -f ($lines -join "`n"))
            }
        }
    }

    $conflicts = @(Get-ConflictFiles -Entries $Entries)
    if ($conflicts.Count -gt 0) {
        throw ("以下 Markdown 文件中检测到 Git 冲突标记，已停止提交：`n  {0}" -f ($conflicts -join "`n  "))
    }
}

function Push-ToRemote {
    param([string]$Branch)

    $pushRes = Invoke-Git -Arguments @('push', '-u', $Remote, $Branch) -Silent -AllowFail
    if ($pushRes.ExitCode -eq 0) {
        Write-Ok "已推送：$Remote/$Branch"
        if ($pushRes.Output) { Write-Host $pushRes.Output -ForegroundColor DarkGray }
        return
    }

    $looksRejected = ($pushRes.Output -match 'rejected|non-fast-forward|fetch first|Updates were rejected|failed to push')
    if ($looksRejected) {
        Write-Warn2 '远端有新提交，先尝试自动变基...'
        $pullRes = Invoke-Git -Arguments @('pull', '--rebase', '--autostash', $Remote, $Branch) -Silent -AllowFail
        if ($pullRes.ExitCode -ne 0) {
            Invoke-Git -Arguments @('rebase', '--abort') -Silent -AllowFail | Out-Null
            throw "自动变基失败，本地提交已保留。请手动处理冲突。`n$($pullRes.Output)"
        }

        $pushRes = Invoke-Git -Arguments @('push', '-u', $Remote, $Branch) -Silent -AllowFail
        if ($pushRes.ExitCode -eq 0) {
            Write-Ok "已推送：$Remote/$Branch"
            if ($pushRes.Output) { Write-Host $pushRes.Output -ForegroundColor DarkGray }
            return
        }
    }

    throw "推送失败：`n$($pushRes.Output)"
}

function Show-Entries {
    param($Entries)
    foreach ($entry in $Entries) {
        $color = 'Gray'
        if ($entry.Code -match '^\?\?') { $color = 'DarkYellow' }
        elseif ($entry.Code -match 'D') { $color = 'DarkRed' }
        elseif ($entry.Code -match 'M|A') { $color = 'DarkGreen' }
        Write-Host ("  {0}  {1}" -f $entry.Code, $entry.Path) -ForegroundColor $color
    }
}

function Invoke-Sync {
    Assert-NoGitOperationInProgress

    $branch = Get-HeadBranch
    Assert-RemoteExists

    $allEntries = @(Get-StatusEntries)
    $scope = Get-ScopeEntries
    $selected = $scope.Selected
    $skippedCount = $allEntries.Count - $selected.Count
    if ($skippedCount -lt 0) { $skippedCount = 0 }

    $staged = Test-HasStagedChanges
    if ($staged -and -not $All) {
        throw '索引里已经有暂存改动。请先提交或撤销它们，或者使用 -All 把这些改动一起同步。'
    }

    if ($DryRun) {
        Write-Info 'DryRun：只预览，不提交、不推送。'
        Write-Info "仓库：$script:RepoRoot"
        Write-Info "分支：$branch -> $Remote/$branch"

        if ($selected.Count -gt 0) {
            Write-Info ("将提交 {0} 个文件：" -f $selected.Count)
            Show-Entries -Entries $selected
            if ($skippedCount -gt 0) {
                Write-Warn2 ("另有 {0} 个范围之外的改动不会提交；需要全部同步请用 -All。" -f $skippedCount)
            }
            Assert-SafeToCommit -Entries $selected
            Write-Info '检查通过，将提交并推送。'
        }
        else {
            if ($skippedCount -gt 0) {
                Write-Warn2 ("没有符合当前范围的改动；另有 {0} 个改动被跳过。需要全部同步请用 -All。" -f $skippedCount)
            }
            else {
                Write-Info '没有待提交的改动。'
            }

            $ahead = Get-AheadCount -Branch $branch
            if ($ahead -lt 0) {
                Write-Info '远端还没有这个分支，实际运行会推送当前分支。'
            }
            elseif ($ahead -gt 0) {
                Write-Info ("本地还有 {0} 个提交未推送，实际运行会推送。" -f $ahead)
            }
            else {
                Write-Info '当前分支与远端同步，没有需要推送的提交。'
            }
        }
        return
    }

    if ($selected.Count -gt 0) {
        Assert-SafeToCommit -Entries $selected

        $selectedPaths = @($selected | ForEach-Object { $_.Path } | Select-Object -Unique)

        if ($All) {
            Invoke-Git -Arguments @('add', '-A') -Silent | Out-Null
        }
        elseif ($Paths -and $Paths.Count -gt 0) {
            $addArgs = @('add', '-A', '--') + $Paths
            Invoke-Git -Arguments $addArgs -Silent | Out-Null
        }
        else {
            $addArgs = @('--literal-pathspecs', 'add', '-A', '--') + $selectedPaths
            Invoke-Git -Arguments $addArgs -Silent | Out-Null
        }

        if (-not (Test-HasStagedChanges)) {
            Write-Warn2 '没有可提交的内容（可能被忽略规则排除）。'
            return
        }

        $stagedNames = Invoke-Git -Arguments @('diff', '--cached', '--name-only') -Silent
        if ($stagedNames.Output) {
            Write-Info ("准备提交 {0} 个文件：" -f (($stagedNames.Output -split "`r?`n").Count))
            Show-Entries -Entries $selected
        }

        $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm'
        if ([string]::IsNullOrWhiteSpace($Message)) {
            $commitMessage = "auto: sync $timestamp"
        }
        else {
            $commitMessage = $Message
        }

        $commitRes = Invoke-Git -Arguments @('commit', '-m', $commitMessage) -Silent -AllowFail
        if ($commitRes.ExitCode -ne 0) {
            throw "提交失败：`n$($commitRes.Output)"
        }

        $hash = (Invoke-Git -Arguments @('rev-parse', '--short', 'HEAD') -Silent).Output.Trim()
        Write-Ok "已提交：$hash  $commitMessage"

        Push-ToRemote -Branch $branch
        return
    }

    if ($skippedCount -gt 0) {
        Write-Warn2 ("根目录没有 Markdown 改动；另有 {0} 个改动被跳过（-All 可同步全部）。" -f $skippedCount)
    }

    $ahead = Get-AheadCount -Branch $branch
    if ($ahead -ne 0) {
        if ($ahead -lt 0) {
            Write-Info '远端还没有这个分支，推送当前分支...'
        }
        else {
            Write-Info ("本地有 {0} 个提交未推送，正在推送..." -f $ahead)
        }
        Push-ToRemote -Branch $branch
        return
    }

    Write-Info '没有需要提交的改动，且当前分支与远端同步。'
}

function Get-WatchSignature {
    $scope = Get-ScopeEntries
    $selected = $scope.Selected

    if ($selected.Count -eq 0) {
        $ahead = Get-AheadCount -Branch (Get-HeadBranch)
        if ($ahead -ne 0) { return "AHEAD:$ahead" }
        return ''
    }

    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $selected) {
        $mtime = 0
        $fullPath = Join-Path $script:RepoRoot $entry.Path
        if (Test-Path -LiteralPath $fullPath -PathType Leaf) {
            $mtime = (Get-Item -LiteralPath $fullPath).LastWriteTimeUtc.Ticks
        }
        $parts.Add("$($entry.Code)|$($entry.Path)|$mtime") | Out-Null
    }
    return ($parts -join ';')
}

# ---------- 入口 ----------

if ($MaxFileMB -lt 1) { throw '-MaxFileMB 必须大于等于 1。' }
if ($IntervalSeconds -lt 1) { throw '-IntervalSeconds 必须大于等于 1。' }
if ($DebounceSeconds -lt 0) { throw '-DebounceSeconds 不能小于 0。' }
if ($All -and $Paths -and $Paths.Count -gt 0) { throw '-All 和 -Paths 不能同时使用。' }
if ($Watch -and $DryRun) { throw '-Watch 和 -DryRun 不能同时使用。' }

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw '找不到 git 命令，请先安装 Git 并加入 PATH。'
}

$startDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($startDir)) {
    $startDir = (Get-Location).Path
}

$rootOutput = & git -C $startDir rev-parse --show-toplevel 2>$null
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($rootOutput | Out-String))) {
    throw "当前目录不在 Git 仓库里：$startDir"
}

$script:RepoRoot = ($rootOutput | Select-Object -First 1).Trim()
if (-not (Test-Path -LiteralPath $script:RepoRoot)) {
    throw "无法定位仓库根目录：$script:RepoRoot"
}

Push-Location -LiteralPath $script:RepoRoot
try {
    if ($Watch) {
        Write-Info "监听中：$script:RepoRoot"
        Write-Info "默认范围：根目录 Markdown（-All 可全部同步）。每 $IntervalSeconds 秒检查，改动稳定 $DebounceSeconds 秒后自动同步。按 Ctrl+C 退出。"

        $lastSignature = ''
        $pendingSince = $null

        while ($true) {
            try {
                $signature = Get-WatchSignature
                if (-not [string]::IsNullOrWhiteSpace($signature)) {
                    if ($signature -ne $lastSignature) {
                        $lastSignature = $signature
                        $pendingSince = Get-Date
                    }
                    elseif (((Get-Date) - $pendingSince).TotalSeconds -ge $DebounceSeconds) {
                        Write-Info ("检测到改动，开始同步（{0}）" -f (Get-Date -Format 'HH:mm:ss'))
                        try {
                            Invoke-Sync
                        }
                        catch {
                            Write-Err $_.Exception.Message
                        }
                        $lastSignature = ''
                        $pendingSince = $null
                    }
                }
                else {
                    $lastSignature = ''
                    $pendingSince = $null
                }
            }
            catch {
                Write-Err $_.Exception.Message
            }

            Start-Sleep -Seconds $IntervalSeconds
        }
    }
    else {
        try {
            Invoke-Sync
        }
        catch {
            Write-Err $_.Exception.Message
            exit 1
        }
    }
}
finally {
    Pop-Location
}
