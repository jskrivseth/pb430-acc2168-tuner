# pb430-acc2168-tuner (`ACCTUNE.COM` & `AUTOTUNE.IMG`)

A pure 16-bit MS-DOS opt-in chipset, CPU L1 / External L2 cache, and Cirrus VLB VGA diagnostic & tuner (`ACCTUNE.COM`, 6,982 bytes) plus a **reset-proof, self-booting 1.44 MB FAT12 progressive auto-tuner floppy** (`AUTOTUNE.IMG` / `AUTOTUNE.COM` v1.2) for **ACC Micro 2046 / 2168 / 2168GT** 486 motherboards, developed and real-hardware tested on a **Packard Bell PB430** (Legend Elite 2038).

Running `ACCTUNE` with **no arguments** is completely **read-only**: it prints the live ACC2168 register values (`04h`, `05h`, `0Bh`, `18h`, `19h`, `1Ah`, `1Dh`, `1Eh`), decoded DRAM & L1/L2 cache state, and usage help without modifying hardware (and without touching VGA ports unless a Cirrus VGA flag is requested). Every tweak is strictly opt-in, combinable, and reversible.

## Usage

```text
ACCTUNE                     Read-only ACC + Cache register status + help (no writes)
ACCTUNE /DIAG               Safe non-destructive L2 SRAM/Pin/Tag probe (leaves L2 OFF)
ACCTUNE /L1+  | /L1-        CPU L1 Cache ON/OFF (CR0 CD/NW + WBINVD + BDA 40:BA; Real Mode)
ACCTUNE /L2+  | /L2-        Ext L2 Cache ON (auto CMOS or /L232..512) / flush+OFF (Real Mode)
ACCTUNE /WT   | /WB         Ext L2 Write-Through / Write-Back policy (1Eh b5; /L2WT, /L2WB)
ACCTUNE /CW1  | /CW0        Ext L2 Wait States: 1-WS (20ns SRAM) / 0-WS (15ns SRAM) (04h b5)
ACCTUNE /LB4  | /LB16       Ext L2 4-byte non-burst (04h=23h) vs 16-byte burst line (35h)
ACCTUNE /CB+  | /CB-        Ext L2 486 Cache Burst ON/OFF (04h b3)
ACCTUNE /PC+  | /PC-        DRAM Precharge +1T (0Bh=15h BIOS L2 std) / 0T (05h)
ACCTUNE /RA+  | /RA-        DRAM Read-Ahead ON/OFF (18h b5; BIOS L2 uses /RA-)
ACCTUNE /PW+  | /PW-        Posted Write ON/OFF (04h b7)
ACCTUNE /W0+  | /W0-        486 0-WS Mem Write ON/OFF (04h b6; BIOS L2 uses /W0-)
ACCTUNE /R2|/R4|/R8|/R16    DRAM Refresh divisor (05h b1:0; /R=/R4, /R-=/R2)
ACCTUNE /BR1..8 | /BR-      Burst Refresh ON (1-8 rows, /BR=4) / OFF (18h b1, 19h b2:0)
ACCTUNE /AT-  | /AT+        AT Bus Refresh OFF/ON (18h b0: 1=disabled, 0=stock)
ACCTUNE /C1+  | /C1-        1T/2T CAS Write pulse (0Bh b1:0: 00=1T, 01=2T; experimental)
ACCTUNE /P0+  | /P0-        0-WS/1-WS Posted Write (18h b4; experimental)
ACCTUNE /V                  Read-only Cirrus CL-GD542x VGA status (/VGA)
ACCTUNE /VIO+ | /VIO-       Cirrus VLB 1T/2T I/O RDY# (SR16 b7:6)
ACCTUNE /VM50..64 | /VM-    Cirrus MCLK MHz (50/54/55/57/59/61/63/64; /VM=54, /VM-=50)
ACCTUNE /OFF                Reset DRAM & Cirrus tuned bits to stock (also /STOCK, /0)
```

- Flags are **case-insensitive**, accept `/` or `-`, and **omit `+` as shorthand to enable** (e.g. `ACCTUNE /L1 /L2 /CW1 /WT`, `ACCTUNE /PW /R8 /BR4 /AT- /VIO /VM57`).
- **Safe L1/L2 Cache Control (Real Mode DOS, before `EMM386.EXE`):**
  - On PB430, setting `Cache: [ Disabled ]` in `F2` BIOS Setup leaves **both** CPU L1 (`CR0.CD=1`) and External L2 (`04h b0=0`) disabled at DOS boot while still recording detected SRAM size in CMOS (`3Dh`/`3Fh`).
  - `/L1` enables CPU L1 (`CR0.CD=0, NW=0` after `WBINVD`) and updates BDA `[0040:00BA]` bit 15 so BIOS `INT 15h AH=87h` extended-memory moves (`HIMEM.SYS`, DOS extenders) keep L1 enabled on return to Real Mode. *(Note: Am5x86 L1 write policy is hardware-strapped at reset via Socket 3 `WB/WT#` and remains `WT` on ACC2168; `/WT` and `/WB` control External L2.)*
  - `/L2` auto-reads the POST-detected SRAM size (`32K`/`128K`/`256K`/`512K`, or override with `/L232`, `/L2128`, `/L2256`, `/L2512`), programs the `1995-03-01` BIOS non-cacheable region table (`0Ch–11h`) and geometry (`02h`, `1Dh`, `1Eh`), initializes all tags cleanly via a 512 KB `rep lodsd` sweep in `1Ah=08h` allocate mode with L1 paused and `WT` active, and only sets `1Eh |= 20h` (`WB`) after tags are valid.
  - `/L2-`, live `/WT` <-> `/WB`, and live `/CW1` <-> `/CW0` automatically flush dirty `WB` cache lines out to DRAM via a 512 KB clean-out sweep before changing state or disabling L2.
  - Under `EMM386` or a Windows DOS box (`V86` mode), read-only status safely reports `L1=V86` without executing privileged `CR0`/`WBINVD` instructions, non-cache flags continue to work, and `/L1*`/`/L2*` abort cleanly with errorlevel `3`.
- Flags are **combinable** in one command (e.g. `ACCTUNE /PW /R8 /BR4 /AT- /VIO /VM57`, `ACCTUNE /OFF /VM54`).
- Only registers explicitly referenced by your flags are written (`19h` is always written before `18h` so burst count is set before enabling burst refresh); unrecognized flags exit with errorlevel `1` without touching hardware.
- Cirrus VGA flags (`/V`, `/VIO*`, `/VM*`) probe `SR06` (`00h -> 0Fh` lock and `12h -> 12h` unlock readback) **before writing any registers**; if no Cirrus `CL-GD542x` is detected, `ACCTUNE` aborts safely with errorlevel `2` without modifying hardware. `/OFF` resets both ACC registers and (when a Cirrus card is present) Cirrus `SR16`/`SR1F`, while quietly skipping VGA on non-Cirrus systems. When Cirrus hardware is detected, `SR06` is kept unlocked (`12h`, matching POST) so Cirrus VESA VBE (`INT 10h AH=4Fh`) and SVGA modes remain enabled, and the original `3C4h` index is restored.
- Every ACC write uses atomic read-modify-write under `CLI`/`STI` with `0EDh` I/O delays, preserving unrelated bits (such as L2 cache enable `04h b0`, DRAM burst `04h b4`, Page Mode `05h b4`, and burst RAS width `19h b7:4`).

### Example Output

```text
C:\>ACCTUNE
ACCTUNE - ACC 2046/2168 Chipset, Cache & Cirrus VGA Tuner
Regs:  04=54 05=18 0B=05 18=20 19=00 1A=00 1D=00 1E=00
State: PW=OFF RF=/2 BR=OFF AT=ON W486=0WS CASW=2T PWWS=1WS L2=OFF
Cache: L1=OFF L2=OFF(128K) CW=0WS MODE=WT PC=0T RA=ON
```

### PB430 External L2 Cache Bring-Up Ladder (Booting with `Cache: [ Disabled ]`)

Boot clean Real-Mode DOS (`F5` at `"Starting MS-DOS..."` or before `EMM386.EXE` loads) with 128 KB 20 ns SRAMs installed and `Cache: [ Disabled ]` in `F2` BIOS Setup:

1. **Run non-destructive D000h Shadow-RAM L2 SRAM & Pin Diagnostic (leaves L2 OFF):**
   ```bat
   ACCTUNE /DIAG
   ```
   Executes from internal ACC2168 `D000:0000` Shadow RAM (`02h b2=1, b5=0`)—avoiding external VLB `LDEV#` bus contention when `1Ah b4=1` (`EKH`) forces Data SRAM `OE#`—to test all 32 data bits (`D31..D0`), detect `A2..A18` address aliases, and probe live tag hit/miss/eviction behavior before returning cleanly with L2 disabled.
2. **Re-enable CPU L1 only (verify baseline ~38.5 SpeedSys):**
   ```bat
   ACCTUNE /L1
   ```
3. **Safe 20 ns L2 Conservative Bring-Up (1-WS + Write-Through + BIOS L2 timings):**
   ```bat
   ACCTUNE /L1 /L2 /CW1 /WT /W0- /PC+ /RA-
   ```
4. **Test Live L2 Write-Back (`1Eh: 59h -> 79h`) at 1-WS:**
   ```bat
   ACCTUNE /WB
   ```
   *(Switch back to Write-Through anytime with `ACCTUNE /WT`, or flush & disable L2 cleanly with `ACCTUNE /L2-`.)*

---

## `AUTOTUNE.IMG` & `AUTOTUNE.COM` — Reset-Proof Progressive Auto-Tuner (v1.2)

Because aggressive DRAM or L2 cache register combinations can hard-lock the 486 local bus, `AUTOTUNE.IMG` provides a **self-booting 1.44 MB FAT12 floppy** (`PB430_TUNE`) that survives physical **RESET** button presses and automatically narrows down stable chipset/cache profiles across three progressive stress rounds.

### Key Architecture & Features

- **Zero-DOS Standalone Boot + Dual-Mode `.COM`:**
  - `boot.asm` (512-byte custom FAT12 boot sector at `LBA 0`) loads `AUTOTUNE.COM` directly into Real Mode (`1000:0100h`) without requiring `IO.SYS`, `MSDOS.SYS`, or `COMMAND.COM`—and automatically scrubs dirty warm-reset ACC2168 registers (`0Bh != 05h` or `04h b0=1`) while preserving clean cold-POST values for diagnostic capture.
  - `AUTOTUNE.COM` (`16,148` bytes) also runs directly from a Real-Mode MS-DOS prompt (aborting safely if `V86` mode is active).
- **Clean 6-File FAT12 Disk Layout (`PB430_TUNE`):**
  - `AUTOTUNE.COM` — 48-profile progressive auto-tuner & L2 lead-off timing sweep
  - `AUTOTUNE.STA` — `1,024`-byte checksummed binary crash-recovery & `M0`/`W1` readback state
  - `RESULTS.TXT` — Plain-text ranked MB/s leaderboard + cold-POST `BootRegs` snapshot + 48-profile `M0/W1` hex table (readable directly on any Windows/DOS PC)
  - `BOOTLOG.TXT` — `16 KB` chronological play-by-play log persisted across all boots & resets
  - `ACCTUNE.COM` — Manual CLI chipset / L1 / L2 / Cirrus VLB tuner
  - `README.TXT` — On-disk quick-reference guide
- **Reset-Proof Pre-Commit State Machine:**
  - Before writing *any* hardware register for profile `#N`, `AUTOTUNE` sets `IN_FLIGHT = 1`, flushes `AUTOTUNE.STA` + `RESULTS.TXT` + `BOOTLOG.TXT` via verified `INT 13h` sector writes, and waits `550 ms` (`10` PIT ticks) for the floppy drive head/write gate to settle.
  - If the machine freezes, pressing physical **RESET** reboots into `AUTOTUNE`, which detects `IN_FLIGHT == 1`, marks profile `#N` as `LOCKED@Rn`, auto-skips dependent child variants, and immediately resumes at `#N+1`.
- **3 Progressive Rounds + Soft `D000h` L2 Gate:**
  - **L2 Soft Gate (`D000:0000` Shadow RAM):** Every L2 profile first runs an isolated 6-step tag/fill/evict check (`H0 M0 W1 M1 WR EV`) from internal ACC2168 Shadow RAM; any mismatch is softly caught (`FAIL(Gatek)` with exact `M0/W1` hex readbacks recorded) and scrubbed back to safe stock before cached DRAM code ever executes.
  - **Round 1 (~2s/profile):** Fast screen across all 48 profiles (`384 KB` burst LFSR + opposite-polarity + byte/word RMW, prime stride, stack push/pop, Cirrus VLB VRAM aperture).
  - **Round 2 (~5.5s/profile):** Medium soak on Round 1 survivors + `64 KB` L2-hit & `512 KB` DRAM bandwidth benchmarks.
  - **Round 3 (~14s/profile):** Deep burn-in verification on Round 2 survivors to catch subtle thermal/refresh/RMW bit flips.
- **Verbose Live Telemetry & Hotkeys:**
  - Top-right `ALIVE [|] HB:xxxxxxxx` spinner/counter, Row 5 `Live HW:` register + pass/op/val bar, and 6-row live color-coded activity log.
  - Hotkeys: `[Space]` Pause/Resume · `[S]` View `RESULTS.TXT` · `[L]` View `BOOTLOG.TXT` · `[K]` Skip · `[R]` Reset All · `[Q]` Quit (DOS).

### Real-Hardware PB430 L2 Cache Diagnostic Findings (Runs 1 & 2)

Running `AUTOTUNE` v1.0 & v1.1 on the physical **PB430** (`4× CY7C199-20PC` Data SRAMs at `U15/U19/U24/U30` + `1× CY7C199-20PC` Tag SRAM at `U35`, `Cache: [ Disabled ]` in BIOS Setup) established:

1. **Data SRAMs & Address Jumpers Are 100% Healthy:**
   - `D000h` `EKH` probe returned **`D32 = A55A3CC3/5AA5C33C`** (every bit across `D31..D0` verified) and **`Alias = A17 A18`** (zero aliases on `A2..A16`, exact 128 KB wrap at +128 KB / +256 KB).
2. **Exact Root Cause Isolated — Dword-0 Cache-Miss Lead-Off Latching Stale SRAM:**
   - Expected 6-dword gate vector (`H0 M0 W1 M1 WR EV`): `CAFEBABE 11223344 55667788 CAFEBABE 87654321 87654321`
   - Actual PB430 readback (`04h=35h`, both `1Eh=59h` WT and `1Eh=79h` WB): **`CAFEBABE CAFEBABE 55667788 CAFEBABE 87654321 87654321`** (`FAIL @ #2 M0`).
   - Because `55667788` only existed in DRAM at `4000:0004` (while SRAM `+0000..0007h` held `{CAFEBABE, FEDCBA98}` from `6000:0000`), Tag SRAM `U35` **did** detect the cache miss on `[4000:0000]` and **did** burst-fill the 16-byte line from DRAM so `W1` (`[4000:0004]`) hit and returned `55667788`—**except Dword 0 (`M0`) latched stale Data SRAM (`CAFEBABE`) instead of DRAM (`11223344`)**.
   - `AUTOTUNE v1.2` sweeps 45 targeted L2 lead-off/front-end profiles (`01h=92h/90h` 1-WS DRAM read, `1Ah=A4h/84h` front-end `ADS#` delay + pipeline, `04h=25h/21h/31h/33h/3Dh` reversed `b2:1` line-size & non-burst fill, `0Bh` CAS read width & RAS-to-CAS, `12h b7` page-mode RAS-to-CAS, `05h b4=0` non-page DRAM, BIOS `25/40/50 MHz` timing tables, `1Dh/1Eh` tag/bank variants, and `CR0.CD=0` 486 burst fills) to test whether chipset timing can clear the Dword-0 lead-off race without hardware changes.
3. **R3-Verified Cacheless Winners & Silent `/PW` RMW Catch:**
   - `ACCTUNE /L1 /R8 /BR4 /AT- /VIO /VM57` passed all 3 rounds cleanly (`105.8%` memory score, zero errors).
   - Profiles combining `/PW` with `0T` DRAM precharge (`0Bh=05h`) passed Round 1/2 benchmarks but **failed Round 3 Subtest 2** (384 KB byte/word Read-Modify-Write LFSR verification), directly confirming why `/PW` corrupts Windows 95 Registry pages in RAM.

### Recommended `AUTOEXEC.BAT` Profiles

- **Max tested PB430 performance (ACC + onboard Cirrus CL-GD5424/28 VLB):**
  ```bat
  C:\UTILS\ACCTUNE.COM /PW /R8 /BR4 /AT- /VIO /VM57
  ```
  *(Use `/VM54` for a cooler 53.7 MHz MCLK with nearly identical DOOM speed, `/VM64` for up to 64.4 MHz if your chip/VRAM tolerates it cleanly in SVGA, or omit `/VIO /VM57` on non-Cirrus boards.)*
- **Chipset-only max tested (no VGA changes):**
  ```bat
  C:\UTILS\ACCTUNE.COM /PW /R8 /BR4 /AT-
  ```
- **Balanced everyday profile (Posted Write + `/4` Slow Refresh):**
  ```bat
  C:\UTILS\ACCTUNE.COM /PW /R
  ```
- **Disable Posted Write on the fly or revert all ACC & Cirrus tweaks back to stock:**
  ```bat
  C:\UTILS\ACCTUNE.COM /PW-
  C:\UTILS\ACCTUNE.COM /OFF
  ```

### Windows 95 & MS-DOS Mode Notes (`/PW` Warning)

On the **PB430 (ACC 2168GT)**, **do not boot or warm-reboot into Windows 95 with `/PW` enabled:**

1. **Why `/PW` breaks Windows 95:** While ACC's reference table (`SYSBIOS.BIN` `0xF6A7`) had Posted Write enabled (`04h = 94h`), Packard Bell explicitly patched the live PB430 cold-boot table (`0x8753`) to `04h = 14h` (`PW=0`). Pure DOS games work fine with `/PW`, but Windows 95's 32-bit protected-mode drivers (`VMM32`/`VCACHE`/32-bit IDE `ESDI_506.PDR`) trigger a read-around-write / bus-arbitration hazard in the ACC2168 posted-write latch, corrupting cached `SYSTEM.DAT`/`USER.DAT` pages in RAM and causing false **"Registry is corrupt"** recovery loops.
2. **Why warm reboots don't clear it:** ACC2168 `0F2h`/`0F3h` registers are only reset by hardware `PWRGOOD` (full power-off), and PB430 BIOS skips its chipset reset table (`0x8753`) whenever `[40:72] == 1234h` (`0x88F8` warm boot—used by `Ctrl+Alt+Del` and Windows 95's `EXIT` from MS-DOS Mode). If `/PW` is left enabled when exiting MS-DOS Mode, it remains latched across every warm reboot until cleared via `ACCTUNE /PW-` (`/OFF`) or a cold power-off.

**Recommended dual-use setup (Windows 95 + full-speed MS-DOS Mode):**
- **`C:\AUTOEXEC.BAT` (runs before Windows 95 GUI):** Omit `ACCTUNE`, or omit `/PW` and `/R16` (e.g. `C:\UTILS\ACCTUNE.COM /R8 /BR4 /W0 /VIO /VM57`).
- **`C:\WINDOWS\DOSSTART.BAT` (runs when entering MS-DOS Mode):** Enable `/PW` for DOS games:
  ```bat
  C:\UTILS\ACCTUNE.COM /PW /R8 /BR4 /W0 /VIO /VM61
  ```
- **`C:\WINDOWS\COMMAND\WIN95.BAT` (clean return to Windows 95):** Clear `/PW` (or `/OFF`) *before* `EXIT` triggers a warm reboot:
  ```bat
  @echo off
  C:\UTILS\ACCTUNE.COM /PW-
  EXIT
  ```

## Benchmarks (Real Hardware)

Tested on a **Packard Bell Legend Elite 2038** (PB430 LPX motherboard, ACC Micro 2168GT chipset, 33 MHz FSB, no external L2 cache, PNY QuickChip AMD Am5x86-133 in write-through mode, onboard Cirrus Logic VGA):

| Command | `04h` | `05h` | `0Bh` | `18h` | `19h` | `SR16`/`SR1F` | SpeedSys CPU | DOOM `-timedemo demo3` | Notes |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| Stock BIOS (`/OFF`) | `54h` | `18h` | `05h` | `00h` | `00h` | `D8`/`1C` | `38.53` | `29.08 FPS` | Baseline (50.1 MHz MCLK) |
| `ACCTUNE /PW` | `D4h` | `18h` | `05h` | `00h` | `00h` | `D8`/`1C` | `40.54` | `31.37 FPS` | **+5.2% / +7.9% FPS**, Posted Write enabled |
| `ACCTUNE /PW /R` | `D4h` | `19h` | `05h` | `00h` | `00h` | `D8`/`1C` | `40.88` | `31.93 FPS` | **+6.1% / +9.8% FPS**, Posted Write + `/4` DRAM refresh |
| `ACCTUNE /PW /R /BR4 /AT-` | `D4h` | `19h` | `05h` | `03h` | `03h` | `D8`/`1C` | `41.00` | `32.21 FPS` | **+6.4% / +10.8% FPS**, higher memory bandwidth |
| `ACCTUNE /PW /R /BR4 /AT- /VM54` | `D4h` | `19h` | `05h` | `03h` | `03h` | `D8`/`1E` | — | `32.38 FPS` | **+11.3% FPS**; 53.7 MHz MCLK crosses Cirrus 0-WS threshold |
| `ACCTUNE /PW /R /BR4 /AT- /VIO /VM57` | `D4h` | `19h` | `05h` | `03h` | `03h` | `18`/`20` | — | `32.43 FPS` | **+11.5% FPS**; 1T VLB I/O + 57.3 MHz MCLK |
| `ACCTUNE /PW /R8 /BR4 /AT- /VIO /VM57` | `D4h` | `1Ah` | `05h` | `03h` | `03h` | `18`/`20` | — | `32.54 FPS` | **+11.9% FPS**; `/8` DRAM refresh + Cirrus VLB tuning |
| `ACCTUNE /PW /R8 /BR4 /AT- /VIO /VM64` | `D4h` | `1Ah` | `05h` | `03h` | `03h` | `18`/`24` | — | `32.57 FPS` | **+12.0% FPS**; 64.4 MHz MCLK (no artifacts in DOOM) |
| `ACCTUNE /PW /C1` | `D4h` | `18h` | `04h` | `00h` | `00h` | `D8`/`1C` | `42.76` | *(unstable)* | Failed SpeedSys extended memtest at 33 MHz on 70 ns SIMMs |
| `ACCTUNE /PW /P0` | `D4h` | `18h` | `05h` | `10h` | `00h` | `D8`/`1C` | `42.76` | *(crashes)* | Crashed DOOM (`R_MapPlane`) within seconds at 33 MHz |

## Register Reference (ACC 2046 / 2168)

Accessed via index port `0F2h` and data port `0F3h` (verified against the ACC Micro `2046` datasheet & `PB430` BIOS `1995-03-01` disassembly):

| Register | Bits | Function |
| :---: | :---: | :--- |
| `01h` | `7:6` | Non-page DRAM Write Wait States |
| `01h` | `1` | RAS Precharge Time (`1` = 2T, `0` = 3T) |
| `01h` | `0` | DRAM Read 0-Wait-State (`1` = 0-WS `93h` stock, `0` = 1-WS `92h` used during POST probe) |
| `02h` | `6:5` | `b6` = `KSHEN` (cacheable shadow), `b5` = `SHWP` (shadow write-protect) |
| `02h` | `4:0` | Internal Shadow RAM Enable (`b4`=`F000`, `b3`=`E000`, `b2`=`D000` `04h`, `b1`=`C800`, `b0`=`C000`) |
| `04h` | `7` | Posted Write Enable (`1` = ON, `0` = OFF) |
| `04h` | `6` | Enable 486 Memory Write 0-WS (`1` = 0-WS, `0` = standard; BIOS L2 table uses `0`) |
| `04h` | `5` | External L2 Cache Wait States (`1` = 1-WS `/CW1` for 20 ns SRAM, `0` = 0-WS `/CW0` for 15 ns) |
| `04h` | `4:3` | `b4` = DRAM Burst Mode (`1` = burst), `b3` = 486 Cache Burst Mode (`/CB+`) |
| `04h` | `2:1` | L2 Line Size (**reversed bit order:** `b2`=bit 0, `b1`=bit 1 -> `00`=4B `21h`, `01`=8B `23h/33h`, `10`=16B `25h/35h`) |
| `04h` | `0` | External L2 Cache Enable (`1` = ON `/L2`, `0` = OFF `/L2-`) |
| `05h` | `4` | Page Mode DRAM Enable (`1` = Page Mode stock, `0` = Non-Page Mode) |
| `05h` | `1:0` | DRAM Refresh divisor (`00` = `/2` stock, `01` = `/4`, `10` = `/8`, `11` = `/16` exp.) |
| `06h/07h`| `7:0` | FSB Bus/Timing Divisors (BIOS MHz table: 25=`23h/18h`, 33=`33h/18h`, 40=`B7h/14h`, 50=`12h/18h`) |
| `0Bh` | `7:5` | `b7:6` = Page-Mode RAS Precharge (`00`=2T..), `b5` = RAS-to-CAS Delay (`0`=2T, `1`=3T) |
| `0Bh` | `4` | Page-Mode CAS Precharge (`1` = 2T `/PC+` `15h` BIOS L2 std, `0` = 1T `/PC-` `05h` cacheless) |
| `0Bh` | `3:2` | Page-Mode CAS Read Width (`01` = 1T `15h`, `10` = 2T `19h`, `11` = 3T `1Dh`) |
| `0Bh` | `1:0` | Page-Mode CAS Write Width (`00` = 1T, `01` = 2T stock, `10` = 3T, `11` = 4T) |
| `0Ch–11h`| `7:0` | Non-Cacheable Region Base/Size descriptors (`1995-03-01` BIOS table by L2 size) |
| `12h` | `7` | Page-Mode RAS-to-CAS Delay (`1` = 3 cycles, `0` = 2 cycles) |
| `18h` | `5` | DRAM Read-Ahead (`1` = ON `/RA+` cacheless default, `0` = OFF `/RA-` BIOS L2 default) |
| `18h` | `4` | Posted Write Wait States (`0` = 1 WS default, `1` = 0 WS) |
| `18h` | `1` | Enable Burst Refresh (`1` = ON, `0` = OFF) |
| `18h` | `0` | Disable AT Bus Refresh (`1` = disabled, `0` = AT refresh enabled; safe when no ISA DRAM expansion cards are installed) |
| `19h` | `2:0` | Burst Refresh count (`000` = 1 row .. `111` = 8 rows) |
| `1Ah` | `7:5` | `b7` = Front-End `ADS#` Delay (`A4h`), `b6` = Disable 486 L1 (`KEN#`), `b5` = Disable Pipeline (`24h` stock) |
| `1Ah` | `4:2` | `b4` = `EKH` (force hit), `b3` = `EKM` (force miss), `b2` = `MPOL` (`1` = active-low tag match `24h`) |
| `1Ch` | `7,2:0`| Read-only Status: `b7` = Turbo Pin, `b2:0` = Chip Revision ID |
| `1Dh` | `7:0` | L2 Cache Size Mask (`7Fh` = 32 KB, `FCh` = 128 KB, `F8h` = 256 KB, `F0h` = 512 KB) |
| `1Eh` | `5` | External L2 Write Policy (`0` = Write-Through `58h/59h/5Bh`, `1` = Write-Back `78h/79h/7Bh`) |

## Register Reference (Cirrus Logic CL-GD5424 / 5426 / 5428 VLB)

Accessed via Sequencer ports `3C4h`/`3C5h` with `SR06 = 12h` unlocked (left unlocked matching POST, because Cirrus VGA BIOS checks `SR06 == 12h` before enabling VESA VBE `INT 10h AH=4Fh` and SVGA video modes):

| Register | Bits | Function |
| :---: | :---: | :--- |
| `SR06` | `7:0` | Extension Unlock (`12h` = unlocked / SVGA & VESA enabled; `00h` reads `0Fh` = pure-VGA lock) |
| `SR16` | `7:6` | VLB I/O `RDY#` delay (`00`/`01` = 1T `/VIO+`, `10`/`11` = 2T `/VIO-`); `b5:4` (VLB Mem Write `RDY#`, already 0-WS at 33 MHz) and `b3:0` (CRT FIFO threshold) are preserved |
| `SR1F` | `5:0` | MCLK = `1.78977 MHz × val` (`1Ch`=50.1, `1Eh`=53.7, `1Fh`=55.5, `20h`=57.3, `21h`=59.1, `22h`=60.9, `23h`=62.6, `24h`=64.4 MHz); `b7:6` are preserved |

## Compatibility & Safety

- **BIOS-independent:** Works across PB430 revisions and other **ACC Micro 2046 / 2168 / 2168GT** 486 motherboards, with or without external L2 cache.
- **ACC chipsets only:** `ACCTUNE.COM` does not probe for a chipset ID—do **not** run it on non-ACC motherboards (OPTi, SiS, UMC, Intel, VIA, etc.).
- **Experimental flags (`/C1`, `/P0`, `/R16`):** Included for systems running faster 60 ns FPM SIMMs or slower 25 MHz bus clocks. Always validate with SpeedSys extended memory test and real workloads.
- **Slow Refresh (`/R4`, `/R8`, `/R16`):** Runs DRAM refresh slower than strict spec; verify stability after idling a few minutes on your specific SIMMs (avoid `/R16` on older warm FPM SIMMs).
- **Cirrus MCLK (`/VM54`..`/VM64`):** Official 5424/26/28 rating is 50 MHz (`1Ch`). Raising MCLK to `53.7 MHz` (`/VM54`) crosses Cirrus's `3×T_MCLK + 2ns < 60ns` 33 MHz VLB write threshold; `57.3 MHz` (`/VM57`) is a safe sweet spot with SVGA headroom. Back down 1–2 steps if any pixel snow appears.

## Building from Source

On Windows with **zero external dependencies** (uses built-in PowerShell/C# 16/32-bit x86 assemblers, FAT12 1.44 MB image packer, and full-system hardware/SRAM/fault-injection simulators):

```powershell
.\build.ps1           # Builds ACCTUNE.COM (6,982 B) + runs 59-case emulation test suite
.\build_autotune.ps1  # Builds boot.asm + AUTOTUNE.COM (16,148 B) + pristine AUTOTUNE.IMG (1.44 MB)
.\test_autotune.ps1   # Simulates all 3 progressive rounds, Dword-0 L2 fault, & RESET recovery
```

Or assemble `ACCTUNE.COM` directly with [NASM](https://www.nasm.us/):

```sh
nasm -f bin acctune.asm -o ACCTUNE.COM
```

Expected SHA-256 checksums:

```text
DF22251304B63CA78DA39D1B6B1681C67A0D77B95BF6B4BA07E53C5469E9DBC3  ACCTUNE.COM  (6,982 bytes)
8F284206CE11271EDDC0B8544E8EE3F1AD0E182DCF86D74B766573DFB7FFABDC  AUTOTUNE.COM (16,148 bytes)
B137AE3B50693E2C69F8A52B28041F39DFB157FBBB46E6221CEADE3944A5414D  AUTOTUNE.IMG (1,474,560 bytes)
```

## License

[MIT](LICENSE)
