# ============================================================================
# test_autotune.ps1 - Full Boot + Hardware Lockup + Reset-Loop Verifier
# ============================================================================
$ErrorActionPreference = 'Stop'

# First build fresh AUTOTUNE.COM + AUTOTUNE.IMG
& (Join-Path $PSScriptRoot 'build_autotune.ps1')

$simCs = @'
using System;
using System.Collections.Generic;
using System.Text;

namespace Pb430Sim
{
    public class LockupException : Exception
    {
        public string Reason;
        public LockupException(string r) : base(r) { Reason = r; }
    }

    public class PcMachine
    {
        public byte[] Ram = new byte[1024 * 1024]; // 1 MB physical address space
        public byte[] ShadowD000 = new byte[65536];
        public byte[] Disk;
        public byte[] AccRegs = new byte[256];
        public byte[] VgaSr = new byte[256];
        public byte AccIdx = 0, VgaIdx = 0, CmosIdx = 0;
        public bool NmiMasked = false;
        public uint Cr0 = 0x60000010; // Boot with Cache Disabled in BIOS Setup!

        // Simulated 128 KB L2 SRAM (32,768 dwords) + Tag
        public uint[] SramData = new uint[32768];
        public int[] SramTag = new int[32768];
        public bool[] SramDirty = new bool[32768];

        // CPU registers
        public uint[] R = new uint[8]; // EAX,ECX,EDX,EBX,ESP,EBP,ESI,EDI
        public ushort CS, DS, ES, SS, IP;
        public bool CF, ZF, SF, OF, IF, DF;
        public bool Halted;
        public uint[] HistPc = new uint[32];
        public int HistPos = 0;

        // Audit tracking for crash-safety laws
        public int DiskWrites = 0;
        public int LastStaWriteStep = -1;
        public bool StaVerifiedSinceWrite = false;
        public bool TxtVerifiedSinceWrite = false;
        public uint LastDiskWriteTick = 0;
        public bool ArmedForTuning = false;
        public int ResetsTriggered = 0;
        public HashSet<string> InjectedLocksDone = new HashSet<string>();
        public bool RetainCorruptArmed = false;

        public PcMachine(byte[] diskImg)
        {
            Disk = (byte[])diskImg.Clone();
            ColdBiosPostInit(true);
        }

        public void ColdBiosPostInit(bool powerOn)
        {
            if (powerOn)
            {
                // Power-on PB430 BIOS state with Cache: [ Disabled ] in F2 Setup
                AccRegs[0x00] = 0x20;
                AccRegs[0x01] = 0x93;
                AccRegs[0x02] = 0x39;
                AccRegs[0x04] = 0x54;
                AccRegs[0x05] = 0x18;
                AccRegs[0x06] = 0x33;
                AccRegs[0x07] = 0x18;
                AccRegs[0x09] = 0x03;
                AccRegs[0x0A] = 0x04;
                AccRegs[0x0B] = 0x05;
                AccRegs[0x12] = 0x00;
                AccRegs[0x18] = 0x20;
                AccRegs[0x19] = 0x00;
                AccRegs[0x1A] = 0x24;
                AccRegs[0x1B] = 0x10;
                AccRegs[0x1C] = 0x82;
                AccRegs[0x1D] = 0x00;
                AccRegs[0x1E] = 0x00;
                VgaSr[0x06] = 0x12;
                VgaSr[0x16] = 0xD8;
                VgaSr[0x1F] = 0x1C;
                for (int i = 0; i < ShadowD000.Length; i++) ShadowD000[i] = (byte)((i * 19 + 0x3C) & 0xFF);
                for (int i = 0; i < 32768; i++) { SramData[i] = 0xFFFFFFFFu; SramTag[i] = -1; SramDirty[i] = false; }
            }
            // Note: On physical RESET button, we intentionally DO NOT clear AccRegs[]
            // so we prove AUTOTUNE scrubs dirty L2/chipset regs BEFORE floppy I/O!
            AccRegs[0x04] = 0x54; // BIOS Setup Cache: [ Disabled ] always boots L2 OFF
            Cr0 = 0x60000010;
            Array.Clear(R, 0, 8);
            CS = 0x0000; DS = 0x0000; ES = 0x0000; SS = 0x0000;
            IP = 0x7C00; R[4] = 0x7C00;
            R[2] = 0x0000; // DL = boot drive 00h
            IF = true; DF = false; CF = false; ZF = false; SF = false; OF = false;
            Halted = false;
            ArmedForTuning = false;

            // Load boot sector LBA 0 -> 0000:7C00
            Array.Copy(Disk, 0, Ram, 0x7C00, 512);
            // BDA conventional memory = 640 KB (0280h) at 0040:0013
            Ram[0x413] = 0x80; Ram[0x414] = 0x02;
        }

        uint GetBdaTicks()
        {
            return BusRead32(0x46C);
        }
        void SetBdaTicks(uint t)
        {
            BusWrite32(0x46C, t);
        }

        // Simulate realistic PB430 speed multiplier so benchmark ranks profiles realistically!
        double SpeedFactor()
        {
            double f = 1.0;
            bool l2 = (AccRegs[0x04] & 0x01) != 0;
            if (l2)
            {
                bool cw1 = (AccRegs[0x04] & 0x20) != 0;
                bool b16 = (AccRegs[0x04] & 0x10) != 0;
                bool cb  = (AccRegs[0x04] & 0x08) != 0;
                bool wb  = (AccRegs[0x1E] & 0x20) != 0;
                f *= cw1 ? 1.26 : 1.38;
                if (b16) f *= 1.08;
                if (cb)  f *= 1.04;
                if (wb)  f *= 1.07;
            }
            if ((AccRegs[0x04] & 0x80) != 0) f *= 1.06; // /PW
            if ((AccRegs[0x04] & 0x40) != 0) f *= 1.015; // /W0+
            int rf = AccRegs[0x05] & 0x03;
            if (rf == 1) f *= 1.015; else if (rf == 2) f *= 1.025; else if (rf == 3) f *= 1.03;
            if ((AccRegs[0x18] & 0x02) != 0) f *= 1.01; // /BR
            if ((AccRegs[0x18] & 0x01) != 0) f *= 1.005; // /AT-
            if ((AccRegs[0x0B] & 0x10) == 0) f *= 1.01; // 0T PC
            int mclk = VgaSr[0x1F] & 0x3F;
            if (mclk > 0x1C) f *= (1.0 + (mclk - 0x1C) * 0.004);
            if ((VgaSr[0x16] & 0x80) == 0) f *= 1.005; // /VIO
            return f;
        }

        bool IsStockSafe()
        {
            return (AccRegs[0x01] == 0x93) &&
                   (AccRegs[0x04] == 0x54) &&
                   ((AccRegs[0x05] & 0x13) == 0x10) &&
                   (AccRegs[0x06] == 0x33) &&
                   (AccRegs[0x0B] == 0x05) &&
                   ((AccRegs[0x1A] & 0x18) == 0x00) &&
                   ((VgaSr[0x1F] & 0x3F) == 0x1C);
        }

        void CheckTuningArmInvariant(string desc)
        {
            if (!ArmedForTuning)
            {
                if (!StaVerifiedSinceWrite || !TxtVerifiedSinceWrite)
                    throw new Exception("SAFETY VIOLATION: Modified " + desc + " before STA+TXT write+verify!");
                uint elapsed = GetBdaTicks() - LastDiskWriteTick;
                if (elapsed < 10)
                    throw new Exception("SAFETY VIOLATION: Modified " + desc + " after only " + elapsed + " ticks (<10 settle ticks)!");
                if (Disk[67 * 512 + 0x0A] != 1)
                    throw new Exception("SAFETY VIOLATION: Modified " + desc + " with Disk STA IN_FLIGHT != 1!");
                ArmedForTuning = true;
            }
        }

        byte ReadPhys8(int phys, bool isCodeFetch, bool isStack)
        {
            if (phys >= 0xD0000 && phys < 0xE0000)
            {
                if ((AccRegs[0x02] & 0x04) == 0) return 0xFF;
                return ShadowD000[phys - 0xD0000];
            }
            if ((AccRegs[0x04] & 0x01) != 0)
            {
                int m1a = AccRegs[0x1A] & 0x18;
                if (m1a != 0 && (isCodeFetch || isStack) && phys < 0xA0000)
                    throw new Exception(string.Format("HAZARD: DRAM {0} at 0x{1:X5} while L2 1Ah=0x{2:X2}!", isCodeFetch ? "code fetch" : "stack access", phys, AccRegs[0x1A]));
                if (m1a == 0x10 && isStack)
                    throw new Exception("HAZARD: Stack access while EKH=1!");
                if (phys < 0x80000)
                {
                    uint dw = BusRead32(phys & ~3);
                    int sh = (phys & 3) * 8;
                    return (byte)((dw >> sh) & 0xFF);
                }
            }
            return Ram[phys];
        }

        void WritePhys8(int phys, byte val, bool isStack)
        {
            if (phys >= 0xD0000 && phys < 0xE0000)
            {
                if ((AccRegs[0x02] & 0x04) != 0 && (AccRegs[0x02] & 0x20) == 0)
                    ShadowD000[phys - 0xD0000] = val;
                return;
            }
            if ((AccRegs[0x04] & 0x01) != 0)
            {
                int m1a = AccRegs[0x1A] & 0x18;
                if (m1a == 0x10 && isStack)
                    throw new Exception("HAZARD: Stack push while EKH=1!");
                if (phys < 0x80000)
                {
                    int aligned = phys & ~3;
                    int sh = (phys & 3) * 8;
                    uint cur = (m1a == 0x08) ? RawDram32(aligned) : BusRead32(aligned);
                    uint nv = (cur & ~(0xFFu << sh)) | ((uint)val << sh);
                    BusWrite32(aligned, nv);
                    return;
                }
            }
            Ram[phys] = val;
        }

        uint RawDram32(int p) { return (uint)(Ram[p] | (Ram[p+1]<<8) | (Ram[p+2]<<16) | (Ram[p+3]<<24)); }
        void SetRawDram32(int p, uint v)
        {
            Ram[p] = (byte)v; Ram[p+1] = (byte)(v>>8); Ram[p+2] = (byte)(v>>16); Ram[p+3] = (byte)(v>>24);
        }

        uint BusRead32(int phys)
        {
            uint dram = RawDram32(phys);
            if ((AccRegs[0x04] & 0x01) == 0 || phys >= 0x80000) return dram;

            int m1a = AccRegs[0x1A] & 0x18;
            int idx = (phys & 0x1FFFC) >> 2;
            int tag = (phys >> 17) & 0x7F;
            uint wsFault = ((AccRegs[0x04] & 0x20) == 0) ? 0x00010000u : 0u;

            if (m1a == 0x10) return SramData[idx] ^ wsFault;

            bool b16 = (AccRegs[0x04] & 0x10) != 0;
            bool is128BitLine = (AccRegs[0x04] & 0x06) == 0x06; // TRUE 128-bit line: b2=1, b1=1 (04h=37h/27h/17h/3Fh)!
            int line = b16 ? (idx & ~3) : idx;

            if (m1a == 0x08)
            {
                if (SramDirty[line] && SramTag[line] >= 0)
                {
                    int wbBase = (SramTag[line] << 17) | (line << 2);
                    int cnt = b16 ? 4 : 1;
                    for (int w = 0; w < cnt; w++) SetRawDram32(wbBase + (w << 2), SramData[line + w]);
                    SramDirty[line] = false;
                    dram = RawDram32(phys);
                }
                SramTag[line] = tag;
                SramData[idx] = dram;
                SramDirty[line] = false;
                return dram;
            }

            if (SramTag[line] == tag) return SramData[idx] ^ wsFault;

            if (!is128BitLine)
            {
                SramData[idx] = dram;
                return SramData[idx] ^ wsFault;
            }

            if (SramDirty[line] && SramTag[line] >= 0)
            {
                int wbBase = (SramTag[line] << 17) | (line << 2);
                int cnt = b16 ? 4 : 1;
                for (int w = 0; w < cnt; w++) SetRawDram32(wbBase + (w << 2), SramData[line + w]);
                SramDirty[line] = false;
                dram = RawDram32(phys);
            }
            SramTag[line] = tag;
            SramDirty[line] = false;
            if (b16)
            {
                int pBase = phys & ~0xF;
                for (int w = 0; w < 4; w++) SramData[line + w] = RawDram32(pBase + (w << 2));
            }
            else SramData[idx] = dram;

            return SramData[idx] ^ wsFault;
        }

        void BusWrite32(int phys, uint val)
        {
            if ((AccRegs[0x04] & 0x01) == 0 || phys >= 0x80000) { SetRawDram32(phys, val); return; }
            int m1a = AccRegs[0x1A] & 0x18;
            int idx = (phys & 0x1FFFC) >> 2;
            int tag = (phys >> 17) & 0x7F;
            if (m1a == 0x10) { SramData[idx] = val; return; }
            bool b16 = (AccRegs[0x04] & 0x10) != 0;
            int line = b16 ? (idx & ~3) : idx;
            bool wb = (AccRegs[0x1E] & 0x20) != 0;
            if (!wb) SetRawDram32(phys, val);
            if (SramTag[line] == tag)
            {
                SramData[idx] = val;
                if (wb) SramDirty[line] = true;
            }
            else if (wb) SetRawDram32(phys, val);
        }

        byte Fetch8()
        {
            int phys = (CS << 4) + IP;
            IP = (ushort)((IP + 1) & 0xFFFF);
            return ReadPhys8(phys, true, false);
        }
        ushort Fetch16() { int lo = Fetch8(); int hi = Fetch8(); return (ushort)(lo | (hi << 8)); }
        uint Fetch32() { uint lo = Fetch16(); uint hi = Fetch16(); return lo | (hi << 16); }

        ushort SegVal(int s) { return s == 0 ? ES : s == 1 ? CS : s == 2 ? SS : DS; }
        void SetSeg(int s, ushort v) { if (s == 0) ES = v; else if (s == 1) CS = v; else if (s == 2) SS = v; else DS = v; }

        byte GetR8(int r) { int b = r & 3; return (r < 4) ? (byte)(R[b] & 0xFF) : (byte)((R[b] >> 8) & 0xFF); }
        void SetR8(int r, byte v)
        {
            int b = r & 3;
            if (r < 4) R[b] = (R[b] & 0xFFFFFF00u) | v;
            else R[b] = (R[b] & 0xFFFF00FFu) | ((uint)v << 8);
        }
        ushort GetR16(int r) { return (ushort)(R[r] & 0xFFFF); }
        void SetR16(int r, ushort v) { R[r] = (R[r] & 0xFFFF0000u) | v; }

        void Push16(ushort v)
        {
            ushort sp = (ushort)((GetR16(4) - 2) & 0xFFFF);
            SetR16(4, sp);
            int p = (SS << 4) + sp;
            WritePhys8(p, (byte)(v & 0xFF), true);
            WritePhys8(p + 1, (byte)(v >> 8), true);
        }
        ushort Pop16()
        {
            ushort sp = GetR16(4);
            SetR16(4, (ushort)((sp + 2) & 0xFFFF));
            int p = (SS << 4) + sp;
            return (ushort)(ReadPhys8(p, false, true) | (ReadPhys8(p + 1, false, true) << 8));
        }
        void Push32(uint v) { Push16((ushort)(v >> 16)); Push16((ushort)(v & 0xFFFF)); }
        uint Pop32() { uint lo = Pop16(); uint hi = Pop16(); return lo | (hi << 16); }

        ushort ReadM16(ushort seg, ushort off)
        {
            int p0 = (seg << 4) + off;
            int p1 = (seg << 4) + ((off + 1) & 0xFFFF);
            return (ushort)(ReadPhys8(p0, false, false) | (ReadPhys8(p1, false, false) << 8));
        }
        uint ReadM32(ushort seg, ushort off)
        {
            int p = (seg << 4) + off;
            if ((p & 3) == 0 && p < 0x80000) return BusRead32(p);
            return (uint)(ReadM16(seg, off) | ((uint)ReadM16(seg, (ushort)(off + 2)) << 16));
        }
        void WriteM16(ushort seg, ushort off, ushort v)
        {
            WritePhys8((seg << 4) + off, (byte)(v & 0xFF), false);
            WritePhys8((seg << 4) + ((off + 1) & 0xFFFF), (byte)(v >> 8), false);
        }
        void WriteM32(ushort seg, ushort off, uint v)
        {
            int p = (seg << 4) + off;
            if ((p & 3) == 0 && p < 0x80000) { BusWrite32(p, v); return; }
            WriteM16(seg, off, (ushort)(v & 0xFFFF));
            WriteM16(seg, (ushort)(off + 2), (ushort)(v >> 16));
        }

        void DecodeEA(byte modrm, int segOvr, out ushort seg, out ushort off)
        {
            int mod = (modrm >> 6) & 3;
            int rm = modrm & 7;
            bool defSs = false;
            int baseOff = 0;
            if (mod == 0 && rm == 6) baseOff = Fetch16();
            else
            {
                switch (rm)
                {
                    case 0: baseOff = GetR16(3) + GetR16(6); break;
                    case 1: baseOff = GetR16(3) + GetR16(7); break;
                    case 2: baseOff = GetR16(5) + GetR16(6); defSs = true; break;
                    case 3: baseOff = GetR16(5) + GetR16(7); defSs = true; break;
                    case 4: baseOff = GetR16(6); break;
                    case 5: baseOff = GetR16(7); break;
                    case 6: baseOff = GetR16(5); defSs = true; break;
                    case 7: baseOff = GetR16(3); break;
                }
                if (mod == 1) baseOff += (sbyte)Fetch8();
                else if (mod == 2) baseOff += (short)Fetch16();
            }
            off = (ushort)(baseOff & 0xFFFF);
            seg = (segOvr >= 0) ? SegVal(segOvr) : (defSs ? SS : DS);
        }

        uint AluOp(int op, uint a, uint b, int bits)
        {
            ulong mask = (bits == 8) ? 0xFFUL : (bits == 16 ? 0xFFFFUL : 0xFFFFFFFFUL);
            ulong sign = (bits == 8) ? 0x80UL : (bits == 16 ? 0x8000UL : 0x80000000UL);
            ulong ua = a & mask, ub = b & mask, res = 0;
            switch (op)
            {
                case 0: res = ua + ub; CF = res > mask; OF = ((~(ua ^ ub) & (ua ^ res)) & sign) != 0; break;
                case 1: res = ua | ub; CF = false; OF = false; break;
                case 4: res = ua & ub; CF = false; OF = false; break;
                case 5:
                case 7: res = (ua - ub) & mask; CF = ua < ub; OF = (((ua ^ ub) & (ua ^ res)) & sign) != 0; break;
                case 6: res = ua ^ ub; CF = false; OF = false; break;
                default: throw new Exception("ALU op " + op);
            }
            res &= mask;
            ZF = (res == 0);
            SF = (res & sign) != 0;
            return (uint)res;
        }

        bool EvalCc(int cc)
        {
            switch (cc)
            {
                case 2: return CF;
                case 3: return !CF;
                case 4: return ZF;
                case 5: return !ZF;
                case 6: return CF || ZF;
                case 7: return !CF && !ZF;
                case 8: return SF;
                case 9: return !SF;
                case 12: return SF != OF;
                case 13: return SF == OF;
                case 14: return ZF || (SF != OF);
                case 15: return !ZF && (SF == OF);
                default: throw new Exception("CC " + cc);
            }
        }

        public void RunUntilDoneOrLock(long maxSteps, Queue<ushort> keyQueue)
        {
            double tickAccum = 0;
            for (long step = 0; step < maxSteps; step++)
            {
                if (Halted) return;
                HistPc[HistPos & 31] = ((uint)CS << 16) | IP;
                HistPos++;

                // Advance BDA tick [0040:006Ch] inversely with simulated hardware speed
                // so faster settings complete MORE 4 KB blocks per BIOS tick!
                if (IF)
                {
                    // Use fast ticks during idle wait loops, realistic 486/5x86 CPI during memory benchmarks
                    bool inBenchLoop = (CS == 0x1000 && DS >= 0x2000);
                    double baseCpt = inBenchLoop ? 120000.0 : 2200.0;
                    tickAccum += 1.0 / (baseCpt * SpeedFactor());
                    if (tickAccum >= 1.0)
                    {
                        uint addT = (uint)tickAccum;
                        tickAccum -= addT;
                        SetBdaTicks(GetBdaTicks() + addT);

                        // Fault injection: if /R16 slow refresh (05h b1:0 == 3) is held >= 8 ticks (Round 2!),
                        // flip 1 bit in DRAM 0x30100 to simulate capacitor charge-leak drop!
                        if ((AccRegs[0x05] & 0x03) == 3 && !RetainCorruptArmed && Disk[64 * 512 + 0x08] >= 2)
                        {
                            RetainCorruptArmed = true;
                        }
                        if (RetainCorruptArmed && (AccRegs[0x05] & 0x03) == 3 && Disk[64 * 512 + 0x08] >= 2)
                        {
                            Ram[0x38000] ^= 0x01;
                            RetainCorruptArmed = false;
                        }
                    }
                }

                if (CS == 0x1000 && ArmedForTuning && (AccRegs[0x04] & 0x09) == 0x09)
                {
                    // Simulate hard lockup when 486 Cache Burst (04h b3=1, e.g. #45 04=3Bh) is enabled, matching real PB430!
                    throw new LockupException("Simulated 04h b3=1 (486 CB+) bus lockup");
                }

                if (Disk[67 * 512 + 0x08] == 4 && Disk[67 * 512 + 0x0A] == 0 && IsStockSafe())
                {
                    // Queue 'Q' so summary_viewer exits cleanly to halt_spin!
                    if (keyQueue.Count == 0) keyQueue.Enqueue(0x1051); // 'Q'
                }

                int segOvr = -1;
                bool op32 = false, rep = false;
                byte op;
                while (true)
                {
                    op = Fetch8();
                    if (op == 0x26) segOvr = 0;
                    else if (op == 0x2E) segOvr = 1;
                    else if (op == 0x36) segOvr = 2;
                    else if (op == 0x3E) segOvr = 3;
                    else if (op == 0x66) op32 = true;
                    else if (op == 0xF3) rep = true;
                    else break;
                }

                if (rep)
                {
                    ushort cx = GetR16(1);
                    int dir = DF ? -1 : 1;
                    if (op == 0xA4) // rep movsb
                    {
                        ushort srcSeg = (segOvr >= 0) ? SegVal(segOvr) : DS;
                        while (cx > 0)
                        {
                            ushort si = GetR16(6), di = GetR16(7);
                            byte b = ReadPhys8((srcSeg << 4) + si, false, false);
                            WritePhys8((ES << 4) + di, b, false);
                            SetR16(6, (ushort)(si + dir)); SetR16(7, (ushort)(di + dir));
                            cx--;
                        }
                        SetR16(1, 0); continue;
                    }
                    if (op == 0xA6) // repe cmpsb
                    {
                        ushort srcSeg = (segOvr >= 0) ? SegVal(segOvr) : DS;
                        while (cx > 0)
                        {
                            ushort si = GetR16(6), di = GetR16(7);
                            byte b1 = ReadPhys8((srcSeg << 4) + si, false, false);
                            byte b2 = ReadPhys8((ES << 4) + di, false, false);
                            AluOp(7, b1, b2, 8);
                            SetR16(6, (ushort)(si + dir)); SetR16(7, (ushort)(di + dir));
                            cx--;
                            if (!ZF) break;
                        }
                        SetR16(1, cx); continue;
                    }
                    if (op == 0xAA) // rep stosb
                    {
                        byte al = GetR8(0);
                        while (cx > 0)
                        {
                            ushort di = GetR16(7);
                            WritePhys8((ES << 4) + di, al, false);
                            SetR16(7, (ushort)(di + dir)); cx--;
                        }
                        SetR16(1, 0); continue;
                    }
                    if (op == 0xAB && !op32) // rep stosw
                    {
                        ushort ax = GetR16(0);
                        while (cx > 0)
                        {
                            ushort di = GetR16(7);
                            WriteM16(ES, di, ax);
                            SetR16(7, (ushort)(di + dir * 2)); cx--;
                        }
                        SetR16(1, 0); continue;
                    }
                    if (op == 0xAD && op32) // rep lodsd
                    {
                        while (cx > 0)
                        {
                            ushort si = GetR16(6);
                            R[0] = ReadM32(DS, si);
                            SetR16(6, (ushort)(si + dir * 4)); cx--;
                        }
                        SetR16(1, 0); continue;
                    }
                    throw new Exception(string.Format("Unsupported REP op 0x{0:X2}", op));
                }

                if (op >= 0x50 && op <= 0x57) { if (op32) Push32(R[op - 0x50]); else Push16(GetR16(op - 0x50)); continue; }
                if (op >= 0x58 && op <= 0x5F) { if (op32) R[op - 0x58] = Pop32(); else SetR16(op - 0x58, Pop16()); continue; }
                if (op >= 0x40 && op <= 0x47)
                {
                    int r = op - 0x40; bool oldCf = CF;
                    if (op32) R[r] = AluOp(0, R[r], 1, 32); else SetR16(r, (ushort)AluOp(0, GetR16(r), 1, 16));
                    CF = oldCf; continue;
                }
                if (op >= 0x48 && op <= 0x4F)
                {
                    int r = op - 0x48; bool oldCf = CF;
                    if (op32) R[r] = AluOp(5, R[r], 1, 32); else SetR16(r, (ushort)AluOp(5, GetR16(r), 1, 16));
                    CF = oldCf; continue;
                }
                if (op >= 0xB0 && op <= 0xB7) { SetR8(op - 0xB0, Fetch8()); continue; }
                if (op >= 0xB8 && op <= 0xBF) { if (op32) R[op - 0xB8] = Fetch32(); else SetR16(op - 0xB8, Fetch16()); continue; }
                if (op >= 0x70 && op <= 0x7F) { sbyte d = (sbyte)Fetch8(); if (EvalCc(op - 0x70)) IP = (ushort)(IP + d); continue; }

                // Standard ALU reg/mem opcodes 00..3D
                if ((op & 0xC0) == 0x00 && (op & 7) <= 5)
                {
                    int alu = (op >> 3) & 7;
                    int sub = op & 7;
                    if (sub == 4) { byte res = (byte)AluOp(alu, GetR8(0), Fetch8(), 8); if (alu != 7) SetR8(0, res); continue; }
                    if (sub == 5)
                    {
                        if (op32) { uint res = AluOp(alu, R[0], Fetch32(), 32); if (alu != 7) R[0] = res; }
                        else { ushort res = (ushort)AluOp(alu, GetR16(0), Fetch16(), 16); if (alu != 7) SetR16(0, res); }
                        continue;
                    }
                    byte m = Fetch8(); int reg = (m >> 3) & 7;
                    if ((m >> 6) == 3)
                    {
                        int rm = m & 7;
                        if ((sub & 1) == 0)
                        {
                            byte a = (sub == 0) ? GetR8(rm) : GetR8(reg);
                            byte b = (sub == 0) ? GetR8(reg) : GetR8(rm);
                            byte rs = (byte)AluOp(alu, a, b, 8);
                            if (alu != 7) SetR8(sub == 0 ? rm : reg, rs);
                        }
                        else if (op32)
                        {
                            uint a = (sub == 1) ? R[rm] : R[reg];
                            uint b = (sub == 1) ? R[reg] : R[rm];
                            uint rs = AluOp(alu, a, b, 32);
                            if (alu != 7) R[sub == 1 ? rm : reg] = rs;
                        }
                        else
                        {
                            ushort a = (sub == 1) ? GetR16(rm) : GetR16(reg);
                            ushort b = (sub == 1) ? GetR16(reg) : GetR16(rm);
                            ushort rs = (ushort)AluOp(alu, a, b, 16);
                            if (alu != 7) SetR16(sub == 1 ? rm : reg, rs);
                        }
                    }
                    else
                    {
                        ushort seg, off; DecodeEA(m, segOvr, out seg, out off);
                        if (sub == 0) { byte mv = ReadPhys8((seg<<4)+off, false, false); byte rs = (byte)AluOp(alu, mv, GetR8(reg), 8); if (alu != 7) WritePhys8((seg<<4)+off, rs, false); }
                        else if (sub == 2) { byte mv = ReadPhys8((seg<<4)+off, false, false); byte rs = (byte)AluOp(alu, GetR8(reg), mv, 8); if (alu != 7) SetR8(reg, rs); }
                        else if (sub == 1)
                        {
                            if (op32) { uint mv = ReadM32(seg, off); uint rs = AluOp(alu, mv, R[reg], 32); if (alu != 7) WriteM32(seg, off, rs); }
                            else { ushort mv = ReadM16(seg, off); ushort rs = (ushort)AluOp(alu, mv, GetR16(reg), 16); if (alu != 7) WriteM16(seg, off, rs); }
                        }
                        else
                        {
                            if (op32) { uint mv = ReadM32(seg, off); uint rs = AluOp(alu, R[reg], mv, 32); if (alu != 7) R[reg] = rs; }
                            else { ushort mv = ReadM16(seg, off); ushort rs = (ushort)AluOp(alu, GetR16(reg), mv, 16); if (alu != 7) SetR16(reg, rs); }
                        }
                    }
                    continue;
                }

                switch (op)
                {
                    case 0x06: Push16(ES); break;
                    case 0x07: ES = Pop16(); break;
                    case 0x0E: Push16(CS); break;
                    case 0x16: Push16(SS); break;
                    case 0x17: SS = Pop16(); break;
                    case 0x1E: Push16(DS); break;
                    case 0x1F: DS = Pop16(); break;
                    case 0x60: // pusha
                    {
                        ushort sp = GetR16(4);
                        Push16(GetR16(0)); Push16(GetR16(1)); Push16(GetR16(2)); Push16(GetR16(3));
                        Push16(sp); Push16(GetR16(5)); Push16(GetR16(6)); Push16(GetR16(7));
                        break;
                    }
                    case 0x61: // popa
                    {
                        SetR16(7, Pop16()); SetR16(6, Pop16()); SetR16(5, Pop16()); Pop16();
                        SetR16(3, Pop16()); SetR16(2, Pop16()); SetR16(1, Pop16()); SetR16(0, Pop16());
                        break;
                    }
                    case 0x9C: Push16((ushort)((CF ? 1 : 0) | (ZF ? 0x40 : 0) | (SF ? 0x80 : 0) | (IF ? 0x200 : 0) | (DF ? 0x400 : 0) | (OF ? 0x800 : 0))); break;
                    case 0x9D:
                    {
                        ushort fl = Pop16();
                        CF = (fl & 1) != 0; ZF = (fl & 0x40) != 0; SF = (fl & 0x80) != 0;
                        IF = (fl & 0x200) != 0; DF = (fl & 0x400) != 0; OF = (fl & 0x800) != 0;
                        break;
                    }
                    case 0x90: break;
                    case 0xF8: CF = false; break;
                    case 0xF9: CF = true; break;
                    case 0xFA: IF = false; break;
                    case 0xFB: IF = true; break;
                    case 0xFC: DF = false; break;
                    case 0xF4: Halted = true; break;
                    case 0xAA: WritePhys8((ES << 4) + GetR16(7), GetR8(0), false); SetR16(7, (ushort)(GetR16(7) + (DF ? -1 : 1))); break;
                    case 0xAB: WriteM16(ES, GetR16(7), GetR16(0)); SetR16(7, (ushort)(GetR16(7) + (DF ? -2 : 2))); break;
                    case 0xAC:
                    {
                        ushort s = (segOvr >= 0) ? SegVal(segOvr) : DS;
                        SetR8(0, ReadPhys8((s << 4) + GetR16(6), false, false));
                        SetR16(6, (ushort)(GetR16(6) + (DF ? -1 : 1))); break;
                    }
                    case 0xAD:
                    {
                        ushort s = (segOvr >= 0) ? SegVal(segOvr) : DS;
                        SetR16(0, ReadM16(s, GetR16(6)));
                        SetR16(6, (ushort)(GetR16(6) + (DF ? -2 : 2))); break;
                    }
                    case 0xC3: IP = Pop16(); break;
                    case 0xCB: IP = Pop16(); CS = Pop16(); break;
                    case 0xE8: { short d = (short)Fetch16(); Push16(IP); IP = (ushort)(IP + d); break; }
                    case 0xE9: { short d = (short)Fetch16(); IP = (ushort)(IP + d); break; }
                    case 0xEB: { sbyte d = (sbyte)Fetch8(); IP = (ushort)(IP + d); break; }
                    case 0xEA: { ushort no = Fetch16(); ushort ns = Fetch16(); CS = ns; IP = no; break; }
                    case 0xE2: { sbyte d = (sbyte)Fetch8(); ushort cx = (ushort)(GetR16(1) - 1); SetR16(1, cx); if (cx != 0) IP = (ushort)(IP + d); break; }
                    case 0xE3: { sbyte d = (sbyte)Fetch8(); if (GetR16(1) == 0) IP = (ushort)(IP + d); break; }
                    case 0x0F:
                    {
                        byte o2 = Fetch8();
                        if (o2 >= 0x80 && o2 <= 0x8F) { short d = (short)Fetch16(); if (EvalCc(o2 - 0x80)) IP = (ushort)(IP + d); break; }
                        if (o2 == 0x09) break; // wbinvd
                        if (o2 == 0x01) { byte m = Fetch8(); SetR16(m & 7, (ushort)(Cr0 & 0xFFFF)); break; }
                        if (o2 == 0x20) { Fetch8(); R[0] = Cr0; break; }
                        if (o2 == 0x22) { Fetch8(); Cr0 = R[0]; break; }
                        if (o2 == 0xB6 || o2 == 0xB7)
                        {
                            byte m = Fetch8(); int reg = (m >> 3) & 7; uint val;
                            if ((m >> 6) == 3) val = (o2 == 0xB6) ? (uint)GetR8(m & 7) : (uint)GetR16(m & 7);
                            else { ushort seg, off; DecodeEA(m, segOvr, out seg, out off); val = (o2 == 0xB6) ? (uint)ReadPhys8((seg<<4)+off, false, false) : (uint)ReadM16(seg, off); }
                            if (op32) R[reg] = val; else SetR16(reg, (ushort)val);
                            break;
                        }
                        throw new Exception(string.Format("0F {0:X2}", o2));
                    }
                    case 0x69:
                    case 0x6B:
                    {
                        byte m = Fetch8(); int rd = (m >> 3) & 7; int rs = m & 7;
                        long imm = (op == 0x6B) ? (long)(sbyte)Fetch8() : (op32 ? (long)(int)Fetch32() : (long)(short)Fetch16());
                        if (op32) R[rd] = (uint)((long)(int)R[rs] * imm);
                        else SetR16(rd, (ushort)((short)GetR16(rs) * imm));
                        break;
                    }
                    case 0x80:
                    case 0x81:
                    case 0x83:
                    {
                        byte m = Fetch8(); int alu = (m >> 3) & 7;
                        if ((m >> 6) == 3)
                        {
                            int rm = m & 7;
                            if (op == 0x80) { byte imm = Fetch8(); byte rs = (byte)AluOp(alu, GetR8(rm), imm, 8); if (alu != 7) SetR8(rm, rs); }
                            else if (op32) { uint imm = (op == 0x83) ? (uint)(int)(sbyte)Fetch8() : Fetch32(); uint rs = AluOp(alu, R[rm], imm, 32); if (alu != 7) R[rm] = rs; }
                            else { ushort imm = (op == 0x83) ? (ushort)(short)(sbyte)Fetch8() : Fetch16(); ushort rs = (ushort)AluOp(alu, GetR16(rm), imm, 16); if (alu != 7) SetR16(rm, rs); }
                        }
                        else
                        {
                            ushort seg, off; DecodeEA(m, segOvr, out seg, out off);
                            if (op == 0x80) { byte imm = Fetch8(); byte mv = ReadPhys8((seg<<4)+off, false, false); byte rs = (byte)AluOp(alu, mv, imm, 8); if (alu != 7) WritePhys8((seg<<4)+off, rs, false); }
                            else if (op32) { uint imm = (op == 0x83) ? (uint)(int)(sbyte)Fetch8() : Fetch32(); uint mv = ReadM32(seg, off); uint rs = AluOp(alu, mv, imm, 32); if (alu != 7) WriteM32(seg, off, rs); }
                            else { ushort imm = (op == 0x83) ? (ushort)(short)(sbyte)Fetch8() : Fetch16(); ushort mv = ReadM16(seg, off); ushort rs = (ushort)AluOp(alu, mv, imm, 16); if (alu != 7) WriteM16(seg, off, rs); }
                        }
                        break;
                    }
                    case 0x84: { byte m = Fetch8(); AluOp(4, GetR8(m & 7), GetR8((m >> 3) & 7), 8); break; }
                    case 0x85: { byte m = Fetch8(); if (op32) AluOp(4, R[m & 7], R[(m >> 3) & 7], 32); else AluOp(4, GetR16(m & 7), GetR16((m >> 3) & 7), 16); break; }
                    case 0x88:
                    {
                        byte m = Fetch8(); int reg = (m >> 3) & 7;
                        if ((m >> 6) == 3) SetR8(m & 7, GetR8(reg));
                        else { ushort seg, off; DecodeEA(m, segOvr, out seg, out off); WritePhys8((seg<<4)+off, GetR8(reg), false); }
                        break;
                    }
                    case 0x89:
                    {
                        byte m = Fetch8(); int reg = (m >> 3) & 7;
                        if ((m >> 6) == 3) { if (op32) R[m & 7] = R[reg]; else SetR16(m & 7, GetR16(reg)); }
                        else { ushort seg, off; DecodeEA(m, segOvr, out seg, out off); if (op32) WriteM32(seg, off, R[reg]); else WriteM16(seg, off, GetR16(reg)); }
                        break;
                    }
                    case 0x8A:
                    {
                        byte m = Fetch8(); int reg = (m >> 3) & 7;
                        if ((m >> 6) == 3) SetR8(reg, GetR8(m & 7));
                        else { ushort seg, off; DecodeEA(m, segOvr, out seg, out off); SetR8(reg, ReadPhys8((seg<<4)+off, false, false)); }
                        break;
                    }
                    case 0x8B:
                    {
                        byte m = Fetch8(); int reg = (m >> 3) & 7;
                        if ((m >> 6) == 3) { if (op32) R[reg] = R[m & 7]; else SetR16(reg, GetR16(m & 7)); }
                        else { ushort seg, off; DecodeEA(m, segOvr, out seg, out off); if (op32) R[reg] = ReadM32(seg, off); else SetR16(reg, ReadM16(seg, off)); }
                        break;
                    }
                    case 0x8C:
                    {
                        byte m = Fetch8(); ushort sv = SegVal((m >> 3) & 3);
                        if ((m >> 6) == 3) SetR16(m & 7, sv);
                        else { ushort seg, off; DecodeEA(m, segOvr, out seg, out off); WriteM16(seg, off, sv); }
                        break;
                    }
                    case 0x8E:
                    {
                        byte m = Fetch8(); int sr = (m >> 3) & 3;
                        if ((m >> 6) == 3) SetSeg(sr, GetR16(m & 7));
                        else { ushort seg, off; DecodeEA(m, segOvr, out seg, out off); SetSeg(sr, ReadM16(seg, off)); }
                        break;
                    }
                    case 0xC6: { byte m = Fetch8(); ushort seg, off; DecodeEA(m, segOvr, out seg, out off); WritePhys8((seg<<4)+off, Fetch8(), false); break; }
                    case 0xC7:
                    {
                        byte m = Fetch8(); ushort seg, off; DecodeEA(m, segOvr, out seg, out off);
                        if (op32) WriteM32(seg, off, Fetch32()); else WriteM16(seg, off, Fetch16());
                        break;
                    }
                    case 0xC0:
                    case 0xC1:
                    case 0xD0:
                    case 0xD1:
                    case 0xD2:
                    case 0xD3:
                    {
                        byte m = Fetch8(); int sub = (m >> 3) & 7; int rm = m & 7;
                        int cnt = (op == 0xD0 || op == 0xD1) ? 1 : ((op == 0xD2 || op == 0xD3) ? (GetR8(1) & 31) : (Fetch8() & 31));
                        if (cnt == 0) break;
                        bool is8 = (op == 0xC0 || op == 0xD0 || op == 0xD2);
                        if (is8)
                        {
                            byte v = GetR8(rm);
                            if (sub == 0) v = (byte)((v << (cnt & 7)) | (v >> (8 - (cnt & 7))));
                            else if (sub == 4) { CF = ((v >> (8 - cnt)) & 1) != 0; v = (byte)(v << cnt); ZF = v == 0; }
                            else if (sub == 5) { CF = ((v >> (cnt - 1)) & 1) != 0; v = (byte)(v >> cnt); ZF = v == 0; }
                            SetR8(rm, v);
                        }
                        else if (op32)
                        {
                            uint v = R[rm];
                            if (sub == 0) v = (v << cnt) | (v >> (32 - cnt));
                            else if (sub == 4) { CF = ((v >> (32 - cnt)) & 1) != 0; v = v << cnt; ZF = v == 0; }
                            else if (sub == 5) { CF = ((v >> (cnt - 1)) & 1) != 0; v = v >> cnt; ZF = v == 0; }
                            R[rm] = v;
                        }
                        else
                        {
                            ushort v = GetR16(rm);
                            if (sub == 0) v = (ushort)((v << (cnt & 15)) | (v >> (16 - (cnt & 15))));
                            else if (sub == 4) { CF = ((v >> (16 - cnt)) & 1) != 0; v = (ushort)(v << cnt); ZF = v == 0; }
                            else if (sub == 5) { CF = ((v >> (cnt - 1)) & 1) != 0; v = (ushort)(v >> cnt); ZF = v == 0; }
                            SetR16(rm, v);
                        }
                        break;
                    }
                    case 0xF6:
                    case 0xF7:
                    {
                        byte m = Fetch8(); int sub = (m >> 3) & 7;
                        if (sub == 0) // TEST imm
                        {
                            if (op == 0xF6)
                            {
                                byte v = ((m >> 6) == 3) ? GetR8(m & 7) : ReadFileMem8(m, segOvr);
                                AluOp(4, v, Fetch8(), 8);
                            }
                            else if (op32)
                            {
                                uint v = ((m >> 6) == 3) ? R[m & 7] : ReadFileMem32(m, segOvr);
                                AluOp(4, v, Fetch32(), 32);
                            }
                            else
                            {
                                ushort v = ((m >> 6) == 3) ? GetR16(m & 7) : ReadFileMem16(m, segOvr);
                                AluOp(4, v, Fetch16(), 16);
                            }
                            break;
                        }
                        if (sub == 2) // NOT
                        {
                            if (op32) R[m & 7] = ~R[m & 7]; else SetR16(m & 7, (ushort)~GetR16(m & 7));
                            break;
                        }
                        if (sub == 4) // MUL
                        {
                            if (op32) { ulong pr = (ulong)R[0] * (ulong)R[m & 7]; R[0] = (uint)pr; R[2] = (uint)(pr >> 32); }
                            else { uint pr = (uint)GetR16(0) * (uint)GetR16(m & 7); SetR16(0, (ushort)pr); SetR16(2, (ushort)(pr >> 16)); }
                            break;
                        }
                        if (sub == 6) // DIV
                        {
                            if (op == 0xF6)
                            {
                                byte dv = ((m >> 6) == 3) ? GetR8(m & 7) : ReadFileMem8(m, segOvr);
                                ushort num = GetR16(0);
                                SetR8(0, (byte)(num / dv)); SetR8(4, (byte)(num % dv));
                            }
                            else if (op32)
                            {
                                uint dv = ((m >> 6) == 3) ? R[m & 7] : ReadFileMem32(m, segOvr);
                                ulong num = ((ulong)R[2] << 32) | R[0];
                                R[0] = (uint)(num / dv); R[2] = (uint)(num % dv);
                            }
                            else
                            {
                                ushort dv = ((m >> 6) == 3) ? GetR16(m & 7) : ReadFileMem16(m, segOvr);
                                uint num = ((uint)GetR16(2) << 16) | GetR16(0);
                                SetR16(0, (ushort)(num / dv)); SetR16(2, (ushort)(num % dv));
                            }
                            break;
                        }
                        throw new Exception("F6/F7 sub=" + sub);
                    }
                    case 0xFE:
                    case 0xFF:
                    {
                        byte m = Fetch8(); int sub = (m >> 3) & 7;
                        if (sub == 0 || sub == 1)
                        {
                            bool oldCf = CF;
                            if ((m >> 6) == 3)
                            {
                                SetR8(m & 7, (byte)AluOp(sub == 0 ? 0 : 5, GetR8(m & 7), 1, 8));
                            }
                            else
                            {
                                ushort seg, off; DecodeEA(m, segOvr, out seg, out off);
                                if (op == 0xFE)
                                {
                                    byte v = ReadPhys8((seg<<4)+off, false, false);
                                    WritePhys8((seg<<4)+off, (byte)AluOp(sub == 0 ? 0 : 5, v, 1, 8), false);
                                }
                                else
                                {
                                    ushort v = ReadM16(seg, off);
                                    WriteM16(seg, off, (ushort)AluOp(sub == 0 ? 0 : 5, v, 1, 16));
                                }
                            }
                            CF = oldCf; break;
                        }
                        if (op == 0xFF && sub == 3) // CALL FAR [mem]
                        {
                            ushort seg, off; DecodeEA(m, segOvr, out seg, out off);
                            ushort nip = ReadM16(seg, off);
                            ushort ncs = ReadM16(seg, (ushort)(off + 2));
                            Push16(CS); Push16(IP);
                            CS = ncs; IP = nip; break;
                        }
                        throw new Exception("FE/FF sub=" + sub);
                    }
                    case 0xE4:
                    {
                        byte port = Fetch8();
                        if (port == 0xF3) SetR8(0, AccRegs[AccIdx]);
                        else SetR8(0, 0);
                        break;
                    }
                    case 0xE6:
                    {
                        byte port = Fetch8(); byte al = GetR8(0);
                        if (port == 0xF2) AccIdx = al;
                        else if (port == 0xF3)
                        {
                            // Enforce D000h Shadow RAM isolation on L2 transitions
                            if (AccIdx == 0x04 && ((AccRegs[0x04] & 1) == 0) && ((al & 1) != 0))
                            {
                                if (CS != 0xD000 || SS != 0xD000 || IF || !NmiMasked)
                                    throw new Exception("HAZARD: Enabled L2 outside D000h Shadow RAM / CLI / NMI-mask!");
                                CheckTuningArmInvariant("ACC 04h L2 ON");
                            }
                            else if (AccIdx == 0x04 && al != 0x54) CheckTuningArmInvariant(string.Format("ACC 04h=0x{0:X2}", al));
                            else if (AccIdx == 0x0B && al != 0x05) CheckTuningArmInvariant(string.Format("ACC 0Bh=0x{0:X2}", al));
                            else if (AccIdx == 0x05 && (al & 3) != 0) CheckTuningArmInvariant(string.Format("ACC 05h=0x{0:X2}", al));
                            AccRegs[AccIdx] = al;
                        }
                        else if (port == 0x70) { CmosIdx = (byte)(al & 0x7F); NmiMasked = (al & 0x80) != 0; }
                        break;
                    }
                    case 0xEC:
                    {
                        ushort port = GetR16(2);
                        if (port == 0x3C4) SetR8(0, VgaIdx);
                        else if (port == 0x3C5) SetR8(0, VgaSr[VgaIdx]);
                        break;
                    }
                    case 0xEE:
                    {
                        ushort port = GetR16(2); byte al = GetR8(0);
                        if (port == 0x3C4) VgaIdx = al;
                        else if (port == 0x3C5)
                        {
                            if (VgaIdx == 0x06) VgaSr[0x06] = (byte)(((al & 0x17) == 0x12) ? 0x12 : 0x0F);
                            else
                            {
                                if (VgaIdx == 0x1F && (al & 0x3F) != 0x1C) CheckTuningArmInvariant(string.Format("VGA SR1F=0x{0:X2}", al));
                                VgaSr[VgaIdx] = al;
                            }
                        }
                        break;
                    }
                    case 0xCD:
                    {
                        byte iv = Fetch8();
                        HandleBiosInt(iv, keyQueue, (int)step);
                        break;
                    }
                    default:
                        throw new Exception(string.Format("Unhandled opcode 0x{0:X2} at {1:X4}:{2:X4}", op, CS, IP - 1));
                }
            }
            throw new Exception("Exceeded maxSteps without finishing!");
        }

        byte ReadFileMem8(byte m, int segOvr) { ushort s, o; DecodeEA(m, segOvr, out s, out o); return ReadPhys8((s<<4)+o, false, false); }
        ushort ReadFileMem16(byte m, int segOvr) { ushort s, o; DecodeEA(m, segOvr, out s, out o); return ReadM16(s, o); }
        uint ReadFileMem32(byte m, int segOvr) { ushort s, o; DecodeEA(m, segOvr, out s, out o); return ReadM32(s, o); }

        void HandleBiosInt(byte iv, Queue<ushort> keyQueue, int step)
        {
            byte ah = GetR8(4);
            if (iv == 0x10) return;
            if (iv == 0x16)
            {
                if (ah == 0x01) { ZF = (keyQueue.Count == 0); if (!ZF) SetR16(0, keyQueue.Peek()); return; }
                if (ah == 0x00) { SetR16(0, keyQueue.Count > 0 ? keyQueue.Dequeue() : (ushort)0x1C0D); return; }
                return;
            }
            if (iv == 0x13)
            {
                // CRITICAL SAFETY LAW: Floppy DMA/PIO must NEVER happen with non-stock timings!
                if (!IsStockSafe())
                    throw new Exception(string.Format("HAZARD: INT 13h AH=0x{0:X2} called with non-stock chipset state (04={1:X2} 05={2:X2} 0B={3:X2} SR1F={4:X2})!",
                        ah, AccRegs[4], AccRegs[5], AccRegs[0xB], VgaSr[0x1F]));

                if (ah == 0x00) { CF = false; SetR8(4, 0); return; }
                int sec = GetR8(1) & 0x3F;
                int cyl = GetR8(5);
                int head = GetR8(6);
                int count = GetR8(0);
                int lba = ((cyl * 2) + head) * 18 + (sec - 1);
                int memAddr = (ES << 4) + GetR16(3);
                if (ah == 0x02)
                {
                    Array.Copy(Disk, lba * 512, Ram, memAddr, count * 512);
                    if (lba == 68) StaVerifiedSinceWrite = true;
                    if (lba == 69 + 24 - 1) TxtVerifiedSinceWrite = true;
                    CF = false; SetR8(4, 0); return;
                }
                if (ah == 0x03)
                {
                    Array.Copy(Ram, memAddr, Disk, lba * 512, count * 512);
                    DiskWrites++;
                    LastDiskWriteTick = GetBdaTicks();
                    ArmedForTuning = false;
                    if (lba == 67) { LastStaWriteStep = step; StaVerifiedSinceWrite = false; }
                    if (lba == 69) TxtVerifiedSinceWrite = false;
                    CF = false; SetR8(4, 0); return;
                }
                throw new Exception("Unsupported INT 13h AH=" + ah);
            }
            throw new Exception(string.Format("Unexpected INT 0x{0:X2}", iv));
        }
    }
}
'@

Add-Type -TypeDefinition $simCs -Language CSharp

$imgBytes = [System.IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'AUTOTUNE.IMG'))
$vm = New-Object Pb430Sim.PcMachine(,$imgBytes)
$keys = New-Object 'System.Collections.Generic.Queue[uint16]'

$sw = [System.Diagnostics.Stopwatch]::StartNew()
while ($true) {
    try {
        $vm.RunUntilDoneOrLock(4000000000L, $keys)
        break
    } catch [Pb430Sim.LockupException] {
        $vm.ResetsTriggered++
        Write-Host ("[SIM] Hardware lockup #{0}: {1} -> Pressing physical RESET button!" -f $vm.ResetsTriggered, $_.Exception.Reason)
        if ($vm.ResetsTriggered -gt 10) { throw "Too many resets ($($vm.ResetsTriggered)) - auto-pruning failed!" }
        $vm.ColdBiosPostInit($false) # Warm/Reset button: dirty AccRegs stay latched until AUTOTUNE scrubs them!
    } catch {
        Write-Host ("CRASH at CS:IP = {0:X4}:{1:X4} DS={2:X4} ES={3:X4} SS:SP={4:X4}:{5:X4}" -f $vm.CS, $vm.IP, $vm.DS, $vm.ES, $vm.SS, ($vm.R[4] -band 0xFFFF))
        for ($k = 0; $k -lt 32; $k++) {
            $hpc = $vm.HistPc[($vm.HistPos + $k) -band 31]
            Write-Host ("  {0:X4}:{1:X4}" -f ($hpc -shr 16), ($hpc -band 0xFFFF))
        }
        Write-Host $_.Exception.ToString()
        throw
    }
}
$sw.Stop()

$rptBytes = [Pb430Tools.Fat12Builder]::ReadFileFromFat12($vm.Disk, 'RESULTS.TXT')
$rptText  = [System.Text.Encoding]::ASCII.GetString($rptBytes)
$lines    = ($rptText -split "`r`n") | Where-Object { $_.Trim().Length -gt 0 }

Write-Host "Simulation completed all 3 progressive rounds in $([int]$sw.Elapsed.TotalMilliseconds) ms ($($vm.ResetsTriggered) lockup resets, $($vm.DiskWrites) atomic sector writes)!"
Write-Host "--- Extracted A:\RESULTS.TXT from simulated AUTOTUNE.IMG ---"
$lines | Select-Object -First 75 | ForEach-Object { Write-Host $_ }

# Assertions on final simulated RESULTS.TXT
if (-not $rptText.Contains("ALL 3 ROUNDS COMPLETE")) { throw "Report missing ALL 3 ROUNDS COMPLETE!" }
if (-not $rptText.Contains("BootRegs(00..1Ch): 20 93 39 54 18 33 18 03 04 05 00 20 00 24 10 82")) { throw "BootRegs snapshot mismatch!" }
if (-not $rptText.Contains("03 A1: 04=37h 128b Bst WT PASS R3 (OK)")) { throw "#03 (04=37h WT) should PASS R3!" }
if (-not $rptText.Contains("15 B1: 04=37h 128b Bst WB PASS R3 (OK)")) { throw "#15 (04=37h WB) should PASS R3!" }
if (-not $rptText.Contains("32 C4: 04=17h 0WS 128b WT FAIL(Gate1)")) { throw "#32 (04=17h 0WS on 20ns Data SRAM) should FAIL(Gate1)!" }
if (-not $rptText.Contains("38 C10:04=3Fh 128b+CB+ WT LOCKED@R1")) { throw "#38 (04=3Fh CB+) should test lockup reset!" }

$logBytes = [Pb430Tools.Fat12Builder]::ReadFileFromFat12($vm.Disk, 'BOOTLOG.TXT')
$logText  = [System.Text.Encoding]::ASCII.GetString($logBytes)
Write-Host "--- Sample tail of A:\BOOTLOG.TXT from simulated AUTOTUNE.IMG ---"
(($logText -split "`r`n") | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -Last 14) | ForEach-Object { Write-Host $_ }
if (-not $logText.Contains("LOCKUP RECOVERED") -or -not $logText.Contains("ALL 3 ROUNDS COMPLETE")) {
    throw "BOOTLOG.TXT missing expected verbose recovery/completion entries!"
}

# Verify 1) [R] -> [Y] Retest All from Complete Screen (ST_PHASE==4 -> 1) and
#        2) Windows Explorer delete (0xE5 on RESULTS.TXT) self-heals FAT12 + restarts!
$doneCopy1 = [byte[]]$vm.Disk.Clone()
$vmRetest = New-Object Pb430Sim.PcMachine(,$doneCopy1)
$kRetest = New-Object 'System.Collections.Generic.Queue[uint16]'
$kRetest.Enqueue(0x1352) # 'R' on Complete Screen
$kRetest.Enqueue(0x1559) # 'Y' to confirm wipe & retest all
$kRetest.Enqueue(0x1051) # 'Q' during/after profile #00 or next poll
$vmRetest.RunUntilDoneOrLock(25000000L, $kRetest)
if ($vmRetest.Disk[67 * 512 + 0x08] -ne 1) { throw "Complete Screen [R]->[Y] failed to reset ST_PHASE to Round 1!" }
Write-Host "[SIM] Verified [R]->[Y] Retest All from Complete Screen resets cleanly to Round 1!"

$doneCopy2 = [byte[]]$vm.Disk.Clone()
$doneCopy2[19 * 512 + 96] = 0xE5 # Simulate deleting RESULTS.TXT in Windows Explorer
$vmHeal = New-Object Pb430Sim.PcMachine(,$doneCopy2)
$kHeal = New-Object 'System.Collections.Generic.Queue[uint16]'
$kHeal.Enqueue(0x1051) # 'Q' during 2s boot countdown
$vmHeal.RunUntilDoneOrLock(15000000L, $kHeal)
if ($vmHeal.Disk[19 * 512 + 96] -ne [byte][char]'R' -or $vmHeal.Disk[67 * 512 + 0x08] -ne 1) {
    throw "Windows delete self-heal failed to restore RESULTS.TXT dir entry or reset ST_PHASE!"
}
Write-Host "[SIM] Verified deleting RESULTS.TXT in Windows self-heals FAT12 and resets to Round 1!"
Write-Host "ALL CRASH-SAFETY, RESET-RECOVERY, RETEST-ALL, FAT12 SELF-HEAL, AND REPORT ASSERTIONS PASSED!"
