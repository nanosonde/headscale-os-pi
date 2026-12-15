#!/usr/bin/env python3
"""usign/signify key helper (no dependencies).

    signify-pub.py SECRET_KEY_FILE          print the matching public key file
    signify-pub.py --fingerprint KEY_FILE   print the key's fingerprint (16 hex digits),
                                            for a secret or public key

usign (OpenWrt) and OpenBSD signify share the key format: a line
"untrusted comment: ..." and one base64 line.
  public key: "Ed" | keynum[8] | ed25519 public key[32]
  secret key: "Ed" | "BK" | kdfrounds[4] | salt[16] | checksum[8] | keynum[8] | ed25519 secret key[64]
The ed25519 secret key is seed[32] | public key[32]. Only unencrypted secret
keys (kdfrounds 0, "signify -G -n") are accepted.
"""
import base64
import struct
import sys


def load(path):
    with open(path, encoding="ascii") as f:
        lines = [l.strip() for l in f if l.strip()]
    if len(lines) < 2 or not lines[0].startswith("untrusted comment:"):
        sys.exit(f"{path}: not a usign/signify key file")
    return base64.b64decode(lines[1])


def main():
    args = sys.argv[1:]
    fp_only = args[:1] == ["--fingerprint"]
    if fp_only:
        args = args[1:]
    if len(args) != 1:
        sys.exit(__doc__)
    raw = load(args[0])
    if len(raw) == 42 and raw[:2] == b"Ed":  # public key
        keynum, pub = raw[2:10], raw[10:42]
    elif len(raw) == 104 and raw[:4] == b"EdBK":  # secret key
        (rounds,) = struct.unpack(">I", raw[4:8])
        if rounds != 0:
            sys.exit(f"{args[0]}: secret key is passphrase protected (create it with signify -G -n)")
        keynum, pub = raw[32:40], raw[72:104]
    else:
        sys.exit(f"{args[0]}: unknown key format")
    if fp_only:
        print(keynum.hex())
        return
    print(f"untrusted comment: headscale-os-pi upgrade key {keynum.hex()}")
    print(base64.b64encode(b"Ed" + keynum + pub).decode())


main()
