# Building, playing, and what has been proven

## You need

- An Atari 8-bit computer: a 48K 800, or any XL/XE; NTSC or PAL. On an
  XL/XE, hold **OPTION** while switching on, as the original game needs.
- A **FujiNet** on firmware **v1.6.0 or later** (released 2026-05-01). That
  is the release where the old fixed-19200 "UDP stream" became *NetStream*,
  with the baud-rate byte, the external clock and motor-line gating this
  patch relies on. On v1.5.x and earlier the `$F0` command exists, but the
  FujiNet talks 19200 baud to our 2400 and nothing connects.
- Your own copy of the Ballblazer disk image this patch supports (see
  `rom/README.md`). Both players must use the same image.
- For **ONLINE** play: a game relay to meet at (see below). For **DIRECT**
  play: both FujiNets on the same network, or UDP port 6502 forwarded to
  each.

## Build the disk

```sh
sudo apt-get install cc65 python3
cp /path/to/your/Ballblazer.atr rom/ballblazer.atr
make disk          # -> build/ballblazer-net.atr  (and .xex)
```

The output contains your game plus about 3 KB of this project's code. Treat
it like the original: it stays on your machines.

### On macOS

```sh
brew install cc65                 # ca65 / ld65; python3 and make come with Xcode tools
md5 rom/ballblazer.atr            # must print a37afb54b6edbd03c348efa0b714d37c
make test && make disk
md5 build/ballblazer-net.atr      # see `git log -1` - the commit message of the
                                  # last code change records the expected md5
```

The input image is the file
`Ballblazer_1985_Lucasfilm_Games_Regulation_Certified_k_file.atr` (35,344
bytes) from the Internet Archive item
`a8b_Ballblazer_1985_Lucasfilm_Games_Regulation_Certified_k_file` — not the
"[a]" item next to it. `mkdisk.py` refuses anything else.

If your output md5 differs but `make test` passes, compare
`build/np/np0.resident` and `build/np/np0.lobby` first: a different cc65
release could in principle assemble a byte differently (this was built with
cc65 2.18 / 2.19). `make test` and `make disk` are all a Mac needs to build;
the emulator tests run there too (see the end of this document).

## Play

Put `ballblazer-net.atr` on the FujiNet as D1: and boot. The lobby shows:

- **Your address.** A FujiNet-PC (emulators, phone apps) does not know its
  host's address, so the lobby says so. Look the address up in that
  device's network settings instead. This line also says how the sound
  will be: all four voices on a real FujiNet; two on an emulator's, where
  the other two clock the serial port.
- **Your name.** This is the user name the FujiNet Lobby client stored on
  your FujiNet, or `GUESTnn` if there is none.
- **The menu:**

```
1 = ONLINE: FIND AN OPPONENT
2 = DIRECT: TYPE THE OTHER ATARI'S ADDRESS
JUST RETURN = LOCAL GAME (ONE ATARI)
```

### ONLINE

1. Type the relay's address (`host` or `host:port`, port 9803 if none). The
   lobby remembers it until you switch off; next time, plain RETURN reuses
   it.
2. The relay lists who is waiting there, refreshed every 4 seconds. Press
   **1–8** to challenge a player, or wait to be challenged. START goes back.
3. When a match is made, both machines show `PLAYING AGAINST:` and the
   other player's name, and the game starts. Whoever was waiting is player
   1 (top view). The relay chooses the input delay.

**Which relay?** Any server running `bb-relay` (from Thomas Cherryhomes'
Atari 5200 Ballblazer netplay) with `--proto 1` on a port of its own. Its
frames are ours; see `docs/02-link.md`. This game needs its own port,
because a relay serves one game per port. There is no public one for the
8-bit version yet.

### DIRECT

1. Type the **opponent's** address and RETURN.
2. One player answers **H** (host, player 1, top view). At the delay prompt,
   just press RETURN: the lobby times the link and picks the input delay.
   Or type a number, 3–20.
3. The other answers **J** (join, player 2, bottom).
4. `WAITING FOR THE OTHER ATARI.` When the handshake completes, both
   machines start the game together.

**Mistyped the address?** BACK SPACE works as usual while you type (some
emulator keyboards do not pass it on). After that there are two ways back
to the menu, neither of which needs an editing key: answer the host/join
question with just RETURN, or press START while the lobby is waiting.

### In the game

START on either machine begins a match. SELECT/OPTION and the host's stick
set the options as usual. Each player uses the joystick in **port 1** of
their own machine.

### What to expect

- **Delay.** Steering answers `delay` frames late. On a direct link the
  lobby shows the round trip it measured (average and worst, in frames) and
  the delay it chose (`docs/05-timing.md`). If play stutters, host again
  and type a larger number; if it is smooth and you want it snappier, try a
  smaller one. Emulators with a built-in FujiNet need a few frames more than
  real hardware.
- **Sound.**
  - On a real FujiNet, the FujiNet clocks the serial port, and the game
    plays all four voices exactly as it would alone. (SELECT held while you
    confirm the address overrides this; see the troubleshooting table.)
  - On an emulator's FujiNet, POKEY voices 3 and 4 are the serial clock, so
    each tick the two loudest of the game's four voices are played. Most of
    the time that is everything; in busy passages the quietest parts drop
    out.
- **Lost link.** If the other side goes silent for 12.8 seconds, the game
  stops with **NO ANSWER**.
- **Desync.** If the two machines' games ever disagree (the 64-tick state
  checksums differ), the game stops with **OUT OF SYNC**.
- **Getting back.** On either screen, **OPTION** reboots into the lobby.
  Do not use System Reset once the game is running.

## One Atari and a PC

`tools/vpeer.py` speaks the direct protocol over UDP and stands in for the
other machine. Its "player" just wanders and shoots, but it exercises the
whole link:

```sh
python3 tools/vpeer.py host              # then answer J on the Atari
python3 tools/vpeer.py join 192.168.1.50 # the Atari's address; answer H there
```

On the Atari, choose DIRECT and enter the PC's IP. vpeer prints a status
line every two seconds:

- the tick it has reached;
- ticks per second (60 = full speed);
- the share of time it waited for the Atari;
- the round trip of an input and its acknowledgement;
- how many inputs were in flight.

## Emulators with a FujiNet

An emulator can stand in for a real Atari + FujiNet if **all three** hold:

1. its Atari core relays NetStream over NetSIO — current `atari800` does
   (raw serial bytes are forwarded once command `$F0` was acknowledged, the
   motor line is on, `AUDCTL` has voices 3+4 joined at 1.79 MHz, and `SKCTL`
   is in mode `$00`, `$10`, `$30` or `$40`). The lobby recognises an
   emulator's FujiNet by its address and uses exactly that (INT mode,
   `SKCTL $33`);
2. the FujiNet-PC it talks to is built from firmware v1.6.0 or later;
3. for DIRECT play, each emulated machine is on a **different IP address**.
   Both ends listen on UDP 6502, so two instances on one computer collide.
   ONLINE play (TCP to a relay) has no such limit.

FujiNet-PC always reports its own address as 127.0.0.1 (or nothing), so the
lobby asks you to look it up on the host device instead of showing it.

Fujisan (libatari800 + a bundled FujiNet-PC) fits that shape; whether a given
release has points 1 and 2 depends on what it bundles. Serving the `.atr`
from TNFS is fine: the game is fully loaded before NetStream starts and the
disk is never touched again. An emulator does not exercise real POKEY timing,
so it tests the FujiNet side and the protocol, not the 0.9 ms receive margin
and not EXT mode, which no emulator models.

## What is verified, and how

| claim | evidence | status |
|---|---|---|
| the netplay code assembles and fits; the protocol reference survives loss, split and noisy frames; the lobby's delay rule never stalls | `make test` (no image needed): `vpeer.py selftest`, `tests/np_delay.py` | ✅ |
| two machines running the patched game stay bit-identical in everything the simulation uses | `make nplock`: two linked emulators, scripted joysticks, 30 % frame loss; both frozen on the same tick and all 64 KB compared | ✅ 200 rounds, ~12,000 ticks |
| the in-game state checksum agrees in a correct match | the same soak counts the epochs compared and fails on any mismatch | ✅ 228 epochs agreed, 0 disagreed |
| the interrupt-driven serial driver receives and sends every frame, full duplex, while the game's display kernels run | `make npserial`: a 2400-baud cassette image plays the remote machine against the production code; the emulator models POKEY's one-byte buffer | ✅ 600 frames / 60 s, both roles |
| the lobby: menu, DIRECT prompts, both ways back, the timed handshake | the same test, typed through the real prompts | ✅ |
| the lobby: ONLINE against a relay's LOBBY and START frames; the relay's seed and port are used | `np_serial.py online` | ✅ |
| a silent link ends in NO ANSWER, and OPTION reboots into the lobby | `np_serial.py client` lets the tape run out | ✅ |
| the stack never reaches the resident code in the stack page | `np_serial.py` checks it after a minute of play | ✅ 29–31 bytes to spare |
| a full match plays: ball, goals, score, clock | screenshots from the above (`build/shots/`) | ✅ |
| the FujiNet commands and NetStream's behaviour | read from the firmware source only | ⏳ **needs real hardware** |
| EXT mode: FujiNet clocks the serial port, all four voices play | read from the firmware source only; no emulator models it | ⏳ **needs real hardware** |
| byte timing against a real POKEY and a real FujiNet UART | — | ⏳ **needs real hardware** |
| a real relay (`bb-relay`) and the FujiNet Lobby user name | frames checked against the relay's source | ⏳ |
| PAL machines | divisor and flag are set; never run | ⏳ |

The emulator cannot tell us whether NetStream behaves as its source reads,
whether EXT mode clocks as expected, or whether 0.9 ms of margin on the
receive side is enough on real silicon. The first hardware test should be
**one Atari against `vpeer.py`**: if vpeer reports HELLO, the tick counter
climbs at 60 a second and the Atari keeps playing, the link is sound.

## If it does not work

| symptom | likely cause |
|---|---|
| `NO FUJINET ANSWERED` | no FujiNet on the bus, or it did not answer command `$E8` |
| `FUJINET REFUSED NETSTREAM MODE` | firmware without the `$F0` command, or an address it could not make sense of |
| `NO ANSWER FROM THE SERVER` | the relay is not running at that address and port, or does not speak protocol v1 |
| `WAITING FOR THE OTHER ATARI` forever | addresses swapped or mistyped (START goes back); both chose the same role; firmware older than v1.6.0; UDP 6502 blocked |
| connects, then nothing moves (real FujiNet) | EXT mode not clocking as the firmware source reads. Please report it, then try again holding **SELECT** while you press RETURN after the address: the link then uses voices 3+4 as its clock (two sound voices), as on an emulator |
| `THIS IS NOT THE GAME IMAGE…` | a different dump; only the one in `rom/README.md` is supported. Also seen on an XL/XE booted **without OPTION held**: BASIC then covers part of the game |
| `THE OTHER ATARI HAS ANOTHER VERSION` (host) | the two disks were built from different images or revisions of this code |
| play stutters evenly, music drags | the input delay is too small for the link: let the host time it (RETURN at the delay prompt) or type a larger delay; through a relay, the relay's `--delay` |
| `NO ANSWER` during a match | the other side went silent for 12.8 s: their machine, their FujiNet or the network |
| `OUT OF SYNC` | the two games disagreed. This should never happen; please note what was going on and report it |

## Running the emulator tests yourself

They need `rom/ballblazer.atr` and the stock `atari800` emulator, and take
about five minutes.

**Linux**

```sh
sudo apt-get install atari800 xvfb imagemagick python3-pil
python3 tools/rig.py selfcheck     # is the rig stable and frame-exact here?
make nptest
```

**macOS**

```sh
brew install atari800 cc65
python3 tools/rig.py selfcheck
make nptest
```

### Watching a run

```sh
make watch              # or: make watch ROLE=host
```

runs the serial test as usual and then **replays it in an ordinary emulator
window, at real speed and with sound**: the disk loading (about half a
minute), the lobby being typed into, the handshake, and a minute of play
against the scripted remote machine. The rig keeps a copy of every frame of
input it fed; the emulator is deterministic, so playing that file back shows
exactly the session the test just judged. The small `C` that flickers in the
corner is the emulator's cassette indicator - that is the "remote Atari"
talking. The window closes by itself at the end.

The tests themselves cannot run in a visible window: the emulator closes its
window whenever the rig stops it to look at memory, which happens several
times a second. The two-machine soak (`nplock`) has no replay because the rig
pokes the link's mailboxes from outside; what it would show is what the
replay above shows anyway - in lockstep both machines display the same game.

`selfcheck` prints the emulator version and how the rig detects that the
emulator is idle, then runs the same scripted session twice and compares
memory; run it first on a new machine. Three knobs, all environment
variables:

| variable | effect |
|---|---|
| `ATARI800=/path/to/atari800` | use a specific emulator binary |
| `RIG_VIDEO=0` | no screenshots even if Xvfb is installed |
| `RIG_IDLE=count` | on Linux, use the portable idle test (the one macOS always uses) instead of `/proc` |

Differences between the two systems:

- Screenshots (`build/shots/`) need Xvfb and are Linux-only. On macOS the
  emulator runs with SDL's dummy video driver; the tests' verdicts do not
  depend on pictures.
- To know when the emulator has run everything it was fed, the rig asks
  `/proc` on Linux (exact). Elsewhere it counts the line the emulator logs
  for every frame and then waits for 60 ms of silence — slower (the soak
  takes about twice as long) but it needs nothing from the OS. That method
  passes every test on Linux (`RIG_IDLE=count`); on macOS itself it has only
  been run by whoever is reading this.
- The rig was developed against atari800 5.0.0 (what Debian/Ubuntu ship).
  Homebrew has a newer release. The input-playback file format the rig
  writes is the same in every release up to 7.2.1; it changed on the
  emulator's development branch after that. Newer emulator versions may also
  time the serial port slightly differently, which is worth knowing about if
  `npserial` disagrees between the two systems.

The rig runs the emulator with a private, empty configuration, so it uses the
built-in Altirra OS regardless of your `~/.atari800.cfg`. See `tools/rig.py`.
