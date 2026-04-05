# Programming the Amiga: A Rasterbar Demo in 68000 Assembly

This tutorial walks through the bare-metal Amiga demo in `main.s` step by step.
By the end you will understand how the 68000 CPU works alongside the Amiga's custom
chips, why there are two kinds of RAM, how the Copper coprocessor draws graphics
without CPU involvement, and how to borrow the hardware from AmigaOS and give it back cleanly.

---

## Table of Contents

1. [The Amiga's Architecture](#the-amigas-architecture)
2. [The Motorola 68000 CPU](#the-motorola-68000-cpu)
3. [Chip RAM, Fast RAM, and Slow RAM](#chip-ram-fast-ram-and-slow-ram)
4. [The Custom Chips — Agnus, Denise, Paula](#the-custom-chips--agnus-denise-paula)
5. [The Copper Coprocessor](#the-copper-coprocessor)
6. [The DMACON / INTENA Set-Clear Protocol](#the-dmacon--intena-set-clear-protocol)
7. [Playing Nice with AmigaOS](#playing-nice-with-amigaos)
8. [The Code, Step by Step](#the-code-step-by-step)
9. [The Copper List in Detail](#the-copper-list-in-detail)
10. [Extending the Demo](#extending-the-demo)

---

## The Amiga's Architecture

The Amiga is not a conventional computer where a single CPU drives everything.
It is better understood as a **parallel processing system**: the 68000 CPU handles
program logic while three dedicated chips — Agnus, Denise, and Paula — handle
graphics, audio, and I/O simultaneously, largely without CPU involvement.

```mermaid
graph TD
    CPU["Motorola 68000 CPU\n32-bit registers\n16-bit data bus\n24-bit address bus"]

    subgraph CHIPS["Custom Chips  at  $DFF000"]
        AGNUS["Agnus\nDMA controller\nCopper · Blitter"]
        DENISE["Denise\nDisplay chip\nBitplanes · Sprites · Colours"]
        PAULA["Paula\nAudio · Disk · Serial"]
    end

    subgraph MEM["Memory"]
        CHIP["Chip RAM\n$000000 – $07FFFF\n512 KB  shared"]
        FAST["Fast RAM\n$200000+\nCPU only"]
        ROM["Kickstart ROM\n$F80000+\nRead only"]
    end

    CIA["CIA-A  $BFE001\nCIA-B  $BFD000\nKeyboard · Mouse · Timers"]

    CPU -- "read / write" --> CHIP
    CPU -- "read / write" --> FAST
    CPU -- "read" --> ROM
    CPU -- "register access" --> AGNUS
    CPU -- "register access" --> DENISE
    CPU -- "register access" --> PAULA
    CPU -- "read / write" --> CIA

    AGNUS -- "DMA  read / write" --> CHIP
    AGNUS -- "pixel data stream" --> DENISE
    AGNUS -- "audio + disk data" --> PAULA
```

The critical point: **chip RAM is the only memory both the CPU and the custom
chips can access**. Fast RAM is invisible to the custom chips entirely.

---

## The Motorola 68000 CPU

### Registers

The 68000 has 16 general-purpose 32-bit registers split into two groups:

| Group | Registers | Purpose |
|---|---|---|
| Data | D0 – D7 | Arithmetic, logic, holding values. Supports byte/word/longword. |
| Address | A0 – A6 | Memory pointers. Longword operations only (they hold addresses). |
| Stack | A7 (SP) | Stack pointer — top of the CPU stack. |
| Special | PC, SR | Program counter and status register (condition codes). |

```
  31      16 15       8 7        0
  ┌─────────┬─────────┬──────────┐
  │   D0    │         │  byte    │   ← data registers: D0 – D7
  ├─────────┼─────────┼──────────┤       any of byte / word / long
  │   D1    │  word   │          │
  └─────────┴─────────┴──────────┘

  31                            0
  ┌────────────────────────────────┐
  │              A0               │   ← address registers: A0 – A6
  │   (always treated as 32-bit)  │       + A7 = stack pointer
  └────────────────────────────────┘
```

### Instruction sizes

Every 68000 instruction carries an explicit operand size suffix:

- `.b` — byte (8 bits)
- `.w` — word (16 bits, the default when omitted)
- `.l` — longword (32 bits)

`move.w` copies 16 bits; `move.l` copies 32 bits. Getting the size wrong when
writing to a hardware register is a common source of bugs.

### Addressing modes used in this code

| Mode | Example | What happens |
|---|---|---|
| Absolute short | `move.l 4.w, a6` | Read longword at address $0004. `.w` encodes the address as 16 bits (saves 2 bytes). |
| Absolute long | `move.w $dff002, d0` | Read word at full 32-bit address $dff002. |
| Register indirect + displacement | `move.l $22(a5), d0` | Read longword at address a5 + $22. |
| PC-relative | `lea gfxname(pc), a1` | Compute address of `gfxname` relative to the program counter. Position-independent. |
| Immediate | `moveq #0, d0` | Constant baked into the instruction word itself. |
| Register | `move.l d0, a5` | Copy between registers. No memory access. |

### Notable instructions

**`moveq #n, Dn`** — Move Quick. Encodes a signed 8-bit immediate directly in
the instruction word and sign-extends it to 32 bits. Only one word long (2 bytes),
executes in a single cycle. The fastest way to load a small constant into a data register.

**`lea addr, An`** — Load Effective Address. Computes an address and puts it in
an address register. Does **not** read memory — it just computes where something is.

**`tst.l Dn`** — Sets the condition codes (Z, N, V, C) based on the register value
without changing anything. Used after `OpenLibrary` to check if it returned NULL.

**`btst #n, ea`** — Bit Test. Tests one bit in a register or memory byte, sets Z=1
if the bit was 0, Z=0 if the bit was 1. Does not modify the operand. Used to poll
the mouse button.

**`sub.l An, An`** — Any register subtracted from itself is always zero. The
idiomatic way to zero an address register, because `moveq` only targets data registers.

**`bne.s label`** — Branch if Not Equal (Z=0). The `.s` suffix means short: the
offset is encoded as a signed 8-bit value in the instruction, making it 2 bytes
instead of 4. The assembler will error if the target is too far away.

---

## Chip RAM, Fast RAM, and Slow RAM

### The shared bus

Chip RAM sits on a **shared memory bus**. Agnus (the DMA controller) and the
68000 CPU both connect to it, and they time-share it — one gets a cycle, then the
other gets the next.

```mermaid
graph LR
    CPU["68000 CPU"]
    AGNUS["Agnus DMA"]

    subgraph SHARED["Shared bus  — alternating access"]
        CHIP["Chip RAM\n$000000 – $07FFFF"]
    end

    subgraph EXCLUSIVE["CPU-exclusive"]
        FAST["Fast RAM\n$200000+"]
    end

    CPU -- "every other cycle" --> CHIP
    AGNUS -- "every other cycle" --> CHIP
    CPU -- "full speed\nno wait states" --> FAST
    AGNUS -. "cannot reach" .-> FAST
```

Consequences:

- Code or data in **chip RAM** runs at roughly half speed on the 68000, because
  every other memory cycle goes to a DMA channel.
- Code in **fast RAM** runs at full speed — the CPU has exclusive access with no
  wait states. Demos often put the game loop in fast RAM and only keep DMA-accessed
  data in chip RAM.
- **The custom chips (Copper, Blitter, bitplane DMA, sprite DMA, audio DMA) can
  only reach chip RAM.** They are wired directly to Agnus's DMA address counter,
  which only covers the chip RAM range.

### Why the copper list must be in chip RAM

The Copper fetches its instructions via Agnus DMA. If the copper list were in fast
RAM, Agnus could not read it — the demo would produce garbage or crash.

In `main.s` this is handled with a chip RAM section declaration:

```asm
SECTION copperdata,data_c    ; data_c tells the linker: MEMF_CHIP required
```

When AmigaOS loads the executable, it calls `AllocMem(size, MEMF_CHIP)` for any
`data_c` section, which guarantees chip RAM placement even on expanded machines.

The emulator config reinforces this by setting `fast_memory = 0` — on a stock
512 KB A500 with no fast RAM, *all* allocations necessarily land in chip RAM.

### Memory map

```mermaid
graph TD
    R1["$000000 – $07FFFF\nChip RAM  512 KB\nCPU + Agnus DMA"]
    R2["$080000 – $1FFFFF\nUnused on stock A500"]
    R3["$200000 – $9FFFFF\nFast RAM  optional expansion\nCPU only  no wait states"]
    R4["$BFD000 / $BFE001\nCIA-B and CIA-A\nI/O registers"]
    R5["$C00000 – $DEFFFF\nSlow RAM  trapdoor expansion\nCPU only  half speed"]
    R6["$DFF000 – $DFF1FF\nCustom chip registers\nAgnus · Denise · Paula"]
    R7["$F80000 – $FFFFFF\nKickstart ROM\nRead only"]

    R1 --> R2 --> R3 --> R4 --> R5 --> R6 --> R7
```

**Slow RAM** (the A500 trapdoor expansion at `$C00000`) is confusingly named.
It is *not* chip RAM — Agnus DMA cannot reach it, so you cannot put a copper list
there. But it is also *not* fast RAM — the CPU still has to share the bus with DMA
cycles to access it, so there is no speed benefit. It is just cheap extra RAM that
the CPU can use for program data.

---

## The Custom Chips — Agnus, Denise, Paula

### Agnus — the traffic controller

Agnus (called "Fat Agnus" on later A500s with 1 MB chip RAM, and "Alice" on AGA
systems) wears three hats:

**1. Bus arbitration.**
Agnus controls who gets the chip RAM bus on each clock cycle. It divides time into
DMA slots and assigns them to the active channels in priority order:

| Priority | DMA channel | What it moves |
|---|---|---|
| 1 (highest) | Refresh | DRAM self-refresh — non-negotiable |
| 2 | Disk | Floppy read/write buffer |
| 3 | Audio | Sample data for Paula's 4 channels |
| 4 | Sprites | Pixel data for up to 8 hardware sprites |
| 5 | Bitplanes | Screen pixel data for up to 6 planes |
| 6 | Copper | Copper instruction fetch |
| 7 | Blitter | Source and destination block data |
| 8 (lowest) | CPU | Whatever cycles are left over |

When many channels are active simultaneously, the CPU gets fewer cycles — this is
why pushing the hardware hard in a demo can make the 68000 crawl.

**2. The Copper.**
A tiny two-instruction co-processor embedded inside Agnus. Reads instructions from
a list in chip RAM and writes values to custom registers in lockstep with the video
beam. Runs completely without CPU intervention. (Covered in detail below.)

**3. The Blitter.**
A fast block-copy/fill engine. Can move and combine rectangular regions of chip RAM
much faster than the CPU could achieve with a hand-written loop.

### Denise — the painter

Denise (called "Lisa" on AGA) takes data that Agnus has fetched from chip RAM and
turns it into a video signal. It handles:

- **Bitplanes**: up to 6 layers of 1-bit pixel data, combined into colour palette indices.
- **Sprites**: 8 independent overlaid objects, each with their own DMA pointer.
- **Colour registers**: 32 palette entries (`$dff180` – `$dff1be`), each 12-bit RGB.

Denise does **not** read chip RAM directly. Agnus fetches the data via DMA and
passes it to Denise over an internal bus. Denise just paints what Agnus hands it.

### Paula — audio and I/O

Paula handles:

- **4-channel audio DMA**: reads 8-bit PCM samples from chip RAM, converts to analogue stereo output.
- **Floppy disk controller**: the famous Amiga MFM disk format, reading raw flux transitions.
- **Serial port**: a hardware UART for RS-232.
- **Interrupt routing**: together with Agnus, drives the 68000's interrupt lines.

In this demo, Paula is not used directly. We disable all interrupts and poll the
mouse button via the CIA chip instead.

### How they fit together

```mermaid
sequenceDiagram
    participant CPU as 68000 CPU
    participant Agnus as Agnus
    participant ChipRAM as Chip RAM
    participant Denise as Denise
    participant Paula as Paula

    Note over Agnus,ChipRAM: Every frame (50 Hz PAL)
    Agnus->>ChipRAM: Fetch copper instruction
    Agnus->>ChipRAM: Fetch bitplane data (line by line)
    Agnus->>Denise: Stream pixel data
    Agnus->>ChipRAM: Fetch sprite data
    Agnus->>Denise: Stream sprite data
    Agnus->>ChipRAM: Fetch audio samples
    Agnus->>Paula: Stream audio data
    Note over CPU,ChipRAM: CPU gets remaining cycles
    CPU->>ChipRAM: Program reads / writes
```

---

## The Copper Coprocessor

The Copper ("co-processor") is the heart of this demo. It runs a simple program
stored in chip RAM, executing instructions in lockstep with the video beam position.
The CPU does nothing while the Copper works — it is entirely autonomous.

### The two Copper instructions

Every Copper instruction is exactly **32 bits** — two 16-bit words.

**MOVE** — write a value directly to a custom chip register:

```
Word 1:  0 R R R R R R R  R R R R R R R 0   ← register address / 2, bit 0 must be 0
Word 2:  D D D D D D D D  D D D D D D D D   ← data value to write
```

Example: `dc.w $0180, $0f00` writes $0f00 into register $0180 (COLOR00).

The register address in word 1 is the byte offset from `$dff000` divided by 2
(shifted right by one), because Copper addresses are word-aligned.

**WAIT** — stall until the beam reaches a specific screen position:

```
Word 1:  V V V V V V V V  H H H H H H H 1   ← VP = vert line, HP = horiz/2, bit 0 must be 1
Word 2:  V M M M M M M M  H M M M M M M D   ← VM = vert mask, HM = horiz mask, D = BFD flag
```

The Copper compares the current beam position with (VP, HP) using (VM, HM) as a
bitmask. It stalls until `(beam_V & VM) >= (VP & VM)` and `(beam_H & HM) >= (HP & HM)`.

The `BFD` bit (Blitter Finish Disable): when 0, the Copper also waits for the
Blitter to finish before continuing. When 1, it ignores the Blitter state.

`$fffe` = `1111 1111 1111 1110` is the standard mask: all 8 vertical bits and all
7 horizontal bits participate in the comparison, and BFD = 0 (wait for blitter too).

**End-of-list sentinel**: `dc.w $ffff, $fffe`. This is a WAIT for VP = $ff,
HP = $7f with a full mask — a beam position past the end of the display that is
never naturally reached. The Copper stalls here until the vertical blank reloads
`COP1LCH` and restarts execution from the top of the list.

### How the Copper produces colour bars

```mermaid
sequenceDiagram
    participant Beam as Electron Beam
    participant Copper as Copper
    participant Denise as Denise

    Beam->>Copper: frame starts at line 0
    Copper->>Denise: MOVE COLOR00 = $0000  (black)
    Note over Beam,Denise: lines 0–63 display black

    Beam->>Copper: beam reaches line 64
    Copper->>Denise: MOVE COLOR00 = $0f00  (red)
    Note over Beam,Denise: lines 64–79 display red

    Beam->>Copper: beam reaches line 80
    Copper->>Denise: MOVE COLOR00 = $00f0  (green)
    Note over Beam,Denise: lines 80–95 display green

    Beam->>Copper: beam reaches line 96
    Copper->>Denise: MOVE COLOR00 = $000f  (blue)
    Note over Beam,Denise: lines 96–111 display blue

    Beam->>Copper: beam reaches line 112
    Copper->>Denise: MOVE COLOR00 = $0fff  (white)
    Note over Beam,Denise: lines 112+ display white

    Beam->>Copper: beam reaches line 255  (end sentinel)
    Note over Copper: stalls here until next VBlank
    Beam->>Copper: vertical blank — COP1LCH reloaded
    Note over Copper: restarts from top of list
```

The CPU does **nothing** during all of this. After writing the copper list address
to `COP1LCH` and enabling copper DMA, the CPU goes straight into a tight polling
loop watching the mouse button. Every frame runs itself.

---

## The DMACON / INTENA Set-Clear Protocol

The Amiga uses a clever trick for the DMA and interrupt control registers. Instead
of a simple read-modify-write, writing to `DMACON` or `INTENA` uses **bit 15** to
select between two modes:

```
Bit 15 = 1  →  SET   mode: enable  the channels where bits 14-0 are 1
Bit 15 = 0  →  CLEAR mode: disable the channels where bits 14-0 are 1
```

This lets you enable or disable individual channels atomically — no need to read
the register first, which would be unsafe when interrupt handlers can fire at any time.

```mermaid
flowchart TD
    W[Write a word to DMACON or INTENA]
    CHECK{Bit 15 of the written word?}
    SET[SET mode — enable the channels where written bits are 1]
    CLR[CLEAR mode — disable the channels where written bits are 1]

    W --> CHECK
    CHECK -- "bit 15 = 1" --> SET
    CHECK -- "bit 15 = 0" --> CLR
```

Key values used in the code:

| Value | Binary | Effect |
|---|---|---|
| `$8280` | `1000 0010 1000 0000` | SET: enable master DMA (bit 9) + copper DMA (bit 7) |
| `$7fff` | `0111 1111 1111 1111` | CLEAR: disable every channel (bit 15=0, all others=1) |

### Saving and restoring DMACON

There is a subtlety here. We read the current DMA state from `DMACONR` (the
**read** mirror of DMACON). The bits in `DMACONR` reflect which channels are
currently enabled, but **bit 15 is always 0** — it's a status word, not a SET command.

If we wrote this raw value back to DMACON on exit, bit 15 = 0 would mean CLEAR
mode — we would **disable** all the channels we are trying to restore. The fix:

```asm
move.w  $dff000+DMACONR, d0   ; read current DMA state
or.w    #$8000, d0             ; force bit 15 = 1  →  now it is a valid SET command
move.w  d0, savedmacon         ; save it
```

Later, writing `savedmacon` back to DMACON re-enables exactly the same channels.

---

## Playing Nice with AmigaOS

### Why not just write to the hardware directly?

You could — but the OS is already running and owns the hardware. Two things
would fight you:

- The **VBlank interrupt** fires 50 times per second (PAL). The OS interrupt
  handler calls `LoadView()` internally, which overwrites `COP1LCH` with the
  system copper list every single frame. Any copper list you install will be
  overwritten 20 ms later.
- The **task scheduler** can switch to another task at any time, leaving your
  hardware state in an unpredictable mess.

The correct approach is to use the OS to shut the OS out, then restore it cleanly.

### The AmigaOS library jump table

AmigaOS libraries expose their functions through a **jump table** stored at
negative offsets below the library base pointer. Each slot is a 6-byte `JMP`
instruction. To call a function, load the library base into `a6` and `JSR` to the
documented negative offset:

```
ExecBase:
  offset  -6:  JMP  (first internal function)
  offset -12:  JMP  ...
      ...
  offset -132: JMP  Forbid_implementation
  offset -414: JMP  CloseLibrary_implementation
  offset -552: JMP  OpenLibrary_implementation
```

Calling `JSR _LVOOpenLibrary(a6)` with `a6 = ExecBase` computes
`ExecBase + (-552)`, landing on the `JMP` stub for `OpenLibrary`. This
indirection allows library functions to be patched at runtime without recompiling callers.

### The takeover and restore sequence

```mermaid
flowchart TD
    A[Open graphics.library — get GfxBase into a5]
    B[Save GfxBase ActiView pointer]
    C[Save DMACONR and INTENAR with bit 15 forced to 1]
    D[LoadView NULL — OS stops driving the display]
    E[WaitTOF twice — let both interlace fields go blank]
    F[Forbid — disable task switching]
    G[Write 7fff to DMACON INTENA INTREQ — silence everything]
    H[Write copper address to COP1LCH — enable copper DMA — strobe COPJMP1]
    I{Left mouse button pressed?}
    J[Write 7fff to DMACON INTENA INTREQ — kill our state]
    K[Permit — re-enable task switching]
    L[Restore savedmacon and saveintena to DMACON and INTENA]
    M[LoadView saved view — hand display back to OS]
    N[Restore copinit to COP1LCH — strobe COPJMP1]
    O[WaitTOF twice — let display settle]
    P[CloseLibrary — RTS]

    A --> B --> C --> D --> E --> F --> G --> H --> I
    I -- "no — keep looping" --> I
    I -- "yes" --> J
    J --> K --> L --> M --> N --> O --> P
```

---

## The Code, Step by Step

### Step 1 — Open graphics.library

```asm
move.l  4.w, a6              ; ExecBase is always at address $00000004
lea     gfxname(pc), a1      ; a1 = "graphics.library" (PC-relative, position-independent)
moveq   #0, d0               ; version = 0 = accept any version
jsr     _LVOOpenLibrary(a6)  ; call Exec: OpenLibrary(name, version) → d0
tst.l   d0                   ; did it return NULL?
beq     .exit                ; yes → fail cleanly
move.l  d0, a5               ; no  → save GfxBase in a5 (safe register, not trashed by OS calls)
```

The `.w` on `4.w` encodes the address as a sign-extended 16-bit value in the
instruction, saving 2 bytes versus a full 32-bit address. This works because
$0004 fits in 16 bits.

### Step 2 — Save the OS View

```asm
move.l  gb_ActiView(a5), saveview   ; save *(a5 + $22) = GfxBase→ActiView
```

`gb_ActiView = $22` is a byte offset into the GfxBase C struct. Reading it gives
the pointer to the currently active View (the Workbench screen). We need this to
restore the display on exit.

### Step 3 — Save DMA and interrupt state

```asm
move.w  $dff000+DMACONR, d0   ; read current DMA enable bits from the read mirror
or.w    #$8000, d0             ; force bit 15 = 1 → turn it into a valid SET command
move.w  d0, savedmacon

move.w  $dff000+INTENAR, d0   ; same for interrupt enables
or.w    #$8000, d0
move.w  d0, saveintena
```

### Step 4 — Detach the OS from the display

```asm
move.l  a5, a6          ; a6 = GfxBase  (library calls expect their base in a6)
sub.l   a1, a1          ; a1 = NULL  (any register minus itself = 0; moveq only works on Dn)
jsr     _LVOLoadView(a6)    ; LoadView(NULL) — OS stops refreshing the display

move.l  a5, a6              ; reload a6 — library calls may trash it
jsr     _LVOWaitTOF(a6)     ; wait for vertical blank field 1

move.l  a5, a6              ; reload again
jsr     _LVOWaitTOF(a6)     ; wait for vertical blank field 2
                            ; (two calls needed to cover both interlace fields)
```

### Steps 5–7 — Claim the hardware

```asm
move.l  4.w, a6
jsr     _LVOForbid(a6)      ; increment Exec's forbid counter → task switching stops

lea     $dff000, a6         ; a6 = custom chip base for register-indirect access
move.w  #$7fff, INTENA(a6)  ; disable all interrupt levels  (CLEAR mode, all bits)
move.w  #$7fff, INTREQ(a6)  ; acknowledge all pending interrupt requests
move.w  #$7fff, DMACON(a6)  ; disable all DMA channels
```

`$7fff` in binary: `0111 1111 1111 1111` — bit 15 = 0 (CLEAR mode), bits 14-0
all 1 (affect every channel). One write silences everything.

### Step 8 — Install the copper list

```asm
move.l  #copper, COP1LCH(a6)   ; 32-bit write: fills COP1LCH (high) and COP1LCL (low)
                                ; must be absolute address — copper list is in a different section,
                                ; so PC-relative encoding is not available here

move.w  #$8280, DMACON(a6)     ; $8280 = 1000 0010 1000 0000
                                ;         ^              ^       bit 7  = COPEN  (copper DMA)
                                ;         |    ^                 bit 9  = DMAEN  (master switch)
                                ;         ^                      bit 15 = 1 → SET mode
                                ; must enable DMAEN or nothing works at all

move.w  d0, COPJMP1(a6)        ; writing anything to COPJMP1 is a strobe:
                                ; the value doesn't matter — the act of writing forces the
                                ; copper's PC back to COP1LCH and restarts execution
```

### Step 9 — Main loop

```asm
.mainloop:
    btst    #6, CIAA_PRA    ; test bit 6 of CIA-A Port A
                            ; Z=1 if bit was 0 (button pressed — active-low)
                            ; Z=0 if bit was 1 (button not pressed)
    bne.s   .mainloop       ; loop while Z=0 (not pressed)
                            ; .s = short branch, 2-byte instruction
```

The left mouse button is **active-low**: pressing it pulls bit 6 to ground (0).
The CIA normally keeps the line high (1) via a pull-up resistor.

### Steps 10–16 — Restore and exit

Essentially the takeover in reverse order. See the flowchart in the previous section.

---

## The Copper List in Detail

```asm
copper:
    dc.w $0100, $0200       ; MOVE BPLCON0 = $0200
                            ;   $0200 = 0000 0010 0000 0000
                            ;                ^              bit 9 = COLOR (colour mode on)
                            ;   bits 14-12 = 0 → no bitplanes, just background colour

    dc.w $0180, $0000       ; MOVE COLOR00 = black

    dc.w $4001, $fffe       ; WAIT line $40 (64), horiz 0, full mask, wait for blitter
    dc.w $0180, $0f00       ; MOVE COLOR00 = red   ($0RGB: R=15, G=0, B=0)

    dc.w $5001, $fffe       ; WAIT line $50 (80)
    dc.w $0180, $00f0       ; MOVE COLOR00 = green (R=0, G=15, B=0)

    dc.w $6001, $fffe       ; WAIT line $60 (96)
    dc.w $0180, $000f       ; MOVE COLOR00 = blue  (R=0, G=0, B=15)

    dc.w $7001, $fffe       ; WAIT line $70 (112)
    dc.w $0180, $0fff       ; MOVE COLOR00 = white (R=15, G=15, B=15)

    dc.w $ffff, $fffe       ; WAIT $ff/$7f with full mask = never matches → stall
                            ; copper halts here until next VBlank reloads COP1LCH
```

### Colour format

COLOR00 uses 12-bit RGB, one 4-bit nibble per channel: `$0RGB`.

| Value | R | G | B | Colour |
|---|---|---|---|---|
| `$0000` | 0 | 0 | 0 | Black |
| `$0f00` | 15 | 0 | 0 | Full red |
| `$00f0` | 0 | 15 | 0 | Full green |
| `$000f` | 0 | 0 | 15 | Full blue |
| `$0fff` | 15 | 15 | 15 | White |

### Visual result on screen

```
PAL frame — 312 lines (simplified)

line   0 │████████████████████████████│  ← black  (BPLCON0 + COLOR00 set at top of list)
         │                            │
line  64 │████████████████████████████│  ← red    (WAIT $40, then MOVE $0f00)
         │                            │
line  80 │████████████████████████████│  ← green  (WAIT $50, then MOVE $00f0)
         │                            │
line  96 │████████████████████████████│  ← blue   (WAIT $60, then MOVE $000f)
         │                            │
line 112 │████████████████████████████│  ← white  (WAIT $70, then MOVE $0fff)
         │                            │
line 255+│          (copper stalls — end sentinel $ffff,$fffe)
         │          vertical blank → restart from top
```

---

## Extending the Demo

### More bars

Add extra WAIT/MOVE pairs between the existing ones:

```asm
dc.w $4801, $fffe       ; WAIT line $48 (72) — halfway into the red bar
dc.w $0180, $0800       ; darker red
```

### Gradient bars

Add a WAIT+MOVE for every single scan line with a smoothly ramping colour value.
The copper list becomes tall but the effect is a smooth gradient. On real hardware
this is still free — the CPU does nothing.

### Moving bars

In the vertical blank interrupt (or using a Copper-triggered interrupt at line 0),
update the WAIT line numbers in the copper list with new values each frame. The bars
scroll up or down.

### Bitplane graphics

Set `BPLCON0` to use one bitplane (bit 12 = 1), set up `BPL1PT` to point at a
bitmap in chip RAM, and Agnus bitplane DMA will fetch and display it line by line.

### Hardware sprites

Point the `SPRxPT` registers at sprite data in chip RAM. Denise will overlay up to 8
sprites on top of the background, each 16 pixels wide, any height, anywhere on screen.

---

## Summary

```mermaid
graph LR
    subgraph "What lives where"
        CPU_CODE["Program code\ncan be anywhere\n  chip or fast RAM"]
        COPPER_LIST["Copper list\nMUST be in chip RAM\n  Agnus DMA can only reach chip RAM"]
        AUDIO["Audio samples\nMUST be in chip RAM\n  Paula DMA"]
        BITMAP["Bitmaps sprites\nMUST be in chip RAM\n  Agnus DMA"]
    end
```

Key rules to remember:

1. **Anything accessed by DMA must be in chip RAM.** This means copper lists,
   bitplanes, sprites, and audio samples. Use `SECTION name,data_c` and the OS
   loader will put it in chip RAM for you.

2. **Always save and restore OS state.** The four things to preserve are:
   `GfxBase→ActiView`, `DMACONR`, `INTENAR`, and `GfxBase→copinit`.

3. **The DMACON/INTENA set-clear protocol:** bit 15 = 1 enables, bit 15 = 0
   disables. Always OR with `$8000` before saving a read value so the restore
   write uses SET mode.

4. **The Copper is free.** Once you write the list address to `COP1LCH` and enable
   copper DMA, the Copper runs every frame with zero CPU involvement.
   Use it aggressively for any display-synchronised effect.

5. **LoadView(NULL) before touching COP1LCH.** Without it, the OS VBlank handler
   rewrites `COP1LCH` every 20 ms, overwriting your copper list immediately.
