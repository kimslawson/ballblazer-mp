# Architecture

Two Ataris play one game of Ballblazer. Both boot the same patched disk.
The top view is the host's rotofoil and the bottom view the joining
player's. Each machine shows both views, as the stock game does. The boot
menu offers three ways to play:

- **ONLINE**: a game relay pairs you with someone waiting there.
- **DIRECT**: you type the other Atari's address.
- **Local** (just RETURN): the untouched one-machine game.

## Deterministic lockstep

Nothing about the *game state* ever crosses the wire. Both machines run the
identical simulation, tick for tick, and exchange only controller inputs:

- Ballblazer's whole simulation is one routine, the **tick** (`$4CBE`). That
  covers both craft, the plasmorb, goals, clock, droids and music. The game
  calls it once per frame from its vertical-blank interrupt. The main loop
  only redraws the two views.
- The patch wedges the tick's entry (`hook` in `src/netplay/resident.s`). A
  tick runs **only when both players' inputs for that tick are known**. If the
  opponent's input has not arrived, the frame is skipped: the game waits, it
  never guesses and never diverges.
- A local input sampled while tick *T* runs is scheduled for tick
  *T + delay* and sent to the peer in the meantime. `delay` (3–20 frames)
  hides the network latency and is the only latency the player feels. On a
  direct link the host's lobby times the link to choose it. Through a relay,
  the relay sets it.
- Everything else the tick reads from hardware is virtualised so that both
  machines see the same values:
  - joystick, trigger, console keys and keyboard reads are redirected to
    bytes filled in from the two input streams;
  - every read of POKEY's `RANDOM` becomes a call to a seeded generator that
    both sides step identically (the seed is agreed at connect time);
  - in the stock game, each craft's facing is latched from a display
    interrupt whenever that view has been redrawn. The patch latches it once
    per tick instead.

Because lockstep starts with the very first tick, everything is mirrored:
title screen, option selection (HUMAN/DROID, game length), the match, pause.
START, SELECT, OPTION, SPACE, ESC and RETURN travel in the input stream, so
either player can press them.

Why not synchronise state, the earlier design in this repo? That needs every
gameplay variable understood and split by authority, and it still disagrees
whenever two craft, or a craft and the ball, interact. Lockstep needs only
the tick's inputs to be equal, and that can be *proven*: `tests/np_soak.py`
freezes two linked emulators on the same tick and compares all 64 KB.

## Desync detector

Lockstep is only as good as its virtualisation: one missed hardware read and
the two games drift apart without either noticing. So the patch checks.

- Every tick, `sum_step` folds one slice of the simulation's RAM into a
  running two-byte checksum (Fletcher-style: `a += byte; b += a`).
- The slices are listed in `src/netplay/simcells.inc`: 331 bytes in 18
  entries. That is every byte the simulation changes in play, minus the
  renderer's bookkeeping. `tools/simcells.py` derives the list from emulator
  runs and records addresses only.
- After 64 ticks (an *epoch*) the sum is complete. It is sent to the peer
  twice, as a `SUM` frame.
- Half an epoch later, which is enough for the peer's sum to have arrived,
  the two are compared.
- A mismatch stops the game with **OUT OF SYNC**. That has not happened in
  any test. The soak counts the epochs compared (hundreds) and fails if any
  disagree.

Finding the list was work. Bytes the renderer writes on its own schedule,
such as the two views' screen tables, legitimately differ between machines
at any given tick. Some of them sit next to bytes the simulation does use.
The test build records the running sum after every slice, so a false alarm
points straight at the slice responsible. `docs/04-findings.md` has the
details.

## Lost link

If no valid frame arrives for 12.8 seconds (768 frames), the game stops
and shows **NO ANSWER / PRESS OPTION**. The same screen, with **OUT OF
SYNC**, follows a checksum mismatch.

- OPTION reboots the Atari, and so reloads the lobby from the FujiNet's
  disk.
- It is OPTION rather than START because the key is still held while the
  OS starts again. On an XL/XE, OPTION held at boot keeps BASIC switched
  off, exactly as at power-on, and the game needs that.
- START held at boot would make the OS try a cassette boot.

A relay's "opponent left" message is deliberately not decoded; the timeout
covers it.

## What is changed in the game

Nothing on disk is altered. The disk builder appends two segments of
original code to the game's load stream; at boot the lobby patches the copy
in RAM:

| where | what | why |
|---|---|---|
| `$4CBE` tick entry | `JMP hook` | the lockstep gate (also the checksum slice) |
| `$4C8A` main loop | `JMP idle` (`CLI`, back to the loop) | the stock game runs with IRQs masked; the serial port needs them |
| `$5FB3` start-up clear | operand `$03` → `$0B` | the game zeroes `$0300–$3FFF` once at start; spare `$0300–$0AFF`, which the lobby clears itself, so the resident code there survives |
| controller/console/keyboard reads | operands → `v_*` bytes | inputs come from the streams |
| 17 × `LDA RANDOM`, 3 × `CMP`, 1 × `LDY` | `JSR prng` / operands → PRNG state | shared randomness |
| two display-interrupt facing latches | `NOP`s | facing is latched per tick |
| IRQEN / SKCTL writes | operands → a dummy byte | hands off the serial port |
| end of each display kernel | `JSR` → `dli_a` / `dli_b` | re-enable IRQs for a long routine |
| `$A439` | `JSR $4C41` → `JSR $4CBE` | repair a damaged byte in the image (see findings) |
| *INT mode only:* `$797B` sound commit | `JMP mix` | POKEY voices 3+4 are the serial clock; play the two loudest of the game's four voices |
| *INT mode only:* AUDCTL write | operand → a dummy byte | keep the baud generator's AUDCTL |

On a real FujiNet (EXT mode, see `docs/02-link.md`) the FujiNet clocks the
serial port and the game's sound is not touched at all.

Choosing the local game (just RETURN) applies none of this.

## Memory

The game takes over the whole machine and never calls the OS. Every byte the
patch keeps during play was proven unused in two ways. `tools/memprofile.py`
shows the game never writes it. `tools/readtest.py` fills it with garbage and
plays a long, lossy, lockstepped match; the two machines must still agree on
every byte and draw the same pictures, so nothing reads it either.

| region | use |
|---|---|
| `$BC00–$BFFF` | `RESIDENT`: the hook, the frame parser, the lost screen and the configuration (1023 of 1024 bytes). It held the original loader, which is dead once the game runs. The lobby uses its serial driver too. |
| `$098A–$0AFF` | `RES4` (checksum code and slice table) and `STATE`: the two 64-tick input rings, counters, frame buffers. Copied and cleared at launch. |
| `$0224–$02FF` | `RES2`: sound mix and the display-kernel helpers. These are OS variables, unused once the game runs. |
| `$0100–$01DF` | `RES3`: idle, PRNG, the frame builder, and `arm` last. This is the floor of the stack page. |
| `$0202–$0215`, `$0218–$0221` | `PG2`/`PG3` link variables: OS interrupt vectors and timers that nothing uses any more. (`$0216` is the IRQ vector, now ours.) |
| `$2000–$331F` | the lobby, plus its buffers in `$0480–$06FF`. Gone once the game starts. |

Notes:

- **Stack.** In the serial test the stack's deepest byte is `$01DB`. That
  happens with the serial IRQ landing inside a display kernel's long routine.
  `arm` (26 bytes) sits at the top of `RES3`. It runs once, on the first
  tick, and the stack may grow over it afterwards. The last live code byte is
  `$01BD`. `tests/np_serial.py` checks the code below `arm` is intact after a
  minute of play, and prints the margin (29–31 bytes across the test roles).
- **Zero page is not free.** `$91–$A0` passed the read test and is zero for
  most of a match, but a routine on a rare path uses it as scratch. The patch
  uses no zero page during play.
- **RAMTOP.** The original boot leaves RAMTOP at `$38`. The OS screen and
  display list sit at `$3320–$36FF` while the lobby runs, so the lobby image
  must end below `$3320`. Its receive ring lives at `$3700`.
- `$0300–$07FF` and `$0B00–$0FFF` are sprite memory (two buffers, one per
  view). They are why the obvious "free" pages are unusable.

## Limits

- One supported image, checked by checksum at boot. See
  `docs/04-findings.md`.
- No reconnect: a broken link ends the match (NO ANSWER, then OPTION to
  start over). System Reset is not safe once the game runs, because the OS's
  page-2 variables have been reused.
- A desync is detected and ends the match. It is not repaired. Resyncing
  would mean sending the 331 checksummed bytes, and more.
