; =============================================================================
; PNG2BMP.ASM - Pure FASM 1.73 port of cnvpng2bmp2.py for SpheraOS/32
; Decodes PNG (RFC 1951 DEFLATE + all 5 scanline filters) or 24/32-bit BMP,
; resizes to 1024x768, applies Floyd-Steinberg dithering to the exact 6x6x6
; RGB216 cube (r*51, g*51, b*51, slots 0..215 + 40 zeroed entries), and
; writes a standard 8-bit paletted BMP (1078 + 786432 = 787510 bytes).
;
; Assemble with FASM 1.73 (host or inside SpheraOS FASM.SPG):
;   fasm PNG2BMP.ASM PNG2BMP.SPG
; Run inside SpheraOS:
;   run PNG2BMP.SPG <input.png|input.bmp> <output.bmp>
; =============================================================================

        format  binary as 'SPG'
        use32
        org     700000h

        db      'SPG1'

SPG_PUTS        equ 0
SPG_PUTC        equ 4
SPG_GET_ARGS    equ 12

API_READFILE    equ 15
API_WRITEFILE   equ 16

OUT_W           equ 1024
OUT_H           equ 768
BMP_HDR_SIZE    equ 1078                ; 14 + 40 + 256*4
BMP_PIX_SIZE    equ (OUT_W * OUT_H)     ; 786432
BMP_TOT_SIZE    equ (BMP_HDR_SIZE + BMP_PIX_SIZE)

; Buffers inside SpheraOS free 64 MiB window (0x04000000..0x07FFFFFF)
IN_BUF          equ 04000000h           ; up to 16 MiB input file
IN_MAX          equ 01000000h
ZLIB_BUF        equ 05000000h           ; concatenated PNG IDAT payload
RAW_BUF         equ 06000000h           ; inflated scanlines (with filter byte)
RAW_MAX         equ 00C00000h           ; 12 MiB
RGB_BUF         equ 06C00000h           ; decoded 24-bit RGB source image
RSZ_BUF         equ 07800000h           ; resized 1024x768x3 RGB (2,359,296 B)
ERR_BUF         equ 07B00000h           ; Floyd-Steinberg int16 error rows
BMP_BUF         equ 07C00000h           ; final 8-bit BMP (787,510 B)

; =============================================================================
; Entry Point
; =============================================================================
start:
        pushad
        mov     ebx, esi
        mov     edx, esp

        ; Zero BSS
        mov     edi, bss_start
        mov     ecx, bss_end - bss_start
        xor     eax, eax
        rep     stosb

        mov     [spg_ctx], ebx
        mov     [saved_esp], edx

        ; Parse CLI args: <in_file> <out_file>
        mov     eax, [spg_ctx]
        call    dword [eax + SPG_GET_ARGS]
        mov     esi, eax
        call    skip_ws
        cmp     byte [esi], 0
        je      usage_err
        mov     edi, in_name
        call    copy_token
        call    skip_ws
        cmp     byte [esi], 0
        je      usage_err
        mov     edi, out_name
        call    copy_token

        mov     esi, msg_load
        call    puts
        mov     esi, in_name
        call    puts
        mov     al, 10
        call    putc

        ; Read input file via API_READFILE
        mov     eax, API_READFILE
        mov     ebx, in_name
        mov     ecx, IN_BUF
        mov     edx, IN_MAX
        int     60h
        test    eax, eax
        jle     err_read
        mov     [in_len], eax

        ; Detect PNG (89 50 4E 47 0D 0A 1A 0A) or BMP ('BM')
        mov     eax, [IN_BUF]
        cmp     eax, 474E5089h
        je      do_png
        cmp     word [IN_BUF], 'BM'
        je      do_bmp
        mov     esi, msg_badfmt
        call    puts
        jmp     done_err

; =============================================================================
; PNG Path: parse chunks -> concatenate IDAT -> inflate -> unfilter -> RGB_BUF
; =============================================================================
do_png:
        cmp     dword [in_len], 33
        jl      err_corrupt
        mov     eax, [IN_BUF + 4]
        cmp     eax, 0A1A0A0Dh
        jne     err_corrupt

        mov     esi, IN_BUF + 8
        mov     ebx, IN_BUF
        add     ebx, [in_len]
        xor     eax, eax
        mov     [zlib_len], eax

.next_chunk:
        lea     eax, [esi + 12]
        cmp     eax, ebx
        ja      .chunks_done
        call    read_be32               ; EAX = chunk length
        mov     ecx, eax
        mov     edx, [esi + 4]          ; chunk type (LE bytes)
        add     esi, 8                  ; ESI -> chunk data

        cmp     edx, 'IHDR'
        je      .chunk_ihdr
        cmp     edx, 'IDAT'
        je      .chunk_idat
        cmp     edx, 'IEND'
        je      .chunks_done
        jmp     .skip_chunk

.chunk_ihdr:
        push    esi
        call    read_be32
        mov     [src_w], eax
        add     esi, 4
        call    read_be32
        mov     [src_h], eax
        movzx   eax, byte [esi + 4]     ; bit depth
        mov     [png_bdepth], eax
        movzx   eax, byte [esi + 5]     ; color type (0,2,4,6)
        mov     [png_ctype], eax
        pop     esi
        cmp     dword [png_bdepth], 8
        jne     err_unsupp
        jmp     .skip_chunk

.chunk_idat:
        push    esi
        push    ecx
        mov     edi, ZLIB_BUF
        add     edi, [zlib_len]
        add     [zlib_len], ecx
        rep     movsb
        pop     ecx
        pop     esi

.skip_chunk:
        add     esi, ecx
        add     esi, 4                  ; skip CRC32
        jmp     .next_chunk

.chunks_done:
        cmp     dword [src_w], 0
        je      err_corrupt
        cmp     dword [src_h], 0
        je      err_corrupt
        cmp     dword [zlib_len], 6
        jl      err_corrupt

        ; Determine bytes per pixel from color type
        mov     eax, [png_ctype]
        cmp     eax, 2
        je      .bpp3
        cmp     eax, 6
        je      .bpp4
        cmp     eax, 0
        je      .bpp1
        cmp     eax, 4
        je      .bpp2
        jmp     err_unsupp
.bpp1:  mov     dword [png_bpp], 1
        jmp     .bpp_ok
.bpp2:  mov     dword [png_bpp], 2
        jmp     .bpp_ok
.bpp3:  mov     dword [png_bpp], 3
        jmp     .bpp_ok
.bpp4:  mov     dword [png_bpp], 4
.bpp_ok:
        mov     eax, [src_w]
        imul    eax, [png_bpp]
        mov     [png_stride], eax

        ; Skip 2-byte zlib header (+ optional 4-byte FDICT if flag bit 5 set)
        mov     esi, ZLIB_BUF
        mov     ecx, [zlib_len]
        movzx   eax, byte [esi + 1]
        add     esi, 2
        sub     ecx, 2
        test    al, 20h
        jz      .no_dict
        add     esi, 4
        sub     ecx, 4
.no_dict:
        sub     ecx, 4                  ; drop trailing 4-byte Adler-32
        mov     edi, RAW_BUF
        mov     dword [bit_buf], 0
        mov     dword [bit_cnt], 0
        call    inflate
        test    eax, eax
        jnz     err_inflate

        ; Reverse PNG scanline filters (0=None,1=Sub,2=Up,3=Avg,4=Paeth) -> RGB_BUF
        call    png_unfilter_to_rgb
        jmp     stage_resize

; =============================================================================
; BMP Path: 24-bit / 32-bit uncompressed BMP -> RGB_BUF
; =============================================================================
do_bmp:
        mov     eax, [IN_BUF + 10]      ; bfOffBits
        mov     [bmp_off], eax
        mov     eax, [IN_BUF + 18]      ; biWidth
        mov     [src_w], eax
        mov     eax, [IN_BUF + 22]      ; biHeight (signed)
        mov     dword [bmp_flip], 1
        test    eax, eax
        jns     .h_pos
        neg     eax
        mov     dword [bmp_flip], 0
.h_pos: mov     [src_h], eax
        movzx   eax, word [IN_BUF + 28] ; biBitCount
        cmp     eax, 24
        je      .b24
        cmp     eax, 32
        je      .b32
        jmp     err_unsupp
.b24:   mov     dword [png_bpp], 3
        jmp     .bok
.b32:   mov     dword [png_bpp], 4
.bok:
        mov     eax, [src_w]
        imul    eax, [png_bpp]
        add     eax, 3
        and     eax, not 3              ; 4-byte row align
        mov     [png_stride], eax

        xor     ebp, ebp                ; y = 0..src_h-1
.bmp_row:
        cmp     ebp, [src_h]
        jge     stage_resize
        mov     eax, ebp
        cmp     dword [bmp_flip], 0
        je      .no_flip
        mov     eax, [src_h]
        dec     eax
        sub     eax, ebp
.no_flip:
        imul    eax, [png_stride]
        add     eax, IN_BUF
        add     eax, [bmp_off]
        mov     esi, eax                ; source row

        mov     eax, ebp
        imul    eax, [src_w]
        lea     edi, [eax + eax*2 + RGB_BUF]
        xor     ecx, ecx
.bmp_col:
        cmp     ecx, [src_w]
        jge     .bmp_next
        mov     al, [esi + 2]           ; R
        mov     ah, [esi + 1]           ; G
        mov     bl, [esi + 0]           ; B
        mov     [edi + 0], al
        mov     [edi + 1], ah
        mov     [edi + 2], bl
        add     esi, [png_bpp]
        add     edi, 3
        inc     ecx
        jmp     .bmp_col
.bmp_next:
        inc     ebp
        jmp     .bmp_row

; =============================================================================
; Stage 2: Resize RGB_BUF (src_w x src_h) -> RSZ_BUF (1024 x 768)
; Uses fixed-point 16.16 nearest sampling for speed & tiny code size
; =============================================================================
stage_resize:
        mov     esi, msg_resize
        call    puts

        xor     ebp, ebp                ; dy = 0..767
.ry_loop:
        cmp     ebp, OUT_H
        jge     stage_dither
        ; sy = (dy * src_h) / 768
        mov     eax, ebp
        mul     dword [src_h]
        mov     ecx, OUT_H
        div     ecx
        imul    eax, [src_w]
        lea     ebx, [eax + eax*2 + RGB_BUF] ; src row ptr

        mov     eax, ebp
        imul    eax, OUT_W * 3
        lea     edi, [eax + RSZ_BUF]    ; dst row ptr

        xor     esi, esi                ; dx = 0..1023
.rx_loop:
        cmp     esi, OUT_W
        jge     .ry_next
        mov     eax, esi
        mul     dword [src_w]
        shr     eax, 10                 ; / 1024
        lea     eax, [eax + eax*2]
        add     eax, ebx
        mov     cl, [eax + 0]
        mov     [edi + 0], cl
        mov     cl, [eax + 1]
        mov     [edi + 1], cl
        mov     cl, [eax + 2]
        mov     [edi + 2], cl
        add     edi, 3
        inc     esi
        jmp     .rx_loop
.ry_next:
        inc     ebp
        jmp     .ry_loop

; =============================================================================
; Stage 3: Floyd-Steinberg Dithering to 6x6x6 RGB216 Cube + 8-bit BMP Writer
; Matches cnvpng2bmp2.py exactly: palette[i] = (r*51, g*51, b*51), 40 zeros
; =============================================================================
stage_dither:
        mov     esi, msg_dither
        call    puts

        ; Write BMP Header (14B file hdr + 40B info hdr + 1024B BGRA palette)
        mov     edi, BMP_BUF
        mov     ecx, BMP_HDR_SIZE
        xor     eax, eax
        rep     stosb

        mov     word [BMP_BUF + 0], 'BM'
        mov     dword [BMP_BUF + 2], BMP_TOT_SIZE
        mov     dword [BMP_BUF + 10], BMP_HDR_SIZE
        mov     dword [BMP_BUF + 14], 40
        mov     dword [BMP_BUF + 18], OUT_W
        mov     dword [BMP_BUF + 22], OUT_H
        mov     word [BMP_BUF + 26], 1
        mov     word [BMP_BUF + 28], 8
        mov     dword [BMP_BUF + 34], BMP_PIX_SIZE
        mov     dword [BMP_BUF + 46], 256
        mov     dword [BMP_BUF + 50], 216

        ; Fill 6x6x6 palette (BGRA order in BMP)
        mov     edi, BMP_BUF + 54
        xor     ebx, ebx                ; r = 0..5
.pr:    cmp     ebx, 6
        jge     .pal_done
        xor     ecx, ecx                ; g = 0..5
.pg:    cmp     ecx, 6
        jge     .pr_next
        xor     edx, edx                ; b = 0..5
.pb:    cmp     edx, 6
        jge     .pg_next
        mov     eax, edx
        imul    eax, 51
        mov     [edi + 0], al           ; B
        mov     eax, ecx
        imul    eax, 51
        mov     [edi + 1], al           ; G
        mov     eax, ebx
        imul    eax, 51
        mov     [edi + 2], al           ; R
        mov     byte [edi + 3], 0
        add     edi, 4
        inc     edx
        jmp     .pb
.pg_next:
        inc     ecx
        jmp     .pg
.pr_next:
        inc     ebx
        jmp     .pr
.pal_done:

        ; Zero Floyd-Steinberg error buffer (2 rows x 1024 x 3 int16 = 12288 B)
        mov     edi, ERR_BUF
        mov     ecx, (OUT_W * 3 * 2 * 2) / 4
        xor     eax, eax
        rep     stosd

        ; Dither top-down y = 0..767, store bottom-up into BMP_BUF + 1078
        xor     ebp, ebp
.dy_loop:
        cmp     ebp, OUT_H
        jge     stage_save

        ; Clear next row error buffer
        mov     eax, ebp
        inc     eax
        and     eax, 1
        imul    eax, OUT_W * 6
        lea     edi, [eax + ERR_BUF]
        mov     ecx, (OUT_W * 6) / 4
        xor     eax, eax
        rep     stosd

        ; Current error row base
        mov     eax, ebp
        and     eax, 1
        imul    eax, OUT_W * 6
        lea     ebx, [eax + ERR_BUF]

        ; Next error row base
        mov     eax, ebp
        inc     eax
        and     eax, 1
        imul    eax, OUT_W * 6
        lea     edx, [eax + ERR_BUF]

        ; Src RGB row ptr
        mov     eax, ebp
        imul    eax, OUT_W * 3
        lea     esi, [eax + RSZ_BUF]

        ; Dst BMP row ptr (bottom-up: row = 767 - y)
        mov     eax, OUT_H - 1
        sub     eax, ebp
        imul    eax, OUT_W
        lea     edi, [eax + BMP_BUF + BMP_HDR_SIZE]

        mov     [cur_err], ebx
        mov     [nxt_err], edx
        xor     ecx, ecx                ; x = 0..1023
.dx_loop:
        cmp     ecx, OUT_W
        jge     .dy_next

        push    ecx
        push    esi
        push    edi
        call    dither_pixel            ; writes 8-bit index to [edi]
        pop     edi
        pop     esi
        pop     ecx

        add     esi, 3
        inc     edi
        inc     ecx
        jmp     .dx_loop
.dy_next:
        inc     ebp
        jmp     .dy_loop

; =============================================================================
; Stage 4: Save BMP_BUF -> output.bmp via API_WRITEFILE
; =============================================================================
stage_save:
        mov     esi, msg_save
        call    puts
        mov     eax, API_WRITEFILE
        mov     ebx, out_name
        mov     ecx, BMP_BUF
        mov     edx, BMP_TOT_SIZE
        int     60h
        test    eax, eax
        js      err_write
        mov     esi, msg_ok
        call    puts
        mov     esi, out_name
        call    puts
        mov     al, 10
        call    putc
        jmp     done_ok

; =============================================================================
; dither_pixel: ECX=x, ESI->src RGB, EDI->dst idx, uses [cur_err]/[nxt_err]
; Quantizes to nearest multiple of 51 (0..5), diffuses error (7/3/5/1)/16
; =============================================================================
dither_pixel:
        mov     [dp_x], ecx
        xor     ebx, ebx                ; channel 0=R, 1=G, 2=B
        mov     dword [dp_idx], 0
.ch_loop:
        movzx   eax, byte [esi + ebx]
        ; Add accumulated error from current row
        mov     edx, [cur_err]
        mov     ecx, [dp_x]
        imul    ecx, 6
        lea     ecx, [ecx + ebx*2]
        movsx   edx, word [edx + ecx]
        add     eax, edx
        ; Clamp 0..255
        test    eax, eax
        jns     .no_lo
        xor     eax, eax
.no_lo: cmp     eax, 255
        jle     .no_hi
        mov     eax, 255
.no_hi:
        push    eax                     ; old_val
        ; q = (val + 25) / 51 (0..5)
        add     eax, 25
        xor     edx, edx
        push    ecx
        mov     ecx, 51
        div     ecx
        pop     ecx
        cmp     eax, 5
        jle     .q_ok
        mov     eax, 5
.q_ok:
        push    eax                     ; q
        ; idx = idx * 6 + q
        mov     edx, [dp_idx]
        imul    edx, 6
        add     edx, eax
        mov     [dp_idx], edx
        ; new_val = q * 51
        imul    eax, 51
        pop     edx                     ; discard q
        pop     edx                     ; old_val
        sub     edx, eax                ; err = old_val - new_val

        ; Diffuse error: (x+1,y)+=7/16, (x-1,y+1)+=3/16, (x,y+1)+=5/16, (x+1,y+1)+=1/16
        mov     eax, edx
        imul    eax, 7
        sar     eax, 4
        mov     [dp_e7], eax
        mov     eax, edx
        imul    eax, 3
        sar     eax, 4
        mov     [dp_e3], eax
        mov     eax, edx
        imul    eax, 5
        sar     eax, 4
        mov     [dp_e5], eax
        sar     edx, 4
        mov     [dp_e1], edx

        mov     eax, [dp_x]
        inc     eax
        cmp     eax, OUT_W
        jge     .skip_r
        mov     edx, [cur_err]
        mov     eax, [dp_e7]
        add     [edx + ecx + 6], ax
        mov     edx, [nxt_err]
        mov     eax, [dp_e1]
        add     [edx + ecx + 6], ax
.skip_r:
        mov     edx, [nxt_err]
        mov     eax, [dp_e5]
        add     [edx + ecx], ax
        cmp     dword [dp_x], 0
        je      .skip_l
        mov     eax, [dp_e3]
        add     [edx + ecx - 6], ax
.skip_l:
        inc     ebx
        cmp     ebx, 3
        jl      .ch_loop

        mov     eax, [dp_idx]
        mov     [edi], al
        ret

; =============================================================================
; png_unfilter_to_rgb: unfilters RAW_BUF scanlines and converts to RGB_BUF
; Supports filter 0 (None), 1 (Sub), 2 (Up), 3 (Average), 4 (Paeth)
; =============================================================================
png_unfilter_to_rgb:
        mov     esi, RAW_BUF
        xor     ebp, ebp                ; y = 0..src_h-1
.uf_row:
        cmp     ebp, [src_h]
        jge     .uf_done
        movzx   eax, byte [esi]         ; filter type
        mov     [uf_ftype], eax
        inc     esi

        xor     ecx, ecx                ; i = 0..stride-1
.uf_byte:
        cmp     ecx, [png_stride]
        jge     .uf_row_done
        movzx   eax, byte [esi + ecx]   ; raw byte

        ; a = left (i >= bpp ? cur[i-bpp] : 0)
        xor     ebx, ebx
        cmp     ecx, [png_bpp]
        jl      .got_a
        mov     edx, ecx
        sub     edx, [png_bpp]
        movzx   ebx, byte [esi + edx]
.got_a:
        ; b = up (y > 0 ? prev[i] : 0)
        xor     edx, edx
        cmp     ebp, 0
        je      .got_b
        push    esi
        sub     esi, [png_stride]
        dec     esi                     ; step back over prev filter byte
        movzx   edx, byte [esi + ecx]
        pop     esi
.got_b:
        mov     [uf_a], ebx
        mov     [uf_b], edx
        mov     edi, [uf_ftype]
        cmp     edi, 0
        je      .f_done
        cmp     edi, 1
        je      .f_sub
        cmp     edi, 2
        je      .f_up
        cmp     edi, 3
        je      .f_avg
        ; Filter 4: Paeth
        xor     ebx, ebx
        cmp     ebp, 0
        je      .got_c
        cmp     ecx, [png_bpp]
        jl      .got_c
        push    esi
        sub     esi, [png_stride]
        dec     esi
        mov     edx, ecx
        sub     edx, [png_bpp]
        movzx   ebx, byte [esi + edx]
        pop     esi
.got_c:
        push    eax
        call    paeth_predictor         ; returns EAX = pred(uf_a, uf_b, EBX)
        mov     edx, eax
        pop     eax
        add     eax, edx
        jmp     .f_done
.f_sub: add     eax, [uf_a]
        jmp     .f_done
.f_up:  add     eax, [uf_b]
        jmp     .f_done
.f_avg: mov     edx, [uf_a]
        add     edx, [uf_b]
        shr     edx, 1
        add     eax, edx
.f_done:
        mov     [esi + ecx], al
        inc     ecx
        jmp     .uf_byte

.uf_row_done:
        ; Convert unfiltered row -> RGB_BUF
        mov     eax, ebp
        imul    eax, [src_w]
        lea     edi, [eax + eax*2 + RGB_BUF]
        push    esi
        xor     ecx, ecx
.cv_col:
        cmp     ecx, [src_w]
        jge     .cv_done
        mov     eax, [png_ctype]
        cmp     eax, 2
        je      .cv_rgb
        cmp     eax, 6
        je      .cv_rgba
        ; Grayscale (0) or Gray+Alpha (4)
        mov     al, [esi]
        mov     [edi + 0], al
        mov     [edi + 1], al
        mov     [edi + 2], al
        jmp     .cv_adv
.cv_rgb:
        mov     al, [esi + 0]
        mov     [edi + 0], al
        mov     al, [esi + 1]
        mov     [edi + 1], al
        mov     al, [esi + 2]
        mov     [edi + 2], al
        jmp     .cv_adv
.cv_rgba:
        mov     al, [esi + 0]
        mov     [edi + 0], al
        mov     al, [esi + 1]
        mov     [edi + 1], al
        mov     al, [esi + 2]
        mov     [edi + 2], al
.cv_adv:
        add     esi, [png_bpp]
        add     edi, 3
        inc     ecx
        jmp     .cv_col
.cv_done:
        pop     esi
        add     esi, [png_stride]
        inc     ebp
        jmp     .uf_row
.uf_done:
        ret

paeth_predictor:
        push    ecx
        push    edx
        push    esi
        mov     ecx, [uf_a]
        mov     edx, [uf_b]
        ; p = a + b - c
        mov     esi, ecx
        add     esi, edx
        sub     esi, ebx
        ; pa = |p - a|
        mov     eax, esi
        sub     eax, ecx
        jns     .pa_ok
        neg     eax
.pa_ok: mov     [uf_pa], eax
        ; pb = |p - b|
        mov     eax, esi
        sub     eax, edx
        jns     .pb_ok
        neg     eax
.pb_ok: mov     [uf_pb], eax
        ; pc = |p - c|
        mov     eax, esi
        sub     eax, ebx
        jns     .pc_ok
        neg     eax
.pc_ok:
        mov     esi, [uf_pa]
        cmp     esi, [uf_pb]
        jg      .chk_b
        cmp     esi, eax
        jg      .ret_c
        mov     eax, ecx
        jmp     .p_end
.chk_b: cmp     [uf_pb], eax
        jg      .ret_c
        mov     eax, edx
        jmp     .p_end
.ret_c: mov     eax, ebx
.p_end: pop     esi
        pop     edx
        pop     ecx
        ret

; =============================================================================
; Helpers
; =============================================================================
read_be32:
        movzx   eax, byte [esi + 0]
        shl     eax, 24
        movzx   edx, byte [esi + 1]
        shl     edx, 16
        or      eax, edx
        movzx   edx, byte [esi + 2]
        shl     edx, 8
        or      eax, edx
        movzx   edx, byte [esi + 3]
        or      eax, edx
        ret

skip_ws:
        mov     al, [esi]
        cmp     al, ' '
        je      .sw_inc
        cmp     al, 9
        je      .sw_inc
        ret
.sw_inc:
        inc     esi
        jmp     skip_ws

copy_token:
        mov     al, [esi]
        cmp     al, 0
        je      .ct_end
        cmp     al, ' '
        je      .ct_end
        cmp     al, 9
        je      .ct_end
        mov     [edi], al
        inc     esi
        inc     edi
        jmp     copy_token
.ct_end:
        mov     byte [edi], 0
        ret

puts:
        pushad
        mov     eax, [spg_ctx]
        call    dword [eax + SPG_PUTS]
        popad
        ret

putc:
        pushad
        mov     edx, [spg_ctx]
        call    dword [edx + SPG_PUTC]
        popad
        ret

usage_err:
        mov     esi, msg_usage
        call    puts
        jmp     done_err
err_read:
        mov     esi, msg_read_err
        call    puts
        jmp     done_err
err_corrupt:
        mov     esi, msg_corrupt
        call    puts
        jmp     done_err
err_unsupp:
        mov     esi, msg_unsupp
        call    puts
        jmp     done_err
err_inflate:
        mov     esi, msg_inf_err
        call    puts
        jmp     done_err
err_write:
        mov     esi, msg_wr_err
        call    puts
done_err:
done_ok:
        mov     esp, [saved_esp]
        popad
        ret

; =============================================================================
; RFC 1951 DEFLATE Inflate Engine (reused from verified SpheraOS UNZIP.ASM)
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


; =============================================================================
; Strings
; =============================================================================
msg_usage       db 'Usage: run PNG2BMP.SPG <in.png|in.bmp> <out.bmp>', 10, 0
msg_load        db 'Loading: ', 0
msg_resize      db 'Resizing to 1024x768...', 10, 0
msg_dither      db 'Dithering RGB216 (Floyd-Steinberg)...', 10, 0
msg_save        db 'Saving BMP...', 10, 0
msg_ok          db 'Saved: ', 0
msg_read_err    db 'ERR: cannot read input file', 10, 0
msg_badfmt      db 'ERR: unsupported format (expected PNG or BMP)', 10, 0
msg_corrupt     db 'ERR: corrupt PNG header/chunks', 10, 0
msg_unsupp      db 'ERR: unsupported bit depth/color type (need 8-bit PNG or 24/32-bit BMP)', 10, 0
msg_inf_err     db 'ERR: DEFLATE inflate failed', 10, 0
msg_wr_err      db 'ERR: API_WRITEFILE failed', 10, 0

; RFC 1951 DEFLATE constant tables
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
; BSS
; =============================================================================
align 16
bss_start:
spg_ctx         dd ?
saved_esp       dd ?
in_len          dd ?
zlib_len        dd ?
src_w           dd ?
src_h           dd ?
png_bdepth      dd ?
png_ctype       dd ?
png_bpp         dd ?
png_stride      dd ?
bmp_off         dd ?
bmp_flip        dd ?
cur_err         dd ?
nxt_err         dd ?
dp_x            dd ?
dp_idx          dd ?
dp_e7           dd ?
dp_e3           dd ?
dp_e5           dd ?
dp_e1           dd ?
uf_ftype        dd ?
uf_a            dd ?
uf_b            dd ?
uf_pa           dd ?
uf_pb           dd ?
in_name         rb 64
out_name        rb 64
list_only       db ?
zip_name        rb 64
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
bss_end:
