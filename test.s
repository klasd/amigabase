; Quick rainbow experiment — no copper, no setup.
; The CPU writes the current beam position directly into COLOR00
; on every iteration. Because VHPOSR changes every scan line,
; the colour changes every line too, producing a crude gradient.
mainloop:
        move.w  $dff006,$dff180
        ; $dff006 = VHPOSR (Vertical-Horizontal Position Read register).
        ; Bits 15-8 = current vertical (line) counter.
        ; Bits  7-0 = current horizontal (pixel) counter (high bits).
        ;
        ; $dff180 = COLOR00 (background colour register).
        ; Format: $0RGB, 4 bits per channel.
        ;
        ; Each MOVE.W copies whatever value the beam counter currently
        ; holds directly into the colour register. As the beam scans
        ; down the screen, the vertical counter increments each line,
        ; so COLOR00 cycles through different values → colour gradient.
        ;
        ; This is the simplest possible colour effect: no copper list,
        ; no interrupts, just the CPU hammering one register into another
        ; as fast as it can.

        btst    #6,$bfe001
        ; BTST = Bit TeST. Tests bit 6 of the byte at $bfe001 (CIA-A PRA).
        ; Bit 6 = left mouse button (active-low: 0 = pressed, 1 = released).
        ; Sets Z flag: Z=1 if the bit was 0 (button pressed).
        ; Does NOT change the byte — read-only test.

        bne     mainloop
        ; BNE = Branch if Not Equal (Z=0), i.e. bit 6 was 1 = not pressed.
        ; Loop forever until the button is pressed, then fall through and
        ; return (no explicit RTS here — this is just a scratch snippet).
