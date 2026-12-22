# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Ed25519 completion fixture for the synthetic 1TR to Fedora bridge.

The harness independently retains a public key and a live State. The signer
and observer use their own copies of the manifest bytes, mirrored GPT bytes
and relocated root digest, after checking every region and both guards.
A signature authenticates those inputs. The caller checks their provenance.
Nothing here enrolls a key, persists state, handles a device or authorizes I/O.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import site
import sys

_paths = sys.path[:]
try:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import fedora_finish as finish

    # Fedora's isolated -ISB runner skips site initialization. Include the
    # distribution package directories only, without processing .pth files.
    sys.path.extend(site.getsitepackages(["/usr"]))
    from cryptography.exceptions import InvalidSignature
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
finally:
    sys.path[:] = _paths


_DOMAIN = b"Aurora-1TR-test-only/ed25519/v1\0"


def _require(valid, message):
    if not valid:
        raise ValueError(message)


def _sha(data):
    return hashlib.sha256(data).hexdigest()


def _fields(plan):
    _require(type(plan) is finish.RootPlan, "expected a frozen root plan")
    return dict(kind=finish.KIND, phase=finish.PHASE, operation=plan.operation,
                plan_sha256=plan.digest(), manifest_sha256=plan.manifest_sha256)


def _message(plan, pin, challenge, inventory, tables, payload):
    fields = _fields(plan)
    _require(type(challenge) is bytes and len(challenge) == 32, "invalid challenge")
    _require(type(inventory) is bytes and inventory and _sha(inventory) == plan.manifest_sha256,
             "manifest mismatch")
    _require(type(tables) is bytes and len(tables) == 3 * plan.sector + 2 * 16384,
             "expected both GPT copies and protective MBR")
    _require(type(payload) is str and re.fullmatch("[0-9a-f]{64}", payload), "invalid root digest")
    fields.update(challenge=challenge.hex(), signer_sha256=_sha(pin),
                  tables_sha256=_sha(tables), root_sha256=payload)
    return _DOMAIN + json.dumps(fields, sort_keys=True, separators=(",", ":")).encode("ascii")


class Signer:
    """One disposable test signer. Only its public key leaves the fixture."""

    def __init__(self):
        self._key = Ed25519PrivateKey.generate()

    @property
    def pin(self):
        return self._key.public_key().public_bytes_raw()

    def sign(self, plan, challenge, inventory, tables, payload):
        message = _message(plan, self.pin, challenge, inventory, tables, payload)
        return message + self._key.sign(message)


def receipt(plan, seal):
    """Untrusted receipt. A matching digest alone never suffices."""
    _require(type(seal) is bytes and seal, "missing seal")
    return dict(_fields(plan), seal_sha256=_sha(seal))


class State:
    """Independent, in-memory verifier. Its lifetime is one test run.

    Each operation gets one challenge. Repeated observations may advance the
    same signed completion until release or revocation. Reconstructing this
    object loses the challenge, so a previous seal cannot restore authority.
    """

    def __init__(self, pin):
        _require(type(pin) is bytes and len(pin) == 32, "missing pinned test key")
        self._pin = pin
        self._public = Ed25519PublicKey.from_public_bytes(pin)
        self._issued = set()
        self._challenge = None
        self._progress = 0

    def begin(self, plan):
        _require(type(plan) is finish.RootPlan and self._challenge is None
                 and plan.operation not in self._issued, "busy or reused operation")
        self._issued.add(plan.operation)
        self._plan = plan.digest()
        self._challenge = os.urandom(32)
        self._accepted = None
        self._progress = 0
        return self._challenge

    def revoke(self):
        _require(self._challenge is not None, "no active operation")
        self._challenge = None

    def release(self):
        _require(self._progress == 3, "handoff incomplete")
        self.revoke()

    def next_step(self, plan, receipt, host, seal, inventory, tables, payload, *, authorized=False):
        """Validate anew on every step. Never expose a reusable proof."""
        _require(self._challenge is not None and type(plan) is finish.RootPlan
                 and plan.digest() == self._plan, "inactive or stale completion")
        body = _message(plan, self._pin, self._challenge, inventory, tables, payload)
        # Rebuild every byte from independent inputs. Never accept a key,
        # challenge, hash or phase parsed out of a supplied envelope.
        _require(type(seal) is bytes and len(seal) == len(body) + 64 and seal[:-64] == body,
                 "completion inputs changed")
        try:
            self._public.verify(seal[-64:], body)
        except InvalidSignature as exc:
            raise ValueError("invalid completion signature") from exc
        digest = _sha(seal)
        _require(self._accepted in (None, digest), "completion already pinned")
        proof = finish.VerifiedCompletion(plan.operation, self._plan, plan.manifest_sha256, digest)
        action = finish.next_step(plan, receipt, host, verified=proof, authorized=authorized)
        # An observation can regress even when authorization is withheld.
        # Check that before offering to request it again.
        observed = finish._observe(plan, host) if action == "request-authorization" else action
        stage = {"resize-mapping": 1, "resize-filesystem": 2, "complete": 3}[observed]
        _require(stage >= self._progress, "stale handoff observation")
        self._progress = stage
        self._accepted = digest
        return action
