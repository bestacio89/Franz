[CmdletBinding()]
param(
    [string]$SourceProjectName = "Franz",
    [string]$TargetProjectName = "",
    [string]$TargetProjectRootOutputDir = "",
    [switch]$Interactive,
    [switch]$DryRun,
    [switch]$SkipSolutionProcessing
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

# ============================================================
# CONFIGURATION
# ============================================================

$IgnoredDirectories = @(
    ".git",
    ".vs",
    "bin",
    "obj",
    "packages",
    "node_modules"
)

# Explicit framework namespaces and identifiers.
# These are never renamed.
$ProtectedIdentifiers = @(
    "Franz.Common"
)

# Framework-owned identifiers beginning with these prefixes
# are preserved in source content.
$ProtectedIdentifierPrefixes = @(
    "Franz",
    "IFranz"
)

$TextExtensions = @(
    ".cs",
    ".csproj",
    ".props",
    ".targets",
    ".sln",
    ".slnx",
    ".json",
    ".xml",
    ".yaml",
    ".yml",
    ".md",
    ".txt"
)

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# ============================================================
# INTERACTIVE PROMPTS
# ============================================================

function Resolve-TargetProjectName {
    param([string]$CurrentValue)

    if (-not [string]::IsNullOrWhiteSpace($CurrentValue)) {
        return $CurrentValue.Trim()
    }

    while ($true) {
        $inputName = Read-Host "Target project name (e.g. Asclepius)"
        if ([string]::IsNullOrWhiteSpace($inputName)) {
            Write-Warning "Project name cannot be empty."
            continue
        }

        $trimmed = $inputName.Trim()
        if ($trimmed -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
            Write-Warning "Use a valid identifier (letters, digits, underscores; cannot start with a digit)."
            continue
        }

        return $trimmed
    }
}

$TargetProjectName = Resolve-TargetProjectName -CurrentValue $TargetProjectName

if ($Interactive -and [string]::IsNullOrWhiteSpace($TargetProjectRootOutputDir)) {
    $promptRoot = Read-Host "Target root output directory (Enter for sibling of source repo)"
    if (-not [string]::IsNullOrWhiteSpace($promptRoot)) {
        $TargetProjectRootOutputDir = $promptRoot.Trim()
    }
}

# ============================================================
# VALIDATION
# ============================================================

if ([string]::IsNullOrWhiteSpace($SourceProjectName)) {
    throw "SourceProjectName cannot be empty."
}

if ([string]::IsNullOrWhiteSpace($TargetProjectName)) {
    throw "TargetProjectName cannot be empty."
}

if ($SourceProjectName -eq $TargetProjectName) {
    throw "Source and target project names must be different."
}

if ($SourceProjectName -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
    throw "SourceProjectName must be a valid identifier."
}

if ($TargetProjectName -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
    throw "TargetProjectName must be a valid identifier."
}

# ============================================================
# PATH RESOLUTION
# ============================================================

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path

$SourceRoot = [System.IO.Path]::GetFullPath(
    (Join-Path $ScriptRoot "..")
)

$RepositoryRoot = Split-Path $SourceRoot -Parent

if ([string]::IsNullOrWhiteSpace($TargetProjectRootOutputDir)) {
    $TargetRoot = Join-Path $RepositoryRoot $TargetProjectName
}
else {
    $TargetRoot = Join-Path $TargetProjectRootOutputDir $TargetProjectName
}

$TargetRoot = [System.IO.Path]::GetFullPath($TargetRoot)

$SourceRoot = $SourceRoot.TrimEnd('\', '/')
$TargetRoot = $TargetRoot.TrimEnd('\', '/')

if ([string]::Equals(
    $SourceRoot,
    $TargetRoot,
    [System.StringComparison]::OrdinalIgnoreCase
)) {
    throw "Source and target paths cannot be identical."
}

if (!(Test-Path -LiteralPath $SourceRoot -PathType Container)) {
    throw "Source path does not exist: $SourceRoot"
}

$TargetExists = $false
if (Test-Path -LiteralPath $TargetRoot) {
    if (!(Test-Path -LiteralPath $TargetRoot -PathType Container)) {
        throw "Target path exists and is not a directory: $TargetRoot"
    }
    $TargetExists = $true
}

$SourcePrefix = $SourceRoot + [System.IO.Path]::DirectorySeparatorChar

if ($TargetRoot.StartsWith(
    $SourcePrefix,
    [System.StringComparison]::OrdinalIgnoreCase
)) {
    throw "Target cannot be created inside the source directory."
}

$Script:ClonedTopLevelNames = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)

# ============================================================
# HELPERS
# ============================================================

function Write-Step {
    param([string]$Message)

    Write-Host ""
    Write-Host "============================================================"
    Write-Host " $Message"
    Write-Host "============================================================"
}

function Is-IgnoredPath {
    param([string]$Path)

    foreach ($directory in $IgnoredDirectories) {
        $pattern = "(^|[\\/])$([regex]::Escape($directory))([\\/]|$)"

        if ($Path -match $pattern) {
            return $true
        }
    }

    return $false
}

function Is-ProtectedPath {
    param([string]$Path)

    foreach ($identifier in $ProtectedIdentifiers) {
        if ($Path.IndexOf(
            $identifier,
            [System.StringComparison]::OrdinalIgnoreCase
        ) -ge 0) {
            return $true
        }
    }

    return $false
}

function Replace-NameCaseInsensitive {
    param(
        [string]$Value,
        [string]$OldValue,
        [string]$NewValue
    )

    if ([string]::IsNullOrEmpty($Value)) {
        return $Value
    }

    $pattern = [regex]::Escape($OldValue)
    $escapedReplacement = $NewValue.Replace('$', '$$')

    return [regex]::Replace(
        $Value,
        $pattern,
        $escapedReplacement,
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    )
}

function Write-FileSafe {
    param(
        [string]$Path,
        [string]$Content
    )

    if ($DryRun) {
        Write-Host "[DRY] Write $Path"
        return
    }

    [System.IO.File]::WriteAllText(
        $Path,
        $Content,
        $Utf8NoBom
    )
}

# ============================================================
# FRAMEWORK IDENTIFIER PROTECTION
# ============================================================

function Protect-FrameworkIdentifiers {
    param([string]$Content)

    $protectedValues = @{}
    $index = 0

    foreach ($identifier in $ProtectedIdentifiers) {
        $pattern = [regex]::Escape($identifier)

        $Content = [regex]::Replace(
            $Content,
            $pattern,
            {
                param($match)

                $token = "__CLONER_PROTECTED_$index`__"
                $index++

                $protectedValues[$token] = $match.Value

                return $token
            },
            [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
        )
    }

    $excludedSegments = @(
        "Domain",
        "Application",
        "Infrastructure",
        "Api",
        "API",
        "Consumer",
        "Contracts",
        "Presentation",
        "Persistence",
        "Tests",
        "Web",
        "Worker",
        "Host",
        "Abstractions"
    )

    $excludedPattern = ($excludedSegments | ForEach-Object {
        [regex]::Escape($_)
    }) -join "|"

    $identifierPattern = (
        '(?<![A-Za-z0-9_])' +
        '(?:I?Franz[A-Za-z0-9_]*)' +
        '(?!\.(?:' + $excludedPattern + ')(?![A-Za-z0-9_]))' +
        '(?![A-Za-z0-9_])'
    )

    $Content = [regex]::Replace(
        $Content,
        $identifierPattern,
        {
            param($match)

            $token = "__CLONER_PROTECTED_$index`__"
            $index++

            $protectedValues[$token] = $match.Value

            return $token
        }
    )

    return @{
        Content = $Content
        Tokens  = $protectedValues
    }
}

function Restore-FrameworkIdentifiers {
    param(
        [string]$Content,
        [hashtable]$Tokens
    )

    foreach ($token in $Tokens.Keys) {
        $Content = $Content.Replace(
            $token,
            $Tokens[$token]
        )
    }

    return $Content
}

# ============================================================
# PROJECT IDENTITY REPLACEMENT
# ============================================================

function Replace-ProjectIdentity {
    param([string]$Content)

    if ([string]::IsNullOrEmpty($Content)) {
        return $Content
    }

    $protected = Protect-FrameworkIdentifiers $Content
    $Content = $protected.Content

    $Content = Replace-NameCaseInsensitive `
        -Value $Content `
        -OldValue $SourceProjectName `
        -NewValue $TargetProjectName

    return Restore-FrameworkIdentifiers `
        $Content `
        $protected.Tokens
}

# ============================================================
# SAFE FILE ENUMERATION
# ============================================================

function Is-InClonedScope {
    param([string]$FullPath)

    if (-not $TargetExists -or $Script:ClonedTopLevelNames.Count -eq 0) {
        return $true
    }

    $targetPrefix = $TargetRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    if (-not $FullPath.StartsWith($targetPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }

    $relative = $FullPath.Substring($targetPrefix.Length)
    $firstSegment = ($relative -split '[\\/]', 2)[0]

    return $Script:ClonedTopLevelNames.Contains($firstSegment)
}

function Get-SafeFiles {
    Get-ChildItem `
        -LiteralPath $TargetRoot `
        -Recurse `
        -File `
        -Force |
    Where-Object {
        !(Is-IgnoredPath $_.FullName) -and (Is-InClonedScope $_.FullName)
    }
}

# ============================================================
# COPY
# ============================================================

function Copy-Template {
    Write-Step "Copying template"

    $itemsToCopy = @(
        Get-ChildItem `
            -LiteralPath $SourceRoot `
            -Force |
        Where-Object {
            $_.Name -notin $IgnoredDirectories
        }
    )

    foreach ($item in $itemsToCopy) {
        $mappedName = if (Is-ProtectedPath $item.Name) {
            $item.Name
        }
        else {
            Replace-NameCaseInsensitive `
                -Value $item.Name `
                -OldValue $SourceProjectName `
                -NewValue $TargetProjectName
        }
        [void]$Script:ClonedTopLevelNames.Add($item.Name)
        [void]$Script:ClonedTopLevelNames.Add($mappedName)
    }

    if ($DryRun) {
        if (-not $TargetExists) {
            Write-Host "[DRY] Create target directory: $TargetRoot"
        }
        else {
            Write-Host "[DRY] Target exists; cloning into existing repository: $TargetRoot"
        }

        foreach ($item in $itemsToCopy) {
            Write-Host "[DRY] Copy $($item.FullName) -> $TargetRoot"
        }
        return
    }

    if (-not $TargetExists) {
        New-Item -ItemType Directory -Path $TargetRoot | Out-Null
    }
    else {
        Write-Host "Target exists; cloning into existing repository: $TargetRoot"
    }

    foreach ($item in $itemsToCopy) {
        Copy-Item `
            -LiteralPath $item.FullName `
            -Destination $TargetRoot `
            -Recurse `
            -Force
    }
}

# ============================================================
# RENAME TREE
# ============================================================

function Rename-Tree {
    Write-Step "Renaming directories and files"

    $items = @(
        Get-ChildItem `
            -LiteralPath $TargetRoot `
            -Recurse `
            -Force |
        Where-Object {
            !(Is-IgnoredPath $_.FullName) -and (Is-InClonedScope $_.FullName)
        } |
        Sort-Object `
            @{ Expression = { $_.PSIsContainer }; Descending = $false },
            @{ Expression = { ($_.FullName -split '[\\/]').Count }; Descending = $true },
            @{ Expression = { $_.FullName.Length }; Descending = $true }
    )

    foreach ($item in $items) {
        if (Is-ProtectedPath $item.Name) {
            continue
        }

        if ($item.Name.IndexOf(
            $SourceProjectName,
            [System.StringComparison]::OrdinalIgnoreCase
        ) -lt 0) {
            continue
        }

        $newName = Replace-NameCaseInsensitive `
            -Value $item.Name `
            -OldValue $SourceProjectName `
            -NewValue $TargetProjectName

        if ($newName -eq $item.Name) {
            continue
        }

        $parentDir = Split-Path -Parent $item.FullName
        $destinationPath = Join-Path $parentDir $newName

        if ($DryRun) {
            Write-Host "[DRY] Rename $($item.FullName) -> $newName"
            continue
        }

        if ($item.PSIsContainer) {
            [System.IO.Directory]::Move($item.FullName, $destinationPath)
        }
        else {
            [System.IO.File]::SetAttributes($item.FullName, [System.IO.FileAttributes]::Normal)
            Rename-Item -LiteralPath $item.FullName -NewName $newName -Force -ErrorAction Stop
        }

        Write-Host "Renamed: $($item.FullName) -> $newName"
    }
}

# ============================================================
# TEXT / PROJECT / SOLUTION PROCESSING
# ============================================================

function Process-TextFiles {
    Write-Step "Updating project references"

    foreach ($file in Get-SafeFiles) {
        if (Is-ProtectedPath $file.Name) {
            continue
        }

        if ($TextExtensions -notcontains $file.Extension) {
            continue
        }

        $content = [System.IO.File]::ReadAllText($file.FullName)
        $updated = Replace-ProjectIdentity $content

        if ($updated -ne $content) {
            Write-FileSafe $file.FullName $updated
        }
    }
}

function Process-Projects {
    Write-Step "Normalizing project identities"

    Get-SafeFiles |
        Where-Object { $_.Extension -eq ".csproj" } |
        ForEach-Object {
            if (Is-ProtectedPath $_.Name) {
                return
            }

            $content = [System.IO.File]::ReadAllText($_.FullName)
            $content = [regex]::Replace(
                $content,
                "(<AssemblyName>)$([regex]::Escape($SourceProjectName))(?=</AssemblyName>)",
                "`$1$TargetProjectName",
                [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
            )
            $content = [regex]::Replace(
                $content,
                "(<RootNamespace>)$([regex]::Escape($SourceProjectName))(?=</RootNamespace>)",
                "`$1$TargetProjectName",
                [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
            )

            $updated = Replace-ProjectIdentity $content
            if ($updated -ne $content) {
                Write-FileSafe $_.FullName $updated
            }
        }
}

function Process-Solutions {
    if ($SkipSolutionProcessing) {
        Write-Host "Solution processing skipped."
        return
    }

    Write-Step "Updating solutions"

    Get-SafeFiles |
        Where-Object { $_.Extension -in @(".sln", ".slnx") } |
        ForEach-Object {
            if (Is-ProtectedPath $_.Name) {
                return
            }

            $content = [System.IO.File]::ReadAllText($_.FullName)
            $updated = Replace-ProjectIdentity $content

            if ($updated -ne $content) {
                Write-FileSafe $_.FullName $updated
            }
        }
}

# ============================================================
# POST-PROCESS VALIDATION
# ============================================================

function Validate-Clone {
    Write-Step "Validating cloned project"

    $remaining = @()

    foreach ($file in Get-SafeFiles) {
        if ($TextExtensions -notcontains $file.Extension) {
            continue
        }

        if (Is-ProtectedPath $file.Name) {
            continue
        }

        $content = [System.IO.File]::ReadAllText($file.FullName)
        $stripped = (Protect-FrameworkIdentifiers $content).Content

        if ($stripped.IndexOf(
            $SourceProjectName,
            [System.StringComparison]::OrdinalIgnoreCase
        ) -ge 0) {
            $remaining += $file.FullName
        }
    }

    if ($remaining.Count -gt 0) {
        Write-Warning "Unprotected source identity references remain:"
        foreach ($path in $remaining) {
            Write-Warning $path
        }
    }
    else {
        Write-Host "No remaining unprotected source identity references found."
    }

    $frameworkReferences = @(
        Get-SafeFiles |
            Where-Object { $_.Extension -in $TextExtensions } |
            Select-String -Pattern "Franz\.Common" -List
    )

    Write-Host "Files retaining Franz.Common: $($frameworkReferences.Count)"
    Write-Host "Validation completed."
}

# ============================================================
# EXECUTION
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host " SERVICE TEMPLATE CLONER"
Write-Host "============================================================"

Write-Host "Source       : $SourceRoot"
Write-Host "Target       : $TargetRoot"
Write-Host "Target exists: $TargetExists"
Write-Host "Source name  : $SourceProjectName"
Write-Host "Target name  : $TargetProjectName"
Write-Host "Dry run      : $DryRun"
Write-Host "Protected    : $($ProtectedIdentifiers -join ', ')"
Write-Host "Prefixes     : $($ProtectedIdentifierPrefixes -join ', ')"

Copy-Template

if (-not $DryRun) {
    Rename-Tree
    Process-TextFiles
    Process-Projects
    Process-Solutions
    Validate-Clone
}
else {
    Write-Step "Dry run completed"
    Write-Host "No files or directories were modified."
}

Write-Host ""
Write-Host "============================================================"
Write-Host " CLONING COMPLETED"
Write-Host "============================================================"
Write-Host "Mode: $(if ($DryRun) { 'DRY RUN' } else { 'EXECUTION' })"