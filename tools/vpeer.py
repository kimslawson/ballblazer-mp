#!/usr/bin/env python3
"""vpeer - a PC stand-in for the second Atari.

Speaks the Ballblazer netplay protocol over UDP, the way a FujiNet in
NetStream mode relays it: every datagram is a run of raw serial bytes. Point
ONE real Atari + FujiNet at this computer's address and you can test the whole
link - lobby handshake, lockstep, loss recovery - before a second Atari is
involved. The PC "player" cannot see the game; it just wanders about and
shoots now and then, which is enough to see the opponent's rotofoil move and
the match stay alive. (It does not checksum the game, so the Atari's desync
check has nothing to compare and stays quiet.)

    vpeer.py join <atari-ip>      Atari hosts (answer H there); PC is player 2
    vpeer.py host                 Atari joins (answer J there); PC is player 1
    vpeer.py selftest             no network: two endpoints over a lossy pipe

On the Atari, choose DIRECT and enter this computer's IP address. Both ends
use UDP port 6502.

While the game runs vpeer prints, every two seconds: the tick it has reached
and how many ticks per second it managed (60 = full speed), how much of the
time it stood still waiting for the Atari's inputs, the round trip of an
input and its acknowledgement, and how many inputs were in flight. Stalls
mean the input delay is too small for the link (npproto.delay_for).
"""
import argparse
import math
import random
import socket
import sys
import time

import npproto as P

TICK = 1 / 59.92          # NTSC frame
FRAME_TIME = 1 / P.BYTES_PER_FRAME * TICK   # serial time of one byte
BEACON = 40 * TICK        # client HELLO repeat (as on the Atari)


class Player:
    """Lockstep bookkeeping for one side: mirrors the Atari's tick hook."""

    def __init__(self, delay, pilot):
        self.ep = P.Endpoint(delay)
        self.tick = 0
        self.pilot = pilot

    def advance(self):
        """Run the next tick if its remote input has arrived; queue ours."""
        if self.tick < len(self.ep.remote) and \
                self.ep.unacked() < P.UNACKED_MAX:
            self.ep.push(self.pilot(self.tick + self.ep.delay))
            self.tick += 1
            return True
        return False


def wander(seed, press_start_at=None):
    """A blind pilot: mostly forward, some turns, the odd shot."""
    rnd = random.Random(seed)
    state = {"c": P.NEUTRAL, "until": 0}

    def pilot(t):
        if press_start_at is not None and press_start_at <= t < press_start_at + 8:
            return P.code(key="start")
        if t >= state["until"]:
            state["c"] = P.code(rnd.choice(["U", "U", "U", "UL", "UR", "L", "R", ""]),
                                trig=rnd.random() < 0.15)
            state["until"] = t + rnd.randint(10, 60)
        return state["c"]
    return pilot


def run(args):
    host = args.mode == "host"
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("", args.port))
    sock.settimeout(0.002)
    peer = (args.atari, args.port) if args.atari else None
    lob = P.Parser(types=None, min_len=3)      # the lobby takes any type
    delay = args.delay
    seed = random.randrange(1, 65536)
    print("vpeer: %s on UDP %d%s" % (
        "hosting (PC = player 1)" if host else "joining (PC = player 2)",
        args.port, "" if peer else ", waiting for the Atari to call"))

    def send(f):
        if peer:
            sock.sendto(f, peer)

    def recv(par):
        """Valid frames that arrived (maybe none)."""
        nonlocal peer
        try:
            data, src = sock.recvfrom(256)
        except socket.timeout:
            return []
        peer = src
        return par.feed(data)

    def ping(timeout=2.0):
        """Round-trip time in seconds, or None."""
        t = time.time()
        send(P.frame(P.T_PING, bytes(2)))
        while time.time() - t < timeout:
            for f in recv(lob):
                if f[1] == P.T_PING:
                    return time.time() - t
        return None

    # ---- handshake --------------------------------------------------------
    last = 0.0
    welcomed = False
    done = False
    while not done:
        now = time.time()
        if not host and now - last > BEACON:
            send(P.frame(P.T_HELLO, bytes([P.VERSION, P.GAME_SUM & 255,
                                           P.GAME_SUM >> 8])))
            last = now
        for f in recv(lob):
            kind = f[1]
            if host and kind == P.T_HELLO:
                if f[2] != P.VERSION or f[3] | f[4] << 8 != P.GAME_SUM:
                    print("vpeer: the Atari runs a different version/image "
                          "(it says version %d)" % f[2])
                    continue
                if not welcomed and delay is None:
                    ping()                                  # one to settle
                    trips = [ping() for _ in range(P.PINGS)]
                    if None in trips:
                        delay = P.DELAY_DEFAULT
                        print("vpeer: could not time the link; delay %d" % delay)
                    else:
                        worst = math.ceil(max(trips) / TICK)
                        delay = P.delay_for(worst)
                        print("vpeer: round trip %.0f ms (min %.0f, max %.0f = "
                              "%d frames) -> delay %d frames"
                              % (1000 * sum(trips) / len(trips),
                                 1000 * min(trips), 1000 * max(trips), worst,
                                 delay))
                send(P.frame(P.T_WELCOME, bytes([seed & 255 | 1, seed >> 8,
                                                 delay])))
                welcomed = True
                print("vpeer: HELLO from %s - WELCOME sent (delay %d)"
                      % (peer[0], delay))
            elif host and kind in (P.T_GO, P.T_DATA) and welcomed:
                done = True
            elif not host and kind == P.T_PING:
                send(P.frame(P.T_PING, bytes(2)))       # the host times us
                last = time.time() + 1.5                # ... keep quiet a while
            elif not host and kind == P.T_WELCOME:
                delay = f[4]
                for _ in range(3):
                    send(P.frame(P.T_GO))
                print("vpeer: WELCOME from %s (delay %d) - GO sent"
                      % (peer[0], delay))
                done = True

    # ---- game -------------------------------------------------------------
    pl = Player(delay, wander(seed, press_start_at=600 if host else None))
    ep = pl.ep
    par = P.Parser()
    t0 = time.time()
    tx_free = time.time()
    shown = time.time()
    sent = {}                      # tick -> when our input first went out
    st = dict(rx=0, tx=0, rtt=[], stall=0.0, tick0=0, flight=0)
    while True:
        now = time.time()
        # our clock: never ahead of real time, never past the peer's inputs
        while pl.tick < (now - t0) / TICK:
            if not pl.advance():
                t0 += TICK          # stalled: this frame of wall time is lost
                st["stall"] += TICK
                break
        # the transmitter: back to back, at the speed of a 2400 baud line
        if now >= tx_free:
            f = ep.build()
            if f:
                send(f)
                st["tx"] += 1
                tx_free = now + len(f) * FRAME_TIME
                for t in range(ep.l_base, len(ep.local)):
                    sent.setdefault(t, now)
        for f in recv(par):
            st["rx"] += 1
            before = ep.l_base
            ep.on_frame(f, pl.tick)
            for t in range(before, ep.l_base):
                if t in sent:
                    st["rtt"].append(now - sent.pop(t))
        st["flight"] = max(st["flight"], ep.unacked())
        if now - shown > 2:
            r = st["rtt"]
            span = now - shown
            print("vpeer: tick %6d (%2.0f/s, stalled %2.0f%%)  input round "
                  "trip %3.0f ms (max %3.0f)  in flight %2d  rx %d tx %d"
                  % (pl.tick, (pl.tick - st["tick0"]) / span,
                     100 * st["stall"] / span,
                     1000 * sum(r) / len(r) if r else 0,
                     1000 * max(r) if r else 0, st["flight"],
                     st["rx"], st["tx"]))
            st.update(rtt=[], stall=0.0, tick0=pl.tick, flight=0)
            shown = now


def selftest():
    """Two endpoints over a lossy pipe that also cuts frames into pieces:
    each side must end up with exactly the other's inputs, in order."""
    rnd = random.Random(1)
    for loss in (0.0, 0.3):
        h = Player(4, wander(11))
        c = Player(4, wander(22))
        ph, pc = P.Parser(), P.Parser()
        for step in range(20000):
            h.advance()
            c.advance()
            for src, dst, par in ((h, c, pc), (c, h, ph)):
                f = src.ep.build()
                if f and rnd.random() >= loss:
                    if rnd.random() < 0.1:              # line noise
                        f = bytes([rnd.randrange(256)]) + f
                    cut = rnd.randrange(len(f) + 1)
                    for part in (f[:cut], f[cut:]):
                        for g in par.feed(part):
                            dst.ep.on_frame(g, dst.tick)
            if h.tick > 3000 and c.tick > 3000:
                break
        n = min(len(h.ep.remote), len(c.ep.local), 3000)
        m = min(len(c.ep.remote), len(h.ep.local), 3000)
        ok = (h.ep.remote[:n] == c.ep.local[:n] and
              c.ep.remote[:m] == h.ep.local[:m] and n > 2900 and m > 2900)
        print("selftest loss %.0f%%: host has %d of client's inputs, client has "
              "%d of host's - %s" % (loss * 100, n, m, "PASS" if ok else "FAIL"))
        if not ok:
            return 1
    # wire format spot checks (must match src/netplay/resident.s)
    f = P.frame(P.T_DATA, bytes([0x18, 0x18, 0xEF]))
    a, b = 0x5A, 0xC3
    for x in f[:-2]:
        a = (a + x) & 255
        b = (b + a) & 255
    assert f == bytes([6, 6, 0x18, 0x18, 0xEF, a, b])
    assert P.unrle(P.rle([15] * 5 + [14] * 9)[0]) == [15] * 5 + [14] * 9
    print("wire format: PASS")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawTextHelpFormatter)
    ap.add_argument("mode", choices=["host", "join", "selftest"])
    ap.add_argument("atari", nargs="?", help="the Atari's FujiNet address (join)")
    ap.add_argument("--port", type=int, default=P.PORT)
    ap.add_argument("--delay", type=int, default=None,
                    help="input delay in frames when hosting (3-20); "
                         "default: time the link and choose")
    args = ap.parse_args()
    if args.mode == "selftest":
        sys.exit(selftest())
    if args.mode == "join" and not args.atari:
        ap.error("join needs the Atari's address")
    try:
        run(args)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
