; ============================================================================
; autotune.asm - PB430 / ACC2168GT L1-only Auto-Tuner v2.0
; ============================================================================
; Runs either:
;   1) Directly from AUTOTUNE.IMG FAT12 boot sector (no MS-DOS needed; uses
;      BIOS INT 10h/13h/16h and atomic fixed-LBA floppy persistence), OR
;   2) As AUTOTUNE.COM from Real-Mode MS-DOS (uses pre-allocated fixed-size
;      AUTOTUNE.STA & RESULTS.TXT with INT 21h AH=68h commit/flush).
;
; Crash/Lockup-Proof Loop Protocol:
;   1. Scrubs ACC2168 and Cirrus VLB VGA to conservative settings before disk I/O.
;   2. Writes pending (Round, Profile, IN_FLIGHT=1) to AUTOTUNE.STA + updates
;      RESULTS.TXT, reads back sectors to force physical write flush, and
;      waits 10 BIOS ticks (~550 ms) for floppy/Gotek settle BEFORE touching
;      any hardware tuning register.
;   3. Applies L1-only settings; never enables external L2 or posted writes.
;   4. Runs progressive 3-round stress + MB/s benchmark (R1 ~2s, R2 ~5.5s,
;      R3 ~14s), scrubs back to stock, records PASS/FAIL + speeds, and loops.
; ============================================================================

bits 16
org 100h

; Disk layout constants on AUTOTUNE.IMG (1.44 MB FAT12)
; Root Dir Entry 0 = Volume Label 'PB430_TUNE' (0 data clusters)
; File 1: AUTOTUNE.COM = LBA 33..66  (34 sectors = 17,408 bytes)
; File 2: AUTOTUNE.STA = LBA 67..68  ( 2 sectors =  1,024 bytes)
; File 3: RESULTS.TXT  = LBA 69..92  (24 sectors = 12,288 bytes)
; File 4: BOOTLOG.TXT  = LBA 93..124 (32 sectors = 16,384 bytes)
; File 5: TUNED.BAT    = LBA 125
; File 6: INSTALL.BAT  = LBA 126
STA_LBA         equ 67
STA_SECS        equ 2
STA_BYTES       equ 1024
TXT_LBA         equ 69
TXT_SECS        equ 24
TXT_BYTES       equ 12288
LOG_LBA         equ 93
LOG_SECS        equ 32
LOG_BYTES       equ 16384
LOG_MAX_LINES   equ 204
BAT_LBA         equ 125

NUM_PROFILES    equ 48
PROF_REC_LEN    equ 24
PROF_NAME       equ 20
PROF_CMD        equ 22

; Profile status codes
ST_UNTESTED     equ 0
ST_PASS_R1      equ 1
ST_PASS_R2      equ 2
ST_PASS_R3      equ 3
ST_FAIL         equ 4
ST_LOCKED       equ 5
ST_SKIP         equ 6

; BSS layout past code/rodata inside 64 KB segment (04600h..0C0FFh)
; (04100h..044FFh in AUTOTUNE.IMG holds pristine FAT0 + ROOT0 sectors for self-heal)
PRISTINE_FAT0   equ 4100h               ; 512 bytes  (4100h..42FFh, file off 16384)
PRISTINE_ROOT0  equ 4300h               ; 512 bytes  (4300h..44FFh, file off 16896)
STATE_BUF       equ 4600h               ; 1024 bytes (4600h..49FFh)
VERIFY_BUF      equ 4A00h               ; 512 bytes  (4A00h..4BFFh)
BAT_BUF         equ 4C00h               ; 512 bytes
COPY_BUF        equ 4E00h               ; 512 bytes
RANK_IDX        equ 5000h               ; 48 bytes
LOG_LINE_TMP    equ 5040h               ; 80 bytes
TXT_BUF         equ 5100h               ; 12288 bytes (5100h..80FFh)
LOG_BUF         equ 8100h               ; 16384 bytes (8100h..C0FFh)

ST_HDR_MAGIC    equ 4600h               ; 6B 'ATST3',0
ST_VER          equ 4606h               ; 1B (3)
ST_PHASE        equ 4608h               ; 1B (1..3, 4=done)
ST_CUR_IDX      equ 4609h               ; 1B (0..47)
ST_IN_FLIGHT    equ 460Ah               ; 1B (0/1)
ST_CIRRUS_OK    equ 460Ch               ; 1B (0/1)
ST_LAST_LOCK    equ 460Dh               ; 1B (FFh or 0..47)
ST_LAST_LRND    equ 460Eh               ; 1B
ST_ARR_STAT     equ 4620h               ; 48B
ST_ARR_DET      equ 4650h               ; 48B
ST_ARR_SCORE    equ 4680h               ; 96B (48 words)
ST_ARR_VRAM     equ 46E0h               ; 96B (48 words, tenths of MiB/s)
ST_ARR_RAM      equ 4740h               ; 96B (48 words)
ST_BOOT_CNT     equ 47A0h               ; 2B
ST_LOG_CNT      equ 47A4h               ; 2B
ST_BOOT_REGS    equ 47C0h               ; 16B (boot snapshot of 00..1Ch)
ST_ARR_ISA      equ 4800h               ; 96B (48 words, thousands of reads/s)
ST_CSUM         equ 49FEh               ; 2B (checksum over 511 words 4600h..49FDh)

start:
        cld
        mov     [boot_drv], dl
        mov     byte [is_dos], 0
        cmp     word [0000h], 20CDh
        jne     init_raw

        ; Running under MS-DOS: verify Real Mode (not V86) and low load segment
        mov     byte [is_dos], 1
        smsw    ax
        test    al, 01h
        jz      dos_rm_ok
        mov     dx, msg_v86_err
        mov     ah, 09h
        int     21h
        mov     ax, 4C03h
        int     21h

dos_rm_ok:
        ; The absolute scratch area is 20000h..7FFFFh, outside this COM segment.
        mov     ax, cs
        cmp     ax, 1000h
        ja      .bad_memory
        cmp     word [0002h], 8000h
        jae     init_common
.bad_memory:
        mov     dx, msg_high_err
        mov     ah, 09h
        int     21h
        mov     ax, 4C04h
        int     21h

init_raw:
        mov     ax, cs
        mov     ds, ax
        mov     es, ax

init_common:
        mov     ax, 0040h
        mov     es, ax
        cmp     word [es:0013h], 512
        jb      bad_hardware
        push    cs
        pop     es
        mov     di, boot_reg_snap
        mov     cx, 16
        cmp     byte [is_dos], 1
        je      .snapshot_dos
        mov     si, 0080h
        rep     movsb
        jmp     .snapshot_ok
.snapshot_dos:
        mov     si, boot_reg_ids
.snapshot_next:
        lodsb
        call    acc_rd
        stosb
        loop    .snapshot_next
.snapshot_ok:
        test    byte [boot_reg_snap + 3], 1
        jnz     bad_hardware

        ; Set standard 80x25 16-color VGA text mode & hide cursor
        mov     ax, 0003h
        int     10h
        mov     ah, 01h
        mov     cx, 2000h
        int     10h

        call    vga_probe
        mov     [cirrus_det], al
        call    scrub_safe_state
        cmp     byte [is_dos], 0
        je      .load
        call    init_dos_paths

.load:
        ; Load or initialize AUTOTUNE.STA (and detect any reset from prior lockup)
        call    load_or_init_state

        ; Show dashboard + 2-second interactive resume countdown (unless already done)
        call    draw_dashboard
        cmp     byte [ST_PHASE], 4
        jae     enter_done_view

        call    boot_countdown
        cmp     al, 'Q'
        je      clean_exit
        cmp     al, 'S'
        jne     chk_boot_l
        mov     word [viewer_buf], TXT_BUF
        mov     word [viewer_len], TXT_BYTES
        call    run_mid_viewer
        cmp     al, 'Q'
        je      clean_exit
        jmp     main_loop
chk_boot_l:
        cmp     al, 'L'
        jne     chk_boot_r
        mov     word [viewer_buf], LOG_BUF
        mov     word [viewer_len], LOG_BYTES
        call    run_mid_viewer
        cmp     al, 'Q'
        je      clean_exit
        jmp     main_loop
chk_boot_r:
        cmp     al, 'R'
        jne     chk_boot_k
        call    confirm_reset_all
        jmp     main_loop
chk_boot_k:
        cmp     al, 'K'
        jne     main_loop
        call    skip_current_manual
        jmp     main_loop

bad_hardware:
        mov     si, msg_hardware
        call    bios_print_z
        cmp     byte [is_dos], 0
        je      halt_spin
        mov     ax, 4C05h
        int     21h

; ============================================================================
; Main Progressive 3-Round Loop
; ============================================================================
main_loop:
        cmp     byte [ST_PHASE], 4
        jae     enter_done_view

        movzx   bx, byte [ST_CUR_IDX]
        cmp     bl, NUM_PROFILES
        jb      ml_check_elig

        ; End of current round -> advance to next round (1 -> 2 -> 3 -> 4=Done)
        inc     byte [ST_PHASE]
        mov     byte [ST_CUR_IDX], 0
        mov     byte [ST_IN_FLIGHT], 0
        cmp     byte [ST_PHASE], 4
        jae     .log_all_done
        mov     si, ev_rnd_adv
        call    log_event_str
        jmp     .rnd_commit
.log_all_done:
        mov     si, ev_all_done
        call    log_event_str
.rnd_commit:
        call    commit_all_to_disk
        call    draw_dashboard
        jmp     main_loop

ml_check_elig:
        call    get_prof_ptr            ; SI = descriptor for BL
        mov     al, [ST_PHASE]          ; AL = round 1..3

        cmp     al, 1
        je      ml_elig_r1
        cmp     al, 2
        je      ml_elig_r2

        ; Round 3: only test profiles 01..47 that passed Round 2
        cmp     bl, 0
        je      ml_advance_no_io
        cmp     byte [ST_ARR_STAT + bx], ST_PASS_R2
        je      ml_run_prof
        jmp     ml_advance_no_io

ml_elig_r2:
        ; Round 2: only test profiles 01..47 that passed Round 1
        cmp     bl, 0
        je      ml_advance_no_io
        cmp     byte [ST_ARR_STAT + bx], ST_PASS_R1
        je      ml_run_prof
        jmp     ml_advance_no_io

ml_elig_r1:
        ; Already tested in Round 1?
        cmp     byte [ST_ARR_STAT + bx], ST_UNTESTED
        jne     ml_advance_no_io
        cmp     byte [cirrus_det], 0
        jne     ml_run_prof
        cmp     word [si + 16], 00FFh
        jne     .no_vga
        cmp     word [si + 18], 00FFh
        je      ml_run_prof
.no_vga:
        mov     byte [ST_ARR_STAT + bx], ST_SKIP
        mov     byte [ST_ARR_DET + bx], 0FFh
        jmp     ml_advance_no_io

; ---- Execute eligible profile BX in Round [ST_PHASE] ----
ml_run_prof:
        ; Poll user keys before starting next profile
        call    poll_action_key
        cmp     al, 'Q'
        je      clean_exit
        cmp     al, 'S'
        jne     .chk_l
        mov     word [viewer_buf], TXT_BUF
        mov     word [viewer_len], TXT_BYTES
        call    summary_viewer
        jmp     main_loop
.chk_l:
        cmp     al, 'L'
        jne     .chk_p
        mov     word [viewer_buf], LOG_BUF
        mov     word [viewer_len], LOG_BYTES
        call    summary_viewer
        jmp     main_loop
.chk_p:
        cmp     al, 'P'
        jne     .chk_r
        call    pause_modal
        cmp     al, 'Q'
        je      clean_exit
        jmp     main_loop
.chk_r:
        cmp     al, 'R'
        jne     .chk_k
        call    confirm_reset_all
        jmp     main_loop
.chk_k:
        cmp     al, 'K'
        jne     .precommit
        call    skip_current_manual
        jmp     main_loop

.precommit:
        ; 1) Ensure safe stock hardware state before disk write
        call    scrub_safe_state

        ; 2) Pre-commit IN_FLIGHT=1 to AUTOTUNE.STA + RESULTS.TXT + BOOTLOG.TXT & settle
        mov     byte [ST_IN_FLIGHT], 1
        call    log_event_precommit
        mov     word [cur_step_str], msg_step0
        call    draw_dashboard
        call    commit_all_to_disk
        mov     cx, 10                  ; ~550 ms floppy/Gotek settle before touching regs!
        call    wait_ticks_plain

        ; #00 records the startup snapshot; #01..#47 run the stress suite.
        movzx   bx, byte [ST_CUR_IDX]
        test    bl, bl
        jnz     .normal_prof
        mov     byte [ST_ARR_STAT], ST_PASS_R3
        jmp     .post_prof

.normal_prof:
        call    exec_profile_test       ; AL = 0 (PASS), 1..6 (FAIL reason), 0FEh (user key)
        cmp     al, 0FEh
        jne     .rec_outcome
        ; User interrupted mid-test: scrub immediately, clear in_flight, re-handle key
        call    scrub_safe_state
        mov     byte [ST_IN_FLIGHT], 0
        call    commit_all_to_disk
        mov     al, [pending_key]
        cmp     al, 'Q'
        je      clean_exit
        cmp     al, 'K'
        jne     .intr_chk_l
        call    skip_current_manual
        jmp     main_loop
.intr_chk_l:
        mov     word [viewer_buf], TXT_BUF
        mov     word [viewer_len], TXT_BYTES
        cmp     al, 'L'
        jne     .intr_sum
        mov     word [viewer_buf], LOG_BUF
        mov     word [viewer_len], LOG_BYTES
.intr_sum:
        call    run_mid_viewer
        cmp     al, 'Q'
        je      clean_exit
        jmp     main_loop

.rec_outcome:
        push    ax                      ; save AL = fail subtest (0 = PASS)
        call    scrub_safe_state        ; ALWAYS restore safe stock BEFORE disk I/O!
        pop     ax

        movzx   bx, byte [ST_CUR_IDX]
        cmp     al, 0
        jne     .prof_failed

        ; Passed current round! ST_PASS_R1(1), ST_PASS_R2(2), or ST_PASS_R3(3)
        mov     ah, [ST_PHASE]
        mov     [ST_ARR_STAT + bx], ah
        mov     byte [ST_ARR_DET + bx], 0
        call    log_event_pass
        jmp     .post_prof

.prof_failed:
        mov     byte [ST_ARR_STAT + bx], ST_FAIL
        mov     ah, [ST_PHASE]
        shl     ah, 4
        or      al, ah
        mov     [ST_ARR_DET + bx], al
        call    log_event_fail

.post_prof:
        call    scrub_safe_state
        mov     byte [ST_IN_FLIGHT], 0
        mov     word [cur_step_str], msg_step_ok
        inc     byte [ST_CUR_IDX]
        call    commit_all_to_disk
        call    draw_dashboard
        jmp     main_loop

ml_advance_no_io:
        inc     byte [ST_CUR_IDX]
        jmp     main_loop

enter_done_view:
        call    scrub_safe_state
        call    export_winner
        call    commit_all_to_disk
        mov     word [viewer_buf], TXT_BUF
        mov     word [viewer_len], TXT_BYTES
.done_loop:
        call    summary_viewer
        cmp     al, 'Q'
        je      clean_exit
        cmp     al, 'R'
        jne     .done_loop              ; Esc/Enter stays in Complete Viewer; [R] retests, [Q] exits
        call    confirm_reset_all
        cmp     byte [ST_PHASE], 1
        je      main_loop
        jmp     .done_loop

clean_exit:
        call    scrub_safe_state
        mov     ax, 0003h
        int     10h
        cmp     byte [is_dos], 1
        je      exit_to_dos

        mov     si, msg_halted
        call    bios_print_z
halt_spin:
        sti
        hlt
        jmp     halt_spin

exit_to_dos:
        mov     dx, msg_dos_done
        mov     ah, 09h
        int     21h
        mov     ax, 4C00h
        int     21h

acc_rd:
        cli
        out     0F2h, al
        out     0EDh, al
        in      al, 0F3h
        sti
        ret

acc_wr:
        cli
        out     0F2h, al
        out     0EDh, al
        mov     al, ah
        out     0F3h, al
        out     0EDh, al
        sti
        ret

l1_on:
        cli
        wbinvd
        mov     eax, cr0
        and     eax, 9FFFFFFFh
        mov     cr0, eax
        push    es
        mov     ax, 0040h
        mov     es, ax
        or      byte [es:00BBh], 80h
        pop     es
        sti
        ret

scrub_safe_state:
        pusha
        mov     si, safe_slots
        mov     cx, 8
.acc:
        lodsb
        mov     dl, al
        call    acc_rd
        and     al, [si]
        or      al, [si + 1]
        add     si, 2
        mov     ah, al
        mov     al, dl
        call    acc_wr
        loop    .acc
        cmp     byte [cirrus_det], 0
        je      .l1
        mov     al, 16h
        mov     bx, 3FC0h
        call    vga_rmw
        mov     al, 1Fh
        mov     bx, 0C01Ch
        call    vga_rmw
.l1:
        call    l1_on
        popa
        ret

vga_probe:
        cli
        mov     dx, 03C4h
        in      al, dx
        mov     bl, al
        mov     al, 06h
        out     dx, al
        inc     dx
        in      al, dx
        mov     bh, al
        xor     al, al
        out     dx, al
        out     0EDh, al
        in      al, dx
        cmp     al, 0Fh
        jne     .no_cir
        mov     al, 12h
        out     dx, al
        out     0EDh, al
        in      al, dx
        cmp     al, 12h
        jne     .no_cir
        mov     al, 1
        jmp     .vp_out
.no_cir:
        mov     al, bh
        out     dx, al
        xor     al, al
.vp_out:
        mov     bh, al
        dec     dx
        mov     al, bl
        out     dx, al
        sti
        mov     al, bh
        ret

vga_rmw:
        cli
        push    ax
        mov     dx, 03C4h
        in      al, dx
        mov     ch, al
        mov     al, 06h
        out     dx, al
        inc     dx
        mov     al, 12h
        out     dx, al
        out     0EDh, al
        dec     dx
        pop     ax
        out     dx, al
        inc     dx
        in      al, dx
        and     al, bh
        or      al, bl
        out     dx, al
        out     0EDh, al
        dec     dx
        mov     al, ch
        out     dx, al
        sti
        ret

; ============================================================================
; Cacheless profile execution, stress and benchmarking
; ============================================================================

; ---- exec_profile_test: apply profile BX, run 6-stage progressive stress + bench ----
; Returns AL = 0 (PASS), 1..6 (FAIL subtest code), or 0FEh (user key interrupt)
exec_profile_test:
        movzx   bx, byte [ST_CUR_IDX]
        call    get_prof_ptr

        ; Determine progressive iteration counts from ST_PHASE (1, 2, or 3)
        mov     word [stress_passes], 2
        mov     word [retain_ticks], 3  ; ~165 ms
        mov     word [bench_ticks], 4   ; ~220 ms per sub-bench
        cmp     byte [ST_PHASE], 1
        je      .iters_set
        mov     word [stress_passes], 5
        mov     word [retain_ticks], 10 ; ~550 ms
        mov     word [bench_ticks], 4
        cmp     byte [ST_PHASE], 2
        je      .iters_set
        mov     word [stress_passes], 12
        mov     word [retain_ticks], 27 ; ~1.5 s
        mov     word [bench_ticks], 8   ; ~440 ms high-precision final pass
.iters_set:

        ; ---- Subtest 1: Apply boot-relative ACCTUNE masks and check timer I/O ----
        mov     word [cur_step_str], msg_step1
        call    update_step_banner
        mov     di, profile_slots
        mov     cx, 8
.apply:
        movzx   bx, byte [di + 1]
        mov     ah, [ST_BOOT_REGS + bx]
        and     ah, [si]
        or      ah, [si + 1]
        mov     al, [di]
        call    acc_wr
        add     si, 2
        add     di, 2
        loop    .apply
        cmp     byte [cirrus_det], 0
        je      .isa
        mov     al, 16h
        mov     bl, 0C0h
        and     bl, [si]
        or      bl, [si + 1]
        mov     bh, 3Fh
        push    si
        call    vga_rmw
        pop     si
        mov     al, 1Fh
        mov     bl, 1Ch
        and     bl, [si + 2]
        or      bl, [si + 3]
        mov     bh, 0C0h
        call    vga_rmw
.isa:
        call    stress_isa
        jnc     .subtest2
        mov     al, 1
        ret

        ; ---- Subtest 2: 384 KB Burst + Mixed-Width RMW Stress (2000h..7000h) ----
.subtest2:
        mov     word [cur_step_str], msg_step2
        call    update_step_banner

        mov     word [cur_pass_no], 1
        mov     cx, [stress_passes]
.s2_pass:
        push    cx
        call    poll_abort_key
        jc      .abort_pop1

        mov     edx, 9E3779B9h
        movzx   eax, cx
        xor     edx, eax
        call    stress_burst_384k
        jc      .fail2_pop1

        inc     word [cur_pass_no]
        pop     cx
        loop    .s2_pass
        jmp     .subtest3

.abort_pop1:
        pop     cx
        mov     al, 0FEh
        ret
.fail2_pop1:
        pop     cx
        mov     al, 2                   ; Subtest 2 FAIL: Burst / RMW data error
        ret

        ; ---- Subtest 3: 128K/256K Alias Eviction + Cross-Page Read-Around-Write ----
.subtest3:
        mov     word [cur_step_str], msg_step3
        call    update_step_banner

        mov     word [cur_pass_no], 1
        mov     cx, [stress_passes]
.s3_pass:
        push    cx
        call    poll_abort_key
        jc      .abort_pop1

        call    stress_evict_and_raw
        jc      .fail3_pop1
        inc     word [cur_pass_no]
        pop     cx
        loop    .s3_pass
        jmp     .subtest4

.fail3_pop1:
        pop     cx
        mov     al, 3                   ; Subtest 3 FAIL: Tag Evict / Posted-Write RAW
        ret

        ; ---- Subtest 4: Dynamic Cross-Segment Code-Fetch Verification ----
.subtest4:
        mov     word [cur_step_str], msg_step4
        call    update_step_banner

        mov     word [cur_pass_no], 1
        mov     cx, [stress_passes]
.s4_pass:
        push    cx
        call    stress_code_fetch
        jc      .fail4_pop1
        inc     word [cur_pass_no]
        pop     cx
        loop    .s4_pass
        jmp     .subtest5

.fail4_pop1:
        pop     cx
        mov     al, 4                   ; Subtest 4 FAIL: Code-fetch / I-cache corruption
        ret

        ; ---- Subtest 5: VLB Video RAM Stress + DRAM Refresh Retention Hold ----
.subtest5:
        mov     word [cur_step_str], msg_step5
        call    update_step_banner

        call    stress_vlb_vram
        jnc     .s5_retain
        mov     al, 5                   ; Subtest 5 FAIL: VLB VRAM miscompare
        ret

.s5_retain:
        ; Seed LFSR across all 384 KB, hold for retain_ticks, then re-verify every dword
        mov     edx, 0A5C35A3Ch
        call    seed_lfsr_384k

        mov     cx, [retain_ticks]
        call    wait_ticks_abortable
        jnc     .s5_verify
        mov     al, 0FEh
        ret

.s5_verify:
        mov     edx, 0A5C35A3Ch
        call    verify_lfsr_384k
        jnc     .subtest6
        mov     al, 6                   ; Subtest 6 FAIL: DRAM Refresh retention drop
        ret

        ; ---- Subtest 6: Precision Tick-Synchronized Throughput Benchmark ----
.subtest6:
        mov     word [cur_step_str], msg_step6
        call    update_step_banner

        call    run_benchmarks
        xor     al, al                  ; AL = 0 -> PASS!
        ret

; ============================================================================
; Stress & Benchmark Kernels
; ============================================================================

; Latch PIT channel 0 without changing its mode or programming a DMA channel.
stress_isa:
        xor     bx, bx
        mov     cx, 512
.check:
        pushf
        cli
        xor     al, al
        out     43h, al
        in      al, 40h
        mov     ah, al
        in      al, 40h
        popf
        cmp     ax, dx
        je      .same
        inc     bx
.same:
        mov     dx, ax
        in      al, 61h
        loop    .check
        cmp     bx, 2
        ret

; ---- stress_burst_384k: write + RMW + verify 384 KB (2000h..7000h) ----
; Input: EDX = seed. Returns CF=1 on any bit mismatch.
stress_burst_384k:
        push    ds
        push    es
        mov     [lfsr_seed], edx

        ; Pass A: fill 6 x 64 KB segments with alternating polarity LFSR dwords
        mov     bx, 2000h
        mov     ebp, edx
.fill_seg:
        mov     ax, bx
        mov     si, lbl_fill
        call    update_live_hw
        mov     es, bx
        xor     di, di
        mov     cx, 4000h               ; 16,384 dwords = 64 KB
.fill_dw:
        imul    ebp, ebp, 019660Dh
        add     ebp, 3C6EF35Fh
        mov     eax, ebp
        test    di, 04h
        jz      .st_dw
        not     eax                     ; opposite bus polarity on odd dwords!
.st_dw:
        mov     [es:di], eax
        add     di, 4
        test    cx, 0FFFh
        jnz     .nx_fdw
        call    pulse_hb
.nx_fdw:
        dec     cx
        jnz     .fill_dw
        add     bx, 1000h
        cmp     bx, 8000h
        jb      .fill_seg

        ; Pass B: byte & word Read-Modify-Write every 64 bytes, then verify full 384 KB
        mov     bx, 2000h
.rmw_seg:
        mov     ax, bx
        mov     si, lbl_rmw
        call    update_live_hw
        call    pulse_hb
        mov     ds, bx
        xor     si, si
.rmw_lp:
        xor     byte [si + 1], 5Ah
        xor     word [si + 2], 0A53Ch
        add     si, 64
        jnz     .rmw_lp
        add     bx, 1000h
        cmp     bx, 8000h
        jb      .rmw_seg

        ; Verify all 6 x 64 KB segments match expected LFSR + RMW mutations
        mov     bx, 2000h
        mov     ebp, [cs:lfsr_seed]
.ver_seg:
        mov     ax, bx
        mov     si, lbl_ver
        call    update_live_hw
        mov     ds, bx
        xor     si, si
        mov     cx, 4000h
.ver_dw:
        imul    ebp, ebp, 019660Dh
        add     ebp, 3C6EF35Fh
        mov     eax, ebp
        test    si, 04h
        jz      .chk_rmw_adj
        not     eax
.chk_rmw_adj:
        mov     dx, si
        and     dx, 003Fh
        jnz     .do_cmp
        xor     eax, 0A53C5A00h         ; matches byte [si+1]^=5Ah & word [si+2]^=A53Ch!
.do_cmp:
        cmp     [si], eax
        jne     .sb_mismatch
        add     si, 4
        test    cx, 0FFFh
        jnz     .nx_vdw
        call    pulse_hb
.nx_vdw:
        dec     cx
        jnz     .ver_dw
        add     bx, 1000h
        cmp     bx, 8000h
        jb      .ver_seg

        pop     es
        pop     ds
        clc
        ret

.sb_mismatch:
        pop     es
        pop     ds
        stc
        ret

; ---- stress_evict_and_raw: 128K/256K strides + cross-page read-after-write ----
stress_evict_and_raw:
        push    ds
        push    es
        mov     ax, 2000h
        mov     ds, ax
        mov     ax, 4000h               ; +128 KB stride
        mov     es, ax
        xor     esi, esi
        mov     cx, 1000h               ; 4,096 lines x 16B = full 64 KB index sweep
.ev_lp:
        mov     eax, 13579BDFh
        xor     eax, esi
        mov     ebx, 0ECA86420h
        xor     ebx, esi

        ; Write to 2000:SI, immediately write 4000:(SI^0800h) (cross DRAM page!),
        ; read back 2000:SI, write 6000:SI (+256 KB), verify both 2000:SI & 4000:(SI^0800h)
        mov     [si], eax
        mov     di, si
        xor     di, 0800h               ; different 2 KB FPM DRAM row -> forces RAS precharge + RAW!
        mov     [es:di], ebx
        mov     edx, [si]
        cmp     edx, eax
        jne     .ev_fail

        push    ds
        mov     dx, 6000h
        mov     ds, dx
        mov     dword [si], 0F00DCAFEh  ; evict 128K/256K cache line!
        pop     ds

        cmp     [si], eax
        jne     .ev_fail
        cmp     [es:di], ebx
        jne     .ev_fail

        test    cx, 00FFh
        jnz     .ev_nhb
        push    si
        mov     ax, si
        mov     si, lbl_evict
        call    update_live_hw
        call    pulse_hb
        pop     si
.ev_nhb:
        add     si, 16
        dec     cx
        jnz     .ev_lp

        pop     es
        pop     ds
        clc
        ret

.ev_fail:
        pop     es
        pop     ds
        stc
        ret

; ---- stress_code_fetch: emit & execute FAR thunks across 3000h, 5000h, 7000h ----
stress_code_fetch:
        push    es
        mov     bx, 3000h
.cf_seg:
        mov     ax, bx
        mov     si, lbl_thunk
        call    update_live_hw
        call    pulse_hb
        mov     es, bx
        xor     di, di
        mov     cx, 64
.cf_off:
        ; Emit: 66 05 <imm32> (ADD EAX, imm32) + CB (RETF) = 7 bytes at ES:DI
        mov     byte [es:di], 66h
        mov     byte [es:di + 1], 05h
        movzx   edx, bx
        shl     edx, 12
        movzx   eax, di
        xor     edx, eax
        add     edx, 12345678h
        mov     [es:di + 2], edx
        mov     byte [es:di + 6], 0CBh

        mov     [thunk_ptr], di
        mov     [thunk_ptr + 2], bx
        mov     eax, 89ABCDEFh
        mov     ebp, eax
        add     ebp, edx
        push    bx
        push    cx
        push    di
        call    far [cs:thunk_ptr]
        pop     di
        pop     cx
        pop     bx
        cmp     eax, ebp
        jne     .cf_fail

        add     di, 37                  ; odd stride crosses 4B & 16B cache line boundaries!
        dec     cx
        jnz     .cf_off

        add     bx, 2000h
        cmp     bx, 7000h
        jbe     .cf_seg

        pop     es
        clc
        ret

.cf_fail:
        pop     es
        stc
        ret

; ---- stress_vlb_vram: test off-screen Cirrus VLB RAM at BA00:0000..1FFF (8 KB) ----
stress_vlb_vram:
        push    es
        mov     ax, 0BA00h
        mov     es, ax
        mov     edx, 5A3CC3A5h
        mov     word [cur_pass_no], 1
        mov     cx, [stress_passes]
.vv_pass:
        mov     ax, cx
        mov     si, lbl_vlb
        call    update_live_hw
        call    pulse_hb
        xor     di, di
        mov     bx, 0800h               ; 2,048 dwords = 8 KB
        mov     eax, edx
.vv_wr:
        rol     eax, 7
        add     eax, 10203041h
        mov     [es:di], eax
        add     di, 4
        dec     bx
        jnz     .vv_wr

        xor     di, di
        mov     bx, 0800h
        mov     eax, edx
.vv_rd:
        rol     eax, 7
        add     eax, 10203041h
        cmp     [es:di], eax
        jne     .vv_fail
        add     di, 4
        dec     bx
        jnz     .vv_rd

        add     edx, 11111111h
        inc     word [cur_pass_no]
        loop    .vv_pass

        pop     es
        clc
        ret
.vv_fail:
        pop     es
        stc
        ret

; ---- seed_lfsr_384k & verify_lfsr_384k (for slow-refresh retention test) ----
seed_lfsr_384k:
        push    es
        mov     bx, 2000h
        mov     ebp, edx
.sl_seg:
        mov     ax, bx
        mov     si, lbl_seed
        call    update_live_hw
        call    pulse_hb
        mov     es, bx
        xor     di, di
        mov     cx, 4000h
.sl_dw:
        imul    ebp, ebp, 019660Dh
        add     ebp, 3C6EF35Fh
        mov     [es:di], ebp
        add     di, 4
        dec     cx
        jnz     .sl_dw
        add     bx, 1000h
        cmp     bx, 8000h
        jb      .sl_seg
        pop     es
        ret

verify_lfsr_384k:
        push    ds
        mov     bx, 2000h
        mov     ebp, edx
.vl_seg:
        mov     ax, bx
        mov     si, lbl_rver
        call    update_live_hw
        call    pulse_hb
        mov     ds, bx
        xor     si, si
        mov     cx, 4000h
.vl_dw:
        imul    ebp, ebp, 019660Dh
        add     ebp, 3C6EF35Fh
        cmp     [si], ebp
        jne     .vl_bad
        add     si, 4
        dec     cx
        jnz     .vl_dw
        add     bx, 1000h
        cmp     bx, 8000h
        jb      .vl_seg
        pop     ds
        clc
        ret
.vl_bad:
        pop     ds
        stc
        ret

; ---- Measure ISA I/O, 384 KB DRAM streaming R/W and VLB VRAM R/W ----
; Formula: rate_x10 (0.1 MiB/s) = (blocks_4k * 71119) / (ticks * 100000)
run_benchmarks:
        push    ds
        push    es

        ; 1) Port 61h reads, in blocks of 256.
        xor     ax, ax
        mov     si, lbl_bisa
        call    update_live_hw
        call    pulse_hb
        mov     cx, [bench_ticks]
        call    sync_bda_tick           ; EAX = fresh tick start
        mov     ebx, eax
        movzx   edx, cx
        add     ebx, edx                ; EBX = target end tick
        xor     ebp, ebp
        mov     ax, 0040h
        mov     es, ax
.isa_blk:
        mov     cx, 64
.isa_in:
        in      al, 61h
        in      al, 61h
        in      al, 61h
        in      al, 61h
        loop    .isa_in
        inc     ebp
        cmp     [es:006Ch], ebx
        jb      .isa_blk

        imul    eax, ebp, 4661          ; 256 * 18.2065 BIOS ticks/sec
        movzx   ecx, word [bench_ticks]
        imul    ecx, ecx, 1000
        xor     edx, edx
        div     ecx
        mov     [tmp_isa_kops], ax

        ; 2) 384 KB DRAM streaming R/W (cycles 2000h..7000h).
        xor     ax, ax
        mov     si, lbl_b384
        call    update_live_hw
        call    pulse_hb
        mov     cx, [bench_ticks]
        call    sync_bda_tick
        mov     ebx, eax
        movzx   edx, cx
        add     ebx, edx
        xor     ebp, ebp
        mov     ax, 0040h
        mov     es, ax
        mov     dx, 2000h
        mov     ds, dx
        xor     si, si
.b384_blk:
        mov     cx, 128
.b384_in:
        mov     eax, [si]
        mov     edi, [si + 4]
        mov     [si + 8], eax
        mov     [si + 12], edi
        mov     eax, [si + 16]
        mov     edi, [si + 20]
        mov     [si + 24], eax
        mov     [si + 28], edi
        add     si, 32
        dec     cx
        jnz     .b384_in
        cmp     si, 0
        jne     .b384_cnt
        mov     dx, ds
        add     dx, 1000h
        cmp     dx, 8000h
        jb      .b384_ds
        mov     dx, 2000h
.b384_ds:
        mov     ds, dx
.b384_cnt:
        inc     ebp
        cmp     [es:006Ch], ebx
        jb      .b384_blk

        mov     ax, cs
        mov     ds, ax
        mov     eax, ebp
        movzx   ecx, word [bench_ticks]
        call    blocks_to_mbs10
        mov     [tmp_ram_mbs], ax

        ; 3) VLB VRAM R/W through the off-screen text aperture.
        mov     ax, [tmp_ram_mbs]
        mov     si, lbl_bvlb
        call    update_live_hw
        call    pulse_hb
        mov     cx, [bench_ticks]
        shr     cx, 1
        jnz     .bv_go
        mov     cx, 1
.bv_go:
        mov     [tmp_vticks], cx
        call    sync_bda_tick
        mov     ebx, eax
        movzx   edx, cx
        add     ebx, edx
        xor     ebp, ebp
        mov     ax, 0BA00h
        mov     ds, ax
        mov     ax, 0040h
        mov     es, ax
        mov     eax, 55AA33CCh
.bv_blk:
        xor     si, si
        mov     cx, 256                 ; 256 * 16B = 4,096 bytes
.bv_in:
        mov     edx, [si]
        mov     [si + 4], edx
        mov     edx, [si + 8]
        mov     [si + 12], edx
        add     si, 16
        dec     cx
        jnz     .bv_in
        inc     ebp
        cmp     [es:006Ch], ebx
        jb      .bv_blk

        mov     ax, cs
        mov     ds, ax
        mov     es, ax
        mov     eax, ebp
        movzx   ecx, word [tmp_vticks]
        call    blocks_to_mbs10
        mov     [tmp_vram_mbs], ax

        ; Store speeds & compute Composite % Score vs #01 Stock Baseline
        movzx   bx, byte [ST_CUR_IDX]
        shl     bx, 1
        mov     ax, [tmp_isa_kops]
        mov     [ST_ARR_ISA + bx], ax
        mov     ax, [tmp_vram_mbs]
        mov     [ST_ARR_VRAM + bx], ax
        mov     ax, [tmp_ram_mbs]
        mov     [ST_ARR_RAM + bx], ax

        ; Normalize each metric to the same-round #01 result before weighting.
        xor     bp, bp
        movzx   eax, word [ST_ARR_RAM + bx]
        movzx   ecx, word [ST_ARR_RAM + 2]
        imul    eax, eax, 600
        call    .ratio
        movzx   eax, word [ST_ARR_VRAM + bx]
        movzx   ecx, word [ST_ARR_VRAM + 2]
        imul    eax, eax, 250
        call    .ratio
        movzx   eax, word [ST_ARR_ISA + bx]
        movzx   ecx, word [ST_ARR_ISA + 2]
        imul    eax, eax, 150
        call    .ratio
        mov     [ST_ARR_SCORE + bx], bp
        pop     es
        pop     ds
        ret
.ratio:
        test    ecx, ecx
        jz      .ratio_done
        xor     edx, edx
        div     ecx
        add     bp, ax
.ratio_done:
        ret

; EAX = blocks, ECX = ticks -> AX = (blocks * 71119) / (ticks * 100000)
blocks_to_mbs10:
        cmp     eax, 55000
        jbe     .btm_mul
        mov     eax, 55000
.btm_mul:
        mov     edx, 71119
        mul     edx                     ; EDX:EAX = blocks * 71119
        imul    ecx, ecx, 100000
        div     ecx
        ret

sync_bda_tick:
        push    es
        mov     ax, 0040h
        mov     es, ax
        sti
        mov     edx, [es:006Ch]
.wt_edge:
        mov     eax, [es:006Ch]
        cmp     eax, edx
        je      .wt_edge
        pop     es
        ret

wait_ticks_plain:
        cmp     cx, 0
        je      .wtp_ret
        push    es
        mov     ax, 0040h
        mov     es, ax
        sti
.wtp_1:
        mov     ax, cx
        push    si
        mov     si, lbl_settle
        call    update_live_hw
        call    pulse_hb
        pop     si
        mov     edx, [es:006Ch]
.wtp_w:
        cmp     [es:006Ch], edx
        je      .wtp_w
        loop    .wtp_1
        pop     es
.wtp_ret:
        ret

wait_ticks_abortable:
        cmp     cx, 0
        je      .wta_ok
        push    es
        mov     ax, 0040h
        mov     es, ax
        sti
.wta_1:
        mov     ax, cx
        push    si
        mov     si, lbl_hold
        call    update_live_hw
        call    pulse_hb
        pop     si
        mov     edx, [es:006Ch]
.wta_w:
        call    poll_abort_key
        jc      .wta_ab
        cmp     [es:006Ch], edx
        je      .wta_w
        loop    .wta_1
        pop     es
.wta_ok:
        clc
        ret
.wta_ab:
        pop     es
        stc
        ret

; ============================================================================
; Persistent state checksum
calc_state_csum:
        mov     si, STATE_BUF
        mov     cx, 511                 ; words 0..510 (bytes 0..1021)
        mov     dx, 5A3Ch
.cs_lp:
        lodsw
        rol     dx, 3
        xor     dx, ax
        add     dx, 1021h
        loop    .cs_lp
        mov     ax, dx
        ret

init_fresh_state:
        mov     di, STATE_BUF
        mov     cx, 512                 ; 1,024 bytes
        xor     ax, ax
        rep     stosw

        ; Copy cold-boot 16-register snapshot into STATE_BUF
        mov     si, boot_reg_snap
        mov     di, ST_BOOT_REGS
        mov     cx, 16
        rep     movsb

        call    clear_log_buf

        mov     dword [ST_HDR_MAGIC], 54535441h ; 'ATST'
        mov     word [ST_HDR_MAGIC + 4], 0033h
        mov     byte [ST_VER], 3
        mov     byte [export_status], 0
        mov     byte [ST_PHASE], 1
        mov     byte [ST_CUR_IDX], 0
        mov     byte [ST_IN_FLIGHT], 0
        mov     al, [cirrus_det]
        mov     [ST_CIRRUS_OK], al
        mov     byte [ST_LAST_LOCK], 0FFh
        mov     word [ST_BOOT_CNT], 1
        mov     word [ST_LOG_CNT], 0
        mov     si, ev_fresh_boot
        call    log_event_str
        call    calc_state_csum
        mov     [ST_CSUM], ax
        call    build_no_winner
        call    clear_floppy_batch
        jc      disk_failure
        ret

clear_log_buf:
        mov     di, LOG_BUF
        mov     dx, LOG_MAX_LINES
.cl_ln:
        mov     cx, 78
        mov     al, ' '
        rep     stosb
        mov     al, 0Dh
        stosb
        mov     al, 0Ah
        stosb
        dec     dx
        jnz     .cl_ln
        mov     cx, 62
        mov     al, ' '
        rep     stosb
        mov     al, 0Dh
        stosb
        mov     al, 0Ah
        stosb
        ret

load_or_init_state:
        call    clear_log_buf
        cmp     byte [is_dos], 1
        je      .dos_load

        ; Raw floppy mode: if AUTOTUNE.STA/RESULTS.TXT/BOOTLOG.TXT were deleted in Windows,
        ; self-heal FAT12 directory + FAT sectors and start a fresh sweep!
        cmp     byte [PRISTINE_FAT0], 0F0h
        jne     .rd_raw_sta
        mov     ax, 19
        mov     bx, VERIFY_BUF
        call    raw_read_sec
        jc      .rd_raw_sta
        cmp     byte [VERIFY_BUF + 64], 'A'     ; Entry 2: AUTOTUNE.STA
        jne     .heal_fresh
        cmp     byte [VERIFY_BUF + 96], 'R'     ; Entry 3: RESULTS.TXT
        jne     .heal_fresh
        cmp     byte [VERIFY_BUF + 128], 'B'    ; Entry 4: BOOTLOG.TXT
        jne     .heal_fresh
        cmp     byte [VERIFY_BUF + 160], 'T'    ; Entry 5: TUNED.BAT
        je      .rd_raw_sta
.heal_fresh:
        call    restore_fat12_hdrs
        jmp     .fresh

.rd_raw_sta:
        ; Read 2 sectors at STA_LBA into STATE_BUF and LOG_LBA.. into LOG_BUF
        mov     ax, STA_LBA
        mov     bx, STATE_BUF
        call    raw_read_sec
        jc      .fresh
        mov     ax, STA_LBA + 1
        mov     bx, STATE_BUF + 512
        call    raw_read_sec
        jc      .fresh
        mov     cx, LOG_SECS
        mov     bp, LOG_LBA
        mov     bx, LOG_BUF
.rd_log:
        push    cx
        mov     ax, bp
        call    raw_read_sec
        inc     bp
        add     bx, 512
        pop     cx
        loop    .rd_log
        jmp     .validate

.dos_load:
        mov     dx, fn_sta
        mov     ax, 3D00h               ; open read-only
        int     21h
        jc      .dos_prealloc
        mov     bx, ax
        mov     dx, STATE_BUF
        mov     cx, STA_BYTES
        mov     ah, 3Fh
        int     21h
        pushf
        push    ax
        mov     ah, 3Eh
        int     21h
        pop     ax
        popf
        jc      .dos_prealloc
        cmp     ax, STA_BYTES
        jne     .dos_prealloc

        mov     dx, fn_log
        mov     ax, 3D00h
        int     21h
        jc      .validate
        mov     bx, ax
        mov     dx, LOG_BUF
        mov     cx, LOG_BYTES
        mov     ah, 3Fh
        int     21h
        mov     ah, 3Eh
        int     21h
        jmp     .validate

.dos_prealloc:
.fresh:
        call    init_fresh_state
        call    commit_all_to_disk
        ret

.validate:
        cmp     dword [ST_HDR_MAGIC], 54535441h
        jne     .fresh
        cmp     word [ST_HDR_MAGIC + 4], 0033h
        jne     .fresh
        call    calc_state_csum
        cmp     ax, [ST_CSUM]
        jne     .fresh

        mov     si, ST_BOOT_REGS
        mov     di, boot_reg_snap
        mov     cx, 16
        rep     movsb

        ; Valid saved state! Increment boot counter & check if prior run LOCKED!
        inc     word [ST_BOOT_CNT]
        mov     al, [cirrus_det]
        mov     [ST_CIRRUS_OK], al

        cmp     byte [ST_IN_FLIGHT], 0
        jne     .was_locked
        mov     si, ev_resumed_boot
        call    log_event_str
        jmp     .save_boot_inc

.was_locked:
        ; Prior profile locked up -> mark LOCKED@(ST_PHASE), log prominently, & advance!
        movzx   bx, byte [ST_CUR_IDX]
        cmp     bl, NUM_PROFILES
        jae     .clr_inflight
        mov     byte [ST_ARR_STAT + bx], ST_LOCKED
        mov     al, [ST_PHASE]
        mov     [ST_LAST_LRND], al
        mov     [ST_LAST_LOCK], bl
        shl     al, 4
        or      al, 07h
        mov     [ST_ARR_DET + bx], al
        call    log_event_locked
        inc     byte [ST_CUR_IDX]
.clr_inflight:
        mov     byte [ST_IN_FLIGHT], 0

.save_boot_inc:
        call    commit_all_to_disk
        ret

; ---- commit_all_to_disk: recompute checksum, format RESULTS.TXT, write STA+TXT+LOG ----
commit_all_to_disk:
        pusha
        call    calc_state_csum
        mov     [ST_CSUM], ax
        call    build_results_txt

        cmp     byte [is_dos], 1
        je      .dos_commit

        ; Raw INT 13h: write 2-sector AUTOTUNE.STA + read-back verify both sectors
        mov     ax, STA_LBA
        mov     bx, STATE_BUF
        call    raw_write_and_verify
        jc      disk_failure
        mov     ax, STA_LBA + 1
        mov     bx, STATE_BUF + 512
        call    raw_write_and_verify
        jc      disk_failure

        ; Write RESULTS.TXT (24 sectors) + read-back verify last sector
        mov     cx, TXT_SECS
        mov     bp, TXT_LBA
        mov     bx, TXT_BUF
.wr_txt:
        push    cx
        mov     ax, bp
        call    raw_write_sec
        jc      disk_failure
        inc     bp
        add     bx, 512
        pop     cx
        loop    .wr_txt

        ; Write BOOTLOG.TXT active sectors (or full wipe on fresh/reset)
        mov     ax, [ST_LOG_CNT]
        cmp     ax, 2
        jbe     .wr_log_full
        cmp     ax, LOG_MAX_LINES
        jae     .wr_log_full
        imul    ax, ax, 80
        add     ax, 511
        shr     ax, 9
        jnz     .wr_log_go
        inc     ax
        jmp     .wr_log_go
.wr_log_full:
        mov     ax, LOG_SECS
.wr_log_go:
        mov     cx, ax
        mov     bp, LOG_LBA
        mov     bx, LOG_BUF
.wr_log:
        push    cx
        mov     ax, bp
        call    raw_write_sec
        jc      disk_failure
        inc     bp
        add     bx, 512
        pop     cx
        loop    .wr_log

        mov     ax, TXT_LBA + TXT_SECS - 1
        mov     bx, VERIFY_BUF
        call    raw_read_sec
        jc      disk_failure
        mov     si, TXT_BUF + TXT_BYTES - 512
        mov     di, VERIFY_BUF
        mov     cx, 512
        repe    cmpsb
        jne     disk_failure
        popa
        ret

.dos_commit:
        call    dos_commit_state
        popa
        ret

dos_commit_state:
        mov     dx, fn_sta
        mov     si, STATE_BUF
        mov     cx, STA_BYTES
        call    dos_update_file
        jc      disk_failure
        mov     dx, fn_txt
        mov     si, TXT_BUF
        mov     cx, TXT_BYTES
        call    dos_update_file
        jc      disk_failure
        mov     dx, fn_log
        mov     si, LOG_BUF
        mov     cx, LOG_BYTES
        call    dos_update_file
        jc      disk_failure
        ret

disk_failure:
        mov     ax, 0003h
        int     10h
        mov     si, msg_disk_failure
        call    bios_print_z
        cmp     byte [is_dos], 0
        je      halt_spin
        mov     ax, 4C06h
        int     21h

; ---- Raw BIOS INT 13h Sector Read/Write (1.44 MB CHS: 18 spt, 2 heads) ----
; AX = LBA, ES:BX = buffer
lba_to_chs:
        push    bx
        xor     dx, dx
        mov     bx, 18
        div     bx                      ; AX = track_idx, DX = sec_0based
        mov     cl, dl
        inc     cl                      ; CL = sector 1..18
        xor     dx, dx
        mov     bx, 2
        div     bx                      ; AX = cylinder, DX = head
        mov     ch, al
        mov     dh, dl
        mov     dl, [boot_drv]
        pop     bx
        ret

raw_read_sec:
        pusha
        call    pulse_hb
        mov     [io_lba], ax
        mov     [io_buf], bx
        mov     si, 4
.rr_try:
        mov     ax, [io_lba]
        mov     bx, [io_buf]
        call    lba_to_chs
        mov     ax, 0201h
        int     13h
        jnc     .rr_ok
        xor     ax, ax
        mov     dl, [boot_drv]
        int     13h
        dec     si
        jnz     .rr_try
        popa
        stc
        ret
.rr_ok:
        popa
        clc
        ret

raw_write_sec:
        pusha
        call    pulse_hb
        mov     [io_lba], ax
        mov     [io_buf], bx
        mov     si, 4
.rw_try:
        mov     ax, [io_lba]
        mov     bx, [io_buf]
        call    lba_to_chs
        mov     ax, 0301h
        int     13h
        jnc     .rw_ok
        xor     ax, ax
        mov     dl, [boot_drv]
        int     13h
        dec     si
        jnz     .rw_try
        popa
        stc
        ret
.rw_ok:
        popa
        clc
        ret

raw_write_and_verify:
        mov     [wv_lba], ax
        mov     [wv_buf], bx
        mov     cx, 3
.wv_lp:
        push    cx
        mov     ax, [wv_lba]
        mov     bx, [wv_buf]
        call    raw_write_sec
        jc      .wv_next
        mov     ax, [wv_lba]
        mov     bx, VERIFY_BUF
        call    raw_read_sec
        jc      .wv_next
        mov     si, [wv_buf]
        mov     di, VERIFY_BUF
        mov     cx, 512
        repe    cmpsb
        je      .wv_pass
.wv_next:
        pop     cx
        loop    .wv_lp
        stc
        ret
.wv_pass:
        pop     cx
        clc
        ret

; Only export once all three rounds have completed against a valid baseline.
export_winner:
        mov     byte [export_status], 1
        cmp     byte [ST_ARR_STAT + 1], ST_PASS_R3
        jne     .no_winner
        cmp     word [ST_ARR_SCORE + 2], 1000
        jne     .no_winner
        call    sort_rankings
        mov     word [batch_program], fn_acctune_root
        cmp     byte [is_dos], 0
        je      .format
        call    find_dos_tuner
        jc      .no_program
.format:
        mov     si, [batch_program]
        call    build_winner_batch
        jmp     .write
.no_winner:
        call    build_no_winner
        call    clear_floppy_batch
        jc      .failed
        ret
.no_program:
        mov     byte [export_status], 4
        cmp     byte [dos_floppy], 0
        je      .done
        mov     si, fn_acctune_root
        call    build_winner_batch
        call    write_floppy_dos_batch
        jc      .done
        mov     byte [export_status], 6
        ret
.write:
        cmp     byte [is_dos], 1
        je      .dos
        call    write_raw_batch
        jc      .failed
        jmp     .success
.dos:
        mov     dx, fn_batch_root
        call    dos_write_batch
        jc      .failed
        cmp     byte [dos_floppy], 0
        je      .success
        ; The floppy installer always installs the tuner to C:\ACCTUNE.COM.
        mov     si, fn_acctune_root
        call    build_winner_batch
        call    write_floppy_dos_batch
        jc      .floppy_failed
.success:
        mov     byte [export_status], 2
.done:
        ret
.failed:
        mov     byte [export_status], 3
        ret
.floppy_failed:
        mov     byte [export_status], 5
        ret

build_winner_batch:
        mov     di, BAT_BUF
        push    si
        mov     si, bat_header
        call    app_str
        pop     si
        call    app_str
        mov     si, bat_options
        call    app_str
        movzx   bx, byte [RANK_IDX]
        call    get_prof_ptr
        mov     si, [si + PROF_CMD]
        call    app_str
        mov     si, bat_footer
        call    app_str
        mov     cx, di
        sub     cx, BAT_BUF
        ret

build_no_winner:
        mov     di, BAT_BUF
        mov     si, bat_no_winner
        call    app_str
        ret

clear_floppy_batch:
        cmp     byte [is_dos], 0
        je      write_raw_batch
        cmp     byte [dos_floppy], 0
        je      .no_file
        call    write_floppy_dos_batch
        jnc     .done
        cmp     ax, 2                   ; A loose COM file need not have an installer.
        jne     .error
.no_file:
        clc
.done:
        ret
.error:
        stc
        ret

write_floppy_dos_batch:
        call    pad_raw_batch
        mov     dx, fn_batch_floppy
        mov     si, BAT_BUF
        mov     cx, 512
        mov     ax, 3D02h
        int     21h
        jc      .return
        jmp     dos_write_handle
.return:
        ret

write_raw_batch:
        call    pad_raw_batch
        mov     ax, BAT_LBA
        mov     bx, BAT_BUF
        jmp     raw_write_and_verify

pad_raw_batch:
        mov     cx, BAT_BUF + 512
        sub     cx, di
        mov     al, 1Ah
        rep     stosb
        ret

dos_write_batch:
        mov     si, BAT_BUF
        jmp     dos_create_and_write

dos_update_file:
        mov     ax, 3D02h
        int     21h
        jnc     dos_write_handle
        cmp     ax, 2
        je      dos_create_and_write
        stc
        ret

; DX = filename, SI = buffer, CX = length.
dos_create_and_write:
        push    cx
        xor     cx, cx
        mov     ah, 3Ch
        int     21h
        pop     cx
        jc      .return
        call    dos_write_handle
.return:
        ret

dos_write_handle:
        mov     bx, ax
        mov     dx, si
        call    dos_write_checked
        jc      .failed
        mov     ah, 68h
        int     21h
        jc      .failed
        mov     ah, 3Eh
        int     21h
.return:
        ret
.failed:
        mov     ah, 3Eh
        int     21h
        stc
        ret

dos_write_checked:
        mov     ah, 40h
        int     21h
        jc      .return
        cmp     ax, cx
        je      .return
        stc
.return:
        ret

; DOS 3+ appends the executable path after the PSP environment's string list.
init_dos_paths:
        mov     ah, 19h
        int     21h
        test    al, al
        jnz     .env
        mov     byte [dos_floppy], 1
.env:
        mov     ax, [002Ch]
        test    ax, ax
        jz      .return
        push    ds
        mov     ds, ax
        xor     si, si
        mov     cx, 7FFFh
.scan:
        lodsb
        or      al, [si]
        jz      .found
        loop    .scan
        jmp     .restore
.found:
        cmp     word [si + 1], 0
        je      .restore
        add     si, 3
        mov     ax, [si]
        or      al, 20h
        cmp     ax, 3A61h              ; A:
        jne     .path
        mov     byte [cs:dos_floppy], 1
.path:
        mov     di, dos_acctune_path
        mov     bx, di
        mov     cx, 114
.copy:
        lodsb
        test    al, al
        jz      .add_filename
        stosb
        cmp     al, '\'
        jne     .next
        mov     bx, di
.next:
        loop    .copy
        mov     byte [cs:dos_acctune_path], 0
        jmp     .restore
.add_filename:
        push    cs
        pop     ds
        mov     di, bx
        mov     si, fn_acctune_local
        mov     cx, 12
        rep     movsb
.restore:
        pop     ds
.return:
        ret

; Prefer installed executables only if they match the version used to build the sweep.
find_dos_tuner:
        mov     dx, fn_acctune_utils
        call    check_dos_tuner
        jc      .root
        mov     word [batch_program], fn_acctune_utils
        jmp     .close
.root:
        mov     dx, fn_acctune_root
        call    check_dos_tuner
        jnc     .close
        cmp     ax, 2                   ; Do not overwrite an installed, different version.
        jne     .fail
        mov     dx, fn_acctune_local
        call    check_dos_tuner
        jnc     .copy_open
        cmp     byte [dos_acctune_path], 0
        je      .fail
        mov     dx, dos_acctune_path
        call    check_dos_tuner
        jc      .fail
.copy_open:
        mov     [copy_source], bx
        mov     dx, fn_acctune_root
        xor     cx, cx
        mov     ah, 5Bh                 ; create new, never overwrite
        int     21h
        jc      .close_fail
        mov     [copy_dest], ax
.copy:
        mov     bx, [copy_source]
        mov     dx, COPY_BUF
        mov     cx, 512
        mov     ah, 3Fh
        int     21h
        jc      .copy_fail
        test    ax, ax
        jz      .copy_done
        mov     bx, [copy_dest]
        mov     cx, ax
        call    dos_write_checked
        jnc     .copy
.copy_fail:
        mov     bx, [copy_dest]
        mov     ah, 3Eh
        int     21h
        jmp     .delete_copy
.copy_done:
        mov     bx, [copy_dest]
        mov     ah, 3Eh
        int     21h
        jc      .delete_copy
        mov     bx, [copy_source]
.close:
        mov     ah, 3Eh
        int     21h
        ret
.delete_copy:
        mov     dx, fn_acctune_root
        mov     ah, 41h
        int     21h
.close_fail:
        mov     bx, [copy_source]
        mov     ah, 3Eh
        int     21h
.fail:
        stc
        ret

; Return an open, rewound handle in BX. AX=2 on file not found, AX=0 on mismatch.
check_dos_tuner:
        mov     ax, 3D00h
        int     21h
        jc      .return
        mov     bx, ax
        xor     ebp, ebp
        xor     di, di
.read:
        mov     dx, COPY_BUF
        mov     cx, 512
        mov     ah, 3Fh
        int     21h
        jc      .mismatch
        test    ax, ax
        jz      .end
        add     di, ax
        cmp     di, ACCTUNE_SIZE
        ja      .mismatch
        mov     si, COPY_BUF
        mov     cx, ax
.checksum:
        xor     eax, eax
        lodsb
        imul    ebp, ebp, 31
        add     ebp, eax
        loop    .checksum
        jmp     .read
.end:
        cmp     di, ACCTUNE_SIZE
        jne     .mismatch
        cmp     ebp, ACCTUNE_SUM
        jne     .mismatch
        xor     cx, cx
        xor     dx, dx
        mov     ax, 4200h
        int     21h
        jnc     .return
.mismatch:
        mov     ah, 3Eh
        int     21h
        xor     ax, ax
        stc
.return:
        ret

; ============================================================================
; RESULTS.TXT Builder & Ranking Sort
; ============================================================================

sort_rankings:
        ; Fill RANK_IDX[0..47] = 0..47, then selection-sort passing profiles by score desc
        push    es
        push    ds
        pop     es
        mov     di, RANK_IDX
        xor     al, al
.sr_init:
        stosb
        inc     al
        cmp     al, NUM_PROFILES
        jb      .sr_init

        xor     bx, bx                  ; outer index i = 0..46
.sr_outer:
        mov     si, bx
        inc     si                      ; inner j = i+1..47
.sr_inner:
        movzx   di, byte [RANK_IDX + bx]
        call    rank_key_di             ; EDX = sort key for RANK_IDX[i]
        mov     ebp, edx
        movzx   di, byte [RANK_IDX + si]
        call    rank_key_di             ; EDX = sort key for RANK_IDX[j]
        cmp     edx, ebp
        jbe     .sr_noswap
        mov     al, [RANK_IDX + bx]
        mov     ah, [RANK_IDX + si]
        mov     [RANK_IDX + bx], ah
        mov     [RANK_IDX + si], al
.sr_noswap:
        inc     si
        cmp     si, NUM_PROFILES
        jb      .sr_inner
        inc     bx
        cmp     bx, NUM_PROFILES - 1
        jb      .sr_outer
        pop     es
        ret

; Returns EDX = (round_reached << 20) | score (0 if not PASS or if Profile #00)
rank_key_di:
        xor     edx, edx
        cmp     di, 0
        je      .rk_ret
        mov     al, [ST_ARR_STAT + di]
        cmp     al, ST_PASS_R1
        jb      .rk_ret
        cmp     al, ST_PASS_R3
        ja      .rk_ret
        movzx   edx, al
        shl     edx, 20
        shl     di, 1
        movzx   eax, word [ST_ARR_SCORE + di]
        shr     di, 1
        or      edx, eax
.rk_ret:
        ret

build_results_txt:
        call    sort_rankings
        mov     di, TXT_BUF

        mov     si, rpt_line_eq
        call     app_str
        mov     si, rpt_title
        call    app_str
        mov     si, rpt_line_eq
        call    app_str

        ; Status summary line
        mov     si, rpt_state_lbl
        call    app_str
        cmp     byte [ST_PHASE], 4
        jae     .st_done
        mov     si, rpt_rnd_lbl
        call    app_str
        mov     al, [ST_PHASE]
        add     al, '0'
        stosb
        mov     si, rpt_of3_lbl
        call    app_str
        jmp     .st_boots
.st_done:
        mov     si, rpt_complete
        call    app_str
.st_boots:
        mov     si, rpt_boots_lbl
        call    app_str
        mov     ax, [ST_BOOT_CNT]
        call    app_dec16
        mov     si, rpt_vga_lbl
        call    app_str
        mov     si, s_yes
        cmp     byte [ST_CIRRUS_OK], 0
        jne     .vga_y
        mov     si, s_no
.vga_y:
        call    app_str
        call    app_crlf
        movzx   bx, byte [export_status]
        shl     bx, 1
        mov     si, [export_messages + bx]
        call    app_str

        ; Print cold-boot ACC2168 16-register snapshot (00,01,02,04,05,06,07,09,0A,0B,12,18,19,1A,1B,1C)
        mov     si, rpt_breg_lbl
        call    app_str
        mov     bx, ST_BOOT_REGS
        mov     cx, 16
.br_lp:
        mov     al, [bx]
        call    app_hex8
        inc     bx
        cmp     cx, 1
        je      .br_nx
        mov     al, ' '
        stosb
.br_nx:
        loop    .br_lp
        call    app_crlf

.chk_inflight:
        cmp     byte [ST_IN_FLIGHT], 0
        je      .top_sec
        mov     si, rpt_inflight1
        call    app_str
        mov     al, [ST_CUR_IDX]
        call    app_dec2
        mov     si, rpt_inflight2
        call    app_str
        mov     al, [ST_PHASE]
        add     al, '0'
        stosb
        mov     si, rpt_inflight3
        call    app_str

.top_sec:
        mov     si, rpt_line_dash
        call    app_str
        mov     si, rpt_top_hdr
        call    app_str
        mov     si, rpt_line_dash
        call    app_str

        ; Top 8 passing profiles with Score, MB/s, Regs, and ACCTUNE command
        xor     cx, cx
.top_lp:
        cmp     cx, 8
        jae     .all_sec
        mov     bx, cx
        movzx   dx, byte [RANK_IDX + bx]
        cmp     dl, 0
        je      .all_sec
        mov     bp, dx
        mov     al, [ST_ARR_STAT + bp]
        cmp     al, ST_PASS_R1
        jb      .all_sec
        cmp     al, ST_PASS_R3
        ja      .all_sec

        push    cx
        mov     al, ' '
        stosb
        mov     al, '#'
        stosb
        mov     ax, cx
        inc     ax
        add     al, '0'
        stosb
        mov     al, ' '
        stosb
        mov     ax, bp
        call    app_dec2
        mov     al, ' '
        stosb
        mov     al, ' '
        stosb
        shl     bp, 1
        mov     ax, [ST_ARR_SCORE + bp]
        call    app_tenths_pct
        mov     si, rpt_sp2
        call    app_str
        mov     ax, [ST_ARR_VRAM + bp]
        call    app_tenths_5
        mov     si, rpt_sp2
        call    app_str
        mov     ax, [ST_ARR_RAM + bp]
        call    app_tenths_5
        mov     si, rpt_sp2
        call    app_str
        mov     ax, [ST_ARR_ISA + bp]
        call    app_u16_pad
        mov     si, rpt_sp2
        call    app_str
        shr     bp, 1
        mov     al, 'R'
        stosb
        mov     al, [ST_ARR_STAT + bp]
        add     al, '0'
        stosb
        mov     si, rpt_sp2
        call    app_str
        mov     bx, bp
        call    get_prof_ptr            ; SI = profile struct
        push    si
        mov     si, [si + PROF_NAME]                  ; 22-char name
        mov     cx, 22
        call    app_fixed
        call    app_crlf

        ; Second line for winner: exact ACCTUNE command
        mov     si, rpt_cmd_pfx
        call    app_str
        pop     si
        mov     si, [si + PROF_CMD]
        call    app_str
        call    app_crlf
        pop     cx
        inc     cx
        jmp     .top_lp

.all_sec:
        mov     si, rpt_line_dash
        call    app_str
        mov     si, rpt_all_hdr
        call    app_str
        mov     si, rpt_line_dash
        call    app_str

        xor     bp, bp
.all_lp:
        cmp     bp, NUM_PROFILES
        jae     .pad_txt

        mov     al, ' '
        stosb
        mov     ax, bp
        call    app_dec2
        mov     al, ' '
        stosb
        mov     bx, bp
        call    get_prof_ptr
        mov     si, [si + PROF_NAME]
        mov     cx, 22
        call    app_fixed
        mov     al, ' '
        stosb

        ; Status column (14 chars)
        mov     bx, bp
        call    app_status_14
        mov     al, ' '
        stosb

        ; Score, VLB and RAM in MiB/s, and ISA in thousands of reads/s.
        mov     bx, bp
        shl     bx, 1
        mov     ax, [ST_ARR_SCORE + bx]
        cmp     ax, 0
        je      .no_sc
        call    app_tenths_pct
        mov     al, ' '
        stosb
        mov     ax, [ST_ARR_VRAM + bx]
        call    app_tenths_5
        mov     al, ' '
        stosb
        mov     ax, [ST_ARR_RAM + bx]
        call    app_tenths_5
        mov     al, ' '
        stosb
        mov     ax, [ST_ARR_ISA + bx]
        call    app_u16_pad
        jmp     .reg_cols
.no_sc:
        mov     si, rpt_noscore
        call    app_str

.reg_cols:
        mov     al, ' '
        stosb
        call    app_crlf

        inc     bp
        jmp     .all_lp

.pad_txt:
        ; Pad remainder of 12,288-byte pre-allocated file cleanly with blank CRLF lines
        mov     bx, TXT_BUF + TXT_BYTES - 2
.pad_lp:
        cmp     di, bx
        jae     .pad_end
        mov     ax, bx
        sub     ax, di
        cmp     ax, 78
        jb      .pad_rem
        mov     cx, 76
        mov     al, ' '
        rep     stosb
        call    app_crlf
        jmp     .pad_lp
.pad_rem:
        mov     cx, ax
        mov     al, ' '
        rep     stosb
.pad_end:
        mov     byte [TXT_BUF + TXT_BYTES - 2], 0Dh
        mov     byte [TXT_BUF + TXT_BYTES - 1], 0Ah
        ret

; ---- String / Number Formatting Helpers into ES:DI ----
app_str:
        lodsb
        or      al, al
        jz      .ret
        stosb
        jmp     app_str
.ret:
        ret

app_crlf:
        mov     al, 0Dh
        stosb
        mov     al, 0Ah
        stosb
        ret

app_fixed:
        rep     movsb
        ret

app_trimmed:
        ; Copy up to CX bytes from DS:SI, trimming trailing spaces
        push    bx
        mov     bx, cx
.trim_scan:
        cmp     bx, 0
        je      .tr_done
        cmp     byte [si + bx - 1], ' '
        jne     .tr_copy
        dec     bx
        jmp     .trim_scan
.tr_copy:
        mov     cx, bx
        rep     movsb
.tr_done:
        pop     bx
        ret

app_dec2:
        xor     ah, ah
        mov     dl, 10
        div     dl
        add     ax, 3030h
        stosw
        ret

app_dec16:
        push    bx
        push    cx
        push    dx
        xor     cx, cx
        mov     bx, 10
.d16_lp:
        xor     dx, dx
        div     bx
        push    dx
        inc     cx
        or      ax, ax
        jnz     .d16_lp
.d16_out:
        pop     ax
        add     al, '0'
        stosb
        loop    .d16_out
        pop     dx
        pop     cx
        pop     bx
        ret

; AX = 1000 -> " 100.0%" (7 chars)
app_tenths_pct:
        push    bx
        push    dx
        xor     dx, dx
        mov     bx, 10
        div     bx                      ; AX = whole, DX = frac (0..9)
        push    dx
        mov     cx, 4
        call    app_u16_pad
        mov     al, '.'
        stosb
        pop     ax
        add     al, '0'
        stosb
        mov     al, '%'
        stosb
        pop     dx
        pop     bx
        ret

; AX = 318 -> " 31.8" (5 chars)
app_tenths_5:
        push    bx
        push    dx
        xor     dx, dx
        mov     bx, 10
        div     bx
        push    dx
        mov     cx, 3
        call    app_u16_pad
        mov     al, '.'
        stosb
        pop     ax
        add     al, '0'
        stosb
        pop     dx
        pop     bx
        ret

app_u16_pad:
        ; Print AX right-aligned in CX chars
        push    bx
        push    bp
        mov     bp, cx
        xor     cx, cx
        mov     bx, 10
.up_d:
        xor     dx, dx
        div     bx
        push    dx
        inc     cx
        or      ax, ax
        jnz     .up_d
        mov     ax, bp
        sub     ax, cx
        jbe     .up_emit
        push    cx
        mov     cx, ax
        mov     al, ' '
        rep     stosb
        pop     cx
.up_emit:
        pop     ax
        add     al, '0'
        stosb
        loop    .up_emit
        pop     bp
        pop     bx
        ret

app_hex32:
        push    eax
        shr     eax, 24
        call    app_hex8
        pop     eax
        push    eax
        shr     eax, 16
        call    app_hex8
        pop     eax
        push    eax
        shr     eax, 8
        call    app_hex8
        pop     eax
        call    app_hex8
        ret

app_hex8:
        push    ax
        shr     al, 4
        call    .nib
        pop     ax
        and     al, 0Fh
.nib:
        and     al, 0Fh
        add     al, '0'
        cmp     al, '9'
        jbe     .out
        add     al, 7
.out:
        stosb
        ret

app_status_14:
        ; BX = profile index -> emit 14-char status string into ES:DI
        cmp     byte [ST_IN_FLIGHT], 0
        je      .not_cur
        cmp     bl, [ST_CUR_IDX]
        jne     .not_cur
        mov     si, st14_testing
        mov     cx, 14
        rep     movsb
        ret
.not_cur:
        mov     al, [ST_ARR_STAT + bx]
        cmp     al, ST_UNTESTED
        jne     .c_p1
        mov     si, st14_untested
        jmp     .cp14
.c_p1:
        cmp     al, ST_PASS_R1
        jne     .c_p2
        mov     si, st14_pass1
        jmp     .cp14
.c_p2:
        cmp     al, ST_PASS_R2
        jne     .c_p3
        mov     si, st14_pass2
        jmp     .cp14
.c_p3:
        cmp     al, ST_PASS_R3
        jne     .c_fail
        mov     si, st14_pass3
        cmp     bl, 0
        jne     .cp14
        mov     si, st14_diagok
        jmp     .cp14
.c_fail:
        cmp     al, ST_FAIL
        jne     .c_lock
        ; "FAIL@Rx(Sub#y)"
        mov     si, st6_fail
        mov     cx, 6
        rep     movsb
        mov     al, [ST_ARR_DET + bx]
        shr     al, 4
        add     al, '0'
        stosb
        mov     al, '('
        stosb
        mov     al, 'S'
        stosb
        mov     al, [ST_ARR_DET + bx]
        and     al, 0Fh
        add     al, '0'
        stosb
        mov     al, ')'
        stosb
        mov     cx, 3
        mov     al, ' '
        rep     stosb
        ret
.c_lock:
        cmp     al, ST_LOCKED
        jne     .c_skip
        mov     si, st8_locked
        mov     cx, 8
        rep     movsb
        mov     al, [ST_ARR_DET + bx]
        shr     al, 4
        add     al, '0'
        stosb
        mov     cx, 5
        mov     al, ' '
        rep     stosb
        ret
.c_skip:
        cmp     byte [ST_ARR_DET + bx], 0FFh
        je      .sk_novga
        mov     si, st14_skman
        jmp     .cp14
.sk_novga:
        mov     si, st14_skvga
.cp14:
        mov     cx, 14
        rep     movsb
        ret

; ============================================================================
; Direct B800h 80x25 Color Dashboard, Interactive Countdown & Summary Viewer
; ============================================================================

draw_dashboard:
        pusha
        push    es
        mov     ax, 0B800h
        mov     es, ax

        ; Clear screen with dark blue/black background
        xor     di, di
        mov     ax, 0720h
        mov     cx, 2000
        rep     stosw

        ; Row 0: Title bar (white on blue = 1Fh)
        xor     di, di
        mov     ax, 1F20h
        mov     cx, 80
        rep     stosw
        mov     di, 2
        mov     ah, 1Fh
        mov     si, ui_hdr_title
        call    vram_puts

        mov     ah, 0Bh
        mov     si, ui_boots_lbl
        call    vram_puts
        mov     ax, [ST_BOOT_CNT]
        mov     bh, 0Fh
        call    vram_dec16

        ; Row 2: Lockup alert OR progress bar
        mov     di, 320
        cmp     byte [ST_LAST_LOCK], 0FFh
        je      .no_lock_ban
        mov     ax, 4F20h               ; bright white on red!
        mov     cx, 80
        rep     stosw
        mov     di, 320 + 2
        mov     ah, 4Fh
        mov     si, ui_lock_msg1
        call    vram_puts
        movzx   ax, byte [ST_LAST_LOCK]
        mov     bh, 4Eh
        call    vram_dec2
        mov     ah, 4Fh
        mov     si, ui_lock_msg2
        call    vram_puts
        mov     al, [ST_LAST_LRND]
        add     al, '0'
        mov     ah, 4Eh
        stosw
        mov     ah, 4Fh
        mov     si, ui_lock_msg3
        call    vram_puts
        jmp     .row3
.no_lock_ban:
        mov     di, 320 + 2
        mov     ah, 0Ah
        mov     si, ui_clean_msg
        call    vram_puts

.row3:
        ; Row 3: Round, Active Profile, and Live Subtest Step
        mov     di, 480 + 2
        mov     ah, 0Fh
        mov     si, ui_rnd_lbl
        call    vram_puts
        mov     al, [ST_PHASE]
        cmp     al, 4
        jb      .r_num
        mov     si, rpt_complete
        mov     ah, 0Ah
        call    vram_puts
        jmp     .row4
.r_num:
        add     al, '0'
        mov     ah, 0Eh
        stosw
        mov     ah, 07h
        mov     si, rpt_of3_lbl
        call    vram_puts
        mov     ah, 0Fh
        mov     si, ui_prof_lbl
        call    vram_puts
        movzx   ax, byte [ST_CUR_IDX]
        cmp     al, NUM_PROFILES
        jb      .p_ok
        mov     al, NUM_PROFILES - 1
.p_ok:
        mov     bh, 0Eh
        call    vram_dec2
        mov     ax, 0720h
        stosw
        movzx   bx, byte [ST_CUR_IDX]
        cmp     bl, NUM_PROFILES
        jae     .row4
        call    get_prof_ptr
        mov     si, [si + PROF_NAME]
        mov     cx, 22
        mov     ah, 0Bh
        call    vram_putn

.row4:
        call    update_step_banner_in_es
        xor     ax, ax
        mov     si, lbl_idle
        call    update_live_hw

        ; Rows 6..10: Top 4 Live Winners Leaderboard
        mov     di, 6 * 160 + 2
        mov     ah, 0Eh
        mov     si, ui_top_hdr
        call    vram_puts
        call    sort_rankings
        xor     cx, cx
.ut_lp:
        cmp     cx, 4
        jae     .recent_hdr
        mov     bx, cx
        movzx   bp, byte [RANK_IDX + bx]
        cmp     bp, 0
        je      .recent_hdr
        mov     al, [ST_ARR_STAT + bp]
        cmp     al, ST_PASS_R1
        jb      .recent_hdr
        cmp     al, ST_PASS_R3
        ja      .recent_hdr

        mov     ax, cx
        add     ax, 7
        imul    di, ax, 160
        add     di, 2
        mov     al, '#'
        mov     ah, 0Ah
        stosw
        mov     al, cl
        add     al, '1'
        stosw
        mov     ax, 0720h
        stosw
        mov     ax, bp
        mov     bh, 0Fh
        call    vram_dec2
        mov     ax, 0720h
        stosw
        mov     bx, bp
        call    get_prof_ptr
        mov     si, [si + PROF_NAME]
        push    cx
        mov     cx, 22
        mov     ah, 0Fh
        call    vram_putn
        mov     ax, 0720h
        stosw
        shl     bp, 1
        mov     ax, [ST_ARR_SCORE + bp]
        mov     bh, 0Eh
        call    vram_pct
        mov     ax, 0720h
        stosw
        mov     ax, [ST_ARR_VRAM + bp]
        mov     bh, 0Bh
        call    vram_tenths
        mov     ax, 0720h
        stosw
        mov     ax, [ST_ARR_RAM + bp]
        mov     bh, 0Bh
        call    vram_tenths
        shr     bp, 1
        mov     ax, 0720h
        stosw
        mov     al, 'R'
        mov     ah, 0Ah
        stosw
        mov     al, [ST_ARR_STAT + bp]
        add     al, '0'
        stosw
        pop     cx
        inc     cx
        jmp     .ut_lp

.recent_hdr:
        ; Rows 11..16: Active Sweep Window (5 profiles around ST_CUR_IDX)
        mov     di, 11 * 160 + 2
        mov     ah, 0Eh
        mov     si, ui_win_hdr
        call    vram_puts

        movzx   ax, byte [ST_CUR_IDX]
        sub     ax, 2
        jns     .w_min_ok
        xor     ax, ax
.w_min_ok:
        cmp     ax, NUM_PROFILES - 5
        jbe     .w_start_ok
        mov     ax, NUM_PROFILES - 5
.w_start_ok:
        mov     bp, ax
        xor     cx, cx
.uw_lp:
        cmp     cx, 5
        jae     .log_feed
        mov     ax, cx
        add     ax, 12
        imul    di, ax, 160
        add     di, 2
        push    cx
        mov     bx, bp
        call    draw_prof_row_es
        pop     cx
        inc     bp
        inc     cx
        jmp     .uw_lp

.log_feed:
        ; Rows 17..23: Live Scrolling Verbose Event Log (latest 6 lines of BOOTLOG.TXT)
        mov     di, 17 * 160 + 2
        mov     ah, 0Eh
        mov     si, ui_log_hdr
        call    vram_puts
        call    draw_log_tail_in_es

.footer:
        mov     di, 24 * 160
        mov     ax, 1F20h
        mov     cx, 80
        rep     stosw
        mov     di, 24 * 160 + 2
        mov     ah, 1Fh
        mov     si, ui_keys_bar
        call    vram_puts

        pop     es
        popa
        call    pulse_hb
        ret

draw_prof_row_es:
        ; BX = profile idx, ES:DI = B800h row start
        mov     ah, 07h
        cmp     bl, [ST_CUR_IDX]
        jne     .nc
        mov     al, '>'
        mov     ah, 0Eh
        stosw
        jmp     .id
.nc:
        mov     ax, 0720h
        stosw
.id:
        mov     ax, bx
        mov     bh, 0Fh
        call    vram_dec2
        mov     ax, 0720h
        stosw
        push    bx
        call    get_prof_ptr
        mov     si, [si + PROF_NAME]
        mov     cx, 22
        mov     ah, 07h
        call    vram_putn
        pop     bx
        mov     ax, 0720h
        stosw

        ; Color-coded status
        mov     al, [ST_ARR_STAT + bx]
        mov     ah, 07h
        cmp     al, ST_PASS_R1
        jb      .st_col_done
        cmp     al, ST_PASS_R3
        ja      .chk_fl_col
        mov     ah, 0Ah                 ; bright green
        jmp     .st_col_done
.chk_fl_col:
        mov     ah, 0Ch                 ; bright red for FAIL/LOCKED
        cmp     al, ST_SKIP
        jne     .st_col_done
        mov     ah, 08h                 ; dark gray for SKIP
.st_col_done:
        push    ax
        push    es
        push    di
        mov     ax, cs
        mov     es, ax
        mov     di, row_tmp_buf
        call    app_status_14
        pop     di
        pop     es
        pop     ax
        mov     si, row_tmp_buf
        mov     cx, 14
        call    vram_putn

        mov     ax, 0720h
        stosw
        shl     bx, 1
        mov     ax, [ST_ARR_SCORE + bx]
        cmp     ax, 0
        je      .done_row
        mov     bh, 0Eh
        call    vram_pct
        mov     ax, 0720h
        stosw
        mov     ax, [ST_ARR_VRAM + bx]
        mov     bh, 0Bh
        call    vram_tenths
        mov     ax, 0720h
        stosw
        mov     ax, [ST_ARR_RAM + bx]
        mov     bh, 0Bh
        call    vram_tenths
.done_row:
        ret

update_step_banner:
        pusha
        push    es
        mov     ax, 0B800h
        mov     es, ax
        call    update_step_banner_in_es
        pop     es
        popa
        ret

update_step_banner_in_es:
        mov     di, 4 * 160
        mov     ax, 0720h
        mov     cx, 80
        rep     stosw
        mov     di, 4 * 160 + 2
        mov     ah, 0Eh
        mov     si, [cur_step_str]
        call    vram_puts
        ret

; ---- Scrollable Viewer for RESULTS.TXT ([S]) or BOOTLOG.TXT ([L]) ----
summary_viewer:
        call    build_results_txt
        xor     bp, bp                  ; top line index in [viewer_buf]
.sv_draw:
        mov     bx, [viewer_buf]
        add     bx, [viewer_len]
        mov     [viewer_end], bx

        push    es
        mov     ax, 0B800h
        mov     es, ax
        xor     di, di
        mov     ax, 1F20h
        mov     cx, 80
        rep     stosw
        mov     di, 2
        mov     ah, 1Fh
        mov     si, ui_sum_hdr
        cmp     word [viewer_buf], LOG_BUF
        jne     .sv_h_out
        mov     si, ui_logv_hdr
.sv_h_out:
        call    vram_puts

        ; Find line BP in [viewer_buf] and render 23 lines
        mov     si, [viewer_buf]
        mov     cx, bp
        jcxz    .sv_lines
.sv_skip:
        mov     ax, [viewer_end]
        sub     ax, 2
        cmp     si, ax
        jae     .sv_lines
        lodsb
        cmp     al, 0Ah
        jne     .sv_skip
        loop    .sv_skip

.sv_lines:
        mov     dx, 1                   ; screen row 1..23
.sv_row:
        cmp     dx, 24
        jae     .sv_foot
        imul    di, dx, 160
        mov     cx, 80
.sv_ch:
        cmp     si, [viewer_end]
        jae     .sv_pad_r
        lodsb
        cmp     al, 0Dh
        je      .sv_eat_lf
        cmp     al, 0Ah
        je      .sv_pad_r
        mov     ah, 07h
        stosw
        dec     cx
        jnz     .sv_ch
.sv_flush_ln:
        cmp     si, [viewer_end]
        jae     .sv_next_r
        lodsb
        cmp     al, 0Ah
        jne     .sv_flush_ln
        jmp     .sv_next_r
.sv_eat_lf:
        cmp     byte [si], 0Ah
        jne     .sv_pad_r
        inc     si
.sv_pad_r:
        mov     ax, 0720h
        rep     stosw
.sv_next_r:
        inc     dx
        jmp     .sv_row

.sv_foot:
        mov     di, 24 * 160
        mov     ax, 1F20h
        mov     cx, 80
        rep     stosw
        mov     di, 24 * 160 + 2
        mov     ah, 1Fh
        mov     si, ui_sum_keys
        call    vram_puts
        pop     es

        xor     ax, ax
        int     16h
        cmp     al, 1Bh                 ; Esc
        je      .sv_ret
        cmp     al, 0Dh                 ; Enter
        je      .sv_ret
        and     al, 0DFh
        cmp     al, 'Q'
        je      .sv_ret_q
        cmp     al, 'R'
        je      .sv_ret_r
        cmp     al, 'L'
        jne     .chk_s_sw
        mov     word [viewer_buf], LOG_BUF
        mov     word [viewer_len], LOG_BYTES
        xor     bp, bp
        jmp     .sv_draw
.chk_s_sw:
        cmp     al, 'S'
        jne     .chk_up
        mov     word [viewer_buf], TXT_BUF
        mov     word [viewer_len], TXT_BYTES
        xor     bp, bp
        jmp     .sv_draw
.chk_up:
        cmp     ah, 48h                 ; Up
        jne     .chk_dn
        cmp     bp, 0
        je      .sv_draw
        dec     bp
        jmp     .sv_draw
.chk_dn:
        cmp     ah, 50h                 ; Down
        jne     .chk_pu
        cmp     bp, 85
        jae     .sv_draw
        inc     bp
        jmp     .sv_draw
.chk_pu:
        cmp     ah, 49h                 ; PgUp
        jne     .chk_pd
        sub     bp, 18
        jns     .sv_draw
        xor     bp, bp
        jmp     .sv_draw
.chk_pd:
        cmp     ah, 51h                 ; PgDn
        jne     .sv_draw
        add     bp, 18
        cmp     bp, 85
        jbe     .sv_draw
        mov     bp, 85
        jmp     .sv_draw

.sv_ret_q:
        mov     al, 'Q'
        ret
.sv_ret_r:
        mov     al, 'R'
        ret
.sv_ret:
        call    draw_dashboard
        xor     al, al
        ret

; ---- Boot Countdown, Pause, Reset Confirmation, Key Polling ----
boot_countdown:
        mov     word [cur_step_str], msg_boot_cd
        call    update_step_banner
        mov     cx, 36                  ; ~2.0 seconds
        push    es
        mov     ax, 0040h
        mov     es, ax
.bc_tick:
        mov     edx, [es:006Ch]
.bc_wait:
        call    poll_action_key
        cmp     al, 0
        jne     .bc_key
        cmp     [es:006Ch], edx
        je      .bc_wait
        loop    .bc_tick
        pop     es
        xor     al, al
        ret
.bc_key:
        pop     es
        cmp     al, 'P'
        jne     .bc_ret
        call    pause_modal
.bc_ret:
        ret

pause_modal:
        mov     word [cur_step_str], msg_paused
        call    update_step_banner
.pm_w:
        xor     ax, ax
        int     16h
        cmp     al, ' '
        je      .pm_go
        cmp     al, 0Dh
        je      .pm_go
        and     al, 0DFh
        cmp     al, 'Q'
        je      .pm_ret
        cmp     al, 'S'
        jne     .pm_l
        mov     word [viewer_buf], TXT_BUF
        mov     word [viewer_len], TXT_BYTES
        call    run_mid_viewer
        cmp     al, 'Q'
        je      .pm_ret
        jmp     .pm_go
.pm_l:
        cmp     al, 'L'
        jne     .pm_r
        mov     word [viewer_buf], LOG_BUF
        mov     word [viewer_len], LOG_BYTES
        call    run_mid_viewer
        cmp     al, 'Q'
        je      .pm_ret
        jmp     .pm_go
.pm_r:
        cmp     al, 'R'
        jne     .pm_w
        call    confirm_reset_all
.pm_go:
        xor     al, al
.pm_ret:
        ret

run_mid_viewer:
        call    summary_viewer
        cmp     al, 'R'
        jne     .rmv_out
        call    confirm_reset_all
        xor     al, al
.rmv_out:
        ret

restore_fat12_hdrs:
        cmp     byte [is_dos], 1
        je      .rf_done
        cmp     byte [PRISTINE_FAT0], 0F0h
        jne     .rf_done
        mov     ax, 1                   ; FAT1 sector 0
        mov     bx, PRISTINE_FAT0
        call    raw_write_sec
        jc      disk_failure
        mov     ax, 10                  ; FAT2 sector 0
        mov     bx, PRISTINE_FAT0
        call    raw_write_sec
        jc      disk_failure
        mov     ax, 19                  ; Root Dir sector 0
        mov     bx, PRISTINE_ROOT0
        call    raw_write_sec
        jc      disk_failure
.rf_done:
        ret

confirm_reset_all:
        call    draw_dashboard
        mov     word [cur_step_str], msg_ask_rst
        call    update_step_banner
        xor     ax, ax
        int     16h
        and     al, 0DFh
        cmp     al, 'Y'
        jne     .cr_no
        call    restore_fat12_hdrs
        call    init_fresh_state
        call    commit_all_to_disk
.cr_no:
        mov     word [cur_step_str], msg_step_ok
        call    draw_dashboard
        ret

skip_current_manual:
        movzx   bx, byte [ST_CUR_IDX]
        cmp     bl, NUM_PROFILES
        jae     .sk_ret
        mov     byte [ST_ARR_STAT + bx], ST_SKIP
        mov     byte [ST_ARR_DET + bx], 0FDh
        inc     byte [ST_CUR_IDX]
        call    commit_all_to_disk
        call    draw_dashboard
.sk_ret:
        ret

poll_action_key:
        mov     ah, 01h
        int     16h
        jz      .no_k
        xor     ax, ax
        int     16h
        cmp     al, 1Bh
        je      .ret_q
        cmp     al, ' '
        je      .ret_p
        and     al, 0DFh
        cmp     al, 'P'
        je      .ret_p
        cmp     al, 'S'
        je      .ret_al
        cmp     al, 'L'
        je      .ret_al
        cmp     al, 'R'
        je      .ret_al
        cmp     al, 'K'
        je      .ret_al
        cmp     al, 'Q'
        je      .ret_al
.no_k:
        xor     al, al
        ret
.ret_q:
        mov     al, 'Q'
        ret
.ret_p:
        mov     al, 'P'
.ret_al:
        ret

poll_abort_key:
        call    poll_action_key
        cmp     al, 0
        je      .pak_ok
        mov     [pending_key], al
        stc
        ret
.pak_ok:
        clc
        ret

; ---- B800h Direct Text Helpers ----
vram_puts:
        lodsb
        or      al, al
        jz      .ret
        stosw
        jmp     vram_puts
.ret:
        ret

vram_putn:
        jcxz    .ret
.lp:
        lodsb
        stosw
        loop    .lp
.ret:
        ret

vram_dec2:
        xor     ah, ah
        mov     dl, 10
        div     dl
        add     ax, 3030h
        mov     dh, al
        mov     dl, ah
        mov     al, dh
        mov     ah, bh
        stosw
        mov     al, dl
        stosw
        ret

vram_dec16:
        push    cx
        push    dx
        xor     cx, cx
        mov     si, 10
.d1:
        xor     dx, dx
        div     si
        push    dx
        inc     cx
        or      ax, ax
        jnz     .d1
.d2:
        pop     ax
        add     al, '0'
        mov     ah, bh
        stosw
        loop    .d2
        pop     dx
        pop     cx
        ret

vram_hex32:
        mov     cx, 8
.vh_lp:
        rol     eax, 4
        push    eax
        and     al, 0Fh
        add     al, '0'
        cmp     al, '9'
        jbe     .vh_o
        add     al, 7
.vh_o:
        mov     ah, bh
        stosw
        pop     eax
        loop    .vh_lp
        ret

vram_pct:
        push    es
        push    di
        mov     dx, cs
        mov     es, dx
        mov     di, num_tmp_buf
        call    app_tenths_pct
        pop     di
        pop     es
        mov     si, num_tmp_buf
        mov     cx, 7
        mov     ah, bh
        call    vram_putn
        ret

vram_tenths:
        push    es
        push    di
        mov     dx, cs
        mov     es, dx
        mov     di, num_tmp_buf
        call    app_tenths_5
        pop     di
        pop     es
        mov     si, num_tmp_buf
        mov     cx, 5
        mov     ah, bh
        call    vram_putn
        ret

bios_print_z:
        lodsb
        or      al, al
        jz      .ret
        mov     ah, 0Eh
        xor     bx, bx
        int     10h
        jmp     bios_print_z
.ret:
        ret

; BX = profile index -> SI = profile descriptor
get_prof_ptr:
        imul    si, bx, PROF_REC_LEN
        add     si, prof_table
        ret

; ============================================================================
; Live Heartbeat Spinner, Row-5 HW Telemetry, & Verbose Event Logger
; ============================================================================

; ---- pulse_hb: 100% register/flag-safe live spinner + 32-bit pulse on Row 0 ----
pulse_hb:
        pushf
        push    eax
        push    bx
        push    cx
        push    di
        push    es

        inc     dword [cs:hb_count]
        mov     ax, 0B800h
        mov     es, ax
        mov     di, 58 * 2              ; Row 0, Col 58..78

        mov     ax, 1A41h               ; 'A' bright green on blue
        stosw
        mov     al, 'L'
        stosw
        mov     al, 'I'
        stosw
        mov     al, 'V'
        stosw
        mov     al, 'E'
        stosw
        mov     ax, 1F20h
        stosw
        mov     ax, 1E5Bh               ; '[' bright yellow on blue
        stosw
        mov     bx, [cs:hb_count]
        and     bx, 03h
        mov     al, [cs:hb_chars + bx]
        mov     ah, 1Eh
        stosw
        mov     ax, 1E5Dh               ; ']'
        stosw
        mov     ax, 1F20h
        stosw
        mov     ax, 1B48h               ; 'H'
        stosw
        mov     al, 'B'
        stosw
        mov     al, ':'
        stosw
        mov     eax, [cs:hb_count]
        mov     bh, 1Eh
        call    vram_hex32

        pop     es
        pop     di
        pop     cx
        pop     bx
        pop     eax
        popf
        ret

; ---- update_live_hw: Row 5 live ACC2168 port readout + Pass/Phase/Val ----
; Input: CS:SI = 6-char phase label, AX = 16-bit progress value
; Preserves ALL 32-bit GPRs, DS, ES, and FLAGS!
update_live_hw:
        pushf
        push    eax
        push    ebx
        push    ecx
        push    edx
        push    esi
        push    edi
        push    ebp
        push    ds
        push    es

        mov     bp, si                  ; CS:BP = 6-char phase label
        mov     dx, ax                  ; DX = 16-bit progress value
        mov     ax, cs
        mov     ds, ax
        mov     ax, 0B800h
        mov     es, ax

        mov     di, 5 * 160
        mov     ax, 0720h
        mov     cx, 80
        rep     stosw

        mov     di, 5 * 160 + 2
        mov     ah, 0Bh
        mov     si, ui_lhw_pfx          ; "Live HW: 04="
        call    vram_puts
        mov     al, 04h
        call    raw_acc_peek
        mov     bh, 0Fh
        call    vram_hex8

        mov     ah, 0Bh
        mov     si, ui_lhw_05           ; " 05="
        call    vram_puts
        mov     al, 05h
        call    raw_acc_peek
        mov     bh, 0Fh
        call    vram_hex8

        mov     ah, 0Bh
        mov     si, ui_lhw_0b           ; " 0B="
        call    vram_puts
        mov     al, 0Bh
        call    raw_acc_peek
        mov     bh, 0Fh
        call    vram_hex8

        mov     ah, 0Bh
        mov     si, ui_lhw_18           ; " 18="
        call    vram_puts
        mov     al, 18h
        call    raw_acc_peek
        mov     bh, 0Fh
        call    vram_hex8

        mov     ah, 0Bh
        mov     si, ui_lhw_1e           ; " 1E="
        call    vram_puts
        mov     al, 1Eh
        call    raw_acc_peek
        mov     bh, 0Fh
        call    vram_hex8

        mov     ah, 07h
        mov     si, ui_lhw_ps           ; " | Pass:"
        call    vram_puts
        mov     ax, [cur_pass_no]
        mov     bh, 0Eh
        call    vram_dec2
        mov     ax, 072Fh               ; '/'
        stosw
        mov     ax, [stress_passes]
        mov     bh, 0Eh
        call    vram_dec2

        mov     ah, 07h
        mov     si, ui_lhw_op           ; " Op:"
        call    vram_puts
        mov     si, bp
        mov     cx, 6
        mov     ah, 0Ah
        call    vram_putn

        mov     ah, 07h
        mov     si, ui_lhw_vl           ; " Val:"
        call    vram_puts
        mov     ax, dx
        shr     ax, 8
        mov     bh, 0Eh
        call    vram_hex8
        mov     al, dl
        mov     bh, 0Eh
        call    vram_hex8

        pop     es
        pop     ds
        pop     ebp
        pop     edi
        pop     esi
        pop     edx
        pop     ecx
        pop     ebx
        pop     eax
        popf
        ret

raw_acc_peek:
        pushf
        cli
        out     0F2h, al
        out     0EDh, al
        in      al, 0F3h
        popf
        ret

vram_hex8:
        push    ax
        shr     al, 4
        call    .vn
        pop     ax
        and     al, 0Fh
.vn:
        and     al, 0Fh
        add     al, '0'
        cmp     al, '9'
        jbe     .vo
        add     al, 7
.vo:
        mov     ah, bh
        stosw
        ret

; ---- Verbose Event Log Builders (append to LOG_BUF & refresh screen tail) ----
log_begin_line:
        ; Fills LOG_LINE_TMP with 78 spaces + CRLF and writes "[Bxx #yy Rz] " -> ES:DI
        mov     ax, cs
        mov     es, ax
        mov     di, LOG_LINE_TMP
        mov     cx, 78
        mov     al, ' '
        rep     stosb
        mov     al, 0Dh
        stosb
        mov     al, 0Ah
        stosb

        mov     di, LOG_LINE_TMP
        mov     al, '['
        stosb
        mov     al, 'B'
        stosb
        mov     ax, [ST_BOOT_CNT]
        cmp     ax, 99
        jbe     .b_ok
        mov     ax, 99
.b_ok:
        call    app_dec2
        mov     al, ' '
        stosb
        mov     al, '#'
        stosb
        mov     al, [ST_CUR_IDX]
        cmp     al, NUM_PROFILES
        jb      .p_ok
        mov     al, '-'
        stosb
        stosb
        jmp     .rnd
.p_ok:
        call    app_dec2
.rnd:
        mov     al, ' '
        stosb
        mov     al, 'R'
        stosb
        mov     al, [ST_PHASE]
        add     al, '0'
        stosb
        mov     al, ']'
        stosb
        mov     al, ' '
        stosb
        ret

log_commit_line:
        ; Append LOG_LINE_TMP (80 bytes) into LOG_BUF (scrolling if >= LOG_MAX_LINES)
        pusha
        push    es
        mov     ax, cs
        mov     ds, ax
        mov     es, ax
        mov     word [LOG_LINE_TMP + 78], 0A0Dh
        mov     bx, [ST_LOG_CNT]
        cmp     bx, LOG_MAX_LINES
        jb      .append_at_bx

        ; Scroll LOG_BUF up by 1 line (80 bytes)
        mov     si, LOG_BUF + 80
        mov     di, LOG_BUF
        mov     cx, (LOG_MAX_LINES - 1) * 80
        rep     movsb
        mov     bx, LOG_MAX_LINES - 1
        jmp     .do_copy

.append_at_bx:
        inc     word [ST_LOG_CNT]
.do_copy:
        imul    di, bx, 80
        add     di, LOG_BUF
        mov     si, LOG_LINE_TMP
        mov     cx, 80
        rep     movsb

        ; Also refresh Rows 18..23 on screen immediately!
        mov     ax, 0B800h
        mov     es, ax
        call    draw_log_tail_in_es
        pop     es
        popa
        ret

draw_log_tail_in_es:
        ; ES = B800h; renders latest up to 6 lines of LOG_BUF onto Rows 18..23
        mov     bx, [ST_LOG_CNT]
        sub     bx, 6
        jns     .lt_ok
        xor     bx, bx
.lt_ok:
        xor     dx, dx                  ; row offset 0..5 -> screen rows 18..23
.lt_row:
        cmp     dx, 6
        jae     .lt_done
        mov     ax, dx
        add     ax, 18
        imul    di, ax, 160
        mov     ax, bx
        add     ax, dx
        cmp     ax, [ST_LOG_CNT]
        jae     .lt_blank
        imul    si, ax, 80
        add     si, LOG_BUF
        mov     cx, 78
        mov     ah, 07h
        cmp     byte [si + 13], '*'     ; highlight "*** LOCKUP RECOVERED ***" in bright red/yellow!
        jne     .lt_chk_pass
        mov     ah, 0Ch
        jmp     .lt_put
.lt_chk_pass:
        cmp     byte [si + 13], 'P'     ; highlight "PASS" in bright green!
        jne     .lt_put
        mov     ah, 0Ah
.lt_put:
        push    ax
        mov     ax, 0720h
        stosw
        pop     ax
        call    vram_putn
        mov     ax, 0720h
        stosw
        jmp     .lt_nx
.lt_blank:
        mov     cx, 80
        mov     ax, 0720h
        rep     stosw
.lt_nx:
        inc     dx
        jmp     .lt_row
.lt_done:
        ret

log_event_str:
        ; CS:SI = NUL-terminated message
        pusha
        push    es
        push    si
        call    log_begin_line
        pop     si
        call    app_str
        call    log_commit_line
        pop     es
        popa
        ret

log_event_locked:
        pusha
        push    es
        call    log_begin_line
        mov     si, ev_lock1
        call    app_str
        movzx   bx, byte [ST_CUR_IDX]
        call    get_prof_ptr
        mov     si, [si + PROF_NAME]
        mov     cx, 22
        call    app_trimmed
        mov     si, ev_lock2
        call    app_str
        call    log_commit_line
        pop     es
        popa
        ret

log_event_precommit:
        pusha
        push    es
        call    log_begin_line
        mov     si, ev_prec
        call    app_str
        movzx   bx, byte [ST_CUR_IDX]
        call    get_prof_ptr
        push    si
        mov     si, [si + PROF_NAME]
        mov     cx, 22
        call    app_fixed
        pop     si
        mov     al, ' '
        stosb
        mov     al, '('
        stosb
        mov     al, '0'
        stosb
        mov     al, '4'
        stosb
        mov     al, '='
        stosb
        mov     al, [ST_BOOT_REGS + 3]
        and     al, [si]
        or      al, [si + 1]
        call    app_hex8
        mov     al, ' '
        stosb
        mov     al, '0'
        stosb
        mov     al, 'B'
        stosb
        mov     al, '='
        stosb
        mov     al, [ST_BOOT_REGS + 9]
        and     al, [si + 4]
        or      al, [si + 5]
        call    app_hex8
        mov     al, ')'
        stosb
        call    log_commit_line
        pop     es
        popa
        ret

log_event_pass:
        pusha
        push    es
        call    log_begin_line
        mov     si, ev_pass1
        call    app_str
        movzx   bx, byte [ST_CUR_IDX]
        shl     bx, 1
        mov     ax, [ST_ARR_SCORE + bx]
        call    app_tenths_pct
        mov     si, ev_pass2
        call    app_str
        mov     ax, [ST_ARR_VRAM + bx]
        call    app_tenths_5
        mov     si, ev_pass3
        call    app_str
        mov     ax, [ST_ARR_RAM + bx]
        call    app_tenths_5
        mov     si, ev_pass4
        call    app_str
        call    log_commit_line
        pop     es
        popa
        ret

log_event_fail:
        pusha
        push    es
        call    log_begin_line
        mov     si, ev_fail1
        call    app_str
        movzx   bx, byte [ST_CUR_IDX]
        mov     al, [ST_ARR_DET + bx]
        and     al, 0Fh
        add     al, '0'
        stosb
        mov     si, ev_fail2
        call    app_str
        call    log_commit_line
        pop     es
        popa
        ret

; Variables, Strings & 48-Profile Matrix Table
; ============================================================================

boot_reg_ids    db 00h,01h,02h,04h,05h,06h,07h,09h,0Ah,0Bh,12h,18h,19h,1Ah,1Bh,1Ch
boot_reg_snap   db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
safe_slots      db 04h,00h,54h, 05h,0FCh,00h, 0Bh,00h,05h, 19h,0F8h,00h
                db 18h,0DCh,00h, 06h,00h,0B7h, 07h,0E0h,14h, 1Ah,0FEh,20h
profile_slots   db 04h,3, 05h,4, 0Bh,9, 19h,12, 18h,11, 06h,5, 07h,6, 1Ah,13

boot_drv        db 0
is_dos          db 0
cirrus_det      db 0
pending_key     db 0
thunk_ptr       dw 0000h, 3000h
lfsr_seed       dd 0
hb_count        dd 0
hb_chars        db '|/-\'
cur_pass_no     dw 1
viewer_buf      dw TXT_BUF
viewer_len      dw TXT_BYTES
viewer_end      dw TXT_BUF + TXT_BYTES
stress_passes   dw 2
retain_ticks    dw 3
bench_ticks     dw 4
tmp_vticks      dw 2
tmp_isa_kops      dw 0
tmp_ram_mbs     dw 0
tmp_vram_mbs    dw 0
io_lba          dw 0
io_buf          dw 0
wv_lba          dw 0
wv_buf          dw 0
cur_step_str    dw msg_step_ok
row_tmp_buf     db '              ', 0
num_tmp_buf     db '        ', 0

fn_sta          db 'AUTOTUNE.STA', 0
fn_txt          db 'RESULTS.TXT', 0
fn_log          db 'BOOTLOG.TXT', 0
fn_batch_root   db 'C:\TUNED.BAT', 0
fn_batch_floppy db 'A:\TUNED.BAT', 0
fn_acctune_root db 'C:\ACCTUNE.COM', 0
fn_acctune_utils db 'C:\UTILS\ACCTUNE.COM', 0
fn_acctune_local db 'ACCTUNE.COM', 0
dos_floppy      db 0
dos_acctune_path:
        times 128 db 0
batch_program   dw fn_acctune_root
copy_source     dw 0
copy_dest       dw 0
export_status   db 0
export_messages dw bat_pending, bat_ineligible, bat_saved, bat_failed, bat_missing, bat_partial, bat_install
bat_pending     db 0
bat_ineligible  db ' No batch exported: baseline did not pass all three rounds.', 13,10,0
bat_saved       db ' TUNED.BAT saved. Test DOS/Windows 95 manually before using at startup.', 13,10,0
bat_failed      db ' ERROR: Could not write TUNED.BAT. See the winning command below.', 13,10,0
bat_missing     db ' ERROR: Matching ACCTUNE.COM unavailable on C:. Put the matching version', 13,10
                db ' in C:\ or C:\UTILS and reopen AUTOTUNE to export.', 13,10,0
bat_partial     db ' C:\TUNED.BAT saved; could not update A:\TUNED.BAT.', 13,10,0
bat_install     db ' A:\TUNED.BAT saved; use A:\INSTALL to install on C:.', 13,10,0
bat_header      db '@ECHO OFF',13,10
                db 'IF "%1"=="/CHECK" GOTO CHECK',13,10
                db 'REM PB430 L1-only, round 3 winner. Apply from clean real-mode DOS.',13,10,0
bat_options     db ' /L1 /PW- ',0
bat_footer      db 13,10,'GOTO END',13,10,':CHECK',13,10,'SET PB430WIN=YES',13,10,':END',13,10,0
bat_no_winner   db '@ECHO OFF',13,10,'SET PB430WIN=',13,10
                db 'ECHO No completed, verified profile is available.',13,10,0

msg_v86_err     db 'AUTOTUNE requires Real Mode (boot AUTOTUNE.IMG or press F5 before EMM386).', 0Dh, 0Ah, '$'
msg_high_err    db 'AUTOTUNE needs its 384 KB scratch area in conventional RAM; boot clean DOS (F5).', 0Dh, 0Ah, '$'
msg_hardware    db 'AUTOTUNE needs 512 KB conventional RAM and external L2 disabled.',13,10,0
msg_disk_failure db 'AUTOTUNE stopped: could not safely save recovery data. Check the disk.',13,10,0
msg_dos_done    db 'AUTOTUNE: Hardware restored to safe stock. See RESULTS.TXT for report.', 0Dh, 0Ah, '$'
msg_halted      db 'PB430 Auto-Tuner stopped safely (stock timings restored). Safe to remove disk or reboot.', 0Dh, 0Ah, 0

ui_hdr_title    db 'PB430 / ACC2168GT L1-only Sweep v2.0', 0
ui_boots_lbl    db '   Boots/Resets: ', 0
ui_lock_msg1    db 'RECOVERED LOCKUP on Profile #', 0
ui_lock_msg2    db ' (Round ', 0
ui_lock_msg3    db ') -> Marked LOCKED & continuing!', 0
ui_clean_msg    db 'Pre-commit active: if any setting locks up, press RESET to log & continue.', 0
ui_rnd_lbl      db 'State: Round ', 0
ui_prof_lbl     db '  |  Active: #', 0
ui_top_hdr      db 'TOP WINNERS:  ID Name                   Score   VLB-MBs RAM-MBs Rnd', 0
ui_win_hdr      db 'ACTIVE SWEEP: ID Name                   Status          Score   VLB   RAM', 0
ui_log_hdr      db 'VERBOSE ACTIVITY LOG (live play-by-play, persisted to A:\BOOTLOG.TXT):', 0
ui_keys_bar     db '[Space]=Pause  [S]=Results  [L]=BootLog  [K]=Skip  [R]=Retest All  [Q]=Exit', 0
ui_sum_hdr      db 'RESULTS.TXT VIEWER  ([R]=Retest All  [L]=BootLog  Up/Dn/PgUp/PgDn  [Q]=Exit)', 0
ui_logv_hdr     db 'BOOTLOG.TXT VIEWER  ([R]=Retest All  [S]=Results  Up/Dn/PgUp/PgDn  [Q]=Exit)', 0
ui_sum_keys     db '[R]=Retest All  [Up/Dn/PgUp/PgDn]=Scroll  [S]=Results [L]=BootLog  [Q]=Exit', 0

ui_lhw_pfx      db 'Live HW: 04=', 0
ui_lhw_05       db ' 05=', 0
ui_lhw_0b       db ' 0B=', 0
ui_lhw_18       db ' 18=', 0
ui_lhw_1e       db ' 1E=', 0
ui_lhw_ps       db ' | Pass:', 0
ui_lhw_op       db ' Op:', 0
ui_lhw_vl       db ' Val:', 0

lbl_idle        db 'Idle  '
lbl_settle      db 'Settle'
lbl_fill        db 'Fill  '
lbl_rmw         db 'RMW   '
lbl_ver         db 'Verify'
lbl_evict       db 'Evict '
lbl_thunk       db 'CodeFt'
lbl_vlb         db 'VlbRAM'
lbl_seed        db 'RfSeed'
lbl_hold        db 'RfHold'
lbl_rver        db 'RfVer '
lbl_bisa         db 'ISA I/O'
lbl_b384        db 'B384K '
lbl_bvlb        db 'BVLB  '

ev_fresh_boot   db 'Initialized fresh sweep; scrubbed ACC2168/VGA to safe stock.', 0
ev_resumed_boot db 'Rebooted cleanly; scrubbed ACC2168/VGA & loaded saved state.', 0
ev_rnd_adv      db '=== Round complete! Advancing survivors to next round ===', 0
ev_all_done     db '=== ALL 3 ROUNDS COMPLETE! Saved to A:\RESULTS.TXT ===', 0
ev_lock1        db '*** LOCKUP RECOVERED on ', 0
ev_lock2        db ' -> Marked LOCKED & advancing ***', 0
ev_prec         db 'Pre-commit & 550ms settle -> ', 0
ev_pass1        db 'PASS -> Score=', 0
ev_pass2        db '  VLB=', 0
ev_pass3        db ' MB/s  RAM=', 0
ev_pass4        db ' MB/s (scrub OK)', 0
ev_fail1        db 'FAIL at Subtest #', 0
ev_fail2        db ' -> Soft-caught error, scrubbed safely to stock', 0

msg_boot_cd     db 'Auto-resuming sweep in 2s... (Press [Space] to pause, [S] for summary)', 0
msg_paused      db 'PAUSED (safe stock timings active). [Space]=Resume [S]=Summary [R]=Reset [Q]=Quit', 0
msg_ask_rst     db 'Wipe all saved results and restart from Round 1 Profile #00? [Y/N]', 0
msg_step0       db 'Step [0/6]: Committing pending profile to floppy + 550ms head settle...', 0
msg_step1       db 'Step [1/6]: Applying chipset settings and checking ISA timer I/O...', 0
msg_step2       db 'Step [2/6]: 384 KB Burst LFSR + Opposite-Polarity + Byte/Word RMW stress...', 0
msg_step3       db 'Step [3/6]: 128K/256K row thrash + cross-page read-after-write...', 0
msg_step4       db 'Step [4/6]: Cross-Segment Dynamic FAR Code-Fetch & I-Cache stress...', 0
msg_step5       db 'Step [5/6]: Cirrus VLB VRAM stress + DRAM Slow-Refresh Retention hold...', 0
msg_step6       db 'Step [6/6]: Measuring ISA I/O, 384K DRAM & VLB VRAM throughput...', 0
msg_step_ok     db 'Idle (chipset scrubbed to safe stock defaults).', 0

rpt_line_eq     db '==============================================================================', 0Dh, 0Ah, 0
rpt_line_dash   db '------------------------------------------------------------------------------', 0Dh, 0Ah, 0
rpt_title       db ' PACKARD BELL PB430 / ACC2168GT PROGRESSIVE AUTO-TUNER REPORT (RESULTS.TXT)', 0Dh, 0Ah, 0
rpt_state_lbl   db ' Status:   ', 0
rpt_rnd_lbl     db 'IN PROGRESS (Round ', 0
rpt_of3_lbl     db '/3)', 0
rpt_complete    db 'ALL 3 ROUNDS COMPLETE', 0
rpt_boots_lbl   db '  |  Boots/Resets: ', 0
rpt_vga_lbl     db '  |  Cirrus VLB: ', 0
rpt_breg_lbl    db ' BootRegs(00..1Ch): ', 0
rpt_inflight1   db ' >>> CURRENTLY TESTING #', 0
rpt_inflight2   db ' (Round ', 0
rpt_inflight3   db ') - IF LOG ENDS HERE, THIS PROFILE LOCKED! <<<', 0Dh, 0Ah, 0
rpt_top_hdr     db ' Rk ID    Score   VLB    RAM    ISA  Rnd  Profile Name', 0Dh, 0Ah
                db '                  MiB/s  MiB/s  kreads/s', 0Dh, 0Ah, 0
rpt_cmd_pfx     db '        ACCTUNE /L1 /PW- ', 0
rpt_all_hdr     db ' ID Name                   Status           Score   VLB   RAM   ISA', 0Dh, 0Ah, 0
rpt_noscore     db '    ---   ---   ---   ---', 0
rpt_sp2         db '  ', 0
s_yes           db 'YES', 0
s_no            db 'NO', 0
s_none          db 'NONE', 0

st14_testing    db '>> TESTING << '
st14_untested   db 'UNTESTED      '
st14_pass1      db 'PASS R1       '
st14_pass2      db 'PASS R2       '
st14_pass3      db 'PASS R3 (OK)  '
st14_diagok     db 'DIAG COMPLETE '
st14_skvga      db 'SKIP(NoCirrus)'
st14_skman      db 'SKIP(Manual)  '
st6_fail        db 'FAIL@R'
st8_locked      db 'LOCKED@R'

; Generated masks and command strings from autotune_profiles.txt
prof_table:
