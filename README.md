# Ballblazer-MP

**Head-to-head Ballblazer over the network, for Atari 8-bit + [FujiNet](https://fujinet.online).**

Two Ataris, two FujiNets, one game of Lucasfilm Games' *Ballblazer* (1985):
each player flies their own rotofoil on their own machine against the human
on the other one.

This repository holds the **original code and tooling** for that: a netplay
patch, the tool that applies it to your own disk image, and an emulator test
rig. It does **not** contain the game.

## Status

**Playable in emulation, and played once over a real network between two
emulators with built-in FujiNets (an iPad and an iPhone). Not yet run on
real Ataris.**

- **Three ways to play** from one disk:
  - **ONLINE**: a game relay lists who is waiting; challenge someone.
  - **DIRECT**: type the other Atari's address.
  - **Local**: the untouched one-machine game.
- **Lockstep tested.** Two emulated Ataris running the patched disk play a
  full match in lockstep, under 30 % frame loss. They stay bit-identical in
  every byte the simulation uses, and their in-game state checksums agree
  (`make nplock`).
- **Driver and lobby tested.** The production serial driver and lobby run
  inside the live game in the emulator, with a cassette image playing the
  remote machine or the relay. That covers both direct roles, the relay,
  and the lost-link screen with its reboot to the lobby (`make npserial`).
- **Sound.** On a real FujiNet the game keeps **all four sound voices**: the
  FujiNet clocks the serial port. On an emulator's FujiNet, two voices clock
  the link and the other two are mixed.
- **Not yet testable here.** No emulator here can show the FujiNet side (its
  *NetStream* mode is used as its firmware source describes it) or real
  POKEY timing. The first hardware test is one Atari against
  `tools/vpeer.py`; see [`docs/06-playing.md`](docs/06-playing.md).

## How it works, in one paragraph

Both machines run the *same* simulation, tick for tick, and exchange nothing
but joystick and key presses (**deterministic lockstep**). The game's whole
simulation is one routine called once per frame; the patch gates it so a tick
only runs when both players' inputs for it are known, feeds it those inputs
instead of the local hardware, and replaces POKEY's random numbers with a
seeded generator both sides share. There is only ever one game state, so the
ball, the score and every collision agree by construction. Every 64 ticks
the two machines compare a checksum of that state, just to be sure. The
link is FujiNet's raw serial-to-network bridge (*NetStream*) at 2400 baud.
It is slow on purpose, because the game's display interrupts keep the CPU
for 3.3 ms at a time. Both sides stream their inputs continuously, each
frame repeating what the other has not yet acknowledged. What a player
feels is a fixed input delay, which the lobby sets from the measured round
trip of the link.
[`docs/01-architecture.md`](docs/01-architecture.md) has the detail.

## Quick start

```sh
sudo apt-get install cc65 python3            # to build
make test                                    # checks that need no game image

cp /path/to/your/Ballblazer.atr rom/ballblazer.atr   # see rom/README.md
make disk                                    # -> build/ballblazer-net.atr

# optional: the emulator tests
sudo apt-get install atari800 xvfb imagemagick python3-pil
make nptest
```

Boot `ballblazer-net.atr` from the FujiNet and choose **1** (online, through
a relay), **2** (direct: type each other's address, one player answers
**H**, the other **J**) or just RETURN for the local game. Full instructions
and troubleshooting: [`docs/06-playing.md`](docs/06-playing.md).

## Requirements

- Atari 400/800 with 48K, or any XL/XE (boot holding OPTION, as for the
  original); NTSC or PAL (PAL untested).
- FujiNet firmware v1.6.0 or later (the first release with NetStream).
- The supported disk image — one specific dump, checked by checksum
  ([`rom/README.md`](rom/README.md)).

## Legal / scope

*Ballblazer* is copyrighted by Lucasfilm Games / Atari and their successors.
This project neither includes nor distributes the game or a disassembly of
it. The code here (MIT — see `LICENSE`) is original. The docs record
addresses and behaviour, not code. The disk you build contains your game and
stays with you, as do RAM dumps and local listings (`.gitignore` enforces it).

## Layout

```
src/netplay/   resident.s  the part that stays in memory: tick gate, inputs,
                           PRNG, serial driver, protocol, state checksum,
                           lost screen, sound mixing
               lobby.s     boot-time front end: FujiNet set-up, relay and
                           direct handshakes, the RAM patch table
               simcells.inc  the RAM the state checksum covers (generated;
                           addresses only)
               game.inc    the game addresses the patch relies on
               hw.inc      Atari hardware equates
cfg/           netplay.cfg (ld65), plus the disassembly harness configs
tools/         mkdisk.py   build the netplay disk from your image
               vpeer.py    a PC stand-in for the second Atari (UDP)
               npproto.py  the link protocol in Python (reference)
               memprofile.py, readtest.py  which RAM the game really uses
               simcells.py which of it is simulation state
               rig.py      scriptable atari800: frame-exact input, monitor,
                           screenshots
               atr.py, dump_ram.sh, scan_findings.py, mkfakecart.py, ...
tests/         nplink.py   two linked emulators (harness)
               np_soak.py  lockstep soak with memory comparison
               np_serial.py  serial driver + lobby against a "tape" peer
               np_delay.py the input delay rule, on a simulated line
disasm/        da65 control files and scripts (boot loader, label map)
docs/          01 architecture · 02 link · 03 disassembly · 04 findings ·
               05 timing · 06 playing
rom/           (git-ignored) your own .atr goes here
ROADMAP.md     status and what is left
```

## Credits & references

- FujiNet — <https://fujinet.online>; NetStream as implemented in
  [fujinet-firmware](https://github.com/FujiNetWIFI/fujinet-firmware).
- Thomas Cherryhomes'
  [Atari 5200 Ballblazer netplay](https://github.com/FujiNetWIFI/fujinet-atari5200-ballblazer)
  and its relay, `bb-relay` (FujiNet game relay protocol v1). The ONLINE mode
  speaks that protocol, and our link frames are valid relay frames. No code
  was copied.
- Built with the [cc65](https://cc65.github.io/) suite and
  [atari800](https://atari800.github.io/).
