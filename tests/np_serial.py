#!/usr/bin/env python3
"""np_serial - exercise the REAL serial driver and the lobby inside the game.

The stock emulator has no FujiNet, but it does emulate POKEY's serial port at
the byte/interrupt level for the cassette. So a "tape" stands in for the remote
machine: a CAS image holding, at 2400 baud and with real-time gaps, exactly the
bytes the other side would send - its half of the handshake, then a DATA
frame every 100 ms for a minute. The production resident code (interrupt-
driven full-duplex receive and transmit, the IRQ re-enables around the display
kernels) has to catch every byte while the game's display interrupts hog the
CPU; the emulator models POKEY's one-byte receive buffer, so a late interrupt
shows up as an overrun and a damaged (rejected) frame. A tape cannot listen,
so it acknowledges the Atari's inputs blind: up to what the Atari must have
produced by then.

The lobby is driven through its real prompts with typed keys; only the two
FujiNet SIO commands are stubbed out (NOFUJI build).

    np_serial.py client     the tape plays the host   (default)
    np_serial.py host       the tape plays the client
    np_serial.py host-auto  ... and the host times the link itself (RETURN at
                            the delay prompt) instead of being told a delay
    np_serial.py online     ONLINE: the tape plays a game relay (its list of
                            waiting players, then the match start) and then
                            the opponent's frames, which a relay passes on
                            unchanged
    np_serial.py client --watch
                            ... then replay the session in a normal emulator
                            window at real speed, with sound (about 2 minutes:
                            disk boot, lobby, handshake, a minute of play)

Every run first mistypes the opponent's address twice and takes both ways
back to the menu (RETURN at the role prompt; START while waiting).

Pass = the last address typed is the one handed to FujiNet, every input on
the tape arrived (none lost to a damaged frame), the game is in a match, and
the code copied into page 1, page 2 and $098A is intact - in particular the
stack never grew down into it (the deepest stack byte is printed). ONLINE
also checks the relay's port and seed were used. The client run then lets
the tape run out: 12.8 s later the Atari must say the other side stopped
answering, and OPTION must reboot it into the lobby.
Needs rom/ballblazer.atr and the stock atari800.
"""
import os
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(ROOT, "tools"))
import npproto as P  # noqa: E402
from rig import Rig, replay  # noqa: E402
from nplink import labels  # noqa: E402

BAUD = 2400
DELAY = 4
PACKETS = 600            # one every 100 ms
TICKS_PER_PACKET = 5     # 50 ticks/s: just under what the game consumes


def chunk(kind, data=b"", aux=0):
    return kind + struct.pack("<HH", len(data), aux) + data


PING_MS = 80             # host-auto: the tape answers a ping every 80 ms


RELAY_SEED = 0x7A31


def relay(typ, body=b""):
    """A game relay's own message: LEN TYPE BODY, no check bytes."""
    return bytes([len(body) + 1, typ]) + bytes(body)


def make_tape(path, tape_is_host, pings=False, delay=DELAY, online=False):
    """The remote side's transmissions as a cassette image. Returns the number
    of ticks of input it carries."""
    byte_ms = 10000.0 / BAUD
    t = chunk(b"FUJI", b"ballblazer netplay serial test") + chunk(b"baud", aux=BAUD)
    if online:                   # the relay: who is waiting, then the start
        t += chunk(b"data", relay(0x03, b"\x01THOMAS\0\0\0"), 1500)
        t += chunk(b"data", relay(0x05, bytes([1, RELAY_SEED & 255,
                                                RELAY_SEED >> 8, delay])
                                  + b"THOMAS\0\0"), 4000)
    elif tape_is_host:
        welcome = P.frame(P.T_WELCOME, bytes([0x35, 0x9C, DELAY]))
        t += chunk(b"data", welcome, 1500)
        t += chunk(b"data", welcome, 800)
    else:
        hello = P.frame(P.T_HELLO, bytes([P.VERSION, P.GAME_SUM & 255,
                                          P.GAME_SUM >> 8]))
        t += chunk(b"data", hello, 1500)
        if pings:                # 1 to settle + the timed echoes
            ping = P.frame(P.T_PING, bytes(2))
            t += chunk(b"data", ping, 400)
            for _ in range(P.PINGS):
                t += chunk(b"data", ping, int(PING_MS - len(ping) * byte_ms))
        else:
            t += chunk(b"data", hello, 1500)
        t += chunk(b"data", P.frame(P.T_GO), 1500)
        t += chunk(b"data", P.frame(P.T_GO), 800)
    ep = P.Endpoint(delay)
    gap = 6000                   # the Atari is busy starting the game
    total = 0
    for n in range(PACKETS):
        if 40 <= n < 42 and tape_is_host:
            c = P.code(key="start")
        elif n >= 60:
            c = P.code("U" if (n // 20) % 3 else "UL", trig=(n % 37 == 0))
        else:
            c = P.NEUTRAL
        for _ in range(TICKS_PER_PACKET):
            ep.push(c)
        # blind acknowledgement: the Atari has run every tick we sent before
        # this frame, so it has produced its inputs up to there + delay
        ack = ep.l_base + ep.delay
        runs, k = P.rle(ep.local[ep.l_base:])
        assert k == TICKS_PER_PACKET
        f = P.frame(P.T_DATA, bytes([ack & 0xFF, ep.l_base & 0xFF]) + runs)
        total += k
        ep.l_base += k           # a tape cannot resend
        t += chunk(b"data", f, gap)
        gap = int(100 - len(f) * byte_ms)
    open(path, "wb").write(t)
    return total


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    watch = "--watch" in sys.argv
    role = args[0] if args else "client"
    assert role in ("host", "client", "host-auto", "online")
    auto = role == "host-auto"
    online = role == "online"
    # an 80 ms round trip is 4.8 frames; counted in whole frames, the slowest
    # of sixteen comes out as 5, perhaps 6 (or 7)
    delays = sorted({P.delay_for(w) for w in (5, 6, 7)}) if auto else [DELAY]

    def sh(*a):
        subprocess.run(a, cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
    os.makedirs(os.path.join(ROOT, "build/np"), exist_ok=True)
    for src, obj in (("resident", "res2"), ("lobby", "lob2")):
        sh("ca65", "-g", "-t", "none", "-D", "TEST=0", "-D", "NOFUJI=1", "-I",
           "src/netplay", "src/netplay/%s.s" % src, "-o", "build/np/%s.o" % obj)
    sh("ld65", "-C", "cfg/netplay.cfg", "-Ln", "build/np/np2.lbl", "-o",
       "build/np/np2", "build/np/res2.o", "build/np/lob2.o")
    sh(sys.executable, "tools/mkdisk.py", "rom/ballblazer.atr", "build/np/np2",
       "build/np/serial.atr")
    L = labels(os.path.join(ROOT, "build/np/np2.lbl"))
    cas = os.path.join(ROOT, "build/np/serial-%s.cas" % role)
    total = make_tape(cas, tape_is_host=(role in ("client", "online")),
                      pings=auto, delay=delays[0], online=online)

    disk = os.path.join(ROOT, "build/np/serial.atr")
    extra = ["-nopatch", "-tape", cas, "-tape-readonly"]
    rec = os.path.join(ROOT, "build/np/serial-%s.playback" % role)
    with Rig(disk, extra=extra, record=rec if watch else None) as r:
        r.step(1700)                       # boot at real disk speed
        # A mistyped address has to be fixable without an editing key:
        r.type("2\n")                      # DIRECT
        r.step(30)
        r.type("10.0.0.9\n")               # 1. wrong ...
        r.step(30)
        r.type("\n")                       #    ... RETURN at the role prompt
        r.step(30)                         #    goes back to the menu
        r.type("2\n")
        r.step(30)
        r.type("10.0.0.3\n")               # 2. wrong again, and not noticed
        r.step(30)                         #    until the lobby is waiting:
        r.type("J\n")
        r.step(30)
        r.step(8, start=True)              #    START goes back as well
        r.step(30)
        if online:
            r.type("1\n")                  # ONLINE
            r.step(30)
            r.type("10.0.0.7:9803\n")      # the relay
            r.step(200)                    # its list arrives ...
            was = r.dump(0xBC03, 0xBC04)
            daux = r.dump(0x030A, 0x030B)  # the relay's port, as opened
            sent = bytes(r.dump(L["fbuf"], L["fbuf"] + 8))   # and host
            r.type("1")                    # ... challenge player 1
            seed = None                    # the seed the relay gave (caught
            for _ in range(400):           # before the game stirs rnd0/1)
                r.step(2)
                c = r.dump(0xBC03, 0xBC04)
                if c != was:
                    seed = (c[0], c[1])
                    break
        else:
            r.type("2\n")                  # DIRECT
            r.step(30)
            r.type("10.0.0.2\n")           # opponent's address
        r.step(30)
        if online:
            pass
        elif role != "client":
            r.type("H\n")
            r.step(30)
            r.type("\n" if auto else "%d\n" % DELAY)   # input delay
        else:
            r.type("J\n")
        r.shot(os.path.join(ROOT, "build/shots/serial_lobby_%s.png" % role))
        if not online:                     # what FujiNet was given
            sent = bytes(r.dump(L["fbuf"], L["fbuf"] + 8))
            daux = r.dump(0x030A, 0x030B)
        port = daux[0] << 8 | daux[1]
        # the START key belongs to the lobby until the game runs
        st = {}
        moves = ["U", "UL", "U", "UR", "U", "L", "U", "R"]
        cleared = False
        for n in range(60):
            if role != "client" and n == 8:
                r.step(8, start=True)      # the host starts the match
            if n >= 10:                    # this Atari's player flies about
                r.set(joy0=moves[n % len(moves)], trig0=(n % 5 == 0))
            r.step(160)
            m = r.dump(0x0900, 0x0AFF)
            st = {k: m[L[k] - 0x900] for k in
                  ("tick", "r_wr", "l_wr", "l_base", "net_mode", "tx_busy",
                   "hw_ready")}
            print("%s" % st, flush=True)
            if st["tick"] and not cleared:  # the game runs: clear `arm`
                cleared = True              # and what the lobby's stack left
                r.poke(L["arm"], *[0] * (0x01E0 - L["arm"]))
            if n > 20 and st["tick"] == st["r_wr"] and \
                    st["r_wr"] in [(d + total) & 0xFF for d in delays]:
                break
        r.shot(os.path.join(ROOT, "build/shots/serial_%s.png" % role))
        cfg = r.dump(0xBC00, 0xBC05)
        # the code copied at launch is unharmed - in particular the stack
        # never grew down into RES3 (the floor of the stack page) beyond
        # `arm`, which is dead after the first tick and was cleared then
        lob = open(os.path.join(ROOT, "build/np/np2.lobby"), "rb").read()
        intact = True
        for seg in ("RES2", "RES3", "RES4"):
            run, n = L["__%s_RUN__" % seg], L["__%s_SIZE__" % seg]
            if seg == "RES3":
                n = L["arm"] - run
            off = L["__%s_LOAD__" % seg] - 0x2000
            got, want = r.dump(run, run + n - 1), lob[off:off + n]
            bad = [run + i for i in range(n) if got[i] != want[i]]
            if seg == "RES4":            # sum_step rewrites one operand
                bad = [a for a in bad if not L["sum_step"] <= a < L["sc_lo"]]
            if bad:
                print("%s overwritten at %s" % (seg, " ".join(
                    "%04X" % a for a in bad)))
                intact = False
        floor = r.dump(L["arm"], 0x01DF)
        deep = next((L["arm"] + i for i, v in enumerate(floor) if v), 0x01E0)
        print("copied code intact: %s; deepest stack byte $%04X, %d bytes "
              "above the live code" % (intact, deep, deep - L["arm"]))
        gone = rebooted = None
        if role == "client" and st.get("tick") is not None:
            # the tape has run out: after 12.8 s of silence the Atari says so
            r.set(joy0="", trig0=False)
            r.step(60 * 16)
            pc = r.regs()["PC"]
            gone = L["lost"] <= pc < L["dl"]
            r.shot(os.path.join(ROOT, "build/shots/serial_lost.png"))
            r.step(8, option=True)         # OPTION: reboot into the lobby
            r.step(1700)
            rebooted = bytes(r.dump(L["m_banner"], L["m_banner"] + 8)) == \
                b"BALLBLAZE"
            r.shot(os.path.join(ROOT, "build/shots/serial_reboot.png"))

    want = (cfg[1] + total) & 0xFF
    ok = (intact and st["r_wr"] == want and st["tick"] == want
          and st["net_mode"] == 0 and cfg[1] in delays
          and sent == (b"10.0.0.7\0" if online else b"10.0.0.2\0")
          and cfg[0] == (0x80 if role in ("client", "online") else 0x00))
    if online:
        ok = ok and port == 9803 and seed == (RELAY_SEED & 255 | 1,
                                              RELAY_SEED >> 8) \
            and cfg[5] & 0x40
        print("relay: port %d, seed %s, link byte %02X"
              % (port, seed and "%02X%02X" % (seed[1], seed[0]), cfg[5]))
    if gone is not None:
        print("tape ran out: lost screen %s; OPTION rebooted into the lobby %s"
              % (gone, rebooted))
        ok = ok and gone and rebooted
    print("role %s: the tape sent %d ticks in %d frames; this Atari has "
          "r_wr=%d (want %d), tick=%d, delay=%d"
          % (role, total, PACKETS, st["r_wr"], want, st["tick"], cfg[1]))
    print("PASS" if ok else "FAIL")
    if watch and ok:
        print("Replaying in a window (real speed; it closes by itself). The "
              "first half minute is the disk loading.")
        replay(disk, rec, extra=extra)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
