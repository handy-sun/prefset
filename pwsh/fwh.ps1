#Requires -Version 7.0
<#
.SYNOPSIS
    fwh (Find Where) —— 追溯一个命令在 PowerShell 里的真实来源。

.DESCRIPTION
    按 PowerShell 的解析优先级逐层检查：别名 -> 函数/过滤器 -> Cmdlet -> 脚本 -> 可执行文件。
    别名会沿着指向递归追踪；可执行文件遇到符号链接/目录联接时逐跳跟进，直到最终目标。
    同名命令被遮蔽时，默认列出其余定义；用 -All 可以逐个展开。

    仅支持 Windows + PowerShell 7。

.PARAMETER Name
    要追溯的命令名，也可以是路径（如 .\foo.ps1 或 C:\Tools\git.exe）。

.PARAMETER All
    列出所有同名定义（别名、函数、Cmdlet、可执行文件）并逐个描述。

.PARAMETER Full
    函数定义、脚本内容不截断，完整输出。

.PARAMETER Source
    只输出最终来源（路径或模块名），便于脚本里直接使用。

.EXAMPLE
    fwh ls
    输出 ls 这个别名，以及它最终指向的 Cmdlet。

.EXAMPLE
    fwh git -All
    同一个名字下可能同时存在别名、函数和 exe，逐个列出。

.EXAMPLE
    Get-Item (fwh pwsh -Source)
    只拿路径，继续做别的事。

.NOTES
    在 $PROFILE 里 dot-source 即可：
        . "$HOME\Projects\prefset\pwsh\fwh.ps1"
#>

function _fwh_Lookup {
    param([string]$Name)

    # 含路径分隔符的按字面处理；其余转义通配符，避免 fwh 'ls*' 被当成模式展开
    if ($Name -match '[\\/]') {
        $pattern = $Name
    } else {
        $pattern = [System.Management.Automation.WildcardPattern]::Escape($Name)
    }
    return @(Get-Command -Name $pattern -All -ErrorAction SilentlyContinue)
}

function _fwh_SourceOf {
    param($Command)

    switch ($Command.CommandType) {
        'Application' { return $Command.Path }
        'ExternalScript' { return $Command.Path }
        'Cmdlet' { return '{0} [{1}]' -f $Command.ModuleName, $Command.ImplementingType.FullName }
        default {
            if ($Command.ModuleName) { return '{0} [{1}]' -f $Command.ModuleName, $Command.Name }
            if ($Command.ScriptBlock.File) { return $Command.ScriptBlock.File }
            return '(interactive) {0}' -f $Command.Name
        }
    }
}

function _fwh_ResolveLinkChain {
    param([string]$Path)

    $current = $Path
    for ($hop = 0; $hop -lt 10; $hop++) {
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if (-not $item -or -not $item.LinkType) { break }
        # 硬链接不是“指向”，没有可跟的目标；只跟符号链接和目录联接
        if ($item.LinkType -notin @('SymbolicLink', 'Junction')) { break }

        $target = $item.LinkTarget
        if (-not $target -and $item.Target) { $target = @($item.Target)[0] }
        '  {0} -> {1}' -f $item.LinkType, $target

        $next = $null
        try { $next = $item.ResolveLinkTarget($true) } catch { $next = $null }
        if (-not $next) { break }
        $current = $next.FullName
    }

    if ($current -ne $Path) { '  Final target: {0}' -f $current }
}

function _fwh_ResolveFinal {
    param($Command)

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    while ($Command.CommandType -eq 'Alias') {
        if (-not $seen.Add($Command.Name)) { return $null }
        $target = ($Command.Definition -split '\s+', 2)[0].Trim("'", '"')
        $next = _fwh_Lookup $target
        if ($next.Count -eq 0) { return $null }
        $Command = $next[0]
    }
    return $Command
}

function _fwh_DescribeFunction {
    param($Command, [switch]$Full)

    $label = if ($Command.CommandType -eq 'Filter') { 'Filter' } else { 'Function' }
    '[{0}] {1}' -f $label, $Command.Name

    if ($Command.ModuleName) {
        '  Module: {0} {1}' -f $Command.ModuleName, $Command.Module.Version
    }

    $source = $Command.ScriptBlock.File
    if (-not $source) { $source = $Command.ScriptBlock.Ast.Extent.File }
    if ($source) {
        '  Defined: {0}:{1}' -f $source, $Command.ScriptBlock.Ast.Extent.StartLineNumber
    } else {
        '  Defined: interactive session'
    }

    '  Definition: >>'
    $lines = @($Command.Definition -split '\r?\n')
    $limit = if ($Full) { $lines.Count } else { [Math]::Min(20, $lines.Count) }
    for ($i = 0; $i -lt $limit; $i++) { '    ' + $lines[$i] }
    if ($limit -lt $lines.Count) {
        '    ... ({0} more lines, use -Full)' -f ($lines.Count - $limit)
    }
}

function _fwh_DescribeCmdlet {
    param($Command)

    '[Cmdlet] {0}' -f $Command.Name
    '  Module: {0} {1}' -f $Command.ModuleName, $Command.Module.Version
    if ($Command.ImplementingType) { '  Type: {0}' -f $Command.ImplementingType.FullName }
    if ($Command.DLL) { '  Assembly: {0}' -f $Command.DLL }
}

function _fwh_DescribeScript {
    param($Command, [switch]$Full)

    '[Script] {0} -> {1}' -f $Command.Name, $Command.Path
    if ($Command.ModuleName) { '  Module: {0}' -f $Command.ModuleName }

    $names = @($Command.Parameters.Keys | Sort-Object)
    if ($names.Count -gt 0) { '  Parameters: {0}' -f ($names -join ', ') }

    if ($Full) {
        '  Content: >>'
        Get-Content -LiteralPath $Command.Path -TotalCount 40 -ErrorAction SilentlyContinue |
            ForEach-Object { '    ' + $_ }
    }
}

function _fwh_DescribeApplication {
    param($Command)

    $path = if ($Command.Path) { $Command.Path } else { $Command.Source }
    '[Application] {0} -> {1}' -f $Command.Name, $path

    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return }

    if ($item.VersionInfo.FileVersion) { '  File version: {0}' -f $item.VersionInfo.FileVersion }
    _fwh_ResolveLinkChain $path

    if ($path -match '\\WindowsApps\\' -and $item.Length -eq 0) {
        '  Note: App Execution Alias (Microsoft Store app)'
    }

    # .cmd/.bat 多半是 scoop / npm 之类的转发包装，露一行出来省得再去翻文件
    if ([System.IO.Path]::GetExtension($path) -in @('.cmd', '.bat')) {
        $line = Get-Content -LiteralPath $path -TotalCount 30 -ErrorAction SilentlyContinue |
            Where-Object { $_ -and $_.Trim() -notmatch '^(@echo\s+off|setlocal|rem\b|::|set\s|title\b)' } |
            Select-Object -First 1
        if ($line) { '  Wrapper: {0}' -f $line.Trim() }
    }
}

function _fwh_Describe {
    param($Command, [switch]$Full)

    $current = $Command
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $followed = $false

    while ($current.CommandType -eq 'Alias') {
        if (-not $seen.Add($current.Name)) { '  (alias cycle detected)'; return }
        '[Alias] {0} = {1}' -f $current.Name, $current.Definition
        '  Options: {0}' -f $current.Options

        $target = ($current.Definition -split '\s+', 2)[0].Trim("'", '"')
        if ([string]::IsNullOrWhiteSpace($target)) { return }

        $next = _fwh_Lookup $target
        if ($next.Count -eq 0) {
            "  Target '{0}' was not found" -f $target
            return
        }
        '  -> {0}' -f $target
        $followed = $true
        $current = $next[0]
    }

    if ($followed) { '' }

    switch ($current.CommandType) {
        'Function' { _fwh_DescribeFunction $current -Full:$Full }
        'Filter' { _fwh_DescribeFunction $current -Full:$Full }
        'Cmdlet' { _fwh_DescribeCmdlet $current }
        'ExternalScript' { _fwh_DescribeScript $current -Full:$Full }
        'Application' { _fwh_DescribeApplication $current }
        default { $current | Format-List * | Out-String }
    }
}

function fwh {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Position = 0)]
        [string]$Name,

        [switch]$All,
        [switch]$Full,
        [switch]$Source
    )

    if (-not $IsWindows) {
        Write-Error 'this build targets Windows only'
        return
    }

    if ([string]::IsNullOrWhiteSpace($Name)) {
        Write-Host 'Usage: fwh <command> [-All] [-Full] [-Source]'
        return
    }

    $commands = _fwh_Lookup $Name
    if ($commands.Count -eq 0) {
        Write-Error ("Error: '{0}' is not recognized" -f $Name)
        if (Test-Path -LiteralPath $Name -PathType Leaf) {
            Write-Host ("Hint: a file named '{0}' exists here; run it as .\{0}" -f $Name)
        }
        return
    }

    if ($Source) {
        $final = _fwh_ResolveFinal $commands[0]
        if ($final) { _fwh_SourceOf $final } else { _fwh_SourceOf $commands[0] }
        return
    }

    if ($All) {
        foreach ($command in $commands) {
            _fwh_Describe $command -Full:$Full
            ''
        }
        return
    }

    _fwh_Describe $commands[0] -Full:$Full

    $rest = @($commands | Select-Object -Skip 1)
    if ($rest.Count -gt 0) {
        ''
        'Also defined (hidden by the entry above):'
        foreach ($command in $rest) {
            '  {0,-13} {1}' -f $command.CommandType, (_fwh_SourceOf $command)
        }
        ''
        'Use -All to describe each definition.'
    }
}
