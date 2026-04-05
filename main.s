; =============================================================
; Amiga bare-metal rasterbar demo
; Runs on AmigaOS 1.3, A500, PAL
;
; Takes over the display from the OS, sets up a copper list
; that draws colour bars, then restores everything cleanly
; when left mouse button is pressed.
; =============================================================

; Custom chip register offsets (relative to $dff000)
;
; The Amiga custom chips (Agnus, Denise, Paula) are all memory-
; mapped at $dff000. Every register is a fixed offset from that
; base. DMACONR and INTENAR are *read* mirrors of DMACON/INTENA
; — reading DMACON would give wrong results, you must read the
; separate "R" (read) address to get the current state.
DMACONR     equ $002       ; DMA control read
INTENAR     equ $01c       ; Interrupt enable read
COP1LCH     equ $080       ; Copper list 1 pointer (high word)
COPJMP1     equ $088       ; Copper jump strobe 1
DMACON      equ $096       ; DMA control write
INTENA      equ $09a       ; Interrupt enable write
INTREQ      equ $09c       ; Interrupt request write

; AmigaOS library call offsets
;
; AmigaOS libraries use a jump table at negative offsets from the
; library base pointer. Each entry is a JMP instruction (6 bytes),
; so calls are spaced 6 bytes apart. The offset is always negative
; because the table grows downward from the base address.
;
; To call a function:   JSR offset(a6)
; where a6 holds the library base and offset is a negative number
; like -552. The CPU adds -552 to a6, landing on the right JMP.
_LVOOpenLibrary  equ -552
_LVOCloseLibrary equ -414
_LVOForbid       equ -132
_LVOPermit       equ -138

; Graphics library vector offsets (negative from GfxBase)
_LVOLoadView     equ -222
_LVOWaitTOF      equ -270

; CIA-A port A (directly addressed, active-low signals)
;
; The CIA (Complex Interface Adapter) chips handle I/O like
; keyboard and mouse. CIA-A Port A is at absolute address $bfe001.
; Bit 6 = left mouse button. The signal is active-low: when the
; button is pressed, bit 6 reads as 0. Released = 1.
CIAA_PRA    equ $bfe001

; GfxBase structure offsets
;
; GfxBase is the graphics.library base pointer (returned by
; OpenLibrary). It is also a C struct. These are byte offsets
; into that struct for fields we need to read or write.
gb_ActiView equ $22         ; Pointer to the currently active View
gb_copinit  equ $26         ; Pointer to the startup copper list

        SECTION code,code

; -------------------------------------------------------------
; STEP 1 — Open graphics.library
;
; We need graphics.library for LoadView() and WaitTOF().
; OpenLibrary returns the library base pointer in d0.
; -------------------------------------------------------------

        move.l  4.w,a6
        ; ExecBase (the OS kernel base) is guaranteed by AmigaOS
        ; to always live at absolute address $00000004.
        ; The ".w" suffix is a short-form address mode: the
        ; assembler encodes the address as a sign-extended 16-bit
        ; word instead of a full 32-bit longword, saving 2 bytes
        ; and one bus cycle. Works for any address in the range
        ; $0000..$7fff or $ff8000..$ffff (sign-extended).

        lea     gfxname(pc),a1
        ; LEA = Load Effective Address. Computes the address of
        ; the "gfxname" label and puts it in a1 — no memory read.
        ; "(pc)" means PC-relative: the offset from the current
        ; program counter to the label is encoded. This makes the
        ; code position-independent (works wherever it is loaded).

        moveq   #0,d0
        ; MOVEQ = Move Quick. Encodes a signed 8-bit immediate
        ; directly in the instruction word and sign-extends it to
        ; 32 bits. Single-word, single-cycle instruction.
        ; Here d0 = 0 means "accept any library version".

        jsr     _LVOOpenLibrary(a6)
        ; Jump to ExecBase + (-552). The CPU computes a6 + (-552),
        ; which lands on the OpenLibrary JMP entry in Exec's jump
        ; table. The called function uses a6 = ExecBase and a1 =
        ; library name string. On return, d0 = GfxBase pointer.

        tst.l   d0
        ; TST sets the condition codes (Z, N, V, C) based on d0
        ; without changing d0. We only care about Z (zero flag).

        beq     .exit
        ; Branch if Equal (i.e. if Z=1, meaning d0 was zero).
        ; d0 = 0 means OpenLibrary failed. Jump to exit.

        move.l  d0,a5
        ; Save GfxBase in a5. We use a5 throughout because
        ; AmigaOS library calls are only guaranteed to preserve
        ; a2-a6 and d2-d7; they may trash d0-d1 and a0-a1.
        ; a5 is never clobbered by OS calls, so it is safe here.

; -------------------------------------------------------------
; STEP 2 — Save the current OS View pointer
;
; GfxBase->ActiView ($22) points to the active View structure.
; We save it to restore the Workbench display on exit.
; -------------------------------------------------------------

        move.l  gb_ActiView(a5),saveview
        ; Read the longword at a5 + $22 (GfxBase->ActiView) and
        ; write it to our variable "saveview" in the data section.
        ; gb_ActiView = $22, so this is: saveview = *(a5 + 0x22)

; -------------------------------------------------------------
; STEP 3 — Save current DMA and interrupt state
;
; DMACONR and INTENAR are read-only mirrors of DMACON/INTENA.
; We save them so we can restore the exact OS state on exit.
;
; DMACON / INTENA write protocol — SET/CLEAR bit:
;
;   Bit 15 = 1  →  SET   the bits that are 1 in bits 14-0
;   Bit 15 = 0  →  CLEAR the bits that are 1 in bits 14-0
;
; This means you can never just write back the raw read value,
; because bit 15 from DMACONR is always 0 (it reflects the
; "currently enabled" channels, not a SET command). If we wrote
; it back with bit 15 = 0, we would CLEAR (disable) all the
; channels we actually want to re-enable.
;
; Solution: force bit 15 to 1 before saving. Then when we write
; the saved value back to DMACON/INTENA later, bit 15 = 1 means
; "please enable these channels" — which is what we want.
; -------------------------------------------------------------

        move.w  $dff000+DMACONR,d0
        ; Absolute long read: fetch the 16-bit DMA state word
        ; from $dff002 ($dff000 + 2). The assembler resolves the
        ; constant expression $dff000+DMACONR = $dff002 at
        ; assembly time, so this is just "move.w $dff002,d0".

        or.w    #$8000,d0
        ; OR with $8000 = 1000 0000 0000 0000
        ; Forces bit 15 to 1 while leaving bits 14-0 unchanged.
        ; Result: the value is now a valid DMACON SET command
        ; that will re-enable exactly the same channels.

        move.w  d0,savedmacon       ; Save it

        move.w  $dff000+INTENAR,d0  ; Read current interrupt state (same logic)
        or.w    #$8000,d0           ; Force bit 15 = 1 (SET mode for restore)
        move.w  d0,saveintena       ; Save it

; -------------------------------------------------------------
; STEP 4 — Detach the OS from the display
;
; LoadView(NULL) tells the OS to stop driving the display.
; Without this, the OS VBlank interrupt rewrites COP1LCH
; every frame with its own copper list.
; Then WaitTOF() x2 lets the change take full effect across
; both interlace fields.
; -------------------------------------------------------------

        move.l  a5,a6
        ; Library calls expect the library base in a6. We stored
        ; GfxBase in a5 (safe register), so copy it to a6 now.

        sub.l   a1,a1
        ; SUB a register from itself always gives 0. This zeros a1
        ; without using a literal constant or wasting a data register.
        ; "moveq #0,d0 / move.l d0,a1" would be two instructions;
        ; "sub.l a1,a1" is one. (moveq only targets Dn, not An.)
        ; a1 = NULL = the argument for LoadView(NULL).

        jsr     _LVOLoadView(a6)    ; LoadView(NULL) — blank the OS display

        move.l  a5,a6
        ; Reload GfxBase into a6. The library call above may have
        ; trashed a6 (per the ABI, only a2-a5 / d2-d7 are preserved).

        jsr     _LVOWaitTOF(a6)     ; Wait for vertical blank (field 1)

        move.l  a5,a6               ; Reload GfxBase (WaitTOF may have trashed a6)
        jsr     _LVOWaitTOF(a6)     ; Wait for vertical blank (field 2)
        ; Two WaitTOF calls are required because the Amiga can run
        ; in interlaced mode, which has two alternating fields.
        ; One WaitTOF only guarantees one field has been rendered;
        ; the second call ensures both fields have passed through
        ; the new (empty) view before we touch the hardware.

; -------------------------------------------------------------
; STEP 5 — Forbid OS multitasking
;
; Prevents the OS scheduler from switching to other tasks
; while we own the hardware.
; -------------------------------------------------------------

        move.l  4.w,a6              ; a6 = ExecBase (Forbid is an Exec call)
        jsr     _LVOForbid(a6)
        ; Forbid() increments a counter inside Exec. As long as
        ; that counter > 0, task switching is disabled. Permit()
        ; decrements it. This is not the same as disabling
        ; interrupts — interrupt handlers still run, but the
        ; scheduler will not switch tasks.

; -------------------------------------------------------------
; STEP 6 — Disable all interrupts and DMA
;
; Writing $7fff with bit 15 = 0 clears all bits (clear mode).
; This silences the hardware completely so nothing can
; interfere while we install our copper list.
;
;   $7fff = 0111 1111 1111 1111
;           ^--- bit 15 = 0 → CLEAR mode
;                ^^^ ^^^^ ^^^^ — all bits 14-0 = 1 → clear all channels
;
; This disables every interrupt source and every DMA channel.
; -------------------------------------------------------------

        lea     $dff000,a6
        ; Load the absolute address $dff000 into a6. All custom
        ; chip registers are accessed as offsets from this base.
        ; Using LEA + register-indirect addressing (e.g. DMACON(a6))
        ; is more efficient than using absolute addresses for each
        ; register individually when you need to hit many registers.

        move.w  #$7fff,INTENA(a6)
        ; $7fff = 0111 1111 1111 1111
        ; Bit 15 = 0 → CLEAR mode. All other bits = 1.
        ; Effect: disable every interrupt level (master + all channels).
        ; INTENA controls which interrupt levels the CPU actually sees.

        move.w  #$7fff,INTREQ(a6)
        ; INTREQ is the interrupt *request* register — it holds pending
        ; interrupt flags regardless of whether they are enabled.
        ; Writing $7fff (CLEAR mode, all bits) acknowledges (clears)
        ; every pending interrupt so no stale request fires when we
        ; re-enable interrupts later.

        move.w  #$7fff,DMACON(a6)
        ; $7fff in CLEAR mode disables all DMA channels:
        ;   bit 9 (DMAEN)  — master DMA enable
        ;   bit 8 (BPLEN)  — bitplane DMA
        ;   bit 7 (COPEN)  — copper DMA
        ;   bit 6 (BLTEN)  — blitter DMA
        ;   bit 4 (SPREN)  — sprite DMA
        ;   bit 3 (DSKEN)  — disk DMA
        ;   bit 2 (AUD3EN) — audio channel 3
        ;   ... and so on.
        ; This ensures no old DMA transfer can corrupt our copper list.

; -------------------------------------------------------------
; STEP 7 — Install our copper list and start the copper
;
; Write the address of our copper list to COP1LCH/COP1LCL,
; enable the master DMA switch + copper DMA, then strobe
; COPJMP1 to force the copper to start from our list address.
;
; The copper list is in a chip RAM section (SECTION data_c)
; to guarantee it is accessible by the copper's DMA engine.
; -------------------------------------------------------------

        move.l  #copper,COP1LCH(a6)
        ; COP1LCH ($dff080) and COP1LCL ($dff082) together form a
        ; 32-bit register pair holding the copper list start address.
        ; A 32-bit (longword) write to COP1LCH fills both in one go:
        ; the high 16 bits go to COP1LCH, the low 16 bits to COP1LCL.
        ;
        ; "#copper" is the absolute address of our copper list label.
        ; We cannot use PC-relative (pc) here because the copper list
        ; is in a *different section* (copperdata) and the assembler
        ; cannot encode a PC-relative reference across sections.
        ; On Kickstart 1.3 the loader puts sections contiguously so
        ; absolute addressing always works.

        move.w  #$8280,DMACON(a6)
        ; $8280 = 1000 0010 1000 0000
        ;         ^              ^---- bit 7  = COPEN (copper DMA enable)
        ;         |         ^-------- bit 9  = DMAEN (master DMA enable)
        ;         ^------------------ bit 15 = 1 → SET mode
        ;
        ; Must enable the master switch (DMAEN) AND the copper (COPEN).
        ; If DMAEN is off, no DMA at all runs, even if COPEN is set.

        move.w  d0,COPJMP1(a6)
        ; Writing *anything* to COPJMP1 ($dff088) is a "strobe" —
        ; the value written does not matter. The act of writing forces
        ; the copper's internal program counter back to the address in
        ; COP1LCH/COP1LCL and restarts execution from the top of our
        ; copper list. Without this strobe, the copper might continue
        ; from wherever it was last (e.g. mid-list in the OS list).
        ; d0 still holds whatever was left there — that is fine.

; -------------------------------------------------------------
; STEP 8 — Main loop: wait for left mouse button
;
; The copper runs autonomously — the CPU just polls.
; CIA-A PRA bit 6 = left mouse button (0 = pressed).
; -------------------------------------------------------------

.mainloop:
        btst    #6,CIAA_PRA
        ; BTST = Bit TeST. Tests a single bit in a byte or register
        ; and sets/clears the Z (zero) flag accordingly, without
        ; modifying the operand.
        ;   Z = 0 → the tested bit was 1 (not pressed, since active-low)
        ;   Z = 1 → the tested bit was 0 (button IS pressed)
        ;
        ; The mouse button pulls bit 6 of CIA-A PRA to ground (0)
        ; when pressed. So we loop while Z=0 (bit was 1 = not pressed).
        ;
        ; Note: BTST on a memory byte operand uses bit numbering from
        ; bit 0 (LSB) to bit 7 (MSB). Bit 6 is the second-most
        ; significant bit of the byte at $bfe001.

        bne.s   .mainloop
        ; BNE = Branch if Not Equal (i.e. Z=0, i.e. tested bit was 1).
        ; ".s" = short branch: encodes a signed 8-bit offset, so the
        ; branch instruction is only 2 bytes instead of 4. Faster and
        ; smaller — the assembler will error if the target is too far.
        ; Loop back while the button is not pressed (bit 6 = 1).

; -------------------------------------------------------------
; STEP 9 — Restore the system and exit
;
; Undo everything in reverse order:
;   1. Kill our DMA and interrupts
;   2. Permit task switching
;   3. Restore OS copper list via LoadView(saved view)
;   4. Wait for display to stabilise
;   5. Restore original DMA and interrupt state
;   6. Close graphics.library
;   7. Return to the caller
; -------------------------------------------------------------

        ; -- Kill all DMA and interrupts (same as step 6) --
        lea     $dff000,a6
        move.w  #$7fff,DMACON(a6)   ; Disable all DMA (CLEAR mode, all bits)
        move.w  #$7fff,INTENA(a6)   ; Disable all interrupts
        move.w  #$7fff,INTREQ(a6)   ; Acknowledge all pending interrupt requests

        ; -- Re-enable OS multitasking --
        move.l  4.w,a6
        jsr     _LVOPermit(a6)
        ; Permit() decrements the Forbid counter. When it reaches 0,
        ; task switching resumes. Must be called once for each Forbid().

        ; -- Restore original DMA and interrupt state --
        ; (Must do this before LoadView so the OS VBlank handler
        ;  can function and process the new view)
        move.w  savedmacon,$dff000+DMACON
        move.w  saveintena,$dff000+INTENA
        ; These are the values we saved in step 3, with bit 15 already
        ; forced to 1 (SET mode). Writing them back re-enables exactly
        ; the DMA channels and interrupt levels that the OS had running.

        ; -- Restore the Workbench display --
        move.l  a5,a6               ; a6 = GfxBase
        move.l  saveview,a1         ; a1 = saved View pointer
        jsr     _LVOLoadView(a6)    ; LoadView(saved view) — hands display back to OS

        ; -- Poke the system copper list back via copinit --
        ; LoadView eventually does this too, but it may take a frame.
        ; Writing directly to COP1LCH ensures the system copper list
        ; is active immediately on the very next strobe.
        move.l  a5,a6                           ; a6 = GfxBase
        move.l  gb_copinit(a6),$dff000+COP1LCH ; Read GfxBase->copinit and write to COP1LCH
        move.w  d0,$dff000+COPJMP1              ; Strobe: restart copper from system list

        ; -- Wait for display to settle --
        move.l  a5,a6
        jsr     _LVOWaitTOF(a6)     ; Wait one vertical blank
        move.l  a5,a6
        jsr     _LVOWaitTOF(a6)     ; Wait a second (covers both interlace fields)

        ; -- Close graphics.library --
        move.l  a5,a1               ; a1 = library pointer to close
        move.l  4.w,a6              ; a6 = ExecBase (CloseLibrary is an Exec call)
        jsr     _LVOCloseLibrary(a6)
        ; Always close what you open. If we don't, the library's
        ; open count stays > 0 and it can never be expunged from RAM.

.exit:
        moveq   #0,d0
        ; Return code 0 = success. AmigaOS CLI/Shell reads d0 as the
        ; process exit code. MOVEQ encodes the value in the instruction
        ; itself (no memory access needed).
        rts
        ; Return from subroutine. The AmigaOS launcher (Shell/Workbench)
        ; called us with a JSR, so RTS pops the return address from the
        ; stack and jumps back to the OS.

; =============================================================
; DATA — BSS-like variables in the code section
; (Writable on Kickstart 1.3 — no memory protection)
; =============================================================

gfxname:
        dc.b    "graphics.library",0
        ; dc.b = Define Constant Byte(s). Stores the string as raw
        ; ASCII bytes followed by a NUL terminator. OpenLibrary
        ; expects a NUL-terminated C string in a1.
        even
        ; Pad to the next even address. The 68000 requires word/long
        ; reads to be on even addresses; an odd address causes an
        ; "address error" exception and a crash. After an odd-length
        ; string + NUL, "even" inserts one padding byte if needed.

saveview:
        dc.l    0           ; Saved OS View pointer (GfxBase->ActiView)
savedmacon:
        dc.w    0           ; Saved DMACONR value (with bit 15 set for restore)
saveintena:
        dc.w    0           ; Saved INTENAR value (with bit 15 set for restore)

; =============================================================
; COPPER LIST — must be in chip RAM
;
; Placed in a chip data section (data_c) so the AmigaOS loader
; allocates it with MEMF_CHIP, guaranteeing the copper's DMA
; engine can read it. A code hunk might end up in fast RAM on
; machines with expansion memory, where the copper cannot reach.
;
; The copper processes 32-bit instruction pairs. Bit 0 of the
; FIRST word distinguishes instruction type:
;
;   Bit 0 = 0 → MOVE instruction
;     Word 1: bits 8-1 = custom register offset / 2 (i.e. register
;             address relative to $dff000, pre-shifted so bit 0 = 0)
;     Word 2: value to write into that register
;
;   Bit 0 = 1 → WAIT instruction
;     Word 1: bits 15-8 = VP (vertical beam position to wait for)
;             bits  7-1 = HP (horizontal beam position / 2)
;             bit   0   = 1  (marks this as a WAIT)
;     Word 2: bits 15-8 = VM (vertical mask — which VP bits to compare)
;             bits  7-1 = HM (horizontal mask)
;             bit   0   = BFD (Blitter Finish Disable:
;                              0 = also wait for blitter to be idle,
;                              1 = don't care about blitter)
;
; $ffff,$fffe is the end-of-list sentinel:
;   VP = $ff, HP = $7f with full mask → no scan line ever matches,
;   so the copper stalls here until the vertical blank reloads COP1LCH
;   and restarts execution from the top of the list.
; =============================================================

        SECTION copperdata,data_c

copper:
        dc.w $0100,$0200
        ; MOVE $dff100 (BPLCON0) = $0200
        ; $0100 >> 1 = $80 = register offset $100 → BPLCON0.
        ; $0200 = 0000 0010 0000 0000
        ;               ^------------ bit 9 = COLOR (colour mode enable)
        ; Bitplane count (bits 14-12) = 0 → no bitplanes displayed,
        ; just the background colour. Bit 9 set = use the 12-bit
        ; Amiga colour palette (required for COLOR00 to show).

        dc.w $0180,$0000
        ; MOVE $dff180 (COLOR00) = $0000 = black
        ; COLOR00 is the background / bitplane-0-background colour.
        ; Format: $0RGB where each nibble is 4-bit intensity (0-15).

        dc.w $4001,$fffe
        ; WAIT for raster line $40 (decimal 64), horizontal = 0.
        ; $4001 = 0100 0000 0000 0001
        ;          ^^^^^^^^------------ VP = $40 = line 64
        ;                  ^^^^^^^ ---- HP = 0 (leftmost pixel column)
        ;                          ^--- bit 0 = 1 → WAIT instruction
        ; $fffe = 1111 1111 1111 1110
        ;          ^^^^^^^^------------ VM = $ff (match all 8 VP bits)
        ;                  ^^^^^^^ ---- HM = $7f (match all 7 HP bits)
        ;                          ^--- BFD = 0 (also wait for blitter)
        ; The copper stalls until the electron beam is exactly at
        ; line 64, then immediately executes the next instruction.

        dc.w $0180,$0f00        ; COLOR00 = $0f00 = red   (R=15, G=0, B=0)

        dc.w $5001,$fffe        ; WAIT line $50 (decimal 80) — same format as above
        dc.w $0180,$00f0        ; COLOR00 = $00f0 = green (R=0, G=15, B=0)

        dc.w $6001,$fffe        ; WAIT line $60 (decimal 96)
        dc.w $0180,$000f        ; COLOR00 = $000f = blue  (R=0, G=0, B=15)

        dc.w $7001,$fffe        ; WAIT line $70 (decimal 112)
        dc.w $0180,$0fff        ; COLOR00 = $0fff = white (R=15, G=15, B=15)

        dc.w $ffff,$fffe
        ; End-of-list sentinel (special WAIT instruction).
        ; VP = $ff, HP = $7f, mask = full → this position is past
        ; the visible screen and never naturally occurs, so the
        ; copper halts here until the next vertical blank reloads
        ; COP1LCH and restarts the list from the top.
