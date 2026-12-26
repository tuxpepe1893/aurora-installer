# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""aurora-restore media: package parsing (xar, pbzx, odc cpio), the installer
disk layout and bless, and (as root, with mkfs.hfsplus) a full write to a
loop device from a synthetic InstallAssistant.pkg."""
import hashlib
import lzma
import os
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "tools", "restore"))
sys.path.insert(0, os.path.join(HERE, "..", "tools", "whole-disk"))
import apple_remote as R  # noqa: E402
import installer_media as im  # noqa: E402

APP = "Install macOS Test.app"


def odc(entries):
    """entries: [(name, mode, body)] -> odc cpio bytes."""
    out = bytearray()
    for ino, (name, mode, body) in enumerate(entries + [("TRAILER!!!", 0, b"")], 1):
        n = name.encode() + b"\0"
        out += b"070707" + b"".join(f"{v:0{w}o}".encode() for v, w in (
            (0, 6), (ino, 6), (mode, 6), (0, 6), (0, 6), (1, 6), (0, 6),
            (1700000000, 11), (len(n), 6), (len(body), 11)))
        out += n + body
    return bytes(out)


def pbzx(data, chunk=4096, raw_last=False):
    out = bytearray(b"pbzx" + struct.pack(">Q", chunk))
    pieces = [data[i:i + chunk] for i in range(0, len(data), chunk)]
    for i, p in enumerate(pieces):
        body = p if (raw_last and i == len(pieces) - 1) else lzma.compress(p, format=lzma.FORMAT_XZ)
        out += struct.pack(">QQ", 1 << 24, len(body)) + body
    return bytes(out)


def xar(members, corrupt_toc=False):
    """members: {name: bytes} -> a xar with a SHA-1 TOC checksum and
    unencoded members, like Apple's InstallAssistant.pkg."""
    heap, files, at = bytearray(20), [], 20
    for i, (name, data) in enumerate(members.items(), 1):
        sha = hashlib.sha1(data).hexdigest()
        files.append(f"<file id=\"{i}\"><data><length>{len(data)}</length>"
                     f"<encoding style=\"application/octet-stream\"></encoding>"
                     f"<offset>{at}</offset><size>{len(data)}</size>"
                     f"<extracted-checksum style=\"sha1\">{sha}</extracted-checksum>"
                     f"<archived-checksum style=\"sha1\">{sha}</archived-checksum></data>"
                     f"<type>file</type><name>{name}</name></file>")
        heap += data
        at += len(data)
    toc = ("<?xml version=\"1.0\" encoding=\"UTF-8\"?><xar><toc>"
           "<checksum style=\"sha1\"><offset>0</offset><size>20</size></checksum>"
           + "".join(files) + "</toc></xar>").encode()
    packed = zlib.compress(toc)
    heap[0:20] = hashlib.sha1(packed + (b"x" if corrupt_toc else b"")).digest()
    head = struct.pack(">4sHHQQI", b"xar!", 28, 1, len(packed), len(toc), 1)
    return head + packed + bytes(heap)


def payload_entries():
    base = f"./Applications/{APP}"
    return [(".", 0o40755, b""), ("./Applications", 0o40775, b""), (base, 0o40755, b""),
            (f"{base}/Contents", 0o40755, b""),
            (f"{base}/Contents/Info.plist", 0o100644, b"<plist/>"),
            (f"{base}/Contents/Resources", 0o40755, b""),
            (f"{base}/Contents/Resources/InstallAssistant.icns", 0o100644, b"icns" * 100),
            (f"{base}/Contents/MacOS", 0o40755, b""),
            (f"{base}/Contents/MacOS/InstallAssistant", 0o100755, os.urandom(9000)),
            (f"{base}/Contents/MacOS/link", 0o120777, b"InstallAssistant")]


def boot(board="J700AP", build="26B131", version="27.2.1"):
    return {
        "SystemVersion.plist": plistlib.dumps({"ProductVersion": version,
                                               "ProductBuildVersion": build}),
        "PlatformSupport.plist": plistlib.dumps({"SupportedBoardIds": []}),
        "BuildManifest.plist": plistlib.dumps({"BuildIdentities": [
            {"Info": {"DeviceClass": board.lower()}}, {"Info": {"DeviceClass": "j413ap"}}]}),
    }


class Package(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.d)

    def pkg(self, members, **kw):
        p = os.path.join(self.d, "InstallAssistant.pkg")
        with open(p, "wb") as f:
            f.write(xar(members, **kw))
        lf = im.LocalFile(p)
        self.addCleanup(lf.close)
        return lf

    def test_toc_and_members_are_checked(self):
        pay = pbzx(odc(payload_entries()))
        f = self.pkg({"Payload": pay, "SharedSupport.dmg": b"ss" * 1000})
        toc = im.xar_toc(f)
        self.assertEqual(toc["SharedSupport.dmg"]["sha1"], hashlib.sha1(b"ss" * 1000).hexdigest())
        self.assertEqual(im.read_member(f, toc["Payload"], "Payload"), pay)
        toc["Payload"]["sha1"] = "0" * 40
        with self.assertRaisesRegex(im.Refusal, "doesn't match its checksum"):
            im.read_member(f, toc["Payload"], "Payload")

    def test_a_damaged_toc_or_missing_member_is_refused(self):
        with self.assertRaisesRegex(im.Refusal, "table of contents doesn't match"):
            im.xar_toc(self.pkg({"Payload": b"p", "SharedSupport.dmg": b"s"}, corrupt_toc=True))
        with self.assertRaisesRegex(im.Refusal, "no SharedSupport.dmg"):
            im.xar_toc(self.pkg({"Payload": b"p"}))
        with self.assertRaisesRegex(im.Refusal, "isn't a xar"):
            with im.LocalFile(__file__) as lf:
                im.xar_toc(lf)

    def test_pbzx_xz_and_stored_chunks(self):
        data = os.urandom(10000) + bytes(20000)
        self.assertEqual(im.pbzx(pbzx(data)), data)
        self.assertEqual(im.pbzx(pbzx(data, raw_last=True)), data)
        with self.assertRaisesRegex(im.Refusal, "isn't a pbzx"):
            im.pbzx(b"nope")
        with self.assertRaisesRegex(im.Refusal, "ends inside"):
            im.pbzx(pbzx(data)[:-5])

    def test_app_entries_rerooted_and_extracted(self):
        app, ents = im.app_entries(im.cpio_odc(odc(payload_entries())))
        self.assertEqual(app, APP)
        self.assertTrue(all(e[0][0] == APP for e in ents))
        dest = os.path.join(self.d, "vol")
        os.mkdir(dest)
        if os.geteuid() != 0:
            ents = [(p, m, os.getuid(), os.getgid(), t, b) for p, m, _u, _g, t, b in ents]
        im.extract(ents, dest)
        exe = os.path.join(dest, APP, "Contents", "MacOS", "InstallAssistant")
        self.assertEqual(stat.S_IMODE(os.stat(exe).st_mode), 0o755)
        self.assertEqual(os.readlink(os.path.join(dest, APP, "Contents", "MacOS", "link")),
                         "InstallAssistant")

    def test_unsafe_or_unexpected_payloads_are_refused(self):
        with self.assertRaisesRegex(im.Refusal, "unsafe path"):
            im.app_entries(im.cpio_odc(odc([("./Applications/../../etc/x", 0o100644, b"")])))
        with self.assertRaisesRegex(im.Refusal, "expected one"):
            im.app_entries(im.cpio_odc(odc([("./Applications/A.app", 0o40755, b""),
                                            ("./Applications/B.app", 0o40755, b"")])))
        with self.assertRaisesRegex(im.Refusal, "not an Install macOS app"):
            im.app_entries(im.cpio_odc(odc([("./Applications/Evil.app", 0o40755, b"")])))
        with self.assertRaisesRegex(im.Refusal, "special file"):
            _, ents = im.app_entries(im.cpio_odc(odc(
                [(f"./Applications/{APP}", 0o40755, b""),
                 (f"./Applications/{APP}/dev", 0o20644, b"")])))
            im.extract(ents, self.d)
        with self.assertRaisesRegex(im.Refusal, "odc cpio"):
            im.cpio_odc(b"070701" + bytes(100))

    def test_media_info_checks_board_and_build(self):
        info = im.media_info(boot(), "J700AP", "26B131")
        self.assertEqual((info["version"], info["build"], info["boards"]), ("27.2.1", "26B131", 2))
        with self.assertRaisesRegex(im.Refusal, "no identity for J999AP"):
            im.media_info(boot(), "J999AP")
        with self.assertRaisesRegex(im.Refusal, "catalog says"):
            im.media_info(boot(), "J700AP", "26B123")
        with self.assertRaisesRegex(im.Refusal, "has version"):
            im.media_info(boot(version="27\n.2"), "J700AP")


class Layout(unittest.TestCase):
    def test_layout_like_createinstallmedia(self):
        (es, el), (hs, hl) = im.layout(32 * 10**9)
        self.assertEqual((es, el), (40, 409600))
        self.assertEqual(hs, 40 + 409600 + 262144)
        self.assertEqual(hl % 8, 0)
        self.assertLessEqual(hs + hl, 32 * 10**9 // 512 - 34 - 262144)

    def test_needed_covers_the_layout(self):
        toc = {"SharedSupport.dmg": {"length": 17791859548}}
        need = im.needed(toc, 38 * 10**6)
        (_, _), (hs, hl) = im.layout(need)
        self.assertGreaterEqual(hl * 512, 17791859548 + 38 * 10**6)

    def test_bless_sets_both_headers(self):
        with tempfile.NamedTemporaryFile() as t:
            size = 4 * im.MIB
            t.truncate(size)
            for off in (1024, size - 1024):
                os.pwrite(t.fileno(), b"H+\x00\x04", off)
            im.bless(t.name, 1234, size)
            for off in (1024, size - 1024):
                fi = struct.unpack(">8I", os.pread(t.fileno(), 32, off + 0x50))
                self.assertEqual((fi[0], fi[5], fi[1]), (1234, 1234, 0))
            os.pwrite(t.fileno(), b"\0\0", 1024)
            with self.assertRaisesRegex(im.Refusal, "No HFS\\+ volume header"):
                im.bless(t.name, 1, size)


MKFS = im.find_tool("mkfs.hfsplus", [os.environ.get("HFSPLUS_BIN", "")])


@unittest.skipUnless(os.geteuid() == 0 and MKFS and im.find_tool("mkfs.vfat"),
                     "root with mkfs.hfsplus and mkfs.vfat (sudo make media-test)")
class LoopWrite(unittest.TestCase):
    """The whole write on a 1 GiB loop device, then read back as a Mac would
    see it: GPT, FAT32 EFI, HFS+ volume, files, cookie, bless, fsck."""

    def test_write_media_on_a_loop_device(self):
        if im.hfsplus_ready():
            self.skipTest("no hfsplus in this kernel")
        d = tempfile.mkdtemp(dir=os.environ.get("MEDIA_TEST_DIR"))
        self.addCleanup(shutil.rmtree, d)
        shared = os.urandom(3 * im.MIB) + bytes(im.CHUNK + 5)
        pkg_bytes = xar({"Payload": pbzx(odc(payload_entries())), "SharedSupport.dmg": shared}) + b"koly" + b"\0" * 508
        with open(os.path.join(d, "pkg"), "wb") as fo:
            fo.write(pkg_bytes)
        f = im.LocalFile(os.path.join(d, "pkg"))
        self.addCleanup(f.close)
        toc = im.xar_toc(f)
        app, ents = im.app_entries(im.cpio_odc(im.pbzx(im.read_member(f, toc["Payload"], "P"))))
        b = boot()
        info = im.media_info(b, "J700AP", "26B131")
        img = os.path.join(d, "disk.img")
        with open(img, "wb") as fo:
            fo.truncate(1 << 30)
        dev = subprocess.run(["losetup", "-f", "--show", "-P", img], capture_output=True,
                             text=True, check=True).stdout.strip()
        self.addCleanup(subprocess.run, ["losetup", "-d", dev])
        size = int(im.run(["blockdev", "--getsize64", dev]))
        need = im.needed(toc, 10000)
        desc = im.check_device(dev, need, im.system_disks(), allow_loop=True)
        with self.assertRaisesRegex(im.Refusal, "is a loop, not a whole disk"):
            im.check_device(dev, need, im.system_disks())
        with self.assertRaisesRegex(im.Refusal, "holds this installation"):
            im.check_device(dev, need, [dev], allow_loop=True)
        with self.assertRaisesRegex(im.Refusal, "needs at least"):
            im.check_device(dev, 2 << 30, (), allow_loop=True)
        log = []
        self.assertEqual(desc["size"], size)
        self.assertEqual(desc["ident"], im.disk_identity(dev))
        res = im.write_media(desc, f, toc, app, ents, b, info,
                             progress=log.append, mkfs=MKFS)
        self.assertEqual(res["name"], "Install macOS Test")
        # udev may still be re-reading the loop device's partitions after
        # the last close; wait until both are listed again.
        for _ in range(40):
            im.run(["udevadm", "settle", "--timeout=10"], check=False)
            parts = im.run(["lsblk", "-lnpo", "NAME,FSTYPE,LABEL,PARTTYPE", dev]).splitlines()
            if len(parts) == 3 and "vfat" in parts[1]:
                break
            time.sleep(0.25)
        self.assertIn("vfat", parts[1])
        self.assertIn("EFI", parts[1])
        self.assertIn("hfsplus", parts[2])
        self.assertIn("48465300-0000-11aa-aa11-00306543ecac", parts[2])
        fsck = im.find_tool("fsck.hfsplus", [os.path.dirname(MKFS)])
        if fsck:
            r = subprocess.run([fsck, "-n", res["volume"]], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        mnt = os.path.join(d, "mnt")
        os.mkdir(mnt)
        im.run(["mount", "-t", "hfsplus", "-o", "ro", res["volume"], mnt])
        try:
            with open(os.path.join(mnt, ".IAPhysicalMedia"), "rb") as fc:
                self.assertEqual(plistlib.load(fc), {"AppName": APP, "ProductBuildVersion": "26B131",
                                                     "ProductVersion": "27.2.1"})
            ss = os.path.join(mnt, APP, "Contents", "SharedSupport", "SharedSupport.dmg")
            self.assertEqual(im.sha1_file(ss), hashlib.sha1(pkg_bytes).hexdigest())
            for rel in ("System/Library/CoreServices/SystemVersion.plist",
                        "System/Library/CoreServices/PlatformSupport.plist",
                        "restore/BuildManifest.plist", ".VolumeIcon.icns",
                        ".metadata_never_index", f"{APP}/Contents/MacOS/link"):
                self.assertTrue(os.path.lexists(os.path.join(mnt, rel)), rel)
            cnid = os.stat(os.path.join(mnt, "System", "Library", "CoreServices")).st_ino
        finally:
            im.run(["umount", mnt])
        with open(res["volume"], "rb") as fv:
            fi = struct.unpack(">8I", os.pread(fv.fileno(), 32, 1024 + 0x50))
        self.assertEqual((fi[0], fi[5]), (cnid, cnid))
        self.assertTrue(any("matches" in line for line in log), log)
        with self.assertRaisesRegex(im.Refusal, "is mounted"):
            im.run(["mount", "-t", "hfsplus", "-o", "ro", res["volume"], mnt])
            try:
                im.check_device(dev, need, (), allow_loop=True)
            finally:
                im.run(["umount", mnt])


class DeviceBinding(unittest.TestCase):
    """The erase confirmation is bound to one disk, and the shipped command
    line has no way around the USB-only and typed-confirmation checks."""

    IDENT = {"dev": "8:0", "diskseq": "41", "serial": "AAA", "wwn": "", "model": "Stick A"}

    def desc(self, **kw):
        ident = dict(self.IDENT, **kw)
        return {"node": "/dev/sda", "size": 64 << 30, "model": ident["model"],
                "parts": ["/dev/sda1 64G exfat STICK"], "ident": ident}

    def run_media(self, shown, rechecked, typed):
        import aurora_restore as ar
        from unittest import mock
        written = []
        inst = {"version": "27.2.1", "build": "26B131", "current": True, "title": "macOS T"}
        toc = {"SharedSupport.dmg": {"length": 1, "sha1": "x"}, "Payload": {}}
        with mock.patch.object(ar, "load_catalog", return_value={"installers": []}), \
                mock.patch.object(ar, "pick", return_value=inst), \
                mock.patch.object(ar, "media_source", return_value=(None, toc)), \
                mock.patch.object(im, "read_member", return_value=b""), \
                mock.patch.object(im, "pbzx", return_value=b""), \
                mock.patch.object(im, "cpio_odc", return_value=[]), \
                mock.patch.object(im, "app_entries", return_value=(APP, [])), \
                mock.patch.object(im, "boot_files", return_value={}), \
                mock.patch.object(im, "media_info", return_value={
                    "version": "27.2.1", "build": "26B131", "boards": 1}), \
                mock.patch.object(im, "needed", return_value=1), \
                mock.patch.object(im, "system_disks", return_value=()), \
                mock.patch.object(im, "check_device", side_effect=[shown, rechecked]), \
                mock.patch.object(im, "find_tool", return_value="/usr/bin/true"), \
                mock.patch.object(im, "hfsplus_ready", return_value=None), \
                mock.patch.object(im, "write_media", side_effect=lambda *x, **k: written.append(x)
                                  or {"volume": "/dev/sda2", "name": "Install macOS T"}), \
                mock.patch.object(ar.os, "geteuid", return_value=0), \
                mock.patch("builtins.input", return_value=typed), \
                mock.patch("sys.stdout"), mock.patch("sys.stderr"):
            rc = ar.main(["media", "27.2.1", "--for", "J700AP", "--device", "/dev/sda"])
        return rc, written

    def test_replaced_disk_on_the_same_node_never_reaches_the_writer(self):
        for other in ({"diskseq": "42"}, {"serial": "BBB", "model": "Stick B"}, {"dev": "8:16"}):
            rc, written = self.run_media(self.desc(), self.desc(**other), "erase sda")
            self.assertEqual((rc, written), (2, []), other)

    def test_same_disk_is_written_after_typed_confirmation(self):
        rc, written = self.run_media(self.desc(), self.desc(), "erase sda")
        self.assertEqual((rc, len(written)), (0, 1))
        self.assertEqual(written[0][0]["ident"], self.IDENT)
        rc, written = self.run_media(self.desc(), self.desc(), "yes")
        self.assertEqual((rc, written), (1, []))

    def test_no_cli_bypass(self):
        import aurora_restore as ar
        from unittest import mock
        for flag in ("--yes", "--any-transport"):
            with mock.patch("sys.stderr"), self.assertRaises(SystemExit) as e:
                ar.main(["media", "27.2.1", "--device", "/dev/sda", flag])
            self.assertEqual(e.exception.code, 2, flag)

    def test_non_usb_disk_refused_even_with_the_loop_seam(self):
        from unittest import mock
        st = os.stat_result((stat.S_IFBLK | 0o660,) + (0,) * 9)
        for tran in ("nvme", "sata", ""):
            info = {"NAME": "nvme0n1", "TYPE": "disk", "TRAN": tran, "RO": "0",
                    "SIZE": str(1 << 40), "LOG-SEC": "512"}
            with mock.patch.object(im.os.path, "exists", return_value=True), \
                    mock.patch.object(im.os.path, "realpath", side_effect=lambda p: p), \
                    mock.patch.object(im.os, "stat", return_value=st), \
                    mock.patch.object(im, "lsblk", return_value=info):
                with self.assertRaisesRegex(im.Refusal, "isn't a USB disk"):
                    im.check_device("/dev/nvme0n1", 1, (), allow_loop=True)

    def test_held_descriptor_must_be_the_confirmed_attachment(self):
        from unittest import mock
        d = self.desc()
        st8 = mock.Mock(st_rdev=os.makedev(8, 0))
        seq = lambda n: struct.pack("=Q", n)  # noqa: E731
        with mock.patch.object(im.os, "fstat", return_value=st8), \
                mock.patch.object(im, "kernel_identity", return_value=("8:0", "41")), \
                mock.patch.object(im, "lsblk", side_effect=AssertionError("must not query udev")):
            with mock.patch.object(im.fcntl, "ioctl", return_value=seq(41)):
                im.held_is_confirmed(3, d, "erasing")
            with mock.patch.object(im.fcntl, "ioctl", return_value=seq(42)):
                with self.assertRaisesRegex(im.Refusal, "attachment that was confirmed"):
                    im.held_is_confirmed(3, d, "erasing")
        with mock.patch.object(im.os, "fstat", return_value=st8), \
                mock.patch.object(im.fcntl, "ioctl", return_value=seq(41)), \
                mock.patch.object(im, "kernel_identity", return_value=("8:0", "42")):
            with self.assertRaisesRegex(im.Refusal, "not the disk that was confirmed"):
                im.held_is_confirmed(3, d, "blessing")
        with mock.patch.object(im.os, "fstat", return_value=mock.Mock(st_rdev=os.makedev(8, 16))):
            with self.assertRaisesRegex(im.Refusal, "not the disk that was confirmed"):
                im.held_is_confirmed(3, d, "erasing")


class RemoteDropTests(unittest.TestCase):
    """Mid-body TCP drops raise http.client.IncompleteRead, not OSError."""

    def serve_truncating(self, payload, fail_count, skip=0):
        import http.server
        import threading

        state = {"gets": 0, "ranges": []}

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_HEAD(self):
                self.send_response(200)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()

            def do_GET(self):
                state["gets"] += 1
                rng = self.headers.get("Range", "")
                start, end = (int(x) for x in rng.split("=")[1].split("-"))
                state["ranges"].append((start, end))
                chunk = payload[start:end + 1]
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{end}/{len(payload)}")
                self.send_header("Content-Length", str(len(chunk)))
                self.end_headers()
                if skip < state["gets"] <= skip + fail_count:
                    self.wfile.write(chunk[: len(chunk) // 2])
                    self.wfile.flush()
                    self.close_connection = True
                    return
                self.wfile.write(chunk)

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_port}/InstallAssistant.pkg", state

    def test_stream_retries_mid_body_http_drop(self):
        from unittest import mock

        payload = os.urandom(4096)
        url, state = self.serve_truncating(payload, fail_count=1, skip=1)
        f = R.HTTPFile(url, block=256, retries=2)
        member = {"offset": 0, "length": len(payload), "sha1": hashlib.sha1(payload).hexdigest()}
        with tempfile.TemporaryDirectory() as td, \
                mock.patch.object(R.time, "sleep"), mock.patch.object(im, "CHUNK", 1024):
            dest = os.path.join(td, "SharedSupport.dmg")
            got = im.stream(f, member, dest, progress=lambda *a: None, retries=2)
            with open(dest, "rb") as fh:
                self.assertEqual(fh.read(), payload)
            self.assertEqual(got, member["sha1"])
            # The cut piece is asked for again from its own start, nothing else is.
            self.assertEqual([a for a, _ in state["ranges"]], [0, 1024, 1024, 2048, 3072])
            # A retried download still has to match the package's checksum.
            with self.assertRaisesRegex(im.Refusal, "doesn't match the package's checksum"):
                im.stream(f, dict(member, sha1="0" * 40), dest, progress=lambda *a: None)

    def test_persistent_mid_body_drop_is_remote_error_and_refusal(self):
        from unittest import mock

        payload = b"X" * 4096
        url, state = self.serve_truncating(payload, fail_count=100)
        f = R.HTTPFile(url, block=1024, retries=1)
        member = {"offset": 0, "length": len(payload), "sha1": hashlib.sha1(payload).hexdigest()}
        with tempfile.TemporaryDirectory() as td, \
                mock.patch.object(R.time, "sleep"), mock.patch.object(im.time, "sleep"):
            with self.assertRaises(R.RemoteError):
                f.pread(0, len(payload))
            self.assertEqual(state["gets"], 2)
            with self.assertRaisesRegex(im.Refusal, "download stopped"):
                im.stream(f, member, os.path.join(td, "out"), progress=lambda *a: None, retries=1)


if __name__ == "__main__":
    unittest.main()
