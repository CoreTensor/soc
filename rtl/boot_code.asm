; SPDX-FileCopyrightText: 2026 CoreTensor Inc.
; SPDX-License-Identifier: CERN-OHL-S-2.0
;
; CoreTensor Minimal Boot ROM - Real Mode
; VHDL-2008 SoC Phase 3 Test
;
; Assembled at 0xFFFF0000, entry at 0xFFF0
; In real mode: CS:IP = F000:FFF0, linear = 0xFFFF0000 + 0xFFF0 = 0xFFFFFFF0
; But with Intel-spec CS.base = 0xFFFF0000, EIP = 0xFFF0:
;   Linear address = 0xFFFF0000 + 0xFFF0 = 0xFFFFFFF0
;
; This minimal boot code:
;   1. Sets DS = 0 for low memory access
;   2. Writes signature "i686" (0x36383669) to DRAM[0x1000]
;   3. Halts
;
; Assemble with:
;   nasm -f bin -o rtl/boot_code.bin rtl/boot_code.asm
;   python3 tools/asm2hex.py rtl/boot_code.bin > rtl/boot_code.hex

BITS 16
ORG 0x0000              ; Base of ROM image (maps to 0xFFFF0000)

; Pad to offset 0xFF00 (boot code entry point)
; Linear address will be 0xFFFFFF00 when fetched
times 0xFF00-($-$$) db 0x90

boot_start:             ; @ offset 0xFF00 (linear 0xFFFFFF00)
    cli                 ; Disable interrupts
    cld                 ; Clear direction flag

    ; Set up DS = 0 for accessing DRAM at linear 0x00000000 - 0x0000FFFF
    xor ax, ax
    mov ds, ax          ; DS = 0

    ; Write i686 signature to DRAM[0x1000]
    ; "i686" = 0x69 0x36 0x38 0x36 in ASCII
    ; Little-endian 32-bit: 0x36383669
    mov di, 0x1000      ; Destination address (DS:DI = 0000:1000 = linear 0x00001000)
    mov word [di], 0x3669   ; "i6" (bytes 0x69, 0x36)
    mov word [di+2], 0x3638 ; "86" (bytes 0x38, 0x36)

    hlt                 ; Halt - test complete
    jmp $               ; Spin if HLT returns (shouldn't happen)

; Pad to reset vector at offset 0xFFF0
; This is where the CPU starts executing after reset
times 0xFFF0-($-$$) db 0x90

reset_vector:           ; @ offset 0xFFF0 (linear 0xFFFFFFF0)
    jmp boot_start      ; Jump back to boot code
                        ; This is a near jump within the ROM

; Pad to end of 64KB ROM
times 0x10000-($-$$) db 0x00
