# Zero-dependency PowerShell 8086 assembler + emulator verifier for ACCTUNE.COM
# Assembles acctune.asm directly (matching: nasm -f bin acctune.asm -o ACCTUNE.COM)
$ErrorActionPreference = 'Stop'

$r8Map  = @{ al=0; cl=1; dl=2; bl=3; ah=4; ch=5; dh=6; bh=7 }
$r16Map = @{ ax=0; cx=1; dx=2; bx=3; sp=4; bp=5; si=6; di=7 }
$segMap = @{ es=0; cs=1; ss=2; ds=3 }
$rmBase = @{ si=4; di=5; bx=7 }
$jccMap = @{ je=0x74; jz=0x74; jne=0x75; jnz=0x75; jb=0x72; jae=0x73; jbe=0x76; ja=0x77 }

function Parse-Imm([string]$s, [hashtable]$labels, [int]$pass) {
    $t = $s.Trim()
    if ($t -match "^'(.)'$") { return [int][char]$Matches[1] }
    if ($t -match '^0[xX]([0-9A-Fa-f]+)$') { return [Convert]::ToInt32($Matches[1], 16) }
    if ($t -match '^([0-9][0-9A-Fa-f]*)[hH]$') { return [Convert]::ToInt32($Matches[1], 16) }
    if ($t -match '^[0-9]+$') { return [int]$t }
    if ($t -match '^([A-Za-z_][A-Za-z0-9_]*)\+([0-9]+)$') {
        $sym = $Matches[1]; $off = [int]$Matches[2]
        if ($labels.ContainsKey($sym)) { return ([int]$labels[$sym] + $off) }
        if ($pass -eq 1) { return 0 }
    }
    if ($labels.ContainsKey($t)) { return [int]$labels[$t] }
    if ($pass -eq 1) { return 0x1000 }
    throw "Unknown symbol/immediate: $t"
}

function Parse-DbArgs([string]$rest) {
    $out = New-Object System.Collections.Generic.List[byte]
    $i = 0; $n = $rest.Length
    while ($i -lt $n) {
        while ($i -lt $n -and ($rest[$i] -eq ' ' -or $rest[$i] -eq "`t" -or $rest[$i] -eq ',')) { $i++ }
        if ($i -ge $n) { break }
        if ($rest[$i] -eq "'") {
            $i++
            while ($i -lt $n -and $rest[$i] -ne "'") { $out.Add([byte][char]$rest[$i]); $i++ }
            if ($i -lt $n -and $rest[$i] -eq "'") { $i++ }
        } else {
            $start = $i
            while ($i -lt $n -and $rest[$i] -ne ',') { $i++ }
            $tok = $rest.Substring($start, $i - $start).Trim()
            if ($tok.Length -gt 0) {
                $val = Parse-Imm $tok @{} 2
                $out.Add([byte]($val -band 0xFF))
            }
        }
    }
    return $out.ToArray()
}

function Assemble-Asm([string]$asmPath) {
    $lines = Get-Content -Path $asmPath
    $org = 0x0100
    $labels = @{}

    for ($pass = 1; $pass -le 3; $pass++) {
        $prevLabels = $labels.Clone()
        $buf = New-Object System.Collections.Generic.List[byte]
        $emit = { param([byte[]]$b) $buf.AddRange($b) }
        $emit16 = { param([int]$v) $buf.Add([byte]($v -band 0xFF)); $buf.Add([byte](($v -shr 8) -band 0xFF)) }
        $emit32 = {
            param([int]$v)
            $buf.Add([byte]($v -band 0xFF)); $buf.Add([byte](($v -shr 8) -band 0xFF))
            $buf.Add([byte](($v -shr 16) -band 0xFF)); $buf.Add([byte](($v -shr 24) -band 0xFF))
        }
        $lineNo = 0

        :lineLoop foreach ($raw in $lines) {
            $lineNo++
            # Strip ; comment outside single quotes
            $inQ = $false; $cut = $raw.Length
            for ($k = 0; $k -lt $raw.Length; $k++) {
                if ($raw[$k] -eq "'") { $inQ = -not $inQ }
                elseif (-not $inQ -and $raw[$k] -eq ';') { $cut = $k; break }
            }
            $line = $raw.Substring(0, $cut).Trim()
            if ($line.Length -eq 0) { continue }

            # Label with colon
            if ($line -match '^([A-Za-z_][A-Za-z0-9_]*):(.*)$') {
                $labels[$Matches[1]] = $org + $buf.Count
                $line = $Matches[2].Trim()
                if ($line.Length -eq 0) { continue }
            }
            # Data label without colon: name db ...
            if ($line -match '^([A-Za-z_][A-Za-z0-9_]*)\s+db\s+(.+)$') {
                $labels[$Matches[1]] = $org + $buf.Count
                & $emit (Parse-DbArgs $Matches[2])
                continue
            }
            if ($line -match '^db\s+(.+)$') {
                & $emit (Parse-DbArgs $Matches[1])
                continue
            }
            if ($line -match '^bits\s+16$' -or $line -match '^org\s+100h$') { continue }

            $parts = $line -split '\s+', 2
            $op = $parts[0].ToLower()
            $argStr = if ($parts.Count -gt 1) { $parts[1].Trim() } else { "" }

            switch ($op) {
                'cld'    { & $emit @(0xFC); continue lineLoop }
                'cli'    { & $emit @(0xFA); continue lineLoop }
                'sti'    { & $emit @(0xFB); continue lineLoop }
                'ret'    { & $emit @(0xC3); continue lineLoop }
                'retf'   { & $emit @(0xCB); continue lineLoop }
                'stosb'  { & $emit @(0xAA); continue lineLoop }
                'lodsb'  { & $emit @(0xAC); continue lineLoop }
                'wbinvd' { & $emit @(0x0F, 0x09); continue lineLoop }
                'rep'    {
                    $ra = $argStr.ToLower()
                    if ($ra -eq 'lodsd') { & $emit @(0xF3, 0x66, 0xAD); continue lineLoop }
                    if ($ra -eq 'movsb') { & $emit @(0xF3, 0xA4); continue lineLoop }
                    throw "Line $lineNo : unsupported rep $argStr"
                }
                'repe'   {
                    if ($argStr.ToLower() -eq 'cmpsb') { & $emit @(0xF3, 0xA6); continue lineLoop }
                    throw "Line $lineNo : unsupported repe $argStr"
                }
                'smsw'   {
                    $r = $argStr.ToLower()
                    if ($r16Map.ContainsKey($r)) { & $emit @(0x0F, 0x01, [byte](0xE0 + $r16Map[$r])); continue lineLoop }
                    throw "Line $lineNo : unsupported smsw $argStr"
                }
                'push'   {
                    $r = $argStr.ToLower()
                    if ($r16Map.ContainsKey($r)) { & $emit @([byte](0x50 + $r16Map[$r])) }
                    elseif ($r -eq 'es') { & $emit @(0x06) }
                    elseif ($r -eq 'ds') { & $emit @(0x1E) }
                    else { throw "Line $lineNo : unsupported push $argStr" }
                    continue lineLoop
                }
                'pop'    {
                    $r = $argStr.ToLower()
                    if ($r16Map.ContainsKey($r)) { & $emit @([byte](0x58 + $r16Map[$r])) }
                    elseif ($r -eq 'es') { & $emit @(0x07) }
                    elseif ($r -eq 'ds') { & $emit @(0x1F) }
                    else { throw "Line $lineNo : unsupported pop $argStr" }
                    continue lineLoop
                }
                'inc'   {
                    $r = $argStr.ToLower()
                    if ($r16Map.ContainsKey($r)) { & $emit @([byte](0x40 + $r16Map[$r])) }
                    elseif ($r8Map.ContainsKey($r)) { & $emit @(0xFE, [byte](0xC0 + $r8Map[$r])) }
                    else { throw "Line $lineNo : unsupported inc $argStr" }
                    continue lineLoop
                }
                'dec'   {
                    $r = $argStr.ToLower()
                    if ($r16Map.ContainsKey($r)) { & $emit @([byte](0x48 + $r16Map[$r])) }
                    elseif ($r8Map.ContainsKey($r)) { & $emit @(0xFE, [byte](0xC8 + $r8Map[$r])) }
                    else { throw "Line $lineNo : unsupported dec $argStr" }
                    continue lineLoop
                }
                'int'   { & $emit @(0xCD, [byte](Parse-Imm $argStr $labels $pass)); continue lineLoop }
                'call'  {
                    if ($argStr -match '^far\s+\[cs:(.+)\]$') {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        & $emit @(0x2E, 0xFF, 0x1E); & $emit16 $a; continue lineLoop
                    }
                    $target = Parse-Imm $argStr $labels $pass
                    $disp = $target - ($org + $buf.Count + 3)
                    & $emit @(0xE8); & $emit16 $disp; continue lineLoop
                }
                'jmp'   {
                    if ($argStr -match '^short\s+(.+)$') {
                        $target = Parse-Imm $Matches[1] $labels $pass
                        $disp = if ($pass -eq 1) { 0 } else { $target - ($org + $buf.Count + 2) }
                        if ($disp -lt -128 -or $disp -gt 127) { throw "Line $lineNo : jmp short out of range ($disp)" }
                        & $emit @(0xEB, [byte]($disp -band 0xFF))
                    } else {
                        $target = Parse-Imm $argStr $labels $pass
                        $disp = $target - ($org + $buf.Count + 3)
                        & $emit @(0xE9); & $emit16 $disp
                    }
                    continue lineLoop
                }
                default {
                    if ($jccMap.ContainsKey($op)) {
                        $target = Parse-Imm $argStr $labels $pass
                        $disp = if ($pass -eq 1) { 0 } else { $target - ($org + $buf.Count + 2) }
                        if ($disp -lt -128 -or $disp -gt 127) { throw "Line $lineNo : $op out of rel8 range ($disp) to $argStr" }
                        & $emit @([byte]$jccMap[$op], [byte]($disp -band 0xFF))
                        continue lineLoop
                    }
                }
            }

            # Two-operand instructions (split on first comma outside quotes)
            $inQ = $false; $comma = -1
            for ($k = 0; $k -lt $argStr.Length; $k++) {
                if ($argStr[$k] -eq "'") { $inQ = -not $inQ }
                elseif (-not $inQ -and $argStr[$k] -eq ',') { $comma = $k; break }
            }
            if ($comma -lt 0) { throw "Line $lineNo : unsupported instruction '$line'" }
            $dst = $argStr.Substring(0, $comma).Trim()
            $src = $argStr.Substring($comma + 1).Trim()
            $dl = $dst.ToLower(); $sl = $src.ToLower()

            switch ($op) {
                'mov' {
                    if ($dl -eq 'eax' -and $sl -eq 'cr0') {
                        & $emit @(0x0F, 0x20, 0xC0)
                    } elseif ($dl -eq 'cr0' -and $sl -eq 'eax') {
                        & $emit @(0x0F, 0x22, 0xC0)
                    } elseif ($dl -eq 'edx' -and $sl -eq 'eax') {
                        & $emit @(0x66, 0x89, 0xC2)
                    } elseif ($dl -eq 'eax' -and $sl -eq '[si]') {
                        & $emit @(0x66, 0x8B, 0x04)
                    } elseif ($dl -eq 'eax' -and $sl -eq '[es:di]') {
                        & $emit @(0x26, 0x66, 0x8B, 0x05)
                    } elseif ($dl -eq 'eax') {
                        & $emit @(0x66, 0xB8); & $emit32 (Parse-Imm $src $labels $pass)
                    } elseif ($dl -eq '[si]' -and $sl -eq 'eax') {
                        & $emit @(0x66, 0x89, 0x04)
                    } elseif ($dl -eq '[es:di]' -and $sl -eq 'eax') {
                        & $emit @(0x26, 0x66, 0x89, 0x05)
                    } elseif ($dl -match '^byte\s+\[es:di\]$') {
                        & $emit @(0x26, 0xC6, 0x05, [byte]((Parse-Imm $src $labels $pass) -band 0xFF))
                    } elseif ($segMap.ContainsKey($dl) -and $r16Map.ContainsKey($sl)) {
                        & $emit @(0x8E, [byte](0xC0 + $segMap[$dl]*8 + $r16Map[$sl]))
                    } elseif ($r16Map.ContainsKey($dl) -and $segMap.ContainsKey($sl)) {
                        & $emit @(0x8C, [byte](0xC0 + $segMap[$sl]*8 + $r16Map[$dl]))
                    } elseif ($r16Map.ContainsKey($dl) -and $r16Map.ContainsKey($sl)) {
                        & $emit @(0x89, [byte](0xC0 + $r16Map[$sl]*8 + $r16Map[$dl]))
                    } elseif ($r16Map.ContainsKey($dl) -and $src -match '^\[es:bx(?:\+([0-9]+))?\]$') {
                        if ($Matches[1]) {
                            & $emit @(0x26, 0x8B, [byte](0x40 + $r16Map[$dl]*8 + 7), [byte][int]$Matches[1])
                        } else {
                            & $emit @(0x26, 0x8B, [byte]($r16Map[$dl]*8 + 7))
                        }
                    } elseif ($dl -eq 'ax' -and $src -match '^\[cs:(.+)\]$') {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        & $emit @(0x2E, 0xA1); & $emit16 $a
                    } elseif ($dl -eq 'ax' -and $src -match '^\[(.+)\]$') {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        & $emit @(0xA1); & $emit16 $a
                    } elseif ($dst -match '^\[(.+)\]$' -and $sl -eq 'ax') {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        & $emit @(0xA3); & $emit16 $a
                    } elseif ($r16Map.ContainsKey($dl)) {
                        $v = Parse-Imm $src $labels $pass
                        & $emit @([byte](0xB8 + $r16Map[$dl])); & $emit16 $v
                    } elseif ($r8Map.ContainsKey($dl) -and $r8Map.ContainsKey($sl)) {
                        & $emit @(0x88, [byte](0xC0 + $r8Map[$sl]*8 + $r8Map[$dl]))
                    } elseif ($r8Map.ContainsKey($dl) -and $src -match '^\[(si|di|bx)\]$') {
                        & $emit @(0x8A, [byte]($r8Map[$dl]*8 + $rmBase[$Matches[1].ToLower()]))
                    } elseif ($r8Map.ContainsKey($dl) -and $src -match '^\[(si|di|bx)\+([0-9]+)\]$') {
                        & $emit @(0x8A, [byte](0x40 + $r8Map[$dl]*8 + $rmBase[$Matches[1].ToLower()]), [byte][int]$Matches[2])
                    } elseif ($r8Map.ContainsKey($dl) -and $src -match '^\[(.+)\]$') {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        if ($dl -eq 'al') { & $emit @(0xA0); & $emit16 $a }
                        else { & $emit @(0x8A, [byte](0x06 + $r8Map[$dl]*8)); & $emit16 $a }
                    } elseif ($r8Map.ContainsKey($dl)) {
                        & $emit @([byte](0xB0 + $r8Map[$dl]), [byte]((Parse-Imm $src $labels $pass) -band 0xFF))
                    } elseif ($dst -match '^\[(si|di|bx)\]$' -and $r8Map.ContainsKey($sl)) {
                        & $emit @(0x88, [byte]($r8Map[$sl]*8 + $rmBase[$Matches[1].ToLower()]))
                    } elseif ($dst -match '^\[(si|di|bx)\+([0-9]+)\]$' -and $r8Map.ContainsKey($sl)) {
                        & $emit @(0x88, [byte](0x40 + $r8Map[$sl]*8 + $rmBase[$Matches[1].ToLower()]), [byte][int]$Matches[2])
                    } elseif ($dst -match '^byte\s+\[(.+)\]$') {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        $v = Parse-Imm $src $labels $pass
                        & $emit @(0xC6, 0x06); & $emit16 $a; & $emit @([byte]($v -band 0xFF))
                    } elseif ($dst -match '^\[(.+)\]$' -and $r8Map.ContainsKey($sl)) {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        if ($sl -eq 'al') { & $emit @(0xA2); & $emit16 $a }
                        else { & $emit @(0x88, [byte](0x06 + $r8Map[$sl]*8)); & $emit16 $a }
                    } else { throw "Line $lineNo : unsupported mov $dst, $src" }
                }
                'xor' {
                    if ($r16Map.ContainsKey($dl) -and $r16Map.ContainsKey($sl)) { & $emit @(0x31, [byte](0xC0 + $r16Map[$sl]*8 + $r16Map[$dl])) }
                    elseif ($r8Map.ContainsKey($dl) -and $r8Map.ContainsKey($sl)) { & $emit @(0x30, [byte](0xC0 + $r8Map[$sl]*8 + $r8Map[$dl])) }
                    else { throw "Line $lineNo : unsupported xor" }
                }
                'add' {
                    if ($r16Map.ContainsKey($dl) -and $r16Map.ContainsKey($sl)) { & $emit @(0x01, [byte](0xC0 + $r16Map[$sl]*8 + $r16Map[$dl])) }
                    elseif ($r16Map.ContainsKey($dl)) {
                        $v = Parse-Imm $src $labels $pass
                        if ($v -ge -128 -and $v -le 127) { & $emit @(0x83, [byte](0xC0 + $r16Map[$dl]), [byte]($v -band 0xFF)) }
                        elseif ($dl -eq 'ax') { & $emit @(0x05); & $emit16 $v }
                        else { & $emit @(0x81, [byte](0xC0 + $r16Map[$dl])); & $emit16 $v }
                    }
                    elseif ($dl -eq 'al') { & $emit @(0x04, [byte](Parse-Imm $src $labels $pass)) }
                    else { throw "Line $lineNo : unsupported add" }
                }
                'sub' {
                    if ($r16Map.ContainsKey($dl)) {
                        $v = Parse-Imm $src $labels $pass
                        if ($v -ge -128 -and $v -le 127) { & $emit @(0x83, [byte](0xE8 + $r16Map[$dl]), [byte]($v -band 0xFF)) }
                        elseif ($dl -eq 'ax') { & $emit @(0x2D); & $emit16 $v }
                        else { & $emit @(0x81, [byte](0xE8 + $r16Map[$dl])); & $emit16 $v }
                    } elseif ($dl -eq 'al') { & $emit @(0x2C, [byte](Parse-Imm $src $labels $pass)) }
                    else { throw "Line $lineNo : unsupported sub" }
                }
                'and' {
                    if ($dl -eq 'eax') { & $emit @(0x66, 0x25); & $emit32 (Parse-Imm $src $labels $pass) }
                    elseif ($dst -match '^byte\s+\[es:(.+)\]$') {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        & $emit @(0x26, 0x80, 0x26); & $emit16 $a; & $emit @([byte](Parse-Imm $src $labels $pass))
                    }
                    elseif ($dl -eq 'al' -and $r8Map.ContainsKey($sl)) { & $emit @(0x20, [byte](0xC0 + $r8Map[$sl]*8)) }
                    elseif ($dl -eq 'al') { & $emit @(0x24, [byte](Parse-Imm $src $labels $pass)) }
                    else { throw "Line $lineNo : unsupported and $dst, $src" }
                }
                'or' {
                    if ($dl -eq 'eax') { & $emit @(0x66, 0x0D); & $emit32 (Parse-Imm $src $labels $pass) }
                    elseif ($dst -match '^byte\s+\[es:(.+)\]$') {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        & $emit @(0x26, 0x80, 0x0E); & $emit16 $a; & $emit @([byte](Parse-Imm $src $labels $pass))
                    }
                    elseif ($dl -eq 'al' -and $r8Map.ContainsKey($sl)) { & $emit @(0x08, [byte](0xC0 + $r8Map[$sl]*8)) }
                    elseif ($dl -eq 'al') { & $emit @(0x0C, [byte](Parse-Imm $src $labels $pass)) }
                    else { throw "Line $lineNo : unsupported or $dst, $src" }
                }
                'cmp' {
                    if ($dl -eq 'eax' -and $sl -eq 'edx') {
                        & $emit @(0x66, 0x39, 0xD0)
                    } elseif ($dl -eq 'eax') {
                        & $emit @(0x66, 0x3D); & $emit32 (Parse-Imm $src $labels $pass)
                    } elseif ($r16Map.ContainsKey($dl)) {
                        $v = Parse-Imm $src $labels $pass
                        if ($v -ge -128 -and $v -le 127) { & $emit @(0x83, [byte](0xF8 + $r16Map[$dl]), [byte]($v -band 0xFF)) }
                        elseif ($dl -eq 'ax') { & $emit @(0x3D); & $emit16 $v }
                        else { & $emit @(0x81, [byte](0xF8 + $r16Map[$dl])); & $emit16 $v }
                    } elseif ($dst -match '^byte\s+\[(si|di|bx)\]$') {
                        & $emit @(0x80, [byte](0x38 + $rmBase[$Matches[1].ToLower()]), [byte](Parse-Imm $src $labels $pass))
                    } elseif ($dst -match '^byte\s+\[(.+)\]$') {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        & $emit @(0x80, 0x3E); & $emit16 $a; & $emit @([byte](Parse-Imm $src $labels $pass))
                    } elseif ($r8Map.ContainsKey($dl) -and $src -match '^\[(si|di|bx)\]$') {
                        & $emit @(0x3A, [byte]($r8Map[$dl]*8 + $rmBase[$Matches[1].ToLower()]))
                    } elseif ($r8Map.ContainsKey($dl) -and $src -match '^\[(.+)\]$') {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        & $emit @(0x3A, [byte](0x06 + $r8Map[$dl]*8)); & $emit16 $a
                    } elseif ($dl -eq 'al') {
                        & $emit @(0x3C, [byte](Parse-Imm $src $labels $pass))
                    } elseif ($r8Map.ContainsKey($dl)) {
                        & $emit @(0x80, [byte](0xF8 + $r8Map[$dl]), [byte](Parse-Imm $src $labels $pass))
                    } else { throw "Line $lineNo : unsupported cmp $dst, $src" }
                }
                'test' {
                    if ($dst -match '^byte\s+\[(.+)\]$') {
                        $a = Parse-Imm $Matches[1] $labels $pass
                        & $emit @(0xF6, 0x06); & $emit16 $a; & $emit @([byte](Parse-Imm $src $labels $pass))
                    } elseif ($dl -eq 'al') {
                        & $emit @(0xA8, [byte](Parse-Imm $src $labels $pass))
                    } elseif ($r8Map.ContainsKey($dl)) {
                        & $emit @(0xF6, [byte](0xC0 + $r8Map[$dl]), [byte](Parse-Imm $src $labels $pass))
                    } else { throw "Line $lineNo : unsupported test $dst, $src" }
                }
                'shr' {
                    if ($dl -eq 'al' -and $sl -eq 'cl') { & $emit @(0xD2, 0xE8) }
                    elseif ($dl -eq 'eax') { & $emit @(0x66, 0xC1, 0xE8, [byte](Parse-Imm $src $labels $pass)) }
                    else { throw "Line $lineNo : unsupported shr $dst, $src" }
                }
                'in'  {
                    if ($dl -eq 'al' -and $sl -eq 'dx') { & $emit @(0xEC) }
                    else { & $emit @(0xE4, [byte](Parse-Imm $src $labels $pass)) }
                }
                'out' {
                    if ($dl -eq 'dx' -and $sl -eq 'al') { & $emit @(0xEE) }
                    else { & $emit @(0xE6, [byte](Parse-Imm $dst $labels $pass)) }
                }
                default { throw "Line $lineNo : unsupported op '$op'" }
            }
        }
        if ($pass -eq 3) {
            foreach ($k in $labels.Keys) {
                if ($prevLabels[$k] -ne $labels[$k]) { throw "Assembler pass drift on label $k" }
            }
        }
    }
    $vcLen = [int]$labels['vram_code_end'] - [int]$labels['vram_code']
    if ($vcLen -le 0 -or $vcLen -gt 0x240) {
        throw "vram_code size ($vcLen bytes) exceeds 576-byte D000:0000..023F slot!"
    }
    $bssEnd = [int]$labels['vram_bak'] + 0x0400
    if ($bssEnd -gt 0xFE00) {
        throw "BSS end ($bssEnd) too close to .COM stack!"
    }
    return $buf.ToArray()
}

$asmPath = Join-Path $PSScriptRoot 'acctune.asm'
$outPath = Join-Path $PSScriptRoot 'ACCTUNE.COM'
$bytes = Assemble-Asm $asmPath
[System.IO.File]::WriteAllBytes($outPath, $bytes)

# ---- 8086/486 Emulator Test Harness ----
$hwRegs = @{
    0x02 = 0x10; 0x04 = 0x54; 0x05 = 0x18; 0x0B = 0x05
    0x0C = 0x00; 0x0D = 0x00; 0x0E = 0x00; 0x0F = 0x00; 0x10 = 0x00; 0x11 = 0x00
    0x18 = 0x20; 0x19 = 0x00; 0x1A = 0x00; 0x1D = 0x00; 0x1E = 0x00
}
# Note: preserve original test baseline 18h=00h for legacy tests, then test 18h=20h cacheless BIOS state explicitly
$hwRegs[0x18] = 0x00
$cr0 = 0x60000010   # Cache Disabled in BIOS Setup: CD=1, NW=1, ET=1, PE=0 (Real Mode)
$bda40BB = 0x00     # [0040:00BB] b7 = 0 (BIOS INT 15h keeps L1 disabled until /L1+ sets b7=1)
$cmosRegs = @{ 0x3D = 0x10; 0x3F = 0x01 } # PB430 POST detected L2 present (3Dh b4=1), 128 KB (3Fh b1:0=01)
$vgaPresent = $true
$nonCirrusMode = 'unmapped' # 'unmapped' (reads FFh) or 'scratch' (generic R/W SR06)
$nonCirrusSr06Init = 0x5A
$nonCirrusSr06 = $nonCirrusSr06Init
$vgaIdxInit = 0x03
$vgaIdx = $vgaIdxInit
$vgaRegs = @{ 0x06 = 0x12; 0x0F = 0x10; 0x16 = 0xD8; 0x17 = 0x31; 0x1F = 0x1C }
$csSeg = 0x0A00
$pspMemTop = 0x9FFF
$sramStuckOr  = 0
$sramAddrMask = 0x1FFFC   # Healthy 128 KB Data SRAM: A16..A2 decoded, A17+ wraps
$tagForceHit  = $false
$burstBroken  = $false
$vramUnmapped = $false

function Run-Emu([string]$cmdTail) {
    $mem = New-Object byte[] 0x10000
    $mem[2] = [byte]($script:pspMemTop -band 0xFF); $mem[3] = [byte](($script:pspMemTop -shr 8) -band 0xFF)
    $tb = [System.Text.Encoding]::ASCII.GetBytes($cmdTail)
    $mem[0x80] = [byte]$tb.Length
    for ($i = 0; $i -lt $tb.Length; $i++) { $mem[0x81 + $i] = $tb[$i] }
    $mem[0x81 + $tb.Length] = 0x0D
    [Array]::Copy($bytes, 0, $mem, 0x100, $bytes.Length)

    $r = @(0,0,0,0, 0xFFFE, 0, 0, 0) # ax,cx,dx,bx,sp,bp,si,di
    $eaxHi = 0; $edxHi = 0; $cs = $script:csSeg; $ss = $cs; $es = $cs; $ds = $cs
    $isDiagRun = ($cmdTail -match '/(l2)?diag(\s|$)')
    $vramInit = New-Object byte[] 0x0400
    for ($vi = 0; $vi -lt 0x0400; $vi++) { $vramInit[$vi] = [byte](($vi * 37 + 0x5A) -band 0xFF) }
    $vram = [byte[]]$vramInit.Clone()
    $dramDwords = @{ 0x20300 = 0xDEADC0DE; 0x20700 = 0x13572468; 0x40000 = 0xCAFE1234; 0x40100 = 0x778899AA; 0x60000 = 0xBEEF4321 }
    $sramData = @{}; $sramTags = @{}
    $ip = 0x100; $zf=$false; $cf=$false; $df=$true; $iflag=$true
    $idx = 0; $cmosIdx = 0; $nmiMasked = $false
    $ioBad = $false; $writes = 0; $writeOrder = New-Object System.Collections.Generic.List[byte]
    $wbinvds = 0; $sweeps = 0; $sweepMask = 0
    $l2TagsClean = (($hwRegs[0x04] -band 0x01) -ne 0)
    $l2DirtyWb   = (($hwRegs[0x04] -band 0x01) -ne 0) -and (($hwRegs[0x1E] -band 0x20) -ne 0)
    $vgaTouches = 0; $vgaWrites = 0; $vgaUnlockedAccess = $false; $out = ""; $rc = -1
    $script:vgaIdx = $script:vgaIdxInit
    $script:nonCirrusSr06 = $script:nonCirrusSr06Init

    $getR8 = { param($n) if ($n -lt 4) { $r[$n] -band 0xFF } else { ($r[$n-4] -shr 8) -band 0xFF } }
    $setR8 = { param($n,$v) $v = $v -band 0xFF; if ($n -lt 4) { $r[$n] = ($r[$n] -band 0xFF00) -bor $v } else { $r[$n-4] = ($r[$n-4] -band 0x00FF) -bor ($v -shl 8) } }
    $rd16 = { param($a) [int]$mem[$a] + (([int]$mem[$a+1]) -shl 8) }
    $s8 = { param([byte]$b) if ($b -ge 128) { $b - 256 } else { [int]$b } }
    $s16 = { param([int]$w) if ($w -ge 32768) { $w - 65536 } else { $w } }
    $script:ip = $ip
    $origR02Init = [int]$hwRegs[0x02]
    $fetch8 = {
        if ($isDiagRun -and (($hwRegs[0x04] -band 1) -ne 0)) {
            if ($cs -ne 0xD000) { throw ("HAZARD: /DIAG code fetch from CS={0:X4}:{1:X4} while L2 ON!" -f $cs, $script:ip) }
            if ((($script:cr0 -shr 16) -band 0x6000) -ne 0x6000) { throw "HAZARD: /DIAG L2 probe ran with CPU L1 enabled!" }
        }
        $p = $script:ip; $script:ip = ($p + 1) -band 0xFFFF
        if ($cs -eq 0xD000) {
            if ($script:vramUnmapped -or (($hwRegs[0x02] -band 0x04) -eq 0)) { return [byte]0xFF }
            return [byte]$vram[$p]
        }
        if ($cs -eq $script:csSeg) { return [byte]$mem[$p] }
        throw ("Bad CS={0:X4} on fetch" -f $cs)
    }
    $fetch16 = {
        $lo = [int](& $fetch8); $hi = [int](& $fetch8)
        return ($lo + ($hi -shl 8))
    }
    $push16 = {
        param([int]$v)
        if ($isDiagRun -and (($hwRegs[0x04] -band 1) -ne 0)) {
            if ($ss -ne 0xD000) { throw ("HAZARD: /DIAG stack push to DRAM SS={0:X4} while L2 ON!" -f $ss) }
            if (($hwRegs[0x1A] -band 0x18) -eq 0x10) { throw "HAZARD: stack push executed while EKH=1!" }
        }
        $r[4] = ($r[4] - 2) -band 0xFFFF; $spOff = $r[4]
        $lo = [byte]($v -band 0xFF); $hi = [byte](($v -shr 8) -band 0xFF)
        if ($ss -eq 0xD000) {
            if ((($hwRegs[0x02] -band 0x04) -ne 0) -and (($hwRegs[0x02] -band 0x20) -eq 0)) {
                $vram[$spOff] = $lo; $vram[$spOff + 1] = $hi
            }
        }
        elseif ($ss -eq $script:csSeg) { $mem[$spOff] = $lo; $mem[$spOff + 1] = $hi }
        else { throw ("Bad SS={0:X4} on push" -f $ss) }
    }
    $pop16 = {
        if ($isDiagRun -and (($hwRegs[0x04] -band 1) -ne 0)) {
            if ($ss -ne 0xD000) { throw ("HAZARD: /DIAG stack pop from DRAM SS={0:X4} while L2 ON!" -f $ss) }
            if (($hwRegs[0x1A] -band 0x18) -eq 0x10) { throw "HAZARD: stack pop executed while EKH=1!" }
        }
        $spOff = $r[4]; $r[4] = ($r[4] + 2) -band 0xFFFF
        if ($ss -eq 0xD000) { return ([int]$vram[$spOff] + (([int]$vram[$spOff + 1]) -shl 8)) }
        elseif ($ss -eq $script:csSeg) { return ([int]$mem[$spOff] + (([int]$mem[$spOff + 1]) -shl 8)) }
        else { throw ("Bad SS={0:X4} on pop" -f $ss) }
    }
    $segRd8 = {
        param([int]$seg, [int]$off)
        if ($seg -eq 0xD000) {
            if ($script:vramUnmapped -or (($hwRegs[0x02] -band 0x04) -eq 0)) { return [byte]0xFF }
            return [byte]$vram[$off]
        }
        if ($seg -eq $script:csSeg) { return [byte]$mem[$off] }
        throw ("Bad segRd8 {0:X4}:{1:X4}" -f $seg, $off)
    }
    $segWr8 = {
        param([int]$seg, [int]$off, [byte]$val)
        if ($seg -eq 0xD000) {
            if (-not $script:vramUnmapped -and (($hwRegs[0x02] -band 0x04) -ne 0) -and (($hwRegs[0x02] -band 0x20) -eq 0)) {
                $vram[$off] = $val
            }
            return
        }
        if ($seg -eq $script:csSeg) { $mem[$off] = $val; return }
        throw ("Bad segWr8 {0:X4}:{1:X4}" -f $seg, $off)
    }
    $eaOf = {
        param($mod, $rm)
        if ($mod -eq 0 -and $rm -eq 6) { return (& $fetch16) }
        $base = switch ($rm) { 4 { $r[6] } 5 { $r[7] } 7 { $r[3] } default { throw "bad rm $rm" } }
        if ($mod -eq 1) { $d = & $s8 (& $fetch8); return ($base + $d) -band 0xFFFF }
        return $base
    }

    $isCacheable = {
        param([int]$phys)
        # Check region 3 (10h size, 11h base in 256 KB units)
        $szCode = $hwRegs[0x10] -band 0x0F
        if ($szCode -gt 0) {
            $base = ([int]$hwRegs[0x11]) -shl 18
            $len  = 0x2000 -shl $szCode
            if ($phys -ge $base -and $phys -lt ($base + $len)) { return $false }
        }
        return $true
    }
    $busRead32 = {
        param([int]$phys)
        $dramVal = if ($dramDwords.ContainsKey($phys)) { [int]$dramDwords[$phys] } else { 0 }
        if (($hwRegs[0x04] -band 1) -eq 0) { return $dramVal }
        $mode1a = $hwRegs[0x1A] -band 0x18
        $idxSram = $phys -band $script:sramAddrMask
        $tagVal  = ($phys -shr 17) -band 0x7F
        if ($mode1a -eq 0x10) {
            $v = if ($sramData.ContainsKey($idxSram)) { [int]$sramData[$idxSram] } else { -1 }
            return ($v -bor $script:sramStuckOr)
        }
        if (-not (& $isCacheable $phys)) { return $dramVal }
        $isBurst16 = (($hwRegs[0x04] -band 0x10) -ne 0)
        $lineIdx = if ($isBurst16) { $idxSram -band 0x1FFF0 } else { $idxSram -band 0x1FFFC }
        if ($mode1a -eq 0x08) {
            $sramData[$idxSram] = $dramVal
            $sramTags[$lineIdx] = $tagVal
            return $dramVal
        }
        $curTag = if ($sramTags.ContainsKey($lineIdx)) { [int]$sramTags[$lineIdx] } else { -1 }
        if ($script:tagForceHit -or ($curTag -eq $tagVal)) {
            $v = if ($sramData.ContainsKey($idxSram)) { [int]$sramData[$idxSram] } else { -1 }
            return ($v -bor $script:sramStuckOr)
        }
        # Cache miss -> fill 4B line (b4=0) or 16B burst line (b4=1)
        $sramTags[$lineIdx] = $tagVal
        if ($isBurst16) {
            $pBase = $phys -band 0xFFFF0
            for ($b = 0; $b -lt 16; $b += 4) {
                $dv = if ($dramDwords.ContainsKey($pBase + $b)) { [int]$dramDwords[$pBase + $b] } else { 0 }
                if ($script:burstBroken -and $b -gt 0) { $dv = $dv -bxor 0xFFFFFFFF }
                $sramData[($pBase + $b) -band $script:sramAddrMask] = $dv
            }
        } else {
            $sramData[$idxSram] = $dramVal
        }
        return (($sramData[$idxSram]) -bor $script:sramStuckOr)
    }
    $busWrite32 = {
        param([int]$phys, [int]$val)
        if (($hwRegs[0x04] -band 1) -eq 0) { $dramDwords[$phys] = $val; return }
        $mode1a = $hwRegs[0x1A] -band 0x18
        $idxSram = $phys -band $script:sramAddrMask
        $tagVal  = ($phys -shr 17) -band 0x7F
        if ($mode1a -eq 0x10) { $sramData[$idxSram] = $val; return }
        # WT mode always updates DRAM; if tag hits, also updates SRAM
        if (($hwRegs[0x1E] -band 0x20) -eq 0) { $dramDwords[$phys] = $val }
        if (& $isCacheable $phys) {
            $lineIdx = if (($hwRegs[0x04] -band 0x10) -ne 0) { $idxSram -band 0x1FFF0 } else { $idxSram -band 0x1FFFC }
            if ($sramTags.ContainsKey($lineIdx) -and $sramTags[$lineIdx] -eq $tagVal) {
                $sramData[$idxSram] = $val
            }
        }
    }

    for ($step = 0; $step -lt 120000; $step++) {
        $op = & $fetch8
        if ($op -ge 0x50 -and $op -le 0x57) { & $push16 $r[$op - 0x50]; continue }
        if ($op -ge 0x58 -and $op -le 0x5F) { $r[$op - 0x58] = & $pop16; continue }
        if ($op -ge 0x40 -and $op -le 0x47) { $n = $op - 0x40; $r[$n] = ($r[$n] + 1) -band 0xFFFF; $zf = ($r[$n] -eq 0); continue }
        if ($op -ge 0x48 -and $op -le 0x4F) { $n = $op - 0x48; $r[$n] = ($r[$n] - 1) -band 0xFFFF; $zf = ($r[$n] -eq 0); continue }
        if ($op -ge 0xB0 -and $op -le 0xB7) { & $setR8 ($op - 0xB0) (& $fetch8); continue }
        if ($op -ge 0xB8 -and $op -le 0xBF) { $r[$op - 0xB8] = & $fetch16; continue }

        switch ($op) {
            0x06 { & $push16 $es }
            0x07 { $es = & $pop16 }
            0x1E { & $push16 $ds }
            0x1F { $ds = & $pop16 }
            0x8C {
                $m = & $fetch8; $sr = ($m -shr 3) -band 3; $rm = $m -band 7
                $r[$rm] = switch ($sr) { 0 { $es } 1 { $cs } 2 { $ss } 3 { $ds } default { throw "8C sr=$sr" } }
            }
            0x8E {
                $m = & $fetch8; $sr = ($m -shr 3) -band 3; $rm = $m -band 7
                if ($sr -eq 0) { $es = $r[$rm] } elseif ($sr -eq 2) { $ss = $r[$rm] } elseif ($sr -eq 3) { $ds = $r[$rm] } else { throw "8E sr=$sr" }
            }
            0x2E {
                $op2 = & $fetch8
                if ($op2 -eq 0xA1) {
                    $a = & $fetch16; $r[0] = ([int](& $segRd8 $cs $a)) + (([int](& $segRd8 $cs ($a + 1))) -shl 8)
                } elseif ($op2 -eq 0xFF) {
                    $m = & $fetch8; if ($m -ne 0x1E) { throw "2E FF m=$m" }
                    $a = & $fetch16
                    $newIp = ([int](& $segRd8 $cs $a)) + (([int](& $segRd8 $cs ($a + 1))) -shl 8)
                    $newCs = ([int](& $segRd8 $cs ($a + 2))) + (([int](& $segRd8 $cs ($a + 3))) -shl 8)
                    & $push16 $cs; & $push16 $script:ip
                    $cs = $newCs; $script:ip = $newIp
                } else { throw ("CS: op2={0:X2}" -f $op2) }
            }
            0x26 {
                $op2 = & $fetch8
                if ($op2 -eq 0x80) {
                    $m = & $fetch8
                    $a = & $fetch16; $imm = [int](& $fetch8)
                    if ($es -ne 0x0040 -or $a -ne 0x00BB) { throw ("Unexpected ES write {0:X4}:{1:X4}" -f $es, $a) }
                    if ($m -eq 0x0E) { $script:bda40BB = ($script:bda40BB -bor $imm) -band 0xFF }
                    elseif ($m -eq 0x26) { $script:bda40BB = ($script:bda40BB -band $imm) -band 0xFF }
                    else { throw "ES: 80 m=$m" }
                    $zf = ($script:bda40BB -eq 0); $cf = $false
                } else {
                    if ($isDiagRun -and (($hwRegs[0x04] -band 1) -ne 0) -and $es -ne 0xD000) {
                        throw ("HAZARD: /DIAG ES access to DRAM ES={0:X4} while L2 ON!" -f $es)
                    }
                    if ($op2 -eq 0x8B) {
                        $m = & $fetch8; $mod = ($m -shr 6) -band 3; $reg = ($m -shr 3) -band 7; $rm = $m -band 7
                        $a = & $eaOf $mod $rm
                        $r[$reg] = ([int](& $segRd8 $es $a)) + (([int](& $segRd8 $es ($a + 1))) -shl 8)
                    } elseif ($op2 -eq 0xC6) {
                        $m = & $fetch8; if ($m -ne 0x05) { throw "26 C6 m=$m" }
                        & $segWr8 $es $r[7] (& $fetch8)
                    } elseif ($op2 -eq 0x66) {
                        $op3 = & $fetch8; $m = & $fetch8; if ($m -ne 0x05) { throw "26 66 m=$m" }
                        $a = $r[7]
                        if ($op3 -eq 0x89) {
                            & $segWr8 $es $a ([byte]($r[0] -band 0xFF)); & $segWr8 $es ($a+1) ([byte](($r[0] -shr 8) -band 0xFF))
                            & $segWr8 $es ($a+2) ([byte]($eaxHi -band 0xFF)); & $segWr8 $es ($a+3) ([byte](($eaxHi -shr 8) -band 0xFF))
                        } elseif ($op3 -eq 0x8B) {
                            $r[0] = ([int](& $segRd8 $es $a)) + (([int](& $segRd8 $es ($a + 1))) -shl 8)
                            $eaxHi = ([int](& $segRd8 $es ($a + 2))) + (([int](& $segRd8 $es ($a + 3))) -shl 8)
                        } else { throw "26 66 op3=$op3" }
                    } else { throw ("ES: op2={0:X2}" -f $op2) }
                }
            }
            0x0F {
                $op2 = & $fetch8
                if ($op2 -eq 0x01) {
                    $m = & $fetch8; if ($m -lt 0xE0 -or $m -gt 0xE7) { throw "0F 01 m=$m" }
                    $r[$m - 0xE0] = $script:cr0 -band 0xFFFF
                } elseif ($op2 -eq 0x09) {
                    if (($script:cr0 -band 1) -ne 0) { throw "#GP(0): WBINVD executed in V86 mode!" }
                    $wbinvds++
                } elseif ($op2 -eq 0x20) {
                    $m = & $fetch8; if ($m -ne 0xC0) { throw "0F 20 m=$m" }
                    if (($script:cr0 -band 1) -ne 0) { throw "#GP(0): MOV EAX, CR0 executed in V86 mode!" }
                    $r[0] = $script:cr0 -band 0xFFFF; $eaxHi = ($script:cr0 -shr 16) -band 0xFFFF
                } elseif ($op2 -eq 0x22) {
                    $m = & $fetch8; if ($m -ne 0xC0) { throw "0F 22 m=$m" }
                    if (($script:cr0 -band 1) -ne 0) { throw "#GP(0): MOV CR0, EAX executed in V86 mode!" }
                    if (($eaxHi -band 0x6000) -eq 0x2000) { throw "#GP(0): invalid CR0 state CD=0 NW=1!" }
                    $script:cr0 = (($eaxHi -band 0xFFFF) -shl 16) -bor ($r[0] -band 0xFFFF)
                } else { throw ("0F {0:X2}" -f $op2) }
            }
            0x66 {
                $op2 = & $fetch8
                if ($op2 -eq 0x25) {
                    $lo = & $fetch16; $hi = & $fetch16
                    $r[0] = $r[0] -band $lo; $eaxHi = $eaxHi -band $hi; $zf = (($r[0] -eq 0) -and ($eaxHi -eq 0)); $cf = $false
                } elseif ($op2 -eq 0x0D) {
                    $lo = & $fetch16; $hi = & $fetch16
                    $r[0] = $r[0] -bor $lo; $eaxHi = $eaxHi -bor $hi; $zf = (($r[0] -eq 0) -and ($eaxHi -eq 0)); $cf = $false
                } elseif ($op2 -eq 0xC1) {
                    $m = & $fetch8; $cnt = [int](& $fetch8)
                    if ($m -ne 0xE8 -or $cnt -ne 16) { throw "66 C1 m=$m cnt=$cnt" }
                    $r[0] = $eaxHi; $eaxHi = 0; $zf = ($r[0] -eq 0); $cf = $false
                } elseif ($op2 -eq 0xB8) {
                    $r[0] = & $fetch16; $eaxHi = & $fetch16
                } elseif ($op2 -eq 0x3D) {
                    $lo = & $fetch16; $hi = & $fetch16
                    $zf = (($r[0] -eq $lo) -and ($eaxHi -eq $hi)); $cf = $false
                } elseif ($op2 -eq 0x39) {
                    $m = & $fetch8; if ($m -ne 0xD0) { throw "66 39 m=$m" }
                    $zf = (($r[0] -eq $r[2]) -and ($eaxHi -eq $edxHi)); $cf = $false
                } elseif ($op2 -eq 0x89) {
                    $m = & $fetch8
                    if ($m -eq 0xC2) { $r[2] = $r[0]; $edxHi = $eaxHi }
                    elseif ($m -eq 0x04) {
                        $phys = ($ds -shl 4) + $r[6]
                        $val = (($eaxHi -band 0xFFFF) -shl 16) -bor ($r[0] -band 0xFFFF)
                        & $busWrite32 $phys $val
                    } else { throw "66 89 m=$m" }
                } elseif ($op2 -eq 0x8B) {
                    $m = & $fetch8; if ($m -ne 0x04) { throw "66 8B m=$m" }
                    $phys = ($ds -shl 4) + $r[6]
                    $val = & $busRead32 $phys
                    $r[0] = $val -band 0xFFFF; $eaxHi = ($val -shr 16) -band 0xFFFF
                } else { throw ("66 {0:X2}" -f $op2) }
            }
            0xF3 {
                $b1 = & $fetch8
                if ($b1 -eq 0xA4) {
                    $stepDir = if ($df) { -1 } else { 1 }
                    while ($r[1] -gt 0) {
                        $vb = & $segRd8 $ds $r[6]
                        & $segWr8 $es $r[7] $vb
                        $r[6] = ($r[6] + $stepDir) -band 0xFFFF
                        $r[7] = ($r[7] + $stepDir) -band 0xFFFF
                        $r[1] = ($r[1] - 1) -band 0xFFFF
                    }
                    continue
                }
                if ($b1 -eq 0xA6) {
                    $stepDir = if ($df) { -1 } else { 1 }
                    while ($r[1] -gt 0) {
                        $vb1 = [int](& $segRd8 $ds $r[6])
                        $vb2 = [int](& $segRd8 $es $r[7])
                        $cf = ($vb1 -lt $vb2); $zf = ($vb1 -eq $vb2)
                        $r[6] = ($r[6] + $stepDir) -band 0xFFFF
                        $r[7] = ($r[7] + $stepDir) -band 0xFFFF
                        $r[1] = ($r[1] - 1) -band 0xFFFF
                        if (-not $zf) { break }
                    }
                    continue
                }
                $b2 = & $fetch8
                if ($b1 -ne 0x66 -or $b2 -ne 0xAD) { throw "Unsupported REP sequence" }
                if ($iflag) { throw "HAZARD: L2 sweep ran with interrupts enabled!" }
                if ($df) { throw "HAZARD: L2 sweep ran with DF=1!" }
                if ((($script:cr0 -shr 16) -band 0x6000) -ne 0x6000) { throw "HAZARD: L2 sweep ran while CPU L1 enabled!" }
                if (($hwRegs[0x04] -band 0x01) -eq 0) { throw "HAZARD: L2 sweep ran with L2 disabled (04h b0=0)!" }
                if (($hwRegs[0x1A] -band 0x18) -ne 0x08) { throw ("HAZARD: L2 sweep ran without 1Ah=08h force-miss/clean-alloc (got {0:X2})!" -f $hwRegs[0x1A]) }
                if ($r[1] -ne 0x4000 -or $r[6] -ne 0) { throw "Unexpected CX/SI in rep lodsd" }
                $segIdx = ($ds -shr 12) -band 0x0F
                if (($ds -band 0x0FFF) -ne 0 -or $segIdx -gt 7) { throw ("Unexpected DS={0:X4} in L2 sweep" -f $ds) }
                # Populate simulated L2 tags/data for any non-zero DRAM dwords in this 64 KB segment
                $segBase = $ds -shl 4
                foreach ($kv in @($dramDwords.GetEnumerator())) {
                    if ($kv.Key -ge $segBase -and $kv.Key -lt ($segBase + 0x10000)) {
                        $null = & $busRead32 $kv.Key
                    }
                }
                $sweepMask = $sweepMask -bor (1 -shl $segIdx)
                if ($sweepMask -eq 0xFF) { $l2TagsClean = $true; $l2DirtyWb = $false; $sweeps++ }
                $r[6] = ($r[6] + 4 * $r[1]) -band 0xFFFF; $r[1] = 0
            }
            0xFC { $df = $false }
            0xFA { $iflag = $false }
            0xFB { $iflag = $true }
            0xAA { & $segWr8 $es $r[7] ([byte]($r[0] -band 0xFF)); $r[7] = ($r[7] + $(if ($df){-1}else{1})) -band 0xFFFF }
            0xAC { & $setR8 0 (& $segRd8 $ds $r[6]); $r[6] = ($r[6] + $(if ($df){-1}else{1})) -band 0xFFFF }
            0xC3 { $script:ip = & $pop16 }
            0xCB { $script:ip = & $pop16; $cs = & $pop16 }
            0xE8 {
                $d = & $s16 (& $fetch16)
                & $push16 $script:ip
                $script:ip = ($script:ip + $d) -band 0xFFFF
            }
            0xEB { $d = & $s8 (& $fetch8); $script:ip = ($script:ip + $d) -band 0xFFFF }
            0xE9 { $d = & $s16 (& $fetch16); $script:ip = ($script:ip + $d) -band 0xFFFF }
            0x74 { $d = & $s8 (& $fetch8); if ($zf) { $script:ip = ($script:ip + $d) -band 0xFFFF } }
            0x75 { $d = & $s8 (& $fetch8); if (-not $zf) { $script:ip = ($script:ip + $d) -band 0xFFFF } }
            0x72 { $d = & $s8 (& $fetch8); if ($cf) { $script:ip = ($script:ip + $d) -band 0xFFFF } }
            0x73 { $d = & $s8 (& $fetch8); if (-not $cf) { $script:ip = ($script:ip + $d) -band 0xFFFF } }
            0x76 { $d = & $s8 (& $fetch8); if ($cf -or $zf) { $script:ip = ($script:ip + $d) -band 0xFFFF } }
            0x77 { $d = & $s8 (& $fetch8); if (-not $cf -and -not $zf) { $script:ip = ($script:ip + $d) -band 0xFFFF } }
            0xA0 { $a = & $fetch16; & $setR8 0 (& $segRd8 $ds $a) }
            0xA1 { $a = & $fetch16; $r[0] = ([int](& $segRd8 $ds $a)) + (([int](& $segRd8 $ds ($a + 1))) -shl 8) }
            0xA2 { $a = & $fetch16; & $segWr8 $ds $a ([byte]($r[0] -band 0xFF)) }
            0xA3 { $a = & $fetch16; & $segWr8 $ds $a ([byte]($r[0] -band 0xFF)); & $segWr8 $ds ($a + 1) ([byte](($r[0] -shr 8) -band 0xFF)) }
            0xA8 { $imm = [int](& $fetch8); $zf = ((($r[0] -band 0xFF) -band $imm) -eq 0); $cf = $false }
            0x88 {
                $m = & $fetch8; $mod = ($m -shr 6) -band 3; $reg = ($m -shr 3) -band 7; $rm = $m -band 7
                if ($mod -eq 3) { & $setR8 $rm (& $getR8 $reg) }
                else { $a = & $eaOf $mod $rm; & $segWr8 $ds $a ([byte](& $getR8 $reg)) }
            }
            0x89 {
                $m = & $fetch8; $mod = ($m -shr 6) -band 3; $reg = ($m -shr 3) -band 7; $rm = $m -band 7
                if ($mod -ne 3) { throw "89 mod" }; $r[$rm] = $r[$reg]
            }
            0x8A {
                $m = & $fetch8; $mod = ($m -shr 6) -band 3; $reg = ($m -shr 3) -band 7; $rm = $m -band 7
                $a = & $eaOf $mod $rm; & $setR8 $reg (& $segRd8 $ds $a)
            }
            0xC6 {
                $m = & $fetch8; if ($m -ne 0x06) { throw "C6" }
                $a = & $fetch16; & $segWr8 $ds $a (& $fetch8)
            }
            0x30 {
                $m = & $fetch8; $reg = ($m -shr 3) -band 7; $rm = $m -band 7
                $v = (& $getR8 $rm) -bxor (& $getR8 $reg); & $setR8 $rm $v; $zf = ($v -eq 0); $cf = $false
            }
            0x31 {
                $m = & $fetch8; $reg = ($m -shr 3) -band 7; $rm = $m -band 7
                $r[$rm] = $r[$rm] -bxor $r[$reg]; $zf = ($r[$rm] -eq 0); $cf = $false
            }
            0x01 {
                $m = & $fetch8; $reg = ($m -shr 3) -band 7; $rm = $m -band 7
                $sum = $r[$rm] + $r[$reg]; $cf = ($sum -gt 0xFFFF); $r[$rm] = $sum -band 0xFFFF; $zf = ($r[$rm] -eq 0)
            }
            0x04 { $sum = ($r[0] -band 0xFF) + [int](& $fetch8); $cf = ($sum -gt 0xFF); & $setR8 0 $sum; $zf = (($sum -band 0xFF) -eq 0) }
            0x2C { $a = $r[0] -band 0xFF; $b = [int](& $fetch8); $cf = ($a -lt $b); $d = ($a - $b) -band 0xFF; & $setR8 0 $d; $zf = ($d -eq 0) }
            0x2D { $b = & $fetch16; $cf = ($r[0] -lt $b); $r[0] = ($r[0] - $b) -band 0xFFFF; $zf = ($r[0] -eq 0) }
            0x24 { $v = ($r[0] -band 0xFF) -band [int](& $fetch8); & $setR8 0 $v; $zf = ($v -eq 0); $cf = $false }
            0x0C { $v = ($r[0] -band 0xFF) -bor [int](& $fetch8); & $setR8 0 $v; $zf = ($v -eq 0); $cf = $false }
            0x20 { $m = & $fetch8; $reg = ($m -shr 3) -band 7; $rm = $m -band 7; $v = (& $getR8 $rm) -band (& $getR8 $reg); & $setR8 $rm $v; $zf = ($v -eq 0); $cf = $false }
            0x08 { $m = & $fetch8; $reg = ($m -shr 3) -band 7; $rm = $m -band 7; $v = (& $getR8 $rm) -bor (& $getR8 $reg); & $setR8 $rm $v; $zf = ($v -eq 0); $cf = $false }
            0x3C { $a = $r[0] -band 0xFF; $b = [int](& $fetch8); $cf = ($a -lt $b); $zf = ($a -eq $b) }
            0x3D { $b = & $fetch16; $cf = ($r[0] -lt $b); $zf = ($r[0] -eq $b) }
            0x3A {
                $m = & $fetch8; $mod = ($m -shr 6) -band 3; $reg = ($m -shr 3) -band 7; $rm = $m -band 7
                $a = & $eaOf $mod $rm; $x = & $getR8 $reg; $y = [int](& $segRd8 $ds $a); $cf = ($x -lt $y); $zf = ($x -eq $y)
            }
            0x80 {
                $m = & $fetch8; $mod = ($m -shr 6) -band 3; $sub = ($m -shr 3) -band 7; $rm = $m -band 7
                if ($sub -ne 7) { throw "80 sub $sub" }
                if ($mod -eq 3) { $x = & $getR8 $rm } else { $a = & $eaOf $mod $rm; $x = [int](& $segRd8 $ds $a) }
                $y = [int](& $fetch8); $cf = ($x -lt $y); $zf = ($x -eq $y)
            }
            0x81 {
                $m = & $fetch8; $sub = ($m -shr 3) -band 7; $rm = $m -band 7
                $imm = & $fetch16
                if ($sub -eq 0) { $sum = $r[$rm] + $imm; $cf = ($sum -gt 0xFFFF); $r[$rm] = $sum -band 0xFFFF; $zf = ($r[$rm] -eq 0) }
                elseif ($sub -eq 5) { $cf = ($r[$rm] -lt $imm); $r[$rm] = ($r[$rm] - $imm) -band 0xFFFF; $zf = ($r[$rm] -eq 0) }
                elseif ($sub -eq 7) { $cf = ($r[$rm] -lt $imm); $zf = ($r[$rm] -eq $imm) }
                else { throw "81 sub $sub" }
            }
            0x83 {
                $m = & $fetch8; $sub = ($m -shr 3) -band 7; $rm = $m -band 7; $imm = & $s8 (& $fetch8)
                if ($sub -eq 0) { $sum = $r[$rm] + $imm; $r[$rm] = $sum -band 0xFFFF; $zf = ($r[$rm] -eq 0) }
                elseif ($sub -eq 5) { $diff = $r[$rm] - $imm; $r[$rm] = $diff -band 0xFFFF; $zf = ($r[$rm] -eq 0) }
                elseif ($sub -eq 7) { $uimm = $imm -band 0xFFFF; $cf = ($r[$rm] -lt $uimm); $zf = ($r[$rm] -eq $uimm) }
                else { throw "83 sub $sub" }
            }
            0xF6 {
                $m = & $fetch8
                if ($m -eq 0x06) {
                    $a = & $fetch16; $imm = [int](& $fetch8)
                    $zf = (([int](& $segRd8 $ds $a) -band $imm) -eq 0); $cf = $false
                } elseif (($m -band 0xF8) -eq 0xC0) {
                    $imm = [int](& $fetch8)
                    $zf = (((& $getR8 ($m -band 7)) -band $imm) -eq 0); $cf = $false
                } else { throw "F6 m=$m" }
            }
            0xFE {
                $m = & $fetch8; $sub = ($m -shr 3) -band 7; $rm = $m -band 7
                $v = & $getR8 $rm
                if ($sub -eq 0) { $v = ($v + 1) -band 0xFF } elseif ($sub -eq 1) { $v = ($v - 1) -band 0xFF } else { throw "FE" }
                & $setR8 $rm $v; $zf = ($v -eq 0)
            }
            0xD2 {
                $m = & $fetch8; if ($m -ne 0xE8) { throw "D2" }
                $c = $r[1] -band 0xFF; $v = ($r[0] -band 0xFF) -shr $c; & $setR8 0 $v; $zf = ($v -eq 0)
            }
            0xE6 {
                $port = & $fetch8; $al = $r[0] -band 0xFF
                if ($iflag) { $ioBad = $true }
                if ($port -eq 0xF2) { $idx = $al }
                elseif ($port -eq 0xF3) {
                    $prev = [int]$hwRegs[$idx]
                    if ($idx -eq 0x04) {
                        if ((($prev -band 1) -eq 0) -and (($al -band 1) -ne 0)) {
                            $sweepMask = 0; $l2TagsClean = $false
                            $m1a = $hwRegs[0x1A] -band 0x18
                            if ($m1a -eq 0x10 -or ($cs -eq 0xD000 -and $ss -eq 0xD000 -and $al -eq 0x33)) {
                                if ($iflag -or -not $nmiMasked -or (($script:cr0 -shr 16) -band 0x6000) -ne 0x6000 -or $cs -ne 0xD000 -or $ss -ne 0xD000) {
                                    throw "HAZARD: Enabled EKH probe without CLI + NMI-mask + L1-OFF + Shadow CS/SS=D000h!"
                                }
                            } elseif ($m1a -ne 0x08) {
                                throw "HAZARD: Enabled L2 without 1Ah=08h tag-init mode!"
                            }
                            if (($hwRegs[0x1E] -band 0x20) -ne 0) { throw "HAZARD: Enabled L2 directly in WB mode before tag init!" }
                        } elseif ((($prev -band 1) -ne 0) -and (($al -band 1) -eq 0)) {
                            if ($l2DirtyWb) { throw "HAZARD: Disabled L2 while WB dirty lines unflushed!" }
                        }
                    } elseif ($idx -eq 0x1A) {
                        if (($al -band 0x18) -eq 0x08) { $sweepMask = 0 }
                    } elseif ($idx -eq 0x1E) {
                        if (($al -band 0x20) -ne 0) {
                            if (-not $l2TagsClean) { throw "HAZARD: Set 1Eh WB bit before 512 KB tag init completed!" }
                            $l2DirtyWb = $true
                        } elseif ((($prev -band 0x20) -ne 0) -and (($hwRegs[0x04] -band 1) -ne 0)) {
                            if ($l2DirtyWb) { throw "HAZARD: Switched 1Eh WB->WT live without flushing dirty lines!" }
                        }
                    }
                    $hwRegs[$idx] = $al; $writes++; $writeOrder.Add([byte]$idx)
                }
                elseif ($port -eq 0x70) { $cmosIdx = $al -band 0x7F; $nmiMasked = (($al -band 0x80) -ne 0) }
                elseif ($port -ne 0xED) { throw "OUT $port" }
            }
            0xE4 {
                if ($iflag) { $ioBad = $true }
                $port = & $fetch8
                if ($port -eq 0xF3) { & $setR8 0 $hwRegs[$idx] }
                elseif ($port -eq 0x71) { & $setR8 0 $script:cmosRegs[$cmosIdx] }
                else { throw "IN port $port" }
            }
            0xEE {
                $port = $r[2]; $al = $r[0] -band 0xFF
                if ($iflag) { $ioBad = $true }
                if ($port -eq 0x3C4) {
                    $script:vgaIdx = $al; $vgaTouches++
                } elseif ($port -eq 0x3C5) {
                    $vgaTouches++
                    if ($script:vgaIdx -eq 0x06) {
                        if ($script:vgaPresent) { $script:vgaRegs[0x06] = $(if (($al -band 0x17) -eq 0x12) { 0x12 } else { 0x0F }) }
                        elseif ($script:nonCirrusMode -eq 'scratch') { $script:nonCirrusSr06 = $al }
                    } else {
                        if (-not $script:vgaPresent -or $script:vgaRegs[0x06] -ne 0x12) { $vgaUnlockedAccess = $true }
                        else { $script:vgaRegs[$script:vgaIdx] = $al; $vgaWrites++ }
                    }
                } else { throw ("OUT DX port {0:X4}" -f $port) }
            }
            0xEC {
                $port = $r[2]
                if ($iflag) { $ioBad = $true }
                if ($port -eq 0x3C4) {
                    $vgaTouches++; & $setR8 0 $script:vgaIdx
                } elseif ($port -eq 0x3C5) {
                    $vgaTouches++
                    if (-not $script:vgaPresent) {
                        if ($script:vgaIdx -eq 0x06 -and $script:nonCirrusMode -eq 'scratch') { & $setR8 0 $script:nonCirrusSr06 }
                        else { & $setR8 0 0xFF }
                    }
                    elseif ($script:vgaIdx -eq 0x06) { & $setR8 0 $script:vgaRegs[0x06] }
                    elseif ($script:vgaRegs[0x06] -ne 0x12) { $vgaUnlockedAccess = $true; & $setR8 0 0xFF }
                    else { & $setR8 0 $script:vgaRegs[$script:vgaIdx] }
                } else { throw ("IN DX port {0:X4}" -f $port) }
            }
            0xCD {
                if ((& $fetch8) -ne 0x21) { throw "INT" }
                $ah = ($r[0] -shr 8) -band 0xFF
                if ($ah -eq 0x09) { $p = $r[2]; while ($mem[$p] -ne 0x24) { $out += [char]$mem[$p++] } }
                elseif ($ah -eq 0x02) { $out += [char]($r[2] -band 0xFF) }
                elseif ($ah -eq 0x4C) { $rc = $r[0] -band 0xFF; break }
                else { throw "INT 21 AH=$ah" }
            }
            default { throw ("Unknown opcode {0:X2} at {1:X4}" -f $op, ($script:ip - 1)) }
        }
        if ($rc -ge 0) { break }
    }
    $sr06Ok = if ($script:vgaPresent) { ($vgaTouches -eq 0) -or ($script:vgaRegs[0x06] -eq 0x12) } else { $script:nonCirrusSr06 -eq $script:nonCirrusSr06Init }
    $vgaClean = ($script:vgaIdx -eq $script:vgaIdxInit) -and (-not $vgaUnlockedAccess) -and $sr06Ok
    $l2Clean = ((($hwRegs[0x04] -band 1) -eq 0) -or $l2TagsClean) -and (($hwRegs[0x1A] -band 0x18) -eq 0)
    $vramRestored = $true
    for ($vi = 0; $vi -lt 0x0400; $vi++) {
        if ($vram[$vi] -ne $vramInit[$vi]) { $vramRestored = $false; break }
    }
    $segRestored = ($cs -eq $script:csSeg) -and ($ss -eq $script:csSeg) -and ($r[4] -eq 0xFFFE)
    return @{
        Rc=$rc; Out=$out; Writes=$writes; Order=$writeOrder.ToArray()
        VgaTouches=$vgaTouches; VgaWrites=$vgaWrites; Wbinvds=$wbinvds; Sweeps=$sweeps
        Dram20300=$dramDwords[0x20300]; Dram20700=$dramDwords[0x20700]
        Dram40000=$dramDwords[0x40000]; Dram40100=$dramDwords[0x40100]; Dram60000=$dramDwords[0x60000]
        VramRestored=$vramRestored
        Safe=($iflag -and -not $ioBad -and -not $nmiMasked -and $vgaClean -and $l2Clean -and $vramRestored -and $segRestored)
    }
}

$testCount = 0
function Assert-Run([string]$cmd, [int]$expRc, [int]$expWrites, [byte]$e04, [byte]$e05, [byte]$e0b, [byte]$e18, [byte]$e19, [string]$mustContain, [int]$expVgaWrites = 0, [int]$expVgaTouches = -1) {
    $script:testCount++
    $res = Run-Emu $cmd
    if (-not $res.Safe) { throw "Safety (IF/SR06-lock/3C4-restore) failed on '$cmd'" }
    if ($res.Rc -ne $expRc) { throw "RC mismatch on '$cmd': got $($res.Rc) expected $expRc" }
    if ($res.Writes -ne $expWrites) { throw "Write count mismatch on '$cmd': got $($res.Writes) expected $expWrites" }
    if ($res.VgaWrites -ne $expVgaWrites) { throw "VGA write count mismatch on '$cmd': got $($res.VgaWrites) expected $expVgaWrites" }
    if ($expVgaTouches -ge 0 -and $res.VgaTouches -ne $expVgaTouches) { throw "VGA touch count mismatch on '$cmd': got $($res.VgaTouches) expected $expVgaTouches" }
    if ($hwRegs[4] -ne $e04 -or $hwRegs[5] -ne $e05 -or $hwRegs[0xB] -ne $e0b -or $hwRegs[0x18] -ne $e18 -or $hwRegs[0x19] -ne $e19) {
        throw ("Reg mismatch on '{0}': got 04={1:X2} 05={2:X2} 0B={3:X2} 18={4:X2} 19={5:X2}" -f $cmd, $hwRegs[4], $hwRegs[5], $hwRegs[0xB], $hwRegs[0x18], $hwRegs[0x19])
    }
    if ($mustContain -and -not $res.Out.Contains($mustContain)) {
        throw "Output mismatch on '$cmd': missing '$mustContain' in:`n$($res.Out)"
    }
    return $res
}

# Pure ACC tests must never touch 3C4h/3C5h ($expVgaTouches = 0)
$sample0 = (Assert-Run ""                0 0 0x54 0x18 0x05 0x00 0x00 "State: PW=OFF RF=/2 BR=OFF AT=ON W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0).Out
$null    = Assert-Run " /?"              0 0 0x54 0x18 0x05 0x00 0x00 "Flags (opt-in" 0 0
$null    = Assert-Run " /PW /?"          0 0 0x54 0x18 0x05 0x00 0x00 "Flags (opt-in" 0 0
$null    = Assert-Run " /V /?"           0 0 0x54 0x18 0x05 0x00 0x00 "Flags (opt-in" 0 0
$null    = Assert-Run " /BOGUS"          1 0 0x54 0x18 0x05 0x00 0x00 "Unknown flag" 0 0
$null    = Assert-Run " /PW /BOGUS"      1 0 0x54 0x18 0x05 0x00 0x00 "Unknown flag" 0 0
$null    = Assert-Run " /BR9"            1 0 0x54 0x18 0x05 0x00 0x00 "Unknown flag" 0 0
$null    = Assert-Run " /VM70"           1 0 0x54 0x18 0x05 0x00 0x00 "Unknown flag" 0 0
$null    = Assert-Run " /"               1 0 0x54 0x18 0x05 0x00 0x00 "Unknown flag" 0 0
$null    = Assert-Run " /r"              0 1 0x54 0x19 0x05 0x00 0x00 "State: PW=OFF RF=/4 BR=OFF AT=ON W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
$null    = Assert-Run " /r8"             0 1 0x54 0x1A 0x05 0x00 0x00 "State: PW=OFF RF=/8 BR=OFF AT=ON W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
$null    = Assert-Run " /r16"            0 1 0x54 0x1B 0x05 0x00 0x00 "State: PW=OFF RF=/16 BR=OFF AT=ON W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
$null    = Assert-Run " /r2"             0 1 0x54 0x18 0x05 0x00 0x00 "State: PW=OFF RF=/2 BR=OFF AT=ON W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
$null    = Assert-Run " /r4 /pw"         0 2 0xD4 0x19 0x05 0x00 0x00 "State: PW=ON RF=/4 BR=OFF AT=ON W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
$null    = Assert-Run " /pw-"            0 1 0x54 0x19 0x05 0x00 0x00 "State: PW=OFF RF=/4 BR=OFF AT=ON W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
$null    = Assert-Run " /pw+/r-/w0-"     0 2 0x94 0x18 0x05 0x00 0x00 "State: PW=ON RF=/2 BR=OFF AT=ON W486=STD CASW=2T PWWS=1WS L2=OFF" 0 0
$null    = Assert-Run " /w0+ /c1+ /p0+"  0 3 0xD4 0x18 0x04 0x10 0x00 "State: PW=ON RF=/2 BR=OFF AT=ON W486=0WS CASW=1T PWWS=0WS L2=OFF" 0 0
$null    = Assert-Run " /c1- /p0-"       0 2 0xD4 0x18 0x05 0x00 0x00 "State: PW=ON RF=/2 BR=OFF AT=ON W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
$null    = Assert-Run " /at-"            0 1 0xD4 0x18 0x05 0x01 0x00 "State: PW=ON RF=/2 BR=OFF AT=OFF W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
$rBr     = Assert-Run " /br"             0 2 0xD4 0x18 0x05 0x03 0x03 "State: PW=ON RF=/2 BR=4 AT=OFF W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
if ($rBr.Order[0] -ne 0x19 -or $rBr.Order[1] -ne 0x18) { throw "Expected 19h written before 18h on /br, got $($rBr.Order -join ',')" }
$null    = Assert-Run " /br8 /r8"        0 3 0xD4 0x1A 0x05 0x03 0x07 "State: PW=ON RF=/8 BR=8 AT=OFF W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
$null    = Assert-Run " /br1 /at+"       0 2 0xD4 0x1A 0x05 0x02 0x00 "State: PW=ON RF=/8 BR=1 AT=ON W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
$null    = Assert-Run " /br-"            0 2 0xD4 0x1A 0x05 0x00 0x00 "State: PW=ON RF=/8 BR=OFF AT=ON W486=0WS CASW=2T PWWS=1WS L2=OFF" 0 0
$null    = Assert-Run " /off"            0 5 0x54 0x18 0x05 0x00 0x00 "VGA:   SR0F=10 SR16=D8 SR17=31 SR1F=1C VIO=2T" 2

# Cirrus VGA read-only + tuning + SR06=12h SVGA-unlock + bit-preservation + non-Cirrus safety tests
$vgaRegs[0x06] = 0x0F # Simulate SR06 previously locked; /v must re-unlock SR06=12h for VESA/SVGA BIOS
$null    = Assert-Run " /v"              0 0 0x54 0x18 0x05 0x00 0x00 "VGA:   SR0F=10 SR16=D8 SR17=31 SR1F=1C VIO=2T" 0
$null    = Assert-Run " /vio"            0 0 0x54 0x18 0x05 0x00 0x00 "VGA:   SR0F=10 SR16=18 SR17=31 SR1F=1C VIO=1T" 1
if ($vgaRegs[0x16] -ne 0x18 -or $vgaRegs[0x1F] -ne 0x1C) { throw "VGA reg mismatch after /vio" }
$null    = Assert-Run " /vm"             0 0 0x54 0x18 0x05 0x00 0x00 "VGA:   SR0F=10 SR16=18 SR17=31 SR1F=1E VIO=1T" 1
if ($vgaRegs[0x1F] -ne 0x1E) { throw "VGA SR1F mismatch after /vm" }
$null    = Assert-Run " /pw /r8 /br4 /at- /vio /vm57" 0 4 0xD4 0x1A 0x05 0x03 0x03 "VGA:   SR0F=10 SR16=18 SR17=31 SR1F=20 VIO=1T" 2
if ($vgaRegs[0x16] -ne 0x18 -or $vgaRegs[0x1F] -ne 0x20 -or $vgaRegs[0x06] -ne 0x12) { throw "VGA reg/SR06 mismatch after /vm57" }
$null    = Assert-Run " /vm61"           0 0 0xD4 0x1A 0x05 0x03 0x03 "VGA:   SR0F=10 SR16=18 SR17=31 SR1F=22 VIO=1T" 1
$null    = Assert-Run " /vm64"           0 0 0xD4 0x1A 0x05 0x03 0x03 "VGA:   SR0F=10 SR16=18 SR17=31 SR1F=24 VIO=1T" 1
$null    = Assert-Run " /vio- /vm-"      0 0 0xD4 0x1A 0x05 0x03 0x03 "VGA:   SR0F=10 SR16=D8 SR17=31 SR1F=1C VIO=2T" 2
# Verify SR16 b5:0 and SR1F b7:6 are preserved across /VIO /VM57 AND across /OFF
$vgaRegs[0x16] = 0xE5; $vgaRegs[0x1F] = 0x5C
$null    = Assert-Run " /vio /vm57"      0 0 0xD4 0x1A 0x05 0x03 0x03 "VGA:   SR0F=10 SR16=25 SR17=31 SR1F=60 VIO=1T" 2
$vgaRegs[0x06] = 0x0F # Also verify /0 unlocks SR06=12h while resetting both ACC and Cirrus VGA
$hwRegs[4] = 0x95; $hwRegs[5] = 0x1B; $hwRegs[0x18] = 0x13; $hwRegs[0x19] = 0xA7
$null    = Assert-Run " /0"              0 5 0x15 0x18 0x05 0x00 0xA0 "VGA:   SR0F=10 SR16=E5 SR17=31 SR1F=5C VIO=2T" 2
if ($vgaRegs[0x16] -ne 0xE5 -or $vgaRegs[0x1F] -ne 0x5C -or $vgaRegs[0x06] -ne 0x12) { throw "/0 failed to reset VGA regs cleanly" }
# Verify /OFF + /VM54 composes left-to-right
$null    = Assert-Run " /off /vm54"      0 5 0x15 0x18 0x05 0x00 0xA0 "VGA:   SR0F=10 SR16=E5 SR17=31 SR1F=5E VIO=2T" 2
# Verify non-Cirrus cards (both unmapped FFh and generic scratch SR06) abort RC=2 on explicit VGA flags,
# while /OFF still resets ACC cleanly with RC=0 and 0 VGA extension writes!
$vgaPresent = $false; $nonCirrusMode = 'unmapped'
$null    = Assert-Run " /pw /vio /vm57"  2 0 0x15 0x18 0x05 0x00 0xA0 "Cirrus CL-GD542x VGA not detected" 0
$nonCirrusMode = 'scratch'
$null    = Assert-Run " /off /vm54"      2 0 0x15 0x18 0x05 0x00 0xA0 "Cirrus CL-GD542x VGA not detected" 0
$hwRegs[4] = 0x95; $hwRegs[5] = 0x1B
$rOffNC  = Assert-Run " /off"            0 5 0x15 0x18 0x05 0x00 0xA0 "State: PW=OFF RF=/2 BR=OFF AT=ON W486=STD CASW=2T PWWS=1WS L2=ON" 0
if ($rOffNC.Out.Contains("VGA:")) { throw "/off printed VGA line when Cirrus absent" }
$vgaPresent = $true

# ---- CPU L1 + ACC2168 External L2 + WT/WB + CW1/CW0 + V86 Safety Tests ----
# Reset hardware to exact PB430 "Cache: [ Disabled ]" POST state (33 MHz FSB, 128 KB detected in CMOS)
$hwRegs[0x02] = 0x10; $hwRegs[0x04] = 0x54; $hwRegs[0x05] = 0x18; $hwRegs[0x0B] = 0x05
$hwRegs[0x0C] = 0x00; $hwRegs[0x0D] = 0x00; $hwRegs[0x0E] = 0x00; $hwRegs[0x0F] = 0x00; $hwRegs[0x10] = 0x00; $hwRegs[0x11] = 0x00
$hwRegs[0x18] = 0x20; $hwRegs[0x19] = 0x00; $hwRegs[0x1A] = 0x00; $hwRegs[0x1D] = 0x00; $hwRegs[0x1E] = 0x00
$cr0 = 0x60000010; $bda40BB = 0x00
$cmosRegs[0x3D] = 0x10; $cmosRegs[0x3F] = 0x01 # 128 KB SRAM detected by POST

# 1. Read-only status in Cache-Disabled state shows L1=OFF L2=OFF(128K) CW=0WS MODE=WT PC=0T RA=ON
$null = Assert-Run "" 0 0 0x54 0x18 0x05 0x20 0x00 "Cache: L1=OFF L2=OFF(128K) CW=0WS MODE=WT PC=0T RA=ON" 0 0

# 2. Enable CPU L1 only (/L1): clears CR0.CD/NW, executes WBINVD, sets BDA [0040:00BB] b7=1, 0 ACC writes
$rL1 = Assert-Run " /l1" 0 0 0x54 0x18 0x05 0x20 0x00 "Cache: L1=ON L2=OFF(128K) CW=0WS MODE=WT PC=0T RA=ON" 0 0
if (($cr0 -band 0x60000000) -ne 0 -or ($bda40BB -band 0x80) -eq 0 -or $rL1.Wbinvds -lt 1) { throw "/l1 failed CR0/BDA/WBINVD check" }

# 3. Enable L2 with CMOS auto-detected 128 KB + 1-WS + WT + BIOS L2 timings (/l2 /cw1 /wt /w0- /pc+ /ra-)
$rL2WT = Run-Emu " /l2 /cw1 /wt /w0- /pc+ /ra-"
$testCount++
if (-not $rL2WT.Safe -or $rL2WT.Rc -ne 0 -or $rL2WT.Sweeps -ne 1) { throw "/l2 /cw1 /wt failed safety/sweep" }
if ($hwRegs[0x02] -ne 0x50 -or $hwRegs[0x04] -ne 0x35 -or $hwRegs[0x0B] -ne 0x15 -or $hwRegs[0x18] -ne 0x00) { throw "L2 timing regs mismatch" }
if ($hwRegs[0x0C] -ne 0x0B -or $hwRegs[0x0D] -ne 0x40 -or $hwRegs[0x0E] -ne 0x0C -or $hwRegs[0x0F] -ne 0x80 -or $hwRegs[0x10] -ne 0x00 -or $hwRegs[0x11] -ne 0x00) {
    throw "128 KB 0Ch..11h non-cacheable regs mismatch"
}
if ($hwRegs[0x1D] -ne 0xFC -or $hwRegs[0x1E] -ne 0x59 -or $hwRegs[0x1A] -ne 0x00) { throw "128 KB WT 1Dh/1Eh/1Ah mismatch" }
if (($cr0 -band 0x60000000) -ne 0) { throw "L1 was not restored to ON after L2 sweep!" }
if (-not $rL2WT.Out.Contains("Cache: L1=ON L2=128K CW=1WS MODE=WT PC=+1T RA=OFF")) { throw "Unexpected Cache line: $($rL2WT.Out)" }

# 4. Live switch L2 WT -> WB (/wb): clean flush + re-init + sets 1Eh=79h
$rWB = Run-Emu " /wb"
$testCount++
if (-not $rWB.Safe -or $rWB.Rc -ne 0 -or $hwRegs[0x04] -ne 0x35 -or $hwRegs[0x1E] -ne 0x79) { throw "/wb live switch failed" }
if (-not $rWB.Out.Contains("Cache: L1=ON L2=128K CW=1WS MODE=WB PC=+1T RA=OFF")) { throw "Unexpected /wb Cache line: $($rWB.Out)" }

# 5. Live switch CW1 -> CW0 (/cw0) while L2 is in WB mode: must flush dirty WB first, switch 04h=15h, and PRESERVE WB (1Eh=79h)!
$rCW0 = Run-Emu " /cw0"
$testCount++
if (-not $rCW0.Safe -or $rCW0.Rc -ne 0 -or $rCW0.Sweeps -ne 2 -or $hwRegs[0x04] -ne 0x15 -or $hwRegs[0x1E] -ne 0x79) {
    throw "/cw0 live WB switch failed: sweeps=$($rCW0.Sweeps) 04h=$($hwRegs[4]) 1Eh=$($hwRegs[0x1E])"
}
if (-not $rCW0.Out.Contains("Cache: L1=ON L2=128K CW=0WS MODE=WB PC=+1T RA=OFF")) { throw "Unexpected /cw0 Cache line" }

# 6. Live switch L2 WB -> WT (/wt): must flush dirty WB lines before clearing 1Eh b5 -> 59h!
$rWT2 = Run-Emu " /wt"
$testCount++
if (-not $rWT2.Safe -or $rWT2.Rc -ne 0 -or $hwRegs[0x1E] -ne 0x59 -or $hwRegs[0x04] -ne 0x15) { throw "/wt live switch from WB failed" }

# 7. Explicit SRAM size overrides (/l232, /l2256, /l2512) + /wb
$r256 = Run-Emu " /l2256 /cw1 /wb"
$testCount++
if (-not $r256.Safe -or $r256.Rc -ne 0 -or $hwRegs[0x1D] -ne 0xF8 -or $hwRegs[0x1E] -ne 0x7B -or $hwRegs[0x0C] -ne 0x0C -or $hwRegs[0x0E] -ne 0x00) {
    throw "/l2256 /wb geometry mismatch"
}
if (-not $r256.Out.Contains("Cache: L1=ON L2=256K CW=1WS MODE=WB")) { throw "Unexpected /l2256 output" }

# 8. Safe L2 disable (/l2-) from dirty WB: must cast out dirty WB lines via 512 KB sweep BEFORE clearing 04h b0!
$rL2Off = Run-Emu " /l2-"
$testCount++
if (-not $rL2Off.Safe -or $rL2Off.Rc -ne 0 -or $rL2Off.Sweeps -ne 1 -or $hwRegs[0x04] -ne 0x34 -or ($hwRegs[0x1E] -band 0x20) -ne 0) {
    throw "/l2- dirty WB disable failed"
}
if (-not $rL2Off.Out.Contains("Cache: L1=ON L2=OFF(256K) CW=1WS MODE=WT")) { throw "Unexpected /l2- output: $($rL2Off.Out)" }

# 9. /l2 on cold boot with 1Dh=00h and CMOS reporting NO SRAM installed (3Dh b4=0) must refuse with RC=4
$hwRegs[0x1D] = 0x00; $cmosRegs[0x3D] = 0x00
$rNoCmos = Run-Emu " /l2"
$testCount++
if (-not $rNoCmos.Safe -or $rNoCmos.Rc -ne 4 -or $rNoCmos.Writes -ne 0 -or -not $rNoCmos.Out.Contains("No L2 size in CMOS")) {
    throw "/l2 without CMOS L2 presence did not abort with RC=4"
}
$cmosRegs[0x3D] = 0x10

# 10. V86 mode (EMM386 / Windows DOS box, CR0.PE=1):
#     - Read-only status must NEVER execute MOV EAX,CR0 (shows L1=V86 cleanly, RC=0)
#     - Non-cache flags (/r8 /vio) must STILL work in V86 mode (RC=0)
#     - Cache flags (/l1, /l2, /wb) must abort cleanly with RC=3 and 0 hardware writes!
$cr0 = 0x00000011 # PE=1 (V86 mode)
$rV86Stat = Run-Emu ""
$testCount++
if (-not $rV86Stat.Safe -or $rV86Stat.Rc -ne 0 -or -not $rV86Stat.Out.Contains("Cache: L1=V86 L2=OFF")) {
    throw "V86 read-only status failed: $($rV86Stat.Out)"
}
$rV86Tune = Run-Emu " /r8 /vio"
$testCount++
if (-not $rV86Tune.Safe -or $rV86Tune.Rc -ne 0 -or $hwRegs[0x05] -ne 0x1A -or $vgaRegs[0x16] -ne 0x25) {
    throw "V86 non-cache /r8 /vio failed"
}
$rV86Block = Run-Emu " /l1 /l2 /cw1 /wt"
$testCount++
if (-not $rV86Block.Safe -or $rV86Block.Rc -ne 3 -or $rV86Block.Writes -ne 0 -or -not $rV86Block.Out.Contains("requires Real Mode")) {
    throw "V86 /l1 /l2 guard failed: rc=$($rV86Block.Rc) writes=$($rV86Block.Writes)"
}

# 11. Disable L1 in Real Mode (/l1-): sets CR0.CD=1/NW=1, executes WBINVD, clears BDA [0040:00BB] b7=0
$cr0 = 0x00000010; $bda40BB = 0x80
$rL1Off = Run-Emu " /l1-"
$testCount++
if (-not $rL1Off.Safe -or $rL1Off.Rc -ne 0 -or ($cr0 -band 0x60000000) -ne 0x60000000 -or ($bda40BB -band 0x80) -ne 0 -or $rL1Off.Wbinvds -lt 1) {
    throw "/l1- failed CR0/BDA/WBINVD check"
}

# 12. Standalone /wb while L2 is OFF refuses cleanly (RC=4, 0 writes) instead of setting 1Eh WB with L2 disabled
$rWbOff = Run-Emu " /wb"
$testCount++
if (-not $rWbOff.Safe -or $rWbOff.Rc -ne 4 -or $rWbOff.Writes -ne 0 -or ($hwRegs[0x1E] -band 0x20) -ne 0 -or -not $rWbOff.Out.Contains("L2 is OFF")) {
    throw "Standalone /wb while L2 OFF failed guard"
}

# 13. /DIAG on healthy 128 KB SRAM + Tag: verifies D32, Alias A17 A18, M33h/M35h/M15h OK, scratch & reg restoration, L2 left OFF!
$cr0 = 0x00000010 # L1 ON before /DIAG -> must be restored ON after /DIAG!
$hwRegs[0x02] = 0x99; $hwRegs[0x04] = 0x54; $hwRegs[0x0B] = 0x05; $hwRegs[0x18] = 0x00; $hwRegs[0x1A] = 0x24; $hwRegs[0x1D] = 0x00; $hwRegs[0x1E] = 0x00
$rDiagOk = Run-Emu " /diag"
$testCount++
if (-not $rDiagOk.Safe -or $rDiagOk.Rc -ne 0 -or ($hwRegs[0x04] -band 1) -ne 0 -or $hwRegs[0x04] -ne 0x54 -or $hwRegs[0x0B] -ne 0x05 -or $hwRegs[0x10] -ne 0x00 -or ($cr0 -band 0x60000000) -ne 0) {
    throw "/diag restoration failed"
}
if ($rDiagOk.Dram20300 -ne 0xDEADC0DE -or $rDiagOk.Dram20700 -ne 0x13572468 -or
    $rDiagOk.Dram40000 -ne 0xCAFE1234 -or $rDiagOk.Dram40100 -ne 0x778899AA -or $rDiagOk.Dram60000 -ne 0xBEEF4321 -or
    -not $rDiagOk.VramRestored) {
    throw "/diag failed to restore scratch DRAM or BC00h VRAM!"
}
if (-not $rDiagOk.Out.Contains("SRAM:  D32=A55A3CC3/5AA5C33C") -or
    -not $rDiagOk.Out.Contains("Alias: A17 A18 (exp A17 A18 for 128K)") -or
    -not $rDiagOk.Out.Contains("M23h:  H0=CAFEBABE M0=11223344 W1=55667788 M1=CAFEBABE WT=87654321 OK") -or
    -not $rDiagOk.Out.Contains("M35h:  H0=CAFEBABE M0=11223344 W1=55667788 M1=CAFEBABE WT=87654321 OK") -or
    -not $rDiagOk.Out.Contains("M15h:  H0=CAFEBABE M0=11223344 W1=55667788 M1=CAFEBABE WT=87654321 OK")) {
    throw "Unexpected healthy /diag output:`n$($rDiagOk.Out)"
}

# 14. /DIAG fault injection A: bad upper Data SRAM byte lane (U30 D31:24 stuck FFh) + Pin 26 (A15 +32K) jumper alias
$sramStuckOr = 0xFF000000; $sramAddrMask = 0x17FFC
$rDiagPin = Run-Emu " /l2diag"
$testCount++
if (-not $rDiagPin.Safe -or $rDiagPin.Rc -ne 0 -or ($hwRegs[0x04] -band 1) -ne 0 -or
    -not $rDiagPin.Out.Contains("SRAM:  D32=FF5A3CC3/FFA5C33C") -or
    -not $rDiagPin.Out.Contains("Alias: A15 A17 A18") -or
    -not $rDiagPin.Out.Contains("M35h:  H0=FFFEBABE")) {
    throw "Fault-injected SRAM/Pin26 /diag output mismatch:`n$($rDiagPin.Out)"
}
$sramStuckOr = 0; $sramAddrMask = 0x1FFFC

# 15. /DIAG fault injection B: Tag SRAM false hit (U35 stuck) + 16-byte burst fill fault
$burstBroken = $true
$rDiagBurst = Run-Emu " /diag"
$testCount++
if (-not $rDiagBurst.Safe -or $rDiagBurst.Rc -ne 0 -or
    -not $rDiagBurst.Out.Contains("M23h:  H0=CAFEBABE M0=11223344 W1=55667788 M1=CAFEBABE WT=87654321 OK") -or
    -not $rDiagBurst.Out.Contains("M35h:  H0=CAFEBABE M0=11223344 W1=AA998877 M1=CAFEBABE WT=87654321 FAIL")) {
    throw "Fault-injected burst /diag output mismatch:`n$($rDiagBurst.Out)"
}
$burstBroken = $false; $tagForceHit = $true
$rDiagTag = Run-Emu " /diag"
$testCount++
if (-not $rDiagTag.Safe -or -not $rDiagTag.Out.Contains("M23h:  H0=CAFEBABE M0=CAFEBABE") -or -not $rDiagTag.Out.Contains("FAIL")) {
    throw "Fault-injected tag /diag output mismatch:`n$($rDiagTag.Out)"
}
$tagForceHit = $false

# 16. /DIAG in V86 mode or without B800h/BC00h VGA text RAM refuses cleanly with 0 chipset writes
$cr0 = 0x00000011
$rDiagV86 = Run-Emu " /diag"
$testCount++
if (-not $rDiagV86.Safe -or $rDiagV86.Rc -ne 3 -or $rDiagV86.Writes -ne 0) {
    throw "/diag V86 guard failed"
}
$cr0 = 0x00000010
$vramUnmapped = $true
$rDiagNoVram = Run-Emu " /diag"
$testCount++
if (-not $rDiagNoVram.Safe -or $rDiagNoVram.Rc -ne 4 -or $hwRegs[0x02] -ne 0x99 -or -not $rDiagNoVram.Out.Contains("requires free ACC2168 D000h")) {
    throw "/diag unmapped-D000h guard failed"
}
$vramUnmapped = $false

# 17. /LB4 (04h=23h), /LB8 (8B burst: 04h=33h), and /LB16 /CB+ (true 16B 128-bit burst + 486 CB: 04h=3Fh)
$rLb4 = Run-Emu " /l1 /l2 /cw1 /wt /lb4 /w0- /pc+ /ra-"
$testCount++
if (-not $rLb4.Safe -or $rLb4.Rc -ne 0 -or $hwRegs[0x04] -ne 0x23 -or $rLb4.Sweeps -ne 1) {
    throw ("/lb4 failed: 04={0:X2}" -f $hwRegs[0x04])
}
$rLb8 = Run-Emu " /lb8"
$testCount++
if (-not $rLb8.Safe -or $rLb8.Rc -ne 0 -or $hwRegs[0x04] -ne 0x33 -or $rLb8.Sweeps -ne 2) {
    throw ("/lb8 failed: 04={0:X2}" -f $hwRegs[0x04])
}
$rLb16 = Run-Emu " /lb16 /cb+"
$testCount++
if (-not $rLb16.Safe -or $rLb16.Rc -ne 0 -or $hwRegs[0x04] -ne 0x3F -or $rLb16.Sweeps -ne 2) {
    throw ("/lb16 /cb+ live transition failed: 04={0:X2} sweeps={1}" -f $hwRegs[0x04], $rLb16.Sweeps)
}

# 18. /ISA8 (/B33), /ISA11, /ISA6 (/ISA-), /PIPE (/PIPE-), and /FDMA (/FDMA-) on Am5x86-133 POST state
$null = Run-Emu " /l2-"
$hwRegs[0x06] = 0xB7; $hwRegs[0x07] = 0xF4; $hwRegs[0x1A] = 0x24
$rBootBus = Run-Emu ""
$testCount++
if (-not $rBootBus.Safe -or -not $rBootBus.Out.Contains("Bus:   06=B7 07=F4 ISA=/5(6.7M) PIPE=OFF FDMA=AT")) {
    throw "Unexpected cold-boot Bus line: $($rBootBus.Out)"
}
$hwRegs[0x1A] = 0x2C # Also verify /pipe scrubs stale POST EKM bit (2Ch -> 05h with /fdma)!
$rIsa8 = Run-Emu " /isa8 /pipe /fdma"
$testCount++
if (-not $rIsa8.Safe -or $rIsa8.Rc -ne 0 -or $hwRegs[0x06] -ne 0x33 -or $hwRegs[0x07] -ne 0xF8 -or $hwRegs[0x1A] -ne 0x05 -or -not $rIsa8.Out.Contains("Bus:   06=33 07=F8 ISA=/4(8.3M) PIPE=ON FDMA=CPU")) {
    throw ("/isa8 /pipe /fdma failed: 06={0:X2} 07={1:X2} 1A={2:X2}`n{3}" -f $hwRegs[0x06], $hwRegs[0x07], $hwRegs[0x1A], $rIsa8.Out)
}
$rIsa11 = Run-Emu " /isa11 /fdma-"
$testCount++
if (-not $rIsa11.Safe -or $rIsa11.Rc -ne 0 -or $hwRegs[0x06] -ne 0x13 -or $hwRegs[0x07] -ne 0xF8 -or $hwRegs[0x1A] -ne 0x04 -or -not $rIsa11.Out.Contains("Bus:   06=13 07=F8 ISA=/3(11M) PIPE=ON FDMA=AT")) {
    throw ("/isa11 /fdma- failed: 06={0:X2} 07={1:X2} 1A={2:X2}" -f $hwRegs[0x06], $hwRegs[0x07], $hwRegs[0x1A])
}
$rIsa6 = Run-Emu " /isa- /pipe-"
$testCount++
if (-not $rIsa6.Safe -or $rIsa6.Rc -ne 0 -or $hwRegs[0x06] -ne 0xB7 -or $hwRegs[0x07] -ne 0xF4 -or $hwRegs[0x1A] -ne 0x24 -or -not $rIsa6.Out.Contains("Bus:   06=B7 07=F4 ISA=/5(6.7M) PIPE=OFF FDMA=AT")) {
    throw ("/isa- /pipe- failed: 06={0:X2} 07={1:X2} 1A={2:X2}" -f $hwRegs[0x06], $hwRegs[0x07], $hwRegs[0x1A])
}
$rB33 = Run-Emu " /b33"
$testCount++
if (-not $rB33.Safe -or $rB33.Rc -ne 0 -or $hwRegs[0x06] -ne 0x33 -or $hwRegs[0x07] -ne 0xF8) {
    throw "/b33 alias failed"
}

$hash = (Get-FileHash $outPath -Algorithm SHA256).Hash
Write-Host "Built $outPath ($($bytes.Length) bytes), $testCount/$testCount emulation tests passed!"
Write-Host "SHA256: $hash"
Write-Host "--- Sample no-arg output ---"
Write-Host $sample0.TrimEnd()
