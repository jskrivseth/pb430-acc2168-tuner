; ============================================================================
; autotune.asm - PB430 / ACC2168GT Progressive Hardware Auto-Tuner v1.0
; ============================================================================
; Runs either:
;   1) Directly from AUTOTUNE.IMG FAT12 boot sector (no MS-DOS needed; uses
;      BIOS INT 10h/13h/16h and atomic fixed-LBA floppy persistence), OR
;   2) As AUTOTUNE.COM from Real-Mode MS-DOS (uses pre-allocated fixed-size
;      AUTOTUNE.STA & RESULTS.TXT with INT 21h AH=68h commit/flush).
;
; Crash/Lockup-Proof Loop Protocol:
;   1. Scrubs ACC2168, External L2 (via D000h Shadow RAM clean-out), CPU L1,
;      and Cirrus VLB VGA to safe PB430 stock state BEFORE any disk I/O.
;   2. Writes pending (Round, Profile, IN_FLIGHT=1) to AUTOTUNE.STA + updates
;      RESULTS.TXT, reads back sectors to force physical write flush, and
;      waits 10 BIOS ticks (~550 ms) for floppy/Gotek settle BEFORE touching
;      any hardware tuning register.
;   3. Executes L2 hardware diag & L2 tag-init/soft-gate from ACC2168 internal
;      D000:0000 Shadow RAM (avoiding both conventional DRAM and VLB bus).
;   4. Runs progressive 3-round stress + MB/s benchmark (R1 ~2s, R2 ~5.5s,
;      R3 ~14s), scrubs back to stock, records PASS/FAIL + speeds, and loops.
; ============================================================================

bits 16
org 100h

; Disk layout constants on AUTOTUNE.IMG v1.2 (1.44 MB FAT12)
; Root Dir Entry 0 = Volume Label 'PB430_TUNE' (0 data clusters)
; File 1: AUTOTUNE.COM = LBA 33..66  (34 sectors = 17,408 bytes)
; File 2: AUTOTUNE.STA = LBA 67..68  ( 2 sectors =  1,024 bytes)
; File 3: RESULTS.TXT  = LBA 69..92  (24 sectors = 12,288 bytes)
; File 4: BOOTLOG.TXT  = LBA 93..124 (32 sectors = 16,384 bytes)
; File 5: ACCTUNE.COM  = LBA 125..138
; File 6: README.TXT   = LBA 139..141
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

NUM_PROFILES    equ 48
PROF_REC_LEN    equ 64

; Profile flag bits
FL_L1           equ 01h
FL_L2           equ 02h
FL_VGA          equ 08h
FL_L1GATE       equ 20h                 ; Run sh_l2_gate with CPU L1 ON (486 KEN# burst!)
FL_NOPAGE       equ 40h                 ; Test with 05h b4=0 (Page Mode OFF)
FL_DIAG         equ 80h

; Profile status codes
ST_UNTESTED     equ 0
ST_PASS_R1      equ 1
ST_PASS_R2      equ 2
ST_PASS_R3      equ 3
ST_FAIL         equ 4
ST_LOCKED       equ 5
ST_SKIP         equ 6
ST_GATE_FAIL    equ 7                   ; Caught softly in D000h L2 Gate (DET = G#1..6)

; BSS layout past code/rodata inside 64 KB segment (04600h..0C0FFh)
; (04100h..044FFh in AUTOTUNE.IMG holds pristine FAT0 + ROOT0 sectors for self-heal)
PRISTINE_FAT0   equ 4100h               ; 512 bytes  (4100h..42FFh, file off 16384)
PRISTINE_ROOT0  equ 4300h               ; 512 bytes  (4300h..44FFh, file off 16896)
STATE_BUF       equ 4600h               ; 1024 bytes (4600h..49FFh)
VERIFY_BUF      equ 4A00h               ; 512 bytes  (4A00h..4BFFh)
D000_BAK        equ 4C00h               ; 1024 bytes (4C00h..4FFFh)
RANK_IDX        equ 5000h               ; 48 bytes
LOG_LINE_TMP    equ 5040h               ; 80 bytes
TXT_BUF         equ 5100h               ; 12288 bytes (5100h..80FFh)
LOG_BUF         equ 8100h               ; 8192 bytes  (8100h..A0FFh)

ST_HDR_MAGIC    equ 4600h               ; 6B 'ATST2',0
ST_VER          equ 4606h               ; 1B (2)
ST_PHASE        equ 4608h               ; 1B (1..3, 4=done)
ST_CUR_IDX      equ 4609h               ; 1B (0..47)
ST_IN_FLIGHT    equ 460Ah               ; 1B (0/1)
ST_SRAM_OK      equ 460Bh               ; 1B (0/1/FFh)
ST_CIRRUS_OK    equ 460Ch               ; 1B (0/1)
ST_LAST_LOCK    equ 460Dh               ; 1B (FFh or 0..47)
ST_LAST_LRND    equ 460Eh               ; 1B
ST_D32_A        equ 4610h               ; 4B
ST_D32_B        equ 4614h               ; 4B
ST_ALIAS_MASK   equ 4618h               ; 4B
ST_BASE_RAW     equ 461Ch               ; 4B
ST_ARR_STAT     equ 4620h               ; 48B
ST_ARR_DET      equ 4650h               ; 48B
ST_ARR_SCORE    equ 4680h               ; 96B (48 words)
ST_ARR_L2       equ 46E0h               ; 96B (48 words)
ST_ARR_RAM      equ 4740h               ; 96B (48 words)
ST_BOOT_CNT     equ 47A0h               ; 2B
ST_LOG_CNT      equ 47A4h               ; 2B
ST_G1_VEC       equ 47A8h               ; 24B (first L2 gate full 6-dword sample)
ST_BOOT_REGS    equ 47C0h               ; 16B (boot snapshot of 00..1Ch)
ST_ARR_M0       equ 4800h               ; 192B (48 dwords: per-profile M0 readback)
ST_ARR_W1       equ 48C0h               ; 192B (48 dwords: per-profile W1 readback)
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
        mov     ax, cs
        cmp     ax, 1F00h
        jbe     init_common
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
        ; Set standard 80x25 16-color VGA text mode & hide cursor
        mov     ax, 0003h
        int     10h
        mov     ah, 01h
        mov     cx, 2000h
        int     10h

        ; Snapshot all 16 key boot registers + board-preserved ACC2168 registers
        mov     si, boot_reg_ids
        mov     di, boot_reg_snap
        mov     cx, 16
.snap_lp:
        mov     al, [si]
        call    acc_rd
        mov     [di], al
        inc     si
        inc     di
        loop    .snap_lp

        mov     al, 01h
        call    acc_rd
        mov     [stock_r01], al

        mov     al, 02h
        call    acc_rd
        and     al, 3Bh
        mov     [orig_r02], al

        mov     al, 05h
        call    acc_rd
        and     al, 0FCh
        or      al, 10h                 ; Page mode ON, /2 stock refresh
        mov     [stock_r05], al

        mov     al, 06h
        call    acc_rd
        mov     [stock_r06], al

        mov     al, 07h
        call    acc_rd
        mov     [stock_r07], al

        mov     al, 12h
        call    acc_rd
        and     al, 7Fh                 ; stock 2T Page RAS-to-CAS
        mov     [stock_r12], al

        mov     al, 18h
        call    acc_rd
        and     al, 8Ch
        or      al, 20h
        mov     [stock_r18], al

        mov     al, 19h
        call    acc_rd
        and     al, 0F8h
        mov     [stock_r19], al

        call    vga_probe
        mov     [cirrus_det], al

        ; Save original D000:0000..03FF Shadow RAM once on startup
        call    open_d000_rw
        push    ds
        mov     ax, 0D000h
        mov     ds, ax
        mov     ax, cs
        mov     es, ax
        xor     si, si
        mov     di, D000_BAK
        mov     cx, 0400h
        rep     movsb
        pop     ds

        ; Verify D000:0000 Shadow RAM works via dry-run SH_NOP (AL=0)
        call    stage_d000_kernel
        mov     ax, 0D000h
        mov     es, ax
        mov     si, sh_code
        xor     di, di
        mov     cx, sh_code_end - sh_code
        repe    cmpsb
        je      d000_ok
        jmp     fatal_d000

d000_ok:
        mov     ax, cs
        mov     es, ax
        xor     al, al
        call    far [cs:d000_far_ptr]

        ; Scrub chipset, L2, L1, and Cirrus VGA to safe stock BEFORE any disk I/O
        call    scrub_safe_state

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

        ; Check L2 presence gate (set by Profile #00)
        test    byte [si], FL_L2
        jz      ml_run_prof
        cmp     byte [ST_SRAM_OK], 0
        jne     ml_run_prof
        mov     byte [ST_ARR_STAT + bx], ST_SKIP
        mov     byte [ST_ARR_DET + bx], 0FEh
        jmp     ml_save_and_next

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

        ; 3) Dispatch Profile #00 (Hardware L2 Probe) vs #01..#47 (Stress+Bench)
        movzx   bx, byte [ST_CUR_IDX]
        call    get_prof_ptr
        test    byte [si], FL_DIAG
        jz      .normal_prof

        call    exec_profile_diag
        call    log_event_diag_done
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
        cmp     al, 1
        jne     .soft_stress_fail
        mov     byte [ST_ARR_STAT + bx], ST_GATE_FAIL
        mov     al, [last_gate_step]
        mov     [ST_ARR_DET + bx], al
        jmp     .post_prof
.soft_stress_fail:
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

ml_save_and_next:
        inc     byte [ST_CUR_IDX]
        call    commit_all_to_disk
        call    draw_dashboard
        jmp     main_loop

ml_advance_no_io:
        inc     byte [ST_CUR_IDX]
        jmp     main_loop

enter_done_view:
        call    scrub_safe_state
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
        call    restore_d000_orig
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

fatal_d000:
        call    restore_d000_orig
        mov     ax, 0003h
        int     10h
        mov     si, msg_d000_err
        call    bios_print_z
        cmp     byte [is_dos], 1
        jne     halt_spin
        mov     ax, 4C04h
        int     21h

; ============================================================================
; Hardware Control: ACC2168, CPU L1, Cirrus VGA, and D000h Shadow RAM Kernel
; ============================================================================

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

open_d000_rw:
        mov     al, [orig_r02]
        and     al, 0DFh                ; clear bit 5 (unlock shadow writes)
        or      al, 04h                 ; set bit 2 (enable D000h 64K internal shadow RAM)
        mov     ah, al
        mov     al, 02h
        call    acc_wr
        ret

restore_d000_orig:
        call    open_d000_rw
        push    ds
        push    es
        mov     ax, cs
        mov     ds, ax
        mov     ax, 0D000h
        mov     es, ax
        mov     si, D000_BAK
        xor     di, di
        mov     cx, 0400h
        rep     movsb
        pop     es
        pop     ds
        mov     al, 02h
        mov     ah, [orig_r02]
        call    acc_wr
        ret

stage_d000_kernel:
        call    open_d000_rw
        push    ds
        push    es
        mov     ax, cs
        mov     ds, ax
        mov     ax, 0D000h
        mov     es, ax
        mov     si, sh_code
        xor     di, di
        mov     cx, sh_code_end - sh_code
        rep     movsb
        mov     si, alias_tbl
        mov     di, 0300h
        mov     cx, 136
        rep     movsb
        pop     es
        pop     ds
        ret

; ---- call_d000: invoke D000:0000 with AL=op, BL=r04, BH=r1e, CL=r1a, CH=l1g ----
call_d000:
        push    ds
        push    es
        push    bp
        mov     [sh_arg_op], al
        mov     [sh_arg_bx], bx
        mov     [sh_arg_cx], cx
        call    stage_d000_kernel

        cli
        mov     al, 8Dh                 ; mask NMI
        out     70h, al
        out     0EDh, al

        ; Pause CPU L1 unless CH != 0 (FL_L1GATE 486 KEN# burst gate test!)
        mov     eax, cr0
        or      eax, 60000000h
        cmp     byte [sh_arg_cx + 1], 0
        je      .set_cr0
        and     eax, 9FFFFFFFh
.set_cr0:
        mov     cr0, eax
        wbinvd

        mov     [saved_ss], ss
        mov     [saved_sp], sp
        mov     dx, 0D000h
        mov     ss, dx
        mov     sp, 03FEh
        mov     es, dx
        mov     al, [cs:sh_arg_op]
        mov     bx, [cs:sh_arg_bx]
        mov     cx, [cs:sh_arg_cx]
        call    far [cs:d000_far_ptr]

        mov     ss, [cs:saved_ss]
        mov     sp, [cs:saved_sp]
        mov     dx, cs
        mov     ds, dx
        mov     es, dx
        mov     [sh_ret_al], al

        mov     al, 0Dh                 ; unmask NMI
        out     70h, al
        out     0EDh, al
        sti

        pop     bp
        pop     es
        pop     ds
        mov     al, [sh_ret_al]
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

l1_off:
        cli
        mov     eax, cr0
        or      eax, 60000000h
        mov     cr0, eax
        wbinvd
        push    es
        mov     ax, 0040h
        mov     es, ax
        and     byte [es:00BBh], 7Fh
        pop     es
        sti
        ret

; ---- scrub_safe_state: return L2, ACC2168, L1, and Cirrus VGA to safe stock ----
scrub_safe_state:
        pusha
        ; Flush & turn L2 OFF cleanly from D000:0000 if L2 is active (or dirty)
        mov     al, 03h                 ; SH_L2_FLUSH_OFF
        xor     bx, bx
        xor     cx, cx
        call    call_d000

        ; Restore all PB430 stock cacheless register values
        mov     al, 01h
        mov     ah, [stock_r01]
        call    acc_wr

        mov     al, 02h
        mov     ah, [orig_r02]
        or      ah, 04h
        and     ah, 0BFh
        call    acc_wr

        mov     al, 04h
        mov     ah, 54h
        call    acc_wr

        mov     al, 05h
        mov     ah, [stock_r05]
        call    acc_wr

        mov     al, 06h
        mov     ah, [stock_r06]
        call    acc_wr

        mov     al, 07h
        mov     ah, [stock_r07]
        call    acc_wr

        mov     al, 0Bh
        mov     ah, 05h
        call    acc_wr

        mov     al, 12h
        mov     ah, [stock_r12]
        call    acc_wr

        mov     cx, 6
        mov     bl, 0Ch
.z_nc:
        mov     al, bl
        xor     ah, ah
        call    acc_wr
        inc     bl
        loop    .z_nc

        mov     al, 19h
        mov     ah, [stock_r19]
        call    acc_wr

        mov     al, 18h
        mov     ah, [stock_r18]
        call    acc_wr

        mov     al, 1Ah
        mov     ah, 24h
        call    acc_wr

        mov     al, 1Dh
        xor     ah, ah
        call    acc_wr

        mov     al, 1Eh
        xor     ah, ah
        call    acc_wr

        ; Restore Cirrus CL-GD542x VLB to stock 2T I/O (SR16) and 50.1 MHz MCLK (SR1F)
        cmp     byte [cirrus_det], 0
        je      .vga_done
        mov     al, 16h
        mov     bh, 3Fh
        mov     bl, 0C0h                ; 2T VLB I/O (stock D8h upper bits)
        call    vga_rmw
        mov     al, 1Fh
        mov     bh, 0C0h
        mov     bl, 1Ch                 ; 50.1 MHz stock MCLK
        call    vga_rmw
.vga_done:
        ; Keep CPU L1 ON during baseline UI & disk I/O
        call    l1_on
        popa
        ret

; ---- vga_probe & vga_rmw (Cirrus CL-GD542x Sequencer 3C4h/3C5h) ----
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
; Profile #00 (Hardware L2 Diag) & Profiles #01..#47 Execution + Stress + Bench
; ============================================================================

exec_profile_diag:
        mov     word [cur_step_str], msg_step_dg
        call    update_step_banner

        ; Set POST-exact registers for EKH probe (1Dh=00, 1Eh=00, 02h b6=0, 0Bh=15h)
        mov     al, 02h
        mov     ah, [orig_r02]
        and     ah, 9Fh
        or      ah, 04h
        call    acc_wr
        mov     al, 1Dh
        xor     ah, ah
        call    acc_wr
        mov     al, 1Eh
        xor     ah, ah
        call    acc_wr
        mov     al, 0Bh
        mov     ah, 15h
        call    acc_wr

        mov     al, 01h                 ; SH_DIAG
        xor     bx, bx
        xor     cx, cx
        call    call_d000

        ; Copy D32_A, D32_B, and 17-bit alias_mask out of D000:0390..039B
        push    ds
        mov     ax, 0D000h
        mov     ds, ax
        mov     eax, [0390h]
        mov     [cs:ST_D32_A], eax
        mov     eax, [0394h]
        mov     [cs:ST_D32_B], eax
        mov     eax, [0398h]
        mov     [cs:ST_ALIAS_MASK], eax
        pop     ds

        ; Determine if SRAM chips are physically installed (not floating FFFFFFFFh)
        mov     byte [ST_SRAM_OK], 1
        cmp     dword [ST_D32_A], 0FFFFFFFFh
        jne     .sram_done
        cmp     dword [ST_D32_B], 0FFFFFFFFh
        jne     .sram_done
        mov     byte [ST_SRAM_OK], 0
.sram_done:
        mov     byte [ST_ARR_STAT + 0], ST_PASS_R3
        mov     byte [ST_ARR_DET + 0], 0
        ret

; ---- exec_profile_test: apply profile BX, run 6-stage progressive stress + bench ----
; Returns AL = 0 (PASS), 1..6 (FAIL subtest code), or 0FEh (user key interrupt)
exec_profile_test:
        movzx   bx, byte [ST_CUR_IDX]
        call    get_prof_ptr            ; SI = 64-byte profile struct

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

        ; ---- Subtest 1: Apply Hardware Settings (+ D000h L2 Soft Gate) ----
        mov     word [cur_step_str], msg_step1
        call    update_step_banner

        ; Byte 1: r01_ovr (00h = stock_r01)
        mov     ah, [si + 1]
        cmp     ah, 0
        jne     .w_01
        mov     ah, [stock_r01]
.w_01:
        mov     al, 01h
        call    acc_wr

        ; Byte 3: r06_ovr (00h = stock_r06)
        mov     ah, [si + 3]
        cmp     ah, 0
        jne     .w_06
        mov     ah, [stock_r06]
.w_06:
        mov     al, 06h
        call    acc_wr

        ; Byte 4: r07_ovr (00h = stock_r07, else merge low 5 bits)
        mov     ah, [stock_r07]
        cmp     byte [si + 4], 0
        je      .w_07
        and     ah, 0E0h
        or      ah, [si + 4]
.w_07:
        mov     al, 07h
        call    acc_wr

        ; Byte 5: r0b
        mov     al, 0Bh
        mov     ah, [si + 5]
        call    acc_wr

        ; Byte 6: r12_or (80h = 3T Page RAS-to-CAS)
        mov     ah, [stock_r12]
        or      ah, [si + 6]
        mov     al, 12h
        call    acc_wr

        ; Byte 7: r18_bits (00h = RA-, 20h = RA+, 23h = /R8 /BR4 /AT- on #02)
        mov     ah, [stock_r19]
        test    byte [si + 7], 02h
        jz      .w_19
        or      ah, 03h                 ; /BR4 when BR bit set
.w_19:
        mov     al, 19h
        call    acc_wr

        mov     ah, [stock_r18]
        and     ah, 8Ch
        or      ah, [si + 7]
        mov     al, 18h
        call    acc_wr

        ; 05h: FL_NOPAGE clears bit 4; FL_VGA (#02) sets /R8 (02h)
        mov     ah, [stock_r05]
        test    byte [si], FL_NOPAGE
        jz      .chk_05_r8
        and     ah, 0EFh                ; disable Page Mode!
.chk_05_r8:
        test    byte [si], FL_VGA
        jz      .w_05
        or      ah, 02h                 ; /R8 on #02 reference winner
.w_05:
        mov     al, 05h
        call    acc_wr

        ; Cirrus VLB settings if profile has FL_VGA (#02) and Cirrus present
        test    byte [si], FL_VGA
        jz      .vga_applied
        cmp     byte [cirrus_det], 0
        je      .vga_applied
        mov     al, 16h
        mov     bh, 3Fh
        mov     bl, 00h                 ; 1T /VIO
        call    vga_rmw
        mov     al, 1Fh
        mov     bh, 0C0h
        mov     bl, 20h                 ; 57.3 MHz /VM57
        call    vga_rmw
.vga_applied:

        ; Apply L2 (if FL_L2) via D000:0000 Tag-Init + Soft Gate, else set 04h directly
        test    byte [si], FL_L2
        jz      .no_l2

        mov     al, [orig_r02]
        and     al, 0DFh
        or      al, 44h                 ; b6=1 CacheAttr, b2=1 D000h Shadow
        mov     ah, al
        mov     al, 02h
        call    acc_wr

        mov     al, 0Ch
        mov     ah, 0Bh
        call    acc_wr
        mov     al, 0Dh
        mov     ah, 40h
        call    acc_wr
        mov     al, 0Eh
        mov     ah, 0Ch
        call    acc_wr
        mov     al, 0Fh
        mov     ah, 80h
        call    acc_wr
        mov     al, 10h
        xor     ah, ah
        call    acc_wr
        mov     al, 11h
        xor     ah, ah
        call    acc_wr

        ; Select 1Dh from r1e[1:0] (00->7Fh 32K, 01->FCh 128K, 10->FEh 64K, 11->F8h 256K)
        mov     dl, [si + 9]
        and     dl, 03h
        mov     ah, 0FCh
        cmp     dl, 00h
        jne     .chk_1d_64
        mov     ah, 7Fh
        jmp     .w_1d
.chk_1d_64:
        cmp     dl, 02h
        jne     .chk_1d_256
        mov     ah, 0FEh
        jmp     .w_1d
.chk_1d_256:
        cmp     dl, 03h
        jne     .w_1d
        mov     ah, 0F8h
.w_1d:
        mov     al, 1Dh
        call    acc_wr

        mov     bl, [si + 2]            ; target r04 (with b0=1)
        mov     bh, [si + 9]            ; target r1e
        mov     cl, [si + 8]            ; target r1a_norm (24h, A4h, 04h, 20h...)
        mov     ch, 0
        test    byte [si], FL_L1GATE
        jz      .do_d000_l2
        mov     ch, 1
.do_d000_l2:
        push    si
        mov     al, 02h                 ; SH_L2_ON_AND_GATE
        call    call_d000
        pop     si
        push    ax
        call    save_gate_snapshot
        pop     ax
        cmp     al, 0
        je      .set_l1_mode
        mov     [last_gate_step], al
        call    log_event_gate_mismatch
        mov     al, 1                   ; Subtest 1 FAIL: L2 Soft Gate mismatch!
        ret

.no_l2:
        mov     al, 04h
        mov     ah, [si + 2]            ; cacheless r04 (b0=0)
        call    acc_wr

.set_l1_mode:
        test    byte [si], FL_L1
        jz      .want_l1_off
        call    l1_on
        jmp     .subtest2
.want_l1_off:
        call    l1_off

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

; ---- stress_evict_and_raw: 128K/256K L2 tag thrash + cross-page Posted-Write RAW ----
stress_evict_and_raw:
        push    ds
        push    es
        mov     ax, 2000h
        mov     ds, ax
        mov     ax, 4000h               ; +128 KB (same 128K L2 index, different tag!)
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

; ---- run_benchmarks: measure 64K Cache R/W, 384K DRAM R/W, and VLB VRAM MB/s ----
; Formula: rate_x10 (0.1 MiB/s) = (blocks_4k * 71119) / (ticks * 100000)
run_benchmarks:
        push    ds
        push    es

        ; 1) 64 KB Cache-Resident R/W (2000:0000..FFFF -> misses 16K L1, hits 128K L2!)
        xor     ax, ax
        mov     si, lbl_b64
        call    update_live_hw
        call    pulse_hb
        mov     cx, [bench_ticks]
        call    sync_bda_tick           ; EAX = fresh tick start
        mov     ebx, eax
        movzx   edx, cx
        add     ebx, edx                ; EBX = target end tick
        xor     ebp, ebp                ; EBP = 4 KB blocks transferred
        mov     ax, 2000h
        mov     ds, ax
        mov     ax, 0040h
        mov     es, ax
        xor     si, si
.b64_blk:
        mov     cx, 128                 ; 128 * 32B = 4,096 bytes per block
.b64_in:
        mov     eax, [si]
        mov     edx, [si + 4]
        mov     [si + 8], eax
        mov     [si + 12], edx
        mov     eax, [si + 16]
        mov     edx, [si + 20]
        mov     [si + 24], eax
        mov     [si + 28], edx
        add     si, 32
        dec     cx
        jnz     .b64_in
        inc     ebp
        cmp     [es:006Ch], ebx
        jb      .b64_blk

        mov     ax, cs
        mov     ds, ax
        mov     eax, ebp
        movzx   ecx, word [bench_ticks]
        call    blocks_to_mbs10
        mov     [tmp_l2_mbs], ax

        ; 2) 384 KB DRAM-Streaming R/W (cycles 2000h..7000h -> misses 128K L2 too!)
        mov     ax, [tmp_l2_mbs]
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

        ; 3) VLB VRAM Write (BA00:0000..0FFF, 2 ticks in R1/R2, 4 ticks in R3)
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
        mov     [si], eax
        mov     [si + 4], eax
        mov     [si + 8], eax
        mov     [si + 12], eax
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
        mov     ax, [tmp_l2_mbs]
        mov     [ST_ARR_L2 + bx], ax
        mov     ax, [tmp_ram_mbs]
        mov     [ST_ARR_RAM + bx], ax

        ; raw = 50*l2 + 35*ram + 15*vram
        movzx   eax, word [tmp_l2_mbs]
        imul    eax, eax, 50
        movzx   edx, word [tmp_ram_mbs]
        imul    edx, edx, 35
        add     eax, edx
        movzx   edx, word [tmp_vram_mbs]
        imul    edx, edx, 15
        add     eax, edx
        jnz     .raw_nz
        inc     eax
.raw_nz:
        cmp     byte [ST_CUR_IDX], 1
        jne     .calc_pct
        mov     [ST_BASE_RAW], eax
        mov     word [ST_ARR_SCORE + bx], 1000  ; #01 Stock = 100.0%
        jmp     .bench_done

.calc_pct:
        mov     ecx, [ST_BASE_RAW]
        cmp     ecx, 0
        jne     .have_base
        mov     [ST_BASE_RAW], eax
        mov     ecx, eax
.have_base:
        imul    eax, eax, 1000
        mov     edx, ecx
        shr     edx, 1
        add     eax, edx
        xor     edx, edx
        div     ecx
        mov     [ST_ARR_SCORE + bx], ax

.bench_done:
        pop     es
        pop     ds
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
; Self-Contained Position-Independent D000:0000 Shadow RAM Kernel
; ============================================================================
; Fixed D000h layout:
;   0000h..027Fh: sh_code
;   0280h..0307h: alias_tbl (136 bytes)
;   0310h..031Bh: diag_d32_a(4), diag_d32_b(4), alias_mask(4)
;   0320h..0327h: gate_fail_step(1), pad(3), gate_bad_val(4)
;   03FEh:        top of D000h stack
sh_code:
        cmp     al, 00h
        jne     sh_chk_diag
        xor     al, al
        retf

sh_chk_diag:
        cmp     al, 01h
        je      sh_do_diag
        cmp     al, 02h
        je      sh_l2_gate
        jmp     sh_l2_off

; ---- AL=01h: POST-exact EKH Data SRAM & A2..A18 Pin Alias Probe ----
; ZERO stack CALL/RET instructions while EKH is active!
sh_do_diag:
        mov     al, 04h
        out     0F2h, al
        out     0EDh, al
        mov     al, 33h
        out     0F3h, al
        out     0EDh, al

        mov     al, 1Ah
        out     0F2h, al
        out     0EDh, al
        mov     al, 0B4h
        out     0F3h, al
        out     0EDh, al

        mov     ax, 4000h
        mov     ds, ax
        xor     si, si
        mov     eax, 0A55A3CC3h
        mov     [si], eax
        mov     si, 0010h
        mov     eax, 5AA5C33Ch
        mov     [si], eax
        xor     si, si
        mov     eax, [si]
        mov     [es:0390h], eax

        mov     si, 0020h
        mov     eax, 5AA5C33Ch
        mov     [si], eax
        mov     si, 0030h
        mov     eax, 0A55A3CC3h
        mov     [si], eax
        mov     si, 0020h
        mov     eax, [si]
        mov     [es:0394h], eax

        mov     si, 0040h
        mov     eax, 33BB55AAh
        mov     [si], eax
        mov     si, 0050h
        mov     eax, 0CC44AA55h
        mov     [si], eax
        mov     si, 0040h
        mov     edx, [si]               ; EDX = reference readback

        xor     ebp, ebp                ; EBP = 17-bit alias bitmask (b0=A2..b16=A18)
        mov     bx, 0300h
        xor     cx, cx                  ; CX = 0..16
.al_lp:
        mov     ax, [es:bx]
        mov     ds, ax
        mov     si, [es:bx + 2]
        mov     dword [si], 33BB55AAh
        mov     ax, [es:bx + 4]
        mov     ds, ax
        mov     si, [es:bx + 6]
        mov     dword [si], 0CC44AA55h
        mov     ax, [es:bx]
        mov     ds, ax
        mov     si, [es:bx + 2]
        mov     eax, [si]
        cmp     eax, edx
        je      .al_ok
        mov     eax, 1
        shl     eax, cl
        or      ebp, eax
.al_ok:
        add     bx, 8
        inc     cx
        cmp     cx, 17
        jb      .al_lp

        mov     [es:0398h], ebp

        ; Disable L2 & EKH inline before RETF
        mov     al, 04h
        out     0F2h, al
        out     0EDh, al
        mov     al, 54h
        out     0F3h, al
        out     0EDh, al

        mov     al, 1Ah
        out     0F2h, al
        out     0EDh, al
        mov     al, 24h
        out     0F3h, al
        out     0EDh, al
        xor     al, al
        retf

; ---- AL=02h: Enable L2 (BL=r04, BH=r1e, CL=r1a_norm, CH=l1gate), 512K Tag Init, & Gate ----
sh_l2_gate:
        mov     [es:039Ch], cx          ; [039Ch]=r1a_norm, [039Dh]=l1gate
        mov     [es:039Eh], bx          ; [039Eh]=r04,      [039Fh]=r1e

        ; Seed DRAM test vectors while L2 is still OFF
        mov     ax, 4000h
        mov     ds, ax
        mov     dword [0000h], 11223344h
        mov     dword [0004h], 55667788h
        mov     dword [0008h], 99AABBCCh
        mov     dword [000Ch], 0DDEEFF00h
        mov     ax, 6000h
        mov     ds, ax
        mov     dword [0000h], 0CAFEBABEh
        mov     dword [0004h], 0FEDCBA98h
        wbinvd

        ; Keep 1Eh b5=0 (WT) during EKM 512K tag-init sweep (PB430 BIOS F000:977D)!
        mov     ah, bh
        and     ah, 0DFh
        mov     al, 1Eh
        call    sh_wr
        mov     ah, [es:039Ch]
        and     ah, 0E7h
        or      ah, 08h
        mov     al, 1Ah
        call    sh_wr
        mov     al, 04h
        mov     ah, bl
        call    sh_wr

        ; Sweep all 512 KB (0000h..7000h) so every tag & line is clean & valid
        cld
        xor     dx, dx
.sw1:
        mov     ds, dx
        mov     cx, 4000h
        xor     si, si
        rep     lodsd
        add     dx, 1000h
        cmp     dx, 8000h
        jb      .sw1

        ; Enable target WT/WB policy (1Eh) and switch 1Ah to Normal Tag Compare!
        mov     al, 1Eh
        mov     ah, [es:039Fh]
        call    sh_wr
        mov     al, 1Ah
        mov     ah, [es:039Ch]
        call    sh_wr
        wbinvd

        ; Capture ALL 6 live-tag readback dwords into D000:03A0..03B7 first!
        mov     ax, 6000h
        mov     ds, ax
        mov     eax, [0000h]            ; [0] H0: Tag HIT (exp CAFEBABEh)
        mov     [es:03A0h], eax
        wbinvd

        mov     ax, 4000h
        mov     ds, ax
        mov     eax, [0000h]            ; [1] M0: Tag MISS + Fill (exp 11223344h)
        mov     [es:03A4h], eax
        mov     eax, [0004h]            ; [2] W1: Word 1 of line (exp 55667788h)
        mov     [es:03A8h], eax
        wbinvd

        mov     ax, 6000h
        mov     ds, ax
        mov     eax, [0000h]            ; [3] M1: Tag replacement back (exp CAFEBABEh)
        mov     [es:03ACh], eax
        wbinvd

        mov     dword [0000h], 87654321h
        wbinvd
        mov     eax, [0000h]            ; [4] WR: Write-hit readback (exp 87654321h)
        mov     [es:03B0h], eax
        wbinvd

        mov     ax, 4000h
        mov     ds, ax
        mov     eax, [0000h]            ; evict dirty WB line at 6000:0000 out to DRAM!
        wbinvd
        mov     ax, 6000h
        mov     ds, ax
        mov     eax, [0000h]            ; [5] EV: Post-eviction readback (exp 87654321h)
        mov     [es:03B4h], eax

        ; Verify all 6 captured dwords; return exact 1..6 failing index on mismatch!
        mov     al, 1
        cmp     dword [es:03A0h], 0CAFEBABEh
        jne     .gate_bad
        mov     al, 2
        cmp     dword [es:03A4h], 11223344h
        jne     .gate_bad
        mov     al, 3
        cmp     dword [es:03A8h], 55667788h
        jne     .gate_bad
        mov     al, 4
        cmp     dword [es:03ACh], 0CAFEBABEh
        jne     .gate_bad
        mov     al, 5
        cmp     dword [es:03B0h], 87654321h
        jne     .gate_bad
        mov     al, 6
        cmp     dword [es:03B4h], 87654321h
        jne     .gate_bad

        xor     al, al                  ; Gate PASSED! Leave L2 ON in target mode!
        retf

.gate_bad:
        push    ax
        call    sh_flush_core
        pop     ax
        retf

; ---- AL=03h: Cleanly flush dirty WB lines (if L2 ON) & disable L2 ----
sh_l2_off:
        call    sh_flush_core
        xor     al, al
        retf

sh_flush_core:
        mov     al, 04h
        out     0F2h, al
        out     0EDh, al
        in      al, 0F3h
        test    al, 01h
        jz      .already_off

        mov     al, 1Ah
        mov     ah, 2Ch
        call    sh_wr

        cld
        xor     dx, dx
.sw_off:
        mov     ds, dx
        mov     cx, 4000h
        xor     si, si
        rep     lodsd
        add     dx, 1000h
        cmp     dx, 8000h
        jb      .sw_off

.already_off:
        mov     al, 1Eh
        xor     ah, ah
        call    sh_wr
        mov     al, 04h
        mov     ah, 54h
        call    sh_wr
        mov     al, 1Ah
        mov     ah, 24h
        call    sh_wr
        ret

sh_wr:
        out     0F2h, al
        out     0EDh, al
        mov     al, ah
        out     0F3h, al
        out     0EDh, al
        ret
sh_code_end:

; ============================================================================
; Persistent State & Human-Readable RESULTS.TXT Formatting + Floppy I/O
; ============================================================================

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
        mov     word [ST_HDR_MAGIC + 4], 0032h  ; '2', 0
        mov     byte [ST_VER], 2
        mov     byte [ST_PHASE], 1
        mov     byte [ST_CUR_IDX], 0
        mov     byte [ST_IN_FLIGHT], 0
        mov     byte [ST_SRAM_OK], 0FFh
        mov     al, [cirrus_det]
        mov     [ST_CIRRUS_OK], al
        mov     byte [ST_LAST_LOCK], 0FFh
        mov     word [ST_BOOT_CNT], 1
        mov     word [ST_LOG_CNT], 0
        mov     si, ev_fresh_boot
        call    log_event_str
        call    calc_state_csum
        mov     [ST_CSUM], ax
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
        call    init_fresh_state
        call    dos_create_prealloc_files
        call    commit_all_to_disk
        ret

.fresh:
        call    init_fresh_state
        call    commit_all_to_disk
        ret

.validate:
        cmp     dword [ST_HDR_MAGIC], 54535441h
        jne     .fresh
        cmp     word [ST_HDR_MAGIC + 4], 0032h
        jne     .fresh
        call    calc_state_csum
        cmp     ax, [ST_CSUM]
        jne     .fresh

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
        mov     ax, STA_LBA + 1
        mov     bx, STATE_BUF + 512
        call    raw_write_and_verify

        ; Write RESULTS.TXT (24 sectors) + read-back verify last sector
        mov     cx, TXT_SECS
        mov     bp, TXT_LBA
        mov     bx, TXT_BUF
.wr_txt:
        push    cx
        mov     ax, bp
        call    raw_write_sec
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
        inc     bp
        add     bx, 512
        pop     cx
        loop    .wr_log

        mov     ax, TXT_LBA + TXT_SECS - 1
        mov     bx, VERIFY_BUF
        call    raw_read_sec
        popa
        ret

.dos_commit:
        mov     dx, fn_sta
        mov     ax, 3D02h
        int     21h
        jc      .dos_recreate
        mov     bx, ax
        mov     dx, STATE_BUF
        mov     cx, STA_BYTES
        mov     ah, 40h
        int     21h
        mov     ah, 68h
        int     21h
        mov     ah, 3Eh
        int     21h

        mov     dx, fn_sta
        mov     ax, 3D00h
        int     21h
        jc      .dos_txt
        mov     bx, ax
        mov     dx, VERIFY_BUF
        mov     cx, 512
        mov     ah, 3Fh
        int     21h
        mov     ah, 3Eh
        int     21h

.dos_txt:
        mov     dx, fn_txt
        mov     ax, 3D02h
        int     21h
        jc      .dos_log
        mov     bx, ax
        mov     dx, TXT_BUF
        mov     cx, TXT_BYTES
        mov     ah, 40h
        int     21h
        mov     ah, 68h
        int     21h
        mov     ah, 3Eh
        int     21h

.dos_log:
        mov     dx, fn_log
        mov     ax, 3D02h
        int     21h
        jc      .dos_done
        mov     bx, ax
        mov     dx, LOG_BUF
        mov     cx, LOG_BYTES
        mov     ah, 40h
        int     21h
        mov     ah, 68h
        int     21h
        mov     ah, 3Eh
        int     21h
        jmp     .dos_done

.dos_recreate:
        call    dos_create_prealloc_files
        jmp     .dos_commit

.dos_done:
        popa
        ret

dos_create_prealloc_files:
        mov     dx, fn_sta
        xor     cx, cx
        mov     ah, 3Ch
        int     21h
        jc      .dcp_txt
        mov     bx, ax
        mov     dx, STATE_BUF
        mov     cx, STA_BYTES
        mov     ah, 40h
        int     21h
        mov     ah, 68h
        int     21h
        mov     ah, 3Eh
        int     21h
.dcp_txt:
        call    build_results_txt
        mov     dx, fn_txt
        xor     cx, cx
        mov     ah, 3Ch
        int     21h
        jc      .dcp_log
        mov     bx, ax
        mov     dx, TXT_BUF
        mov     cx, TXT_BYTES
        mov     ah, 40h
        int     21h
        mov     ah, 68h
        int     21h
        mov     ah, 3Eh
        int     21h
.dcp_log:
        mov     dx, fn_log
        xor     cx, cx
        mov     ah, 3Ch
        int     21h
        jc      .dcp_ret
        mov     bx, ax
        mov     dx, LOG_BUF
        mov     cx, LOG_BYTES
        mov     ah, 40h
        int     21h
        mov     ah, 68h
        int     21h
        mov     ah, 3Eh
        int     21h
.dcp_ret:
        ret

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
        ret
.wv_pass:
        pop     cx
        ret

; ============================================================================
; RESULTS.TXT Builder & Ranking Sort
; ============================================================================

sort_rankings:
        ; Fill RANK_IDX[0..47] = 0..47, then selection-sort passing profiles by score desc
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

        ; L2 Probe line
        mov     si, rpt_l2p_lbl
        call    app_str
        cmp     byte [ST_SRAM_OK], 0FFh
        je      .l2p_pend
        mov     eax, [ST_D32_A]
        call    app_hex32
        mov     al, '/'
        stosb
        mov     eax, [ST_D32_B]
        call    app_hex32
        mov     si, rpt_alias_lbl
        call    app_str
        call    app_alias_pins
        call    app_crlf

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

        ; Print sample 6-dword Live-Tag Gate vector
        mov     si, rpt_g1_lbl
        mov     bx, ST_G1_VEC
        call    app_gate_vec_line
        jmp     .chk_inflight
.l2p_pend:
        mov     si, rpt_pending
        call    app_str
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
        mov     ax, [ST_ARR_L2 + bp]
        call    app_tenths_5
        mov     si, rpt_sp2
        call    app_str
        mov     ax, [ST_ARR_RAM + bp]
        call    app_tenths_5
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
        add     si, 10                  ; 22-char name
        mov     cx, 22
        call    app_fixed
        call    app_crlf

        ; Second line for winner: exact ACCTUNE command
        mov     si, rpt_cmd_pfx
        call    app_str
        pop     si
        add     si, 32                  ; 32-char ACCTUNE flags
        mov     cx, 32
        call    app_trimmed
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
        push    si
        add     si, 10
        mov     cx, 22
        call    app_fixed
        mov     al, ' '
        stosb

        ; Status column (14 chars)
        mov     bx, bp
        call    app_status_14
        mov     al, ' '
        stosb

        ; Score + L2 MB/s + RAM MB/s if nonzero; else M0/W1 readback if L2 gate ran!
        mov     bx, bp
        shl     bx, 1
        mov     ax, [ST_ARR_SCORE + bx]
        cmp     ax, 0
        je      .no_sc
        call    app_tenths_pct
        mov     al, ' '
        stosb
        mov     ax, [ST_ARR_L2 + bx]
        call    app_tenths_5
        mov     al, ' '
        stosb
        mov     ax, [ST_ARR_RAM + bx]
        call    app_tenths_5
        jmp     .reg_cols
.no_sc:
        mov     bx, bp
        shl     bx, 2
        mov     eax, [ST_ARR_M0 + bx]
        or      eax, [ST_ARR_W1 + bx]
        jz      .no_m0w1
        ; Print "M0=XXXXXXXX YYYYYYYY" (20 chars -> wait: 7 + 1 + 5 + 1 + 5 = 19 chars!)
        ; Use "M0:XXXXXXXXYYYYYYYY" -> "XXXXXXXX/YYYYYYYY  " (19 chars exact!)
        mov     eax, [ST_ARR_M0 + bx]
        call    app_hex32
        mov     al, '/'
        stosb
        mov     eax, [ST_ARR_W1 + bx]
        call    app_hex32
        mov     al, ' '
        stosb
        stosb
        jmp     .reg_cols
.no_m0w1:
        mov     si, rpt_noscore
        call    app_str

.reg_cols:
        mov     al, ' '
        stosb
        pop     si                      ; SI = profile struct
        mov     al, [si + 2]            ; r04
        call    app_hex8
        mov     al, ' '
        stosb
        mov     al, [si + 5]            ; r0b
        call    app_hex8
        mov     al, ' '
        stosb
        mov     al, [si + 9]            ; r1e
        call    app_hex8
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

app_alias_pins:
        mov     edx, [ST_ALIAS_MASK]
        or      edx, edx
        jnz     .has_al
        mov     si, s_none
        call    app_str
        ret
.has_al:
        xor     cl, cl                  ; cl = 0..16 -> pin A(cl+2)
.ap_lp:
        mov     eax, 1
        shl     eax, cl
        test    edx, eax
        jz      .ap_nx
        mov     al, 'A'
        stosb
        mov     al, cl
        add     al, 2
        cmp     al, 10
        jb      .ap_1d
        mov     byte [es:di], '1'
        inc     di
        sub     al, 10
.ap_1d:
        add     al, '0'
        stosb
        mov     al, ' '
        stosb
.ap_nx:
        inc     cl
        cmp     cl, 17
        jb      .ap_lp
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
        cmp     al, ST_GATE_FAIL
        jne     .c_sfail
        mov     si, st9_gfail
        mov     cx, 9
        rep     movsb
        mov     al, [ST_ARR_DET + bx]
        add     al, '0'
        stosb
        mov     al, ')'
        stosb
        mov     cx, 3
        mov     al, ' '
        rep     stosb
        ret
.c_sfail:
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
        mov     al, [ST_ARR_DET + bx]
        cmp     al, 0FEh
        je      .sk_nosram
        cmp     al, 0FFh
        je      .sk_novga
        cmp     al, 0FDh
        je      .sk_manual
        mov     si, st6_skipb
        mov     cx, 6
        rep     movsb
        call    app_dec2
        mov     al, ')'
        stosb
        mov     cx, 5
        mov     al, ' '
        rep     stosb
        ret
.sk_manual:
        mov     si, st14_skman
        jmp     .cp14
.sk_nosram:
        mov     si, st14_sksram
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

        ; Row 1: Hardware status bar (cyan on black = 0Bh)
        mov     di, 160 + 2
        mov     ah, 0Bh
        mov     si, ui_hw_lbl
        call    vram_puts
        cmp     byte [ST_SRAM_OK], 0FFh
        je      .d32_pend
        mov     eax, [ST_D32_A]
        mov     bh, 0Eh
        call    vram_hex32
        mov     ax, 0B2Fh
        stosw
        mov     eax, [ST_D32_B]
        mov     bh, 0Eh
        call    vram_hex32
        jmp     .hw_boots
.d32_pend:
        mov     ah, 07h
        mov     si, rpt_pending
        call    vram_puts
.hw_boots:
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
        add     si, 10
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
        add     si, 10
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
        mov     ax, [ST_ARR_L2 + bp]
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
        add     si, 10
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
        mov     ax, [ST_ARR_L2 + bx]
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
        mov     ax, 10                  ; FAT2 sector 0
        mov     bx, PRISTINE_FAT0
        call    raw_write_sec
        mov     ax, 19                  ; Root Dir sector 0
        mov     bx, PRISTINE_ROOT0
        call    raw_write_sec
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

; BX = profile index -> SI = prof_table + BX * 64
get_prof_ptr:
        mov     si, bx
        shl     si, 6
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
        add     si, 10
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
        add     si, 10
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
        mov     al, [si + 2]
        call    app_hex8
        mov     al, ' '
        stosb
        mov     al, '0'
        stosb
        mov     al, 'B'
        stosb
        mov     al, '='
        stosb
        mov     al, [si + 4]
        call    app_hex8
        mov     al, ')'
        stosb
        call    log_commit_line
        pop     es
        popa
        ret

log_event_diag_done:
        pusha
        push    es
        call    log_begin_line
        mov     si, ev_diag
        call    app_str
        mov     eax, [ST_D32_A]
        call    app_hex32
        mov     al, '/'
        stosb
        mov     eax, [ST_D32_B]
        call    app_hex32
        mov     si, rpt_alias_lbl
        call    app_str
        call    app_alias_pins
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
        mov     ax, [ST_ARR_L2 + bx]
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

app_gate_vec_line:
        ; SI = prefix label, BX = 24-byte vector in STATE_BUF (skip if all 0)
        cmp     dword [bx], 0
        jne     .agv_emit
        cmp     dword [bx + 4], 0
        je      .agv_ret
.agv_emit:
        call    app_str
        mov     cx, 6
.agv_lp:
        mov     eax, [bx]
        call    app_hex32
        add     bx, 4
        cmp     cx, 1
        je      .agv_nx
        mov     al, ' '
        stosb
.agv_nx:
        loop    .agv_lp
        call    app_crlf
.agv_ret:
        ret

save_gate_snapshot:
        ; AL = gate return (0 or 1..6). Store M0/W1 if AL<=3, or M1/EV if AL>=4!
        pusha
        push    ds
        push    es
        mov     cl, al
        movzx   bx, byte [ST_CUR_IDX]
        shl     bx, 2
        mov     ax, 0D000h
        mov     ds, ax
        cmp     cl, 4
        jae     .sgs_m1_ev
        mov     eax, [03A4h]
        mov     [cs:ST_ARR_M0 + bx], eax
        mov     eax, [03A8h]
        mov     [cs:ST_ARR_W1 + bx], eax
        jmp     .sgs_g1
.sgs_m1_ev:
        mov     eax, [03ACh]
        mov     [cs:ST_ARR_M0 + bx], eax
        mov     eax, [03B4h]
        mov     [cs:ST_ARR_W1 + bx], eax
.sgs_g1:
        cmp     dword [cs:ST_G1_VEC], 0
        jne     .sgs_out
        mov     ax, cs
        mov     es, ax
        mov     di, ST_G1_VEC
        mov     si, 03A0h
        mov     cx, 24
        rep     movsb
.sgs_out:
        pop     es
        pop     ds
        popa
        ret

log_event_gate_mismatch:
        ; Logs "[Bxx #yy Rz] Gate#k=XXXXXXXX (H0..EV: XXXXXXXX XXXXXXXX ...)" to BOOTLOG.TXT
        pusha
        push    es
        call    log_begin_line
        mov     si, ev_gm1
        call    app_str
        mov     al, [last_gate_step]
        add     al, '0'
        stosb
        mov     al, ':'
        stosb
        mov     al, ' '
        stosb
        push    ds
        mov     ax, 0D000h
        mov     ds, ax
        mov     bx, 03A0h
        mov     cx, 6
.lgm_lp:
        mov     eax, [bx]
        call    app_hex32
        mov     al, ' '
        stosb
        add     bx, 4
        loop    .lgm_lp
        pop     ds
        call    log_commit_line
        pop     es
        popa
        ret

log_event_skip_prereq:
        pusha
        push    es
        call    log_begin_line
        mov     si, ev_skip1
        call    app_str
        movzx   bx, byte [ST_CUR_IDX]
        mov     al, [ST_ARR_DET + bx]
        call    app_dec2
        mov     si, ev_skip2
        call    app_str
        call    log_commit_line
        pop     es
        popa
        ret

; ============================================================================
; Variables, Strings & 48-Profile Matrix Table (64 bytes each)
; ============================================================================

boot_reg_ids    db 00h,01h,02h,04h,05h,06h,07h,09h,0Ah,0Bh,12h,18h,19h,1Ah,1Bh,1Ch
boot_reg_snap   db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0

boot_drv        db 0
is_dos          db 0
stock_r01       db 93h
orig_r02        db 0
stock_r05       db 18h
stock_r06       db 33h
stock_r07       db 18h
stock_r12       db 00h
stock_r18       db 20h
stock_r19       db 00h
cirrus_det      db 0
pending_key     db 0
sh_arg_op       db 0
sh_ret_al       db 0
sh_arg_bx       dw 0
sh_arg_cx       dw 0
saved_ss        dw 0
saved_sp        dw 0
d000_far_ptr    dw 0000h, 0D000h
thunk_ptr       dw 0000h, 3000h
lfsr_seed       dd 0
last_gate_step  db 0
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
tmp_l2_mbs      dw 0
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

msg_v86_err     db 'AUTOTUNE requires Real Mode (boot AUTOTUNE.IMG or press F5 before EMM386).', 0Dh, 0Ah, '$'
msg_high_err    db 'AUTOTUNE loaded too high in conventional RAM; boot clean DOS (F5).', 0Dh, 0Ah, '$'
msg_dos_done    db 'AUTOTUNE: Hardware restored to safe stock. See RESULTS.TXT for report.', 0Dh, 0Ah, '$'
msg_halted      db 'PB430 Auto-Tuner stopped safely (stock timings restored). Safe to remove disk or reboot.', 0Dh, 0Ah, 0
msg_d000_err    db 'ERROR: ACC2168 D000h internal Shadow RAM unavailable.', 0Dh, 0Ah, 0

ui_hdr_title    db 'PB430 / ACC2168GT True 128b-Line 04=37h Sweep v1.4', 0
ui_hw_lbl       db 'L2 Probe: ', 0
ui_boots_lbl    db '   Boots/Resets: ', 0
ui_lock_msg1    db 'RECOVERED LOCKUP on Profile #', 0
ui_lock_msg2    db ' (Round ', 0
ui_lock_msg3    db ') -> Marked LOCKED & continuing!', 0
ui_clean_msg    db 'Pre-commit active: if any setting locks up, press RESET to log & continue.', 0
ui_rnd_lbl      db 'State: Round ', 0
ui_prof_lbl     db '  |  Active: #', 0
ui_top_hdr      db 'TOP WINNERS:  ID Name                   Score   64K-MBs RAM-MBs Rnd', 0
ui_win_hdr      db 'ACTIVE SWEEP: ID Name                   Status          Score   64K   RAM', 0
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
lbl_b64         db 'B64K  '
lbl_b384        db 'B384K '
lbl_bvlb        db 'BVLB  '

ev_fresh_boot   db 'Initialized fresh sweep; scrubbed ACC2168/L2/VGA to safe stock.', 0
ev_resumed_boot db 'Rebooted cleanly; scrubbed ACC2168/L2/VGA & loaded saved state.', 0
ev_rnd_adv      db '=== Round complete! Advancing survivors to next round ===', 0
ev_all_done     db '=== ALL 3 ROUNDS COMPLETE! Saved to A:\RESULTS.TXT ===', 0
ev_lock1        db '*** LOCKUP RECOVERED on ', 0
ev_lock2        db ' -> Marked LOCKED & advancing ***', 0
ev_prec         db 'Pre-commit & 550ms settle -> ', 0
ev_diag         db 'D000h L2 Probe OK: D32=', 0
ev_pass1        db 'PASS -> Score=', 0
ev_pass2        db '  64K=', 0
ev_pass3        db ' MB/s  RAM=', 0
ev_pass4        db ' MB/s (scrub OK)', 0
ev_fail1        db 'FAIL at Subtest #', 0
ev_fail2        db ' -> Soft-caught error, scrubbed safely to stock', 0
ev_skip1        db 'AUTO-SKIP -> Base prerequisite #', 0
ev_skip2        db ' failed/locked earlier', 0

msg_boot_cd     db 'Auto-resuming sweep in 2s... (Press [Space] to pause, [S] for summary)', 0
msg_paused      db 'PAUSED (safe stock timings active). [Space]=Resume [S]=Summary [R]=Reset [Q]=Quit', 0
msg_ask_rst     db 'Wipe all saved results and restart from Round 1 Profile #00? [Y/N]', 0
msg_step0       db 'Step [0/6]: Committing pending profile to floppy + 550ms head settle...', 0
msg_step_dg     db 'Step [Diag]: Probing L2 Data SRAM (D31:0) & A2..A18 Pins via D000h Shadow...', 0
msg_step1       db 'Step [1/6]: Applying registers + D000h L2 Tag-Init & Soft Gate check...', 0
msg_step2       db 'Step [2/6]: 384 KB Burst LFSR + Opposite-Polarity + Byte/Word RMW stress...', 0
msg_step3       db 'Step [3/6]: 128K/256K L2 Eviction Thrash + Cross-Page Posted-Write RAW...', 0
msg_step4       db 'Step [4/6]: Cross-Segment Dynamic FAR Code-Fetch & I-Cache stress...', 0
msg_step5       db 'Step [5/6]: Cirrus VLB VRAM stress + DRAM Slow-Refresh Retention hold...', 0
msg_step6       db 'Step [6/6]: Measuring 64K Cache, 384K DRAM & VLB VRAM MB/s throughput...', 0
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
rpt_l2p_lbl     db ' L2 Probe: D32=', 0
rpt_alias_lbl   db '  Alias=', 0
rpt_breg_lbl    db ' BootRegs(00..1Ch): ', 0
rpt_g1_lbl      db ' Sample Gate(H0..EV): ', 0
ev_gm1          db 'Gate#', 0
rpt_pending     db 'PENDING', 0
rpt_inflight1   db ' >>> CURRENTLY TESTING #', 0
rpt_inflight2   db ' (Round ', 0
rpt_inflight3   db ') - IF LOG ENDS HERE, THIS PROFILE LOCKED! <<<', 0Dh, 0Ah, 0
rpt_top_hdr     db ' Rk ID    Score  64K-MBs RAM-MBs  Rnd  Profile Name & Register Summary', 0Dh, 0Ah, 0
rpt_cmd_pfx     db '        Regs/Desc: ', 0
rpt_all_hdr     db ' ID Name                   Status           Score / Gate Hex   04 0B 1E', 0Dh, 0Ah, 0
rpt_noscore     db '    ---   ---   ---', 0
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
st14_sksram     db 'SKIP(NoSRAM)  '
st14_skvga      db 'SKIP(NoCirrus)'
st14_skman      db 'SKIP(Manual)  '
st9_gfail       db 'FAIL(Gate'
st6_fail        db 'FAIL@R'
st8_locked      db 'LOCKED@R'
st6_skipb       db 'SKIP(#'

; 17 single-bit XOR pairs for A2..A18 (copied to D000:0280h)
alias_tbl:
        db 00h, 40h, 00h, 01h, 00h, 40h, 04h, 01h   ; A2
        db 00h, 40h, 10h, 01h, 00h, 40h, 18h, 01h   ; A3
        db 00h, 40h, 20h, 01h, 00h, 40h, 30h, 01h   ; A4
        db 00h, 40h, 40h, 01h, 00h, 40h, 60h, 01h   ; A5
        db 00h, 40h, 50h, 01h, 00h, 40h, 10h, 01h   ; A6
        db 00h, 40h, 80h, 01h, 00h, 40h, 00h, 01h   ; A7
        db 00h, 40h, 90h, 01h, 00h, 40h, 90h, 00h   ; A8
        db 00h, 40h, 0A0h,01h, 00h, 40h, 0A0h,03h   ; A9
        db 00h, 40h, 0B0h,01h, 00h, 40h, 0B0h,05h   ; A10
        db 00h, 40h, 0C0h,01h, 00h, 40h, 0C0h,09h   ; A11
        db 00h, 40h, 0D0h,01h, 00h, 40h, 0D0h,11h   ; A12
        db 00h, 40h, 0E0h,01h, 00h, 40h, 0E0h,21h   ; A13
        db 00h, 40h, 0F0h,01h, 00h, 40h, 0F0h,41h   ; A14
        db 00h, 40h, 00h, 02h, 00h, 48h, 00h, 02h   ; A15 (Pin 26)
        db 00h, 40h, 10h, 02h, 00h, 50h, 10h, 02h   ; A16 (Pin 1)
        db 00h, 40h, 20h, 02h, 00h, 60h, 20h, 02h   ; A17 (+128K)
        db 00h, 20h, 00h, 03h, 00h, 60h, 00h, 03h   ; A18 (+256K)

; ============================================================================
; 48-Profile Focused L2 Lead-Off & Timing Sweep Matrix (64 bytes each!)
; ============================================================================
; Byte  0: flags (01=L1, 02=L2, 08=VGA_R8, 20=L1GATE_BURST, 40=NOPAGE, 80=DIAG)
; Byte  1: r01_ovr (00=stock, 92h=1WS Rd, 90h=3T RAS+1WS Rd, 52h=1WS Wr+Rd, 12h=0WS Wr+1WS Rd)
; Byte  2: r04 (35h=1WS 16B+Bst, 25h=1WS 16B NoBst, 21h=1WS 4B NoBst, 31h=1WS 4B+Bst, 33h=POST)
; Byte  3: r06_ovr (00=stock, B7h=40MHz, 12h=50MHz, 23h=25MHz, 77h=extra)
; Byte  4: r07_ovr (00=stock, 14h=40MHz/Cold, 1Ch, 1Fh)
; Byte  5: r0b (15h=std, 19h=2T CASRd, 1Dh=3T CASRd, 39h=3T R2C+2T Rd, 7Dh=Max DRAM)
; Byte  6: r12_or (00=2T Page R2C, 80h=3T Page R2C)
; Byte  7: r18_bits (00=RA-, 20h=RA+, 23h=/R8 /BR4 /AT-)
; Byte  8: r1a_norm (24h=std, A4h=ADS Front Delay, 04h=Pipe ON, 84h=ADS+Pipe, 20h=MPOL0, A0h=ADS+MPOL0)
; Byte  9: r1e (79h=WB/std, 59h=WT, 39h, 69h, 71h=2Bank, F9h, 78h=32K, 7Bh=256K)
; Bytes 10..31: 22-byte Name
; Bytes 32..63: 32-byte Regs/Notes
prof_table:
  ; #00..#02: Diag + Stock Baseline + R3 Cacheless Reference Winner
  db 80h,00h,33h,00h,00h,15h,00h,00h,24h,00h, 'L2 SRAM/Pin/Boot Regs ', 'EKH D32 + Alias + 00..1Ch Dump  '
  db 01h,00h,54h,00h,00h,05h,00h,20h,24h,00h, 'Stock Baseline (L1 ON)', 'ACCTUNE /OFF /L1 (100.0% Ref)   '
  db 09h,00h,54h,00h,00h,05h,00h,23h,24h,00h, 'Cacheless R3 Winner   ', 'ACCTUNE /L1 /R8 /BR4 /AT- /VM57 '
  ; #03..#14: Group A - TRUE 128-Bit (16B) Line 04h=37h (b2:1=11, acc2046 p.26!) Write-Through
  db 03h,00h,37h,00h,00h,15h,00h,00h,24h,59h, 'A1: 04=37h 128b Bst WT', '04=37(1WS,128b Bst) 1E=59(WT)   '
  db 03h,93h,37h,33h,18h,15h,00h,00h,24h,59h, 'A2: 04=37h WT + 33MHz ', '04=37 1E=59 06=33/07=18(33MHz)  '
  db 03h,92h,37h,00h,00h,15h,00h,00h,24h,59h, 'A3: 04=37h WT + 01=92h', '04=37 1E=59 01=92(1WS DRAM Rd)  '
  db 03h,92h,37h,33h,18h,15h,00h,00h,24h,59h, 'A4: 04=37h WT 33M+92h ', '04=37 1E=59 06=33 07=18 01=92   '
  db 03h,00h,37h,00h,00h,15h,00h,00h,0A4h,59h,'A5: 04=37h WT + ADSDly', '04=37 1E=59 1A=A4(ADS# Delay)   '
  db 03h,00h,37h,00h,00h,15h,00h,00h,04h,59h, 'A6: 04=37h WT + PipeON', '04=37 1E=59 1A=04(Pipeline ON)  '
  db 03h,00h,37h,00h,00h,05h,00h,00h,24h,59h, 'A7: 04=37h WT + PC- 0T', '04=37 1E=59 0B=05(0T Precharge) '
  db 03h,00h,37h,00h,00h,19h,00h,00h,24h,59h, 'A8: 04=37h WT + 2T Rd ', '04=37 1E=59 0B=19(2T CAS Read)  '
  db 03h,00h,37h,00h,00h,39h,80h,00h,24h,59h, 'A9: 04=37h WT + 3T R2C', '04=37 1E=59 0B=39 12|=80(3T R2C)'
  db 03h,00h,37h,00h,00h,15h,00h,20h,24h,59h, 'A10:04=37h WT + RA+   ', '04=37 1E=59 18=20(ReadAhead ON) '
  db 03h,00h,77h,00h,00h,15h,00h,00h,24h,59h, 'A11:04=77h 128b WT+W0+', '04=77(1WS,128b+W0+) 1E=59(WT)   '
  db 0Bh,00h,37h,00h,00h,15h,00h,03h,24h,59h, 'A12:04=37h WT + /VM57 ', '04=37 1E=59 /R8 /BR4 /AT- /VM57 '
  ; #15..#28: Group B - TRUE 128-Bit (16B) Line 04h=37h Write-Back (1Eh=79h) + Speed & Margins
  db 03h,00h,37h,00h,00h,15h,00h,00h,24h,79h, 'B1: 04=37h 128b Bst WB', '04=37(1WS,128b Bst) 1E=79(WB)   '
  db 03h,93h,37h,33h,18h,15h,00h,00h,24h,79h, 'B2: 04=37h WB + 33MHz ', '04=37 1E=79 06=33/07=18(33MHz)  '
  db 03h,92h,37h,00h,00h,15h,00h,00h,24h,79h, 'B3: 04=37h WB + 01=92h', '04=37 1E=79 01=92(1WS DRAM Rd)  '
  db 03h,92h,37h,33h,18h,15h,00h,00h,24h,79h, 'B4: 04=37h WB 33M+92h ', '04=37 1E=79 06=33 07=18 01=92   '
  db 03h,00h,37h,00h,00h,15h,00h,00h,0A4h,79h,'B5: 04=37h WB + ADSDly', '04=37 1E=79 1A=A4(ADS# Delay)   '
  db 03h,00h,37h,00h,00h,15h,00h,00h,04h,79h, 'B6: 04=37h WB + PipeON', '04=37 1E=79 1A=04(Pipeline ON)  '
  db 03h,00h,37h,00h,00h,16h,00h,00h,24h,79h, 'B7: 04=37h WB 3T CASWr', '04=37 1E=79 0B=16(3T CAS Write) '
  db 03h,00h,37h,00h,00h,3Bh,00h,00h,24h,79h, 'B8: 04=37h WB 4T CASWr', '04=37 1E=79 0B=3B(3T R2C+4T Wr) '
  db 03h,50h,37h,00h,00h,7Fh,80h,00h,24h,79h, 'B9: 04=37h WB MaxDRAM ', '04=37 1E=79 01=50 0B=7F 12|=80  '
  db 03h,00h,37h,23h,18h,16h,00h,00h,24h,79h, 'B10:04=37h WB 25MHzTbl', '04=37 1E=79 06=23(25MHz) 0B=16  '
  db 03h,00h,37h,00h,00h,15h,00h,20h,24h,79h, 'B11:04=37h WB + RA+   ', '04=37 1E=79 18=20(ReadAhead ON) '
  db 03h,00h,77h,00h,00h,15h,00h,00h,24h,79h, 'B12:04=77h 128b WB+W0+', '04=77(1WS,128b+W0+) 1E=79(WB)   '
  db 0Bh,00h,37h,00h,00h,15h,00h,03h,24h,79h, 'B13:04=37h WB + /VM57 ', '04=37 1E=79 /R8 /BR4 /AT- /VM57 '
  db 0Bh,00h,77h,00h,00h,05h,00h,23h,24h,79h, 'B14:04=77h WB MAX+VM57', '04=77 1E=79 0B=05 /RA+ /VM57    '
  ; #29..#38: Group C - 04h=27h (Non-Burst 128b), 04h=17h/57h (0-WS 128b!), & 04h=3Fh (128b+486 CB!)
  db 03h,00h,27h,00h,00h,15h,00h,00h,24h,59h, 'C1: 04=27h 128b NoB WT', '04=27(1WS,128b NoBst) 1E=59(WT) '
  db 03h,00h,27h,00h,00h,15h,00h,00h,24h,79h, 'C2: 04=27h 128b NoB WB', '04=27(1WS,128b NoBst) 1E=79(WB) '
  db 03h,92h,27h,33h,18h,15h,00h,00h,24h,59h, 'C3: 04=27h WT 33M+92h ', '04=27 1E=59 06=33 07=18 01=92   '
  db 03h,00h,17h,00h,00h,15h,00h,00h,24h,59h, 'C4: 04=17h 0WS 128b WT', '04=17(0WS,128b Bst) 1E=59(WT)   '
  db 03h,00h,17h,00h,00h,15h,00h,00h,24h,79h, 'C5: 04=17h 0WS 128b WB', '04=17(0WS,128b Bst) 1E=79(WB)   '
  db 03h,93h,17h,33h,18h,15h,00h,00h,24h,59h, 'C6: 04=17h 0WS WT 33M ', '04=17 1E=59 06=33/07=18(33MHz)  '
  db 03h,93h,17h,33h,18h,16h,00h,00h,24h,79h, 'C7: 04=17h 0WS WB 33M ', '04=17 1E=79 06=33 0B=16         '
  db 0Bh,00h,57h,00h,00h,15h,00h,03h,24h,59h, 'C8: 04=57h 0WS+W0+WT  ', '04=57(0WS+W0+,128b) 1E=59 /VM57 '
  db 0Bh,00h,57h,00h,00h,15h,00h,03h,24h,79h, 'C9: 04=57h 0WS+W0+WB  ', '04=57(0WS+W0+,128b) 1E=79 /VM57 '
  db 03h,00h,3Fh,00h,00h,15h,00h,00h,24h,59h, 'C10:04=3Fh 128b+CB+ WT', '04=3F(1WS,128b+486 CB!) 1E=59   '
  ; #39..#47: Group D - 04h=3Fh WB, L1-Burst Gate on 37h/3Fh, 1Eh/Geom Variants, & Non-Page DRAM
  db 03h,00h,3Fh,00h,00h,15h,00h,00h,24h,79h, 'D1: 04=3Fh 128b+CB+ WB', '04=3F(1WS,128b+486 CB!) 1E=79   '
  db 23h,00h,37h,00h,00h,15h,00h,00h,24h,59h, 'D2: L1-Burst 04=37h WT', 'CR0.CD=0 L1+L2 Gate 04=37 WT    '
  db 23h,00h,37h,00h,00h,15h,00h,00h,24h,79h, 'D3: L1-Burst 04=37h WB', 'CR0.CD=0 L1+L2 Gate 04=37 WB    '
  db 23h,00h,3Fh,00h,00h,15h,00h,00h,24h,79h, 'D4: L1-Burst 04=3Fh WB', 'CR0.CD=0 L1+L2 Gate 04=3F(CB+)  '
  db 03h,00h,37h,00h,00h,15h,00h,00h,24h,19h, 'D5: 04=37h WT 1Eh=19h ', '04=37 1E=19(b6=0 WT) 0B=15      '
  db 03h,00h,37h,00h,00h,15h,00h,00h,24h,0D9h,'D6: 04=37h WT 1Eh=D9h ', '04=37 1E=D9(b7=1 WT) 0B=15      '
  db 03h,00h,37h,00h,00h,15h,00h,00h,24h,58h, 'D7: 32K Geom 04=37h WT', '1D=7F 1E=58(32K WT) 04=37(128b) '
  db 03h,00h,37h,00h,00h,15h,00h,00h,24h,7Bh, 'D8: 256K Geom 04=37hWB', '1D=F8 1E=7B(256K WB) 04=37(128b)'
  db 43h,92h,37h,00h,00h,19h,00h,00h,24h,59h, 'D9: PageOFF 04=37h WT ', '05h b4=0(Non-Page) 04=37 WT     '
prof_table_end:
