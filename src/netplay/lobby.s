; ============================================================================
; lobby.s - Ballblazer netplay: boot-time front end (runs once, then is gone).
; ----------------------------------------------------------------------------
; Original code. Loaded at $2000 by the patched disk and run INSTEAD of the
; game's own start address. The OS is still alive here, so the screen editor
; does the talking. It:
;   1. checks that the game image in memory is the supported one;
;   2. asks FujiNet for this machine's address, the player's name (the FujiNet
;      Lobby's user name) and how to clock the serial port;
;   3. offers ONLINE (a game relay server: pick an opponent from the list of
;      players waiting there), DIRECT (type the other Atari's address) or,
;      with just RETURN, the stock local game;
;   4. switches FujiNet into NetStream mode (TCP to the relay, or UDP straight
;      to the other Atari) and agrees on roles, the shared random seed and the
;      input delay;
;   5. patches the game in RAM so its tick goes through resident.s, and starts
;      the game. From the very first tick both machines are in lockstep, so
;      title screen, options and the match itself are all mirrored.
;
; -D TEST=1 skips 1-4 (the rig sets role/seed directly and plays postman).
; -D NOFUJI=1 answers the FujiNet commands itself (the serial test build);
; -D FORCE_EXT=1 then also picks FujiNet's serial clock, as real hardware does.
; ============================================================================

        .include "hw.inc"
        .include "game.inc"

        .import cfg_role, cfg_delay, cfg_baud, rnd0, rnd1, cfg_link
        .import hook, idle, irq, prng, mix, dli_a, dli_b
        .import v_porta, v_trig0, v_trig1, v_consol, v_kbcode, v_irqst, sink
        .import net_mode, txbuf, finish, tx_start, tx_len, lb_w
        .import tx_busy
        .import hw_init, LBUF
        .import __RES2_LOAD__, __RES2_RUN__, __RES2_SIZE__
        .import __RES3_LOAD__, __RES3_RUN__, __RES3_SIZE__
        .import __RES4_LOAD__, __RES4_RUN__, __RES4_SIZE__
        .import __PG2_RUN__, __PG2_SIZE__, __PG3_RUN__, __PG3_SIZE__

.ifndef TEST
TEST = 0
.endif
.ifndef NOFUJI
NOFUJI = 0
.endif
.ifndef FORCE_EXT
FORCE_EXT = 0
.endif
.ifndef APPKEY
APPKEY = 0                      ; the FujiNet Lobby's key for this game, once
.endif                          ;   it has one (0 = none: ask for the server)
.ifndef SRV_PORT
SRV_PORT = 9803                 ; the relay port if the address names none
.endif

VERSION   = 4                   ; direct-link protocol version (HELLO)
PORT      = 6502                ; UDP port, both ends
; direct link, lobby frames (in-game frames are resident.s's)
T_HELLO   = $20                 ; client -> host: VERSION, image sum lo, hi
T_WELCOME = $21                 ; host -> client: seed lo, seed hi, delay
T_PING    = $22                 ; timing the link: echoed back
T_GO      = $23                 ; client -> host: starting now
T_DATA    = $06                 ; (a peer already in the game)
; relay (FujiNet game relay protocol v1; relay frames carry no check bytes)
R_HELLO   = $01                 ; version, name (8, NUL padded)
R_LIST    = $02
R_LOBBY   = $03                 ; count, count x (name 8, busy)
R_JOIN    = $04                 ; name 8
R_START   = $05                 ; role, seed lo, seed hi, delay, name 8
R_LEFT    = $0B

PINGS     = 16                  ; round trips timed
DELAY_MIN = 3
DELAY_MAX = 20
DELAY_DEF = 9                   ; if the link cannot be timed
NEUTRAL   = $0F
EOL       = $9B
RTCLOK    = $14                 ; OS frame counter (low byte)
LINK_EXT  = $80                 ; cfg_link: FujiNet clocks the serial port
LINK_RLY  = $40                 ;           the match goes through a relay

ptr       = $CB                 ; free zero page while the OS owns the machine
cnt       = $CD

        .segment "LOBBY"

start:
.if TEST = 0
        tsx                     ; `menu` can be re-entered from anywhere
        stx sp0
        lda #0
        sta srv                 ; no relay address yet
        jsr imgsum
        cmp #G_SUM_LO
        bne @bad
        cpx #G_SUM_HI
        beq @good
@bad:   lda #<m_bad
        ldx #>m_bad
        jsr print
        jsr pause
        jmp G_START
@good:  lda #<m_banner
        ldx #>m_banner
        jsr print

        lda PAL                 ; PAL machines need a different divisor
        and #$0E                ;   for the same 2400 baud
        bne :+
        lda #106
        sta cfg_baud
:
        ; ---- who are we? ask FujiNet for the adapter configuration
        lda #$E8                ; GET ADAPTER CONFIG -> 140 bytes
        ldy #$40                ; read
        ldx #140
        jsr fuji
        bpl :+
        lda #<m_nofuji
        ldx #>m_nofuji
        jsr print
        jsr pause
        jmp G_START
:       lda #0
        sta cfg_link
        lda fbuf+97             ; localIP[0]. FujiNet-PC (emulators, phone
        beq @noip               ;   apps) does not know its host's address
        cmp #127                ;   and answers 127.0.0.1 - showing that
        bne @myip               ;   would only mislead
@noip:  lda #<m_noip
        ldx #>m_noip
        jsr print
        jmp @clock
@myip:  lda #LINK_EXT           ; a real FujiNet: it clocks the serial port,
        sta cfg_link            ;   and the game keeps all four sound voices
        lda #<m_myip
        ldx #>m_myip
        jsr print
        ldx #0
:       stx cnt
        lda fbuf+97,x           ; localIP[4]
        jsr decimal
        ldx cnt
        cpx #3
        beq :+
        lda #'.'
        jsr putc
        ldx cnt
        inx
        bne :-
:       lda #EOL
        jsr putc
@clock:
.if FORCE_EXT
        lda #LINK_EXT
        sta cfg_link
.endif
        jsr getname

; ---- what to play ----------------------------------------------------------
menu:   ldx sp0
        txs
        lda cfg_link
        and #LINK_EXT           ; (forget any earlier relay choice)
        sta cfg_link
        lda #0
        sta welcomed
        sta delay_set
        lda #<m_menu
        ldx #>m_menu
        jsr print
        jsr input
        lda line
        cmp #EOL
        bne :+
        jmp G_START             ; just RETURN: the stock game, untouched
:       cmp #'1'
        bne :+
        jmp online
:       cmp #'2'
        bne menu

; ---- DIRECT: straight to the other Atari over UDP ---------------------------
direct: lda #<m_askip
        ldx #>m_askip
        jsr print
        jsr input
        lda line
        cmp #EOL
        beq menu                ; nothing typed: back to the menu
        lda #<m_askrole
        ldx #>m_askrole
        jsr print
        jsr input2
        lda line2
        and #$5F                ; either case
        ldx #$80
        cmp #'J'
        beq @role
        cmp #'H'
        bne menu                ; anything else: start again
        ; the host sets the input delay (it travels in WELCOME): a number,
        ; or just RETURN to have the link timed
        lda #<m_askdelay
        ldx #>m_askdelay
        jsr print
        jsr input2
        jsr number
        bcs @auto
        cmp #DELAY_MIN
        bcc @auto
        cmp #DELAY_MAX+1
        bcs @auto
        sta cfg_delay
        inc delay_set
@auto:  ldx #$00
@role:  stx cfg_role
        lda #>PORT
        sta port
        lda #<PORT
        sta port+1
        lda #0                  ; UDP, no REGISTER
        jsr stream
        bpl :+
        jmp menu                ; (stream said why)
:       lda #<m_wait
        ldx #>m_wait
        jsr print
        jsr link_up
        bit cfg_role
        bmi client

; ---- host: answer HELLO with WELCOME, start on GO ---------------------------
host:   jsr dframe              ; -> A = type (waits; START key cancels)
        cmp #T_HELLO
        bne @nothello
        lda fr+2
        cmp #VERSION
        bne @differ
        lda fr+3
        cmp #G_SUM_LO
        bne @differ
        lda fr+4
        cmp #G_SUM_HI
        bne @differ
        lda welcomed            ; seed once; a repeated HELLO gets the same
        bne :+
        lda RANDOM
        ora #1                  ; never an all-zero seed
        sta rnd0
        lda RANDOM
        sta rnd1
        inc welcomed
        lda delay_set           ; no delay typed: time the link and pick one
        bne :+
        jsr measure
:       lda rnd0
        sta txbuf+2
        lda rnd1
        sta txbuf+3
        lda cfg_delay
        sta txbuf+4
        lda #T_WELCOME
        ldx #4
        jsr dsend
        jmp host
@differ:
        lda #<m_differ
        ldx #>m_differ
        jsr print
        jmp host
@nothello:
        cmp #T_GO               ; GO - or the client's game already talking
        beq :+
        cmp #T_DATA
        bne host
:       lda welcomed
        beq host
        jmp launch

; ---- client: HELLO until WELCOME arrives, then GO ---------------------------
client: lda #VERSION
        sta txbuf+2
        lda #G_SUM_LO
        sta txbuf+3
        lda #G_SUM_HI
        sta txbuf+4
        lda #T_HELLO
        ldx #4
        jsr dsend
        lda RTCLOK
        clc
        adc #40                 ; listen ~2/3 s, then say HELLO again
        sta cnt
@listen:
        jsr dpoll
        bcs @got
        jsr cancel
        lda RTCLOK
        cmp cnt
        bne @listen
        beq client
@got:   cmp #T_PING
        bne :+
        lda #T_PING             ; the host is timing the link: echo, and
        ldx #3                  ;   keep quiet a while longer
        jsr dsend
        lda RTCLOK
        clc
        adc #90
        sta cnt
        bne @listen
:       cmp #T_WELCOME
        bne @listen
        lda fr+2
        sta rnd0
        lda fr+3
        sta rnd1
        lda fr+4
        sta cfg_delay
        lda #3                  ; GO, three times over: the host also takes
        sta cnt+1               ;   our first DATA frame as GO
:       lda #T_GO
        ldx #1
        jsr dsend
        dec cnt+1
        bne :-
        jmp launch
.endif

; ---------------------------------------------------------------------------
; launch - patch the game, start it. The game's start-up clears zero page and
; $0300-$3FFF; patched, it leaves $0300-$0AFF alone (RES4 lives at $098A) and
; we clear that here instead. The first tick (resident.s `arm`) then sets the
; link up again.
; ---------------------------------------------------------------------------
launch: sei
        lda #0                  ; the OS is done: no more VBIs through its
        sta NMIEN               ;   page-2 variables, which we now reuse
        tax
:       sta $0300,x             ; what the game's clear no longer covers
        sta $0400,x
        sta $0500,x
        sta $0600,x
        sta $0700,x
        sta $0800,x
        sta $0900,x
        sta $0A00,x
        inx
        bne :-
        ldx #<__PG2_SIZE__      ; page-2 variables (OS vectors and timers
:       sta __PG2_RUN__-1,x     ;   until now)
        dex
        bne :-
        ldx #<__PG3_SIZE__
:       sta __PG3_RUN__-1,x
        dex
        bne :-
        ldx #<__RES2_SIZE__     ; the other three resident chunks
:       lda __RES2_LOAD__-1,x
        sta __RES2_RUN__-1,x
        dex
        bne :-
        ldx #<__RES3_SIZE__
:       lda __RES3_LOAD__-1,x
        sta __RES3_RUN__-1,x
        dex
        bne :-
        ldx #<__RES4_SIZE__
:       lda __RES4_LOAD__-1,x
        sta __RES4_RUN__-1,x
        dex
        bne :-
        lda #<irq               ; every IRQ comes straight to us
        sta VIMIRQ
        lda #>irq
        sta VIMIRQ+1
        lda #<patches
        ldx #>patches
        jsr patch
        bit cfg_link            ; serial clock from voices 3+4: two of the
        bmi :+                  ;   game's voices have to go
        lda #<p_int
        ldx #>p_int
        jsr patch
:       jmp G_START

; patch: apply the table at X:A - [addr lo][addr hi][n][n bytes] ... [0][0]
patch:  sta ptr
        stx ptr+1
@entry: ldy #0
        lda (ptr),y
        sta @dst+1
        iny
        ora (ptr),y
        beq @done
        lda (ptr),y
        sta @dst+2
        iny
        lda (ptr),y
        sta cnt
        ldx #0
@byte:  iny
        lda (ptr),y
@dst:   sta $FFFF,x
        inx
        cpx cnt
        bne @byte
        tya                     ; next entry
        sec
        adc ptr
        sta ptr
        bcc @entry
        inc ptr+1
        bne @entry
@done:  rts

; ---- patch table -----------------------------------------------------------
.macro  P_JMP site, target      ; 3 bytes: JMP target
        .word site
        .byte 3, $4C
        .word target
.endmacro
.macro  P_JSR site, target      ; 3 bytes: JSR target (was LDA abs)
        .word site
        .byte 3, $20
        .word target
.endmacro
.macro  P_OPND site, target     ; keep the opcode, redirect its abs operand
        .word site+1
        .byte 2
        .word target
.endmacro
.macro  P_BYTE site, value
        .word site
        .byte 1, value
.endmacro
.macro  P_NOP10 site
        .word site
        .byte 10, $EA, $EA, $EA, $EA, $EA, $EA, $EA, $EA, $EA, $EA
.endmacro

patches:
        P_BYTE  G_CLEAR_FROM, $0B       ; start-up clear: spare $0300-$0AFF
        P_JMP   G_TICK, hook            ; every tick goes through the lockstep gate
        P_JMP   G_IDLE_JMP, idle        ; main loop runs with IRQs enabled
        P_OPND  G_DLI_CALL_1, dli_a     ; long work at the end of each display
        P_OPND  G_DLI_CALL_2, dli_b     ;   kernel runs with IRQs enabled
        P_OPND  G_RD_PORTA_1, v_porta   ; controllers come from the input streams
        P_OPND  G_RD_PORTA_2, v_porta
        P_OPND  G_RD_TRIG0,   v_trig0
        P_OPND  G_RD_TRIG1,   v_trig1
        P_OPND  G_RD_CONSOL,  v_consol
        P_OPND  G_RD_KBCODE,  v_kbcode
        P_OPND  G_RD_IRQST,   v_irqst
        P_OPND  G_WR_IRQEN_A, sink      ; hands off the serial interrupt enables
        P_OPND  G_WR_IRQEN_B, sink
        P_OPND  G_WR_IRQEN_C, sink
        P_OPND  G_WR_SKCTL,   sink      ; ... and the serial mode
        P_NOP10 G_LATCH_1               ; facing is latched per tick in `hook`
        P_NOP10 G_LATCH_2
        P_OPND  G_BAD_CATCHUP, G_TICK   ; repair the image's damaged call target
        ; POKEY RANDOM -> the shared, seeded generator
        P_JSR   $4CA1, prng
        P_JSR   $4CA6, prng
        P_JSR   $4CFA, prng
        P_JSR   $4D08, prng
        P_JSR   $5232, prng
        P_JSR   $5E24, prng
        P_JSR   $5E30, prng
        P_JSR   $5E3A, prng
        P_JSR   $5E4B, prng
        P_JSR   $5E57, prng
        P_JSR   $5E61, prng
        P_JSR   $5FD1, prng
        P_JSR   $7774, prng
        P_JSR   $77D9, prng
        P_JSR   $77E1, prng
        P_JSR   $7A7E, prng
        P_JSR   $9A58, prng
        P_OPND  $7754, rnd0             ; CMP RANDOM
        P_OPND  $7A6B, rnd0             ; CMP RANDOM
        P_OPND  $7A70, rnd1             ; CMP RANDOM (independent of the one above)
        P_OPND  $9A61, rnd1             ; LDY RANDOM
        .word 0
; only when voices 3+4 are the baud generator (no FujiNet clock):
p_int:  P_JMP   G_SND_COMMIT, mix       ; play the two loudest voices on 1+2
        P_OPND  G_WR_AUDCTL,  sink      ; keep the baud generator's AUDCTL
        .word 0

.if TEST = 0
; ===========================================================================
; ONLINE: a game relay (the FujiNet game relay, protocol v1) matches players
; by name; the match then streams through it unchanged.
; ===========================================================================
online: lda #<m_server
        ldx #>m_server
        jsr print
        ldx #0                  ; show the default, if there is one
:       lda srv,x
        beq :+
        jsr putcx
        inx
        bne :-
:       lda #EOL
        jsr putc
        jsr input2
        lda line2
        cmp #EOL
        beq @dflt
        ldx #0                  ; a new address
:       lda line2,x
        sta srv,x
        cmp #EOL
        beq :+
        inx
        cpx #60
        bcc :-
:       lda #0
        sta srv,x
@dflt:  lda srv
        bne :+
        jmp menu                ; no server at all
:       ldx #0                  ; host[:port] -> line, port
:       lda srv,x
        sta line,x
        beq @noport
        cmp #':'
        beq @port
        inx
        bne :-
@noport:
        lda #EOL
        sta line,x
        lda #>SRV_PORT
        sta port
        lda #<SRV_PORT
        sta port+1
        jmp @conn
@port:  lda #EOL
        sta line,x
        lda #0
        sta port
        sta port+1
:       inx                     ; decimal port number
        lda srv,x
        jsr digit
        bcs @conn
        pha                     ; port = port * 10 + digit (big-endian)
        lda port+1
        asl a                   ; cnt = port * 2 (little-endian)
        sta cnt
        lda port
        rol a
        sta cnt+1
        lda cnt                 ; port = port * 8
        asl a
        sta port+1
        lda cnt+1
        rol a
        sta port
        asl port+1
        rol port
        lda port+1              ; + port * 2
        clc
        adc cnt
        sta port+1
        lda port
        adc cnt+1
        sta port
        pla                     ; + digit
        clc
        adc port+1
        sta port+1
        bcc :-
        inc port
        jmp :-
@conn:  lda #1                  ; TCP, no REGISTER
        jsr stream
        bpl :+
        jmp menu
:       lda #LINK_RLY
        ora cfg_link
        sta cfg_link
        jsr link_up
        lda #<m_hello
        ldx #>m_hello
        jsr print
        jsr r_hello
        lda RTCLOK              ; the server answers with the list
        clc
        adc #240
        sta tmo
@first: jsr rpoll
        bcs @list
        jsr cancel
        lda RTCLOK
        cmp tmo
        bne @first
        lda #<m_noserver
        ldx #>m_noserver
        jsr print
        jsr link_down
        jmp menu

@list:  cmp #R_LOBBY
        bne @other
        jsr showlist
@wait:  lda RTCLOK              ; refresh every 4 s while waiting
        clc
        adc #240
        sta tmo
@poll:  jsr rpoll
        bcs @list
        jsr cancel
        jsr key                 ; 1-8: challenge that player
        bcs :+
        cmp n_list
        bcs :+
        jsr r_join
:       lda RTCLOK
        cmp tmo
        bne @poll
        lda #R_LIST
        ldx #1
        jsr rsend
        jmp @wait
@other: cmp #R_START
        bne @poll
        lda fr+2                ; role: 0 = host (the one who was waiting)
        beq :+
        lda #$80
:       sta cfg_role
        lda fr+3                ; the server's seed (never all zero)
        ora #1
        sta rnd0
        lda fr+4
        sta rnd1
        lda fr+5                ; and its input delay, within what we can do
        cmp #DELAY_MIN
        bcs :+
        lda #DELAY_MIN
:       cmp #DELAY_MAX+1
        bcc :+
        lda #DELAY_MAX
:       sta cfg_delay
        lda #<m_vs
        ldx #>m_vs
        jsr print
        ldx #0
:       lda fr+6,x
        beq :+
        jsr putcx
        inx
        cpx #8
        bcc :-
:       lda #EOL
        jsr putc
        jmp launch

; showlist: print the relay's list of players; n_list = how many
showlist:
        lda fr+2
        cmp #9
        bcc :+
        lda #8
:       sta n_list
        lda #<m_players
        ldx #>m_players
        jsr print
        lda n_list
        bne :+
        lda #<m_nobody
        ldx #>m_nobody
        jmp print
:       lda #0
        sta cnt
        lda #<(fr+3)
        sta ptr
        lda #>(fr+3)
        sta ptr+1
@one:   lda cnt                 ; "1 NAME"
        clc
        adc #'1'
        jsr putc
        lda #' '
        jsr putc
        ldy #0
:       lda (ptr),y
        beq :+
        jsr putcy
        iny
        cpy #8
        bcc :-
:       ldy #8
        lda (ptr),y
        beq :+
        lda #<m_busy
        ldx #>m_busy
        jsr print
        jmp @nx
:       lda #EOL
        jsr putc
@nx:    lda ptr
        clc
        adc #9
        sta ptr
        bcc :+
        inc ptr+1
:       inc cnt
        lda cnt
        cmp n_list
        bne @one
        lda #<m_pick
        ldx #>m_pick
        jmp print

; r_hello / r_join: A = the list entry to challenge
r_hello:
        lda #1                  ; protocol version
        sta txbuf+2
        ldx #0
:       lda name,x
        sta txbuf+3,x
        inx
        cpx #8
        bcc :-
        lda #R_HELLO
        ldx #10
        jmp rsend
r_join: sta cnt                 ; entry * 9 -> the name in the list
        asl a
        asl a
        asl a
        adc cnt
        tay
        ldx #0
:       lda fr+3,y
        sta txbuf+2,x
        iny
        inx
        cpx #8
        bcc :-
        lda #<m_asking
        ldx #>m_asking
        jsr print
        lda #R_JOIN
        ldx #9
        jmp rsend

; rsend: a relay frame, A = TYPE, X = TYPE + BODY bytes (body at txbuf+2)
rsend:  sta txbuf+1
        stx txbuf
        inx
        stx txlen
        jmp send

; rpoll: a complete relay frame (LEN TYPE BODY, no check bytes) -> fr,
; A = TYPE, carry set; carry clear if none yet
rpoll:  jsr avail
        beq @no
        tay
        ldx lb_r                ; LEN
        lda LBUF,x
        sta fr
        cmp #0
        beq @skip               ; (cannot happen on TCP)
        cpy fr                  ; all of it here? (avail > LEN)
        beq @no
        bcc @no
        ldy #0
@copy:  ldx lb_r
        lda LBUF,x
        cpy #80                 ; (beyond what `fr` holds - more than 8
        bcs :+                  ;   players listed - is skipped)
        sta fr,y
:       inc lb_r
        iny
        cpy fr
        bcc @copy
        beq @copy
        lda fr+1
        sec
        rts
@skip:  inc lb_r
@no:    clc
        rts

; avail: A = bytes waiting in the lobby ring (Z set if none)
avail:  lda lb_w
        sec
        sbc lb_r
        rts

; ===========================================================================
; DIRECT link frames: LEN TYPE BODY CKA CKB (resident.s `finish`), received
; by shape like the game does.
; ===========================================================================
; dsend: A = TYPE, X = TYPE + BODY bytes (body at txbuf+2)
dsend:  sta txbuf+1
        jsr finish
        lda tx_len
        sta txlen
        ; fall through
; send: txbuf[0..txlen) on the wire; waits until it has left
send:   lda txlen
        sta tx_len
        sei
        jsr tx_start
        cli
:       lda tx_busy
        bne :-
        rts

; dpoll: a valid direct frame -> fr, A = TYPE, carry set; else carry clear
dpoll:  jsr avail
        beq @no
        ldx lb_r                ; LEN plausible?
        lda LBUF,x
        cmp #3                  ; TYPE + two check bytes at least
        bcc @drop
        cmp #12
        bcs @drop
        sta fr
        tay
        jsr avail
        sta cnt
        cpy cnt                 ; all of it here? (avail > LEN)
        bcs @no
        ldy #0                  ; copy, check
:       lda LBUF,x
        sta fr,y
        inx
        iny
        cpy fr
        bcc :-
        beq :-
        lda #$C3
        sta cnt
        ldy fr                  ; LEN .. BODY: LEN - 1 bytes
        dey
        sty cnt+1
        lda #$5A
        ldx #0
:       clc
        adc fr,x
        pha
        clc
        adc cnt
        sta cnt
        pla
        inx
        cpx cnt+1
        bne :-
        cmp fr,x
        bne @drop
        lda cnt
        cmp fr+1,x
        bne @drop
        lda fr                  ; take it out of the ring
        sec
        adc lb_r
        sta lb_r
        lda fr+1
        sec
        rts
@drop:  inc lb_r                ; not a frame here: one byte on
        jmp dpoll
@no:    clc
        rts

; dframe: wait for a direct frame (START key cancels) -> A = TYPE
dframe: jsr dpoll
        bcs :+
        jsr cancel
        jmp dframe
:       rts

; ping: send PING, wait for its echo. Carry set if none came in two seconds.
ping:   lda #T_PING
        ldx #3
        jsr dsend
        lda RTCLOK
        clc
        adc #120
        sta cnt+1
@wait:  jsr dpoll
        bcs @got
        jsr cancel
        lda RTCLOK
        cmp cnt+1
        bne @wait
        sec
        rts
@got:   cmp #T_PING
        bne @wait               ; (a repeated HELLO, say)
        clc
        rts

; measure: time sixteen round trips one by one; set the input delay from the
; SLOWEST of them.
;   Both sides stream all the time, each frame carrying every input the other
;   has not yet acknowledged, so an input only has to make it one way: wait
;   for the frame on the wire, its own frame, the network. In lockstep either
;   machine may then run ahead of the other by up to delay minus that, so
;   delay >= the one-way latency is enough. A PING round trip is two network
;   legs and two short frames; a game frame is a little longer and may queue
;   behind another. And a frame carries at most six runs, from the oldest
;   input not yet acknowledged: on a slow link the newest wait for an
;   acknowledgement. delay = round trip / 2 + 5, +1 per frame beyond 16.
;   (tools/npproto.py delay_for has the model, tests/np_delay.py checks it.)
measure:
        lda #<m_timing
        ldx #>m_timing
        jsr print
        jsr ping                ; one to settle
        bcc :+
        jmp @fail
:       lda #0
        sta rmax
        sta rsum
        sta rsum+1
        lda #PINGS
        sta pings
@trip:  lda RTCLOK
        sta t0
        jsr ping
        bcc :+
        jmp @fail
:       lda RTCLOK
        sec
        sbc t0                  ; this round trip, in frames
        cmp rmax
        bcc :+
        sta rmax
:       clc
        adc rsum
        sta rsum
        bcc :+
        inc rsum+1
:       dec pings
        bne @trip
        lda rmax                ; delay = (worst + 1) / 2 + 5,
        clc                     ;   + (worst - 16) on a slow link, 3..20
        adc #1
        lsr a
        clc
        adc #5
        ldx rmax
        cpx #17
        bcc :+
        sbc #16                 ; (carry set by the compare)
        clc
        adc rmax
:       cmp #DELAY_MIN
        bcs :+
        lda #DELAY_MIN
:       cmp #DELAY_MAX+1
        bcc :+
        lda #DELAY_MAX
:       sta cfg_delay
        lda #<m_rt
        ldx #>m_rt
        jsr print
        ldx #4                  ; average = sum / 16
:       lsr rsum+1
        ror rsum
        dex
        bne :-
        lda rsum
        jsr decimal
        lda #' '
        jsr putc
        lda rmax
        jsr decimal
        lda #<m_ms
        ldx #>m_ms
        jsr print
        lda cfg_delay
        jsr decimal
        lda #EOL
        jsr putc
        lda RTCLOK              ; leave the numbers up for three seconds
        clc
        adc #180
        sta cnt+1
:       jsr cancel
        lda RTCLOK
        cmp cnt+1
        bne :-
        rts
@fail:  lda #DELAY_DEF
        sta cfg_delay
        lda #<m_notimed
        ldx #>m_notimed
        jmp print

; ===========================================================================
; FujiNet, the serial port, the keyboard
; ===========================================================================
; stream: NetStream to `line` (host, EOL-terminated), port `port` (big-endian)
; A = flags (bit 0 TCP); the clock and PAL bits are added here.
; N set on failure (said so on screen).
stream: sta cnt
        lda CONSOL              ; SELECT held: let voices 3+4 clock the link
        and #2                  ;   even on a real FujiNet (two sound voices
        bne :+                  ;   - the fallback if its clock misbehaves)
        lda cfg_link
        and #<~LINK_EXT
        sta cfg_link
:       bit cfg_link
        bpl :+
        lda cnt
        ora #$0C                ; FujiNet drives the serial clock, both ways
        sta cnt
:       lda PAL
        and #$0E
        bne :+
        lda cnt
        ora #$10                ; a PAL machine
        sta cnt
:       ldx #63
        lda #0
:       sta fbuf,x
        dex
        bpl :-
        ldx #0
:       lda line,x
        cmp #EOL
        beq :+
        sta fbuf,x
        inx
        cpx #60
        bcc :-
:       inx                     ; skip the NUL
        lda cnt
        sta fbuf,x
        lda cfg_baud
        sta fbuf+1,x
        lda port
        sta DAUX1
        lda port+1
        sta DAUX2
        lda #$F0                ; ENABLE NETSTREAM <- 64 bytes
        ldy #$80                ; write
        ldx #64
        jsr fuji1
        bpl :+
        lda #<m_nostream
        ldx #>m_nostream
        jsr print
        lda #$80
:       rts

; link_up: our serial driver takes the port (lobby mode: bytes to the ring)
link_up:
        sei
        lda #1
        sta net_mode
        lda #0
        sta lb_w
        sta lb_r
        lda VIMIRQ
        sta oldirq
        lda VIMIRQ+1
        sta oldirq+1
        lda #<irq
        sta VIMIRQ
        lda #>irq
        sta VIMIRQ+1
        lda #$34                ; cassette motor line on: FujiNet's NetStream
        sta PACTL               ;   only relays while it is asserted
        jsr hw_init
        cli
        rts

; link_down: give the machine back to the OS and FujiNet back to the SIO bus
link_down:
        sei
        lda oldirq
        sta VIMIRQ
        lda oldirq+1
        sta VIMIRQ+1
        lda #$3C                ; motor line off: NetStream stops relaying
        sta PACTL
        lda #$13                ; the OS's own SKCTL value
        sta SKCTL
        lda POKMSK
        sta IRQEN
        cli
        rts

; cancel: START pressed -> link down, back to the menu
cancel: lda CONSOL
        and #1
        bne @no
        jsr link_down
:       lda CONSOL              ; (let go of it first)
        and #1
        beq :-
        jmp menu
@no:    rts

; key: a digit key 1-8 pressed (and let go) -> A = 0-7, carry clear
key:    lda SKSTAT
        and #$04                ; 0 = a key is down
        bne @no
        lda KBCODE
        and #$3F
        ldx #7
:       cmp keys,x
        beq @hit
        dex
        bpl :-
@no:    sec
        rts
@hit:   lda SKSTAT              ; wait for the release
        and #$04
        beq @hit
        txa
        clc
        rts
keys:   .byte $1F, $1E, $1A, $18, $1D, $1B, $33, $35    ; 1-8

; getname: the FujiNet Lobby's user name (app key creator 1, app 1, key 0),
; 2-8 of A-Z 0-9 -> name (NUL padded); otherwise GUESTnn
getname:
        lda #0
        jsr appkey
        bmi @guest
        lda fbuf+1              ; length (lo, hi)
        bne @guest
        ldx fbuf
        cpx #2
        bcc @guest
        cpx #9
        bcs @guest
        ldy #0
:       lda fbuf+2,y
        cmp #'a'                ; lower case is fine
        bcc :+
        and #$DF
:       cmp #'0'
        bcc @guest
        cmp #'9'+1
        bcc @ok
        cmp #'A'
        bcc @guest
        cmp #'Z'+1
        bcs @guest
@ok:    sta name,y
        iny
        dex
        bne :--
        bne @show
@guest: ldx #4
:       lda m_guest,x
        sta name,x
        dex
        bpl :-
        lda RANDOM              ; two digits
        and #7
        ora #'0'
        sta name+5
        lda RANDOM
        and #7
        ora #'0'
        sta name+6
@show:
.if APPKEY
        lda #APPKEY             ; the Lobby may also name the server
        jsr appkey
        bmi @shown
        lda fbuf+1
        bne @shown
        ldx fbuf
        cpx #8
        bcc @shown
        cpx #60
        bcs @shown
        ldy #0
:       lda fbuf+2+6,y          ; skip "TCP://"
        cmp #'/'
        beq :+
        sta srv,y
        iny
        cpy fbuf
        bcc :-
:       lda #0
        sta srv,y
@shown:
.endif
        lda #<m_name
        ldx #>m_name
        jsr print
        ldx #0
:       lda name,x
        beq :+
        jsr putcx
        inx
        cpx #8
        bcc :-
:       lda #EOL
        jmp putc

; appkey: read app key (creator 1, app 1, key A) -> fbuf = length lo, hi, data
; N set on failure
appkey: sta fbuf+3
        lda #1
        sta fbuf
        sta fbuf+2
        lda #0
        sta fbuf+1
        sta fbuf+4              ; mode: read
        sta fbuf+5
        lda #$DC                ; OPEN APPKEY <- 6 bytes
        ldy #$80
        ldx #6
        jsr fuji
        bmi @out
        lda #$DD                ; READ APPKEY -> length + 64 bytes
        ldy #$40
        ldx #66
        jsr fuji
        php
        lda #$DB                ; CLOSE APPKEY
        ldy #$00
        ldx #0
        jsr fuji
        plp
@out:   rts

; fuji: SIO command to the FujiNet control device.
;   A = command, Y = $40 read / $80 write / $00 none, X = byte count;
;   buffer = fbuf. Returns with N set on error
.if NOFUJI
fuji:
fuji1:  cmp #$DC                ; test build: pretend FujiNet said yes (and
        beq @no                 ;   has no app keys)
        cmp #$DD
        beq @no
        lda #1
        rts
@no:    lda #$80
        rts
.else
fuji:   pha
        lda #0
        sta DAUX1
        sta DAUX2
        pla
fuji1:  sta DCOMND
        sty DSTATS
        stx DBYTLO
        lda #$70
        sta DDEVIC
        lda #1
        sta DUNIT
        lda #<fbuf
        sta DBUFLO
        lda #>fbuf
        sta DBUFHI
        lda #15
        sta DTIMLO
        lda #0
        sta DBYTHI
        jsr SIOV
        tya
        rts
.endif

; ===========================================================================
; text
; ===========================================================================
; imgsum: 16-bit sum of $4000-$BBFF -> A (lo), X (hi)
imgsum: lda #$00
        sta ptr
        sta cnt
        sta cnt+1
        lda #$40
        sta ptr+1
        ldy #0
@l:     lda (ptr),y
        clc
        adc cnt
        sta cnt
        bcc :+
        inc cnt+1
:       iny
        bne @l
        inc ptr+1
        lda ptr+1
        cmp #$BC
        bne @l
        lda cnt
        ldx cnt+1
        rts

; digit: A = ATASCII character -> A = 0-9, carry clear; else carry set
digit:  sec
        sbc #'0'
        cmp #10
        rts                     ; (carry set when A >= 10, i.e. not a digit)

; number: line2 -> A = its one- or two-digit number, carry clear; else set
number: lda line2
        jsr digit
        bcs @no
        sta cnt
        lda line2+1
        jsr digit
        bcs @one
        sta cnt+1
        lda cnt                 ; tens * 10 + ones
        asl a
        asl a
        adc cnt
        asl a
        adc cnt+1
        sta cnt
@one:   lda cnt
        clc
@no:    rts

; print: message at X:A - one or more EOL-terminated lines, then a 0
print:  sta ptr
        stx ptr+1
@line:  lda ptr
        sta ICBAL
        lda ptr+1
        sta ICBAH
        lda #$09                ; PUT RECORD (stops after the EOL)
        jsr cio120
        ldy #0
:       lda (ptr),y             ; step over the line just printed
        iny
        cmp #EOL
        bne :-
        tya
        clc
        adc ptr
        sta ptr
        bcc :+
        inc ptr+1
:       ldy #0
        lda (ptr),y
        bne @line
        rts
; input: read a line into `line`
input:  lda #<line
        sta ICBAL
        lda #>line
        sta ICBAH
        lda #$05                ; GET RECORD
cio120: sta ICCOM
        lda #120
        sta ICBLL
        lda #0
        sta ICBLH
        tax
        jmp CIOV
input2: lda #<line2
        sta ICBAL
        lda #>line2
        sta ICBAH
        lda #$05
        bne cio120

; putc: one character; putcx / putcy keep X / Y
putcx:  stx px
        jsr putc
        ldx px
        rts
putcy:  sty px
        jsr putc
        ldy px
        rts
putc:   pha
        lda #$0B                ; PUT CHARACTERS, length 0 = the one in A
        sta ICCOM
        lda #0
        sta ICBLL
        sta ICBLH
        tax
        pla
        jmp CIOV

; decimal: print A as 1-3 digits
decimal:
        ldx #0
:       cmp #100
        bcc :+
        sbc #100
        inx
        bne :-
:       pha
        txa
        beq :+
        ora #'0'
        jsr putc
        pla
        ldx #'0'-1
        sec
@t2:    inx
        sbc #10
        bcs @t2
        adc #10
        pha
        txa
        jsr putc
        jmp @ones
:       pla
        ldx #0
        cmp #10
        bcc :+
        ldx #'0'-1
        sec
@t1:    inx
        sbc #10
        bcs @t1
        adc #10
        pha
        txa
        jsr putc
@ones:  pla
:       ora #'0'
        jmp putc

; pause: wait for the START key
pause:  lda #<m_pause
        ldx #>m_pause
        jsr print
:       lda CONSOL
        and #1
        bne :-
:       lda CONSOL              ; ... and let go, or the game would take it
        and #1                  ;     as "start a match"
        beq :-
        rts

sp0:        .byte 0             ; stack pointer on entry
oldirq:     .word 0             ; the OS's IRQ handler
welcomed:   .byte 0
delay_set:  .byte 0             ; the host typed a delay
t0:         .byte 0
tmo:        .byte 0
pings:      .byte 0
rmax:       .byte 0             ; slowest round trip, frames
rsum:       .word 0             ; all of them added up
lb_r:       .byte 0             ; lobby ring read index
txlen:      .byte 0
port:       .word 0             ; big-endian, as NetStream wants it
n_list:     .byte 0
px:         .byte 0
name:       .res 9              ; NUL padded

m_banner:   .byte "BALLBLAZER NETPLAY", EOL, 0
m_bad:      .byte "THIS IS NOT THE GAME IMAGE THE NETPLAY", EOL
            .byte "PATCH WAS MADE FOR. LOCAL GAME ONLY.", EOL, 0
m_nofuji:   .byte "NO FUJINET ANSWERED. LOCAL GAME ONLY.", EOL, 0
m_myip:     .byte "THIS ATARI'S ADDRESS:", EOL, 0
m_noip:     .byte "AN EMULATOR'S FUJINET: TWO SOUND", EOL
            .byte "VOICES (THE OTHER TWO CLOCK THE LINK).", EOL
            .byte "YOUR ADDRESS IS IN THE NETWORK", EOL
            .byte "SETTINGS OF THE DEVICE IT RUNS ON.", EOL, 0
m_name:     .byte "YOUR NAME:", EOL, 0
m_menu:     .byte EOL, "1 = ONLINE: FIND AN OPPONENT", EOL
            .byte "2 = DIRECT: TYPE THE OTHER ATARI'S", EOL
            .byte "    ADDRESS", EOL
            .byte "JUST RETURN = LOCAL GAME (ONE ATARI)", EOL, 0
m_server:   .byte "SERVER ADDRESS[:PORT]", EOL
            .byte "(JUST RETURN = THIS ONE):", EOL, 0
m_hello:    .byte "CONNECTING. START = BACK", EOL, 0
m_noserver: .byte "NO ANSWER FROM THE SERVER.", EOL, 0
m_players:  .byte EOL, "PLAYERS WAITING:", EOL, 0
m_nobody:   .byte "NOBODY YET - WAITING FOR SOMEONE", EOL
            .byte "TO CHALLENGE YOU. START = BACK", EOL, 0
m_busy:     .byte " (PLAYING)", EOL, 0
m_pick:     .byte "1-8 = CHALLENGE. START = BACK", EOL, 0
m_asking:   .byte "ASKING...", EOL, 0
m_vs:       .byte "PLAYING AGAINST:", EOL, 0
m_askip:    .byte "OTHER ATARI'S ADDRESS", EOL
            .byte "(JUST RETURN = BACK):", EOL, 0
m_askrole:  .byte "H = HOST, TOP    J = JOIN, BOTTOM", EOL, 0
m_askdelay: .byte "INPUT DELAY IN FRAMES, 3-20", EOL
            .byte "(JUST RETURN = MEASURE THE LINK)", EOL, 0
m_timing:   .byte "TIMING THE LINK...", EOL, 0
m_rt:       .byte "ROUND TRIP, FRAMES (AVERAGE, WORST):", EOL, 0
m_ms:       .byte EOL, "INPUT DELAY SET TO (FRAMES):", EOL, 0
m_notimed:  .byte "COULD NOT TIME THE LINK. DELAY 9.", EOL, 0
m_nostream: .byte "FUJINET REFUSED NETSTREAM MODE.", EOL, 0
m_wait:     .byte "WAITING FOR THE OTHER ATARI.", EOL
            .byte "START = BACK", EOL, 0
m_differ:   .byte "THE OTHER ATARI HAS ANOTHER VERSION.", EOL, 0
m_pause:    .byte "PRESS START", EOL, 0
m_guest:    .byte "GUEST"

; ---- buffers: not part of the disk image ($0480-$06FF is free while the OS
; runs - no BASIC, no DOS - and the game's start-up clears it)
        .segment "LOBBSS"
fr:         .res 80             ; the frame being looked at
fbuf:       .res 140
line:       .res 124
line2:      .res 124
srv:        .res 64             ; relay "host[:port]", NUL-terminated (from
                                ;   the Lobby's app key, or typed)
.endif
