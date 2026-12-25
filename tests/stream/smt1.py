"""What both ends of the stream tests share: the keys, the proofs and the packet.

stream_test.py is a Mac to the real host; stand_in_host.py is a PC to the real
Mac app. Written from docs/transport-smt1.md and the host's README, not from
either program's code. Sharing it is also what vouches for the stand-in: the
keys it derives are the ones the real host accepts in stream_test.py.
"""

import hashlib
import hmac

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

CONTROL_PORT = 47630
MEDIA_PORT = 47631
PING, PONG, VIDEO, AUDIO, INPUT, FEEDBACK, HOST_STAT, BYE = \
    0x01, 0x02, 0x10, 0x20, 0x30, 0x40, 0x41, 0x50
FRAME_START, FRAME_END, IDR = 0x01, 0x04, 0x08
# A request for lost video, the flag on what is sent for it, and "to the end".
RESEND, RESENT, TO_END = 0x42, 0x10, 0xFFFFFF


class Failed(Exception):
    pass


def check(condition, what):
    if not condition:
        raise Failed(what)
    print(f"  ok: {what}", flush=True)


def hmac256(key, data):
    return hmac.new(key, data, hashlib.sha256).digest()


def hkdf_expand(prk, info, length):
    out, block, counter = b"", b"", 1
    while len(out) < length:
        block = hmac256(prk, block + info + bytes([counter]))
        out += block
        counter += 1
    return out[:length]


class KeyPair:
    def __init__(self):
        self.private = ec.generate_private_key(ec.SECP256R1())
        self.point = self.private.public_key().public_bytes(
            serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)

    def agree(self, point):
        peer = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), point)
        return self.private.exchange(ec.ECDH(), peer)


class Direction:
    """One direction's key: eight clear bytes, AES-256-GCM, the tag last."""

    def __init__(self, key, fixed, tag):
        self.aead, self.fixed, self.tag, self.counter = AESGCM(key), fixed, tag, 0

    def seal(self, plaintext):
        header = bytes([0x10, self.tag]) + self.counter.to_bytes(6, "big")
        self.counter += 1
        return header + self.aead.encrypt(self.fixed + header[2:], plaintext, header)

    def open(self, record):
        header = record[:8]
        if len(record) < 24 or header[0] != 0x10 or header[1] != self.tag:
            raise InvalidTag
        return (int.from_bytes(header[2:], "big"),
                self.aead.decrypt(self.fixed + header[2:], record[8:], header))


def auth_proof(token, challenge, cnonce):
    return hmac256(token, b"SolStream agent auth v2" + challenge + cnonce)


def takeover_proof(token, challenge, cnonce, client, session=None):
    """The second proof with a `session`, which names the connection as well."""
    return hmac256(token, b"SolStream agent takeover " + (b"v2" if session else b"v1")
                   + challenge + cnonce + client.encode() + (session or "").encode())


def channel_keys(token, challenge, cnonce, cpub, hpub, secret):
    """The control channel's (host to Mac, Mac to host, the host's proof)."""
    # The challenge and the nonce go in as the hex they were sent as.
    salt = hashlib.sha256(b"SolStream channel v2" + challenge.hex().encode()
                          + cnonce.hex().encode() + cpub + hpub).digest()
    keys = hkdf_expand(hmac256(salt, secret + token), b"SolStream channel keys v2", 100)
    return (Direction(keys[0:32], keys[64:70], keys[75]),
            Direction(keys[32:64], keys[70:76], keys[75]), keys[76:88])


def media_keys(token, cpub, hpub, cnonce, hnonce, hcount, secret):
    """A media session's (host to Mac, Mac to host, the host's proof)."""
    transcript = hashlib.sha256(b"SMT/1" + cpub + hpub + cnonce + hnonce
                                + hcount.to_bytes(8, "big")).digest()
    keys = hkdf_expand(hmac256(transcript, secret + token),
                       b"SMT/1 keys v1\x00\x00" + transcript, 108)
    return (Direction(keys[0:32], keys[64:70], keys[79]),
            Direction(keys[32:64], keys[70:76], keys[79]), keys[80:92])
