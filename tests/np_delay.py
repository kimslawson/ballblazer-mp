#!/usr/bin/env python3
"""np_delay - how much input delay does the streaming link need?

No emulator, no game image: two protocol endpoints (tools/npproto.py, the
reference for resident.s) joined by a simulated line - 2400 baud serial at
each end (a frame takes its length / 4 video frames to leave), a network leg
of fixed latency in between. Each side runs one tick per video frame whenever
the other side's input for that tick has arrived (the tick gate), and its
transmitter sends frames back to back whenever there is something to say,
just as `tx_kick` does.

Checks the rule the lobby relies on (npproto.delay_for): from the worst PING
round trip the lobby would measure on that line, it must pick a delay that
never stalls, and not more than a couple of frames beyond the least that
would do. Prints the table, which is also the quickest way to see what a
given link will feel like.
"""
import heapq
import math
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "tools"))
import npproto as P  # noqa: E402

FRAMES, WARMUP = 2400, 300
BPF = P.BYTES_PER_FRAME


def measured_rt(leg):
    """The worst round trip the lobby's PING timing reports (whole frames of
    RTCLOK, so up to one more than the real time)."""
    ping = len(P.frame(P.T_PING, bytes(2)))
    return math.ceil(2 * leg + 2 * ping / BPF) + 1


def stalled(leg, delay):
    """Share of frames (%) in which the host / the client had to wait."""
    eps = [P.Endpoint(delay), P.Endpoint(delay)]
    tick, stalls = [0, 0], [0, 0]
    tx_free = [0.0, 0.0]               # when each transmitter is idle again
    line, n = [], 0                    # (arrival time, serial, to whom, frame)

    def kick(i, now):
        nonlocal n
        while tx_free[i] <= now:
            f = eps[i].build()
            if f is None:
                return
            start = max(now, tx_free[i])
            tx_free[i] = start + len(f) / BPF
            heapq.heappush(line, (tx_free[i] + leg, n, 1 - i, f))
            n += 1

    for fr in range(FRAMES):
        for i in (0, 1):
            now = fr + 0.37 * i            # the two machines are not in phase
            while line and line[0][0] <= now:
                _, _, to, f = heapq.heappop(line)
                eps[to].on_frame(f, tick[to])
            kick(i, now)
            e = eps[i]
            if len(e.remote) <= tick[i] or e.unacked() >= P.UNACKED_MAX:
                stalls[i] += fr >= WARMUP
                continue
            e.push(P.code("U" if (tick[i] // 7) % 2 else "UL",
                          trig=tick[i] % 23 == 0))
            tick[i] += 1
    # what arrived is what was sent
    for i in (0, 1):
        k = min(len(eps[i].remote), len(eps[1 - i].local))
        assert eps[i].remote[:k] == eps[1 - i].local[:k], "inputs corrupted"
    return [100.0 * s / (FRAMES - WARMUP) for s in stalls]


def main():
    ok = True
    print("network  lobby    stalled % of the time at input delay ...")
    print("one way  measures " + " ".join("%3d" % d for d in range(3, 21)))
    for leg in range(0, 11):
        row = [max(stalled(leg, d)) for d in range(3, 21)]
        rt = measured_rt(leg)
        chosen = P.delay_for(rt)
        least = next((d for d, v in zip(range(3, 21), row) if v == 0), None)
        print("  %2d      %2d      %s   lobby picks %d"
              % (leg, rt, " ".join("%3.0f" % v for v in row), chosen))
        if chosen < P.DELAY_MAX and max(stalled(leg, chosen)) > 0:
            print("FAIL: the lobby's choice for a %d-frame leg stalls" % leg)
            ok = False
        if least is not None and chosen > least + 2:
            print("FAIL: the lobby's choice is %d frames more than needed"
                  % (chosen - least))
            ok = False
    print("PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
