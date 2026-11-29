# Zero-dependency PowerShell assembler and emulator for ACCTUNE.
$ErrorActionPreference = 'Stop'

$r8Map  = @{ al=0; cl=1; dl=2; bl=3; ah=4; ch=5; dh=6; bh=7 }
$r16Map = @{ ax=0; cx=1; dx=2; bx=3; sp=4; bp=5; si=6; di=7 }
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
                'stosb'  { & $emit @(0xAA); continue lineLoop }
                'push'   {
                    $r = $argStr.ToLower()
                    if ($r16Map.ContainsKey($r)) { & $emit @([byte](0x50 + $r16Map[$r])) }
                    else { throw "Line $lineNo : unsupported push $argStr" }
                    continue lineLoop
                }
                'pop'    {
                    $r = $argStr.ToLower()
                    if ($r16Map.ContainsKey($r)) { & $emit @([byte](0x58 + $r16Map[$r])) }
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
                    if ($r16Map.ContainsKey($dl) -and $r16Map.ContainsKey($sl)) {
                        & $emit @(0x89, [byte](0xC0 + $r16Map[$sl]*8 + $r16Map[$dl]))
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
                    elseif ($dl -eq 'al') { & $emit @(0x04, [byte](Parse-Imm $src $labels $pass)) }
                    else { throw "Line $lineNo : unsupported add" }
                }
                'sub' {
                    if ($dl -eq 'al') { & $emit @(0x2C, [byte](Parse-Imm $src $labels $pass)) }
                    else { throw "Line $lineNo : unsupported sub" }
                }
                'and' {
                    if ($dl -eq 'al' -and $r8Map.ContainsKey($sl)) { & $emit @(0x20, [byte](0xC0 + $r8Map[$sl]*8)) }
                    elseif ($dl -eq 'al') { & $emit @(0x24, [byte](Parse-Imm $src $labels $pass)) }
                    else { throw "Line $lineNo : unsupported and $dst, $src" }
                }
                'or' {
                    if ($dl -eq 'al' -and $r8Map.ContainsKey($sl)) { & $emit @(0x08, [byte](0xC0 + $r8Map[$sl]*8)) }
                    elseif ($dl -eq 'al') { & $emit @(0x0C, [byte](Parse-Imm $src $labels $pass)) }
                    else { throw "Line $lineNo : unsupported or $dst, $src" }
                }
                'cmp' {
                    if ($r16Map.ContainsKey($dl)) {
                        $v = Parse-Imm $src $labels $pass
                        if ($v -ge -128 -and $v -le 127) { & $emit @(0x83, [byte](0xF8 + $r16Map[$dl]), [byte]($v -band 0xFF)) }
                        elseif ($dl -eq 'ax') { & $emit @(0x3D); & $emit16 $v }
                        else { & $emit @(0x81, [byte](0xF8 + $r16Map[$dl])); & $emit16 $v }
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
                    } else { throw "Line $lineNo : unsupported test $dst, $src" }
                }
                'shr' {
                    if ($dl -eq 'al' -and $sl -eq 'cl') { & $emit @(0xD2, 0xE8) }
                    else { throw "Line $lineNo : unsupported shr $dst, $src" }
                }
                'in'  {
                    if ($dl -eq 'al') { & $emit @(0xE4, [byte](Parse-Imm $src $labels $pass)) }
                    else { throw "Line $lineNo : unsupported in $dst, $src" }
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
    return $buf.ToArray()
}

$emulatorSource = @'
using System;
using System.Collections.Generic;
using System.Text;

public sealed class AcctuneRun
{
    public int ExitCode;
    public string Output;
    public byte[] Registers;
    public byte[] WriteOrder;
    public bool UnsafeIo;
    public bool InterruptsEnabled;
}

public static class AcctuneEmulator
{
    static int Fetch(byte[] memory, ref int ip) { return memory[ip++ & 0xFFFF]; }
    static int Fetch16(byte[] memory, ref int ip) {
        int lo = Fetch(memory, ref ip), hi = Fetch(memory, ref ip);
        return lo | (hi << 8);
    }
    static int Signed8(int value) { return value < 128 ? value : value - 256; }
    static int Get8(ushort[] r, int code) {
        return code < 4 ? r[code] & 0xFF : (r[code - 4] >> 8) & 0xFF;
    }
    static void Set8(ushort[] r, int code, int value) {
        int index = code < 4 ? code : code - 4;
        int shift = code < 4 ? 0 : 8;
        int mask = 0xFF << shift;
        r[index] = (ushort)((r[index] & ~mask) | ((value & 0xFF) << shift));
    }
    static int EffectiveAddress(byte[] memory, ref int ip, ushort[] r, int modrm) {
        int mod = modrm >> 6, rm = modrm & 7, address;
        if (mod == 0 && rm == 6) return Fetch16(memory, ref ip);
        switch (rm) {
            case 4: address = r[6]; break;
            case 5: address = r[7]; break;
            case 6: address = r[5]; break;
            case 7: address = r[3]; break;
            default: throw new InvalidOperationException("Unsupported 8086 address mode");
        }
        if (mod == 1) address += Signed8(Fetch(memory, ref ip));
        else if (mod == 2) address += Fetch16(memory, ref ip);
        return address & 0xFFFF;
    }
    static int Read8(byte[] memory, ushort[] r, int modrm, int address) {
        return (modrm >> 6) == 3 ? Get8(r, modrm & 7) : memory[address];
    }
    static void Write8(byte[] memory, ushort[] r, int modrm, int address, int value) {
        if ((modrm >> 6) == 3) Set8(r, modrm & 7, value);
        else memory[address] = (byte)value;
    }
    static int Read16(ushort[] r, int modrm) {
        if ((modrm >> 6) != 3) throw new InvalidOperationException("Unsupported word memory operand");
        return r[modrm & 7];
    }
    static void Write16(ushort[] r, int modrm, int value) {
        if ((modrm >> 6) != 3) throw new InvalidOperationException("Unsupported word memory operand");
        r[modrm & 7] = (ushort)value;
    }
    static void Push(byte[] memory, ushort[] r, int value) {
        r[4] = (ushort)(r[4] - 2);
        memory[r[4]] = (byte)value;
        memory[(r[4] + 1) & 0xFFFF] = (byte)(value >> 8);
    }
    static int Pop(byte[] memory, ushort[] r) {
        int value = memory[r[4]] | (memory[(r[4] + 1) & 0xFFFF] << 8);
        r[4] = (ushort)(r[4] + 2);
        return value;
    }

    public static AcctuneRun Run(byte[] image, string tail, byte[] initialRegisters) {
        if (tail.Length > 127) throw new ArgumentOutOfRangeException("tail");
        byte[] memory = new byte[65536], registers = (byte[])initialRegisters.Clone();
        Array.Copy(image, 0, memory, 0x100, image.Length);
        memory[0x80] = (byte)tail.Length;
        byte[] tailBytes = Encoding.ASCII.GetBytes(tail);
        Array.Copy(tailBytes, 0, memory, 0x81, tailBytes.Length);
        memory[0x81 + tailBytes.Length] = 0x0D;

        ushort[] r = new ushort[8];
        r[4] = 0xFFFE;
        int ip = 0x100, index = 0, exitCode = -1, steps = 0;
        bool zf = false, cf = false, direction = false, interrupts = true, unsafeIo = false;
        bool halted = false;
        StringBuilder output = new StringBuilder();
        List<byte> writes = new List<byte>();

        while (!halted && steps++ < 50000) {
            int instructionIp = ip;
            int op = Fetch(memory, ref ip);
            if (op >= 0xB0 && op <= 0xB7) {
                Set8(r, op - 0xB0, Fetch(memory, ref ip));
                continue;
            }
            if (op >= 0xB8 && op <= 0xBF) {
                r[op - 0xB8] = (ushort)Fetch16(memory, ref ip);
                continue;
            }
            if (op >= 0x40 && op <= 0x47) {
                int n = op - 0x40; r[n]++; zf = r[n] == 0; continue;
            }
            if (op >= 0x48 && op <= 0x4F) {
                int n = op - 0x48; r[n]--; zf = r[n] == 0; continue;
            }
            if (op >= 0x50 && op <= 0x57) {
                Push(memory, r, r[op - 0x50]); continue;
            }
            if (op >= 0x58 && op <= 0x5F) {
                r[op - 0x58] = (ushort)Pop(memory, r); continue;
            }
            if (op >= 0x70 && op <= 0x77) {
                int displacement = Signed8(Fetch(memory, ref ip));
                bool take = op == 0x74 ? zf :
                            op == 0x75 ? !zf :
                            op == 0x72 ? cf :
                            op == 0x73 ? !cf :
                            op == 0x76 ? cf || zf :
                            op == 0x77 ? !cf && !zf : false;
                if (take) ip = (ip + displacement) & 0xFFFF;
                continue;
            }

            switch (op) {
                case 0xFC: direction = false; break;
                case 0xFA: interrupts = false; break;
                case 0xFB: interrupts = true; break;
                case 0xAA:
                    memory[r[7]] = (byte)Get8(r, 0);
                    r[7] = (ushort)(r[7] + (direction ? -1 : 1));
                    break;
                case 0xC3: ip = Pop(memory, r); break;
                case 0xEB: {
                    int displacement = Signed8(Fetch(memory, ref ip));
                    ip = (ip + displacement) & 0xFFFF; break;
                }
                case 0xE8: {
                    int displacement = (short)Fetch16(memory, ref ip);
                    Push(memory, r, ip); ip = (ip + displacement) & 0xFFFF; break;
                }
                case 0xA0: {
                    int address = Fetch16(memory, ref ip); Set8(r, 0, memory[address]); break;
                }
                case 0xA2: {
                    int address = Fetch16(memory, ref ip); memory[address] = (byte)Get8(r, 0); break;
                }
                case 0x8A: case 0x88: {
                    int modrm = Fetch(memory, ref ip), reg = (modrm >> 3) & 7;
                    int address = (modrm >> 6) == 3 ? 0 : EffectiveAddress(memory, ref ip, r, modrm);
                    if (op == 0x8A) Set8(r, reg, Read8(memory, r, modrm, address));
                    else Write8(memory, r, modrm, address, Get8(r, reg));
                    break;
                }
                case 0x89: {
                    int modrm = Fetch(memory, ref ip);
                    int reg = (modrm >> 3) & 7;
                    Write16(r, modrm, r[reg]); break;
                }
                case 0x30: case 0x20: case 0x08: case 0x3A: {
                    int modrm = Fetch(memory, ref ip), reg = (modrm >> 3) & 7;
                    int address = (modrm >> 6) == 3 ? 0 : EffectiveAddress(memory, ref ip, r, modrm);
                    int left = Read8(memory, r, modrm, address), right = Get8(r, reg), value;
                    if (op == 0x30) { value = left ^ right; Write8(memory, r, modrm, address, value); zf = (value & 0xFF) == 0; cf = false; }
                    else if (op == 0x20) { value = left & right; Write8(memory, r, modrm, address, value); zf = (value & 0xFF) == 0; cf = false; }
                    else if (op == 0x08) { value = left | right; Write8(memory, r, modrm, address, value); zf = (value & 0xFF) == 0; cf = false; }
                    else { cf = left < right; zf = left == right; }
                    break;
                }
                case 0x31: case 0x01: {
                    int modrm = Fetch(memory, ref ip), reg = (modrm >> 3) & 7;
                    int left = Read16(r, modrm), right = r[reg], value;
                    if (op == 0x31) { value = left ^ right; cf = false; }
                    else { value = left + right; cf = value > 0xFFFF; }
                    Write16(r, modrm, value); zf = (value & 0xFFFF) == 0; break;
                }
                case 0x80: case 0x83: case 0xF6: {
                    int modrm = Fetch(memory, ref ip);
                    int address = (modrm >> 6) == 3 ? 0 : EffectiveAddress(memory, ref ip, r, modrm);
                    int operand = op == 0x83 ? Read16(r, modrm) : Read8(memory, r, modrm, address);
                    int immediate = op == 0x83 ? Signed8(Fetch(memory, ref ip)) : Fetch(memory, ref ip);
                    int extension = (modrm >> 3) & 7;
                    if (op == 0xF6) { zf = (operand & immediate) == 0; cf = false; }
                    else if (extension == 7) { cf = operand < immediate; zf = operand == immediate; }
                    else throw new InvalidOperationException("Unsupported immediate instruction group");
                    break;
                }
                case 0xFE: {
                    int modrm = Fetch(memory, ref ip);
                    int address = (modrm >> 6) == 3 ? 0 : EffectiveAddress(memory, ref ip, r, modrm);
                    int value = (Read8(memory, r, modrm, address) + 1) & 0xFF;
                    Write8(memory, r, modrm, address, value); zf = value == 0; break;
                }
                case 0x24: case 0x0C: case 0x2C: case 0x04: case 0x3C: {
                    int left = Get8(r, 0), immediate = Fetch(memory, ref ip), value;
                    if (op == 0x24) { value = left & immediate; Set8(r, 0, value); cf = false; zf = value == 0; }
                    else if (op == 0x0C) { value = left | immediate; Set8(r, 0, value); cf = false; zf = value == 0; }
                    else if (op == 0x2C) { value = (left - immediate) & 0xFF; Set8(r, 0, value); cf = left < immediate; zf = value == 0; }
                    else if (op == 0x04) { value = left + immediate; Set8(r, 0, value); cf = value > 0xFF; zf = (value & 0xFF) == 0; }
                    else { cf = left < immediate; zf = left == immediate; }
                    break;
                }
                case 0xD2: {
                    int modrm = Fetch(memory, ref ip), count = Get8(r, 1) & 0x1F;
                    int value = Get8(r, modrm & 7);
                    while (count-- > 0) { cf = (value & 1) != 0; value >>= 1; }
                    Set8(r, modrm & 7, value); zf = value == 0; break;
                }
                case 0xE6: {
                    int port = Fetch(memory, ref ip);
                    if (interrupts) unsafeIo = true;
                    int value = Get8(r, 0);
                    if (port == 0xF2) index = value;
                    else if (port == 0xF3) {
                        if (index != 0xED) { registers[index] = (byte)value; writes.Add((byte)index); }
                    } else if (port != 0xED) throw new InvalidOperationException("Unexpected OUT port");
                    break;
                }
                case 0xE4: {
                    int port = Fetch(memory, ref ip);
                    if (interrupts) unsafeIo = true;
                    if (port == 0xF3) Set8(r, 0, registers[index]);
                    else if (port != 0xED) throw new InvalidOperationException("Unexpected IN port");
                    break;
                }
                case 0xCD: {
                    int interrupt = Fetch(memory, ref ip);
                    if (interrupt != 0x21) throw new InvalidOperationException("Unexpected interrupt");
                    int ah = Get8(r, 4);
                    if (ah == 0x09) {
                        int p = r[2];
                        while (memory[p] != 0x24) { output.Append((char)memory[p]); p = (p + 1) & 0xFFFF; }
                    } else if (ah == 0x02) output.Append((char)Get8(r, 2));
                    else if (ah == 0x4C) { exitCode = Get8(r, 0); halted = true; }
                    else throw new InvalidOperationException("Unexpected INT 21h function");
                    break;
                }
                default: throw new InvalidOperationException("Unsupported opcode " + op.ToString("X2") + " at " + instructionIp.ToString("X4"));
            }
        }
        if (!halted) throw new InvalidOperationException("Emulator instruction limit exceeded");
        return new AcctuneRun {
            ExitCode = exitCode, Output = output.ToString(), Registers = registers,
            WriteOrder = writes.ToArray(), UnsafeIo = unsafeIo, InterruptsEnabled = interrupts
        };
    }
}
'@

if (-not ('AcctuneEmulator' -as [type])) {
    Add-Type -TypeDefinition $emulatorSource -Language CSharp
}

function New-TestRegisters {
    $registers = New-Object byte[] 256
    $registers[0x04] = 0x54; $registers[0x05] = 0xAA
    $registers[0x06] = 0xB7; $registers[0x07] = 0xF4
    $registers[0x18] = 0x91; $registers[0x19] = 0xF8; $registers[0x1A] = 0xE5
    return ,$registers
}

function Assert-Run([string]$name, [string]$tail, [int]$exitCode, [byte[]]$writeOrder, [string[]]$contains = @()) {
    $initial = New-TestRegisters
    $result = [AcctuneEmulator]::Run($candidateBytes, $tail, $initial)
    if ($result.ExitCode -ne $exitCode) { throw "$name returned $($result.ExitCode), expected $exitCode" }
    if ($result.UnsafeIo) { throw "$name performed chipset I/O while interrupts were enabled" }
    if (!$result.InterruptsEnabled) { throw "$name returned with interrupts disabled" }
    if (($result.WriteOrder -join ',') -ne ($writeOrder -join ',')) {
        throw "$name wrote registers [$($result.WriteOrder -join ',')], expected [$($writeOrder -join ',')]"
    }
    foreach ($text in $contains) {
        if (!$result.Output.Contains($text)) { throw "$name output did not contain '$text':`n$($result.Output)" }
    }
    return $result
}

$candidateBytes = Assemble-Asm (Join-Path $PSScriptRoot 'acctune.asm')
$testCount = 0

$r = Assert-Run 'read-only status' '' 0 @() @(
    'ACC registers: 04=54 05=AA 06=B7 07=F4 18=91 19=F8 1A=E5',
    'RA=OFF PIPE=OFF Refresh=/8 Burst=OFF'
)
if ($r.Registers[0x04] -ne 0x54 -or $r.Registers[0x05] -ne 0xAA -or
    $r.Registers[0x06] -ne 0xB7 -or $r.Registers[0x07] -ne 0xF4 -or
    $r.Registers[0x18] -ne 0x91 -or $r.Registers[0x19] -ne 0xF8 -or $r.Registers[0x1A] -ne 0xE5) {
    throw 'Read-only status changed ACC registers'
}
$testCount++

foreach ($tail in @('/?', '/RA /?', '/ra/pipe/?')) {
    $r = Assert-Run "help $tail" " $tail" 0 @() @('Usage: ACCTUNE [/RA] [/PIPE] [/R4] [/BR4]')
    if ($r.Registers[0x05] -ne 0xAA -or $r.Registers[0x18] -ne 0x91 -or $r.Registers[0x19] -ne 0xF8) {
        throw "Help $tail changed ACC registers"
    }
    $testCount++
}

foreach ($tail in @('/L1', '/ISA8', '/VIO', '/RA /PW', '/', '/RA /BR4 /V')) {
    $r = Assert-Run "invalid option $tail" " $tail" 1 @() @('ACCTUNE: Unknown flag.')
    if ($r.Registers[0x05] -ne 0xAA -or $r.Registers[0x18] -ne 0x91 -or $r.Registers[0x19] -ne 0xF8) {
        throw "Invalid option $tail changed ACC registers"
    }
    $testCount++
}

$r = Assert-Run '/RA' ' -rA' 0 @(0x18) @('RA=ON')
if ($r.Registers[0x18] -ne 0xB1 -or $r.Registers[0x19] -ne 0xF8) { throw '/RA failed to preserve unrelated bits' }
$testCount++

$r = Assert-Run '/PIPE' ' /pipe' 0 @(0x1A) @('PIPE=ON')
if ($r.Registers[0x1A] -ne 0xC5) { throw '/PIPE failed to clear only the required control bits' }
$testCount++

$r = Assert-Run '/R4' ' /R4' 0 @(0x05) @('Refresh=/4')
if ($r.Registers[0x05] -ne 0xA9) { throw '/R4 failed to preserve unrelated bits' }
$testCount++

$r = Assert-Run '/BR4' ' /BR4' 0 @(0x19, 0x18) @('Burst=4')
if ($r.Registers[0x19] -ne 0xFB -or $r.Registers[0x18] -ne 0x93) { throw '/BR4 failed to preserve unrelated bits' }
$testCount++

$r = Assert-Run 'combined flags' ' /ra/pipe/r4/br4' 0 @(0x05, 0x19, 0x18, 0x1A) @(
    'RA=ON PIPE=ON Refresh=/4 Burst=4'
)
if ($r.Registers[0x04] -ne 0x54 -or $r.Registers[0x06] -ne 0xB7 -or
    $r.Registers[0x07] -ne 0xF4 -or $r.Registers[0x05] -ne 0xA9 -or
    $r.Registers[0x18] -ne 0xB3 -or $r.Registers[0x19] -ne 0xFB -or
    $r.Registers[0x1A] -ne 0xC5) { throw 'Combined options produced incorrect register values' }
$testCount++

[System.IO.File]::WriteAllBytes((Join-Path $PSScriptRoot 'ACCTUNE.COM'), $candidateBytes)
Write-Host "Built ACCTUNE.COM ($($candidateBytes.Length) bytes); $testCount focused emulator tests passed."
Write-Host "--- ACCTUNE no-argument status ---"
Write-Host $([AcctuneEmulator]::Run($candidateBytes, '', (New-TestRegisters)).Output.TrimEnd())
