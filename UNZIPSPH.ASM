; =============================================================================
; UNZIP_SPH.ASM - Native .SPH ZIP / Deflate (RFC 1951) extractor for SpheraOS/32
; Written in FASM syntax (builds with host FASM + mksph.py)
; Build:
;   run fasm.spg UNZIPSPH.ASM UNZIP.SPH   (no mksph.py needed!)
; Usage in SpheraOS console:
;   unzip <archive.zip>                   - extract into current directory
;   unzip -l <archive.zip>                - list archive contents
;   unzip <archive.zip> -d <dir>          - extract into directory <dir>
;   unzip -d <dir> <archive.zip>          - extract into directory <dir>
; =============================================================================

        format  binary
        use32
        org     01000000h

_start:
        dd      31504853h               ; 'SHP1'
        dw      1                       ; version
        dw      32                      ; hdr_size
        dd      32                      ; entry_off
        dd      01000000h               ; load_addr
        dd      _img_end - _start       ; img_size
        dd      _mem_end - _start       ; mem_size
        dd      1                       ; flags
        dd      0                       ; chksum (auto-filled by FASM below)

API_EXIT        equ 0
API_PUTC        equ 1
API_PRINT       equ 2
API_READFILE    equ 15
API_WRITEFILE   equ 16
API_ARGC        equ 18
API_ARGV        equ 19

ZIP_MAX         equ 100000h             ; 1 MB input archive buffer
OUT_MAX         equ 100000h             ; 1 MB decompressed file buffer

; =============================================================================
; Entry Point
; =============================================================================
start:
        ; Zero small BSS vars first
        mov     edi, bss_start
        mov     ecx, bss_small_end - bss_start
        xor     eax, eax
        rep     stosb

        ; Parse argc / argv via int 60h
        mov     eax, API_ARGC
        int     60h
        cmp     eax, 2
        jb      .usage
        mov     ecx, eax                ; argc
        mov     ebx, 1                  ; i = 1

.arg_loop:
        push    ebx
        push    ecx
        mov     eax, API_ARGV
        int     60h
        test    eax, eax
        jz      .arg_next
        mov     esi, eax

        ; -l / -L
        cmp     byte [esi], '-'
        jne     .arg_not_flag
        mov     al, [esi + 1]
        or      al, 20h
        cmp     al, 'l'
        jne     .chk_d
        cmp     byte [esi + 2], 0
        jne     .usage_pop
        mov     byte [list_only], 1
        jmp     .arg_next

.chk_d:
        cmp     al, 'd'
        jne     .usage_pop
        cmp     byte [esi + 2], 0
        jne     .usage_pop
        pop     ecx
        pop     ebx
        inc     ebx
        cmp     ebx, ecx
        jae     .usage
        push    ebx
        push    ecx
        mov     eax, API_ARGV
        int     60h
        test    eax, eax
        jz      .arg_next
        mov     esi, eax
        mov     edi, out_dir
        mov     ecx, 63
.cp_d:
        lodsb
        test    al, al
        jz      .cp_d_done
        stosb
        loop    .cp_d
.cp_d_done:
        mov     byte [edi], 0
.trim_d:
        cmp     edi, out_dir + 1
        jbe     .arg_next
        cmp     byte [edi - 1], '/'
        jne     .arg_next
        dec     edi
        mov     byte [edi], 0
        jmp     .trim_d

.arg_not_flag:
        cmp     byte [zip_name], 0
        jne     .arg_next
        mov     edi, zip_name
        mov     ecx, 63
.cp_z:
        lodsb
        test    al, al
        jz      .cp_z_done
        stosb
        loop    .cp_z
.cp_z_done:
        mov     byte [edi], 0

.arg_next:
        pop     ecx
        pop     ebx
        inc     ebx
        cmp     ebx, ecx
        jb      .arg_loop

        cmp     byte [zip_name], 0
        je      .usage

        ; Load archive via API_READFILE
        mov     ebx, zip_name
        mov     ecx, ZIP_BUF
        mov     edx, ZIP_MAX - 1
        mov     eax, API_READFILE
        int     60h
        cmp     eax, -1
        je      .err_open
        cmp     eax, 22
        jl      .err_zip
        mov     [zip_size], eax

        ; Find EOCD signature (0x06054B50) scanning backward
        mov     esi, ZIP_BUF
        add     esi, eax
        sub     esi, 22
.find_eocd:
        cmp     esi, ZIP_BUF
        jb      .err_zip
        cmp     dword [esi], 06054B50h
        je      .got_eocd
        dec     esi
        jmp     .find_eocd

.got_eocd:
        movzx   eax, word [esi + 10]    ; total entries
        mov     [entry_count], eax
        mov     eax, [esi + 16]         ; central directory offset
        cmp     eax, [zip_size]
        jae     .err_zip
        add     eax, ZIP_BUF
        mov     [cd_ptr], eax

        mov     esi, str_archive
        call    puts
        mov     esi, zip_name
        call    puts
        mov     al, 10
        call    putc

        mov     ecx, [entry_count]
        test    ecx, ecx
        jz      .done_all

.entry_loop:
        push    ecx
        mov     esi, [cd_ptr]
        mov     eax, ZIP_BUF
        add     eax, [zip_size]
        sub     eax, 46
        cmp     esi, eax
        ja      .err_zip_pop
        cmp     dword [esi], 02014B50h  ; Central Directory header
        jne     .err_zip_pop

        movzx   eax, word [esi + 10]    ; compression method
        mov     [cur_method], eax
        mov     eax, [esi + 20]         ; compressed size
        mov     [cur_csize], eax
        mov     eax, [esi + 24]         ; uncompressed size
        mov     [cur_usize], eax
        mov     eax, [esi + 42]         ; local header offset
        mov     [cur_lfh], eax

        movzx   ebx, word [esi + 28]    ; fn_len
        movzx   edx, word [esi + 30]    ; extra_len
        movzx   ebp, word [esi + 32]    ; comment_len

        ; Advance cd_ptr to next entry
        lea     eax, [esi + 46]
        add     eax, ebx
        add     eax, edx
        add     eax, ebp
        mov     [cd_ptr], eax

        ; Copy filename (up to 127 chars)
        add     esi, 46
        mov     edi, entry_name
        mov     ecx, ebx
        cmp     ecx, 127
        jbe     .fn_len_ok
        mov     ecx, 127
.fn_len_ok:
        push    ecx
        rep     movsb
        mov     byte [edi], 0
        pop     ecx

        ; Skip directory entries (ending with '/')
        test    ecx, ecx
        jz      .next_entry
        cmp     byte [edi - 1], '/'
        je      .next_entry

        ; If list_only, print size and name
        cmp     byte [list_only], 0
        je      .do_extract

        mov     eax, [cur_usize]
        call    print_uint
        mov     esi, str_bytes_sep
        call    puts
        mov     esi, entry_name
        call    puts
        mov     al, 10
        call    putc
        jmp     .next_entry

.do_extract:
        cmp     dword [cur_usize], OUT_MAX
        ja      .skip_too_big

        ; Locate Local File Header
        mov     esi, [cur_lfh]
        add     esi, ZIP_BUF
        cmp     dword [esi], 04034B50h
        jne     .err_zip_pop

        movzx   eax, word [esi + 26]    ; lfh fn_len
        movzx   ebx, word [esi + 28]    ; lfh extra_len
        lea     esi, [esi + 30]
        add     esi, eax
        add     esi, ebx                ; ESI = compressed stream start

        mov     eax, [cur_method]
        test    eax, eax
        jz      .method_stored
        cmp     eax, 8
        je      .method_deflate

        ; Unsupported compression method
        mov     esi, str_skip_meth
        call    puts
        mov     esi, entry_name
        call    puts
        mov     al, 10
        call    putc
        jmp     .next_entry

.method_stored:
        mov     edi, OUT_BUF
        mov     ecx, [cur_usize]
        rep     movsb
        jmp     .write_file

.method_deflate:
        mov     edi, OUT_BUF
        call    inflate
        jc      .err_inflate

.write_file:
        ; Strip leading '/' from entry_name
        mov     esi, entry_name
        cmp     byte [esi], '/'
        jne     .wf_got_src
        inc     esi
.wf_got_src:
        ; Build out_path = out_dir + '/' + entry_name (if -d given)
        cmp     byte [out_dir], 0
        jne     .wf_build_dir
        mov     ebx, esi
        jmp     .try_write
.wf_build_dir:
        push    esi
        mov     edi, out_path
        mov     esi, out_dir
.wf_cp_dir:
        lodsb
        test    al, al
        jz      .wf_dir_done
        stosb
        jmp     .wf_cp_dir
.wf_dir_done:
        cmp     edi, out_path
        je      .wf_no_slash
        cmp     byte [edi - 1], '/'
        je      .wf_no_slash
        mov     al, '/'
        stosb
.wf_no_slash:
        pop     esi
.wf_cp_name:
        lodsb
        stosb
        test    al, al
        jnz     .wf_cp_name
        mov     ebx, out_path

.try_write:
        mov     ecx, OUT_BUF
        mov     edx, [cur_usize]
        mov     eax, API_WRITEFILE
        int     60h
        cmp     eax, -1
        jne     .write_ok

        ; Fallback: try basename (inside out_dir if -d given)
        mov     esi, entry_name
        mov     edi, entry_name
.find_slash:
        lodsb
        test    al, al
        jz      .try_base
        cmp     al, '/'
        jne     .find_slash
        mov     edi, esi
        jmp     .find_slash
.try_base:
        cmp     byte [out_dir], 0
        jne     .wf_base_dir
        cmp     edi, entry_name
        je      .write_fail
        mov     ebx, edi
        jmp     .wf_base_go
.wf_base_dir:
        push    edi
        mov     edi, out_path
        mov     esi, out_dir
.wfb_cp_d:
        lodsb
        test    al, al
        jz      .wfb_d_done
        stosb
        jmp     .wfb_cp_d
.wfb_d_done:
        cmp     edi, out_path
        je      .wfb_no_sl
        cmp     byte [edi - 1], '/'
        je      .wfb_no_sl
        mov     al, '/'
        stosb
.wfb_no_sl:
        pop     esi
.wfb_cp_b:
        lodsb
        stosb
        test    al, al
        jnz     .wfb_cp_b
        mov     ebx, out_path
.wf_base_go:
        mov     ecx, OUT_BUF
        mov     edx, [cur_usize]
        mov     eax, API_WRITEFILE
        int     60h
        cmp     eax, -1
        je      .write_fail

.write_ok:
        inc     dword [extracted_cnt]
        mov     esi, str_ok
        call    puts
        mov     esi, ebx
        call    puts
        mov     esi, str_lparen
        call    puts
        mov     eax, [cur_usize]
        call    print_uint
        mov     esi, str_rparen
        call    puts
        jmp     .next_entry

.write_fail:
        mov     esi, str_werr
        call    puts
        mov     esi, entry_name
        call    puts
        mov     al, 10
        call    putc
        jmp     .next_entry

.skip_too_big:
        mov     esi, str_big
        call    puts
        mov     esi, entry_name
        call    puts
        mov     al, 10
        call    putc
        jmp     .next_entry

.err_inflate:
        mov     esi, str_ierr
        call    puts
        mov     esi, entry_name
        call    puts
        mov     al, 10
        call    putc

.next_entry:
        pop     ecx
        dec     ecx
        jnz     .entry_loop

.done_all:
        cmp     byte [list_only], 0
        jne     .exit_ok
        mov     esi, str_done
        call    puts
        mov     eax, [extracted_cnt]
        call    print_uint
        mov     esi, str_files
        call    puts
.exit_ok:
        mov     eax, API_EXIT
        xor     ebx, ebx
        int     60h
        jmp     .exit_ok

.usage_pop:
        pop     ecx
        pop     ebx
        jmp     .usage

.usage:
        mov     esi, str_usage
        call    puts
        jmp     .exit_ok

.err_open:
        mov     esi, str_oerr
        call    puts
        jmp     .exit_ok

.err_zip_pop:
        pop     ecx
.err_zip:
        mov     esi, str_zerr
        call    puts
        jmp     .exit_ok

; =============================================================================
; RFC 1951 Deflate Decompressor
; Input:  ESI = compressed data, EDI = output buffer
; Output: CF=0 on success, CF=1 on error
; =============================================================================
inflate:
        mov     [in_ptr], esi
        mov     [out_ptr], edi
        mov     dword [bit_buf], 0
        mov     dword [bit_cnt], 0

.block_loop:
        mov     ecx, 1
        call    get_bits
        mov     [bfinal], eax

        mov     ecx, 2
        call    get_bits
        test    eax, eax
        jz      .stored_block
        cmp     eax, 1
        je      .fixed_block
        cmp     eax, 2
        je      .dynamic_block
        stc
        ret

; --- BTYPE = 00: Uncompressed block ---
.stored_block:
        mov     dword [bit_cnt], 0
        mov     dword [bit_buf], 0
        mov     esi, [in_ptr]
        movzx   ecx, word [esi]         ; LEN
        movzx   edx, word [esi+2]       ; NLEN
        add     esi, 4
        mov     eax, ecx
        xor     eax, 0FFFFh
        cmp     eax, edx
        jne     .inf_fail
        mov     edi, [out_ptr]
        rep     movsb
        mov     [in_ptr], esi
        mov     [out_ptr], edi
        jmp     .block_done

; --- BTYPE = 01: Fixed Huffman ---
.fixed_block:
        mov     edi, lit_lens
        xor     ecx, ecx
.fx1:   mov     byte [edi+ecx], 8
        inc     ecx
        cmp     ecx, 144
        jb      .fx1
.fx2:   mov     byte [edi+ecx], 9
        inc     ecx
        cmp     ecx, 256
        jb      .fx2
.fx3:   mov     byte [edi+ecx], 7
        inc     ecx
        cmp     ecx, 280
        jb      .fx3
.fx4:   mov     byte [edi+ecx], 8
        inc     ecx
        cmp     ecx, 288
        jb      .fx4

        mov     edi, dist_lens
        xor     ecx, ecx
.fx5:   mov     byte [edi+ecx], 5
        inc     ecx
        cmp     ecx, 32
        jb      .fx5

        mov     esi, lit_lens
        mov     ecx, 288
        mov     edi, lit_tree
        call    build_tree

        mov     esi, dist_lens
        mov     ecx, 32
        mov     edi, dist_tree
        call    build_tree
        jmp     .decode_lz77

; --- BTYPE = 10: Dynamic Huffman ---
.dynamic_block:
        mov     ecx, 5
        call    get_bits
        add     eax, 257
        mov     [hlit], eax

        mov     ecx, 5
        call    get_bits
        inc     eax
        mov     [hdist], eax

        mov     ecx, 4
        call    get_bits
        add     eax, 4
        mov     [hclen], eax

        ; Clear cl_lens[0..18]
        mov     edi, cl_lens
        mov     ecx, 19
        xor     eax, eax
        rep     stosb

        xor     ebx, ebx
.rd_cl:
        cmp     ebx, [hclen]
        jae     .cl_done
        mov     ecx, 3
        call    get_bits
        movzx   edx, byte [cl_order + ebx]
        mov     [cl_lens + edx], al
        inc     ebx
        jmp     .rd_cl
.cl_done:
        mov     esi, cl_lens
        mov     ecx, 19
        mov     edi, cl_tree
        call    build_tree

        ; Decode HLIT + HDIST lengths into lit_lens (dist_lens follows right after? No, separate buffer!)
        mov     eax, [hlit]
        add     eax, [hdist]
        mov     [total_lens], eax
        xor     ebx, ebx                ; index in tmp_lens

.dec_lens:
        cmp     ebx, [total_lens]
        jae     .lens_done
        mov     esi, cl_tree
        call    decode_sym
        jc      .inf_fail
        cmp     eax, 16
        jb      .len_lit
        je      .len_16
        cmp     eax, 17
        je      .len_17

        ; 18: repeat 0 for 11 + 7 bits
        mov     ecx, 7
        call    get_bits
        add     eax, 11
        xor     edx, edx
        jmp     .len_rep

.len_17:
        mov     ecx, 3
        call    get_bits
        add     eax, 3
        xor     edx, edx
        jmp     .len_rep

.len_16:
        test    ebx, ebx
        jz      .inf_fail
        movzx   edx, byte [tmp_lens + ebx - 1]
        mov     ecx, 2
        call    get_bits
        add     eax, 3

.len_rep:
        mov     ecx, eax
.rep_lp:
        cmp     ebx, [total_lens]
        jae     .dec_lens
        mov     [tmp_lens + ebx], dl
        inc     ebx
        loop    .rep_lp
        jmp     .dec_lens

.len_lit:
        mov     [tmp_lens + ebx], al
        inc     ebx
        jmp     .dec_lens

.lens_done:
        ; Copy tmp_lens[0..hlit-1] -> lit_lens, rest -> dist_lens
        mov     esi, tmp_lens
        mov     edi, lit_lens
        mov     ecx, [hlit]
        rep     movsb

        mov     edi, dist_lens
        mov     ecx, [hdist]
        rep     movsb

        mov     esi, lit_lens
        mov     ecx, [hlit]
        mov     edi, lit_tree
        call    build_tree

        mov     esi, dist_lens
        mov     ecx, [hdist]
        mov     edi, dist_tree
        call    build_tree

; --- LZ77 + Huffman Loop ---
.decode_lz77:
        mov     esi, lit_tree
        call    decode_sym
        jc      .inf_fail
        cmp     eax, 256
        jb      .emit_lit
        je      .block_done

        ; Length symbol 257..285
        sub     eax, 257
        cmp     eax, 29
        jae     .inf_fail
        mov     ebx, eax
        movzx   ecx, byte [len_extra + ebx]
        call    get_bits
        movzx   edx, word [len_base + ebx*2]
        add     edx, eax
        push    edx                     ; save match length

        mov     esi, dist_tree
        call    decode_sym
        jc      .inf_fail_pop
        cmp     eax, 30
        jae     .inf_fail_pop
        mov     ebx, eax
        movzx   ecx, byte [dist_extra + ebx]
        call    get_bits
        add     eax, [dist_base + ebx*4] ; distance

        pop     ecx                     ; match length
        mov     edi, [out_ptr]
        mov     esi, edi
        sub     esi, eax
        cmp     esi, OUT_BUF
        jb      .inf_fail
        rep     movsb
        mov     [out_ptr], edi
        jmp     .decode_lz77

.emit_lit:
        mov     edi, [out_ptr]
        stosb
        mov     [out_ptr], edi
        jmp     .decode_lz77

.block_done:
        cmp     dword [bfinal], 0
        je      .block_loop
        clc
        ret

.inf_fail_pop:
        pop     edx
.inf_fail:
        stc
        ret

; =============================================================================
; Bit Reader (LSB-first)
; Input: ECX = number of bits (0..16)
; Output: EAX = value
; =============================================================================
get_bits:
        test    ecx, ecx
        jz      .zero
        push    ebx edx esi
        mov     eax, [bit_buf]
        mov     ebx, [bit_cnt]
        mov     edx, [in_ptr]
.fill:
        cmp     ebx, ecx
        jae     .have
        movzx   esi, byte [edx]
        inc     edx
        push    ecx
        mov     ecx, ebx
        shl     esi, cl
        pop     ecx
        or      eax, esi
        add     ebx, 8
        jmp     .fill
.have:
        mov     [in_ptr], edx
        mov     esi, 1
        shl     esi, cl
        dec     esi
        and     esi, eax
        shr     eax, cl
        sub     ebx, ecx
        mov     [bit_buf], eax
        mov     [bit_cnt], ebx
        mov     eax, esi
        pop     esi edx ebx
        ret
.zero:
        xor     eax, eax
        ret

; =============================================================================
; Canonical Huffman Tree Builder
; Tree layout (at EDI):
;   +0..63   : count[0..15]      (dd * 16)
;   +64..127 : first_code[0..15] (dd * 16)
;   +128..191: first_sym[0..15]  (dd * 16)
;   +192..   : symbols[0..287]   (dw * 288)
; Input: ESI = lengths array (byte), ECX = num_syms, EDI = tree buffer
; =============================================================================
build_tree:
        pushad
        ; Zero header (192 bytes) + bl_count/next_code
        push    edi ecx esi
        mov     ecx, 48
        xor     eax, eax
        rep     stosd
        pop     esi ecx edi

        ; Count bit lengths in tree.count[1..15]
        xor     ebx, ebx
.cnt_lp:
        cmp     ebx, ecx
        jae     .cnt_done
        movzx   eax, byte [esi + ebx]
        test    eax, eax
        jz      .cnt_next
        inc     dword [edi + eax*4]
.cnt_next:
        inc     ebx
        jmp     .cnt_lp
.cnt_done:

        ; Compute first_code[1..15] and first_sym[1..15]
        xor     eax, eax                ; code = 0
        xor     edx, edx                ; sym_idx = 0
        mov     ebx, 1
.fc_lp:
        add     eax, [edi + (ebx-1)*4]
        shl     eax, 1
        mov     [edi + 64 + ebx*4], eax
        mov     [edi + 128 + ebx*4], edx
        mov     [next_code + ebx*4], eax
        add     edx, [edi + ebx*4]
        inc     ebx
        cmp     ebx, 15
        jbe     .fc_lp

        ; Assign symbols
        ; Keep running offset in sym_off[1..15] (reuse first_sym copy in tmp_off)
        push    esi ecx
        lea     esi, [edi + 128]
        mov     edi, tmp_off
        mov     ecx, 16
        rep     movsd
        pop     ecx esi
        ; Restore EDI = tree base from stack? Easier: save tree base in ebp
        mov     ebp, [esp]              ; EDI pushed by pushad is at [esp]
        xor     ebx, ebx
.sym_lp:
        cmp     ebx, ecx
        jae     .sym_done
        movzx   eax, byte [esi + ebx]
        test    eax, eax
        jz      .sym_next
        mov     edx, [tmp_off + eax*4]
        inc     dword [tmp_off + eax*4]
        mov     [ebp + 192 + edx*2], bx
.sym_next:
        inc     ebx
        jmp     .sym_lp
.sym_done:
        popad
        ret

; =============================================================================
; Decode 1 Canonical Huffman Symbol
; Input: ESI = tree base
; Output: EAX = symbol, CF=0 (or CF=1 on error)
; =============================================================================
decode_sym:
        push    ebx ecx edx
        xor     eax, eax                ; code = 0
        mov     ebx, 1                  ; len = 1..15
.lp:
        push    eax
        mov     ecx, 1
        call    get_bits
        mov     edx, eax
        pop     eax
        shl     eax, 1
        or      eax, edx

        mov     edx, eax
        sub     edx, [esi + 64 + ebx*4] ; code - first_code[len]
        cmp     edx, [esi + ebx*4]      ; < count[len]?
        jb      .found
        inc     ebx
        cmp     ebx, 15
        jbe     .lp
        stc
        pop     edx ecx ebx
        ret
.found:
        add     edx, [esi + 128 + ebx*4]
        movzx   eax, word [esi + 192 + edx*2]
        clc
        pop     edx ecx ebx
        ret

; =============================================================================
; Console Helpers
; =============================================================================
puts:
        pushad
        mov     ebx, esi
        mov     eax, API_PRINT
        int     60h
        popad
        ret

putc:
        pushad
        cmp     al, 10
        jne     .send
        push    eax
        mov     eax, API_PUTC
        mov     ebx, 13
        int     60h
        pop     eax
.send:
        movzx   ebx, al
        mov     eax, API_PUTC
        int     60h
        popad
        ret

print_uint:
        pushad
        mov     edi, num_buf + 11
        mov     byte [edi], 0
        mov     ecx, 10
.div_lp:
        xor     edx, edx
        div     ecx
        add     dl, '0'
        dec     edi
        mov     [edi], dl
        test    eax, eax
        jnz     .div_lp
        mov     esi, edi
        call    puts
        popad
        ret

; =============================================================================
; Data & Tables (RFC 1951)
; =============================================================================
str_usage       db 'usage: unzip [-l] [-d <dir>] <archive.zip>', 10, 0
str_archive     db 'Archive: ', 0
str_bytes_sep   db ' bytes  ', 0
str_ok          db '  extract: ', 0
str_lparen      db ' (', 0
str_rparen      db ' bytes)', 10, 0
str_done        db 'Done: ', 0
str_files       db ' file(s) extracted.', 10, 0
str_oerr        db 'error: cannot open archive.', 10, 0
str_zerr        db 'error: invalid ZIP archive.', 10, 0
str_ierr        db '  error: deflate failed: ', 0
str_werr        db '  error: write failed: ', 0
str_big         db '  skip (>1MB): ', 0
str_skip_meth   db '  skip (unsupported method): ', 0

cl_order        db 16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15

len_base        dw 3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31
                dw 35,43,51,59,67,83,99,115,131,163,195,227,258
len_extra       db 0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2
                db 3,3,3,3,4,4,4,4,5,5,5,5,0

dist_base       dd 1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193
                dd 257,385,513,769,1025,1537,2049,3073,4097,6145
                dd 8193,12289,16385,24577
dist_extra      db 0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6
                db 7,7,8,8,9,9,10,10,11,11,12,12,13,13

; =============================================================================
; BSS (zeroed at startup)
; =============================================================================
_img_end:
bss_start:
spg_ctx         dd ?
saved_esp       dd ?
list_only       db ?
zip_name        rb 64
out_dir         rb 64
out_path        rb 192
entry_name      rb 128
num_buf         rb 12

zip_size        dd ?
entry_count     dd ?
cd_ptr          dd ?
extracted_cnt   dd ?
cur_method      dd ?
cur_csize       dd ?
cur_usize       dd ?
cur_lfh         dd ?

in_ptr          dd ?
out_ptr         dd ?
bit_buf         dd ?
bit_cnt         dd ?
bfinal          dd ?
hlit            dd ?
hdist           dd ?
hclen           dd ?
total_lens      dd ?

next_code       rd 16
tmp_off         rd 16
cl_lens         rb 19
tmp_lens        rb 320
lit_lens        rb 288
dist_lens       rb 32

cl_tree         rb 192 + 19*2
dist_tree       rb 192 + 32*2
lit_tree        rb 192 + 288*2
bss_small_end:
ZIP_BUF         rb ZIP_MAX
OUT_BUF         rb OUT_MAX
bss_end:
_mem_end:

; =============================================================================
; Auto-compute SHP1 additive checksum at compile time (replaces mksph.py!)
; =============================================================================
_csum = 0
repeat 28
        load    _b byte from _start + % - 1
        _csum = (_csum + _b) and 0FFFFFFFFh
end repeat
repeat (_img_end - _start - 32)
        load    _b byte from _start + 32 + % - 1
        _csum = (_csum + _b) and 0FFFFFFFFh
end repeat
store dword _csum at _start + 28
