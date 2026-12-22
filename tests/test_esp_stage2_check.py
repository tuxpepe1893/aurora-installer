# SPDX-License-Identifier: MIT
"""Tests for read-only ESP and payload-archive Stage 2 / U-Boot verification."""

import contextlib
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import struct
import sys
import tempfile
import unittest
import zipfile
import zlib

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools/upgrade"))
import aurora_esp_check as esp_check


def make_fdt(compatibles: list[str]) -> bytes:
    """Build a minimal valid FDT blob with a root compatible property."""
    strings = b"compatible\x00"
    prop_value = b"\x00".join(c.encode("ascii") for c in compatibles) + b"\x00"

    def pad4(buf: bytes) -> bytes:
        rem = len(buf) % 4
        return buf if rem == 0 else buf + b"\x00" * (4 - rem)

    struct_block = b"".join([
        struct.pack(">I", esp_check.FDT_BEGIN_NODE),
        pad4(b"\x00"),  # root node name ""
        struct.pack(">III", esp_check.FDT_PROP, len(prop_value), 0),
        pad4(prop_value),
        struct.pack(">I", esp_check.FDT_END_NODE),
        struct.pack(">I", esp_check.FDT_END),
    ])
    header_size = 40
    mem_rsv = b"\x00" * 16
    off_rsv = header_size
    off_struct = off_rsv + len(mem_rsv)
    off_strings = off_struct + len(struct_block)
    total = off_strings + len(strings)
    header = struct.pack(
        ">10I",
        0xD00DFEED,
        total,
        off_struct,
        off_strings,
        off_rsv,
        17,
        16,
        0,
        len(strings),
        len(struct_block),
    )
    return header + mem_rsv + struct_block + strings


def make_aura(version: str = "v1.0.0b23") -> bytes:
    return b"AURASTAGE2" + b"\x00" * 32 + b"##aura_ver##" + version.encode("ascii") + b"\x00" * 64


def make_uboot(commit: str, ts: str = "20261218010203", date: str = "Dec 18 2026 - 01:02:03") -> bytes:
    banner = f"U-Boot 2026.07-aurora-src.{ts}-g{commit} ({date} +0000)\x00".encode("ascii")
    return b"UBOOTBIN" + b"\x00" * 32 + banner + b"\x00" * 64


def make_stage2(
    *,
    aura: bytes | None = None,
    boards: list[list[str]] | None = None,
    uboot: bytes | None = None,
    signed: bool = False,
) -> bytes:
    aura_bytes = aura if aura is not None else make_aura()
    dtb_list = boards if boards is not None else [["apple,j713", "apple,t8132", "apple,arm-platform"]]
    uboot_bytes = uboot if uboot is not None else make_uboot("2b7cca5bb0c8")
    dtbs = b"".join(make_fdt(c) for c in dtb_list)
    gz_uboot = gzip.compress(uboot_bytes, mtime=0)
    body = aura_bytes + dtbs + gz_uboot
    if not signed:
        return body
    offset = len(body)
    trailer = b"aura_sig" + b"\x55" * 64 + struct.pack("<Q", offset) + b"AURSIGT1"
    return body + trailer


class Stage2ParsingTests(unittest.TestCase):
    def test_parses_composed_stage2_with_and_without_sig_trailer(self):
        aura = make_aura("v1.0.0b23")
        uboot = make_uboot("2b7cca5bb0c8")
        plain = make_stage2(aura=aura, uboot=uboot, signed=False)
        signed = make_stage2(aura=aura, uboot=uboot, signed=True)

        s_plain = esp_check.inspect_stage2_bytes(plain, source="plain.bin")
        s_signed = esp_check.inspect_stage2_bytes(signed, source="signed.bin")

        self.assertFalse(s_plain.has_signature_trailer)
        self.assertTrue(s_signed.has_signature_trailer)
        self.assertEqual(s_plain.loaded_sha256, s_signed.loaded_sha256)
        self.assertNotEqual(s_plain.file_sha256, s_signed.file_sha256)
        self.assertEqual(s_signed.aura_version, "v1.0.0b23")
        self.assertEqual(s_signed.uboot_commit, "2b7cca5bb0c8")
        self.assertEqual(s_signed.uboot_source_timestamp, "20261218010203")
        self.assertEqual(s_signed.dtb_count, 1)
        self.assertIn("apple,j713", s_signed.board_compatibles)

        # Plain git U-Boot banner without -aurora-src.<timestamp>
        plain_git_uboot = b"UBOOT\x00U-Boot 2026.07-g2b7cca5bb0c8 (Dec 17 2026 - 20:32:51 +0000)\x00"
        s_git = esp_check.inspect_stage2_bytes(make_stage2(uboot=plain_git_uboot), source="ci.bin")
        self.assertEqual(s_git.uboot_commit, "2b7cca5bb0c8")
        self.assertIsNone(s_git.uboot_source_timestamp)

    def test_rejects_corrupt_or_incomplete_stage2(self):
        with self.assertRaises(esp_check.VerificationError):
            esp_check.inspect_stage2_bytes(b"", source="empty.bin")
        with self.assertRaises(esp_check.VerificationError):
            esp_check.inspect_stage2_bytes(make_aura(), source="no-dtb.bin")
        truncated = make_stage2()[:-12]
        with self.assertRaises(esp_check.VerificationError):
            esp_check.inspect_stage2_bytes(truncated, source="truncated-gz.bin")


def seeded_uboot(variables: bytes = b"fixture owner variables") -> bytes:
    seed = struct.pack("<QQII", 0, 0x0161566966456255, 24 + len(variables), zlib.crc32(variables))
    region = (seed + variables).ljust(16384 - 32, b"\0")
    return make_uboot("2b7cca5bb0c8") + region + b"AURORA-UEFI-SEED" + struct.pack("<IIQ", 16384, 1, 0)


class OwnerVerificationTests(unittest.TestCase):
    def test_enforcing_image_is_never_approved_by_version_or_banner_alone(self):
        candidate = make_stage2(aura=make_aura() + esp_check.ENFORCED_STAGE2)
        with self.assertRaisesRegex(esp_check.VerificationError, "owner-public-key"):
            esp_check.inspect_stage2_bytes(candidate)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "boot.bin"
            path.write_bytes(make_stage2())
            for args in (["--owner-public-key", "owner.pub"], ["--min-secver", "2"]):
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(esp_check.main(["file", str(path)] + args), 1)

    def test_unseeded_uboot_and_missing_verifier_refuse(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            public, template, uboot = root / "owner.pub", root / "aura.bin", root / "u-boot.bin"
            public.write_bytes(bytes(32))
            template.write_bytes(make_aura() + esp_check.ENFORCED_STAGE2)
            for data in (make_uboot("2b7cca5bb0c8"), seeded_uboot(b""), seeded_uboot() * 2):
                uboot.write_bytes(data)
                with self.assertRaisesRegex(esp_check.VerificationError, "seed"):
                    esp_check.OwnerVerification.load(root, public, template, uboot, 1)
            uboot.write_bytes(seeded_uboot())
            with self.assertRaisesRegex(esp_check.VerificationError, "trusted Aura"):
                esp_check.OwnerVerification.load(root, public, template, uboot, 1)
            (root / "tools").mkdir()
            (root / "tools/secboot_sign.py").write_text("# no payload API\n")
            override = root / "tools/owner_secboot_sign.py"
            override.symlink_to("secboot_sign.py")
            with self.assertRaisesRegex(esp_check.VerificationError, "trusted Aura"):
                esp_check.OwnerVerification.load(root, public, template, uboot, 1)
            override.unlink()
            with self.assertRaisesRegex(esp_check.VerificationError, "lacks enforcing"):
                esp_check.OwnerVerification.load(root, public, template, uboot, 1)

    @unittest.skipUnless(os.environ.get("AURORA_TEST_AURA_DIR"), "needs a trusted Aura checkout")
    def test_real_owner_signer_interoperability(self):
        aura_dir = Path(os.environ["AURORA_TEST_AURA_DIR"])
        tool = runpy.run_path(str(aura_dir / "tools/secboot_sign.py"))
        # Ephemeral fixture seed. No installed signing credentials are read.
        seed = os.urandom(32)
        public = tool["pubkey"](seed)
        template = bytearray(0x4000)
        template[:len(make_aura())] = make_aura()
        template[0x808:0x810] = b"AURALOAD"
        struct.pack_into("<IIQ", template, 0x810, 1, 1, len(template))
        policy = tool["ENFORCED_STAGE2"] + public + struct.pack("<I", 2)
        template[0x1000:0x1000 + len(policy)] = policy
        template[-8:] = b"STACKBOT"
        head = bytes(template)
        uboot = seeded_uboot()
        plain = make_stage2(aura=head, uboot=uboot)

        def outer(body, version=3):
            rec, _ = tool["make_record"](seed, body, version, tool["FORM_IMAGE"])
            return body + rec + struct.pack("<Q", len(body)) + tool["FOOTER"]

        inner = tool["sign_enforced_payloads"](plain, seed, 3)
        signed = outer(inner)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pub, aura, boot = root / "owner.pub", root / "aura.bin", root / "u-boot.bin"
            pub.write_bytes(public)
            aura.write_bytes(head)
            boot.write_bytes(uboot)
            owner = esp_check.OwnerVerification.load(aura_dir, pub, aura, boot, 2)
            parsed = esp_check.inspect_stage2_bytes(signed, owner=owner)
            self.assertEqual(parsed.owner_security_version, 3)
            self.assertEqual(parsed.aura_sha256, hashlib.sha256(head).hexdigest())
            self.assertEqual(parsed.loaded_sha256, hashlib.sha256(inner).hexdigest())
            self.assertEqual(parsed.uboot_sha256, hashlib.sha256(uboot).hexdigest())

            # Check both layers independently, including a valid outer record
            # wrapped around missing, changed or differently versioned payloads.
            damaged = bytearray(inner)
            damaged[len(head) + 52] ^= 1
            for data in (plain, inner, outer(plain), outer(bytes(damaged)), outer(inner, 4),
                         signed[:-8], make_stage2(signed=True)):
                with self.assertRaises(esp_check.VerificationError):
                    esp_check.inspect_stage2_bytes(data, owner=owner)
            for path, replacement in ((pub, bytes(32)), (aura, head.replace(b"STAGE2", b"STAGE3")),
                                      (boot, seeded_uboot(b"other fixture variables"))):
                original = path.read_bytes()
                path.write_bytes(replacement)
                other = esp_check.OwnerVerification.load(aura_dir, pub, aura, boot, 2)
                with self.assertRaises(esp_check.VerificationError):
                    esp_check.inspect_stage2_bytes(signed, owner=other)
                path.write_bytes(original)
            newer = esp_check.OwnerVerification.load(aura_dir, pub, aura, boot, 4)
            with self.assertRaises(esp_check.VerificationError):
                esp_check.inspect_stage2_bytes(signed, owner=newer)

            (root / "m1n1").mkdir()
            (root / "m1n1/boot.bin").write_bytes(signed)
            trial = root / "m1n1/boot.bin.next"
            args = ["esp", "--esp", str(root), "--board", "j713", "--json",
                    "--owner-public-key", str(pub), "--installed-aura", str(aura),
                    "--installed-uboot", str(boot), "--aura-dir", str(aura_dir),
                    "--chosen-dir", str(root / "chosen"), "--min-secver", "2"]
            older = outer(tool["sign_enforced_payloads"](plain, seed, 2), 2)
            for data, want in ((signed, 0), (older, 1), (plain, 1)):
                trial.write_bytes(data)
                with contextlib.redirect_stdout(io.StringIO()) as out:
                    self.assertEqual(esp_check.main(args), want, out.getvalue())
            archive = root / "payload.zip"
            for data, expected in ((signed, True), (inner, False)):
                with zipfile.ZipFile(archive, "w") as z:
                    z.writestr("esp/m1n1/boot-j713.bin", signed)
                    z.writestr("esp/m1n1/boot-ctxr-j713.bin", data)
                report = esp_check.verify_payload_zip([archive], board="j713", owner=owner)
                self.assertEqual(report["ok"], expected, report["errors"])


class EspVerificationTests(unittest.TestCase):
    def _setup_tree(self, tmp: Path):
        esp = tmp / "esp"
        (esp / "m1n1").mkdir(parents=True)
        chosen = tmp / "chosen"
        chosen.mkdir()
        compat = tmp / "compatible"
        compat.write_bytes(b"apple,j713\x00apple,t8132\x00")
        pkg = tmp / "usr-lib-aurora-boot"
        pkg.mkdir()
        return esp, chosen, compat, pkg

    def test_catches_silent_postinst_stale_esp_uboot(self):
        """Simulates Debian postinst exiting 0 while keeping stale 1a09488a on ESP."""
        with tempfile.TemporaryDirectory() as d:
            esp, chosen, compat, pkg = self._setup_tree(Path(d))
            aura = make_aura("v1.0.0b21.3")
            old_uboot = make_uboot("1a09488a581d", ts="20261215133403", date="Dec 15 2026 - 13:34:03")
            new_uboot = make_uboot("2b7cca5bb0c8")

            stale_img = make_stage2(aura=aura, uboot=old_uboot)
            (esp / "m1n1/boot.bin").write_bytes(stale_img)
            (esp / "m1n1/boot-ctxr.bin").write_bytes(stale_img)
            (chosen / "aurora,stage2-path").write_bytes(b"m1n1/boot-ctxr.bin\x00")

            inst_uboot = pkg / "u-boot-nodtb.bin"
            inst_aura = pkg / "aura.bin"
            inst_uboot.write_bytes(new_uboot)
            inst_aura.write_bytes(aura)

            report = esp_check.verify_esp(
                esp,
                installed_uboot=inst_uboot,
                installed_aura=inst_aura,
                chosen_dir=chosen,
                compatible_path=compat,
            )
            self.assertFalse(report["ok"])
            self.assertEqual(len(report["images"]), 2)
            self.assertTrue(any("does not match installed" in e and "boot-ctxr.bin" in e for e in report["errors"]))
            self.assertTrue(any("does not match installed" in e and "boot.bin" in e for e in report["errors"]))
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                rc = esp_check.main([
                    "esp",
                    "--esp", str(esp),
                    "--installed-uboot", str(inst_uboot),
                    "--installed-aura", str(inst_aura),
                    "--chosen-dir", str(chosen),
                    "--compatible-path", str(compat),
                ])
            self.assertEqual(rc, 1)

    def test_catches_half_updated_ctxr_esp(self):
        """Updating boot.bin while leaving boot-ctxr.bin stale must fail closed."""
        with tempfile.TemporaryDirectory() as d:
            esp, chosen, compat, pkg = self._setup_tree(Path(d))
            aura = make_aura("v1.0.0b23")
            old_uboot = make_uboot("1a09488a581d", ts="20261215133403", date="Dec 15 2026 - 13:34:03")
            new_uboot = make_uboot("2b7cca5bb0c8")

            (esp / "m1n1/boot.bin").write_bytes(make_stage2(aura=aura, uboot=new_uboot))
            (esp / "m1n1/boot-ctxr.bin").write_bytes(make_stage2(aura=aura, uboot=old_uboot))
            (chosen / "aurora,stage2-path").write_bytes(b"m1n1/boot-ctxr.bin\x00")

            inst_uboot = pkg / "u-boot-nodtb.bin"
            inst_aura = pkg / "aura.bin"
            inst_uboot.write_bytes(new_uboot)
            inst_aura.write_bytes(aura)

            report = esp_check.verify_esp(
                esp,
                installed_uboot=inst_uboot,
                installed_aura=inst_aura,
                chosen_dir=chosen,
                compatible_path=compat,
            )
            self.assertFalse(report["ok"])
            by_rel = {img["relative_path"]: img for img in report["images"]}
            self.assertTrue(by_rel["m1n1/boot-ctxr.bin"]["is_active"])
            self.assertEqual(by_rel["m1n1/boot.bin"]["errors"], [])
            self.assertTrue(by_rel["m1n1/boot-ctxr.bin"]["errors"])

    def test_passes_when_both_esp_targets_match_installed_and_board(self):
        with tempfile.TemporaryDirectory() as d:
            esp, chosen, compat, pkg = self._setup_tree(Path(d))
            aura = make_aura("v1.0.0b23")
            uboot = make_uboot("2b7cca5bb0c8")
            img = make_stage2(aura=aura, uboot=uboot, signed=True)
            (esp / "m1n1/boot.bin").write_bytes(img)
            (esp / "m1n1/boot-ctxr.bin").write_bytes(img)
            (esp / "m1n1/boot-ctxr.bin.next").write_bytes(img)
            (chosen / "aurora,stage2-path").write_bytes(b"m1n1/boot-ctxr.bin\x00")

            inst_uboot = pkg / "u-boot-nodtb.bin"
            inst_aura = pkg / "aura.bin"
            inst_uboot.write_bytes(uboot)
            inst_aura.write_bytes(aura)

            report = esp_check.verify_esp(
                esp,
                installed_uboot=inst_uboot,
                installed_aura=inst_aura,
                expected_uboot_commit="2b7cca5b",
                forbid_uboot_commits=("1a09488a",),
                chosen_dir=chosen,
                compatible_path=compat,
            )
            self.assertTrue(report["ok"], report["errors"])
            self.assertEqual(len(report["images"]), 2)
            self.assertEqual(len(report["pending_trials"]), 1)

    def test_rejects_missing_board_dtb_missing_active_symlink_and_aura_mismatch(self):
        with tempfile.TemporaryDirectory() as d:
            esp, chosen, compat, pkg = self._setup_tree(Path(d))
            aura_old = make_aura("v1.0.0b21.3")
            aura_new = make_aura("v1.0.0b23")
            uboot = make_uboot("2b7cca5bb0c8")
            wrong_board_img = make_stage2(
                aura=aura_old,
                boards=[["apple,j616s", "apple,t6040", "apple,arm-platform"]],
                uboot=uboot,
            )
            (esp / "m1n1/boot.bin").write_bytes(wrong_board_img)
            (chosen / "aurora,stage2-path").write_bytes(b"m1n1/boot-ctxr.bin\x00")

            inst_uboot = pkg / "u-boot-nodtb.bin"
            inst_aura = pkg / "aura.bin"
            inst_uboot.write_bytes(uboot)
            inst_aura.write_bytes(aura_new)

            report = esp_check.verify_esp(
                esp,
                installed_uboot=inst_uboot,
                installed_aura=inst_aura,
                chosen_dir=chosen,
                compatible_path=compat,
            )
            self.assertFalse(report["ok"])
            joined = "\n".join(report["errors"])
            self.assertIn("active Stage 2 path from device tree is missing", joined)
            self.assertIn("missing board DTB compatible 'apple,j713'", joined)
            self.assertIn("ESP Aura Stage 2", joined)

            # Symlink refusal
            (esp / "m1n1/boot-ctxr.bin").symlink_to(esp / "m1n1/boot.bin")
            sym_report = esp_check.verify_esp(
                esp,
                installed_uboot=inst_uboot,
                installed_aura=inst_aura,
                chosen_dir=chosen,
                compatible_path=compat,
            )
            self.assertTrue(any("refusing symlink" in e for e in sym_report["errors"]))


class PayloadZipVerificationTests(unittest.TestCase):
    def test_multipart_zip_checks_both_boot_and_ctxr_members(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            good_img = make_stage2(uboot=make_uboot("2b7cca5bb0c8"))
            stale_img = make_stage2(uboot=make_uboot("1a09488a581d", ts="20261215133403", date="Dec 15 2026 - 13:34:03"))

            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
                zf.writestr("esp/m1n1/boot-j713.bin", good_img)
                zf.writestr("esp/m1n1/boot-ctxr-j713.bin", good_img)
            raw_zip = buf.getvalue()
            mid = len(raw_zip) // 2
            p0 = tmp / "payload.zip.part00"
            p1 = tmp / "payload.zip.part01"
            p0.write_bytes(raw_zip[:mid])
            p1.write_bytes(raw_zip[mid:])

            ok_report = esp_check.verify_payload_zip(
                [p0, p1],
                board="j713",
                expected_uboot_commit="2b7cca5b",
                expected_uboot_sha256=esp_check.inspect_stage2_bytes(good_img).uboot_sha256,
                forbid_uboot_commits=("1a09488a",),
            )
            self.assertTrue(ok_report["ok"], ok_report["errors"])
            self.assertEqual(len(ok_report["members"]), 2)

            wrong_sha_report = esp_check.verify_payload_zip(
                [p0, p1],
                board="j713",
                expected_uboot_sha256="0" * 64,
            )
            self.assertFalse(wrong_sha_report["ok"])
            self.assertTrue(any("expected decompressed U-Boot SHA-256" in e for e in wrong_sha_report["errors"]))

            # Stale CTXR member must fail closed even if boot-j713.bin is new.
            bad_zip = tmp / "bad.zip"
            with zipfile.ZipFile(bad_zip, "w", zipfile.ZIP_DEFLATED) as zf:
                zf.writestr("esp/m1n1/boot-j713.bin", good_img)
                zf.writestr("esp/m1n1/boot-ctxr-j713.bin", stale_img)

            bad_report = esp_check.verify_payload_zip(
                [bad_zip],
                board="j713",
                expected_uboot_commit="2b7cca5b",
                forbid_uboot_commits=("1a09488a",),
            )
            self.assertFalse(bad_report["ok"])
            self.assertTrue(any("boot-ctxr-j713.bin" in e for e in bad_report["errors"]))

            # CLI JSON mode
            buf_out = io.StringIO()
            orig_stdout = sys.stdout
            try:
                sys.stdout = buf_out
                rc = esp_check.main([
                    "zip", str(p0), str(p1),
                    "--board", "j713",
                    "--expected-uboot-commit", "2b7cca5b",
                    "--json",
                ])
            finally:
                sys.stdout = orig_stdout
            self.assertEqual(rc, 0)
            parsed = json.loads(buf_out.getvalue())
            self.assertTrue(parsed["ok"])


if __name__ == "__main__":
    unittest.main()
