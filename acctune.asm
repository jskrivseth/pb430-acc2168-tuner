; ACCTUNE.COM - Opt-in ACC Micro 2046 / 2168 / 2168GT Chipset, Cache & VGA Tuner
;
; Usage:
;   ACCTUNE                  Read-only ACC/Cache register status + help
;   ACCTUNE /L1+  | /L1-     CPU L1 Cache ON/OFF (CR0 CD/NW + WBINVD; Real Mode)
;   ACCTUNE /L2+  | /L2-     Ext L2 Cache ON (/L232..512) / flush+OFF (Real Mode)
;   ACCTUNE /WT   | /WB      Ext L2 Write-Through / Write-Back (1Eh b5)
;   ACCTUNE /CW1  | /CW0     Ext L2 Wait States: 1-WS (20ns) / 0-WS (15ns) (04h b5)
;   ACCTUNE /PC+  | /PC-     DRAM Precharge +1T (0Bh=15h L2 std) / 0T (05h)
;   ACCTUNE /RA+  | /RA-     DRAM Read-Ahead ON/OFF (18h b5)
;   ACCTUNE /PW+  | /PW-     Posted Write ON/OFF (04h b7)
;   ACCTUNE /R2|/R4|/R8|/R16 DRAM Refresh divisor (05h b1:0; /R=/R4, /R-=/R2)
;   ACCTUNE /BR1..8 | /BR-   Burst Refresh ON (1-8, /BR=4) / OFF (18h b1, 19h b2:0)
;   ACCTUNE /AT-  | /AT+     AT Bus Refresh OFF/ON (18h b0: 1=disabled, 0=stock)
;   ACCTUNE /W0+  | /W0-     486 0-WS Mem Write ON/OFF (04h b6)
;   ACCTUNE /C1+  | /C1-     1T/2T CAS Write pulse (0Bh b1:0: 00=1T, 01=2T; exp.)
;   ACCTUNE /P0+  | /P0-     0-WS/1-WS Posted Write (18h b4; exp.)
;   ACCTUNE /V               Read-only Cirrus CL-GD542x VGA register status
;   ACCTUNE /VIO+ | /VIO-    Cirrus VLB 1T/2T I/O RDY# (SR16 b7:6)
;   ACCTUNE /VM50..64 | /VM- Cirrus MCLK MHz (/VM=/VM54=1Eh, /VM-=/VM50=1Ch)
;   ACCTUNE /OFF             Reset DRAM & Cirrus tuned bits to stock (/STOCK, /0)
;   (Shorthand without '+' enables the flag, e.g. /L1 /L2 /WT /CW1 /W0- /PC+)
;
; Build with NASM:
;   nasm -f bin acctune.asm -o ACCTUNE.COM
; Or on Windows with zero external dependencies:
;   .\build.ps1

        bits 16
        org 100h

start:
        cld
        mov     si, 0081h
        xor     cx, cx
        mov     cl, [0080h]

; ---- Phase 1: Parse all CLI tokens before touching hardware ----
parse_loop:
        cmp     cx, 0
        je      parse_done

        ; Skip spaces, tabs, CR
        mov     al, [si]
        cmp     al, ' '
        je      skip_ws
        cmp     al, 09h
        je      skip_ws
        cmp     al, 0Dh
        je      parse_done

        ; Consume optional leading '/' or '-'
        cmp     al, '/'
        je      eat_prefix
        cmp     al, '-'
        je      eat_prefix
        jmp     short read_tok

skip_ws:
        inc     si
        dec     cx
        jmp     short parse_loop

eat_prefix:
        inc     si
        dec     cx
        cmp     cx, 0
        je      bad_flag

read_tok:
        mov     di, tok_buf
        xor     dl, dl              ; DL = token length

tok_char:
        cmp     cx, 0
        je      tok_end
        mov     al, [si]
        cmp     al, ' '
        je      tok_end
        cmp     al, 09h
        je      tok_end
        cmp     al, 0Dh
        je      tok_end
        cmp     al, '/'
        je      tok_end

        ; Uppercase 'a'..'z'
        cmp     al, 'a'
        jb      store_ch
        cmp     al, 'z'
        ja      store_ch
        sub     al, 20h

store_ch:
        cmp     dl, 8
        jae     bad_flag
        stosb
        inc     dl
        inc     si
        dec     cx
        jmp     short tok_char

tok_end:
        cmp     dl, 0
        je      bad_flag
        mov     [tok_len], dl

        ; Look up token in flag_tbl (preserve SI, CX)
        push    si
        push    cx
        call    match_flag
        pop     cx
        pop     si
        cmp     al, 0
        je      bad_flag
        jmp     short parse_loop

bad_flag:
        mov     dx, msg_bad
        call    print_str
        mov     dx, msg_help
        call    print_str
        mov     ax, 4C01h
        int     21h

; ---- Phase 2: Read-only help/status, /DIAG, or apply pending masks ----
parse_done:
        mov     dx, msg_hdr
        call    print_str

        cmp     byte [want_help], 0
        jne     show_help
        cmp     byte [want_diag], 0
        je      chk_any_chg
        jmp     run_diag
chk_any_chg:
        cmp     byte [has_chg], 0
        jne     do_apply
        cmp     byte [has_cchg], 0
        jne     do_apply
        cmp     byte [want_vga], 0
        jne     do_apply

show_help:
        call    print_status
        mov     dx, msg_help
        call    print_str
        mov     ax, 4C00h
        int     21h

do_apply:
        ; If an explicit Cirrus VGA flag (/V, /VIO*, /VM*) was given, require Cirrus
        cmp     byte [want_vga], 0
        je      check_off_vga
        call    vga_probe
        cmp     al, 0
        jne     check_cache_rm
        mov     dx, msg_novga
        call    print_str
        mov     ax, 4C02h
        int     21h

check_off_vga:
        ; /OFF opportunistically resets Cirrus VGA if detected, else skips VGA cleanly
        cmp     byte [off_vga], 0
        je      check_cache_rm
        call    vga_probe
        cmp     al, 0
        je      skip_off_vga
        mov     byte [want_vga], 1
        jmp     short check_cache_rm
skip_off_vga:
        mov     byte [has_vga_chg], 0

check_cache_rm:
        ; Snapshot live 04h/1Dh/1Eh before any changes
        mov     al, 04h
        call    acc_read
        mov     [cur_04], al
        mov     al, 1Dh
        call    acc_read
        mov     [cur_1d], al
        mov     al, 1Eh
        call    acc_read
        mov     [cur_1e], al

        ; Determine if an active L2 flush/init sequence or L1 CR0 access is needed
        cmp     byte [l2_req], 0
        jne     set_l2_seq
        test    byte [cur_04], 01h
        jnz     chk_live_l2
        ; L2 is OFF and /L2 was not requested: reject standalone /WT or /WB clearly
        cmp     byte [l2_wb_req], 0FFh
        je      chk_l1_only
        mov     dx, msg_l2off
        call    print_str
        mov     ax, 4C04h
        int     21h

chk_live_l2:
        cmp     byte [l2_wb_req], 0FFh
        jne     set_l2_seq
        cmp     byte [cw_chg], 0
        jne     set_l2_seq
        jmp     short chk_l1_only

set_l2_seq:
        mov     byte [need_l2_seq], 1
        mov     byte [need_rm], 1
        jmp     short verify_rm

chk_l1_only:
        cmp     byte [l1_req], 0
        jne     mark_rm_l1
        jmp     apply_non_rm
mark_rm_l1:
        mov     byte [need_rm], 1

verify_rm:
        ; CR0 and WBINVD fault in V86 mode (EMM386 / Windows); verify PE==0 first
        smsw    ax
        test    al, 01h
        jz      rm_ok
        mov     dx, msg_v86
        call    print_str
        mov     ax, 4C03h
        int     21h

rm_ok:
        ; Refuse /L2 on empty SRAM sockets unless CMOS 3Dh b4=1 or /L232..512 given
        cmp     byte [l2_req], 1
        jne     rm_sz_ok
        call    resolve_l2_sz
        cmp     ah, 0
        jne     rm_sz_ok
        mov     dx, msg_nol2
        call    print_str
        mov     ax, 4C04h
        int     21h

rm_sz_ok:
        ; Record current CR0 L1 state, then compute target L1 state
        call    get_l1_on
        mov     [tgt_l1], al
        cmp     byte [l1_req], 1
        jne     chk_l1_off_req
        mov     byte [tgt_l1], 1
        jmp     short rm_l2_phase
chk_l1_off_req:
        cmp     byte [l1_req], 2
        jne     rm_l2_phase
        mov     byte [tgt_l1], 0

rm_l2_phase:
        cmp     byte [need_l2_seq], 0
        je      apply_non_rm

        ; Pause CPU L1 during L2 flush/tag sweeps so all 512 KB reads reach ACC2168
        call    l1_disable

        ; If L2 is currently enabled, flush dirty WB lines before changing timings/mode
        test    byte [cur_04], 01h
        jz      l2_was_off
        call    l2_flush_off
l2_was_off:
        ; Apply staged ACC register tweaks (04h/05h/0Bh/19h/18h) while L2 is quiesced
        call    apply_pend_acc

        ; Decide whether L2 should be enabled after this command
        cmp     byte [l2_req], 2
        je      l2_stay_off
        call    l2_enable_seq
        jmp     short restore_l1

l2_stay_off:
        ; Ensure L2 enable, WB bit, and tag test bits are cleanly off
        mov     al, 04h
        mov     bh, 0FEh
        mov     bl, 00h
        call    acc_rmw
        mov     al, 1Eh
        mov     bh, 0DFh
        mov     bl, 00h
        call    acc_rmw
        mov     al, 1Ah
        mov     bh, 0E7h
        mov     bl, 00h
        call    acc_rmw
        jmp     short restore_l1

apply_non_rm:
        call    apply_pend_acc
        cmp     byte [need_rm], 0
        je      apply_vga

restore_l1:
        cmp     byte [tgt_l1], 0
        je      do_l1_off
        call    l1_enable
        jmp     short apply_vga
do_l1_off:
        call    l1_disable

apply_vga:
        cmp     byte [has_vga_chg], 0
        je      done_status

        ; Apply only modified Cirrus slots in vga_tbl (2 entries x 3 bytes: SR16, SR1F)
        mov     si, vga_tbl
        mov     cx, 2
vga_loop:
        mov     al, [si]            ; SR index
        mov     bh, [si+1]          ; AND mask
        mov     bl, [si+2]          ; OR bits
        cmp     bh, 0FFh
        jne     do_vga_rmw
        cmp     bl, 00h
        je      next_vga_slot
do_vga_rmw:
        push    si
        push    cx
        call    vga_rmw
        pop     cx
        pop     si
next_vga_slot:
        add     si, 3
        dec     cx
        jne     vga_loop

done_status:
        call    print_status
        cmp     byte [want_vga], 0
        je      exit_ok
        call    print_vga_status
exit_ok:
        mov     ax, 4C00h
        int     21h

; ---- match_flag: match [tok_buf]/[tok_len] in flag_tbl ----
; Returns AL = 1 if matched, 0 if unknown
match_flag:
        mov     bx, flag_tbl
mf_next:
        mov     al, [bx]            ; entry string length
        cmp     al, 0
        je      mf_fail
        inc     bx                  ; BX -> entry string
        xor     ah, ah
        mov     dx, ax              ; DX = entry len

        cmp     al, [tok_len]
        jne     mf_skip

        ; Compare DX bytes: [BX] vs [tok_buf]
        push    bx
        mov     si, bx
        mov     di, tok_buf
        mov     cx, dx
mf_cmp:
        mov     al, [si]
        cmp     al, [di]
        jne     mf_cmp_fail
        inc     si
        inc     di
        dec     cx
        jne     mf_cmp

        ; Matched! BX still saved on stack; SI points to (slot, keep, bits)
        pop     bx
        mov     al, [si]            ; slot
        mov     bh, [si+1]          ; keep_mask
        mov     bl, [si+2]          ; set_bits

        cmp     al, 0F6h
        jne     mf_chk_f7
        jmp     mf_isa
mf_chk_f7:
        cmp     al, 0F7h
        je      mf_diag
        cmp     al, 0F8h
        je      mf_l1
        cmp     al, 0F9h
        je      mf_l2
        cmp     al, 0FAh
        je      mf_l2mode
        cmp     al, 0FBh
        je      mf_cw
        cmp     al, 0FCh
        je      mf_vga_ro
        cmp     al, 0FDh
        je      mf_br
        cmp     al, 0FEh
        je      mf_help
        cmp     al, 0FFh
        jne     mf_not_off
        jmp     mf_off

mf_not_off:
        cmp     al, 8
        jb      mf_stage
        mov     byte [want_vga], 1
mf_stage:
        call    stage_slot
        mov     al, 1
        ret

mf_cmp_fail:
        pop     bx
mf_skip:
        add     bx, dx
        add     bx, 3
        jmp     short mf_next

mf_fail:
        xor     al, al
        ret

mf_diag:
        mov     byte [want_diag], 1
        mov     al, 1
        ret

mf_help:
        mov     byte [want_help], 1
        mov     al, 1
        ret

mf_l1:
        mov     [l1_req], bl
        mov     byte [has_cchg], 1
        mov     al, 1
        ret

mf_l2:
        mov     [l2_req], bl
        cmp     bh, 0FFh
        je      mf_l2_done
        mov     [l2_sz_req], bh
mf_l2_done:
        mov     byte [has_cchg], 1
        mov     al, 1
        ret

mf_l2mode:
        mov     [l2_wb_req], bl
        mov     byte [has_cchg], 1
        mov     al, 1
        ret

mf_cw:
        mov     byte [cw_chg], 1
        mov     al, 0
        call    stage_slot
        mov     al, 1
        ret

mf_vga_ro:
        mov     byte [want_vga], 1
        mov     al, 1
        ret

mf_br:
        ; BH = 18h b1 (02h ON / 00h OFF), BL = 19h b2:0 burst count (0..7)
        push    bx
        mov     al, 3
        mov     bh, 0F8h
        call    stage_slot
        pop     ax
        mov     bl, ah
        mov     al, 4
        mov     bh, 0FDh
        call    stage_slot
        mov     al, 1
        ret

mf_off:
        ; Reset all tuned bits to safe stock:
        ; ACC: 04 b7=0, 05 b1:0=00, 0B b1:0=01, 19 b2:0=00, 18 b4=0 & b1:0=00
        ; VGA (if Cirrus detected): SR16 b7:6=C0h (2T I/O), SR1F b5:0=1Ch (50.1 MHz)
        mov     al, 0
        mov     bh, 7Fh
        mov     bl, 00h
        call    stage_slot
        mov     al, 1
        mov     bh, 0FCh
        mov     bl, 00h
        call    stage_slot
        mov     al, 2
        mov     bh, 0FCh
        mov     bl, 01h
        call    stage_slot
        mov     al, 3
        mov     bh, 0F8h
        mov     bl, 00h
        call    stage_slot
        mov     al, 4
        mov     bh, 0ECh
        mov     bl, 00h
        call    stage_slot
        mov     al, 8
        mov     bh, 3Fh
        mov     bl, 0C0h
        call    stage_slot
        mov     al, 9
        mov     bh, 0C0h
        mov     bl, 1Ch
        call    stage_slot
        mov     byte [off_vga], 1
        mov     al, 1
        ret

mf_isa:
        ; BH = 06h value (33h=/4 8.3MHz, 13h=/3 11.1MHz, B7h=/5 6.7MHz), BL = 07h low 5 bits
        push    bx
        mov     al, 5
        mov     bl, bh
        xor     bh, bh
        call    stage_slot
        pop     bx
        mov     al, 6
        mov     bh, 0E0h
        call    stage_slot
        mov     al, 1
        ret

; ---- stage_slot: update pend_tbl[AL] with keep=BH, bits=BL ----
; Slots 0..7 are ACC2168 regs; slots 8..9 are Cirrus VGA regs (vga_tbl).
stage_slot:
        mov     di, pend_tbl
        xor     ah, ah
        add     di, ax
        add     di, ax
        add     di, ax              ; DI = pend_tbl + slot*3
        mov     cl, al              ; save slot index
        mov     al, [di+1]
        and     al, bh
        mov     [di+1], al
        mov     al, [di+2]
        and     al, bh
        or      al, bl
        mov     [di+2], al
        cmp     cl, 8
        jae     ss_vga
        mov     byte [has_chg], 1
        ret
ss_vga:
        mov     byte [has_vga_chg], 1
        ret

; ---- apply_pend_acc: apply modified ACC slots in pend_tbl (19h before 18h) ----
apply_pend_acc:
        cmp     byte [has_chg], 0
        je      apa_done
        mov     si, pend_tbl
        mov     cx, 8
apa_loop:
        mov     al, [si]            ; reg index
        mov     bh, [si+1]          ; AND mask
        mov     bl, [si+2]          ; OR bits
        cmp     bh, 0FFh
        jne     apa_rmw
        cmp     bl, 00h
        je      apa_next
apa_rmw:
        push    si
        push    cx
        call    acc_rmw
        pop     cx
        pop     si
apa_next:
        add     si, 3
        dec     cx
        jne     apa_loop
apa_done:
        ret

; ---- acc_write: write AH directly to ACC2168 reg AL ----
acc_write:
        cli
        out     0F2h, al
        out     0EDh, al
        mov     al, ah
        out     0F3h, al
        out     0EDh, al
        sti
        ret

; ---- cmos_read: read CMOS reg AL -> AL (masks NMI during access, unmasks to 0Dh) ----
cmos_read:
        cli
        or      al, 80h
        out     70h, al
        out     0EDh, al
        in      al, 71h
        mov     ah, al
        mov     al, 0Dh
        out     70h, al
        out     0EDh, al
        mov     al, ah
        sti
        ret

; ---- get_l1_on: Real Mode check of CR0.CD (b30) -> AL=1 if ON, 0 if OFF ----
get_l1_on:
        mov     eax, cr0
        shr     eax, 16
        mov     al, 1
        test    ah, 40h
        jz      gl1_done
        xor     al, al
gl1_done:
        ret

; ---- l1_enable: flush + enable CPU L1 (CR0 CD=0, NW=0) and sync BDA 40:BA b15 ----
l1_enable:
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

; ---- l1_disable: disable + flush CPU L1 (CR0 CD=1, NW=1) and sync BDA 40:BA b15 ----
l1_disable:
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

; ---- l2_sweep_512k: read 512 KB (0000:0000..7000:FFFF) under CLI to init/flush tags ----
l2_sweep_512k:
        push    ds
        push    bx
        push    cx
        push    si
        cli
        cld
        xor     bx, bx
l2s_seg:
        mov     ds, bx
        mov     cx, 4000h
        xor     si, si
        rep     lodsd
        add     bx, 1000h
        cmp     bx, 8000h
        jne     l2s_seg
        sti
        pop     si
        pop     cx
        pop     bx
        pop     ds
        ret

; ---- l2_flush_off: cleanly cast out dirty L2 WB lines, then disable L2 ----
l2_flush_off:
        mov     al, 1Ah
        mov     bh, 0E7h
        mov     bl, 08h
        call    acc_rmw
        call    l2_sweep_512k
        mov     al, 04h
        mov     bh, 0FEh
        mov     bl, 00h
        call    acc_rmw
        mov     al, 1Eh
        mov     bh, 0DFh
        mov     bl, 00h
        call    acc_rmw
        mov     al, 1Ah
        mov     bh, 0E7h
        mov     bl, 00h
        call    acc_rmw
        ret

; ---- resolve_l2_sz: return size code 0..3 (0=32K, 1=128K, 2=512K, 3=256K) in AL ----
; Sets AH = 1 if known/detected, AH = 0 if none detected (AL defaults to 1 = 128K).
resolve_l2_sz:
        mov     al, [l2_sz_req]
        cmp     al, 0FFh
        jne     rls_known
        mov     al, [cur_1d]
        cmp     al, 7Fh
        je      rls_32
        cmp     al, 0FCh
        je      rls_128
        cmp     al, 0F0h
        je      rls_512
        cmp     al, 0F8h
        je      rls_256
        mov     al, 3Dh
        call    cmos_read
        test    al, 10h
        jz      rls_none
        mov     al, 3Fh
        call    cmos_read
        and     al, 03h
        jmp     short rls_known
rls_32:
        mov     al, 0
        jmp     short rls_known
rls_128:
        mov     al, 1
        jmp     short rls_known
rls_512:
        mov     al, 2
        jmp     short rls_known
rls_256:
        mov     al, 3
rls_known:
        mov     ah, 1
        ret
rls_none:
        mov     al, 1
        mov     ah, 0
        ret

; ---- l2_enable_seq: program geometry + non-cacheable regs, sweep 512K tags, set WT/WB ----
l2_enable_seq:
        call    resolve_l2_sz
        xor     ah, ah
        mov     bx, ax              ; BX = sz (0..3)

        ; Resolve target WB mode: explicit l2_wb_req else preserve pre-flush cur_1e b5
        mov     dl, [l2_wb_req]
        cmp     dl, 0FFh
        jne     l2e_have_wb
        mov     dl, 0
        test    byte [cur_1e], 20h
        jz      l2e_have_wb
        mov     dl, 1
l2e_have_wb:
        push    dx                  ; save DL = target WB (0=WT, 1=WB)
        push    bx                  ; save BX = sz (0..3)

        ; PB430 BIOS F000:9DA8: set 02h |= 40h and program non-cacheable regs 0Ch..11h
        mov     al, 02h
        mov     bh, 0BFh
        mov     bl, 40h
        call    acc_rmw

        pop     bx
        push    bx
        mov     si, nc_tbl
        add     si, bx
        add     si, bx
        add     si, bx
        add     si, bx
        add     si, bx
        add     si, bx              ; SI = nc_tbl + sz*6
        mov     cl, 0Ch
l2e_nc_loop:
        mov     al, cl
        mov     ah, [si]
        call    acc_write
        inc     si
        inc     cl
        cmp     cl, 12h
        jb      l2e_nc_loop

        ; Program 1Dh limit and 1Eh geometry with b5=0 (WT) during tag pre-fill
        pop     bx
        mov     si, geom_1d
        add     si, bx
        mov     ah, [si]
        mov     al, 1Dh
        call    acc_write

        mov     si, geom_1e_wt
        add     si, bx
        mov     bl, [si]
        mov     al, [cur_1e]
        and     al, 80h
        or      al, bl
        mov     ah, al
        mov     al, 1Eh
        call    acc_write

        ; Enter Tag-Allocate / Force-Miss mode (1Ah b4:3 = 01b), enable L2 (04h b0 = 1),
        ; sweep 512 KB DRAM under CLI to initialize all SRAM tags cleanly, then set WB/normal
        mov     al, 1Ah
        mov     bh, 0E7h
        mov     bl, 08h
        call    acc_rmw

        mov     al, 04h
        mov     bh, 0FFh
        mov     bl, 01h
        call    acc_rmw

        call    l2_sweep_512k

        pop     dx                  ; DL = target WB (0=WT, 1=WB)
        cmp     dl, 0
        je      l2e_keep_wt
        mov     al, 1Eh
        mov     bh, 0FFh
        mov     bl, 20h
        call    acc_rmw
l2e_keep_wt:
        mov     al, 1Ah
        mov     bh, 0E7h
        mov     bl, 00h
        call    acc_rmw
        ret

; ---- acc_read: read ACC2168 reg AL -> AL ----
acc_read:
        cli
        out     0F2h, al
        out     0EDh, al
        in      al, 0F3h
        sti
        ret

; ---- acc_rmw: RMW ACC2168 reg AL = (val & BH) | BL ----
acc_rmw:
        cli
        push    ax
        out     0F2h, al
        out     0EDh, al
        in      al, 0F3h
        and     al, bh
        or      al, bl
        mov     ah, al
        pop     dx                  ; DL = reg index
        mov     al, dl
        out     0F2h, al
        out     0EDh, al
        mov     al, ah
        out     0F3h, al
        out     0EDh, al
        sti
        ret

; ---- vga_probe: detect Cirrus CL-GD542x via SR06 lock/unlock -> AL=1/0 ----
; Leaves SR06 = 12h unlocked when Cirrus is detected (Cirrus BIOS checks SR06==12h
; before allowing VESA VBE INT 10h AH=4Fh or SVGA modes > 13h).
vga_probe:
        cli
        mov     dx, 03C4h
        in      al, dx
        mov     bl, al              ; BL = original 3C4h index
        mov     al, 06h
        out     dx, al
        inc     dx                  ; DX = 3C5h
        in      al, dx
        mov     bh, al              ; BH = original SR06
        xor     al, al              ; lock check: writing 00h reads back 0Fh on Cirrus
        out     dx, al
        out     0EDh, al
        in      al, dx
        cmp     al, 0Fh
        jne     vp_not_cirrus
        mov     al, 12h             ; unlock check: writing 12h reads back 12h on Cirrus
        out     dx, al
        out     0EDh, al
        in      al, dx
        cmp     al, 12h
        jne     vp_not_cirrus
        mov     al, 1               ; keep SR06 = 12h unlocked for SVGA/VESA BIOS
        jmp     short vp_done
vp_not_cirrus:
        mov     al, bh              ; restore SR06 on non-Cirrus
        out     dx, al
        xor     al, al
vp_done:
        mov     bh, al
        dec     dx                  ; DX = 3C4h
        mov     al, bl              ; restore original 3C4h index
        out     dx, al
        sti
        mov     al, bh
        ret

; ---- vga_read: read Cirrus SR[AL] -> AL (keeps SR06 = 12h unlocked) ----
vga_read:
        cli
        mov     bl, al              ; BL = target SR index
        mov     dx, 03C4h
        in      al, dx
        mov     bh, al              ; BH = original 3C4h index
        mov     al, 06h
        out     dx, al
        inc     dx                  ; 3C5h
        mov     al, 12h
        out     dx, al
        out     0EDh, al
        dec     dx                  ; 3C4h
        mov     al, bl
        out     dx, al
        inc     dx                  ; 3C5h
        in      al, dx
        mov     bl, al              ; BL = read value
        dec     dx                  ; 3C4h
        mov     al, bh              ; restore original 3C4h index
        out     dx, al
        sti
        mov     al, bl
        ret

; ---- vga_rmw: RMW Cirrus SR[AL] = (val & BH) | BL (keeps SR06 = 12h unlocked) ----
vga_rmw:
        cli
        push    ax                  ; save target SR index
        mov     dx, 03C4h
        in      al, dx
        push    ax                  ; save original 3C4h index
        mov     al, 06h
        out     dx, al
        inc     dx                  ; 3C5h
        mov     al, 12h
        out     dx, al
        out     0EDh, al
        pop     cx                  ; CL = original 3C4h index
        pop     ax                  ; AL = target SR index
        push    cx                  ; re-save original 3C4h index
        dec     dx                  ; 3C4h
        out     dx, al
        inc     dx                  ; 3C5h
        in      al, dx
        and     al, bh
        or      al, bl
        out     dx, al
        out     0EDh, al
        dec     dx                  ; 3C4h
        pop     ax                  ; AL = original 3C4h index
        out     dx, al
        sti
        ret

; ---- print_status: read live 04h/05h/0Bh/18h/19h and display ----
print_status:
        mov     al, 04h
        call    acc_read
        mov     [cur_04], al
        mov     al, 05h
        call    acc_read
        mov     [cur_05], al
        mov     al, 06h
        call    acc_read
        mov     [cur_06], al
        mov     al, 07h
        call    acc_read
        mov     [cur_07], al
        mov     al, 0Bh
        call    acc_read
        mov     [cur_0b], al
        mov     al, 18h
        call    acc_read
        mov     [cur_18], al
        mov     al, 19h
        call    acc_read
        mov     [cur_19], al
        mov     al, 1Ah
        call    acc_read
        mov     [cur_1a], al
        mov     al, 1Dh
        call    acc_read
        mov     [cur_1d], al
        mov     al, 1Eh
        call    acc_read
        mov     [cur_1e], al

        ; Line 1: Regs:  04=XX 05=XX 0B=XX 18=XX 19=XX 1A=XX 1D=XX 1E=XX
        mov     dx, s_r04
        call    print_str
        mov     al, [cur_04]
        call    print_hex

        mov     dx, s_r05
        call    print_str
        mov     al, [cur_05]
        call    print_hex

        mov     dx, s_r0b
        call    print_str
        mov     al, [cur_0b]
        call    print_hex

        mov     dx, s_r18
        call    print_str
        mov     al, [cur_18]
        call    print_hex

        mov     dx, s_r19
        call    print_str
        mov     al, [cur_19]
        call    print_hex

        mov     dx, s_r1a
        call    print_str
        mov     al, [cur_1a]
        call    print_hex

        mov     dx, s_r1d
        call    print_str
        mov     al, [cur_1d]
        call    print_hex

        mov     dx, s_r1e
        call    print_str
        mov     al, [cur_1e]
        call    print_hex

        ; Line 2: State: PW=.. RF=.. BR=.. AT=.. W486=.. CASW=.T PWWS=.. L2=..
        mov     dx, s_pw
        call    print_str
        mov     dx, s_off
        test    byte [cur_04], 80h
        jz      ps_pw
        mov     dx, s_on
ps_pw:
        call    print_str

        mov     dx, s_rf
        call    print_str
        mov     al, [cur_05]
        and     al, 03h
        mov     dx, s_rf2
        cmp     al, 00h
        je      ps_rf
        mov     dx, s_rf4
        cmp     al, 01h
        je      ps_rf
        mov     dx, s_rf8
        cmp     al, 02h
        je      ps_rf
        mov     dx, s_rf16
ps_rf:
        call    print_str

        mov     dx, s_br
        call    print_str
        test    byte [cur_18], 02h
        jz      ps_br_off
        mov     al, [cur_19]
        and     al, 07h
        add     al, '1'
        call    print_ch
        jmp     short ps_br_done
ps_br_off:
        mov     dx, s_off
        call    print_str
ps_br_done:

        mov     dx, s_at
        call    print_str
        mov     dx, s_on
        test    byte [cur_18], 01h
        jz      ps_at
        mov     dx, s_off
ps_at:
        call    print_str

        mov     dx, s_w486
        call    print_str
        mov     dx, s_std
        test    byte [cur_04], 40h
        jz      ps_w486
        mov     dx, s_0ws
ps_w486:
        call    print_str

        mov     dx, s_casw
        call    print_str
        mov     al, [cur_0b]
        and     al, 03h
        add     al, '1'
        call    print_ch
        mov     al, 'T'
        call    print_ch

        mov     dx, s_pwws
        call    print_str
        mov     dx, s_1ws
        test    byte [cur_18], 10h
        jz      ps_pwws
        mov     dx, s_0ws
ps_pwws:
        call    print_str

        mov     dx, s_l2
        call    print_str
        mov     dx, s_off
        test    byte [cur_04], 01h
        jz      ps_l2
        mov     dx, s_on
ps_l2:
        call    print_str

        ; Line 3: Cache: L1=ON/OFF/V86 L2=128K/OFF(128K)/OFF CW=1WS/0WS MODE=WT/WB PC=0T/+1T RA=ON/OFF
        mov     dx, s_cl1
        call    print_str
        smsw    ax
        test    al, 01h
        jz      ps_l1_rm
        mov     dx, s_v86
        jmp     short ps_l1_out
ps_l1_rm:
        call    get_l1_on
        mov     dx, s_off
        cmp     al, 0
        je      ps_l1_out
        mov     dx, s_on
ps_l1_out:
        call    print_str

        mov     dx, s_l2
        call    print_str
        mov      byte [l2_sz_req], 0FFh
        call    resolve_l2_sz
        mov     bl, al              ; BL = sz (0..3)
        mov     bh, ah              ; BH = 1 if known/detected, 0 if none
        test    byte [cur_04], 01h
        jnz     ps_l2_act
        mov     dx, s_off
        call    print_str
        cmp     bh, 0
        je      ps_cw
        mov     al, '('
        call    print_ch
        call    print_l2_sz
        mov     al, ')'
        call    print_ch
        jmp     short ps_cw
ps_l2_act:
        call    print_l2_sz

ps_cw:
        mov     dx, s_cw
        call    print_str
        mov     dx, s_0ws
        test    byte [cur_04], 20h
        jz      ps_cw_out
        mov     dx, s_1ws
ps_cw_out:
        call    print_str

        mov     dx, s_mode
        call    print_str
        mov     dx, s_wt
        test    byte [cur_1e], 20h
        jz      ps_mode_out
        mov     dx, s_wb
ps_mode_out:
        call    print_str

        mov     dx, s_pc
        call    print_str
        mov     dx, s_0t
        test    byte [cur_0b], 10h
        jz      ps_pc_out
        mov     dx, s_p1t
ps_pc_out:
        call    print_str

        mov     dx, s_ra
        call    print_str
        mov     dx, s_off
        test    byte [cur_18], 20h
        jz      ps_ra_out
        mov     dx, s_on
ps_ra_out:
        call    print_str

        ; Line 4: Bus:   06=XX 07=XX ISA=... PIPE=ON/OFF FDMA=CPU/AT
        mov     dx, s_bus
        call    print_str
        mov     al, [cur_06]
        call    print_hex
        mov     dx, s_b07
        call    print_str
        mov     al, [cur_07]
        call    print_hex
        mov     dx, s_isa
        call    print_str
        mov     al, [cur_06]
        mov     dx, s_isa4
        cmp     al, 33h
        je      ps_isa_out
        mov     dx, s_isa3
        cmp     al, 13h
        je      ps_isa_out
        mov     dx, s_isa5
        cmp     al, 0B7h
        je      ps_isa_out
        mov     dx, s_std
ps_isa_out:
        call    print_str

        mov     dx, s_pipe
        call    print_str
        mov     dx, s_on
        test    byte [cur_1a], 20h
        jz      ps_pipe_out
        mov     dx, s_off
ps_pipe_out:
        call    print_str

        mov     dx, s_fdma
        call    print_str
        mov     dx, s_atbus
        test    byte [cur_1a], 01h
        jz      ps_fdma_out
        mov     dx, s_cpu
ps_fdma_out:
        call    print_str

        mov     dx, s_crlf
        call    print_str
        ret

print_l2_sz:
        mov     dx, s_32k
        cmp     bl, 0
        je      pls_out
        mov     dx, s_128k
        cmp     bl, 1
        je      pls_out
        mov     dx, s_512k
        cmp     bl, 2
        je      pls_out
        mov     dx, s_256k
pls_out:
        call    print_str
        ret

; ---- print_vga_status: read live Cirrus SR0F/SR16/SR17/SR1F and display ----
print_vga_status:
        mov     al, 0Fh
        call    vga_read
        mov     [cur_sr0f], al
        mov     al, 16h
        call    vga_read
        mov     [cur_sr16], al
        mov     al, 17h
        call    vga_read
        mov     [cur_sr17], al
        mov     al, 1Fh
        call    vga_read
        mov     [cur_sr1f], al

        mov     dx, s_sr0f
        call    print_str
        mov     al, [cur_sr0f]
        call    print_hex

        mov     dx, s_sr16
        call    print_str
        mov     al, [cur_sr16]
        call    print_hex

        mov     dx, s_sr17
        call    print_str
        mov     al, [cur_sr17]
        call    print_hex

        mov     dx, s_sr1f
        call    print_str
        mov     al, [cur_sr1f]
        call    print_hex

        mov     dx, s_vio
        call    print_str
        mov     dx, s_1t
        test    byte [cur_sr16], 80h
        jz      pv_vio
        mov     dx, s_2t
pv_vio:
        call    print_str

        mov     dx, s_crlf
        call    print_str
        ret

; ---- print_str: print $-terminated string at DS:DX ----
print_str:
        mov     ah, 09h
        int     21h
        ret

; ---- print_ch: print single char in AL ----
print_ch:
        mov     dl, al
        mov     ah, 02h
        int     21h
        ret

; ---- print_hex: print AL as 2 uppercase hex digits ----
print_hex:
        push    ax
        mov     cl, 4
        shr     al, cl
        call    print_nib
        pop     ax
        call    print_nib
        ret

print_nib:
        and     al, 0Fh
        add     al, '0'
        cmp     al, '9'
        jbe     pn_out
        add     al, 7
pn_out:
        call    print_ch
        ret

; ---- print_d32: print 32-bit little-endian dword at [SI] as 8 hex digits ----
print_d32:
        push    ax
        mov     al, [si+3]
        call    print_hex
        mov     al, [si+2]
        call    print_hex
        mov     al, [si+1]
        call    print_hex
        mov     al, [si]
        call    print_hex
        pop     ax
        ret

; ---- diag_rd: raw ACC2168 read AL -> AL (caller holds CLI) ----
diag_rd:
        out     0F2h, al
        out     0EDh, al
        in      al, 0F3h
        ret

; ---- diag_wr: raw ACC2168 write reg AL = AH (caller holds CLI) ----
diag_wr:
        out     0F2h, al
        out     0EDh, al
        mov     al, ah
        out     0F3h, al
        out     0EDh, al
        ret

; ---- run_diag: VRAM-isolated non-destructive L2 Data/Pin/Tag hardware probe ----
; Executes all L2-active cycles from BC00:0000 (off-screen VGA RAM @ 0xBC000 in UMA
; A0000h..BFFFFh, never cached or intercepted by ACC2168 even under EKH=1 or broken
; SRAM/Tag), prints each stage incrementally with L2 OFF, and restores all state.
run_diag:
        smsw    ax
        test    al, 01h
        jz      diag_rm_ok
        mov     dx, msg_v86
        call    print_str
        mov     ax, 4C03h
        int     21h

diag_rm_ok:
        mov     ax, [0002h]
        cmp     ax, 8000h
        jae     diag_mem_ok
        mov     dx, msg_diagmem
        call    print_str
        mov     ax, 4C04h
        int     21h

diag_mem_ok:
        call    get_l1_on
        mov     [tgt_l1], al

        ; If L2 is currently ON, flush & disable cleanly before starting
        mov     al, 04h
        call    acc_read
        test    al, 01h
        jz      diag_was_off
        call    l1_disable
        call    l2_flush_off
diag_was_off:

        ; Enable ACC2168 internal D000h R/W Shadow RAM (02h: b2=1 D000h, b5=0 R/W)
        mov     al, 02h
        call    acc_read
        mov     [orig_r02], al
        and     al, 0DFh
        or      al, 04h
        mov     ah, al
        mov     al, 02h
        call    acc_write

        ; Save original D000:0000..03FF (1 KB internal Shadow RAM) into vram_bak
        cld
        mov     ax, 0D000h
        mov     ds, ax
        mov     ax, cs
        mov     es, ax
        xor     si, si
        mov     di, vram_bak
        mov     cx, 0400h
        rep     movsb
        mov     ax, cs
        mov     ds, ax

        ; Stage vram_code + alias_tbl to D000h and verify read/write transparency
        call    stage_vram_blob
        mov     ax, 0D000h
        mov     es, ax
        mov     si, vram_code
        xor     di, di
        mov     cx, vram_code_end
        sub     cx, vram_code
        repe    cmpsb
        jne     diag_novram

        ; Dry-run far call to D000:0000 (AL=0 -> immediate RETF) with L2 OFF
        xor     al, al
        call     far [cs:vram_far_ptr]
        jmp     short diag_vram_ok

diag_novram:
        call    restore_vram_bak
        mov     dx, msg_novram
        call    print_str
        mov     ax, 4C04h
        int     21h

diag_vram_ok:
        mov     dx, s_dhdr
        call    print_str

        ; ---- Stage 1: EKH Direct 32-bit Data SRAM + A2..A18 Pin Alias (04h=33h) ----
        mov     dx, s_dsram
        call    print_str
        mov     al, 01h
        call    diag_run_stage

        mov     si, res_d32_a
        call    print_d32
        mov     al, '/'
        call    print_ch
        mov     si, res_d32_b
        call    print_d32
        mov     dx, s_dexp
        call    print_str

        mov     dx, s_dalias
        call    print_str
        mov     si, res_alias
        mov     cl, 2
        xor     ch, ch
diag_al_pr:
        cmp     byte [si], 0
        je      diag_al_next
        inc     ch
        mov     al, ' '
        call    print_ch
        mov     al, 'A'
        call    print_ch
        cmp     cl, 10
        jb      diag_al_1dig
        mov     al, '1'
        call    print_ch
        mov     al, cl
        sub     al, 10
        add     al, '0'
        call    print_ch
        jmp     short diag_al_next
diag_al_1dig:
        mov     al, cl
        add     al, '0'
        call    print_ch
diag_al_next:
        inc     si
        inc     cl
        cmp     cl, 19
        jb      diag_al_pr

        cmp     ch, 0
        jne     diag_al_exp
        mov     dx, s_dnone
        call    print_str
diag_al_exp:
        mov     dx, s_daexp
        call    print_str

        ; ---- Stage 2: M23h (1-WS, 4-byte line, DRAM burst OFF + live Tag U35) ----
        mov     dx, s_dm33
        call    print_str
        mov     al, 23h
        call    diag_run_stage
        mov     si, res_mode
        call    print_mode_vals

        ; ---- Stage 3: M35h (1-WS, 16-byte DRAM burst line + live Tag U35) ----
        mov     dx, s_dm35
        call    print_str
        mov     al, 35h
        call    diag_run_stage
        mov     si, res_mode
        call    print_mode_vals

        ; ---- Stage 4: M15h (0-WS, 16-byte DRAM burst line - stock BIOS mode) ----
        mov     dx, s_dm15
        call    print_str
        mov     al, 15h
        call    diag_run_stage
        mov     si, res_mode
        call    print_mode_vals

        ; Restore off-screen BC00:0000..03FF bytes and original CPU L1 state
        call    restore_vram_bak
        cmp     byte [tgt_l1], 0
        je      diag_done_l1off
        call    l1_enable
        jmp     short diag_exit_ok
diag_done_l1off:
        call    l1_disable
diag_exit_ok:
        mov     ax, 4C00h
        int     21h

; ---- stage_vram_blob: copy vram_code -> D000:0000 and alias_tbl -> D000:0200 ----
stage_vram_blob:
        cld
        mov     ax, cs
        mov     ds, ax
        mov     ax, 0D000h
        mov     es, ax
        mov     si, vram_code
        xor     di, di
        mov     cx, vram_code_end
        sub     cx, vram_code
        rep     movsb
        mov     si, alias_tbl
        mov     di, 0240h
        mov     cx, 136
        rep     movsb
        mov     ax, cs
        mov     es, ax
        ret

; ---- restore_vram_bak: restore saved 1 KB to D000:0000..03FF & original 02h ----
restore_vram_bak:
        cld
        mov     ax, cs
        mov     ds, ax
        mov     ax, 0D000h
        mov     es, ax
        mov     si, vram_bak
        xor     di, di
        mov     cx, 0400h
        rep     movsb
        mov     ax, cs
        mov     es, ax
        mov     al, 02h
        mov     ah, [orig_r02]
        call    acc_write
        ret

; ---- diag_run_stage: execute stage AL inside BC00:0000 under CLI+NMI-mask ----
diag_run_stage:
        mov     [stage_cmd], al
        call    stage_vram_blob

        cli
        mov     al, 8Dh
        out     70h, al
        out     0EDh, al

        ; Disable + flush CPU L1 (matching PB430 POST F000:8F6F)
        mov     eax, cr0
        or      eax, 60000000h
        mov     cr0, eax
        wbinvd

        ; Snapshot all 13 ACC2168 registers touched by /DIAG
        mov     si, diag_reg_ids
        mov     di, diag_reg_bak
        mov     cx, 13
drs_save_reg:
        mov     al, [si]
        call    diag_rd
        mov     [di], al
        inc     si
        inc     di
        dec     cx
        jne     drs_save_reg
        mov     al, [diag_reg_bak+1]
        and     al, 0FEh
        mov     [diag_reg_bak+1], al
        mov     al, [diag_reg_bak+10]
        and     al, 0E7h
        mov     [diag_reg_bak+10], al

        ; Save all 45 scratch DRAM dwords (alias_tbl + extra_dram_pts) with L2 OFF
        mov     ax, cs
        mov     es, ax
        mov     bx, alias_tbl
        mov     di, dram_bak
        mov     cx, 45
drs_save_ram:
        mov     ax, [es:bx]
        mov     ds, ax
        mov     si, [es:bx+2]
        mov     eax, [si]
        mov     [es:di], eax
        add     bx, 4
        add     di, 4
        dec     cx
        jne     drs_save_ram
        mov     ax, cs
        mov     ds, ax

        ; Program PB430 BIOS 128 KB WT configuration while keeping D000h R/W Shadow ON
        mov     al, [diag_reg_bak]
        and     al, 0DFh
        or      al, 44h
        cmp     byte [stage_cmd], 01h
        jne     drs_r02_set
        and     al, 0BFh                ; POST F000:8F8A runs EKH with 02h b6=0
drs_r02_set:
        mov     ah, al
        mov     al, 02h
        call    diag_wr
        mov     al, 0Ch
        mov     ah, 0Bh
        call    diag_wr
        mov     al, 0Dh
        mov     ah, 40h
        call    diag_wr
        mov     al, 0Eh
        mov     ah, 0Ch
        call    diag_wr
        mov     al, 0Fh
        mov     ah, 80h
        call    diag_wr
        mov     al, 10h
        mov     ah, 00h
        call    diag_wr
        mov     al, 11h
        mov     ah, 00h
        call    diag_wr
        mov     ah, 0FCh
        cmp     byte [stage_cmd], 01h
        jne     drs_1d_set
        xor     ah, ah                  ; POST F000:8F8A runs EKH with 1Dh=00h
drs_1d_set:
        mov     al, 1Dh
        call    diag_wr
        mov     al, [diag_reg_bak+12]
        and     al, 80h
        or      al, 59h
        cmp     byte [stage_cmd], 01h
        jne     drs_1e_set
        xor     al, al                  ; POST F000:8F8A runs EKH with 1Eh=00h
drs_1e_set:
        mov     ah, al
        mov     al, 1Eh
        call    diag_wr
        mov     al, 0Bh
        mov     ah, 15h
        call    diag_wr
        mov     al, [diag_reg_bak+9]
        and     al, 8Ch
        mov     ah, al
        mov     al, 18h
        call    diag_wr
        mov     al, 1Ah
        mov     ah, 24h
        call    diag_wr

        ; Switch stack & ES to D000h (ACC2168 internal Shadow RAM, off VLB & off L2)
        mov     ax, ss
        mov     [saved_ss], ax
        mov     ax, sp
        mov     [saved_sp], ax
        mov     al, [stage_cmd]
        mov     bx, 0D000h
        mov     ss, bx
        mov     sp, 03FEh
        mov     es, bx
        call    far [cs:vram_far_ptr]

        ; Back in CS with L2 already disabled by vram_code: restore SS:SP & DS/ES
        mov     ax, [cs:saved_ss]
        mov     ss, ax
        mov     ax, [cs:saved_sp]
        mov     sp, ax
        mov     ax, cs
        mov     ds, ax
        mov     es, ax

        ; Restore all 13 ACC2168 registers (keep D000h R/W open briefly to copy results)
        mov     al, [diag_reg_bak]
        and     al, 0DFh
        or      al, 04h
        mov     [diag_reg_bak], al
        mov     si, diag_reg_ids
        mov     di, diag_reg_bak
        mov     cx, 13
drs_rest_reg:
        mov     al, [si]
        mov     ah, [di]
        call    diag_wr
        inc     si
        inc     di
        dec     cx
        jne     drs_rest_reg

        ; Restore all 45 scratch DRAM dwords with L2 OFF
        mov     bx, alias_tbl
        mov     di, dram_bak
        mov     cx, 45
drs_rest_ram:
        mov     ax, [es:bx]
        mov     ds, ax
        mov     si, [es:bx+2]
        mov     eax, [es:di]
        mov     [si], eax
        add     bx, 4
        add     di, 4
        dec     cx
        jne     drs_rest_ram

        ; Copy stage result buffer D000:02D0..0307 (56 bytes) back into CS:res_d32_a
        cld
        mov     ax, 0D000h
        mov     ds, ax
        mov     si, 02D0h
        mov     di, res_d32_a
        mov     cx, 56
        rep     movsb
        mov     ax, cs
        mov     ds, ax

        ; Unmask NMI and re-enable interrupts before returning to print results
        mov     al, 0Dh
        out     70h, al
        out     0EDh, al
        sti
        ret

; ==== Self-Contained Position-Independent Probe Kernel (Copied to D000:0000) ====
; Executes with CS=D000h, SS=D000h (SP=03FEh), ES=D000h (internal ACC2168 Shadow RAM).
; Fixed D000h offsets: 0200h=alias_tbl, 0290h=res_d32_a, 0294h=res_d32_b,
;                      0298h=res_alias[17], 02B0h=res_mode[24].
vram_code:
        cmp     al, 00h
        jne     vc_chk_ekh
        retf

vc_chk_ekh:
        cmp     al, 01h
        je      vc_ekh
        jmp     vc_mode

vc_ekh:
        ; Match PB430 POST F000:8F8A..8FB6 order: 04h=33h FIRST, then 1Ah=B4h (EKH=1),
        ; completely inline with ZERO stack CALL/RET cycles while EKH is active.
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

        ; Pattern A (A55A3CC3h) with opposite-polarity bus discharge at +10h
        mov     ax, 4000h
        mov     ds, ax
        mov     si, 0000h
        mov     eax, 0A55A3CC3h
        mov     [si], eax
        mov     si, 0010h
        mov     eax, 5AA5C33Ch
        mov     [si], eax
        mov     si, 0000h
        mov     eax, [si]
        mov     di, 02D0h
        mov     [es:di], eax

        ; Pattern B (5AA5C33Ch) with opposite-polarity bus discharge at +10h
        mov     si, 0020h
        mov     eax, 5AA5C33Ch
        mov     [si], eax
        mov     si, 0030h
        mov     eax, 0A55A3CC3h
        mov     [si], eax
        mov     si, 0020h
        mov     eax, [si]
        mov     di, 02D4h
        mov     [es:di], eax

        ; Capture unaliased reference readback of 33BB55AAh into EDX
        mov     si, 0040h
        mov     eax, 33BB55AAh
        mov     [si], eax
        mov     si, 0050h
        mov     eax, 0CC44AA55h
        mov     [si], eax
        mov     si, 0040h
        mov     eax, [si]
        mov     edx, eax

        ; Walk all 17 single-bit XOR pairs (A2..A18) at D000:0240h
        mov     bx, 0240h
        mov     di, 02D8h
        mov     cx, 17
vc_al_loop:
        mov     ax, [es:bx]
        mov     ds, ax
        mov     si, [es:bx+2]
        mov     eax, 33BB55AAh
        mov     [si], eax

        mov     ax, [es:bx+4]
        mov     ds, ax
        mov     si, [es:bx+6]
        mov     eax, 0CC44AA55h
        mov     [si], eax

        mov     ax, [es:bx]
        mov     ds, ax
        mov     si, [es:bx+2]
        mov     eax, [si]
        mov     byte [es:di], 0
        cmp     eax, edx
        je      vc_al_ok
        mov     byte [es:di], 1
vc_al_ok:
        add     bx, 8
        inc     di
        dec     cx
        jne     vc_al_loop

        ; Disable L2 and EKH inline before returning from D000h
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
        retf

vc_mode:
        mov     bl, al                  ; BL = target 04h mode (23h, 35h, or 15h)
        and     al, 0FEh
        mov     ah, al
        mov     al, 04h
        call    vc_wr
        mov     al, 1Ah
        mov     ah, 24h
        call    vc_wr

        ; Seed DRAM vectors at 4000:0000..000C and 6000:0000..0004 while L2 is OFF
        mov     ax, 4000h
        mov     ds, ax
        mov     si, 0000h
        mov     eax, 11223344h
        mov     [si], eax
        mov     si, 0004h
        mov     eax, 55667788h
        mov     [si], eax
        mov     si, 0008h
        mov     eax, 99AABBCCh
        mov     [si], eax
        mov     si, 000Ch
        mov     eax, 0DDEEFF00h
        mov     [si], eax

        mov     ax, 6000h
        mov     ds, ax
        mov     si, 0000h
        mov     eax, 0CAFEBABEh
        mov     [si], eax
        mov     si, 0004h
        mov     eax, 0FEDCBA98h
        mov     [si], eax

        ; Enter Force-Miss / Tag-Allocate (1Ah=2Ch), enable L2 (04h=BL), sweep 0..512K
        mov     al, 1Ah
        mov     ah, 2Ch
        call    vc_wr
        mov     al, 04h
        mov     ah, bl
        call    vc_wr

        cld
        xor     dx, dx
vc_sweep:
        mov     ds, dx
        mov     cx, 4000h
        xor     si, si
        rep     lodsd
        add     dx, 1000h
        cmp     dx, 8000h
        jne     vc_sweep

        ; Switch to live Tag SRAM compare (1Ah=24h)
        mov     al, 1Ah
        mov     ah, 24h
        call    vc_wr

        mov     di, 02F0h
        ; [0] H0: Read 6000:0000 (should HIT line allocated in sweep = CAFEBABEh)
        mov     ax, 6000h
        mov     ds, ax
        mov     si, 0000h
        mov     eax, [si]
        mov     [es:di], eax
        add     di, 4

        ; [1] M0: Read 4000:0000 (same 128K index, new tag -> MISS + fill = 11223344h)
        mov     ax, 4000h
        mov     ds, ax
        mov     si, 0000h
        mov     eax, [si]
        mov     [es:di], eax
        add     di, 4

        ; [2] W1: Read 4000:0004 (2nd dword of line = 55667788h)
        mov     si, 0004h
        mov     eax, [si]
        mov     [es:di], eax
        add     di, 4

        ; [3] M1: Re-read 6000:0000 (tag replacement back -> MISS + fill = CAFEBABEh)
        mov     ax, 6000h
        mov     ds, ax
        mov     si, 0000h
        mov     eax, [si]
        mov     [es:di], eax
        add     di, 4

        ; [4] WT: Write 87654321h to 6000:0000 (WT hit) & read back (= 87654321h)
        mov     eax, 87654321h
        mov     [si], eax
        mov     eax, [si]
        mov     [es:di], eax
        add     di, 4

        ; Disable L2 before verifying DRAM write-through and returning
        mov     al, bl
        and     al, 0FEh
        mov     ah, al
        mov     al, 04h
        call    vc_wr

        ; [5] DR: Read 6000:0000 with L2 OFF (= 87654321h)
        mov     si, 0000h
        mov     eax, [si]
        mov     [es:di], eax
        retf

vc_wr:
        out     0F2h, al
        out     0EDh, al
        mov     al, ah
        out     0F3h, al
        out     0EDh, al
        ret
vram_code_end:

; ---- print_mode_vals: print H0/M0/W1/M1/WT (+ OK or FAIL) after prefix printed ----
print_mode_vals:
        call    print_d32               ; H0
        add     si, 4
        mov     dx, s_dm0
        call    print_str
        call    print_d32               ; M0
        add     si, 4
        mov     dx, s_dw1
        call    print_str
        call    print_d32               ; W1
        add     si, 4
        mov     dx, s_dm1
        call    print_str
        call    print_d32               ; M1
        add     si, 4
        mov     dx, s_dwt
        call    print_str
        call    print_d32               ; WT
        add     si, 4

        ; Check if all 6 dwords (H0..DR) match expected values
        sub     si, 20
        mov     di, exp_mode_dwords
        mov     cx, 24
pmr_chk:
        mov     al, [si]
        cmp     al, [di]
        jne     pmr_bad
        inc     si
        inc     di
        dec     cx
        jne     pmr_chk
        mov     dx, s_dok
        call    print_str
        ret
pmr_bad:
        mov     dx, s_dfail
        call    print_str
        ret

; ---- Data ----
flag_tbl:
        db 1, '?',     0FEh, 0FFh, 00h
        db 1, 'H',     0FEh, 0FFh, 00h
        db 4, 'HELP',  0FEh, 0FFh, 00h
        db 4, 'DIAG',  0F7h, 0FFh, 00h
        db 6, 'L2DIAG',0F7h, 0FFh, 00h
        db 3, 'OFF',    0FFh, 0FFh, 00h
        db 5, 'STOCK',  0FFh, 0FFh, 00h
        db 1, '0',      0FFh, 0FFh, 00h
        db 2, 'L1',     0F8h, 00h,  01h
        db 3, 'L1+',    0F8h, 00h,  01h
        db 3, 'L1-',    0F8h, 00h,  02h
        db 2, 'L2',     0F9h, 0FFh, 01h
        db 3, 'L2+',    0F9h, 0FFh, 01h
        db 3, 'L2-',    0F9h, 0FFh, 02h
        db 4, 'L232',   0F9h, 00h,  01h
        db 5, 'L232K',  0F9h, 00h,  01h
        db 5, 'L2128',  0F9h, 01h,  01h
        db 6, 'L2128K', 0F9h, 01h,  01h
        db 5, 'L2512',  0F9h, 02h,  01h
        db 6, 'L2512K', 0F9h, 02h,  01h
        db 5, 'L2256',  0F9h, 03h,  01h
        db 6, 'L2256K', 0F9h, 03h,  01h
        db 2, 'WT',     0FAh, 00h,  00h
        db 3, 'WT+',    0FAh, 00h,  00h
        db 4, 'L2WT',   0FAh, 00h,  00h
        db 3, 'WB-',    0FAh, 00h,  00h
        db 2, 'WB',     0FAh, 00h,  01h
        db 3, 'WB+',    0FAh, 00h,  01h
        db 4, 'L2WB',   0FAh, 00h,  01h
        db 3, 'WT-',    0FAh, 00h,  01h
        db 3, 'CW1',    0FBh, 0DFh, 20h
        db 4, 'CW1+',   0FBh, 0DFh, 20h
        db 4, 'CW0-',   0FBh, 0DFh, 20h
        db 3, 'CW0',    0FBh, 0DFh, 00h
        db 4, 'CW0+',   0FBh, 0DFh, 00h
        db 4, 'CW1-',   0FBh, 0DFh, 00h
        db 3, 'LB4',    0FBh, 0E9h, 02h
        db 4, 'LB4+',   0FBh, 0E9h, 02h
        db 3, 'LB8',    0FBh, 0E9h, 12h
        db 4, 'LB8+',   0FBh, 0E9h, 12h
        db 4, 'LB16',   0FBh, 0E9h, 16h
        db 5, 'LB16+',  0FBh, 0E9h, 16h
        db 4, 'LB4-',   0FBh, 0E9h, 16h
        db 2, 'CB',     0FBh, 0F7h, 08h
        db 3, 'CB+',    0FBh, 0F7h, 08h
        db 3, 'CB-',    0FBh, 0F7h, 00h
        db 2, 'PC',     2,    0EFh, 10h
        db 3, 'PC+',    2,    0EFh, 10h
        db 3, 'PC-',    2,    0EFh, 00h
        db 2, 'RA',     4,    0DFh, 20h
        db 3, 'RA+',    4,    0DFh, 20h
        db 3, 'RA-',    4,    0DFh, 00h
        db 2, 'PW',     0,    7Fh,  80h
        db 3, 'PW+',   0,    7Fh,  80h
        db 3, 'PW-',   0,    7Fh,  00h
        db 1, 'R',     1,    0FCh, 01h
        db 2, 'R+',    1,    0FCh, 01h
        db 2, 'R-',    1,    0FCh, 00h
        db 2, 'R2',    1,    0FCh, 00h
        db 2, 'R4',    1,    0FCh, 01h
        db 2, 'R8',    1,    0FCh, 02h
        db 3, 'R16',   1,    0FCh, 03h
        db 2, 'W0',    0,    0BFh, 40h
        db 3, 'W0+',   0,    0BFh, 40h
        db 3, 'W0-',   0,    0BFh, 00h
        db 2, 'C1',    2,    0FCh, 00h
        db 3, 'C1+',   2,    0FCh, 00h
        db 3, 'C1-',   2,    0FCh, 01h
        db 2, 'P0',    4,    0EFh, 10h
        db 3, 'P0+',   4,    0EFh, 10h
        db 3, 'P0-',   4,    0EFh, 00h
        db 2, 'AT',    4,    0FEh, 00h
        db 3, 'AT+',   4,    0FEh, 00h
        db 3, 'AT-',   4,    0FEh, 01h
        db 2, 'BR',    0FDh, 02h,  03h
        db 3, 'BR+',   0FDh, 02h,  03h
        db 3, 'BR-',   0FDh, 00h,  00h
        db 3, 'BR1',   0FDh, 02h,  00h
        db 3, 'BR2',   0FDh, 02h,  01h
        db 3, 'BR3',   0FDh, 02h,  02h
        db 3, 'BR4',   0FDh, 02h,  03h
        db 3, 'BR5',   0FDh, 02h,  04h
        db 3, 'BR6',   0FDh, 02h,  05h
        db 3, 'BR7',   0FDh, 02h,  06h
        db 3, 'BR8',   0FDh, 02h,  07h
        db 3, 'ISA',   0F6h, 33h,  18h
        db 4, 'ISA+',  0F6h, 33h,  18h
        db 4, 'ISA8',  0F6h, 33h,  18h
        db 5, 'ISA8+', 0F6h, 33h,  18h
        db 3, 'B33',   0F6h, 33h,  18h
        db 4, 'B33+',  0F6h, 33h,  18h
        db 5, 'ISA11', 0F6h, 13h,  18h
        db 6, 'ISA11+',0F6h, 13h,  18h
        db 4, 'ISA6',  0F6h, 0B7h, 14h
        db 4, 'ISA-',  0F6h, 0B7h, 14h
        db 5, 'ISA8-', 0F6h, 0B7h, 14h
        db 6, 'ISA11-',0F6h, 0B7h, 14h
        db 3, 'B40',   0F6h, 0B7h, 14h
        db 4, 'PIPE',  7,    0C7h, 00h
        db 5, 'PIPE+', 7,    0C7h, 00h
        db 5, 'PIPE-', 7,    0DFh, 20h
        db 4, 'FDMA',  7,    0FEh, 01h
        db 5, 'FDMA+', 7,    0FEh, 01h
        db 5, 'FDMA-', 7,    0FEh, 00h
        db 1, 'V',     0FCh, 0FFh, 00h
        db 3, 'VGA',   0FCh, 0FFh, 00h
        db 3, 'VIO',   8,    3Fh,  00h
        db 4, 'VIO+',  8,    3Fh,  00h
        db 4, 'VIO-',  8,    3Fh,  0C0h
        db 2, 'VM',    9,    0C0h, 1Eh
        db 3, 'VM+',   9,    0C0h, 1Eh
        db 3, 'VM-',   9,    0C0h, 1Ch
        db 4, 'VM50',  9,    0C0h, 1Ch
        db 4, 'VM54',  9,    0C0h, 1Eh
        db 4, 'VM55',  9,    0C0h, 1Fh
        db 4, 'VM57',  9,    0C0h, 20h
        db 4, 'VM59',  9,    0C0h, 21h
        db 4, 'VM61',  9,    0C0h, 22h
        db 4, 'VM63',  9,    0C0h, 23h
        db 4, 'VM64',  9,    0C0h, 24h
        db 0

; Pending RMW slots: (reg_index, and_mask, or_bits) -- 19h written before 18h
pend_tbl:
        db 04h, 0FFh, 00h
        db 05h, 0FFh, 00h
        db 0Bh, 0FFh, 00h
        db 19h, 0FFh, 00h
        db 18h, 0FFh, 00h
        db 06h, 0FFh, 00h
        db 07h, 0FFh, 00h
        db 1Ah, 0FFh, 00h
; Contiguous slots 8..9 for Cirrus VGA (SR16, SR1F)
vga_tbl:
        db 16h, 0FFh, 00h
        db 1Fh, 0FFh, 00h

; L2 geometry & non-cacheable region tables (PB430 1995-03-01 BIOS F000:92A3 & 9DA8)
; Indexed by sz: 0 = 32 KB, 1 = 128 KB, 2 = 512 KB, 3 = 256 KB
geom_1d    db 7Fh, 0FCh, 0F0h, 0F8h
geom_1e_wt db 58h, 59h,  5Bh,  5Bh
nc_tbl:
        db 09h, 10h, 0Ah, 20h, 0Bh, 40h
        db 0Bh, 40h, 0Ch, 80h, 00h, 00h
        db 0Ch, 80h, 00h, 00h, 00h, 00h
        db 0Ch, 80h, 00h, 00h, 00h, 00h

has_chg     db 0
has_cchg    db 0
has_vga_chg db 0
want_vga    db 0
off_vga     db 0
want_help   db 0
want_diag   db 0
l1_req      db 0
l2_req      db 0
l2_sz_req   db 0FFh
l2_wb_req   db 0FFh
cw_chg      db 0
need_l2_seq db 0
need_rm     db 0
tgt_l1      db 0
tok_len     db 0
tok_buf     db 0, 0, 0, 0, 0, 0, 0, 0
cur_04      db 0
cur_05      db 0
cur_06      db 0
cur_07      db 0
cur_0b      db 0
cur_18      db 0
cur_19      db 0
cur_1a      db 0
cur_1d      db 0
cur_1e      db 0
cur_sr0f    db 0
cur_sr16    db 0
cur_sr17    db 0
cur_sr1f    db 0

msg_hdr   db 'ACCTUNE - ACC 2046/2168 Chipset, Cache & Cirrus VGA Tuner', 0Dh, 0Ah, '$'
msg_bad   db 'ACCTUNE: Unknown flag.', 0Dh, 0Ah, '$'
msg_novga db 'ACCTUNE: Cirrus CL-GD542x VGA not detected.', 0Dh, 0Ah, '$'
msg_v86   db 'ACCTUNE: L1/L2 cache control requires Real Mode (no EMM386/Windows).', 0Dh, 0Ah, '$'
msg_nol2    db 'ACCTUNE: No L2 size in CMOS (use /L232, /L2128, /L2256, or /L2512).', 0Dh, 0Ah, '$'
msg_l2off   db 'ACCTUNE: L2 is OFF (add /L2 to enable L2 with /WT or /WB).', 0Dh, 0Ah, '$'
msg_diagmem db 'ACCTUNE: /DIAG requires >=512 KB conventional RAM in Real Mode.', 0Dh, 0Ah, '$'
msg_novram  db 'ACCTUNE: /DIAG requires free ACC2168 D000h Shadow RAM.', 0Dh, 0Ah, '$'
msg_help  db 'Flags (opt-in, combinable; omit + to enable):', 0Dh, 0Ah
          db '  /DIAG           Safe non-destructive L2 SRAM/Pin/Tag probe (leaves L2 OFF)', 0Dh, 0Ah
          db '  /L1+ /L1-       CPU L1 Cache ON/OFF (CR0 CD/NW; Real Mode)', 0Dh, 0Ah
          db '  /L2+ /L2-       Ext L2 Cache ON (/L232..512) / flush+OFF (Real Mode)', 0Dh, 0Ah
          db '  /WT  /WB        Ext L2 Write-Through / Write-Back (1Eh b5)', 0Dh, 0Ah
          db '  /CW1 /CW0       Ext L2 Wait States: 1-WS (20ns) / 0-WS (15ns) (04h b5)', 0Dh, 0Ah
          db '  /LB4 /LB16 /CB+ L2 4B non-burst vs 16B burst line / 486 cache burst (04h)', 0Dh, 0Ah
          db '  /PC+ /PC-       DRAM Precharge +1T (0Bh=15h L2 std) / 0T (05h)', 0Dh, 0Ah
          db '  /RA+ /RA-       DRAM 0T Read Sample / Read-Ahead ON/OFF (18h b5)', 0Dh, 0Ah
          db '  /ISA8 /ISA11    AT/ISA Bus 8.33 MHz (/4, /B33) | 11.1 MHz (/3) | /ISA6 (06h)', 0Dh, 0Ah
          db '  /PIPE+ /FDMA+   Front-End Address Pipeline ON/OFF | Fast CPU DMA (1Ah b5,b0)', 0Dh, 0Ah
          db '  /PW+ /PW-       Posted Write ON/OFF (04h b7)', 0Dh, 0Ah
          db '  /W0+ /W0-       486 0-WS Mem Write ON/OFF (04h b6; BIOS L2 uses /W0-)', 0Dh, 0Ah
          db '  /R2..16 /R-     DRAM Refresh (/R2,/R4,/R8,/R16; /R=/R4, /R-=/R2)', 0Dh, 0Ah
          db '  /BR1..8 /BR-    Burst Refresh ON (1-8, /BR=4) / OFF (18h b1, 19h b2:0)', 0Dh, 0Ah
          db '  /AT- /AT+       AT Bus Refresh OFF/ON (18h b0)', 0Dh, 0Ah
          db '  /C1+ /C1- /P0+  1T/2T CASW (0Bh b1:0) / 0-WS PW (18h b4) (exp.)', 0Dh, 0Ah
          db '  /V /VIO+ /VM..  Cirrus VGA status, 1T I/O (SR16), MCLK 50..64 (SR1F)', 0Dh, 0Ah
          db '  /OFF            Reset DRAM & Cirrus tuned bits to stock (/STOCK, /0)', 0Dh, 0Ah, '$'

s_r04     db 'Regs:  04=$'
s_r05     db ' 05=$'
s_r0b     db ' 0B=$'
s_r18     db ' 18=$'
s_r19     db ' 19=$'
s_r1a     db ' 1A=$'
s_r1d     db ' 1D=$'
s_r1e     db ' 1E=$'
s_pw      db 0Dh, 0Ah, 'State: PW=$'
s_rf      db ' RF=$'
s_br      db ' BR=$'
s_at      db ' AT=$'
s_w486    db ' W486=$'
s_casw    db ' CASW=$'
s_pwws    db ' PWWS=$'
s_l2      db ' L2=$'
s_cl1     db 0Dh, 0Ah, 'Cache: L1=$'
s_cw      db ' CW=$'
s_mode    db ' MODE=$'
s_pc      db ' PC=$'
s_ra      db ' RA=$'
s_bus     db 0Dh, 0Ah, 'Bus:   06=$'
s_b07     db ' 07=$'
s_isa     db ' ISA=$'
s_pipe    db ' PIPE=$'
s_fdma    db ' FDMA=$'
s_isa3    db '/3(11M)$'
s_isa4    db '/4(8.3M)$'
s_isa5    db '/5(6.7M)$'
s_cpu     db 'CPU$'
s_atbus   db 'AT$'
s_sr0f    db 'VGA:   SR0F=$'
s_sr16    db ' SR16=$'
s_sr17    db ' SR17=$'
s_sr1f    db ' SR1F=$'
s_vio     db ' VIO=$'
s_on      db 'ON$'
s_off     db 'OFF$'
s_v86     db 'V86$'
s_std     db 'STD$'
s_wt      db 'WT$'
s_wb      db 'WB$'
s_32k     db '32K$'
s_128k    db '128K$'
s_256k    db '256K$'
s_512k    db '512K$'
s_0t      db '0T$'
s_p1t     db '+1T$'
s_rf2     db '/2$'
s_rf4     db '/4$'
s_rf8     db '/8$'
s_rf16    db '/16$'
s_0ws     db '0WS$'
s_1ws     db '1WS$'
s_1t      db '1T$'
s_2t      db '2T$'
s_crlf    db 0Dh, 0Ah, '$'

; ---- /DIAG Tables, Expected Vectors & Scratch Buffers ----
vram_far_ptr db 00h, 00h, 00h, 0D0h
orig_r02     db 0
saved_ss     db 0, 0
saved_sp     db 0, 0
stage_cmd    db 0
diag_reg_ids db 02h, 04h, 0Bh, 0Ch, 0Dh, 0Eh, 0Fh, 10h, 11h, 18h, 1Ah, 1Dh, 1Eh
diag_reg_bak db 0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0

; 17 single-bit XOR pairs (34 (seg,off) points) for A2..A18 + 11 extra test DRAM points = 45 dwords saved/restored
alias_tbl:
        db 00h, 40h, 00h, 01h, 00h, 40h, 04h, 01h   ; A2  (+4B)
        db 00h, 40h, 10h, 01h, 00h, 40h, 18h, 01h   ; A3  (+8B)
        db 00h, 40h, 20h, 01h, 00h, 40h, 30h, 01h   ; A4  (+16B)
        db 00h, 40h, 40h, 01h, 00h, 40h, 60h, 01h   ; A5  (+32B)
        db 00h, 40h, 50h, 01h, 00h, 40h, 10h, 01h   ; A6  (+64B)
        db 00h, 40h, 80h, 01h, 00h, 40h, 00h, 01h   ; A7  (+128B)
        db 00h, 40h, 90h, 01h, 00h, 40h, 90h, 00h   ; A8  (+256B)
        db 00h, 40h, 0A0h,01h, 00h, 40h, 0A0h,03h   ; A9  (+512B)
        db 00h, 40h, 0B0h,01h, 00h, 40h, 0B0h,05h   ; A10 (+1KB)
        db 00h, 40h, 0C0h,01h, 00h, 40h, 0C0h,09h   ; A11 (+2KB)
        db 00h, 40h, 0D0h,01h, 00h, 40h, 0D0h,11h   ; A12 (+4KB)
        db 00h, 40h, 0E0h,01h, 00h, 40h, 0E0h,21h   ; A13 (+8KB)
        db 00h, 40h, 0F0h,01h, 00h, 40h, 0F0h,41h   ; A14 (+16KB)
        db 00h, 40h, 00h, 02h, 00h, 48h, 00h, 02h   ; A15 (+32KB, Pin 26)
        db 00h, 40h, 10h, 02h, 00h, 50h, 10h, 02h   ; A16 (+64KB, Pin 1)
        db 00h, 40h, 20h, 02h, 00h, 60h, 20h, 02h   ; A17 (+128KB wrap)
        db 00h, 20h, 00h, 03h, 00h, 60h, 00h, 03h   ; A18 (+256KB wrap)
extra_dram_pts:
        db 00h, 40h, 00h, 00h, 00h, 40h, 04h, 00h
        db 00h, 40h, 08h, 00h, 00h, 40h, 0Ch, 00h
        db 00h, 40h, 10h, 00h, 00h, 40h, 20h, 00h
        db 00h, 40h, 30h, 00h, 00h, 40h, 40h, 00h
        db 00h, 40h, 50h, 00h, 00h, 60h, 00h, 00h
        db 00h, 60h, 04h, 00h

; Expected 6 little-endian dwords per mode: H0=CAFEBABE, M0=11223344, W1=55667788,
; M1=CAFEBABE, WT=87654321, DR=87654321
exp_mode_dwords:
        db 0BEh, 0BAh, 0FEh, 0CAh
        db 44h,  33h,  22h,  11h
        db 88h,  77h,  66h,  55h
        db 0BEh, 0BAh, 0FEh, 0CAh
        db 21h,  43h,  65h,  87h
        db 21h,  43h,  65h,  87h

; Contiguous 56-byte result block matching BC00:0290h..02C7h layout:
; +00h=res_d32_a(4), +04h=res_d32_b(4), +08h=res_alias(17), +19h=pad(7), +20h=res_mode(24)
res_d32_a db 0, 0, 0, 0
res_d32_b db 0, 0, 0, 0
res_alias db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
res_pad   db 0,0,0,0,0,0,0
res_mode  db 0,0,0,0, 0,0,0,0, 0,0,0,0, 0,0,0,0, 0,0,0,0, 0,0,0,0

s_dhdr    db 'L2 Hardware Diagnostic (L2 returned OFF after probe):', 0Dh, 0Ah, '$'
s_dsram   db 'SRAM:  D32=$'
s_dexp    db ' (exp A55A3CC3/5AA5C33C)', 0Dh, 0Ah, '$'
s_dalias  db 'Alias:$'
s_dnone   db ' NONE$'
s_daexp   db ' (exp A17 A18 for 128K)', 0Dh, 0Ah, '$'
s_dm33    db 'M23h:  H0=$'
s_dm35    db 'M35h:  H0=$'
s_dm15    db 'M15h:  H0=$'
s_dm0     db ' M0=$'
s_dw1     db ' W1=$'
s_dm1     db ' M1=$'
s_dwt     db ' WT=$'
s_dok     db ' OK', 0Dh, 0Ah, '$'
s_dfail   db ' FAIL', 0Dh, 0Ah, '$'

; Uninitialized BSS scratch space right past program image in .COM segment:
; dram_bak = CS:dram_bak (180 bytes), vram_bak = CS:vram_bak (1024 bytes)
dram_bak:
        db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
vram_bak:
