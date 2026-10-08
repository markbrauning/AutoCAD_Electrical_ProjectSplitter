# ------------------------------------------------------------
# AutoCAD Electrical Project Splitter
#
# Recommended launch method:
#   Use a .bat file to launch this script.
#
# The .bat file should run this script using:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "Split-AcadElectricalProject.ps1"
#
# What it does:
#   1. Asks the user to select an AutoCAD Electrical .wdp file.
#   2. Creates a SPLIT folder next to the selected .wdp.
#   3. Supports both common .wdp formats:
#        A. Nested drawing block format using =M, =C, =I, etc.
#        B. Flat format using repeated =====SUB= lines.
#   4. Splits drawing entries by =====SUB=x.
#   5. Supports nested SUB paths such as:
#        =====SUB=ALLEN BRADLEY/1769 COMPACTLOGIX
#   6. Creates one split .wdp file in each final split folder.
#   7. Copies .dwg files referenced by that split .wdp.
#   8. Copies the original .wdt file into each split folder.
#   9. Renames the copied .wdt to match the split .wdp.
# ------------------------------------------------------------

param(
    [string]$WdpPath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

function Select-WdpFile {
    Add-Type -AssemblyName System.Windows.Forms

    $dialog = New-Object System.Windows.Forms.OpenFileDialog
    $dialog.Title = "Select AutoCAD Electrical .wdp Project File"
    $dialog.Filter = "AutoCAD Electrical Project (*.wdp)|*.wdp|All Files (*.*)|*.*"
    $dialog.Multiselect = $false
    $dialog.CheckFileExists = $true
    $dialog.CheckPathExists = $true
    $dialog.RestoreDirectory = $true

    $result = $dialog.ShowDialog()

    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        return $dialog.FileName
    }

    throw "No .wdp file selected."
}

function Convert-ToSafePathSegment {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    $safe = $Name.Trim()

    foreach ($char in [System.IO.Path]::GetInvalidFileNameChars()) {
        $safe = $safe.Replace($char, "_")
    }

    $safe = $safe -replace "\s+", " "

    if ([string]::IsNullOrWhiteSpace($safe)) {
        $safe = "UNASSIGNED"
    }

    # Prevent problematic folder names ending in dot or space.
    $safe = $safe.TrimEnd(".", " ")

    if ([string]::IsNullOrWhiteSpace($safe)) {
        $safe = "UNASSIGNED"
    }

    return $safe
}

function Convert-SubValueToRelativeFolderPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$SubValue
    )

    $clean = $SubValue.Trim()

    if ([string]::IsNullOrWhiteSpace($clean)) {
        return "UNASSIGNED"
    }

    # Treat forward slash and backslash in the SUB value as nested structure.
    $parts = $clean -split "[/\\]+"

    $safeParts = @()

    foreach ($part in $parts) {
        $safePart = Convert-ToSafePathSegment -Name $part

        if (-not [string]::IsNullOrWhiteSpace($safePart)) {
            $safeParts += $safePart
        }
    }

    if ($safeParts.Count -eq 0) {
        return "UNASSIGNED"
    }

    return [System.IO.Path]::Combine($safeParts)
}

function Get-FinalFolderNameFromRelativePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RelativePath
    )

    $trimmed = $RelativePath.TrimEnd("\", "/")
    $name = Split-Path $trimmed -Leaf

    if ([string]::IsNullOrWhiteSpace($name)) {
        $name = "UNASSIGNED"
    }

    return $name
}

function Ensure-UniqueRelativeFolderPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$BasePath,

        [Parameter(Mandatory = $true)]
        [string]$RelativeFolderPath
    )

    $candidate = $RelativeFolderPath
    $counter = 2

    while (Test-Path (Join-Path $BasePath $candidate)) {
        $parent = Split-Path $RelativeFolderPath -Parent
        $leaf = Split-Path $RelativeFolderPath -Leaf
        $newLeaf = "$leaf ($counter)"

        if ([string]::IsNullOrWhiteSpace($parent)) {
            $candidate = $newLeaf
        }
        else {
            $candidate = Join-Path $parent $newLeaf
        }

        $counter++
    }

    return $candidate
}

function Get-SubValueFromBlock {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Block
    )

    foreach ($line in $Block) {
        if ($line -like "=====SUB=*") {
            return $line.Substring("=====SUB=".Length).Trim()
        }
    }

    return "UNASSIGNED"
}

function Get-DwgPathsFromBlock {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Block
    )

    $dwgPaths = @()

    foreach ($line in $Block) {
        $trimmed = $line.Trim()

        if ($trimmed -match "(?i)\.dwg$") {
            $dwgPaths += $trimmed
        }
    }

    return $dwgPaths
}

function Show-MessageBox {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter(Mandatory = $true)]
        [string]$Title,

        [string]$Icon = "Information"
    )

    Add-Type -AssemblyName System.Windows.Forms

    [System.Windows.Forms.MessageBox]::Show(
        $Message,
        $Title,
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::$Icon
    ) | Out-Null
}

try {
    # ------------------------------------------------------------
    # Select or validate source .wdp
    # ------------------------------------------------------------

    if ([string]::IsNullOrWhiteSpace($WdpPath)) {
        $WdpPath = Select-WdpFile
    }

    $WdpPath = [System.IO.Path]::GetFullPath($WdpPath)

    if (-not (Test-Path $WdpPath)) {
        throw "The selected .wdp file does not exist: $WdpPath"
    }

    $ProjectRoot = Split-Path $WdpPath -Parent
    $ProjectName = [System.IO.Path]::GetFileNameWithoutExtension($WdpPath)
    $SplitRoot = Join-Path $ProjectRoot "SPLIT"

    New-Item -ItemType Directory -Path $SplitRoot -Force | Out-Null

    Write-Host ""
    Write-Host "Source WDP  : $WdpPath"
    Write-Host "Project root: $ProjectRoot"
    Write-Host "Split root  : $SplitRoot"
    Write-Host ""

    # ------------------------------------------------------------
    # Read source .wdp
    #
    # Windows default encoding is usually safest for older ACE files.
    # ------------------------------------------------------------

    $encoding = [System.Text.Encoding]::Default
    $lines = [System.IO.File]::ReadAllLines($WdpPath, $encoding)

    # ------------------------------------------------------------
    # Separate project header from drawing blocks
    #
    # Supports two .wdp formats:
    #
    # Format A:
    #   =M
    #   ==...
    #   ===...
    #   =====SUB=...
    #   drawing.dwg
    #
    # Format B:
    #   =====SUB=...
    #   drawing.dwg
    #   =====SUB=...
    #   drawing.dwg
    #
    # Header = everything before the first drawing marker:
    #   - a single-equals drawing marker like =M, =C, =I
    #   - OR a direct =====SUB= line
    # ------------------------------------------------------------

    $headerLines = New-Object System.Collections.Generic.List[string]
    $blocks = New-Object System.Collections.Generic.List[object]
    $currentBlock = $null
    $foundFirstDrawingBlock = $false
    $usingFlatSubFormat = $false

    foreach ($line in $lines) {
        $isSingleEqualsBlockStart = $line -match "^=[^=]"
        $isSubLine = $line -like "=====SUB=*"

        if (-not $foundFirstDrawingBlock) {
            if ($isSingleEqualsBlockStart) {
                $foundFirstDrawingBlock = $true
                $usingFlatSubFormat = $false

                $currentBlock = New-Object System.Collections.Generic.List[string]
                $currentBlock.Add($line)
                continue
            }

            if ($isSubLine) {
                $foundFirstDrawingBlock = $true
                $usingFlatSubFormat = $true

                $currentBlock = New-Object System.Collections.Generic.List[string]
                $currentBlock.Add($line)
                continue
            }

            $headerLines.Add($line)
            continue
        }

        if ($usingFlatSubFormat) {
            # In flat format, every =====SUB= starts a new drawing block.
            if ($isSubLine) {
                if ($null -ne $currentBlock) {
                    $blocks.Add($currentBlock)
                }

                $currentBlock = New-Object System.Collections.Generic.List[string]
                $currentBlock.Add($line)
            }
            else {
                if ($null -ne $currentBlock) {
                    $currentBlock.Add($line)
                }
            }
        }
        else {
            # In nested format, only =M, =C, =I, etc. start new drawing blocks.
            if ($isSingleEqualsBlockStart) {
                if ($null -ne $currentBlock) {
                    $blocks.Add($currentBlock)
                }

                $currentBlock = New-Object System.Collections.Generic.List[string]
                $currentBlock.Add($line)
            }
            else {
                if ($null -ne $currentBlock) {
                    $currentBlock.Add($line)
                }
            }
        }
    }

    if ($null -ne $currentBlock) {
        $blocks.Add($currentBlock)
    }

    if ($blocks.Count -eq 0) {
        throw "No drawing blocks were found in the .wdp file."
    }

    Write-Host "Detected WDP format:"
    if ($usingFlatSubFormat) {
        Write-Host "  Flat =====SUB= format"
    }
    else {
        Write-Host "  Nested =M/=C/=I drawing block format"
    }
    Write-Host ""

    # ------------------------------------------------------------
    # Group drawing blocks by =====SUB=x
    # ------------------------------------------------------------

    $groups = @{}

    foreach ($block in $blocks) {
        $blockArray = @($block)
        $subValue = Get-SubValueFromBlock -Block $blockArray

        if (-not $groups.ContainsKey($subValue)) {
            $groups[$subValue] = New-Object System.Collections.Generic.List[object]
        }

        $groups[$subValue].Add($blockArray)
    }

    # ------------------------------------------------------------
    # Build stable folder paths for every SUB value.
    #
    # Important:
    #   If a SUB value contains "/" or "\", it creates nested folders.
    #
    # Example:
    #   ALLEN BRADLEY/1769 COMPACTLOGIX
    #
    # Creates:
    #   SPLIT\ALLEN BRADLEY\1769 COMPACTLOGIX
    # ------------------------------------------------------------

    $subToRelativeFolder = @{}
    $usedRelativeFolders = @{}

    foreach ($subValue in $groups.Keys) {
        $relativeFolder = Convert-SubValueToRelativeFolderPath -SubValue $subValue

        # Avoid collisions caused by illegal character replacement.
        $uniqueRelativeFolder = $relativeFolder
        $counter = 2

        while ($usedRelativeFolders.ContainsKey($uniqueRelativeFolder.ToLowerInvariant())) {
            $parent = Split-Path $relativeFolder -Parent
            $leaf = Split-Path $relativeFolder -Leaf
            $newLeaf = "$leaf ($counter)"

            if ([string]::IsNullOrWhiteSpace($parent)) {
                $uniqueRelativeFolder = $newLeaf
            }
            else {
                $uniqueRelativeFolder = Join-Path $parent $newLeaf
            }

            $counter++
        }

        $usedRelativeFolders[$uniqueRelativeFolder.ToLowerInvariant()] = $true
        $subToRelativeFolder[$subValue] = $uniqueRelativeFolder
    }

    # ------------------------------------------------------------
    # Find .wdt files beside the source .wdp
    #
    # The selected .wdt will be copied into every split folder
    # and renamed to match the split .wdp.
    #
    # Preference:
    #   1. A .wdt with the same base name as the selected .wdp.
    #   2. Otherwise, the first .wdt found in the project folder.
    # ------------------------------------------------------------

    $wdtFiles = @(
        Get-ChildItem -Path $ProjectRoot -File |
        Where-Object { $_.Extension -ieq ".wdt" }
    )

    $sourceWdt = $null

    if ($wdtFiles.Count -eq 0) {
        Write-Warning "No .wdt files were found next to the source .wdp in: $ProjectRoot"
    }
    else {
        $matchingWdt = @(
            $wdtFiles |
            Where-Object { $_.BaseName -ieq $ProjectName }
        )

        if ($matchingWdt.Count -gt 0) {
            $sourceWdt = $matchingWdt[0]
        }
        else {
            $sourceWdt = $wdtFiles[0]
        }

        Write-Host "Using source WDT:"
        Write-Host "  $($sourceWdt.FullName)"
        Write-Host ""
    }

    # ------------------------------------------------------------
    # Create split folders, split .wdp files, and copied drawings
    # ------------------------------------------------------------

    $summary = New-Object System.Collections.Generic.List[object]
    $missingDrawings = New-Object System.Collections.Generic.List[string]

    foreach ($subValue in $groups.Keys) {
        $relativeSplitFolder = $subToRelativeFolder[$subValue]
        $splitFolder = Join-Path $SplitRoot $relativeSplitFolder

        New-Item -ItemType Directory -Path $splitFolder -Force | Out-Null

        $splitFolderName = Get-FinalFolderNameFromRelativePath -RelativePath $relativeSplitFolder
        $splitWdpPath = Join-Path $splitFolder "$splitFolderName.wdp"

        $outputLines = New-Object System.Collections.Generic.List[string]

        foreach ($headerLine in $headerLines) {
            $outputLines.Add($headerLine)
        }

        foreach ($block in $groups[$subValue]) {
            foreach ($line in $block) {
                $outputLines.Add($line)
            }
        }

        [System.IO.File]::WriteAllLines($splitWdpPath, $outputLines, $encoding)

        # --------------------------------------------------------
        # Copy .wdt next to the split .wdp and rename it to match.
        #
        # Result:
        #   SplitFolder\
        #     SplitFolder.wdp
        #     SplitFolder.wdt
        # --------------------------------------------------------

        $wdtCopied = "No"

        if ($null -ne $sourceWdt) {
            $destWdt = Join-Path $splitFolder "$splitFolderName.wdt"
            Copy-Item -Path $sourceWdt.FullName -Destination $destWdt -Force
            $wdtCopied = "Yes"
        }

        # --------------------------------------------------------
        # Copy .dwg files referenced by this split project.
        #
        # DWG paths in the .wdp are relative to the original
        # project root. The same relative folder structure is
        # recreated under the split folder.
        # --------------------------------------------------------

        $copiedCount = 0
        $drawingCount = 0

        foreach ($block in $groups[$subValue]) {
            $dwgPaths = Get-DwgPathsFromBlock -Block $block

            foreach ($relativeDwgPath in $dwgPaths) {
                $drawingCount++

                $sourceDwg = Join-Path $ProjectRoot $relativeDwgPath
                $destDwg = Join-Path $splitFolder $relativeDwgPath
                $destDwgFolder = Split-Path $destDwg -Parent

                if (-not (Test-Path $sourceDwg)) {
                    $missingDrawings.Add($sourceDwg)
                    continue
                }

                New-Item -ItemType Directory -Path $destDwgFolder -Force | Out-Null
                Copy-Item -Path $sourceDwg -Destination $destDwg -Force

                $copiedCount++
            }
        }

        $summary.Add([PSCustomObject]@{
            SubProject     = $subValue
            Folder         = $splitFolder
            WdpFile        = $splitWdpPath
            DrawingRefs    = $drawingCount
            DrawingsCopied = $copiedCount
            WdtCopied      = $wdtCopied
        })
    }

    # ------------------------------------------------------------
    # Report
    # ------------------------------------------------------------

    Write-Host ""
    Write-Host "Split complete."
    Write-Host ""

    $summary | Sort-Object SubProject | Format-Table -AutoSize

    if ($missingDrawings.Count -gt 0) {
        Write-Host ""
        Write-Warning "Some drawings referenced in the .wdp could not be found:"
        $missingDrawings | Sort-Object -Unique | ForEach-Object {
            Write-Host "  $_"
        }
    }

    Write-Host ""
    Write-Host "Output created here:"
    Write-Host $SplitRoot

    $message = "Split complete.`n`nOutput created here:`n$SplitRoot"

    if ($missingDrawings.Count -gt 0) {
        $message += "`n`nWarning: Some referenced .dwg files could not be found. See the PowerShell window for details."
    }

    if ($null -eq $sourceWdt) {
        $message += "`n`nWarning: No source .wdt file was found, so no .wdt files were copied."
    }

    Show-MessageBox `
        -Message $message `
        -Title "AutoCAD Electrical Project Splitter" `
        -Icon "Information"
}
catch {
    Write-Host ""
    Write-Error $_.Exception.Message

    try {
        Show-MessageBox `
            -Message "An error occurred:`n`n$($_.Exception.Message)" `
            -Title "AutoCAD Electrical Project Splitter Error" `
            -Icon "Error"
    }
    catch {
        # If Windows Forms fails for some reason, still leave the console error visible.
    }
}
finally {
    Write-Host ""
    Write-Host "Press Enter to close this window..."
    Read-Host
}