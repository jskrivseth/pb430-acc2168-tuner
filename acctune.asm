; ACCTUNE.COM - focused PB430 / ACC2168GT chipset tuner.
; No arguments: read-only register status. Options: /RA /PIPE /R4 /BR4 /?
        bits 16
        org 100h

start:
        cld
        mov     si, 0081h
        xor     cx, cx
        mov     cl, [0080h]
parse_loop:
        cmp     cx, 0
        je      parse_done
        mov     al, [si]
        cmp     al, ' '
        je      skip_ws
        cmp     al, 09h
        je      skip_ws
        cmp     al, 0Dh
        je      parse_done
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
        xor     dl, dl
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

parse_done:
        test    byte [flags], 10h
        jz      apply_flags
        mov     dx, msg_help
        call    print_str
        mov     ax, 4C00h
        int     21h
apply_flags:
        test    byte [flags], 04h
        jz      apply_br
        mov     al, 05h
        mov     bh, 0FCh
        mov     bl, 01h
        call    acc_rmw
apply_br:
        test    byte [flags], 08h
        jz      apply_ra
        mov     al, 19h
        mov     bh, 0F8h
        mov     bl, 03h
        call    acc_rmw
apply_ra:
        test    byte [flags], 08h
        jz      ra_only
        test    byte [flags], 01h
        jz      br_only
        mov     bh, 0DDh
        mov     bl, 22h
        jmp     short write_ra
br_only:
        mov     bh, 0FDh
        mov     bl, 02h
        jmp     short write_ra
ra_only:
        test    byte [flags], 01h
        jz      apply_pipe
        mov     bh, 0DFh
        mov     bl, 20h
write_ra:
        mov     al, 18h
        call    acc_rmw
apply_pipe:
        test    byte [flags], 02h
        jz      status
        mov     al, 1Ah
        mov     bh, 0C7h
        xor     bl, bl
        call    acc_rmw
status:
        mov     dx, msg_status
        call    print_str
        mov     al, 04h
        call    show_reg
        mov     al, 05h
        call    show_reg
        mov     [cur05], al
        mov     al, 06h
        call    show_reg
        mov     al, 07h
        call    show_reg
        mov     al, 18h
        call    show_reg
        mov     [cur18], al
        mov     al, 19h
        call    show_reg
        mov     [cur19], al
        mov     al, 1Ah
        call    show_reg
        mov     [cur1a], al
        mov     dx, msg_nl
        call    print_str
        mov     dx, msg_ra
        call    print_str
        test    byte [cur18], 20h
        jz      ra_off
        mov     dx, msg_on
        jmp     short ra_print
ra_off:
        mov     dx, msg_off
ra_print:
        call    print_str
        mov     dx, msg_pipe
        call    print_str
        test    byte [cur1a], 20h
        jnz     pipe_off
        mov     dx, msg_on
        jmp     short pipe_print
pipe_off:
        mov     dx, msg_off
pipe_print:
        call    print_str
        mov     dx, msg_refresh
        call    print_str
        mov     al, [cur05]
        and     al, 03h
        cmp     al, 0
        je      rf_2
        cmp     al, 1
        je      rf_4
        cmp     al, 2
        je      rf_8
        mov     dx, msg_16
        jmp     short rf_print
rf_2:
        mov     dx, msg_2
        jmp     short rf_print
rf_4:
        mov     dx, msg_4
        jmp     short rf_print
rf_8:
        mov     dx, msg_8
rf_print:
        call    print_str
        mov     dx, msg_br
        call    print_str
        test    byte [cur18], 02h
        jz      br_off
        mov     al, [cur19]
        and     al, 07h
        add     al, '1'
        call    print_ch
        jmp     short br_done
br_off:
        mov     dx, msg_off
        call    print_str
br_done:
        mov     dx, msg_nl
        call    print_str
        mov     ax, 4C00h
        int     21h

match_flag:
        mov     bx, flag_tbl
mf_next:
        mov     al, [bx]
        cmp     al, 0
        je      mf_fail
        inc     bx
        xor     ah, ah
        mov     dx, ax
        cmp     al, [tok_len]
        jne     mf_skip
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
        pop     bx
        mov     al, [si]
        mov     ah, [flags]
        or      al, ah
        mov     [flags], al
        mov     al, 1
        ret
mf_cmp_fail:
        pop     bx
mf_skip:
        add     bx, dx
        inc     bx
        jmp     short mf_next
mf_fail:
        xor     al, al
        ret

acc_read:
        cli
        out     0F2h, al
        out     0EDh, al
        in      al, 0F3h
        sti
        ret
acc_rmw:
        cli
        push    ax
        out     0F2h, al
        out     0EDh, al
        in      al, 0F3h
        and     al, bh
        or      al, bl
        mov     ah, al
        pop     dx
        mov     al, dl
        out     0F2h, al
        out     0EDh, al
        mov     al, ah
        out     0F3h, al
        out     0EDh, al
        sti
        ret
show_reg:
        push    ax
        call    print_hex
        mov     al, '='
        call    print_ch
        pop     ax
        call    acc_read
        push    ax
        call    print_hex
        mov     al, ' '
        call    print_ch
        pop     ax
        ret
print_str:
        mov     ah, 09h
        int     21h
        ret
print_ch:
        mov     dl, al
        mov     ah, 02h
        int     21h
        ret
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

flag_tbl:
        db 2, 'RA', 01h
        db 4, 'PIPE', 02h
        db 2, 'R4', 04h
        db 3, 'BR4', 08h
        db 1, '?', 10h
        db 0
flags   db 0
tok_len db 0
tok_buf db 0, 0, 0, 0, 0, 0, 0, 0
cur05   db 0
cur18   db 0
cur19   db 0
cur1a   db 0
msg_bad db 'ACCTUNE: Unknown flag.', 0Dh, 0Ah, '$'
msg_help db 'Usage: ACCTUNE [/RA] [/PIPE] [/R4] [/BR4] [/?]', 0Dh, 0Ah, '$'
msg_status db 'ACC registers: $'
msg_ra  db 'RA=$'
msg_pipe db ' PIPE=$'
msg_refresh db ' Refresh=/$'
msg_br  db ' Burst=$'
msg_on  db 'ON$'
msg_off db 'OFF$'
msg_2   db '2$'
msg_4   db '4$'
msg_8   db '8$'
msg_16  db '16$'
msg_nl db 0Dh, 0Ah, '$'
