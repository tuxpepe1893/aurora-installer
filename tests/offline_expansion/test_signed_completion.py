# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Exercise signed completion custody entirely in memory."""
from dataclasses import replace
import hashlib
import json
from pathlib import Path
import sys
import unittest
import uuid

_paths = sys.path[:]
try:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import fedora_finish as finish
    import signed_completion as signed
finally:
    sys.path[:] = _paths


def sha(data):
    return hashlib.sha256(data).hexdigest()


MIB = 1 << 20


class SignedCompletion(unittest.TestCase):
    def setUp(self):
        self.inventory = b"closed synthetic manifest"
        self.tables = bytes(3 * 4096 + 2 * 16384)
        self.payload = sha(b"synthetic relocated root")
        self.plan = p = finish.RootPlan(
            operation=str(uuid.UUID(int=1)), disk_uuid=str(uuid.UUID(int=2)),
            esp_uuid=str(uuid.UUID(int=3)), root_uuid=str(uuid.UUID(int=4)),
            luks_uuid=str(uuid.UUID(int=5)), btrfs_uuid=str(uuid.UUID(int=6)),
            binding_sha256=sha(b"binding"), manifest_sha256=sha(self.inventory),
            header_sha256=sha(b"header"), sector=4096, disk_length=512 * MIB,
            source=193 * MIB, destination=97 * MIB, length=220 * MIB,
            expanded_length=316 * MIB, offset=16 * MIB)
        old, new = p.length - p.offset, p.expanded_length - p.offset
        dm = finish.Mapping((253, 41), (259, 6), p.offset, old)
        self.host = finish.HostEvidence(
            disk_uuid=p.disk_uuid, esp_uuid=p.esp_uuid, root_uuid=p.root_uuid,
            luks_uuid=p.luks_uuid, btrfs_uuid=p.btrfs_uuid, header_sha256=p.header_sha256,
            sector=p.sector, disk_length=p.disk_length, start=p.destination,
            length=p.expanded_length, kernel_start=p.destination, kernel_length=p.expanded_length,
            partition=dm.backing, mappings=(dm,), filesystem_devices=(dm.device,),
            filesystem_length=old, legacy_markers=(), table_state="expanded",
            root_format="crypto_LUKS", filesystem="btrfs")
        self.mapped = replace(self.host, mappings=(replace(dm, length=new),))
        self.grown = replace(self.mapped, filesystem_length=new)
        self.signer = signed.Signer()
        self.pin = self.signer.pin
        self.state = signed.State(self.pin)
        self.challenge = self.state.begin(p)
        self.seal = self.signer.sign(p, self.challenge, self.inventory, self.tables, self.payload)
        self.receipt = signed.receipt(p, self.seal)

    def step(self, **changes):
        args = dict(plan=self.plan, receipt=self.receipt, host=self.host, seal=self.seal,
                    inventory=self.inventory, tables=self.tables, payload=self.payload,
                    authorized=True)
        return self.state.next_step(**(args | changes))

    def test_envelope_and_independent_signature(self):
        body, signature = self.seal[:-64], self.seal[-64:]
        signed.Ed25519PublicKey.from_public_bytes(self.pin).verify(signature, body)
        domain, raw = body.split(b"\0", 1)
        self.assertEqual(domain, b"Aurora-1TR-test-only/ed25519/v1")
        self.assertEqual(json.loads(raw), dict(
            kind=finish.KIND, phase=finish.PHASE, operation=self.plan.operation,
            challenge=self.challenge.hex(), signer_sha256=sha(self.pin),
            plan_sha256=self.plan.digest(), manifest_sha256=sha(self.inventory),
            tables_sha256=sha(self.tables), root_sha256=self.payload))
        self.assertEqual(self.receipt["seal_sha256"], sha(self.seal))

    def test_authorization_progress_and_release(self):
        self.assertEqual(finish.next_step(self.plan, self.receipt, self.host, authorized=True),
                         "verify")
        self.assertEqual(self.step(authorized=False), "request-authorization")
        self.assertEqual(self.step(), "resize-mapping")
        with self.assertRaises(ValueError):
            self.state.release()
        self.assertEqual(self.step(host=self.mapped), "resize-filesystem")
        with self.assertRaises(ValueError):
            self.step()
        self.assertEqual(self.step(host=self.grown), "complete")
        self.assertEqual(self.step(host=self.grown, authorized=False), "complete")
        self.state.release()
        with self.assertRaises(ValueError):
            self.step(host=self.grown)
        with self.assertRaises(ValueError):
            self.state.begin(self.plan)

    def test_revocation_and_operation_reuse(self):
        with self.assertRaises(ValueError):
            self.state.begin(replace(self.plan, operation=str(uuid.UUID(int=7))))
        self.assertEqual(self.step(), "resize-mapping")
        self.state.revoke()
        with self.assertRaises(ValueError):
            self.step()
        with self.assertRaises(ValueError):
            self.state.begin(self.plan)
        other = replace(self.plan, operation=str(uuid.UUID(int=7)))
        nonce = self.state.begin(other)
        with self.assertRaises(ValueError):
            self.step()
        seal = self.signer.sign(other, nonce, self.inventory, self.tables, self.payload)
        self.assertEqual(self.step(plan=other, seal=seal, receipt=signed.receipt(other, seal)),
                         "resize-mapping")

    def test_missing_or_recreated_state(self):
        other = signed.State(self.pin)
        with self.assertRaises(ValueError):
            other.release()
        with self.assertRaises(ValueError):
            other.next_step(self.plan, self.receipt, self.host, self.seal, self.inventory,
                            self.tables, self.payload, authorized=True)
        other.begin(self.plan)
        with self.assertRaises(ValueError):
            other.next_step(self.plan, self.receipt, self.host, self.seal, self.inventory,
                            self.tables, self.payload, authorized=True)

    def test_regression_while_waiting_for_authorization(self):
        self.assertEqual(self.step(host=self.mapped, authorized=False), "request-authorization")
        for allowed in (False, True):
            with self.assertRaisesRegex(ValueError, "stale handoff observation"):
                self.step(authorized=allowed)
        self.assertEqual(self.step(host=self.mapped), "resize-filesystem")
        self.assertEqual(self.step(host=self.grown), "complete")
        with self.assertRaisesRegex(ValueError, "stale handoff observation"):
            self.step(host=self.mapped, authorized=False)

    def test_wrong_pin_or_untrusted_signer(self):
        for bad in (None, b"", self.pin[:-1], bytearray(self.pin)):
            with self.assertRaises(ValueError):
                signed.State(bad)
        other = signed.Signer()
        seal = other.sign(self.plan, self.challenge, self.inventory, self.tables, self.payload)
        with self.assertRaises(ValueError):
            self.step(seal=seal, receipt=signed.receipt(self.plan, seal))
        self.assertEqual(self.step(), "resize-mapping")

    def test_forged_or_damaged_seal_even_with_recomputed_receipt(self):
        damaged = self.seal[:-1] + bytes([self.seal[-1] ^ 1])
        with self.assertRaisesRegex(ValueError, "invalid completion signature"):
            self.step(seal=damaged, receipt=signed.receipt(self.plan, damaged))
        for bad in (self.seal[:-1], self.seal + b"\0", b"!" + self.seal[1:],
                    self.seal[:-64] + bytes(64), self.seal[::-1]):
            with self.assertRaises(ValueError):
                self.step(seal=bad, receipt=signed.receipt(self.plan, bad))
        self.assertEqual(self.step(), "resize-mapping")

    def test_frozen_plan_and_receipt(self):
        for values in (dict(binding_sha256=sha(b"new")), dict(header_sha256=sha(b"new")),
                       dict(root_uuid=str(uuid.UUID(int=8))), dict(offset=8 * MIB),
                       dict(source=192 * MIB, length=221 * MIB)):
            modified = replace(self.plan, **values)
            seal = self.signer.sign(modified, self.challenge, self.inventory,
                                    self.tables, self.payload)
            with self.assertRaises(ValueError):
                self.step(plan=modified, receipt=signed.receipt(modified, seal), seal=seal)
        for values in (dict(kind="other"), dict(phase="revoked"), dict(seal_sha256=sha(b"old")),
                       dict(manifest_sha256=sha(b"old")), dict(pin=self.pin.hex())):
            with self.assertRaises(ValueError):
                self.step(receipt=self.receipt | values)
        with self.assertRaises(ValueError):
            self.step(host=replace(self.host, table_state="prefix"))
        with self.assertRaises(ValueError):
            self.step(authorized=1)

    def test_exact_manifest_tables_and_payload(self):
        for offset in (1, 4096, len(self.tables) - 1):
            changed = self.tables[:offset] + b"!" + self.tables[offset + 1:]
            with self.assertRaises(ValueError):
                self.step(tables=changed)
        for changes in (dict(inventory=self.inventory + b"!"), dict(tables=self.tables[:-1]),
                        dict(payload=sha(b"different")), dict(payload=self.payload.upper()),
                        dict(seal=bytearray(self.seal)), dict(inventory=bytearray(self.inventory))):
            with self.assertRaises(ValueError):
                self.step(**changes)
        with self.assertRaises(ValueError):
            self.signer.sign(self.plan, self.challenge, b"different", self.tables, self.payload)

    def test_no_replacement_after_acceptance(self):
        self.assertEqual(self.step(authorized=False), "request-authorization")
        other = sha(b"other root")
        seal = self.signer.sign(self.plan, self.challenge, self.inventory, self.tables, other)
        with self.assertRaises(ValueError):
            self.step(seal=seal, receipt=signed.receipt(self.plan, seal), payload=other)
        self.assertEqual(self.step(), "resize-mapping")


if __name__ == "__main__":
    unittest.main()
