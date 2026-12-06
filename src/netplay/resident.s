; ============================================================================
; resident.s - Ballblazer netplay: the part that stays in memory during play.
; ----------------------------------------------------------------------------
; Original code (no game bytes). Three pieces of code, one of state:
;   RESIDENT  $BC00-$BFFF  held the original loader, dead once the game runs.
;                          Also used by the lobby (serial driver, framing).
;   RES2      $0224-$02FF  OS variables the game never uses   } copied there
;   RES3      $0100-$01DF  floor of the stack page            } at launch
;   RES4 +    $098A-$0AFF  RAM the game never touches (tools/memprofile.py,
;   STATE                  tools/readtest.py); the launch spares it from the
;                          game's start-up clear and clears it itself
;   PG2       $0202-$0215  OS interrupt vectors nobody calls through any more
;   PG3       $0218-$0221  OS timers nobody counts any more
;
; MODEL: deterministic lockstep. Both machines run the *same* game simulation,
; tick for tick, and exchange nothing but controller inputs:
;
;   * The game's whole simulation is one routine (the "tick", G_TICK) normally
;     run once per frame. We wedge its entry (`hook`). A tick runs only when the
;     inputs of BOTH players for that tick are known; otherwise the frame is
;     skipped and the game simply waits (it never diverges).
;   * A local input sampled while tick T runs is scheduled for tick T+delay, and
;     sent to the peer in the meantime. `delay` hides the network round trip.
;   * Everything else the tick used to read from hardware is virtualised: the
;     joystick/trigger/console/keyboard reads now read the v_* bytes below, and
;     POKEY's RANDOM is replaced by a seeded generator (`prng`) that both sides
;     step identically.
;   * The one piece of simulation state the stock game updates from a display
;     interrupt (each craft's facing) is latched here instead, once per tick.
;   * Every 64 ticks both sides checksum the simulation's RAM (simcells.inc)
;     and compare: a desync cannot go unnoticed.
;
; LINK: FujiNet "NetStream" - a raw serial <-> network bridge - at 2400 baud,
; interrupt driven. The low rate is deliberate: the game's display kernels
; keep IRQs masked for 3.3 ms at a time and POKEY buffers one byte, so bytes
; must be more than that apart. FULL DUPLEX: both sides stream all the time;
; every frame repeats all of the sender's inputs the other side has not yet
; acknowledged, so a lost frame costs nothing.
;
; Two ways to clock POKEY's serial port (cfg_link bit 7):
;   EXT  a real FujiNet drives the serial clock line (NetStream flags $0C) and
;        POKEY runs both directions on it (SKCTL mode 0): no sound voice is
;        used and the game keeps all four - its music exactly as composed.
;   INT  voices 3+4 are the baud generator (what emulators that relay
;        NetStream require); the game's four voices are mixed onto two (`mix`).
;
; Frame (also a valid frame of the FujiNet game relay's protocol, so relayed
; play needs no translation):
;     LEN TYPE BODY... CKA CKB      LEN = bytes after it (TYPE..CKB)
;     CKA/CKB: a = $5A, b = $C3; for LEN, TYPE, BODY: a += byte, b += a
;   TYPE $06 DATA  BODY = ACK BASE RUN...
;          ACK  the first tick of the receiver's inputs the sender still lacks
;          BASE the tick the first RUN starts at (the sender's oldest
;               unacknowledged input)
;          RUN  bits 0-4 input code, bits 5-7 (repeat count - 1)
;   TYPE $07 SUM   BODY = EPOCH A B     the checksum of 64 ticks of state
;   (A relay's other messages - "opponent left", say - are not frames of this
;   shape and are skipped; silence then ends the match.)
;   input code: bits 0-3 joystick (as PORTA reads it, 0 = pushed) or, using the
;         physically impossible stick combinations, a key: 1 START, 2 SELECT,
;         3 OPTION, 4 SPACE, 8 ESC, 12 RETURN.  bit 4 = trigger pressed.
;
; Build with -D TEST=1 for the emulator test rig: the serial port is replaced
; by two RAM mailboxes that the rig shuttles between two emulators.
; ============================================================================

        .include "hw.inc"
        .include "game.inc"
        .include "simcells.inc"

.ifndef TEST
TEST = 0
.endif

        .export cfg_role, cfg_delay, cfg_baud, rnd0, rnd1, cfg_link
        .export hook, idle, irq, prng, mix, dli_a, dli_b
        .export v_porta, v_trig0, v_trig1, v_consol, v_kbcode, v_irqst, sink
        .export net_mode, txbuf, finish, tx_start, tx_len, lb_w
        .export hw_init, sample
        .export sum_ok, sum_bad, quiet, lost
        .export LRING, RRING, LBUF, T_DATA, T_SUM
        .export tick, l_wr, l_base, r_wr, tx_busy, rx_n
.if TEST
        .export test_hit, TXBOX, RXBOX, TEST_STOP_EN, TEST_STOP, TRACE
.endif

T_DATA    = $06                 ; (the relay's INPUT)
T_SUM     = $07                 ; (the relay's CRC)
NEUTRAL   = $0F
RUNS      = 6                   ; at most this many runs in one DATA frame
FRAME_MAX = 12                  ; longest frame (LEN 11 + the LEN byte)
KEEP      = 8                   ; with nothing new, still send every 8 frames
LOST_HI   = 3                   ; $300 frames (12.8 s) without a valid frame
CK_A      = $5A
CK_B      = $C3

LBUF      = $3700               ; lobby only: raw received bytes (a ring) -
                                ;   between the OS screen and RAMTOP ($3800)

        .segment "RESIDENT"

; ---- configuration, filled in by the lobby (tools/mkdisk.py knows the order)
cfg_role:   .byte 0             ; $00 = host (player 1), $80 = client (player 2)
cfg_delay:  .byte 5             ; input delay in ticks
cfg_baud:   .byte 109           ; AUDF3 for 2400 baud (109 NTSC / 106 PAL)
rnd0:       .byte $C3           ; shared random seed
rnd1:       .byte $5A
cfg_link:   .byte 0             ; bit 7 EXT clock (full sound), bit 6 relayed

; ---------------------------------------------------------------------------
; hook - replaces the first two instructions of the game's logic tick.
; Entered with G_BUSY = $FF (the game's own re-entrancy guard), from the VBI
; or from the main loop's catch-up path, IRQs masked.
; ---------------------------------------------------------------------------
hook:   lda hw_ready            ; first tick: the game's start-up has just
        bne :+                  ;   cleared STATE - set the link up again
        jsr arm
:       lda in_irq              ; did the VBI land inside our IRQ handler?
        bne @noirq              ;   then leave IRQs masked for this tick, and
        cli                     ;   the transmitter to the handler
        php                     ; keep the transmitter busy
        sei
        jsr tx_kick
        plp
@noirq:
.if TEST
        jsr test_poll
.endif
        ; ---- is the opponent still there? (a relay's "opponent left" is
        ; not decoded: the silence that follows says the same)
        inc quiet
        bne :+
        inc quiet+1
        lda quiet+1
        cmp #LOST_HI
        bcc :+
        ldx #<m_gone
        lda #>m_gone
        jmp lost
:       lda sum_bad             ; ... and do we still agree?
        beq :+
        ldx #<m_sync
        lda #>m_sync
        jmp lost
:
.if TEST
        lda TEST_STOP_EN        ; rig: freeze both machines on the same tick
        beq :+                  ;   so their memory can be compared
        lda tick
        cmp TEST_STOP
        bne :+
        jmp test_hit
:
.endif
        ; ---- may this tick run? we need the peer's input for it ...
        lda r_wr
        cmp tick
        bne :+
@stall: inc G_BUSY              ; what the end of a real tick does
        rts
:       lda l_wr                ; ... and room to queue ours
        sec
        sbc l_base
        cmp #56
        bcs @stall

        jsr sample              ; our controller now -> tick + delay
        pha
        lda l_wr
        and #$3F
        tax
        pla
        sta LRING,x
        inc l_wr

        jsr sum_step            ; checksum this tick's state (before it moves)
.if TEST
        jsr trace
.endif

        lda tick                ; both players' inputs for THIS tick
        and #$3F
        tax
        lda LRING,x
        ldy RRING,x
        bit cfg_role
        bpl :+
        sta h_tmp               ; client: we are player 2
        tya
        ldy h_tmp
:       sta h_tmp               ; A = player 1, Y = player 2
        lda #7
        sta v_cons
        lda #$FF
        sta v_irqst
        tya
        ldx #1
        jsr one
        asl a
        asl a
        asl a
        asl a
        sta v_porta
        lda h_tmp
        ldx #0
        jsr one
        ora v_porta
        sta v_porta
        lda v_cons              ; console keys: either player may press them
        sta v_consol

        ; facing: the stock game latches request -> current from a display
        ; interrupt (timing differs per machine); do it per tick instead
        lda G_FACE_REQ1
        cmp G_FACE_CUR1
        beq :+
        sta G_FACE_CUR1
        dec G_FACE_FLAG
:       lda G_FACE_REQ2
        cmp G_FACE_CUR2
        beq :+
        sta G_FACE_CUR2
        dec G_FACE_FLAG
:
        jsr prng                ; stir once per tick
        inc tick
        inc G_TICKCNT           ; the two instructions we displaced
        lda #$00
        jmp G_TICK_RESUME

; ---------------------------------------------------------------------------
; sample - read the local controller (always joystick port 1) -> input code
; ---------------------------------------------------------------------------
sample: lda CONSOL
        and #7
        cmp #7
        beq @nocon
        ldx #1
        lsr a
        bcc @sp                 ; START
        inx
        lsr a
        bcc @sp                 ; SELECT
        inx                     ; OPTION
@sp:    txa
        rts
@nocon: lda SKSTAT
        and #$04                ; 0 = a key is down
        bne @stick
        lda KBCODE
        and #$3F
        ldx #4
        cmp #$21
        beq @sp
        ldx #8
        cmp #$1C
        beq @sp
        ldx #12
        cmp #$0C
        beq @sp
@stick: lda PORTA
        and #$0F
        tax
        and #$03                ; up+down or left+right at once can't happen
        beq @bad                ; on a real stick; those codes mean keys
        txa
        and #$0C
        beq @bad
        txa
        bne @trig
@bad:   lda #NEUTRAL
@trig:  ldx TRIG0
        bne :+
        ora #$10
:       rts

; ---------------------------------------------------------------------------
; finish - complete the frame in txbuf: X = bytes of TYPE + BODY (already at
; txbuf+1..). Writes LEN and the two check bytes; tx_len = the whole frame.
; ---------------------------------------------------------------------------
finish: inx                     ; + the two check bytes
        inx
        stx txbuf               ; LEN
        dex                     ; bytes covered: LEN .. end of BODY
        stx f_n
        ldx #0
        jsr check
        sta txbuf,x             ; (X = f_n: the first check byte's slot)
        tya
        sta txbuf+1,x
        inx
        inx
        stx tx_len
        rts

; check: A, Y = the two check bytes of the f_n bytes at txbuf+X (X = 0 for
; txbuf, rxbuf-txbuf for rxbuf); returns X advanced by f_n.
check:  lda #CK_B
        sta f_b
        lda #CK_A
        ldy f_n
:       clc
        adc txbuf,x
        pha
        clc
        adc f_b
        sta f_b
        pla
        inx
        dey
        bne :-
        ldy f_b
        rts

; ---------------------------------------------------------------------------
; rx_byte: A = a received byte. In the lobby (net_mode <> 0) it just goes into
; the lobby's ring; in a match it is assembled into frames (`frame`).
; ---------------------------------------------------------------------------
rx_byte:
        ldx net_mode
        bne :+
        jmp frame
:       ldx lb_w
        sta LBUF,x
        inc lb_w
        rts

.if TEST
; ---------------------------------------------------------------------------
; test transport: RAM mailboxes instead of the serial port. The rig collects
; TXBOX every 16 frames; until it has, the "transmitter" is busy (a link that
; carries one frame per 16 frames, each way).
; ---------------------------------------------------------------------------
tx_start:
        ldx tx_len
        stx TXBOX
:       lda txbuf-1,x
        sta TXBOX,x
        dex
        bne :-
        rts

tx_kick:
        lda TXBOX
        ora net_mode
        bne :+
        jsr build
        bcc :+
        jmp tx_start
:       rts

test_poll:
        lda RXBOX
        beq @none
        lda #0
        sta f_t
:       ldx f_t
        lda RXBOX+1,x
        jsr rx_byte
        inc f_t
        lda f_t
        cmp RXBOX
        bcc :-
        lda #0
        sta RXBOX
@none:  rts

hw_init:
        lda #1
        sta hw_ready
        rts

TXBOX:      .res 16             ; [len][bytes..]  written here, rig collects
RXBOX:      .res 16             ; [len][bytes..]  rig delivers, we consume
TEST_STOP_EN: .res 1            ; rig: stop both machines at tick TEST_STOP
TEST_STOP:  .res 1

; trace: the running checksum after each slice, per epoch parity - when the
; two machines disagree the rig finds the first slice that differs
trace:  lda tick
        and #63
        cmp #SIMCELLS_N
        bcs @r
        tax
        lda s_ep                ; the epoch being folded is s_ep + 1
        and #1
        bne :+
        txa
        adc #SIMCELLS_N         ; (carry clear)
        tax
:       lda s_b
        sta TRACE,x
@r:     rts
TRACE:      .res 2*SIMCELLS_N

test_hit:                       ; tick == TEST_STOP: stall, like the hook does
        inc G_BUSY              ;   (also a rig breakpoint: the exact moment a
        rts                     ;    machine reaches the frozen tick)

irq:    rti

.else
; ---------------------------------------------------------------------------
; serial port (POKEY) - interrupt driven, full duplex
; ---------------------------------------------------------------------------
; tx_start: send txbuf[0..tx_len). Call with IRQs masked, transmitter idle.
tx_start:
        lda #1
        sta tx_busy
        sta tx_pos
        lda irqen               ; arm "next byte" BEFORE the first byte goes
        ora #IRQ_SEROUT         ;   out: POKEY raises it the moment that byte
        sta irqen               ;   enters the shifter, and an event that
        sta IRQEN               ;   finds its enable bit clear is lost
        lda txbuf
        sta SEROUT
        rts

; tx_kick: in a match, start the next frame if the transmitter is idle and
; there is something to say. Call with IRQs masked.
tx_kick:
        lda tx_busy
        ora net_mode            ; (the lobby sends its own frames)
        bne :+
        jsr build
        bcc :+
        jmp tx_start
:       rts

; hw_init: (re)claim POKEY after the game's own init wiped it
hw_init:
        lda #0
        sta IRQEN
        sta tx_busy
        sta rx_n
        bit cfg_link
        bmi @ext
        lda #$28                ; INT: voice 3 at 1.79 MHz, 3+4 joined -
        sta AUDCTL              ;   the baud generator
        lda cfg_baud
        sta AUDF3
        lda #1
        sta AUDF4
        lda #0
        sta AUDC3
        sta AUDC4
        lda #SK_INT
        bne @sk
@ext:   lda #SK_EXT             ; EXT: both directions on FujiNet's clock
@sk:    sta SKCTL
        sta SKRES
        lda #IRQ_SERIN
        sta irqen
        sta IRQEN
        lda #1
        sta hw_ready
        rts

; irq: the only IRQ sources we enable are the two serial ones
irq:    inc in_irq
        pha
        txa
        pha
        tya
        pha
        lda #IRQ_SERIN
        bit IRQST               ; 0 = pending
        bne @n1
        jsr ack
        sta SKRES               ; clear framing / overrun flags (the check
        lda SERIN               ;   bytes reject a damaged frame)
        jsr rx_byte
@n1:    lda #IRQ_SEROUT
        bit irqen
        beq @done
        bit IRQST
        bne @done
        jsr ack
        ldx tx_pos
        cpx tx_len
        bcs @next
        lda txbuf,x
        sta SEROUT
        inc tx_pos
        bne @done
@next:  lda #0                  ; frame handed over: the next one follows
        sta tx_busy             ;   straight on, or the line rests
        lda irqen
        and #<~IRQ_SEROUT
        sta irqen
        sta IRQEN
        jsr tx_kick
@done:  dec in_irq
        ldx dli_pending         ; a display kernel left its closing routine
        beq @exit               ;   to us (see dli_a): run it now, with IRQs
        lda #0                  ;   enabled - our own work is finished
        sta dli_pending
        cli
        dex
        bne :+
        jsr G_DLI_WORK_1
        jmp @exit
:       jsr G_DLI_WORK_2
@exit:  pla
        tay
        pla
        tax
        pla
        rti

ack:    lda #0                  ; acknowledge (clear the enables), re-arm
        sta IRQEN
        lda irqen
        sta IRQEN
        rts
.endif

; ---------------------------------------------------------------------------
; frame - add A to the frame being assembled; when one is complete and its
; check bytes agree, act on it. The stream has no gaps and bytes can be lost,
; so a frame is recognised by its shape: a plausible LEN, a known TYPE, the
; check bytes. Anything else is shifted out one byte at a time.
; ---------------------------------------------------------------------------
frame:  ldx rx_n
        sta rxbuf,x
        inc rx_n
@look:  lda rx_n
        beq @ret
        ldx rxbuf               ; LEN
        cpx #5                  ; TYPE + 2 at least + two check bytes
        bcc @shift
        cpx #FRAME_MAX
        bcs @shift
        cmp #2
        bcc @ret
        ldy rxbuf+1             ; TYPE
        cpy #T_DATA
        beq :+
        cpy #T_SUM
        bne @shift
:       inx                     ; whole frame = LEN + 1
        cpx rx_n
        bne @ret                ; (not complete yet; never longer)
        dex                     ; checked bytes: LEN .. BODY = LEN - 1
        dex
        stx f_n
        ldx #rxbuf-txbuf
        jsr check
        cmp txbuf,x
        bne @shift
        tya
        cmp txbuf+1,x
        bne @shift
        lda #0                  ; a valid frame: the opponent is there
        sta quiet
        sta quiet+1
        lda rxbuf+1
        cmp #T_DATA
        bne :+
        jsr got_data
        jmp @done
:       jsr got_sum
@done:  lda #0
        sta rx_n
@ret:   rts
@shift: ldx #0                  ; not a frame: drop the first byte, look again
:       lda rxbuf+1,x
        sta rxbuf,x
        inx
        cpx rx_n
        bcc :-
        dec rx_n
        jmp @look

; ---------------------------------------------------------------------------
; got_data: the opponent's inputs and acknowledgement (IRQ context)
; ---------------------------------------------------------------------------
got_data:
        lda rxbuf+2             ; ACK: they have ours up to here
        sec
        sbc l_base
        sta f_i
        lda l_wr
        sec
        sbc l_base
        cmp f_i                 ; within what we have sent?
        bcc :+
        lda rxbuf+2
        sta l_base
:       lda rxbuf               ; runs = LEN - 5
        sec
        sbc #5
        beq @ret
        sta f_n
        lda r_wr                ; how many of their ticks we already have
        sec
        sbc rxbuf+3             ; BASE
        bmi @ret                ; (a gap: cannot happen, ignore)
        sta f_i
        ldy #4
@run:   lda rxbuf,y
        and #$1F
        sta f_c
        lda rxbuf,y
        lsr a
        lsr a
        lsr a
        lsr a
        lsr a
        tax                     ; repeats - 1
@tick:  lda f_i
        beq @new
        dec f_i                 ; already have this one
        bpl @nx                 ; (always)
@new:   lda r_wr                ; room in the ring? (never more than 60 ahead)
        sec
        sbc tick
        cmp #60
        bcs @ret
        lda r_wr
        and #$3F
        sty f_y
        tay
        lda f_c
        sta RRING,y
        ldy f_y
        inc r_wr
@nx:    dex
        bpl @tick
        iny
        dec f_n
        bne @run
@ret:   rts

; ===========================================================================
; Second resident chunk: runs at $0224 (OS variable space that is dead once
; the game owns the machine); the lobby copies it there just before launch.
; ===========================================================================
        .segment "RES2"

; ---------------------------------------------------------------------------
; dli_a / dli_b - each view's display kernel (a display-list interrupt that
; owns the CPU for 51 scanlines, 3.3 ms) ends by calling a long table-update
; routine, still inside the interrupt and so with IRQs masked - on alternate
; frames that adds up to ~11 ms. A serial byte lasts 4.2 ms, so that would
; lose data. The kernel proper is over by then; let IRQs back in.
; (If the kernel happened to interrupt our own IRQ handler, enabling IRQs here
; would re-enter it; the routine is then handed to that handler to run on its
; way out - see the end of `irq`.)
; ---------------------------------------------------------------------------
dli_a:  ldx #0
        beq dli_go
dli_b:  ldx #1
dli_go: lda in_irq              ; did this kernel interrupt our IRQ handler?
        bne @defer              ;   then IRQs must stay masked until it is
        cli                     ;   done - it runs the routine itself, later
        txa
        bne :+
        jmp G_DLI_WORK_1
:       jmp G_DLI_WORK_2
@defer: inx
        stx dli_pending         ; 1 / 2 = which routine is owed
        rts

; ---------------------------------------------------------------------------
; one - decode one player's input code.
;   in : A = code, X = player (0/1)
;   out: A = joystick nibble for the game; v_trig0,x set; keys -> v_cons /
;        v_kbcode + v_irqst
; ---------------------------------------------------------------------------
one:    tay
        and #$10
        eor #$10
        sta v_trig0,x           ; 0 = pressed, like TRIGn
        tya
        and #$0F
        cmp #4
        bcc @cons
        tay
        and #$03
        beq @key
        lda #0                  ; an ordinary stick position
        sta prev,x
        tya
        rts
@cons:  tay                     ; 1..3 = START / SELECT / OPTION held
        beq @none
        lda v_cons
        and consmask-1,y
        sta v_cons
@none:  lda #0
        sta prev,x
        lda #NEUTRAL
        rts
@key:   tya                     ; 4/8/12 = a key; report the press once
        cmp prev,x
        beq @held
        sta prev,x
        lsr a
        lsr a
        tay
        lda keytab-1,y
        sta v_kbcode
        lda #$BF                ; "keyboard IRQ pending" as IRQST shows it
        sta v_irqst
@held:  lda #NEUTRAL
        rts

consmask:   .byte %110, %101, %011      ; START, SELECT, OPTION (0 = pressed)
keytab:     .byte $21, $1C, $0C         ; SPACE, ESC, RETURN keycodes

; ---------------------------------------------------------------------------
; mix - (INT clock only) replaces the game's 8-register sound commit.
;
; The game stages four voices in zero page (frequency, control) three bytes
; apart: voice 4 at $F0, 3 at $F3, 2 at $F6, 1 at $F9. With POKEY voices 3+4
; as the baud generator only two can be heard. All four use the same clock
; and any of them plays unchanged on either remaining POKEY voice, so each
; tick we play the TWO LOUDEST (ties: voice 1 > 2 > 3 > 4), leaving a voice on
; the POKEY channel it already had so that it does not click. (With FujiNet's
; clock - EXT - this is not patched in: the game plays all four itself.)
; ---------------------------------------------------------------------------
mix:    txa
        pha
        tya
        pha
        ldy #$FF                ; nothing excluded
        jsr loudest
        stx m_a
        ldy m_a                 ; the runner-up, excluding the winner
        jsr loudest             ; -> X
        cpx m_p1                ; runner-up already on POKEY voice 1?
        beq @swap
        lda m_a
        cmp m_p2                ; winner already on POKEY voice 2?
        bne @keep
@swap:  ldy m_a                 ; (voice 1, voice 2) = (runner-up, winner)
        stx m_a
        tya
        tax
@keep:  stx m_p2
        lda G_V4F,x
        sta AUDF2
        lda G_V4C,x
        sta AUDC2
        ldx m_a
        stx m_p1
        lda G_V4F,x
        sta AUDF1
        lda G_V4C,x
        sta AUDC1
        pla
        tay
        pla
        tax
        rts

; loudest: X = zero-page offset (0/3/6/9) of the voice with the highest
; volume, skipping offset Y. Later voices win ties, so voice 1 beats 4.
loudest:
        sty m_t
        lda #0
        sta m_best
        ldx #0
@l:     cpx m_t
        beq @n
        lda G_V4C,x
        and #$0F
        cmp m_best
        bcc @n
        sta m_best
        stx m_idx
@n:     inx
        inx
        inx
        cpx #12
        bne @l
        ldx m_idx
        rts

; ===========================================================================
; Third resident chunk: runs at $0100, the floor of the stack page (the game's
; stack never comes within a hundred bytes of it); copied there at launch.
; ===========================================================================
        .segment "RES3"

; ---------------------------------------------------------------------------
; idle - the game's main loop jumps here instead of straight back to its top.
; The stock game runs with IRQs masked forever; the serial port needs them.
; ---------------------------------------------------------------------------
idle:   cli
        jmp G_IDLE

; ---------------------------------------------------------------------------
; prng - stands in for every `LDA RANDOM` in the game. 16-bit Galois LFSR.
; Returns A (flags set), preserves X and Y. rnd0/rnd1 double as the operands
; of the game's `CMP RANDOM` / `LDY RANDOM` sites.
; ---------------------------------------------------------------------------
prng:   lda rnd0
        asl a
        rol rnd1
        bcc :+
        eor #$2D
:       sta rnd0
        eor rnd1
        rts

; ---------------------------------------------------------------------------
; build - the next frame to send -> txbuf, carry set (clear: nothing to say).
; A checksum owed goes first; otherwise DATA: our ACK and every input the
; opponent has not acknowledged, run-length coded, oldest first.
; ---------------------------------------------------------------------------
build:  lda s_send
        beq @data
        dec s_send
        lda #T_SUM
        sta txbuf+1
        ldx #2                  ; EPOCH A B
:       lda s_ep,x
        sta txbuf+2,x
        dex
        bpl :-
        ldy #5
        jmp @end
@data:  lda l_wr                ; anything to say?
        cmp l_base
        bne @go                 ; unacknowledged inputs: (re)send them
        lda r_wr
        cmp b_ack
        bne @go                 ; a new acknowledgement
        inc b_keep
        lda b_keep
        cmp #KEEP
        bcs @go                 ; still alive
        clc
        rts
@go:    lda #0
        sta b_keep
        lda #T_DATA
        sta txbuf+1
        lda r_wr
        sta b_ack
        sta txbuf+2
        lda l_base
        sta txbuf+3
        sta b_x
        ldy #4
@next:  lda b_x
        cmp l_wr
        beq @end
        cpy #4+RUNS
        bcs @end
        and #$3F
        tax
        lda LRING,x
        sta b_c
        ldx #0                  ; repeats - 1
@same:  inc b_x
        lda b_x
        cmp l_wr
        beq @emit
        cpx #7
        bcs @emit
        and #$3F
        sty b_y
        tay
        lda LRING,y
        ldy b_y
        cmp b_c
        bne @emit
        inx
        bne @same
@emit:  txa
        asl a
        asl a
        asl a
        asl a
        asl a
        ora b_c
        sta txbuf,y
        iny
        bne @next
@end:   tya                     ; TYPE + BODY = Y - 1 bytes
        tax
        dex
        jsr finish
        sec
        rts

; ---------------------------------------------------------------------------
; arm - the first tick of a match (STATE was cleared at launch).
; The first `delay` ticks of both players run on neutral input.
; Last in RES3, nearest the stack: it is never needed again, so the stack
; may grow over it (in the emulator it comes within 5 bytes of RES3's end).
; ---------------------------------------------------------------------------
arm:    ldx cfg_delay
        stx l_wr
        stx l_base
        stx r_wr
        lda #NEUTRAL
:       sta LRING-1,x
        sta RRING-1,x
        dex
        bne :-
        jmp hw_init

; ===========================================================================
; Fourth resident chunk: runs at $098A, ahead of STATE in the block the game
; never touches; copied there at launch.
; ===========================================================================
        .segment "RES4"

; got_sum: the opponent's checksum for one 64-tick epoch
got_sum:
        lda rxbuf+2             ; epoch number
        and #1
        tax
        lda rxbuf+2
        sta s_tn,x
        lda rxbuf+3
        sta s_ta,x
        lda rxbuf+4
        sta s_tb,x
        lda #1
        sta s_tv,x              ; (set last: the hook may be looking)
        rts

; ---------------------------------------------------------------------------
; sum_step - one slice of the state checksum, at the start of every tick.
; Entry (tick & 63) of simcells.inc is folded in; at entry 63 the epoch's
; checksum is complete: keep it, send it (twice). 32 ticks later compare it
; with the other side's (which is at most `delay` ticks away and has had time
; to arrive; a SUM frame lost twice over just means one epoch unchecked).
; ---------------------------------------------------------------------------
sum_step:
        lda tick
        and #63
        cmp #SIMCELLS_N
        bcs @last
        tax
        lda sc_len,x
        sta s_n
        lda sc_lo,x
        sta @rd+1
        lda sc_hi,x
        sta @rd+2
        ldx #0
@rd:    lda $FFFF,x
        clc
        adc s_a
        sta s_a
        clc
        adc s_b
        sta s_b
        inx
        cpx s_n
        bne @rd
        rts
@last:  cmp #31                 ; half an epoch on: the other side's sum
        bne :+                  ;   for the last one is in by now
        jmp sum_cmp
:       cmp #63
        bne @ret
        php                     ; epoch complete. (The transmitter may build
        sei                     ;   a SUM frame from its IRQ: never let it
        inc s_ep                ;   see a half-updated EPOCH A B)
        lda s_a
        sta s_oa
        lda s_b
        sta s_ob
        lda #2
        sta s_send
        plp
        lda #0
        sta s_a
        sta s_b
@ret:   rts

sc_lo:  .byte SIMCELLS_LO
sc_hi:  .byte SIMCELLS_HI
sc_len: .byte SIMCELLS_LEN

; ===========================================================================
; The rest of the game-only code (RESIDENT has room for it)
; ===========================================================================
        .segment "RESIDENT"

; sum_cmp: the other side's sum for our last epoch, if it came: compare
sum_cmp:
        lda s_ep
        and #1
        tax
        lda s_tv,x
        beq @r
        lda #0
        sta s_tv,x
        lda s_tn,x
        cmp s_ep
        bne @r
        lda s_ta,x
        cmp s_oa
        bne @bad
        lda s_tb,x
        cmp s_ob
        bne @bad
        inc sum_ok
@r:     rts
@bad:   inc sum_bad
        rts

; ---------------------------------------------------------------------------
; lost - X/A = message (lo/hi): the opponent is gone (silent for 12.8 s, or
; the relay says so) or the two games disagree. Stop the game, say so, and let
; OPTION reboot the Atari (and so the FujiNet's disk: back to the lobby).
; OPTION, not START: it is still held when the OS starts again, which keeps
; BASIC out of the way on an XL/XE (as at power-on), where a held START
; would ask for a cassette boot.
; ---------------------------------------------------------------------------
lost:   sei
        stx dl_msg
        sta dl_msg+1
        lda #0
        sta NMIEN               ; no more game interrupts
        sta IRQEN
        sta DMACTL
        sta GRACTL              ; sprites off
        sta PRIOR
        sta COLBK
        ldx #7
:       sta AUDF1,x             ; silence
        dex
        bpl :-
        lda #<dl
        sta DLISTL
        lda #>dl
        sta DLISTH
        lda #$E0                ; the OS's character set
        sta CHBASE
        lda #2
        sta CHACTL
        lda #$0E
        sta COLPF0
        lda #$21                ; narrow playfield, display list DMA
        sta DMACTL
:       lda CONSOL              ; OPTION reboots
        and #4
        bne :-
        jmp COLDSV

.macro  SCR s                   ; text as screen codes
        .repeat .strlen(s), i
        .byte .strat(s, i) - $20
        .endrep
.endmacro
dl:     .byte $70, $70, $70, $70, $70, $70, $70, $70, $70, $70
        .byte $46               ; big text, 16 characters
dl_msg: .word 0
        .byte $70, $46
        .word m_start
        .byte $41
        .word dl
m_gone: SCR "   NO ANSWER    "
m_sync: SCR "  OUT OF SYNC   "
m_start:SCR "  PRESS OPTION  "

; ---- state -----------------------------------------------------------------
; ZP and STATE: cleared at launch / by the game's start-up, (re)armed by `arm`.
; PG2: the OS's IRQ dispatch vectors - our handler takes every IRQ before the
; OS would read them. Game-time variables only (the lobby still uses SIO).
        .segment "PG2"
s_tn:       .res 2              ; the other side's sums, by epoch & 1:
s_ta:       .res 2              ;   epoch, A, B, valid
s_tb:       .res 2
s_tv:       .res 2
prev:       .res 2              ; last key code per player (edge detect)
m_p1:       .res 1              ; mix: what POKEY voice 1 played last tick
m_p2:       .res 1              ;      what POKEY voice 2 played last tick
m_t:        .res 1
m_best:     .res 1
m_idx:      .res 1
s_ep:       .res 1              ; epochs completed      } in this order:
s_oa:       .res 1              ; our sum for the last  } a SUM frame's
s_ob:       .res 1              ;   epoch               } body
sum_ok:     .res 1              ; epochs both sides agreed on (diagnostic)
sum_bad:    .res 1              ; ... and disagreed on

; PG3: the OS's countdown timers (its VBI, which counted them, no longer runs).
; Game-time variables only.
        .segment "PG3"
s_a:        .res 1              ; checksum being folded
s_b:        .res 1
h_tmp:      .res 1              ; the hook's own scratch
v_cons:     .res 1
m_a:        .res 1              ; mix: voice (offset) chosen for POKEY voice 1
b_ack:      .res 1              ; build: the ACK we last sent
b_keep:     .res 1              ;        frames we had nothing to say
b_x:        .res 1
b_c:        .res 1
b_y:        .res 1

        .segment "STATE"
LRING:      .res 64             ; our inputs,   indexed by tick & 63
RRING:      .res 64             ; their inputs, indexed by tick & 63
tick:       .res 1              ; next tick to run
l_wr:       .res 1              ; next free slot for our inputs
l_base:     .res 1              ; first of ours the peer has not acknowledged
r_wr:       .res 1              ; first tick whose peer input we lack
rx_n:       .res 1              ; bytes of the frame being received
irqen:      .res 1              ; what IRQEN holds
tx_busy:    .res 1
f_n:        .res 1              ; frame/check scratch (IRQ context)
f_b:        .res 1
f_i:        .res 1
quiet:      .res 2              ; frames since the last valid frame
hw_ready:   .res 1
in_irq:     .res 1
net_mode:   .res 1              ; 0 = a match (frames), else the lobby (raw)
lb_w:       .res 1              ; lobby ring write index
tx_len:     .res 1
tx_pos:     .res 1
f_c:        .res 1
f_y:        .res 1
f_t:        .res 1
dli_pending:.res 1              ; display routine owed by the IRQ handler (0/1/2)
; what the patched game reads instead of the hardware
v_porta:    .res 1
v_trig0:    .res 1
v_trig1:    .res 1
v_consol:   .res 1
v_kbcode:   .res 1
v_irqst:    .res 1
s_n:        .res 1
s_send:     .res 1              ; times still to send it
sink:       .res 1              ; where redirected hardware writes go
txbuf:      .res FRAME_MAX      ; frame being sent
rxbuf:      .res FRAME_MAX      ; frame being received (right after txbuf:
                                ;   `check` reaches it as txbuf + X)
