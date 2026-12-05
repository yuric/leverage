"""Check the hosting service's public receipt keys for the managed installer.

Usage: python3 -I receipt-keys.py KEYS_JSON OUTPUT

KEYS_JSON is the API's LEVERAGE_HOSTING_KEYS value (docs/DEPLOY.md, Hosted
apps): a JSON object of one or two receipt key IDs, the current key and
during a rotation the next one, each mapped to its PEM P-256 public key.
Anything else is refused, so a private key, another curve, a third key, a
duplicate or extra text never reaches the signed guest media. OUTPUT gets
the same keys as one compact JSON line, and each key ID and the SHA-256 of
its DER public key are printed so the packager can compare them with the
hosting service's GET /v1/keys before signing.
"""
import base64
import hashlib
import json
from pathlib import Path
import re
import sys

KEY_ID = re.compile(r"hosting-p256-[1-9][0-9]{0,8}")
BEGIN, END = "-----BEGIN PUBLIC KEY-----", "-----END PUBLIC KEY-----"
BASE64_LINE = re.compile(r"[A-Za-z0-9+/]{1,64}={0,2}")
# SubjectPublicKeyInfo { id-ecPublicKey, prime256v1 } and an uncompressed point.
P256_SPKI = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d030107034200")
P = 2**256 - 2**224 + 2**192 + 2**96 - 1
B = 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B
MAXIMUM_FILE_BYTES = 16 * 1024


class Refused(Exception):
    pass


def unique_object(pairs):
    keys = [key for key, _ in pairs]
    if len(keys) != len(set(keys)):
        raise Refused("a receipt key ID appears twice")
    return dict(pairs)


def refuse_constant(name):
    raise Refused(f"{name} is not a receipt key")


def public_key(key_id, pem):
    """The DER bytes of a PEM P-256 public key with nothing around it."""
    if not isinstance(pem, str):
        raise Refused(f"{key_id}: the value is not a PEM public key")
    lines = pem[:-1].split("\n") if pem.endswith("\n") else pem.split("\n")
    if len(lines) < 3 or lines[0] != BEGIN or lines[-1] != END:
        raise Refused(f"{key_id}: expected exactly one PEM public key and nothing else")
    body = lines[1:-1]
    if not all(BASE64_LINE.fullmatch(line) for line in body):
        raise Refused(f"{key_id}: the PEM body is not base64")
    try:
        der = base64.b64decode("".join(body), validate=True)
    except ValueError as error:
        raise Refused(f"{key_id}: the PEM body is not base64") from error
    if len(der) != len(P256_SPKI) + 65 or not der.startswith(P256_SPKI) or der[len(P256_SPKI)] != 4:
        raise Refused(f"{key_id}: not an uncompressed P-256 public key")
    point = der[len(P256_SPKI) + 1:]
    x, y = int.from_bytes(point[:32], "big"), int.from_bytes(point[32:], "big")
    if x >= P or y >= P or (y * y - (x * x * x - 3 * x + B)) % P != 0:
        raise Refused(f"{key_id}: the point is not on the P-256 curve")
    return der


def checked(text):
    try:
        keys = json.loads(text, object_pairs_hook=unique_object, parse_constant=refuse_constant)
    except json.JSONDecodeError as error:
        raise Refused("the file is not JSON") from error
    if not isinstance(keys, dict) or not 1 <= len(keys) <= 2:
        raise Refused("expected a JSON object of one or two receipt keys, the current and the next")
    seen = {}
    for key_id, pem in keys.items():
        if not KEY_ID.fullmatch(key_id):
            raise Refused(f"{key_id!r} is not a hosting receipt key ID (hosting-p256-N)")
        der = public_key(key_id, pem)
        if der in seen:
            raise Refused(f"{key_id} and {seen[der]} are the same key")
        seen[der] = key_id
    return keys, {key_id: hashlib.sha256(der).hexdigest() for der, key_id in seen.items()}


def main(argv):
    if len(argv) != 3:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    source, output = Path(argv[1]), Path(argv[2])
    try:
        data = source.read_bytes()
        if len(data) > MAXIMUM_FILE_BYTES:
            raise Refused("the file is larger than two public keys")
        keys, fingerprints = checked(data.decode("utf-8"))
    except (OSError, UnicodeDecodeError) as error:
        print(f"Unreadable hosting receipt keys: {error}", file=sys.stderr)
        return 1
    except Refused as error:
        print(f"Refused hosting receipt keys: {error}", file=sys.stderr)
        return 1
    output.write_text(json.dumps(keys, separators=(",", ":"), sort_keys=True) + "\n")
    for key_id in sorted(fingerprints):
        print(f"receipt key {key_id} sha256:{fingerprints[key_id]}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
