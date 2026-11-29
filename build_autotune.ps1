# ============================================================================
# build_autotune.ps1 - Zero-Dependency Builder & FAT12 Image Packer
# ============================================================================
$ErrorActionPreference = 'Stop'

$csCode = @'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace Pb430Tools
{
    public class AsmResult
    {
        public byte[] Bytes;
        public Dictionary<string, int> Symbols;
    }

    public static class Asm16
    {
        static readonly Dictionary<string, int> R8 = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase) {
            {"al",0},{"cl",1},{"dl",2},{"bl",3},{"ah",4},{"ch",5},{"dh",6},{"bh",7}
        };
        static readonly Dictionary<string, int> R16 = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase) {
            {"ax",0},{"cx",1},{"dx",2},{"bx",3},{"sp",4},{"bp",5},{"si",6},{"di",7}
        };
        static readonly Dictionary<string, int> R32 = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase) {
            {"eax",0},{"ecx",1},{"edx",2},{"ebx",3},{"esp",4},{"ebp",5},{"esi",6},{"edi",7}
        };
        static readonly Dictionary<string, int> SEG = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase) {
            {"es",0},{"cs",1},{"ss",2},{"ds",3}
        };
        static readonly Dictionary<string, byte> SEG_PFX = new Dictionary<string, byte>(StringComparer.OrdinalIgnoreCase) {
            {"es",0x26},{"cs",0x2E},{"ss",0x36},{"ds",0x3E}
        };
        static readonly Dictionary<string, int> JCC = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase) {
            {"jo",0},{"jno",1},{"jb",2},{"jc",2},{"jnae",2},{"jae",3},{"jnc",3},{"jnb",3},
            {"je",4},{"jz",4},{"jne",5},{"jnz",5},{"jbe",6},{"jna",6},{"ja",7},{"jnbe",7},
            {"js",8},{"jns",9},{"jp",10},{"jnp",11},{"jl",12},{"jge",13},{"jle",14},{"jg",15}
        };
        static readonly Dictionary<string, int> ALU = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase) {
            {"add",0},{"or",1},{"adc",2},{"sbb",3},{"and",4},{"sub",5},{"xor",6},{"cmp",7}
        };

        public static AsmResult AssembleFile(string path)
        {
            return AssembleFile(path, new string[0]);
        }

        public static AsmResult AssembleFile(string path, string[] generated)
        {
            var rawLines = new List<string>(File.ReadAllLines(path));
            rawLines.AddRange(generated);
            var syms = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            byte[] prevBytes = null;

            bool finalCheck = false;
            for (int pass = 1; pass <= 12; pass++)
            {
                var prevSyms = new Dictionary<string, int>(syms, StringComparer.OrdinalIgnoreCase);
                int org = 0;
                string curScope = "";
                var buf = new List<byte>(32768);

                for (int idx = 0; idx < rawLines.Count; idx++)
                {
                    int lineNo = idx + 1;
                    string line = StripComment(rawLines[idx]).Trim();
                    if (line.Length == 0) continue;

                    var mLbl = Regex.Match(line, @"^([A-Za-z_.][A-Za-z0-9_]*)\s*:(.*)$");
                    if (mLbl.Success)
                    {
                        string lbl = mLbl.Groups[1].Value;
                        if (lbl.StartsWith(".")) lbl = curScope + lbl;
                        else curScope = lbl;
                        syms[lbl] = org + buf.Count;
                        line = mLbl.Groups[2].Value.Trim();
                        if (line.Length == 0) continue;
                    }

                    var mEqu = Regex.Match(line, @"^([A-Za-z_][A-Za-z0-9_]*)\s+equ\s+(.+)$", RegexOptions.IgnoreCase);
                    if (mEqu.Success)
                    {
                        syms[mEqu.Groups[1].Value] = (int)EvalExpr(mEqu.Groups[2].Value, syms, curScope, org, org + buf.Count, pass);
                        continue;
                    }

                    var mSymData = Regex.Match(line, @"^([A-Za-z_.][A-Za-z0-9_]*)\s+(db|dw|dd)\s+(.+)$", RegexOptions.IgnoreCase);
                    if (mSymData.Success)
                    {
                        string lbl = mSymData.Groups[1].Value;
                        if (lbl.StartsWith(".")) lbl = curScope + lbl;
                        else curScope = lbl;
                        syms[lbl] = org + buf.Count;
                        EmitData(mSymData.Groups[2].Value.ToLowerInvariant(), mSymData.Groups[3].Value, buf, syms, curScope, org, pass);
                        continue;
                    }

                    if (Regex.IsMatch(line, @"^bits\s+16$", RegexOptions.IgnoreCase)) continue;
                    var mOrg = Regex.Match(line, @"^org\s+(.+)$", RegexOptions.IgnoreCase);
                    if (mOrg.Success)
                    {
                        org = (int)EvalExpr(mOrg.Groups[1].Value, syms, curScope, org, org, pass);
                        continue;
                    }

                    var mTimes = Regex.Match(line, @"^times\s+(.+?)\s+db\s+(.+)$", RegexOptions.IgnoreCase);
                    if (mTimes.Success)
                    {
                        int count = (int)EvalExpr(mTimes.Groups[1].Value, syms, curScope, org, org + buf.Count, pass);
                        if (count < 0) throw new Exception("Line " + lineNo + ": negative times count " + count);
                        byte b = (byte)(EvalExpr(mTimes.Groups[2].Value, syms, curScope, org, org + buf.Count, pass) & 0xFF);
                        for (int k = 0; k < count; k++) buf.Add(b);
                        continue;
                    }

                    string op, rest;
                    SplitFirst(line, out op, out rest);
                    string opl = op.ToLowerInvariant();

                    if (opl == "db" || opl == "dw" || opl == "dd")
                    {
                        EmitData(opl, rest, buf, syms, curScope, org, pass);
                        continue;
                    }

                    try
                    {
                        EmitInstr(opl, rest, buf, syms, curScope, org, pass, finalCheck);
                    }
                    catch (Exception ex)
                    {
                        throw new Exception("File " + Path.GetFileName(path) + " line " + lineNo + " ('" + line + "'): " + ex.Message);
                    }
                }

                byte[] curBytes = buf.ToArray();
                if (pass >= 3 && prevBytes != null && curBytes.Length == prevBytes.Length)
                {
                    bool same = true;
                    for (int i = 0; i < curBytes.Length; i++) if (curBytes[i] != prevBytes[i]) { same = false; break; }
                    foreach (var kv in syms) if (!prevSyms.ContainsKey(kv.Key) || prevSyms[kv.Key] != kv.Value) { same = false; break; }
                    if (same)
                    {
                        if (finalCheck) return new AsmResult { Bytes = curBytes, Symbols = syms };
                        finalCheck = true;
                    }
                }
                prevBytes = curBytes;
            }
            throw new Exception("Assembler did not converge in 12 passes for " + path);
        }

        static string StripComment(string s)
        {
            bool inQ = false;
            for (int i = 0; i < s.Length; i++)
            {
                if (s[i] == '\'') inQ = !inQ;
                else if (!inQ && s[i] == ';') return s.Substring(0, i);
            }
            return s;
        }

        static void SplitFirst(string s, out string first, out string rest)
        {
            int i = 0;
            while (i < s.Length && !char.IsWhiteSpace(s[i])) i++;
            first = s.Substring(0, i);
            rest = (i < s.Length) ? s.Substring(i).Trim() : "";
        }

        static List<string> SplitArgs(string s)
        {
            var res = new List<string>();
            if (string.IsNullOrWhiteSpace(s)) return res;
            bool inQ = false; int brk = 0; int start = 0;
            for (int i = 0; i < s.Length; i++)
            {
                char c = s[i];
                if (c == '\'') inQ = !inQ;
                else if (!inQ)
                {
                    if (c == '[') brk++;
                    else if (c == ']') brk--;
                    else if (c == ',' && brk == 0)
                    {
                        res.Add(s.Substring(start, i - start).Trim());
                        start = i + 1;
                    }
                }
            }
            res.Add(s.Substring(start).Trim());
            return res;
        }

        static long EvalExpr(string expr, Dictionary<string, int> syms, string scope, int org, int curPc, int pass)
        {
            string s = expr.Trim();
            var sb = new StringBuilder();
            for (int i = 0; i < s.Length; i++)
            {
                if (s[i] == '\'' && i + 2 < s.Length && s[i + 2] == '\'')
                {
                    sb.Append(((int)s[i + 1]).ToString());
                    i += 2;
                }
                else sb.Append(s[i]);
            }
            s = sb.ToString();
            int pos = 0;
            long val = ParseAddSub(s, ref pos, syms, scope, org, curPc, pass);
            SkipWs(s, ref pos);
            if (pos != s.Length) throw new Exception("Unexpected token in expr '" + expr + "' at '" + s.Substring(pos) + "'");
            return val;
        }

        static void SkipWs(string s, ref int pos) { while (pos < s.Length && char.IsWhiteSpace(s[pos])) pos++; }

        static long ParseAddSub(string s, ref int pos, Dictionary<string, int> syms, string scope, int org, int curPc, int pass)
        {
            long v = ParseMulDiv(s, ref pos, syms, scope, org, curPc, pass);
            while (true)
            {
                SkipWs(s, ref pos);
                if (pos < s.Length && (s[pos] == '+' || s[pos] == '-'))
                {
                    char op = s[pos++];
                    long r = ParseMulDiv(s, ref pos, syms, scope, org, curPc, pass);
                    v = (op == '+') ? (v + r) : (v - r);
                }
                else break;
            }
            return v;
        }

        static long ParseMulDiv(string s, ref int pos, Dictionary<string, int> syms, string scope, int org, int curPc, int pass)
        {
            long v = ParseUnary(s, ref pos, syms, scope, org, curPc, pass);
            while (true)
            {
                SkipWs(s, ref pos);
                if (pos < s.Length && (s[pos] == '*' || s[pos] == '/'))
                {
                    char op = s[pos++];
                    long r = ParseUnary(s, ref pos, syms, scope, org, curPc, pass);
                    v = (op == '*') ? (v * r) : (v / r);
                }
                else break;
            }
            return v;
        }

        static long ParseUnary(string s, ref int pos, Dictionary<string, int> syms, string scope, int org, int curPc, int pass)
        {
            SkipWs(s, ref pos);
            if (pos < s.Length && s[pos] == '+') { pos++; return ParseUnary(s, ref pos, syms, scope, org, curPc, pass); }
            if (pos < s.Length && s[pos] == '-') { pos++; return -ParseUnary(s, ref pos, syms, scope, org, curPc, pass); }
            if (pos < s.Length && s[pos] == '(')
            {
                pos++;
                long v = ParseAddSub(s, ref pos, syms, scope, org, curPc, pass);
                SkipWs(s, ref pos);
                if (pos >= s.Length || s[pos] != ')') throw new Exception("Missing ')'");
                pos++;
                return v;
            }
            if (pos + 1 < s.Length && s[pos] == '$' && s[pos + 1] == '$') { pos += 2; return org; }
            if (pos < s.Length && s[pos] == '$') { pos++; return curPc; }

            int start = pos;
            while (pos < s.Length && (char.IsLetterOrDigit(s[pos]) || s[pos] == '_' || s[pos] == '.')) pos++;
            if (pos == start) throw new Exception("Empty atom in '" + s + "'");
            string tok = s.Substring(start, pos - start);

            if (tok.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
                return Convert.ToInt64(tok.Substring(2), 16);
            if (tok.EndsWith("h", StringComparison.OrdinalIgnoreCase) && char.IsDigit(tok[0]))
                return Convert.ToInt64(tok.Substring(0, tok.Length - 1), 16);
            if (char.IsDigit(tok[0]))
                return long.Parse(tok, CultureInfo.InvariantCulture);

            string sym = tok.StartsWith(".") ? (scope + tok) : tok;
            int sv;
            if (syms.TryGetValue(sym, out sv)) return sv;
            if (pass == 1) return curPc + 0x200;
            throw new Exception("Undefined symbol: " + sym);
        }

        static void Emit16(List<byte> b, long v) { b.Add((byte)(v & 0xFF)); b.Add((byte)((v >> 8) & 0xFF)); }
        static void Emit32(List<byte> b, long v)
        {
            b.Add((byte)(v & 0xFF)); b.Add((byte)((v >> 8) & 0xFF));
            b.Add((byte)((v >> 16) & 0xFF)); b.Add((byte)((v >> 24) & 0xFF));
        }

        static void EmitData(string kind, string rest, List<byte> buf, Dictionary<string, int> syms, string scope, int org, int pass)
        {
            foreach (string item in SplitArgs(rest))
            {
                if (kind == "db" && item.Length >= 2 && item[0] == '\'' && item[item.Length - 1] == '\'')
                {
                    string inner = item.Substring(1, item.Length - 2);
                    foreach (char c in inner) buf.Add((byte)c);
                }
                else
                {
                    long v = EvalExpr(item, syms, scope, org, org + buf.Count, pass);
                    if (kind == "db") buf.Add((byte)(v & 0xFF));
                    else if (kind == "dw") Emit16(buf, v);
                    else Emit32(buf, v);
                }
            }
        }

        class MemEA
        {
            public bool HasSeg;
            public byte SegPfx;
            public int Mod;
            public int Rm;
            public int DispSize;
            public int Disp;
        }

        static bool TryParseMem(string opnd, Dictionary<string, int> syms, string scope, int org, int curPc, int pass, out int sizeHint, out MemEA ea)
        {
            sizeHint = 0; ea = null;
            string s = opnd.Trim();
            var mSz = Regex.Match(s, @"^(byte|word|dword)\s+(.+)$", RegexOptions.IgnoreCase);
            if (mSz.Success)
            {
                string kw = mSz.Groups[1].Value.ToLowerInvariant();
                sizeHint = (kw == "byte") ? 1 : (kw == "word" ? 2 : 4);
                s = mSz.Groups[2].Value.Trim();
            }
            if (!s.StartsWith("[") || !s.EndsWith("]")) return false;
            string inner = s.Substring(1, s.Length - 2).Trim();

            ea = new MemEA();
            var mSeg = Regex.Match(inner, @"^(es|cs|ss|ds)\s*:\s*(.+)$", RegexOptions.IgnoreCase);
            if (mSeg.Success)
            {
                ea.HasSeg = true;
                ea.SegPfx = SEG_PFX[mSeg.Groups[1].Value];
                inner = mSeg.Groups[2].Value.Trim();
            }

            bool hasBx = false, hasBp = false, hasSi = false, hasDi = false;
            var dispExpr = new StringBuilder();
            int i = 0;
            char sign = '+';
            while (i < inner.Length)
            {
                while (i < inner.Length && char.IsWhiteSpace(inner[i])) i++;
                if (i >= inner.Length) break;
                if (inner[i] == '+' || inner[i] == '-') { sign = inner[i++]; continue; }
                int st = i;
                int par = 0;
                while (i < inner.Length && (par > 0 || (inner[i] != '+' && inner[i] != '-')))
                {
                    if (inner[i] == '(') par++;
                    else if (inner[i] == ')') par--;
                    i++;
                }
                string term = inner.Substring(st, i - st).Trim();
                string tl = term.ToLowerInvariant();
                if (sign == '+' && tl == "bx" && !hasBx) hasBx = true;
                else if (sign == '+' && tl == "bp" && !hasBp) hasBp = true;
                else if (sign == '+' && tl == "si" && !hasSi) hasSi = true;
                else if (sign == '+' && tl == "di" && !hasDi) hasDi = true;
                else dispExpr.Append(sign).Append('(').Append(term).Append(')');
                sign = '+';
            }

            bool hasDisp = dispExpr.Length > 0;
            int disp = hasDisp ? (int)EvalExpr(dispExpr.ToString(), syms, scope, org, curPc, pass) : 0;

            if (!hasBx && !hasBp && !hasSi && !hasDi)
            {
                ea.Mod = 0; ea.Rm = 6; ea.DispSize = 2; ea.Disp = disp & 0xFFFF;
                return true;
            }

            if (hasBx && hasSi && !hasBp && !hasDi) ea.Rm = 0;
            else if (hasBx && hasDi && !hasBp && !hasSi) ea.Rm = 1;
            else if (hasBp && hasSi && !hasBx && !hasDi) ea.Rm = 2;
            else if (hasBp && hasDi && !hasBx && !hasSi) ea.Rm = 3;
            else if (hasSi && !hasBx && !hasBp && !hasDi) ea.Rm = 4;
            else if (hasDi && !hasBx && !hasBp && !hasSi) ea.Rm = 5;
            else if (hasBp && !hasBx && !hasSi && !hasDi) ea.Rm = 6;
            else if (hasBx && !hasBp && !hasSi && !hasDi) ea.Rm = 7;
            else throw new Exception("Invalid 16-bit addressing mode [" + inner + "]");

            if (!hasDisp && ea.Rm != 6) { ea.Mod = 0; ea.DispSize = 0; }
            else if (disp >= -128 && disp <= 127 && IsConstExpr(dispExpr.ToString(), syms, scope))
            {
                ea.Mod = 1; ea.DispSize = 1; ea.Disp = disp & 0xFF;
            }
            else
            {
                ea.Mod = 2; ea.DispSize = 2; ea.Disp = disp & 0xFFFF;
            }
            return true;
        }

        static void EmitModRm(List<byte> buf, int reg, MemEA ea)
        {
            buf.Add((byte)((ea.Mod << 6) | ((reg & 7) << 3) | (ea.Rm & 7)));
            if (ea.DispSize == 1) buf.Add((byte)(ea.Disp & 0xFF));
            else if (ea.DispSize == 2) Emit16(buf, ea.Disp);
        }

        static void EmitPrefixes(List<byte> buf, MemEA ea, bool op32)
        {
            if (ea != null && ea.HasSeg) buf.Add(ea.SegPfx);
            if (op32) buf.Add(0x66);
        }

        static void EmitInstr(string opl, string rest, List<byte> buf, Dictionary<string, int> syms, string scope, int org, int pass, bool finalCheck)
        {
            int pc = org + buf.Count;
            switch (opl)
            {
                case "nop": buf.Add(0x90); return;
                case "clc": buf.Add(0xF8); return;
                case "stc": buf.Add(0xF9); return;
                case "cli": buf.Add(0xFA); return;
                case "sti": buf.Add(0xFB); return;
                case "cld": buf.Add(0xFC); return;
                case "ret": buf.Add(0xC3); return;
                case "retf": buf.Add(0xCB); return;
                case "hlt": buf.Add(0xF4); return;
                case "pusha": buf.Add(0x60); return;
                case "popa": buf.Add(0x61); return;
                case "pushf": buf.Add(0x9C); return;
                case "popf": buf.Add(0x9D); return;
                case "stosb": buf.Add(0xAA); return;
                case "stosw": buf.Add(0xAB); return;
                case "lodsb": buf.Add(0xAC); return;
                case "lodsw": buf.Add(0xAD); return;
                case "wbinvd": buf.Add(0x0F); buf.Add(0x09); return;
                case "rep":
                case "repe":
                    buf.Add(0xF3);
                    string sub = rest.ToLowerInvariant();
                    if (sub == "movsb") buf.Add(0xA4);
                    else if (sub == "movsw") buf.Add(0xA5);
                    else if (sub == "cmpsb") buf.Add(0xA6);
                    else if (sub == "stosb") buf.Add(0xAA);
                    else if (sub == "stosw") buf.Add(0xAB);
                    else if (sub == "lodsd") { buf.Add(0x66); buf.Add(0xAD); }
                    else throw new Exception("Unsupported rep " + rest);
                    return;
            }

            if (JCC.ContainsKey(opl))
            {
                int cc = JCC[opl];
                long target = EvalExpr(rest, syms, scope, org, pc, pass);
                long d8 = target - (pc + 2);
                bool symKnown = IsConstExpr(rest.Trim(), syms, scope);
                if (symKnown && d8 >= -128 && d8 <= 127)
                {
                    buf.Add((byte)(0x70 + cc));
                    buf.Add((byte)(d8 & 0xFF));
                }
                else
                {
                    long d16 = target - (pc + 4);
                    buf.Add(0x0F);
                    buf.Add((byte)(0x80 + cc));
                    Emit16(buf, d16);
                }
                return;
            }

            if (opl == "loop" || opl == "jcxz")
            {
                long target = EvalExpr(rest, syms, scope, org, pc, pass);
                long d8 = (pass == 1) ? 0 : (target - (pc + 2));
                if (finalCheck && (d8 < -128 || d8 > 127)) throw new Exception(opl + " out of rel8 range (" + d8 + ")");
                buf.Add(opl == "loop" ? (byte)0xE2 : (byte)0xE3);
                buf.Add((byte)(d8 & 0xFF));
                return;
            }

            if (opl == "jmp")
            {
                if (rest.StartsWith("short ", StringComparison.OrdinalIgnoreCase))
                {
                    string t = rest.Substring(6).Trim();
                    long target = EvalExpr(t, syms, scope, org, pc, pass);
                    long d8 = (pass == 1) ? 0 : (target - (pc + 2));
                    if (finalCheck && (d8 < -128 || d8 > 127)) throw new Exception("jmp short out of range (" + d8 + ")");
                    buf.Add(0xEB); buf.Add((byte)(d8 & 0xFF));
                    return;
                }
                int colon = rest.IndexOf(':');
                if (colon > 0 && !rest.Contains("["))
                {
                    long seg = EvalExpr(rest.Substring(0, colon), syms, scope, org, pc, pass);
                    long off = EvalExpr(rest.Substring(colon + 1), syms, scope, org, pc, pass);
                    buf.Add(0xEA); Emit16(buf, off); Emit16(buf, seg);
                    return;
                }
                long tgt = EvalExpr(rest, syms, scope, org, pc, pass);
                long d8Auto = tgt - (pc + 2);
                if (IsConstExpr(rest.Trim(), syms, scope) && d8Auto >= -128 && d8Auto <= 127)
                {
                    buf.Add(0xEB); buf.Add((byte)(d8Auto & 0xFF));
                    return;
                }
                buf.Add(0xE9); Emit16(buf, tgt - (pc + 3));
                return;
            }

            if (opl == "call")
            {
                if (rest.StartsWith("far ", StringComparison.OrdinalIgnoreCase))
                {
                    int sz; MemEA ea;
                    if (!TryParseMem(rest.Substring(4).Trim(), syms, scope, org, pc, pass, out sz, out ea))
                        throw new Exception("Invalid call far operand");
                    EmitPrefixes(buf, ea, false);
                    buf.Add(0xFF); EmitModRm(buf, 3, ea);
                    return;
                }
                long tgt = EvalExpr(rest, syms, scope, org, pc, pass);
                buf.Add(0xE8); Emit16(buf, tgt - (pc + 3));
                return;
            }

            if (opl == "int")
            {
                buf.Add(0xCD);
                buf.Add((byte)(EvalExpr(rest, syms, scope, org, pc, pass) & 0xFF));
                return;
            }

            if (opl == "smsw")
            {
                int r;
                if (!R16.TryGetValue(rest.Trim(), out r)) throw new Exception("Invalid smsw");
                buf.Add(0x0F); buf.Add(0x01); buf.Add((byte)(0xE0 + r));
                return;
            }

            var args = SplitArgs(rest);
            if (args.Count == 1)
            {
                string a0 = args[0];
                int r;
                if (opl == "push")
                {
                    if (R16.TryGetValue(a0, out r)) { buf.Add((byte)(0x50 + r)); return; }
                    if (R32.TryGetValue(a0, out r)) { buf.Add(0x66); buf.Add((byte)(0x50 + r)); return; }
                    if (SEG.TryGetValue(a0, out r)) { buf.Add((byte)(r == 0 ? 0x06 : r == 1 ? 0x0E : r == 2 ? 0x16 : 0x1E)); return; }
                    throw new Exception("Unsupported push " + a0);
                }
                if (opl == "pop")
                {
                    if (R16.TryGetValue(a0, out r)) { buf.Add((byte)(0x58 + r)); return; }
                    if (R32.TryGetValue(a0, out r)) { buf.Add(0x66); buf.Add((byte)(0x58 + r)); return; }
                    if (SEG.TryGetValue(a0, out r)) { buf.Add((byte)(r == 0 ? 0x07 : r == 2 ? 0x17 : 0x1F)); return; }
                    throw new Exception("Unsupported pop " + a0);
                }
                if (opl == "inc" || opl == "dec")
                {
                    bool isDec = (opl == "dec");
                    if (R16.TryGetValue(a0, out r)) { buf.Add((byte)((isDec ? 0x48 : 0x40) + r)); return; }
                    if (R32.TryGetValue(a0, out r)) { buf.Add(0x66); buf.Add((byte)((isDec ? 0x48 : 0x40) + r)); return; }
                    if (R8.TryGetValue(a0, out r)) { buf.Add(0xFE); buf.Add((byte)(0xC0 + (isDec ? 8 : 0) + r)); return; }
                    int sz; MemEA ea;
                    if (TryParseMem(a0, syms, scope, org, pc, pass, out sz, out ea))
                    {
                        if (sz == 0) throw new Exception("inc/dec memory needs size");
                        EmitPrefixes(buf, ea, sz == 4);
                        buf.Add(sz == 1 ? (byte)0xFE : (byte)0xFF);
                        EmitModRm(buf, isDec ? 1 : 0, ea);
                        return;
                    }
                }
                if (opl == "not" || opl == "mul" || opl == "div")
                {
                    int sub = opl == "not" ? 2 : (opl == "mul" ? 4 : 6);
                    if (R8.TryGetValue(a0, out r)) { buf.Add(0xF6); buf.Add((byte)(0xC0 + sub * 8 + r)); return; }
                    if (R16.TryGetValue(a0, out r)) { buf.Add(0xF7); buf.Add((byte)(0xC0 + sub * 8 + r)); return; }
                    if (R32.TryGetValue(a0, out r)) { buf.Add(0x66); buf.Add(0xF7); buf.Add((byte)(0xC0 + sub * 8 + r)); return; }
                    int sz; MemEA ea;
                    if (TryParseMem(a0, syms, scope, org, pc, pass, out sz, out ea))
                    {
                        if (sz == 0) throw new Exception(opl + " memory needs size");
                        EmitPrefixes(buf, ea, sz == 4);
                        buf.Add(sz == 1 ? (byte)0xF6 : (byte)0xF7);
                        EmitModRm(buf, sub, ea);
                        return;
                    }
                }
                throw new Exception("Unsupported 1-arg op " + opl + " " + a0);
            }

            if (args.Count == 3 && opl == "imul")
            {
                int rd, rs;
                bool op32 = R32.TryGetValue(args[0], out rd);
                if (op32) { if (!R32.TryGetValue(args[1], out rs)) throw new Exception("imul reg mismatch"); }
                else { if (!R16.TryGetValue(args[0], out rd) || !R16.TryGetValue(args[1], out rs)) throw new Exception("imul reg mismatch"); }
                long imm = EvalExpr(args[2], syms, scope, org, pc, pass);
                if (op32) buf.Add(0x66);
                if (imm >= -128 && imm <= 127)
                {
                    buf.Add(0x6B); buf.Add((byte)(0xC0 + rd * 8 + rs)); buf.Add((byte)(imm & 0xFF));
                }
                else
                {
                    buf.Add(0x69); buf.Add((byte)(0xC0 + rd * 8 + rs));
                    if (op32) Emit32(buf, imm); else Emit16(buf, imm);
                }
                return;
            }

            if (args.Count != 2) throw new Exception("Unexpected arg count for " + opl);
            string d = args[0], s = args[1];
            int rd8, rs8, rd16, rs16, rd32, rs32, segIdx;
            int dsz, ssz; MemEA dea, sea;
            bool dMem = TryParseMem(d, syms, scope, org, pc, pass, out dsz, out dea);
            bool sMem = TryParseMem(s, syms, scope, org, pc, pass, out ssz, out sea);

            if (opl == "in")
            {
                if (d.Equals("al", StringComparison.OrdinalIgnoreCase) && s.Equals("dx", StringComparison.OrdinalIgnoreCase)) { buf.Add(0xEC); return; }
                if (d.Equals("al", StringComparison.OrdinalIgnoreCase)) { buf.Add(0xE4); buf.Add((byte)(EvalExpr(s, syms, scope, org, pc, pass) & 0xFF)); return; }
                throw new Exception("Unsupported in");
            }
            if (opl == "out")
            {
                if (d.Equals("dx", StringComparison.OrdinalIgnoreCase) && s.Equals("al", StringComparison.OrdinalIgnoreCase)) { buf.Add(0xEE); return; }
                if (s.Equals("al", StringComparison.OrdinalIgnoreCase)) { buf.Add(0xE6); buf.Add((byte)(EvalExpr(d, syms, scope, org, pc, pass) & 0xFF)); return; }
                throw new Exception("Unsupported out");
            }

            if (opl == "shl" || opl == "shr" || opl == "rol")
            {
                int sub = (opl == "rol") ? 0 : (opl == "shl" ? 4 : 5);
                int r, w;
                if (R8.TryGetValue(d, out r)) w = 1;
                else if (R16.TryGetValue(d, out r)) w = 2;
                else if (R32.TryGetValue(d, out r)) w = 4;
                else throw new Exception("Unsupported shift dst " + d);
                if (w == 4) buf.Add(0x66);
                if (s.Equals("cl", StringComparison.OrdinalIgnoreCase))
                {
                    buf.Add(w == 1 ? (byte)0xD2 : (byte)0xD3);
                    buf.Add((byte)(0xC0 + sub * 8 + r));
                    return;
                }
                int cnt = (int)EvalExpr(s, syms, scope, org, pc, pass);
                if (cnt == 1) { buf.Add(w == 1 ? (byte)0xD0 : (byte)0xD1); buf.Add((byte)(0xC0 + sub * 8 + r)); }
                else { buf.Add(w == 1 ? (byte)0xC0 : (byte)0xC1); buf.Add((byte)(0xC0 + sub * 8 + r)); buf.Add((byte)cnt); }
                return;
            }

            if (opl == "movzx")
            {
                bool dst32 = R32.TryGetValue(d, out rd32);
                int dstReg = dst32 ? rd32 : R16[d];
                if (R8.TryGetValue(s, out rs8))
                {
                    if (dst32) buf.Add(0x66);
                    buf.Add(0x0F); buf.Add(0xB6); buf.Add((byte)(0xC0 + dstReg * 8 + rs8));
                    return;
                }
                if (R16.TryGetValue(s, out rs16))
                {
                    if (!dst32) throw new Exception("movzx r16, r16 invalid");
                    buf.Add(0x66); buf.Add(0x0F); buf.Add(0xB7); buf.Add((byte)(0xC0 + dstReg * 8 + rs16));
                    return;
                }
                if (sMem)
                {
                    if (ssz != 1 && ssz != 2) throw new Exception("movzx mem needs byte/word");
                    EmitPrefixes(buf, sea, dst32);
                    buf.Add(0x0F); buf.Add(ssz == 1 ? (byte)0xB6 : (byte)0xB7);
                    EmitModRm(buf, dstReg, sea);
                    return;
                }
                throw new Exception("Unsupported movzx");
            }

            if (opl == "mov")
            {
                if (d.Equals("eax", StringComparison.OrdinalIgnoreCase) && s.Equals("cr0", StringComparison.OrdinalIgnoreCase))
                { buf.Add(0x0F); buf.Add(0x20); buf.Add(0xC0); return; }
                if (d.Equals("cr0", StringComparison.OrdinalIgnoreCase) && s.Equals("eax", StringComparison.OrdinalIgnoreCase))
                { buf.Add(0x0F); buf.Add(0x22); buf.Add(0xC0); return; }

                if (SEG.TryGetValue(d, out segIdx))
                {
                    if (R16.TryGetValue(s, out rs16)) { buf.Add(0x8E); buf.Add((byte)(0xC0 + segIdx * 8 + rs16)); return; }
                    if (sMem) { EmitPrefixes(buf, sea, false); buf.Add(0x8E); EmitModRm(buf, segIdx, sea); return; }
                }
                if (SEG.TryGetValue(s, out segIdx))
                {
                    if (R16.TryGetValue(d, out rd16)) { buf.Add(0x8C); buf.Add((byte)(0xC0 + segIdx * 8 + rd16)); return; }
                    if (dMem) { EmitPrefixes(buf, dea, false); buf.Add(0x8C); EmitModRm(buf, segIdx, dea); return; }
                }

                if (R8.TryGetValue(d, out rd8))
                {
                    if (R8.TryGetValue(s, out rs8)) { buf.Add(0x88); buf.Add((byte)(0xC0 + rs8 * 8 + rd8)); return; }
                    if (sMem) { EmitPrefixes(buf, sea, false); buf.Add(0x8A); EmitModRm(buf, rd8, sea); return; }
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    buf.Add((byte)(0xB0 + rd8)); buf.Add((byte)(imm & 0xFF)); return;
                }
                if (R16.TryGetValue(d, out rd16))
                {
                    if (R16.TryGetValue(s, out rs16)) { buf.Add(0x89); buf.Add((byte)(0xC0 + rs16 * 8 + rd16)); return; }
                    if (sMem) { EmitPrefixes(buf, sea, false); buf.Add(0x8B); EmitModRm(buf, rd16, sea); return; }
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    buf.Add((byte)(0xB8 + rd16)); Emit16(buf, imm); return;
                }
                if (R32.TryGetValue(d, out rd32))
                {
                    if (R32.TryGetValue(s, out rs32)) { buf.Add(0x66); buf.Add(0x89); buf.Add((byte)(0xC0 + rs32 * 8 + rd32)); return; }
                    if (sMem) { EmitPrefixes(buf, sea, true); buf.Add(0x8B); EmitModRm(buf, rd32, sea); return; }
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    buf.Add(0x66); buf.Add((byte)(0xB8 + rd32)); Emit32(buf, imm); return;
                }
                if (dMem)
                {
                    if (R8.TryGetValue(s, out rs8)) { EmitPrefixes(buf, dea, false); buf.Add(0x88); EmitModRm(buf, rs8, dea); return; }
                    if (R16.TryGetValue(s, out rs16)) { EmitPrefixes(buf, dea, false); buf.Add(0x89); EmitModRm(buf, rs16, dea); return; }
                    if (R32.TryGetValue(s, out rs32)) { EmitPrefixes(buf, dea, true); buf.Add(0x89); EmitModRm(buf, rs32, dea); return; }
                    if (dsz == 0) throw new Exception("mov [mem], imm needs byte/word/dword");
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    EmitPrefixes(buf, dea, dsz == 4);
                    buf.Add(dsz == 1 ? (byte)0xC6 : (byte)0xC7);
                    EmitModRm(buf, 0, dea);
                    if (dsz == 1) buf.Add((byte)(imm & 0xFF));
                    else if (dsz == 2) Emit16(buf, imm);
                    else Emit32(buf, imm);
                    return;
                }
                throw new Exception("Unsupported mov");
            }

            if (opl == "test")
            {
                if (R8.TryGetValue(d, out rd8))
                {
                    if (R8.TryGetValue(s, out rs8)) { buf.Add(0x84); buf.Add((byte)(0xC0 + rs8 * 8 + rd8)); return; }
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    buf.Add(0xF6); buf.Add((byte)(0xC0 + rd8)); buf.Add((byte)(imm & 0xFF)); return;
                }
                if (R16.TryGetValue(d, out rd16))
                {
                    if (R16.TryGetValue(s, out rs16)) { buf.Add(0x85); buf.Add((byte)(0xC0 + rs16 * 8 + rd16)); return; }
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    buf.Add(0xF7); buf.Add((byte)(0xC0 + rd16)); Emit16(buf, imm); return;
                }
                if (R32.TryGetValue(d, out rd32))
                {
                    if (R32.TryGetValue(s, out rs32)) { buf.Add(0x66); buf.Add(0x85); buf.Add((byte)(0xC0 + rs32 * 8 + rd32)); return; }
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    buf.Add(0x66); buf.Add(0xF7); buf.Add((byte)(0xC0 + rd32)); Emit32(buf, imm); return;
                }
                if (dMem)
                {
                    if (dsz == 0) throw new Exception("test [mem], imm needs byte/word/dword");
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    EmitPrefixes(buf, dea, dsz == 4);
                    buf.Add(dsz == 1 ? (byte)0xF6 : (byte)0xF7);
                    EmitModRm(buf, 0, dea);
                    if (dsz == 1) buf.Add((byte)(imm & 0xFF));
                    else if (dsz == 2) Emit16(buf, imm);
                    else Emit32(buf, imm);
                    return;
                }
                throw new Exception("Unsupported test");
            }

            int aluCode;
            if (ALU.TryGetValue(opl, out aluCode))
            {
                if (R8.TryGetValue(d, out rd8))
                {
                    if (R8.TryGetValue(s, out rs8)) { buf.Add((byte)(aluCode * 8)); buf.Add((byte)(0xC0 + rs8 * 8 + rd8)); return; }
                    if (sMem) { EmitPrefixes(buf, sea, false); buf.Add((byte)(aluCode * 8 + 2)); EmitModRm(buf, rd8, sea); return; }
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    buf.Add(0x80); buf.Add((byte)(0xC0 + aluCode * 8 + rd8)); buf.Add((byte)(imm & 0xFF)); return;
                }
                if (R16.TryGetValue(d, out rd16))
                {
                    if (R16.TryGetValue(s, out rs16)) { buf.Add((byte)(aluCode * 8 + 1)); buf.Add((byte)(0xC0 + rs16 * 8 + rd16)); return; }
                    if (sMem) { EmitPrefixes(buf, sea, false); buf.Add((byte)(aluCode * 8 + 3)); EmitModRm(buf, rd16, sea); return; }
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    bool can8 = IsConstExpr(s, syms, scope) && imm >= -128 && imm <= 127;
                    if (can8) { buf.Add(0x83); buf.Add((byte)(0xC0 + aluCode * 8 + rd16)); buf.Add((byte)(imm & 0xFF)); }
                    else { buf.Add(0x81); buf.Add((byte)(0xC0 + aluCode * 8 + rd16)); Emit16(buf, imm); }
                    return;
                }
                if (R32.TryGetValue(d, out rd32))
                {
                    if (R32.TryGetValue(s, out rs32)) { buf.Add(0x66); buf.Add((byte)(aluCode * 8 + 1)); buf.Add((byte)(0xC0 + rs32 * 8 + rd32)); return; }
                    if (sMem) { EmitPrefixes(buf, sea, true); buf.Add((byte)(aluCode * 8 + 3)); EmitModRm(buf, rd32, sea); return; }
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    buf.Add(0x66);
                    bool can8 = IsConstExpr(s, syms, scope) && imm >= -128 && imm <= 127;
                    if (can8) { buf.Add(0x83); buf.Add((byte)(0xC0 + aluCode * 8 + rd32)); buf.Add((byte)(imm & 0xFF)); }
                    else { buf.Add(0x81); buf.Add((byte)(0xC0 + aluCode * 8 + rd32)); Emit32(buf, imm); }
                    return;
                }
                if (dMem)
                {
                    if (R8.TryGetValue(s, out rs8)) { EmitPrefixes(buf, dea, false); buf.Add((byte)(aluCode * 8)); EmitModRm(buf, rs8, dea); return; }
                    if (R16.TryGetValue(s, out rs16)) { EmitPrefixes(buf, dea, false); buf.Add((byte)(aluCode * 8 + 1)); EmitModRm(buf, rs16, dea); return; }
                    if (R32.TryGetValue(s, out rs32)) { EmitPrefixes(buf, dea, true); buf.Add((byte)(aluCode * 8 + 1)); EmitModRm(buf, rs32, dea); return; }
                    if (dsz == 0) throw new Exception(opl + " [mem], imm needs byte/word/dword");
                    long imm = EvalExpr(s, syms, scope, org, pc, pass);
                    EmitPrefixes(buf, dea, dsz == 4);
                    if (dsz == 1)
                    {
                        buf.Add(0x80); EmitModRm(buf, aluCode, dea); buf.Add((byte)(imm & 0xFF));
                    }
                    else
                    {
                        bool can8 = IsConstExpr(s, syms, scope) && imm >= -128 && imm <= 127;
                        buf.Add(can8 ? (byte)0x83 : (byte)0x81);
                        EmitModRm(buf, aluCode, dea);
                        if (can8) buf.Add((byte)(imm & 0xFF));
                        else if (dsz == 2) Emit16(buf, imm);
                        else Emit32(buf, imm);
                    }
                    return;
                }
            }

            throw new Exception("Unsupported instruction: " + opl + " " + rest);
        }

        static bool IsConstExpr(string s, Dictionary<string, int> syms, string scope)
        {
            foreach (Match m in Regex.Matches(s, @"[A-Za-z_.][A-Za-z0-9_]*"))
            {
                string t = m.Value;
                if (t.StartsWith("0x", StringComparison.OrdinalIgnoreCase)) continue;
                if (t.EndsWith("h", StringComparison.OrdinalIgnoreCase) && char.IsDigit(t[0])) continue;
                string sym = t.StartsWith(".") ? (scope + t) : t;
                if (!syms.ContainsKey(sym)) return false;
            }
            return true;
        }
    }

    public static class Fat12Builder
    {
        public class FileEntry
        {
            public string Name8;
            public string Ext3;
            public byte[] Data;
            public int FixedSecs;
        }

        public static byte[] BuildFloppy144(byte[] bootSec, List<FileEntry> files, out Dictionary<string, int> startLbas)
        {
            if (bootSec.Length != 512 || bootSec[510] != 0x55 || bootSec[511] != 0xAA)
                throw new Exception("Invalid 512-byte boot sector");

            byte[] img = new byte[2880 * 512];
            Array.Copy(bootSec, 0, img, 0, 512);

            byte[] fat = new byte[9 * 512];
            fat[0] = 0xF0; fat[1] = 0xFF; fat[2] = 0xFF;

            int rootOff = 19 * 512;
            int curCluster = 2;
            startLbas = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);

            // Root entry 0: Clean Volume Label "PB430_TUNE " (attr 0x08, 0 clusters)
            byte[] vlbl = Encoding.ASCII.GetBytes("PB430_TUNE ");
            Array.Copy(vlbl, 0, img, rootOff, 11);
            img[rootOff + 11] = 0x08;
            ushort vtime = (ushort)(12 << 11);
            ushort vdate = (ushort)(((2026 - 1980) << 9) | (11 << 5) | 28);
            img[rootOff + 22] = (byte)(vtime & 0xFF); img[rootOff + 23] = (byte)(vtime >> 8);
            img[rootOff + 24] = (byte)(vdate & 0xFF); img[rootOff + 25] = (byte)(vdate >> 8);

            for (int fIdx = 0; fIdx < files.Count; fIdx++)
            {
                var f = files[fIdx];
                int secs = (f.FixedSecs > 0) ? f.FixedSecs : Math.Max(1, (f.Data.Length + 511) / 512);
                int lba = 33 + (curCluster - 2);
                string fullName = f.Name8.Trim() + "." + f.Ext3.Trim();
                startLbas[fullName] = lba;

                Array.Copy(f.Data, 0, img, lba * 512, f.Data.Length);

                for (int s = 0; s < secs; s++)
                {
                    int c = curCluster + s;
                    int next = (s == secs - 1) ? 0xFFF : (c + 1);
                    SetFat12(fat, c, next);
                }

                int de = rootOff + (fIdx + 1) * 32;
                byte[] n8 = Encoding.ASCII.GetBytes(f.Name8.PadRight(8).Substring(0, 8));
                byte[] e3 = Encoding.ASCII.GetBytes(f.Ext3.PadRight(3).Substring(0, 3));
                Array.Copy(n8, 0, img, de, 8);
                Array.Copy(e3, 0, img, de + 8, 3);
                img[de + 11] = 0x20;
                ushort time = (ushort)(12 << 11);
                ushort date = (ushort)(((2026 - 1980) << 9) | (11 << 5) | 28);
                img[de + 22] = (byte)(time & 0xFF); img[de + 23] = (byte)(time >> 8);
                img[de + 24] = (byte)(date & 0xFF); img[de + 25] = (byte)(date >> 8);
                img[de + 26] = (byte)(curCluster & 0xFF); img[de + 27] = (byte)(curCluster >> 8);
                int sz = f.Data.Length;
                img[de + 28] = (byte)(sz & 0xFF); img[de + 29] = (byte)((sz >> 8) & 0xFF);
                img[de + 30] = (byte)((sz >> 16) & 0xFF); img[de + 31] = (byte)((sz >> 24) & 0xFF);

                curCluster += secs;
            }

            Array.Copy(fat, 0, img, 1 * 512, fat.Length);
            Array.Copy(fat, 0, img, 10 * 512, fat.Length);
            return img;
        }

        static void SetFat12(byte[] fat, int cluster, int val)
        {
            int off = cluster + (cluster / 2);
            if ((cluster & 1) == 0)
            {
                fat[off] = (byte)(val & 0xFF);
                fat[off + 1] = (byte)((fat[off + 1] & 0xF0) | ((val >> 8) & 0x0F));
            }
            else
            {
                fat[off] = (byte)((fat[off] & 0x0F) | ((val & 0x0F) << 4));
                fat[off + 1] = (byte)((val >> 4) & 0xFF);
            }
        }

        public static byte[] ReadFileFromFat12(byte[] img, string fileName)
        {
            int rootOff = 19 * 512;
            for (int i = 0; i < 224; i++)
            {
                int de = rootOff + i * 32;
                if (img[de] == 0) break;
                if (img[de] == 0xE5 || (img[de + 11] & 0x08) != 0) continue;
                string n = Encoding.ASCII.GetString(img, de, 8).Trim();
                string e = Encoding.ASCII.GetString(img, de + 8, 3).Trim();
                string full = e.Length > 0 ? (n + "." + e) : n;
                if (full.Equals(fileName, StringComparison.OrdinalIgnoreCase))
                {
                    int clus = img[de + 26] | (img[de + 27] << 8);
                    int size = img[de + 28] | (img[de + 29] << 8) | (img[de + 30] << 16) | (img[de + 31] << 24);
                    var ms = new MemoryStream(size);
                    int rem = size;
                    while (rem > 0 && clus >= 2 && clus < 0xFF8)
                    {
                        int lba = 33 + (clus - 2);
                        int take = Math.Min(512, rem);
                        ms.Write(img, lba * 512, take);
                        rem -= take;
                        int fOff = 512 + clus + (clus / 2);
                        if ((clus & 1) == 0) clus = img[fOff] | ((img[fOff + 1] & 0x0F) << 8);
                        else clus = (img[fOff] >> 4) | (img[fOff + 1] << 4);
                    }
                    return ms.ToArray();
                }
            }
            throw new Exception("File not found in FAT12 image: " + fileName);
        }
    }
}
'@

Add-Type -TypeDefinition $csCode -Language CSharp

$root = $PSScriptRoot
$bootRes = [Pb430Tools.Asm16]::AssembleFile((Join-Path $root 'boot.asm'))
if ($bootRes.Bytes.Length -ne 512) { throw "boot.bin length $($bootRes.Bytes.Length) != 512" }

function Convert-AsmByte([string]$Number) {
    if ($Number.EndsWith('h')) { return [Convert]::ToByte($Number.TrimEnd('h'), 16) }
    return [byte]$Number
}

$flagTable = @{}
$acctuneSource = Get-Content (Join-Path $root 'acctune.asm') -Raw
$flagSource = [regex]::Match($acctuneSource, '(?s)flag_tbl:(.*?)pend_tbl:').Groups[1].Value
foreach ($match in [regex]::Matches($flagSource, "db\s+\d+,\s*'([^']+)',\s*(\w+),\s*(\w+),\s*(\w+)")) {
    $flagTable[$match.Groups[1].Value] = @(2..4 | ForEach-Object { Convert-AsmByte $match.Groups[$_].Value })
}
$descriptions = [System.Collections.Generic.List[string]]::new()
$profileIndex = 0
$generated = foreach ($row in Get-Content (Join-Path $root 'autotune_profiles.txt')) {
    if (!$row -or $row.StartsWith('#')) { continue }
    $name, $options = $row -split '\|', 2
    if ($null -eq $options -or $name.Length -gt 22 -or $options.Length -gt 53 -or $name.Contains("'")) {
        throw "Invalid profile row: $row"
    }
    $masks = @(255,0) * 10
    $tokens = @('PW-') + @($options -split ' ' | Where-Object { $_ } | ForEach-Object {
        if ($_ -notmatch '^/[A-Z0-9+-]+$') { throw "Invalid profile option: $_" }
        $_.Substring(1)
    })
    foreach ($token in $tokens) {
        if (!$flagTable.ContainsKey($token) -or $token -in @('PW','PW+')) {
            throw "Unsupported profile flag: $token"
        }
        $slot, $keep, $bits = $flagTable[$token]
        $changes = switch ($slot) {
            0xFD { 3, 0xF8, $bits, 4, 0xFD, $keep }
            0xF6 { 5, 0, $keep, 6, 0xE0, $bits }
            default {
                if ($slot -ge 10) { throw "Unsupported profile flag: $token" }
                $slot, $keep, $bits
            }
        }
        for ($i = 0; $i -lt $changes.Count; $i += 3) {
            $offset = 2 * $changes[$i]
            $masks[$offset] = $masks[$offset] -band $changes[$i + 1]
            $masks[$offset + 1] = ($masks[$offset + 1] -band $changes[$i + 1]) -bor $changes[$i + 2]
        }
    }
    "db $($masks -join ',')"
    "dw prof_name_$profileIndex, prof_cmd_$profileIndex"
    $descriptions.Add("prof_name_$profileIndex db '$($name.PadRight(22))'")
    $descriptions.Add("prof_cmd_$profileIndex db '$options', 0")
    $profileIndex++
}
$acctuneBytes = [System.IO.File]::ReadAllBytes((Join-Path $root 'ACCTUNE.COM'))
$acctuneSum = 0L
foreach ($b in $acctuneBytes) { $acctuneSum = ($acctuneSum * 31 + $b) -band 4294967295L }
$generated += 'prof_table_end:', "ACCTUNE_SIZE equ $($acctuneBytes.Length)", "ACCTUNE_SUM equ $acctuneSum"
$generated += $descriptions.ToArray()
$autoRes = [Pb430Tools.Asm16]::AssembleFile((Join-Path $root 'autotune.asm'), [string[]]$generated)
$autoRawLen = $autoRes.Bytes.Length
$ptLen = $autoRes.Symbols['prof_table_end'] - $autoRes.Symbols['prof_table']

Write-Host "Assembled boot.bin ($($bootRes.Bytes.Length) B) and AUTOTUNE.COM ($autoRawLen B; prof_table=$ptLen B)"
if ($ptLen -ne (48 * 24)) { throw "Invalid profile table size: $ptLen bytes (expected 48 rows of 24 bytes)" }
if ((0x100 + $autoRawLen) -gt 0x4100) { throw "AUTOTUNE.COM ($autoRawLen B) overlaps PRISTINE_FAT0 at 0x4100!" }

$autoComPath = Join-Path $root 'AUTOTUNE.COM'
[System.IO.File]::WriteAllBytes($autoComPath, $autoRes.Bytes)

$autoImgBytes = New-Object byte[] (34 * 512)
[Array]::Copy($autoRes.Bytes, 0, $autoImgBytes, 0, $autoRes.Bytes.Length)

$staInitBytes  = New-Object byte[] 1024
$txtInitStr    = "PB430 / ACC2168GT Progressive Auto-Tuner - Boot disk to populate RESULTS.TXT.`r`n"
$txtInitBytes  = [System.Text.Encoding]::ASCII.GetBytes($txtInitStr.PadRight(12286, ' ') + "`r`n")
$logInitStr    = "[B00 -- R0] BOOTLOG.TXT pre-allocated - Boot disk to record verbose play-by-play.`r`n"
$logInitBytes  = [System.Text.Encoding]::ASCII.GetBytes($logInitStr.PadRight(16382, ' ') + "`r`n")
$batInit = "@ECHO OFF`r`nSET PB430WIN=`r`nECHO No completed, verified profile is available.`r`n"
$batInitBytes = [System.Text.Encoding]::ASCII.GetBytes($batInit.PadRight(512, [char]26))
$installer = @'
@ECHO OFF
SET PB430WIN=
CALL A:\TUNED.BAT /CHECK
IF NOT "%PB430WIN%"=="YES" GOTO NOWIN
SET PB430WIN=
COPY /Y A:\ACCTUNE.COM C:\ACCTUNE.COM
IF ERRORLEVEL 1 GOTO FAIL
COPY /Y A:\TUNED.BAT C:\TUNED.BAT
IF ERRORLEVEL 1 GOTO FAIL
ECHO Run C:\TUNED.BAT from clean real-mode DOS to try the winning profile.
GOTO END
:NOWIN
ECHO Run AUTOTUNE to completion before installing.
GOTO END
:FAIL
ECHO Install failed. Check C: and try again.
:END
'@ -replace "`r?`n", "`r`n"
$installerBytes = [System.Text.Encoding]::ASCII.GetBytes($installer + "`r`n")

$readmeFloppy = @"
PB430 / ACC2168GT L1-ONLY TUNING FLOPPY v2.0 (PB430_TUNE)
===================================================================
NOTE ON BOOTING: This disk uses a custom standalone FAT12 boot sector (LBA 0)
that loads AUTOTUNE.COM directly into Real Mode without needing MS-DOS system
files (IO.SYS / MSDOS.SYS / COMMAND.COM). Files on disk:
  - AUTOTUNE.COM : Standalone / real-mode DOS 48-profile L1-only sweep
  - AUTOTUNE.STA : 1,024-byte crash-recovery state file
  - RESULTS.TXT  : Ranked DRAM, VLB and ISA throughput and exact flags
  - BOOTLOG.TXT  : Chronological verbose event log across all boots & resets
  - TUNED.BAT    : Winning profile after all three rounds; initially inactive
  - INSTALL.BAT  : Copies the completed batch and ACCTUNE to C: from DOS
  - ACCTUNE.COM  : Manual CLI chipset / L1 / L2 / Cirrus VLB tuner
  - README.TXT   : This reference file

HOW TO USE ON THE PACKARD BELL PB430:
1. Remove external L2 SRAMs and enable CPU L1 in BIOS Setup.
2. Insert this floppy and power on. Watch the top-right ALIVE [|] HB:xxxxxxxx
   spinner + Row 5 Live HW register/pass/op bar + scrolling Verbose Activity Log:
   as long as the spinner & hex HB counter are moving, the machine is alive!
3. IF THE SYSTEM FREEZES: wait ~2s to confirm HB stopped, then press RESET!
   Before touching any register, AUTOTUNE already flushed the pending profile
   to AUTOTUNE.STA + RESULTS.TXT + BOOTLOG.TXT and waited 550 ms. On reboot it
   marks that profile LOCKED and continues.
4. Keys: [Space]=Pause  [S]=RESULTS.TXT  [L]=BOOTLOG.TXT  [K]=Skip  [R]=Retest All
   (From the Complete Screen, press [R] then [Y] anytime to wipe & retest all!)
5. After completion, boot clean DOS and run A:\INSTALL. Or run AUTOTUNE.COM
   from clean DOS with A: as the current drive to export directly to C:.
   The batch leaves posted writes off and never modifies AUTOEXEC.BAT.
   Test DOS and Windows 95 manually before using the profile at startup.
"@ -replace "`r?`n", "`r`n"
$readmeBytes = [System.Text.Encoding]::ASCII.GetBytes($readmeFloppy)

$entries = New-Object 'System.Collections.Generic.List[Pb430Tools.Fat12Builder+FileEntry]'
$entries.Add((New-Object Pb430Tools.Fat12Builder+FileEntry -Property @{ Name8='AUTOTUNE'; Ext3='COM'; Data=$autoImgBytes; FixedSecs=34 }))
$entries.Add((New-Object Pb430Tools.Fat12Builder+FileEntry -Property @{ Name8='AUTOTUNE'; Ext3='STA'; Data=$staInitBytes;  FixedSecs=2 }))
$entries.Add((New-Object Pb430Tools.Fat12Builder+FileEntry -Property @{ Name8='RESULTS';  Ext3='TXT'; Data=$txtInitBytes;  FixedSecs=24 }))
$entries.Add((New-Object Pb430Tools.Fat12Builder+FileEntry -Property @{ Name8='BOOTLOG';  Ext3='TXT'; Data=$logInitBytes;  FixedSecs=32 }))
$entries.Add((New-Object Pb430Tools.Fat12Builder+FileEntry -Property @{ Name8='TUNED';    Ext3='BAT'; Data=$batInitBytes;  FixedSecs=1 }))
$entries.Add((New-Object Pb430Tools.Fat12Builder+FileEntry -Property @{ Name8='INSTALL';  Ext3='BAT'; Data=$installerBytes; FixedSecs=1 }))
$entries.Add((New-Object Pb430Tools.Fat12Builder+FileEntry -Property @{ Name8='ACCTUNE';  Ext3='COM'; Data=$acctuneBytes;  FixedSecs=0 }))
$entries.Add((New-Object Pb430Tools.Fat12Builder+FileEntry -Property @{ Name8='README';   Ext3='TXT'; Data=$readmeBytes;   FixedSecs=0 }))

$lbaMap = $null
$pristineImg = [Pb430Tools.Fat12Builder]::BuildFloppy144($bootRes.Bytes, $entries, [ref]$lbaMap)
Write-Host ("FAT12 LBA Map: " + (($lbaMap.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '))
if ($lbaMap['AUTOTUNE.COM'] -ne 33 -or $lbaMap['AUTOTUNE.STA'] -ne 67 -or $lbaMap['RESULTS.TXT'] -ne 69 -or $lbaMap['BOOTLOG.TXT'] -ne 93 -or $lbaMap['TUNED.BAT'] -ne 125 -or $lbaMap['INSTALL.BAT'] -ne 126) {
    throw "FAT12 LBA mismatch for fixed-layout files"
}

# Stamp pristine FAT1 sector 0 (LBA 1) and Root Dir sector 0 (LBA 19) into LBA 65 & 66
# (loaded by boot.asm into 1000:4100h & 1000:4300h) so AUTOTUNE self-heals deleted files!
[Array]::Copy($pristineImg,  1 * 512, $pristineImg, 65 * 512, 512)
[Array]::Copy($pristineImg, 19 * 512, $pristineImg, 66 * 512, 512)

$imgPath = Join-Path $root 'AUTOTUNE.IMG'
[System.IO.File]::WriteAllBytes($imgPath, $pristineImg)
Write-Host "Wrote pristine $imgPath ($($pristineImg.Length) bytes)"
