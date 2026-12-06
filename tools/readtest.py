#!/usr/bin/env python3
"""readtest - prove that a RAM range is really free while the game runs.

memprofile.py finds bytes the game never WRITES. This checks the other half:
that nothing READS them. Two linked emulators run the lockstep test build; once
the game has started, the host's copy of the range is filled with random
garbage and the client's is left as the game left it (zero). Then they play a
long, lossy, randomly steered session. If anything - the simulation, the
renderer, an interrupt - read those bytes, the two machines would stop agreeing
(their memory is compared on common ticks) or draw different pictures. At the
end the garbage must still be intact on the host (nobody wrote it either).

    python3 tools/readtest.py START END [rounds] [seed]      (hex addresses)
"""
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(ROOT, "tests"))
from nplink import Link, ranges  # noqa: E402
from np_soak import RENDER, IGNORE  # noqa: E402


def shape(path):
    """The picture as lit / unlit pixels: colour cycling (render bookkeeping
    that legitimately differs between the machines) does not count, anything
    drawn from garbage would."""
    from PIL import Image
    return Image.open(path).convert("L").point(lambda v: 255 if v > 24 else 0
                                               ).tobytes()


def main():
    lo, hi = int(sys.argv[1], 16), int(sys.argv[2], 16)
    rounds = int(sys.argv[3]) if len(sys.argv) > 3 else 80
    seed = int(sys.argv[4]) if len(sys.argv) > 4 else 5
    rnd = random.Random(seed)
    control = os.environ.get("CONTROL")      # 1 = no garbage: baseline
    garbage = [rnd.randrange(1, 256) for _ in range(hi - lo + 1)]
    skip = RENDER + IGNORE + [(lo, hi)]
    bad, pic = [], 0
    with Link(delay=12, seed=seed * 31 + 3) as k:
        k.run(30)
        if not control:
            k.h.poke(lo, garbage)
        else:
            garbage = [0] * len(garbage)
        for key in ("option", "select", "select"):      # options screen too
            k.run(1, hin={key: True})
            k.run(3)
        k.run(2, hin=dict(start=True))
        k.run(8)
        k.drop = lambda p: rnd.random() < 0.2
        for n in range(rounds):
            def pick():
                j = rnd.choice(["U", "U", "UL", "UR", "L", "R", "D", ""])
                return dict(joy0=j, trig0=rnd.random() < 0.3)
            k.run(rnd.randint(1, 4), hin=pick(), cin=pick())
            if n % 8 == 7:
                t = k.freeze()
                k.run(4)
                d = [a for a, _, _ in k.diff()
                     if not any(a0 <= a <= a1 for a0, a1 in skip)]
                if d:
                    bad += d
                    print("tick %3d: %d bytes differ: %s" % (t, len(d), " ".join(
                        "%04X-%04X" % r for r in ranges(d)[:12])))
                hs = k.h.shot(ROOT + "/build/shots/rt_h.png")
                cs = k.c.shot(ROOT + "/build/shots/rt_c.png")
                if hs and cs and shape(hs) != shape(cs):
                    pic += 1
                    print("tick %3d: the pictures differ" % t)
                    os.replace(hs, ROOT + "/build/shots/rt_h_%03d.png" % n)
                    os.replace(cs, ROOT + "/build/shots/rt_c_%03d.png" % n)
                k.thaw()
        left = list(k.h.dump(lo, hi))
    written = [lo + i for i in range(len(left)) if left[i] != garbage[i]]
    print("range %04X-%04X: sim/RAM diffs %d, picture diffs %d, written %d"
          % (lo, hi, len(bad), pic, len(written)))
    if written:
        print("written:", " ".join("%04X-%04X" % r for r in ranges(written)))
    ok = not bad and not pic and not written
    print("PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
