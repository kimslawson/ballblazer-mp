#!/usr/bin/env python3
"""memprofile - which RAM does Ballblazer actually use?

Runs the two linked emulators of the lockstep test (tests/nplink.py) through
the title screen, the options, the attract sequence and a long, randomly
played match, and snapshots the host's memory every few frames. Reports:

  * CHANGED  every address whose value ever changed after the game started
             (written by the simulation, the renderer or an interrupt);
  * QUIET    zero bytes in RAM that never changed - candidates for netplay
             code and data (they still have to pass a read test: see
             tools/readtest.py);
  * SIM      CHANGED minus the display bookkeeping the soak already knows
             about (tests/np_soak.py RENDER) and minus our own link state:
             the cells a desync checksum has to cover.

Addresses and counts only; no game bytes are stored. Writes build/memprofile.json.

    python3 tools/memprofile.py [rounds] [seed]
"""
import json
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(ROOT, "tests"))
from nplink import Link, ranges  # noqa: E402
from np_soak import RENDER, IGNORE  # noqa: E402

RAM_END = 0xBFFF          # the game image ends here; above is OS/hardware
CODE = (0x3819, 0xBBFF)   # the loaded image (never modified, docs/04)


def main():
    rounds = int(sys.argv[1]) if len(sys.argv) > 1 else 120
    seed = int(sys.argv[2]) if len(sys.argv) > 2 else 3
    rnd = random.Random(seed)
    changes = [0] * (RAM_END + 1)
    prev = None
    snaps = 0

    def snap(k):
        nonlocal prev, snaps
        m = k.h.dump(0, RAM_END)
        if prev is not None:
            for i in range(len(m)):
                if m[i] != prev[i]:
                    changes[i] += 1
        prev = m
        snaps += 1
        return m

    with Link(delay=8, seed=seed * 101 + 7) as k:
        k.run(30)
        snap(k)
        # title / attract: leave it alone long enough for any demo to start
        for _ in range(40):
            k.run(4)
            snap(k)
        # options: OPTION and SELECT cycle the settings
        for key in ("option", "select", "select", "option", "select"):
            for _ in range(3):
                k.run(1, hin={key: True})
                k.run(2)
                snap(k)
        k.run(2, hin=dict(start=True))
        k.run(8)
        snap(k)
        for n in range(rounds):
            def pick():
                j = rnd.choice(["U", "U", "U", "UL", "UR", "L", "R", "D",
                                "DL", "DR", ""])
                return dict(joy0=j, trig0=rnd.random() < 0.3)
            k.run(rnd.randint(1, 3), hin=pick(), cin=pick())
            m = snap(k)
            if n % 20 == 0:
                print("round %d/%d  changed so far: %d" % (
                    n, rounds, sum(1 for c in changes if c)), flush=True)
        final = prev

    def in_any(a, rs):
        return any(lo <= a <= hi for lo, hi in rs)

    changed = [a for a in range(RAM_END + 1) if changes[a]]
    ours = [(0x0100, 0x01FF), (0x0224, 0x02FF), (0xBC00, 0xBFFF),
            ] + IGNORE
    sim = [a for a in changed if not in_any(a, RENDER) and not in_any(a, ours)]
    quiet = [a for a in range(0x0000, RAM_END + 1)
             if not changes[a] and final[a] == 0 and not in_any(a, [CODE])]
    out = dict(snapshots=snaps,
               changed=ranges(changed),
               sim=ranges(sim), sim_bytes=len(sim),
               quiet=[r for r in ranges(quiet) if r[1] - r[0] >= 15])
    os.makedirs(os.path.join(ROOT, "build"), exist_ok=True)
    with open(os.path.join(ROOT, "build/memprofile.json"), "w") as f:
        json.dump(out, f, indent=1)
    print("snapshots %d; changed %d bytes; sim %d bytes" % (
        snaps, len(changed), len(sim)))
    print("SIM:", " ".join("%04X-%04X" % r for r in out["sim"]))
    print("QUIET (16+ bytes):", " ".join("%04X-%04X" % tuple(r)
                                        for r in out["quiet"]))


if __name__ == "__main__":
    main()
