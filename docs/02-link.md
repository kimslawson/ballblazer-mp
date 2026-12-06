# The link: FujiNet NetStream, POKEY serial, and the input protocol

## Why not the `N:` device

FujiNet's `N:` device is driven by SIO commands. Every status poll, read and
write is a command frame, an acknowledge, a data frame and a completion, all
at 19200 baud. That is 8–20 ms per operation and at least three operations
per exchange.

Worse, SIO cannot run *during* this game at all. Ballblazer's display
interrupts keep the CPU, with IRQs masked, for 3.3 ms per view (up to
~11 ms unpatched). A 19200-baud byte lasts 0.52 ms, and POKEY buffers
exactly one. The earlier design in this repo was built on `N:`; it could not
have worked on real hardware.

## NetStream

FujiNet firmware from **v1.6.0** on has a raw serial ⇄ network bridge,
**NetStream**. It descends from the fixed-19200 "UDP stream" mode made for
MIDI Maze; the conversion is firmware commit `e57e16c2b`, PR #1276. Once it
is enabled, every byte the Atari shifts out of POKEY goes to a configured
host. Every byte received is clocked into the Atari's serial input at the
line rate. There are no command frames and no handshake.

The lobby issues ordinary SIO commands to the FujiNet control device
(`$70`) while the OS is still alive:

| cmd | direction | bytes | purpose |
|---|---|---|---|
| `$E8` | read | 140 | adapter config. Bytes 97–100 are this FujiNet's IP; 0.0.0.0 or 127.x means an emulator's FujiNet-PC (see EXT/INT below) |
| `$DC` `$DD` `$DB` | write 6 / read 66 / — | open, read, close app key creator 1, app 1, key 0: the user name the FujiNet Lobby client stored. Without one the player is `GUESTnn` |
| `$F0` | write | 64 | enable NetStream: host string, NUL, flags, AUDF3. `DAUX1:DAUX2` = port, big-endian |

`$F0` flags:

| bit | meaning |
|---|---|
| 0 | TCP. Set for ONLINE (to the relay), clear for DIRECT (UDP) |
| 1 | send a REGISTER packet (never set) |
| 2+3 | FujiNet supplies the serial clock, both directions. Set in EXT mode |
| 4 | PAL machine |

The AUDF3 byte gives the firmware the baud rate: 109 means 2405 baud on
NTSC, 106 means 2403 baud on PAL, with AUDF4 = 1 implied.

After that:

- The cassette **motor line** is switched on (`PACTL = $34`) and left on.
  NetStream only relays while it is asserted.
- No further SIO command is ever issued. Asserting the command line turns
  NetStream off.

| mode | transport | address |
|---|---|---|
| DIRECT | UDP | both FujiNets listen on port 6502 and send to the other's address on 6502. On a LAN each player types the other's IP; across the internet both sides need UDP 6502 forwarded |
| ONLINE | TCP | to a game relay, port 9803 unless the address names one (`host:port`) |

The NetStream facts above come from the firmware source
(`lib/device/sio/netstream.cpp`, `lib/bus/sio/sio.cpp`,
`lib/device/sio/sioFuji.cpp`). They have **not** been exercised against a
real FujiNet in this repository; see `docs/06-playing.md`.

### Nagle

TCP's Nagle algorithm holds back a small write until the previous one is
acknowledged. For a stream of tiny frames, that adds up to a round trip to
every input. NetStream's TCP connection already turns it off:
`ensure_netstream_ready()` calls `setNoDelay(true)`. UDP has no such
mechanism. The relay sets `TCP_NODELAY` on its side too.

The 5200 version uses the `N:` device's TCP client instead. That client had
Nagle on, which held its first hardware match to 53–54 ticks a second.
fujinet-firmware #2568 fixes it there. Nothing is needed here.

## POKEY: two ways to clock the serial port

POKEY's serial port needs a clock. Which one decides what happens to the
game's sound.

| | EXT (a real FujiNet) | INT (an emulator's FujiNet) |
|---|---|---|
| clock | the FujiNet drives the serial clock line (`$F0` flags `$0C`) | voices 3+4 joined at 1.79 MHz: `AUDCTL $28`, `AUDF3` 109 / 106, `AUDF4` 1 |
| `SKCTL` | `$03`: mode 0, both directions on the external clock | `$33`: mode 3, receive async on voices 3+4, transmit on voice 4 |
| sound | **untouched**: all four voices, the music as composed | the game's four voices mixed onto two (`mix`) |

The lobby picks EXT whenever the FujiNet reports a real IP address. It
picks INT for FujiNet-PC, which reports 0.0.0.0 or 127.0.0.1. Emulators
relay NetStream only with voices 3+4 set up as a baud generator, so INT is
what works there. The first lobby screen says which mode it chose.

Keeping the sound matters. Ballblazer's score is procedural: the lead line
is improvised against the rhythm section as you play. That was novel in
1984, and halving it would be a shame.

**The `mix` (INT mode only).** The game drives all four voices. On the
title screen that is bass, percussion, lead and an echo of the lead; in a
match it is engines and effects. Two or more regularly sound at once. `mix`
plays the **two loudest** each tick on POKEY voices 1 and 2, keeping each
voice on the channel it already had. All four voices use the same clock, so
any of them plays unchanged on either channel. Against the stock game, this
reproduces about 88 % of in-match ticks and 76 % of title-music ticks
exactly. In the rest, a third or fourth, quieter voice is dropped.

**EXT is unproven.** No emulator models a FujiNet-driven serial clock, so
EXT mode has only been read from the firmware, never run. If it misbehaves,
INT works on hardware too, at the cost of two voices. Holding SELECT while
confirming the address (when the lobby calls `$F0`) forces INT for the
session. ROADMAP lists the test.

**2400 baud** is deliberate. With the patch, the longest stretch with IRQs
masked is one display kernel: 51 scanlines, 3.26 ms. A byte at 2400 baud
lasts 4.16 ms, so the byte in POKEY's one-byte buffer is always collected
before the next one lands.

## Protocol: a full-duplex stream

Both sides send all the time, independently. Each frame repeats every input
the other side has not yet acknowledged, so a lost or damaged frame costs
nothing: the next one carries the same inputs. There are no turns, no
timeouts and no retransmissions.

```
frame  = LEN TYPE BODY... CKA CKB
         LEN       the number of bytes after it (TYPE .. CKB): 5-11
         CKA, CKB  a = $5A, b = $C3; for LEN, TYPE, BODY: a += byte, b += a

DATA  $06  ACK BASE RUN...  (at most 6 runs)
           ACK   the first tick of the receiver's inputs the sender still
                 lacks: everything before it is acknowledged
           BASE  the tick the first RUN starts at: the sender's oldest
                 unacknowledged input
           RUN   bits 0-4 input code, bits 5-7 (repeat count - 1)
SUM   $07  EPOCH A B         the state checksum of one 64-tick epoch

input code:  bits 0-3 joystick as PORTA reads it (0 = pushed), or a key,
             using stick positions that cannot physically occur:
             1 START  2 SELECT  3 OPTION  4 SPACE  8 ESC  12 RETURN
             bit 4  trigger pressed
```

Tick numbers on the wire are their low 8 bits. The rings are 64 ticks
long, so they never wrap ambiguously.

- **Sending.** Whenever the transmitter is idle, `build` makes the next
  frame. A SUM that is owed goes first (each is sent twice). Otherwise it
  makes a DATA frame with everything unacknowledged, oldest first. With
  nothing new to say, it still sends a keepalive every 8 frames.
  - A steady stick is one run byte for 8 ticks, so a typical frame is 7–9
    bytes.
  - If 56 of our inputs are unacknowledged, the game stalls instead of
    queueing more.
- **Receiving.** The stream has no gaps between frames, and bytes can be
  lost. A frame is therefore recognised by its shape: a plausible LEN, a
  known TYPE, and matching check bytes. Anything else is shifted out one
  byte at a time.
  - Runs already held are skipped.
  - Nothing is stored more than 60 ticks ahead.
  - A frame that would leave a gap is ignored. That cannot happen, because
    BASE is always the oldest unacknowledged input.
- **Silence.** Any valid frame resets a counter. 768 frames (12.8 s) without
  one ends the match with NO ANSWER (see `docs/01-architecture.md`).

Inputs only travel one way, and the next frame follows at once, so the
input delay needs to cover only the one-way trip plus the wait for the frame
on the wire. `docs/05-timing.md` has the numbers.

### Relay compatibility

The frame is deliberately also a frame of the **FujiNet game relay,
protocol v1**:

- The relay's frames are `len type payload`, with `len` counting type and
  payload.
- Our check bytes ride along as payload.
- DATA uses the relay's INPUT type, `$06`, and SUM uses its CRC type, `$07`.

The relay forwards both types verbatim to the opponent, so relayed play
needs no translation on either end. The relay is used by the FujiNet
Intellivision, NES and Atari 5200 netplay ports, and `bb-relay` is its C
implementation.

Matchmaking, in the relay's own frames (no check bytes):

| frame | direction | body |
|---|---|---|
| HELLO `$01` | Atari → relay | version 1, name (8 bytes, NUL padded) |
| LIST `$02` | Atari → relay | — (sent every 4 s while waiting) |
| LOBBY `$03` | relay → Atari | count, count × (name 8, busy) |
| JOIN `$04` | Atari → relay | the chosen player's name |
| START `$05` | relay → both | role (0 = the one who was waiting = host), seed lo, seed hi, delay, opponent's name |

After START, both machines launch the game and start streaming. A relay
serves one game per port. This game's input format differs from the 5200
version's, so its relay port must not be the 5200's (9802); 9803 is the
default here.

### Direct handshake

Without a relay, the lobby frames are checked like game frames:

| frame | direction | body |
|---|---|---|
| HELLO `$20` | client → host, every ⅔ s | version (4), image checksum lo, hi |
| WELCOME `$21` | host → client | seed lo, seed hi, delay |
| PING `$22` | host → client, echoed | 2 bytes |
| GO `$23` | client → host, 3 times | — |

Unless a delay was typed in, the host **times the link**. It sends 16
PINGs, each echoed by the client, timed with the OS frame counter. The
delay comes from the worst round trip (`docs/05-timing.md`). Then the host
answers WELCOME, the client answers GO and starts its game, and the host
starts on GO. A host that misses every GO starts anyway on the client's
first DATA frame.

`tools/npproto.py` is the same protocol in Python. It is the reference for
the tests and for `tools/vpeer.py`.
