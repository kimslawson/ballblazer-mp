# Roadmap

Two-machine Ballblazer over FujiNet. Legend: `[x]` done and verified ·
`[ ]` open · `(hw)` needs real hardware.

## Done

- [x] **Tooling.** `tools/rig.py` drives the stock `atari800` frame by frame
      with real joystick/console/keyboard input, monitor access and
      screenshots. Disassembly harness with a byte-exact round-trip self-test.
- [x] **Reverse engineering** of everything lockstep needs
      (`docs/04-findings.md`): the load format, the tick and its two calling
      contexts, every hardware read inside it, the display kernels' interrupt
      behaviour, free memory, and a damaged byte in the supported dump.
- [x] **Design.** Deterministic lockstep over FujiNet NetStream at 2400 baud
      (`docs/01`, `docs/02`, `docs/05`). The earlier state-overwrite design
      over the `N:` device was dropped: SIO cannot run while this game's
      display interrupts hold the CPU.
- [x] **Resident netplay code** (`src/netplay/resident.s`): tick gate, input
      virtualisation, seeded PRNG, per-tick facing latch, interrupt-driven
      full-duplex serial driver, protocol, state checksum, lost screen,
      sound mixing. Spread over five free areas: about 1.8 KB with its state.
- [x] **Lobby** (`src/netplay/lobby.s`): image check, own address and name,
      ONLINE / DIRECT / local menu, relay matchmaking, host/join, link
      timing, handshake, RAM patching.
- [x] **Disk builder** (`tools/mkdisk.py`) and **PC peer** (`tools/vpeer.py`).
- [x] **Lockstep proven in emulation** (`make nplock`): two linked emulators,
      30 % loss, all 64 KB compared on common ticks, state checksums agree.
- [x] **Serial driver and lobby proven in emulation** (`make npserial`): the
      production code against a cassette image playing the remote machine:
      both direct roles, the timed handshake, the relay, the lost-link
      screen and the reboot.

- [x] **First network play** between two FujiNet-PC based emulators on a LAN
      (iPad + iPhone): connects and plays. With the turn-taking link of the
      time it stuttered until the delay reached 9-12 frames, and it sounded
      thin. Both led to the next items.
- [x] **Full-duplex streaming link** (`docs/02-link.md`). Both sides send
      all the time, and every frame repeats all unacknowledged inputs, so a
      lost frame costs nothing. Delay rule ⌈w/2⌉+5 (+1 per frame of round
      trip beyond 16): about a third of the turn-taking link's, checked by a
      simulation in `make test` (`tests/np_delay.py`).
- [x] **All four sound voices on a real FujiNet** (EXT mode: the FujiNet
      clocks the serial port, and no POKEY voice is used). Emulators keep the
      two-voice mix (INT mode), and so does SELECT held on real hardware.
- [x] **Desync detector.** A 64-tick checksum of the simulation's 331 bytes
      (`src/netplay/simcells.inc`, derived by `tools/simcells.py`), exchanged
      and compared. OUT OF SYNC stops the game. 228 epochs agreed in the
      long soak.
- [x] **Lost link.** NO ANSWER after 12.8 s of silence. OPTION reboots into
      the lobby.
- [x] **Online matchmaking** through a game relay speaking the FujiNet relay
      protocol v1 (Thomas Cherryhomes' `bb-relay`). Our frames are valid
      relay frames, so the match itself needs no translation. The player's
      name comes from the FujiNet Lobby's app key. DIRECT play and the local
      game are still there.
- [x] **Nagle checked.** NetStream's TCP sets `TCP_NODELAY`; UDP has none.
- [x] **Memory proven**, not assumed: `tools/memprofile.py` +
      `tools/readtest.py`. The start-up clear is patched to spare
      `$0300–$0AFF`. No zero page is used. The serial test guards the stack
      margin.

## Next — on hardware

- [ ] `(hw)` One Atari + FujiNet against `vpeer.py`: do NetStream and the
      FujiNet's serial clock (EXT) behave as the firmware source reads? Does
      the handshake complete, and does play run at 60 ticks a second? If EXT
      fails, retry holding SELECT (INT).
- [ ] `(hw)` Listen: all four voices in EXT mode.
- [ ] `(hw)` Two Ataris, DIRECT: a full match. The smallest delay that does
      not stutter on a home network.
- [ ] `(hw)` ONLINE: a `bb-relay --proto 1` on its own port for this game,
      and the FujiNet Lobby user name.
- [ ] `(hw)` A PAL machine, and PAL against NTSC (the faster machine should
      simply wait for the slower).

## Next — together with the 5200 version

- [ ] Write up how this relates to Thomas Cherryhomes' Atari 5200
      Ballblazer netplay (same game, same relay, different link layer) and
      offer what transfers: the streaming link, the desync list method, the
      memory tools. Once the hardware tests above are in.
- [ ] A relay entry for the 8-bit version (its own port and FujiNet Lobby
      listing), shared with the 5200 one if he agrees.
- [ ] Cross-play 8-bit ⇄ 5200? Same simulation, different hardware and
      image. Would need identical tick semantics and input encoding; worth a
      look, not promised.

## Later

- [ ] Resync after a desync (send the 331 checksummed bytes and more)
      instead of ending the match.
- [ ] Decode the relay's "opponent left" message, to end at once instead of
      after the 12.8 s timeout.
- [ ] Support the "[a]" dump, if someone has it: check whether its byte at
      `$A43A` is intact and whether the patch addresses match.

## Known risks

- NetStream, and above all its external clock (EXT), are used as read from
  the firmware source; nothing here has talked to a real FujiNet.
- The receive margin is 0.9 ms (4.16 ms byte time against a 3.26 ms display
  kernel). The emulator says it holds; real hardware has the last word.
- Stack: 29 bytes between the deepest stack byte seen (`$01DB`) and the
  resident code below it. Real interrupt timing could nest deeper than the
  emulator showed.
- FujiNet firmware before v1.6.0 has the UDP-stream command but not baud
  selection; it will not work, and the lobby can only show that by never
  connecting.
