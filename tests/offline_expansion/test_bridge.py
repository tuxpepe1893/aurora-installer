# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Cross-check the Swift relocation simulation against independent Python fixtures.

Run unprivileged on Fedora with AURORA_1TR_FIXTURE pointing at the compiled
RelocationImageFixture. The input represents the time AFTER hypothetical
macOS removal. Two anonymous RAM files are the only relocation targets.

The disposable LUKS2 header, its test input and the Ed25519 signatures are
real. Payload patterns, filesystem UUID, key custody and system observations
are synthetic. There is no mapping, mount, host key enrollment, partition
command, actual 1TR or host boot in this test.
"""
from dataclasses import replace
import fcntl
import hashlib
import os
from pathlib import Path
import stat
import struct
import subprocess
import sys
import unittest
import uuid

_paths = sys.path[:]
try:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import fedora_finish as finish
    import signed_completion as signed
    import test_layout
finally:
    sys.path[:] = _paths


PROGRAM = os.environ.get("AURORA_1TR_FIXTURE")
OPERATION = "984d64bb-9c53-4ba1-8196-1c60c6c2fd2a"
MIB = 1 << 20
SIZE = 512 * MIB
SS = 4096
BACKUP = SIZE - 16384 - SS
PIECE = 8 * MIB
REGIONS = tuple((first * MIB, (first - 96) * MIB, (end - first) * MIB)
                for _, first, end in (test_layout.ROLES[i] for i in (3, 4, 5, 6)))
SOURCE, DESTINATION, LENGTH = REGIONS[-1]
EXPANDED = LENGTH + SOURCE - DESTINATION


# Runs only inside the private namespace. No host mounts, device mappings,
# host credentials, keyrings or host configuration are provided.
_HEADER_HELPER = r"""
import json
import os
import stat
import subprocess
import sys
import tempfile
import uuid

def check(value):
    if not value:
        raise SystemExit(2)

check(os.getuid() == os.geteuid() != 0 and os.getcwd() == "/tmp")
check(not os.listdir("/etc") and not os.listdir("/sys"))
check(not os.path.exists("/dev/loop-control") and not os.path.exists("/dev/mapper/control"))
check(not any(stat.S_ISBLK(os.lstat("/dev/" + name).st_mode) for name in os.listdir("/dev")))
check(sys.argv[1:] in (["create"], ["verify"]))
create = sys.argv[1] == "create"
test_input = sys.stdin.buffer.read(64)
check(len(test_input) == 64)
restored = sys.stdin.buffer.read((20 << 20) + 1)
if create:
    check(not restored)
else:
    check(0 < len(restored) <= 20 << 20 and len(restored) % 4096 == 0)
    check(restored.startswith(b"LUKS\xba\xbe\x00\x02"))

with tempfile.TemporaryFile(dir="/tmp") as scratch:
    fd = scratch.fileno()
    info = os.fstat(fd)
    check(info.st_nlink == 0 and info.st_uid == os.getuid() and stat.S_ISREG(info.st_mode))
    check(info.st_mode & 0o777 == 0o600)
    os.ftruncate(fd, 32 << 20)

    def crypt(*args, data=b""):
        proc = subprocess.run(["/usr/bin/cryptsetup", *args, f"/proc/self/fd/{fd}"],
                              input=data, pass_fds=(fd,), capture_output=True, timeout=60)
        check(proc.returncode == 0)
        return proc.stdout

    if create:
        crypt("luksFormat", "--batch-mode", "--type", "luks2", "--sector-size", "4096",
              "--pbkdf-memory", "65536", "--pbkdf-parallel", "1", "--key-file", "-",
              data=test_input)
    else:
        check(os.pwrite(fd, restored, 0) == len(restored))
        os.fsync(fd)
    segment = json.loads(crypt("luksDump", "--dump-json-metadata"))["segments"]["0"]
    offset = int(segment["offset"])
    check(segment["type"] == "crypt" and segment["sector_size"] == 4096)
    check(0 < offset <= 20 << 20 and offset % 4096 == 0)
    ident = uuid.UUID(crypt("luksUUID").decode("ascii").strip())
    header = os.pread(fd, offset, 0)
    check(len(header) == offset and header.startswith(b"LUKS\xba\xbe\x00\x02"))
    if create:
        sys.stdout.buffer.write(ident.bytes + header)
    else:
        check(header == restored)
        # Test only the known input to this synthetic header. No mapping name
        # is given and the namespace contains no block or mapper devices.
        crypt("open", "--type", "luks2", "--test-passphrase", "--key-file", "-", data=test_input)
        check(os.pread(fd, offset, 0) == restored)
        sys.stdout.buffer.write(ident.bytes)
"""


def header_fixture(test_input, header=None):
    """Use a fresh private regular file for each LUKS2 operation."""
    mode = "create" if header is None else "verify"
    if not all(Path(p).is_file() for p in ("/usr/bin/cryptsetup", "/usr/bin/bwrap")):
        raise unittest.SkipTest("requires cryptsetup and bubblewrap")
    cmd = ["/usr/bin/bwrap", "--unshare-all", "--die-with-parent", "--new-session",
           "--cap-drop", "ALL", "--clearenv", "--ro-bind", "/usr/bin", "/usr/bin",
           "--ro-bind", "/usr/lib64", "/usr/lib64", "--ro-bind", "/usr/lib", "/usr/lib",
           "--symlink", "usr/bin", "/bin", "--symlink", "usr/bin", "/sbin",
           "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib64", "/lib64",
           "--tmpfs", "/etc", "--tmpfs", "/var", "--tmpfs", "/sys", "--tmpfs", "/run",
           "--dev", "/dev", "--proc", "/proc", "--size", str(24 * MIB), "--tmpfs", "/tmp",
           "--setenv", "PATH", "/usr/bin:/bin", "--setenv", "LC_ALL", "C",
           "--setenv", "HOME", "/tmp", "--chdir", "/tmp",
           "/usr/bin/python3", "-ISB", "-c", _HEADER_HELPER, mode]
    result = subprocess.run(cmd, env={}, input=test_input + (header or b""),
                            capture_output=True, timeout=90)
    if result.returncode or len(result.stdout) < 16:
        raise RuntimeError(f"private LUKS2 {mode} failed")
    output = result.stdout[16:]
    if mode == "create" and not output.startswith(b"LUKS\xba\xbe\x00\x02"):
        raise RuntimeError("missing synthetic LUKS2 header")
    if mode == "verify" and output:
        raise RuntimeError("unexpected LUKS2 verification output")
    return str(uuid.UUID(bytes=result.stdout[:16])), output


def sha(data):
    return hashlib.sha256(data).hexdigest()


def frame(data):
    return struct.pack(">I", len(data)) + data


def read(fd, offset, count):
    data = os.pread(fd, count, offset)
    if len(data) != count:
        raise AssertionError("short fixture read")
    return data


def write(fd, offset, data):
    if os.pwrite(fd, data, offset) != len(data):
        raise AssertionError("short fixture write")


def hash_range(fd, start, length):
    h = hashlib.sha256()
    for pos in range(0, length, MIB):
        h.update(read(fd, start + pos, min(length - pos, MIB)))
    return h.hexdigest()


def pattern(start):
    return b"".join(hashlib.sha256(struct.pack("<Q", start + off)).digest() * (SS // 32)
                    for off in range(0, MIB, SS))


def expected_record(fd):
    """Reconstruct the original GPT snapshot, all four piece lists and both pins."""
    tables = test_layout.fixture(SS)
    raw = struct.pack("<8sIQ", b"GPTsim01", SS, SIZE) + b"".join(tables[k] for k in (0, SS, BACKUP))
    prefix = f"Aurora-1TR-simulation-v1\n{OPERATION}\n".encode("ascii") + frame(
        raw + hashlib.sha256(raw).digest())
    binding = sha(prefix)
    inventory = bytearray(prefix)
    for src, dst, count in REGIONS:
        header = f"Aurora-relocation-v1\n{binding}\n{src}\n{dst}\n{count}\n{SIZE}\n{SS}\n{PIECE}\n"
        chunks = [hash_range(fd, src + off, min(count - off, PIECE)) for off in range(0, count, PIECE)]
        inventory.extend(frame((header + "".join(chunks)).encode("ascii")))
    return binding, sha(inventory), bytes(inventory)


@unittest.skipUnless(PROGRAM, "set AURORA_1TR_FIXTURE to the compiled Swift fixture")
class Bridge(unittest.TestCase):
    def scratch(self, name, size):
        fd = os.memfd_create(name, os.MFD_CLOEXEC | os.MFD_ALLOW_SEALING)
        self.addCleanup(os.close, fd)
        os.fchmod(fd, 0o600)
        os.ftruncate(fd, size)
        st = os.fstat(fd)
        self.assertTrue(fd > 2 and stat.S_ISREG(st.st_mode))
        self.assertEqual((st.st_uid, st.st_nlink, stat.S_IMODE(st.st_mode), st.st_size),
                         (os.getuid(), 0, 0o600, size))
        return fd

    def invoke(self, mode, *, cut=None, wrong=None, reject=False, unchanged=False):
        readonly = mode == "prepare" or wrong or reject or unchanged
        if readonly:
            before = hash_range(self.image, 0, SIZE)
            mtime = os.fstat(self.image).st_mtime_ns
        env = {"AURORA_IMAGE_FD": str(self.image), "AURORA_RECORD_FD": str(self.record),
               "SWIFT_BACKTRACE": "enable=no", "LC_ALL": "C"}
        if mode != "prepare":
            env.update(AURORA_BINDING=self.binding, AURORA_MANIFEST=self.manifest)
        if wrong:
            env[wrong] = sha(b"deliberately unrelated fixture")
        if cut is not None:
            env["AURORA_CUT_AT"] = str(cut)
        p = subprocess.run([PROGRAM, mode], pass_fds=(self.image, self.record),
                           env=env, input=b"", capture_output=True, timeout=90)
        self.assertEqual(p.returncode, 2 if wrong or reject else 81 if cut is not None else 0,
                         f"unexpected Swift result for {mode} at cut {cut}")
        if mode == "prepare":
            self.assertEqual(p.stdout, f"{self.binding} {self.manifest}\n".encode("ascii"))
        else:
            self.assertFalse(p.stdout)
        self.assertEqual(os.fstat(self.image).st_size, SIZE)
        if readonly:
            self.assertEqual(os.fstat(self.image).st_mtime_ns, mtime)
            self.assertEqual(hash_range(self.image, 0, SIZE), before)
        self.assertEqual(os.fstat(self.record).st_size, len(self.inventory))
        self.assertTrue(read(self.record, 0, len(self.inventory)) == self.inventory)
        self.assertLessEqual(sum(os.fstat(fd).st_blocks * 512 for fd in (self.image, self.record)),
                             513 * MIB)

    def seed(self):
        self.assertNotEqual(os.getuid(), 0)
        self.assertEqual(os.geteuid(), os.getuid())
        self.assertTrue(Path(PROGRAM).is_absolute() and stat.S_ISREG(Path(PROGRAM).lstat().st_mode))
        self._test_input = os.urandom(64)
        self.addCleanup(delattr, self, "_test_input")
        self.luks_uuid, header = header_fixture(self._test_input)
        self.offset = len(header)
        self.header = sha(header)
        self.image = self.scratch("test-layout", SIZE)
        self.record = self.scratch("test-inventory", 0)
        self.assertNotEqual(os.fstat(self.image).st_ino, os.fstat(self.record).st_ino)
        for off, block in test_layout.fixture(SS).items():
            write(self.image, off, block)
        # Independently pattern every source sector. Include guard words near
        # both ends of the ISC and Recovery extents and check those in full.
        for off in (1, 16, 413, 510):
            write(self.image, off * MIB, pattern(off * MIB))
        for start, _, length in REGIONS:
            for off in range(start, start + length, MIB):
                write(self.image, off, pattern(off))
        write(self.image, SOURCE, header)
        os.fsync(self.image)
        self.original = [hash_range(self.image, src, length) for src, _, length in REGIONS]
        self.guards = self.protected()
        self.binding, self.manifest, self.inventory = expected_record(self.image)
        self.invoke("prepare")
        seals = fcntl.F_SEAL_WRITE | fcntl.F_SEAL_SHRINK | fcntl.F_SEAL_GROW | fcntl.F_SEAL_SEAL
        fcntl.fcntl(self.record, fcntl.F_ADD_SEALS, seals)
        self.assertEqual(fcntl.fcntl(self.record, fcntl.F_GET_SEALS), seals)
        self.verify("original")
        self.check_passphrase(SOURCE)
        self.plan = finish.RootPlan(
            operation=OPERATION, disk_uuid=str(uuid.UUID(int=999)), esp_uuid=str(uuid.UUID(int=4)),
            root_uuid=str(uuid.UUID(int=6)), luks_uuid=self.luks_uuid, btrfs_uuid=str(uuid.UUID(int=12)),
            binding_sha256=self.binding, manifest_sha256=self.manifest, header_sha256=self.header,
            sector=SS, disk_length=SIZE, source=SOURCE, destination=DESTINATION, length=LENGTH,
            expanded_length=EXPANDED, offset=self.offset)
        self.signer = signed.Signer()
        self.state = signed.State(self.signer.pin)
        self.challenge = self.state.begin(self.plan)

    def check_passphrase(self, start):
        header = read(self.image, start, self.offset)
        self.assertEqual(sha(header), self.header)
        identity, _ = header_fixture(self._test_input, header)
        self.assertEqual(identity, self.luks_uuid)

    def protected(self):
        return (hash_range(self.image, SS + 16384 + SS, 17 * MIB - 2 * SS - 16384),
                hash_range(self.image, 413 * MIB, BACKUP - 413 * MIB))

    def gpt(self, state):
        blocks = test_layout.fixture(SS, state)
        readback = []
        for offset in (0, SS, BACKUP):
            block = read(self.image, offset, len(blocks[offset]))
            self.assertTrue(block == blocks[offset], f"unexpected {state} GPT at {offset}")
            readback.append(block)
        return b"".join(readback)

    def verify(self, state):
        tables = self.gpt(state)
        self.assertEqual(self.protected(), self.guards)
        digests = [hash_range(self.image, src if state == "original" else dst, length)
                   for src, dst, length in REGIONS]
        self.assertEqual(digests, self.original)
        start = SOURCE if state == "original" else DESTINATION
        self.assertEqual(hash_range(self.image, start, self.offset), self.header)
        return tables, digests[-1]

    def cut_piece(self, mode, target, source):
        half = PIECE // 2
        expected = hash_range(self.image, source, half)
        stale = hash_range(self.image, target + half, half)
        self.assertNotEqual(hash_range(self.image, target, half), expected)
        self.invoke(mode, cut=target)
        self.assertEqual(hash_range(self.image, target, half), expected)
        self.assertEqual(hash_range(self.image, target + half, half), stale)
        self.assertEqual(self.protected(), self.guards)
        self.gpt("prefix")

    def handoff(self):
        plan = self.plan
        tables, payload = self.verify("expanded")
        seal = self.signer.sign(plan, self.challenge, self.inventory, tables, payload)
        receipt = signed.receipt(plan, seal)
        del self.signer

        # Re-read the sealed inventory and verify the relocated bytes separately
        # on the receiving side. Neither the receipt nor its sender supplies the pin.
        inventory = read(self.record, 0, os.fstat(self.record).st_size)
        tables, payload = self.verify("expanded")
        disk = str(uuid.UUID(bytes_le=tables[SS + 56:SS + 72]))
        parts = 2 * SS

        def identity(slot):
            pos = parts + (slot - 1) * 128 + 16
            return str(uuid.UUID(bytes_le=tables[pos:pos + 16]))

        first, last = struct.unpack_from("<QQ", tables, parts + 5 * 128 + 32)
        start = first * SS
        size = (last - first + 1) * SS
        old = LENGTH - self.offset
        dm = finish.Mapping((253, 41), (259, 6), self.offset, old)
        host = finish.HostEvidence(
            disk_uuid=disk, esp_uuid=identity(4), root_uuid=identity(6), luks_uuid=self.luks_uuid,
            btrfs_uuid=plan.btrfs_uuid, header_sha256=hash_range(self.image, start, self.offset),
            sector=SS, disk_length=os.fstat(self.image).st_size, start=start, length=size,
            kernel_start=start, kernel_length=size, partition=(259, 6), mappings=(dm,),
            filesystem_devices=(dm.device,), filesystem_length=old, legacy_markers=(),
            table_state="expanded", root_format="crypto_LUKS", filesystem="btrfs")
        def observe(evidence, *, approved=False, record=receipt, completion=seal):
            return self.state.next_step(plan, record, evidence, completion, inventory,
                                        tables, payload, authorized=approved)

        self.assertEqual(finish.next_step(plan, receipt, host, authorized=True), "verify")
        corrupt = seal[:-1] + bytes([seal[-1] ^ 1])
        with self.assertRaisesRegex(ValueError, "invalid completion signature"):
            observe(host, approved=True, record=signed.receipt(plan, corrupt), completion=corrupt)
        self.assertEqual(observe(host), "request-authorization")
        with self.assertRaises(ValueError):
            observe(host, record=dict(receipt, manifest_sha256=sha(b"stale")))
        with self.assertRaises(ValueError):
            observe(replace(host, header_sha256=sha(b"other")))
        full = size - self.offset
        mapped = replace(host, mappings=(replace(dm, length=full),))
        grown = replace(mapped, filesystem_length=full)
        for evidence, action in ((host, "resize-mapping"), (mapped, "resize-filesystem"),
                                 (grown, "complete"), (grown, "complete")):
            self.assertEqual(observe(evidence, approved=True), action)
        self.state.release()
        with self.assertRaisesRegex(ValueError, "inactive or stale completion"):
            observe(grown, approved=True)

    def test_cut_resume_reverse_and_handoff(self):
        self.seed()
        for bad in ("AURORA_BINDING", "AURORA_MANIFEST"):
            self.invoke("expand", wrong=bad)
        # Two separate abrupt exits, first midway through the backup GPT,
        # then midway through the primary. Each fresh process uses the
        # exact same immutable original inventory, including the root hash.
        original = test_layout.fixture(SS)
        prefix = test_layout.fixture(SS, "prefix")
        for off in (BACKUP, SS):
            self.invoke("expand", cut=off)
            half = len(original[off]) // 2
            torn = prefix[off][:half] + original[off][half:]
            self.assertTrue(read(self.image, off, len(torn)) == torn)
            self.assertEqual(self.protected(), self.guards)
        # The root at 97 MiB overlaps the original at 193 MiB. By the next
        # piece the original LUKS header is no longer a safe restart source.
        self.cut_piece("expand", 201 * MIB, 297 * MIB)
        self.assertNotEqual(hash_range(self.image, SOURCE, self.offset), self.header)
        self.assertEqual(hash_range(self.image, DESTINATION, self.offset), self.header)
        self.invoke("expand")
        self.verify("expanded")
        self.check_passphrase(DESTINATION)
        # Roll back only while the Swift fixture still has exclusive custody.
        # No Fedora write is simulated until after the last forward pass.
        self.cut_piece("rollback", 289 * MIB, 193 * MIB)
        self.invoke("rollback")
        self.verify("original")
        self.check_passphrase(SOURCE)
        self.invoke("rollback", unchanged=True)
        self.verify("original")
        self.invoke("expand")
        self.verify("expanded")
        self.check_passphrase(DESTINATION)
        self.invoke("expand", unchanged=True)
        self.handoff()
        # The region past the relocated payload must still contain its
        # original bytes. Refuse both directions if it has been used.
        tail = SOURCE + LENGTH - 1
        original_tail = read(self.image, tail, 1)
        write(self.image, tail, bytes([original_tail[0] ^ 1]))
        os.fsync(self.image)
        self.invoke("rollback", reject=True)
        self.invoke("expand", reject=True)
        write(self.image, tail, original_tail)
        os.fsync(self.image)
        self.invoke("expand", unchanged=True)
        # A changed destination payload precludes rollback even when GPT,
        # LUKS header and inventory pins are still exactly as expected.
        last = DESTINATION + LENGTH - 1
        write(self.image, last, bytes([read(self.image, last, 1)[0] ^ 1]))
        os.fsync(self.image)
        self.gpt("expanded")
        self.assertEqual(hash_range(self.image, DESTINATION, self.offset), self.header)
        self.invoke("rollback", reject=True)
        self.invoke("expand", reject=True)


if __name__ == "__main__":
    unittest.main()
