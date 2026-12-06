# Timing: what the player feels, and why the numbers are what they are

## Felt latency

The only delay a player experiences is the **input delay**. A stick movement
takes effect `delay` frames later, on both machines at once. Both craft, the
ball and the score are always consistent. There is no rubber-banding and no
"who had the ball" dispute, because there is only one game.

## How much delay a link needs

Both machines stream continuously, and an input only has to travel one way.
On its way it waits for three things:

1. the frame already on the wire to finish (at 2400 baud a 9-byte frame takes
   2¼ video frames);
2. its own frame;
3. the network.

Each machine may then run ahead of the other by up to `delay` minus that
latency. So smooth play needs roughly **delay ≥ one-way latency**.

There is one complication. A frame carries at most six runs, starting from
the oldest input not yet acknowledged. On a slow link more inputs than that
are in flight, and the newest wait for an acknowledgement. The lobby's
rule, from the worst of 16 timed round trips *w* (in frames, as the OS
frame counter reports them), is:

**delay = ⌈w / 2⌉ + 5, plus 1 for every frame by which w exceeds 16;
clamped to 3–20.**

`tests/np_delay.py` simulates the whole thing and checks the rule (it is
part of `make test`):

- two protocol endpoints (`tools/npproto.py`);
- 2400-baud serialisation at both ends;
- a network leg of 0–10 frames each way, with the two machines out of phase.

For each leg it reports the share of frames either machine would stall at
every delay. The rule must never stall, and must never pick more than two
frames above the least delay that does not stall:

```
network  lobby    stalled % of the time at input delay ...
one way  measures   3   4   5   6   7   8   9  10  11  12  13  14  15  16
   0       4       32  14   3   0   0   0   0   0   0   0   0   0   0   0   lobby picks 7
   1       6       43  28  15   6   1   0   0   0   0   0   0   0   0   0   lobby picks 8
   2       8       52  38  26  16   7   2   0   0   0   0   0   0   0   0   lobby picks 9
   3      10       58  46  35  26  17   9   3   0   0   0   0   0   0   0   lobby picks 10
   4      12       63  52  42  33  25  17  11   4   0   0   0   0   0   0   lobby picks 11
   5      14       67  57  48  40  32  24  17  11   4   0   0   0   0   0   lobby picks 12
   6      16       71  61  53  45  38  30  24  18  11   3   0   0   0   0   lobby picks 13
   7      18       73  65  57  50  43  36  29  23  16  10   5   2   1   0   lobby picks 16
```

With too little delay, the game runs in a stop-and-go rhythm: it stutters
evenly on both machines, and the music with it. A number typed at the
host's delay prompt overrides the measurement. Smaller is snappier but may
stutter; larger is smooth but sluggish.

Through a relay, nobody times the link: the relay's START frame carries the
delay (`bb-relay --delay`, default 10). The lobby clamps it to 3–20. A relay
far away needs a larger one.

### Compared with taking turns

The first version of this link took turns: one packet each way, strictly
alternating. For a tick always to find its inputs waiting, a packet had to
last one and a half round trips. The rule was 1.5 × the worst round trip
+ 1. On the iPad/iPhone emulator test, smooth play needed 9–12 frames there.
A lost packet also cost a resend timeout: a visible freeze.

Streaming needs about a third of that delay. A lost frame costs nothing,
because the next one repeats its inputs.

## Round trips, estimated and measured

| setup | round trip | delay |
|---|---|---|
| two real Ataris + FujiNets on a LAN (estimate; not measured) | 4–5 frames, mostly serialisation | 7–8 frames |
| two emulators with built-in FujiNet-PC on a LAN (field test of the turn-taking version: an iPad and an iPhone) | 85–115 ms, 5–7 frames | 8–9 frames by today's rule (the turn-taking link needed 9–12) |

Emulators are slower than hardware here for a structural reason. They run
each frame in a burst and then sleep, so serial bytes that the FujiNet side
paces out in real time (one per 4.2 ms) are only picked up at the next
frame. Each direction costs an extra frame or two.

### What FujiNet does to the bytes

Read from the firmware source (`lib/device/sio/netstream.cpp`), not
measured:

- **Outgoing bytes.** In UDP mode, outgoing serial bytes are sent as a
  datagram once the batch is 3 ms old. At 2400 baud a byte takes 4.2 ms, so
  on real hardware **every byte travels as its own datagram**. An emulator
  emits a frame's worth of bytes in a burst, so there they travel together.
- **Incoming queue.** Since firmware of 2026-06-27, incoming UDP datagrams
  wait in a queue of at most four (`rx_depth` in the FujiNet configuration).
  When a fifth arrives, the oldest is discarded. Four one-byte datagrams are
  17 ms of line time, so a network hiccup longer than that costs bytes. The
  check bytes reject the damaged frame, and the next one carries the same
  inputs again: at worst a frame or two of stall. Raising `rx_depth` helps
  if it happens often.
- **TCP (ONLINE).** Neither point applies: bytes arrive in order and none
  are lost. Nagle is off (`docs/02-link.md`).

`tools/vpeer.py` prints the achieved tick rate and the share of time spent
waiting, every two seconds. It is the instrument for any link that
misbehaves.

## Why 2400 baud and not faster

POKEY holds one received byte. If the next one finishes before the CPU has
fetched the first, the first is gone. With the patch, the longest time the
CPU cannot take an IRQ is one display kernel: 51 scanlines, 3.26 ms. So:

| baud | byte time | survives a 3.26 ms blackout? |
|---|---|---|
| 19200 | 0.52 ms | no (6 bytes lost) |
| 4800 | 2.08 ms | no |
| **2400** | **4.16 ms** | **yes, with 0.9 ms to spare** |

Taking the interrupt *inside* the kernel is not an option. The kernel has
about 7 cycles of slack per scanline, so any detour shifts the rest of that
view down a line for a frame.

At 2400 baud the line carries 4 bytes per video frame in each direction. A
typical frame is 7–9 bytes, so a fresh one leaves every two to three video
frames.

## CPU budget

Per second, each direction moves 240 bytes at roughly 100 cycles each in the
interrupt handler. On top of that, about 30 frames are built and 30 parsed,
at a few hundred cycles each. That comes to about 70,000 cycles, roughly 4 %
of the CPU. The tick gains about 250 cycles of gate and decode, plus one
checksum slice of up to 32 bytes (about 600 cycles).

## Interrupt nesting, for the record

- The tick (VBI or main-loop context) runs with IRQs enabled, so bytes are
  collected during its 2.6 ms.
- If the VBI interrupts the IRQ handler itself, that tick runs with IRQs
  masked instead, because re-entering the handler would corrupt it. 2.6 ms
  is still inside the 4.16 ms window.
- If a display kernel interrupts the IRQ handler, the kernel's closing
  routine is not run there. It is handed to the IRQ handler, which runs it
  on its way out, with IRQs enabled.
- The state checksum's epoch boundary is updated with IRQs masked, so a SUM
  frame built in the interrupt handler never sees a half-updated sum.
- The tick hook and the IRQ-context protocol code share no scratch
  variables. They once did, and `tests/np_serial.py` caught it.
- Stack: the deepest the stack has been seen to go is `$01DB`, with the
  serial IRQ landing in a display kernel's long routine. The resident code
  below it in the stack page ends at `$01BD`. `docs/01-architecture.md`
  explains the arrangement.
