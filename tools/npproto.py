#!/usr/bin/env python3
"""npproto - reference implementation of the Ballblazer netplay link protocol.

Mirrors src/netplay/resident.s (the game) and src/netplay/lobby.s (the
handshake) byte for byte. Used by the emulator tests and by tools/vpeer.py (a
PC stand-in for the second Atari).

Frame (also a frame of the FujiNet game relay's protocol v1, so a relay passes
it on unchanged):

    LEN TYPE BODY... CKA CKB     LEN = the bytes after it (TYPE .. CKB)
    check bytes: a = $5A, b = $C3; for LEN, TYPE, BODY: a += byte, b += a

In a match (both directions stream all the time, full duplex):
    DATA $06  ACK BASE RUN...  ACK  = first tick of the receiver's inputs the
                                      sender still lacks
                               BASE = tick the first RUN starts at (the
                                      sender's oldest unacknowledged input)
                               RUN  = bits 0-4 input code, 5-7 repeats - 1
    SUM  $07  EPOCH A B        checksum of 64 ticks of simulation state
Handshake (direct link):
    HELLO $20 VERSION SUM_LO SUM_HI    client -> host, repeated
    WELCOME $21 SEED_LO SEED_HI DELAY  host -> client
    PING $22 x x                       host times the link; client echoes
    GO $23                             client -> host (3 times)
Input code: bits 0-3 joystick nibble (PORTA style, 0 = pushed) or a key
(1 START, 2 SELECT, 3 OPTION, 4 SPACE, 8 ESC, 12 RETURN); bit 4 = trigger.
"""
T_DATA, T_SUM = 0x06, 0x07
T_HELLO, T_WELCOME, T_PING, T_GO = 0x20, 0x21, 0x22, 0x23
NEUTRAL = 0x0F
VERSION = 4
DELAY_MIN, DELAY_MAX, DELAY_DEFAULT = 3, 20, 9
GAME_SUM = 0xA4A5
PORT = 6502
RUNS = 6                   # at most this many runs in one DATA frame
KEEP = 8                   # with nothing new, still send every 8 ticks
RING = 64                  # the Atari's input rings (ticks)
UNACKED_MAX = 56           # the Atari stalls rather than queue more
CK_A, CK_B = 0x5A, 0xC3

KEYS = {"start": 1, "select": 2, "option": 3, "space": 4, "esc": 8,
        "return": 12}
_DIR = {"U": 1, "D": 2, "L": 4, "R": 8}


def code(stick="", trig=False, key=None):
    """Input code from a stick string like 'UL', trigger and/or key name."""
    if key:
        return KEYS[key]
    v = 0x0F
    for c in stick.upper():
        v &= ~_DIR[c]
    return v | (0x10 if trig else 0)


PINGS = 16                 # round trips the lobby times
BAUD = 2400
BYTES_PER_FRAME = BAUD / 10 / 59.92     # ~4 bytes leave per video frame


def delay_for(worst):
    """The input delay the lobby derives from the slowest of the PINGs it
    timed, in frames (lobby.s `measure`).

    Both machines stream continuously, so an input only has to travel one way:
    wait for the frame being sent to finish (up to 3 frames at 2400 baud), its
    own frame, the network. In lockstep each machine may then run ahead of the
    other by up to delay - (that latency), so delay >= one-way latency would
    do - but a frame carries at most RUNS runs, starting from the oldest input
    not yet acknowledged, and on a slow link more inputs than that are in
    flight: the newest then wait for an acknowledgement. So:
        delay = round trip / 2 + 5,  and 1 more per frame beyond 16
    (tests/np_delay.py simulates the link and checks this)."""
    d = (worst + 1) // 2 + 5 + max(0, worst - 16)
    return max(DELAY_MIN, min(DELAY_MAX, d))


def check(data):
    a, b = CK_A, CK_B
    for x in data:
        a = (a + x) & 0xFF
        b = (b + a) & 0xFF
    return a, b


def frame(typ, body=b""):
    f = bytes([len(body) + 3, typ]) + bytes(body)
    return f + bytes(check(f))


class Parser:
    """Byte stream -> validated frames, found by shape (as the 6502 does):
    a plausible LEN, an accepted TYPE, the check bytes. Anything else is
    shifted out one byte at a time."""

    def __init__(self, types=(T_DATA, T_SUM), min_len=5, max_len=11):
        self.buf = bytearray()
        self.types, self.min_len, self.max_len = types, min_len, max_len

    def feed(self, data):
        out = []
        for x in data:
            self.buf.append(x)
            while self.buf:
                n = self.buf[0]
                if not self.min_len <= n <= self.max_len or (
                        len(self.buf) > 1 and self.types is not None and
                        self.buf[1] not in self.types):
                    del self.buf[0]
                    continue
                if len(self.buf) < n + 1:
                    break
                f = bytes(self.buf[:n + 1])
                if check(f[:-2]) == (f[-2], f[-1]):
                    out.append(f)
                    self.buf.clear()
                    break
                del self.buf[0]
        return out


def rle(codes, max_runs=RUNS):
    """Pack consecutive input codes -> (runs, how many codes they hold)."""
    body, i = bytearray(), 0
    while i < len(codes) and len(body) < max_runs:
        c, run = codes[i], 1
        i += 1
        while i < len(codes) and codes[i] == c and run < 8:
            run += 1
            i += 1
        body.append(c | (run - 1) << 5)
    return bytes(body), i


def unrle(body):
    out = []
    for b in body:
        out += [b & 0x1F] * ((b >> 5) + 1)
    return out


class Endpoint:
    """One side of a match: our inputs (local, indexed by tick), theirs
    (remote), what they have acknowledged (l_base). Mirrors `build` and
    `got_data`, 8-bit tick fields included."""

    def __init__(self, delay):
        self.delay = delay
        self.local = [NEUTRAL] * delay
        self.remote = [NEUTRAL] * delay
        self.l_base = delay
        self.b_ack = None
        self.keep = 0

    def push(self, c):
        """Queue our input for the next tick slot."""
        self.local.append(c)

    def unacked(self):
        return len(self.local) - self.l_base

    def build(self, force=False):
        """The next DATA frame, or None when there is nothing to say (the
        Atari stays quiet, except for a keepalive every KEEP calls)."""
        if not force and not self.unacked() and self.b_ack == len(self.remote):
            self.keep += 1
            if self.keep < KEEP:
                return None
        self.keep = 0
        self.b_ack = len(self.remote)
        runs, _ = rle(self.local[self.l_base:])
        return frame(T_DATA, bytes([self.b_ack & 0xFF, self.l_base & 0xFF])
                     + runs)

    def on_frame(self, f, tick=None):
        """A valid frame from the peer. tick = our next tick, for the ring
        room check (the Atari never stores more than 60 ticks ahead)."""
        if f[1] != T_DATA:
            return
        ack, base = f[2], f[3]
        step = (ack - self.l_base) & 0xFF
        if step <= (self.unacked() & 0xFF):
            self.l_base += step
        have = (len(self.remote) - base) & 0xFF
        if have >= 0x80:
            return                       # a gap: cannot happen
        for c in unrle(f[4:-2]):
            if have:
                have -= 1
                continue
            if tick is not None and len(self.remote) - tick >= 60:
                return
            self.remote.append(c)
