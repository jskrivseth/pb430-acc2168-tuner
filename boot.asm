; ============================================================================
; boot.asm - 1.44 MB FAT12 Boot Sector for AUTOTUNE.IMG (PB430 / ACC2168GT)
; ============================================================================
; Loads 32 contiguous sectors (16 KB) of AUTOTUNE.COM starting at LBA 33
; (Cluster 2, first data sector of standard 1.44 MB FAT12) into 1000:0100h,
; clears 1000:0000h (so [0000h] != 20CDh distinguishes raw boot from MS-DOS),
; passes DL = BIOS boot drive and AX = 0A75Eh, and jumps to 1000:0100h.
;
; Assemble: nasm -f bin boot.asm -o boot.bin
; ============================================================================

bits 16
org 7C00h

KERNEL_SEG      equ 1000h
KERNEL_OFF      equ 0100h
KERNEL_LBA      equ 33                  ; 1 boot + 18 FAT + 14 root dir = LBA 33
KERNEL_SECS     equ 34                  ; 34 * 512 = 17,408B (loads 0100h..44FFh < 4600h BSS)

start:
        jmp     short boot_main
        nop

; ---- Standard MS-DOS 1.44 MB 3.5" HD FAT12 BIOS Parameter Block (BPB) ----
oem_name        db 'PB430TUN'           ; 03h: 8-byte OEM ID
bytes_per_sec   dw 512                  ; 0Bh
sec_per_clus    db 1                    ; 0Dh
rsvd_secs       dw 1                    ; 0Eh
num_fats        db 2                    ; 10h
root_entries    dw 224                  ; 11h (14 sectors)
total_secs16    dw 2880                 ; 13h (1.44 MB)
media_desc      db 0F0h                 ; 15h
secs_per_fat    dw 9                    ; 16h
secs_per_trk    dw 18                   ; 18h
num_heads       dw 2                    ; 1Ah
hidden_secs     dd 0                    ; 1Ch
total_secs32    dd 0                    ; 20h
drv_num         db 0                    ; 24h
rsvd_nt         db 0                    ; 25h
ext_boot_sig    db 29h                  ; 26h
vol_serial      dd 50423433h            ; 27h ('PB43')
vol_label       db 'PB430TUNE  '        ; 2Bh (11 bytes)
fs_type         db 'FAT12   '           ; 36h (8 bytes)

boot_main:
        cli
        xor     ax, ax
        mov     ds, ax
        mov     ss, ax
        mov     sp, 7C00h

        ; Emergency hardware scrub ONLY if dirty state survived warm reset!
        ; (Preserves authentic PB430 POST reg values on clean cold/reset boots)
        mov     al, 04h
        out     0F2h, al
        in      al, 0F3h
        cmp     al, 54h
        jne     b_do_scrub
        mov     al, 0Bh
        out     0F2h, al
        in      al, 0F3h
        cmp     al, 05h
        je      b_vga_chk

b_do_scrub:
        mov     al, 1Ah
        mov     ah, 24h
        call    b_acc_wr
        mov     al, 1Eh
        xor     ah, ah
        call    b_acc_wr
        mov     al, 04h
        mov     ah, 54h
        call    b_acc_wr
        mov     al, 01h
        mov     ah, 93h
        call    b_acc_wr
        mov     al, 06h
        mov     ah, 33h
        call    b_acc_wr
        mov     al, 0Bh
        mov     ah, 05h
        call    b_acc_wr
        mov     al, 05h
        out     0F2h, al
        in      al, 0F3h
        and     al, 0ECh
        or      al, 10h                 ; Page mode ON, /2 stock refresh
        mov     ah, al
        mov     al, 05h
        call    b_acc_wr

b_vga_chk:
        ; Scrub Cirrus MCLK back to 1Ch (50.1 MHz) if Cirrus SR06 == 12h
        push    dx
        mov     dx, 03C4h
        mov     al, 06h
        out     dx, al
        inc     dx
        in      al, dx
        cmp     al, 12h
        jne     b_vga_ok
        dec     dx
        mov     al, 1Fh
        out     dx, al
        inc     dx
        mov     al, 1Ch
        out     dx, al
b_vga_ok:
        pop     dx
        sti
        cld

        mov     [drv_num], dl

        ; Zero PSP marker word at 1000:0000h so AUTOTUNE knows this is raw BIOS boot
        mov     ax, KERNEL_SEG
        mov     es, ax
        xor     di, di
        xor     ax, ax
        mov     cx, 80h
        rep     stosw

        mov     si, msg_load
        call    bprint

        ; Read KERNEL_SECS sectors one at a time (avoids track/64K DMA boundary issues)
        mov     bp, KERNEL_LBA
        mov     bx, KERNEL_OFF
        mov     cx, KERNEL_SECS

read_loop:
        push    cx
        mov     di, 4                   ; up to 4 attempts per sector

retry_sec:
        ; Convert LBA in BP -> CHS for 18 sectors/track, 2 heads
        mov     ax, bp
        xor     dx, dx
        div     word [secs_per_trk]     ; AX = track_index, DX = sector_0based
        mov     cl, dl
        inc     cl                      ; CL = sector 1..18
        xor     dx, dx
        div     word [num_heads]        ; AX = cylinder, DX = head (0..1)
        mov     ch, al                  ; CH = cylinder low 8 bits
        mov     dh, dl                  ; DH = head
        mov     dl, [drv_num]
        mov     ax, 0201h               ; AH=02h Read 1 sector
        int     13h
        jnc     sec_ok

        xor     ax, ax                  ; Reset floppy controller & retry
        mov     dl, [drv_num]
        int     13h
        dec     di
        jnz     retry_sec
        jmp     short disk_err

sec_ok:
        mov     ax, 0E2Eh               ; Print progress '.'
        xor     bx, bx
        int     10h
        ; Restore BX from progress calculation: offset = KERNEL_OFF + (bp - KERNEL_LBA + 1)*512
        inc     bp
        mov     ax, bp
        sub     ax, KERNEL_LBA
        shl     ax, 9
        add     ax, KERNEL_OFF
        mov     bx, ax
        pop     cx
        dec     cx
        jnz     read_loop

        ; Jump to AUTOTUNE.COM at 1000:0100h with CS=DS=ES=SS=1000h, SP=FFFEh
        cli
        mov     dl, [drv_num]
        mov     ax, KERNEL_SEG
        mov     ds, ax
        mov     es, ax
        mov     ss, ax
        mov     sp, 0FFFEh
        sti
        mov     ax, 0A75Eh              ; Magic = raw boot from AUTOTUNE.IMG
        jmp     KERNEL_SEG:KERNEL_OFF

disk_err:
        mov     si, msg_err
        call    bprint
        xor     ax, ax
        int     16h
        int     19h

bprint:
        lodsb
        or      al, al
        jz      bprint_ret
        mov     ah, 0Eh
        xor     bx, bx
        int     10h
        jmp     short bprint
bprint_ret:
        ret

b_acc_wr:
        out     0F2h, al
        mov     al, ah
        out     0F3h, al
        ret

msg_load        db 0Dh, 0Ah, 'Loading PB430 Auto-Tuner', 0
msg_err         db 0Dh, 0Ah, 'Disk read error - press key', 0

times 510 - ($ - $$) db 0
dw 0AA55h
