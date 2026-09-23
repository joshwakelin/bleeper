#!/usr/bin/env python3
"""
generate_keys.py
Generates an EC key pair on SECP224R1 for use with OpenHaystack / Find My.
Outputs keys.json — keep this file SAFE, it's your tracker's identity.

Key format notes:
  - private_key: 28-byte raw private key, base64 encoded
  - adv_key_hex: 28-byte X coordinate of public key (no compression prefix)
                 This is what Apple's Find My network uses.
                 MAC address = adv_key[0..5] (with adv_key[0] | 0xC0)
                 Payload     = adv_key[6..27] (22 bytes)
                 Hint byte   = adv_key[0] >> 6
"""

import base64
import hashlib
import json
import os
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives import serialization

def generate_keypair(name: str) -> dict:
    private_key = ec.generate_private_key(ec.SECP224R1())

    # Private key as raw bytes (big-endian, 28 bytes)
    priv_int   = private_key.private_numbers().private_value
    priv_bytes = priv_int.to_bytes(28, "big")
    priv_b64   = base64.b64encode(priv_bytes).decode()

    # Advertisement key = X coordinate of public key (28 bytes, no prefix)
    # This is what Apple's Find My protocol uses, per the research paper.
    adv_key_bytes = private_key.public_key().public_numbers().x.to_bytes(28, "big")
    adv_key_hex   = adv_key_bytes.hex()
    adv_key_b64   = base64.b64encode(adv_key_bytes).decode()

    # Full compressed public key (29 bytes with 0x02/0x03 prefix) for reference
    pub_bytes = private_key.public_key().public_bytes(
        serialization.Encoding.X962,
        serialization.PublicFormat.CompressedPoint,
    )
    pub_b64 = base64.b64encode(pub_bytes).decode()

    # Key ID = SHA256 of the 28-byte X coordinate, base64 encoded
    # This is what the findmy library uses to query Apple's API
    key_id = base64.b64encode(hashlib.sha256(adv_key_bytes).digest()).decode()

    return {
        "name":        name,
        "private_key": priv_b64,
        "public_key":  pub_b64,
        "adv_key_b64": adv_key_b64,
        "adv_key_hex": adv_key_hex,  # 28 bytes, X coordinate only
        "key_id":      key_id,
    }


if __name__ == "__main__":
    name = input("Name for this tracker (e.g. 'feather-1'): ").strip() or "feather-1"
    keypair = generate_keypair(name)

    out_file = os.environ.get("KEYS_FILE", "poller/keys.json")
    with open(out_file, "w") as f:
        json.dump([keypair], f, indent=2)

    print(f"\nKeys saved to {out_file}")
    print(f"\n  Advertisement key (hex): {keypair['adv_key_hex']}")
    print(f"  Advertisement key (b64): {keypair['adv_key_b64']}")
    print(f"\n  Keep keys.json safe — it cannot be recovered if lost.")
