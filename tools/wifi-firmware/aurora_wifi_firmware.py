#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
"""Keep an installed system's Wi-Fi and Bluetooth firmware on its stub firmware's release.

The radio firmware is per-model, per-version data, so it comes from one
source only: Apple's restore image (IPSW) of the macOS version this Mac's
stub firmware runs (the boot chain reports it as
/chosen/aurora,os-fw-version), for this Mac's board, read by HTTP ranges
(asahi_firmware.ipsw). Never from an installed macOS: a macOS install the
user updated, or none at all, changes nothing here. A Linux install keeps
the set its installer took; this tool converts the restore image's radio
firmware with this repository's asahi_firmware, and when the result
differs from the ESP's package it puts it in:

  Broadcom Wi-Fi       /usr/share/firmware/wifi -> brcm/brcmfmac*
  Broadcom Bluetooth   /usr/share/firmware/bluetooth -> brcm/brcmbt*
  MediaTek MT7932      AppleSunriseWLAN's IZUBA files and
                       /usr/share/firmware/bluetooth/MT7932* -> mediatek/...

  aurora/all_firmware.tar.gz firmware/wifi/ and firmware/bluetooth/ become
                             (or legacy asahi/all_firmware.tar.gz) the macOS
                             trees (Broadcom), so a later rebuild
                             (asahi-fwupdate) gives the same set
  vendorfw/                  the converted files replace the old set; every
                             other file stays, by path, hash and mode

Broadcom Wi-Fi and Bluetooth are this Mac's board only, in both places, as the
installer writes them: macOS ships every board's files.

Both are backed up to /var/lib/aurora-rollback/ first. The new firmware is
used from the next boot; nothing is reloaded at runtime. The boot after a
change checks that the drivers came up with it and puts the previous files
back when they did not.

    aurora-wifi-firmware status
    aurora-wifi-firmware check           dry run: what update would do
    aurora-wifi-firmware update          (the boot service runs `boot`)
    aurora-wifi-firmware boot            verify a pending change, then update
    aurora-wifi-firmware revert          put the files from before the last change back

Exit codes: 0 done or nothing to do, 1 refused (nothing changed) or a
change whose secure boot UKIs were not rebuilt (the message says what to
run), 2 not now, 3 internal error.
"""
import argparse, contextlib, ctypes, errno, fcntl, gzip, hashlib, io, json, logging, os, pathlib, \
    re, shutil, socket, stat, struct, subprocess, sys, tarfile, tempfile, time, uuid as uuidlib, zlib

HERE = pathlib.Path(__file__).resolve().parent
for cand in (HERE, HERE.parents[1]):
    if (cand / "asahi_firmware" / "wifi.py").is_file():
        if str(cand) not in sys.path:
            sys.path.insert(0, str(cand))
        break
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from asahi_firmware import apfs_ro, centauri, ipsw, mt7932, remotezip  # noqa: E402
from asahi_firmware.bluetooth import BluetoothFWCollection  # noqa: E402
from asahi_firmware.core import FWFile, FWPackage  # noqa: E402
from asahi_firmware.wifi import WiFiFWCollection  # noqa: E402

log = logging.getLogger("aurora-wifi-firmware")

FIRMWARE = "usr/share/firmware"
WIFI = FIRMWARE + "/wifi"
BLUETOOTH = FIRMWARE + "/bluetooth"
SYSTEM_VERSION = "System/Library/CoreServices/SystemVersion.plist"
RAW_PREFIX = "firmware/wifi/"
RAW_BT_PREFIX = "firmware/bluetooth/"
PKG_PREFIX = "brcm/brcmfmac"
BT_PREFIX = "brcm/brcmbt"
DT = pathlib.Path("/proc/device-tree")
DT_ESP = "chosen/aurora,efi-system-partition"
SYS = pathlib.Path("/sys")
STATE_DIR = pathlib.Path("/var/lib/aurora-wifi-firmware")
BACKUP_ROOT = pathlib.Path("/var/lib/aurora-rollback")
BACKUP_PREFIX = "wifi-firmware-"
KEEP_BACKUPS = 2
MOUNTPOINT = "/run/aurora-wifi-firmware-esp"
SECBOOT = "aurora-secboot"
SECBOOT_PIN = "vendorfw.sha256"
# The ESP this tool mounts itself is readable by root only while mounted
# (vfat has no permissions of its own: they come from these options).
ESP_MOUNT_OPTIONS = "dmask=0077,fmask=0177,nodev,nosuid,noexec"
# Mounts other tools make for one operation and unmount when it ends:
# update-aura (and its boot-time aurora-stage2-commit) mounts the ESP at
# /run/.system-efi under its lock. Using such a mount keeps it busy, so the
# owner's umount fails (target is busy) and the commit unit fails on the
# first boot; it can also vanish under this tool. Never reuse them: mount
# the ESP at this tool's own mountpoint instead.
TRANSIENT_ESP_MOUNTS = ("/run/.system-efi",)
STAGE_BUDGET = 512 << 20
# How long the boot after a change waits for each required radio probe.
# The wait ends as soon as every required probe is up or a driver reports
# a failure; the limit only decides when a radio that never reported
# counts as down. Wi-Fi association (link:) can depend on NetworkManager
# reaching a known network, which is the slowest of the probes.
VERIFY_WAIT = 150
# brcmfmac's own words for a firmware that did not come up.
FAILED = ("Dongle setup failed", "brcmf_fw_crashed", "firmware: failed to load brcm/brcmfmac",
          "brcmf_pcie_download_fw_nvram: FW failed to initialize", "brcmf_pcie_setup: Dongle setup")
UP = re.compile(r"brcmf_c_preinit_dcmds: Firmware: (\S+) wl0: (.*?) version (\S+)")
# Boots a change may go without Wi-Fi associating before it is put back, when
# nothing else is wrong: no known network in range looks the same.
LINK_BOOTS = 3
# A driver's own report that it tried to associate and could not.
CONNECT_FAILED = re.compile(r"mt7932-fullmac .*CONNECT_FAILED")


class Refused(Exception):
    """A check failed; nothing was changed."""


class NoSpace(Refused):
    """The ESP lacks the free space a change needs; nothing was changed."""

    def __init__(self, need):
        mib = (need + (1 << 20) - 1) >> 20
        super().__init__(f"the ESP needs {need:,} bytes of free space ({mib} MiB rounded up)")
        self.need = need


class Transient(Refused):
    """A copy or the swap failed in a way the next try need not repeat (an
    I/O error, a copy that read back wrong, a .old in the way). A boot does
    not remember these: the next boot tries again."""


class Unbound(Transient):
    """The ESP's vendor firmware changed, but aurora-secboot's UKIs do not
    name it yet, so signed boots refuse it. Not remembered: it says nothing
    about the restore image."""


class NotNow(Exception):
    """Try again later; nothing was changed."""


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def file_sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# ---------------------------------------------------------------- this Mac

def _dt_string_raw(rel, dt=DT):
    try:
        return (dt / rel).read_bytes().split(b"\0", 1)[0].decode("ascii").strip() or None
    except (OSError, UnicodeDecodeError):
        return None


def wifi_board(dt=DT):
    """The Broadcom board aura passes Linux (brcm,board-type "apple,<board>"),
    or None on a Mac without a Broadcom Wi-Fi radio."""
    found = set()
    for root, dirs, files in os.walk(dt):
        if "brcm,board-type" in files:
            value = pathlib.Path(root, "brcm,board-type").read_bytes().split(b"\0", 1)[0]
            m = re.fullmatch(rb"apple,([a-z][a-z0-9]{0,31})", value)
            if m:
                found.add(m[1].decode())
    if len(found) > 1:
        raise Refused(f"the device tree names more than one Wi-Fi board: {sorted(found)}")
    return found.pop() if found else None


def mac_board(dt=DT):
    """This Mac's board (j413) from the device tree's first compatible
    ("apple,j413"), the name restore images list it under."""
    try:
        first = (dt / "compatible").read_bytes().split(b"\0", 1)[0]
    except OSError:
        return None
    m = re.fullmatch(rb"apple,([a-z][a-z0-9]{0,31})", first)
    return m[1].decode() if m else None


def has_n1(dt=DT):
    """Whether the device tree describes an Apple N1 (Centauri) radio: a
    node with apple,centauri-platform-id, a *-centauri-control compatible or
    an N1 firmware-name."""
    for root, dirs, files in os.walk(dt):
        if "apple,centauri-platform-id" in files:
            return True
        for name in ("compatible", "firmware-name"):
            if name not in files:
                continue
            try:
                values = pathlib.Path(root, name).read_bytes().split(b"\0")
            except OSError:
                continue
            for v in values:
                if v.endswith(b"-centauri-control") or centauri.owned(v.decode("ascii", "replace")):
                    return True
    return False


def mac_chip(dt=DT):
    """This Mac's SoC (0x6050) from the device tree's compatible
    ("apple,t6050"), or None."""
    try:
        values = (dt / "compatible").read_bytes().split(b"\0")
    except OSError:
        return None
    for v in values:
        m = re.fullmatch(rb"apple,t([0-9]{4})", v)
        if m:
            return int(m[1], 16)
    return None


def os_fw_version(dt=DT):
    """The macOS version of this Mac's stub (OS) firmware, as the boot chain
    reports it (/chosen/aurora,os-fw-version, e.g. 26.6.2)."""
    # LEGACY-ASAHI(2027-02-28): aura before the rename writes only the asahi, name.
    for rel in ("chosen/aurora,os-fw-version", "chosen/asahi,os-fw-version"):
        v = _dt_string_raw(rel, dt)
        if v and re.fullmatch(r"\d+(\.\d+){1,2}", v):
            return v
    return None


# ---------------------------------------------------------------- the macOS side

class MacOS:
    """The radio firmware's source: one restore image's System volume."""

    def __init__(self, device, volume, build, version, board=None, url=None):
        self.device, self.volume, self.build, self.version = device, volume, build, version
        self.board, self.url = board, url

    def describe(self):
        return f"macOS {self.version} ({self.build}) restore image {self.device}"


def restore_image(board=None, version=None, open_system=ipsw.open_system, images=ipsw.images_for_version):
    """[MacOS] of the restore image of this Mac's stub firmware version for
    its board. NotNow when the image cannot be reached; Refused when no
    known image fits."""
    board = board or mac_board()
    version = version or os_fw_version()
    if not board or not version:
        raise Refused("the device tree names no board or stub firmware version "
                      "(compatible, /chosen/aurora,os-fw-version)")
    try:
        vol, _, build, url = open_system(board, images(version), version)
    except (ipsw.IpswUnavailable, ipsw.aea_ro.AeaUnavailable, OSError) as e:
        raise NotNow(f"the macOS {version} restore image cannot be read now: {e}")
    except (ipsw.IpswError, apfs_ro.ApfsError) as e:
        raise Refused(f"no macOS {version} restore image for {board}: {e}")
    return [MacOS(url.rsplit("/", 1)[-1], vol, build, version, board, url)]


class Staged:
    """A file copied out of the macOS volume: its path, size and hash, so the
    tree is not held in memory."""

    def __init__(self, path, size, sha):
        self.path, self.size, self.sha = path, size, sha


def stage_tree(vol, path, dest, want=None):
    """Copies the volume's directory path to dest, links kept as links (the
    collections resolve them as macOS does); with want, only the entries
    want(rel) accepts. Returns {rel: Staged | ('link', target)}."""
    tree = {}
    total = 0

    def rec(ino, kind, rel):
        nonlocal total
        full = os.path.join(dest, rel) if rel else dest
        if kind == 4:
            os.makedirs(full, mode=0o700, exist_ok=True)
            for name, (cino, ck) in sorted(vol.children(ino).items()):
                if "/" in name or name in (".", "..") or "\0" in name:
                    continue
                rec(cino, ck, f"{rel}/{name}" if rel else name)
            return
        if want is not None and not want(rel):
            return
        if kind == 8:
            data = vol.read_file(ino)
            total += len(data)
            if total > STAGE_BUDGET:
                raise Refused(f"/{path} on the macOS volume is over the size budget")
            fd = os.open(full, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(data)
            tree[rel] = Staged(full, len(data), sha256(data))
        elif kind == 10:
            target = vol.readlink(ino)
            # Only links inside the tree, as the installer keeps them.
            if target.startswith("/") or ".." in target.split("/"):
                log.info(f"{rel}: link out of the tree ({target}), skipped")
                return
            os.symlink(target, full)
            tree[rel] = ("link", target)

    try:
        ino, kind = vol.resolve(path)
    except apfs_ro.ApfsError as e:
        raise Refused(f"/{path} is not on the macOS volume ({e})")
    if kind != 4:
        raise Refused(f"/{path} on the macOS volume is not a directory")
    rec(ino, kind, "")
    return tree


def converted(raw_dir):
    """{vendorfw name: FWFile} of a raw Wi-Fi tree, as asahi_firmware.update
    packages it."""
    return dict(sorted(WiFiFWCollection(str(raw_dir)).files()))


def wifi_board_tree(tree, board):
    """The board's own files of a raw Wi-Fi tree: the set the installer puts in
    all_firmware (board_files in macOS/scripts/radio_firmware_recipes.py)."""
    own = re.compile(rf"(?:P-)?{re.escape(board)}[-_.].*")
    return own_tree(tree, lambda rel: own.fullmatch(rel.rsplit("/", 1)[-1]))


def own_tree(tree, own):
    """The files of a raw tree that own(rel) accepts, a link as a copy of the
    file it names (that can be another board's)."""
    def read(rel):
        for _ in range(8):
            v = tree.get(rel)
            if not isinstance(v, tuple):
                return v
            rel = os.path.normpath(os.path.join(os.path.dirname(rel), v[1]))
        return None
    files = {rel: read(rel) for rel in tree if own(rel)}
    # A link to a file the image lacks carries no firmware.
    return {rel: v for rel, v in files.items() if v is not None}


# ---------------------------------------------------------------- the ESP side

def parse_manifest(text):
    """vendorfw manifest.txt -> {name: sha256}, LINK entries resolved.

    Accepts optional trailing `SOURCE <provenance>` metadata on FILE and LINK
    lines (recorded by the installer per file).
    """
    out, links = {}, {}
    for n, line in enumerate(text.splitlines(), 1):
        parts = line.split()
        if (
            parts
            and parts[0] == "FILE"
            and len(parts) in (4, 6)
            and parts[2] == "SHA256"
            and (len(parts) == 4 or parts[4] == "SOURCE")
        ):
            out[parts[1]] = parts[3]
        elif (
            parts
            and parts[0] == "LINK"
            and len(parts) in (3, 5)
            and (len(parts) == 3 or parts[3] == "SOURCE")
        ):
            links[parts[1]] = parts[2]
        elif line.strip():
            raise Refused(f"unreadable vendorfw manifest line {n}: {line!r}")
    for name, target in links.items():
        if target not in out:
            raise Refused(f"vendorfw manifest: {name} links to unknown {target}")
        out[name] = out[target]
    return out


def radio_in(manifest):
    """The entries of every radio firmware set this tool follows."""
    return {k: v for k, v in manifest.items()
            if k.startswith(PKG_PREFIX) or k.startswith(BT_PREFIX)
            or mt7932.owned(k) or centauri.owned(k)}


def esp_wifi_digest(esp):
    """One hash over the ESP package's radio firmware entries (names and hashes)."""
    with contextlib.suppress(OSError, Refused):
        current = radio_in(parse_manifest((pathlib.Path(esp) / "vendorfw" / "manifest.txt")
                                          .read_text("ascii")))
        return sha256("".join(f"{k} {v}\n" for k, v in sorted(current.items())).encode())
    return None


def missing_for_board(files, board, chips):
    """Names this board needs, per chip revision it has today: firmware,
    regulatory data and at least one NVRAM file."""
    missing = []
    for chip in sorted(chips):
        stem = f"{PKG_PREFIX}{chip}-pcie.apple,{board}"
        for ext in (".bin", ".clm_blob"):
            if stem + ext not in files:
                missing.append(stem + ext)
        if not any(k.startswith(stem + "-") and k.endswith(".txt") or k == stem + ".txt"
                   for k in files):
            missing.append(stem + "-*.txt")
    return missing


def board_chips(files, board):
    """Chip revisions ('4387c2') that carry this board's firmware."""
    out = set()
    for k in files:
        m = re.fullmatch(re.escape(PKG_PREFIX) + r"([0-9]{4}[a-z][0-9])-pcie\.apple," +
                         re.escape(board) + r"\.bin", k)
        if m:
            out.add(m[1])
    return out


def bt_board_names(files, board):
    """This board's Broadcom Bluetooth names ('brcm/brcmbt4387c2-apple,<board>-u.bin')."""
    pat = re.compile(re.escape(BT_PREFIX) + r"[0-9]{4}[a-z][0-9]-apple," + re.escape(board)
                     + r"(?:-[a-z])?\.(?:bin|ptb)")
    return {k for k in files if pat.fullmatch(k)}


# ---------------------------------------------------------------- radio parts
#
# A part is one radio's firmware set: where it is on the macOS volume, how it
# is converted, which vendorfw names it replaces, what this Mac needs from it,
# and how the boot after a change tells that the driver came up with it.

class Part:
    key = ""
    label = ""
    sources = ()        # (macOS directory, all_firmware prefix or None, want or None)
    probes = ()         # driver checks for the boot after a change
    always = ()         # probes that must come up even if they were down before

    def owns(self, name):
        """Whether a change replaces this vendorfw name."""
        raise NotImplementedError

    def follows(self, name):
        """Whether an owned name that differs from macOS's is a change."""
        return self.owns(name)

    def unavailable(self, macos):
        """Why macos cannot supply this part (shown to the user), or None."""
        gone = [src for src, _, _ in self.sources if not has_dir(macos.volume, src)]
        return f"no /{gone[0]}" if gone else None

    def stage(self, macos, src, dest, want):
        """Copies source src to dest; {rel: Staged | ('link', target)}."""
        return stage_tree(macos.volume, src, dest, want)

    def convert(self, staged):
        """staged: {macOS directory: local copy} -> {vendorfw name: FWFile}."""
        raise NotImplementedError

    def missing(self, new, current):
        return []

    def expect(self, new):
        """{name: sha} the unpacked firmware must match after the change."""
        return {}

    @staticmethod
    def failures():
        """(driver name or None, words): kernel log lines meaning it did not come up."""
        return ()


class BroadcomWiFi(Part):
    key, label = "wifi", "Broadcom Wi-Fi"
    sources = ((WIFI, RAW_PREFIX, None),)
    probes = ("brcmfmac", "link:brcmfmac")
    always = ("brcmfmac",)

    def __init__(self, board, chips):
        self.board, self.chips = board, chips

    def owns(self, name):
        return name.startswith(PKG_PREFIX)

    def follows(self, name):
        # An ESP can hold every board's files (from an earlier version of this
        # tool). The others are never loaded here: they go with the next
        # change, and are no reason for one.
        return re.match(rf"{re.escape(PKG_PREFIX)}[^,]*,{re.escape(self.board)}[-.]", name) is not None

    def stage(self, macos, src, dest, want):
        return wifi_board_tree(super().stage(macos, src, dest, want), self.board)

    def convert(self, staged):
        return {k: v for k, v in converted(staged[WIFI]).items() if self.follows(k)}

    def missing(self, new, current):
        return missing_for_board(new, self.board, self.chips)

    def stem(self):
        return f"{PKG_PREFIX}{sorted(self.chips)[0]}-pcie.apple,{self.board}.bin"

    def expect(self, new):
        return {self.stem(): new[self.stem()].sha} if self.stem() in new else {}

    @staticmethod
    def failures():
        return tuple((None, f) for f in FAILED)


class BroadcomBluetooth(Part):
    key, label = "bluetooth", "Broadcom Bluetooth"
    sources = ((BLUETOOTH, RAW_BT_PREFIX, None),)
    probes = ("hci:hci_bcm4377",)

    def __init__(self, board, names):
        self.board, self.names = board, names

    def owns(self, name):
        return name.startswith(BT_PREFIX)

    def follows(self, name):
        # As for Wi-Fi: hci_bcm4377 asks only for names with this board.
        return bool(bt_board_names([name], self.board))

    def stage(self, macos, src, dest, want):
        tree = super().stage(macos, src, dest, want)
        own = {f.name for chip, pair in BluetoothFWCollection(str(dest)).fwfiles.items()
               if chip.board_type == f"apple,{self.board}" for f in pair if f}
        return own_tree(tree, own.__contains__)

    def convert(self, staged):
        files = BluetoothFWCollection(str(staged[BLUETOOTH])).files()
        return {k: v for k, v in sorted(files) if self.follows(k)}

    def missing(self, new, current):
        # Every name this board loads today (firmware and PTB, per vendor).
        return sorted(n for n in self.names if n not in new)

    def expect(self, new):
        return {n: new[n].sha for n in sorted(self.names) if n.endswith(".bin") and n in new}

    @staticmethod
    def failures():
        return (("hci_bcm4377", "Unable to load firmware"), ("hci_bcm4377", "failed to load PTB"),
                ("hci_bcm4377", "Failed to load firmware"))


class MediaTekMT7932(Part):
    key, label = "mt7932", "MediaTek MT7932 Wi-Fi and Bluetooth"
    sources = ((mt7932.WIFI_DIR, None, lambda rel: rel in mt7932.WIFI_SOURCES),
               (mt7932.BT_DIR, None, lambda rel: rel.startswith("MT7932")))
    probes = ("net:mt7932-fullmac", "link:mt7932-fullmac", "hci:mt7932_bt_pcie")

    def owns(self, name):
        return mt7932.owned(name)

    def convert(self, staged):
        try:
            return dict(mt7932.MT7932FWCollection(str(staged[mt7932.WIFI_DIR]),
                                                  str(staged[mt7932.BT_DIR])).files())
        except mt7932.Invalid as e:
            raise Refused(f"the macOS MT7932 firmware does not convert: {e}")

    def missing(self, new, current):
        # Every Wi-Fi name the ESP has today, and a Bluetooth image of each
        # kind it has today.
        out = [n for n in (mt7932.OUT_PATCH, mt7932.OUT_RAM, mt7932.OUT_PPR, mt7932.OUT_CONFIG)
               if n in current and n not in new]
        for kind in ("B0", "B1"):
            if any(re.fullmatch(rf"mediatek/MT7932{kind}_OS_TypeB_.*\.bin", k) for k in current) \
                    and not any(re.fullmatch(rf"mediatek/MT7932{kind}_OS_TypeB_.*\.bin", k)
                                for k in new):
                out.append(f"mediatek/MT7932{kind}_OS_TypeB_*.bin")
        return out

    def expect(self, new):
        return {n: new[n].sha for n in (mt7932.OUT_RAM, mt7932.ALIAS_B1) if n in new}

    @staticmethod
    def failures():
        return (("mt7932-fullmac", "FIRMWARE_GATE_FAILED"),
                ("mt7932-fullmac", "local input mediatek/mt7932/IZUBA"),
                ("mt7932-fullmac", "local input mediatek/mt7932/ppr.bin"),
                ("mt7932-fullmac", "local input mediatek/mt7932/config-original.bin"),
                ("mt7932_bt_pcie", "Direct firmware load for mediatek/"))


class CentauriN1(Part):
    """The Apple N1's one FTAB image for Wi-Fi and Bluetooth (M5 and later).
    Its inputs are restore image members, not System volume files: the image
    the build identity names for this board (macOS Customer variant) and the
    board's ticket beside it, as the native installer takes them from the
    stub's restore files. all_firmware keeps them under centauri/<model>/, so
    a rebuild (asahi-fwupdate) gives the same file."""
    key, label = "centauri", "Apple N1 Wi-Fi and Bluetooth"
    VARIANT = "macOS Customer"
    BEHAVIOR = "Erase"
    SOURCE = "centauri"
    PREFIX = "centauri/"
    # The N1's Wi-Fi interface, from the T8142/T8152 or the T6050 driver. It
    # must come up after a change even where it was down before: an install
    # without N1 firmware never had it.
    NET = "net:apple_centauri|apple_centauri_t6050"
    probes = (NET,)
    always = (NET,)

    def __init__(self, model, open_zip=None, chip=None):
        self.model, self.chip = model, chip
        self.sources = ((self.SOURCE, self.PREFIX, None),)
        self.open_zip = open_zip or remotezip.RemoteZip
        self._inputs = None

    def owns(self, name):
        return centauri.owned(name)

    def inputs(self, macos):
        """(image member, ticket member) of macos's restore image for this
        board, or a reason string."""
        if self._inputs is not None:
            return self._inputs
        if not macos.url:
            return "no restore image address"
        try:
            z = self.open_zip(macos.url)
            bm = ipsw._manifest(z)
        except (remotezip.RemoteZipUnavailable, OSError) as e:
            raise NotNow(f"the macOS {macos.build} restore image cannot be read now: {e}")
        except (ipsw.IpswError, remotezip.RemoteZipError, ValueError) as e:
            raise Refused(f"the macOS {macos.build} restore image does not read: {e}")
        if bm.get("ProductBuildVersion") != macos.build:
            raise Refused(f"the restore image is {bm.get('ProductBuildVersion')}, not {macos.build}")
        # The identity the native installer's stub plan selects
        # (NativeStubFilePlan): this board, its chip, an Erase restore of the
        # macOS Customer variant. The device tree carries no board ID, so the
        # board is its device class, which must name one board ID throughout
        # the manifest, and exactly one identity may match.
        device = f"{self.model}ap"
        d = lambda v: v if isinstance(v, dict) else {}  # noqa: E731
        identities = bm.get("BuildIdentities")
        identities = [bi for bi in identities if isinstance(bi, dict)] \
            if isinstance(identities, list) else []
        same = [bi for bi in identities if d(bi.get("Info")).get("DeviceClass") == device]
        valid = lambda b: isinstance(b, str) and re.fullmatch(r"0x[0-9a-fA-F]{1,8}", b)  # noqa: E731
        if not all(valid(bi.get("ApBoardID")) for bi in same):
            raise Refused(f"the restore image names {device} without a valid board ID")
        if len({int(bi["ApBoardID"], 16) for bi in same}) > 1:
            raise Refused(f"the restore image names {device} with more than one board ID")
        chosen = [bi for bi in same if d(bi.get("Info")).get("Variant") == self.VARIANT
                  and d(bi.get("Info")).get("RestoreBehavior") == self.BEHAVIOR]
        if not chosen:
            self._inputs = "no N1 image for this board"
            return self._inputs
        if len(chosen) > 1:
            raise Refused(f"the restore image has {len(chosen)} {self.VARIANT} identities for {device}")
        identity = chosen[0]
        chip = self.chip if self.chip is not None else mac_chip()
        got = identity.get("ApChipID")
        got_chip = int(got, 16) if valid(got) else None
        if chip is None or got_chip != chip:
            raise Refused(f"the restore image's {device} identity is chip {got!r}, "
                          f"not this Mac's ({'unknown' if chip is None else hex(chip)})")
        paths = set()
        for comp, entry in d(identity.get("Manifest")).items():
            path = d(d(entry).get("Info")).get("Path")
            if isinstance(comp, str) and comp.startswith("Wireless1,") \
                    and isinstance(path, str) and path:
                paths.add(path)
        if not paths:
            self._inputs = "no N1 image for this board"
            return self._inputs
        if len(paths) > 1:
            raise Refused(f"the build identity names {len(paths)} different N1 images")
        ticket = (f"Firmware/Manifests/restore/{self.VARIANT}/centauri/"
                  + centauri.ticket_name(self.model))
        image = paths.pop()
        for member in (image, ticket):
            if member not in z.members:
                raise Refused(f"the restore image has no {member}")
        self._inputs = (z, image, ticket)
        return self._inputs

    def unavailable(self, macos):
        got = self.inputs(macos)
        return got if isinstance(got, str) else None

    def stage(self, macos, src, dest, want):
        z, image, ticket = self.inputs(macos)
        directory = pathlib.Path(dest) / self.model
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        tree = {}
        for member, name, budget in ((image, centauri.IMAGE, centauri.BUDGET),
                                     (ticket, centauri.ticket_name(self.model),
                                      centauri.TICKET_BUDGET)):
            m = z.members[member]
            if m.usize > budget:
                raise Refused(f"{member} is over its size budget")
            data = m.read(budget)
            path = directory / name
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(data)
            tree[f"{self.model}/{name}"] = Staged(str(path), len(data), sha256(data))
        return tree

    def convert(self, staged):
        got = dict(centauri.CentauriFWCollection(str(staged[self.SOURCE])).files())
        name = centauri.firmware_name(self.model)
        if name not in got:
            raise Refused(f"the restore image's N1 files do not convert to {name}")
        return {name: got[name]}

    def missing(self, new, current):
        name = centauri.firmware_name(self.model)
        return [] if name in new else [name]

    def expect(self, new):
        return {n: new[n].sha for n in new if centauri.owned(n)}

    @staticmethod
    def failures():
        return ((None, "Direct firmware load for apple/centauri/"),
                (None, "required firmware apple/centauri/"))


def radio_parts(current, board, model=None, n1=None):
    """The parts this Mac's ESP package carries today, from its vendorfw
    names and the device tree's Broadcom board; the N1 also when the device
    tree describes one (an install from before the installer wrote its
    firmware has none on the ESP)."""
    parts = []
    if board:
        chips = board_chips(current, board)
        if not chips:
            raise Refused(f"the ESP's vendorfw has no Wi-Fi firmware for this Mac's board "
                          f"({board}); reinstall the firmware with the installer")
        parts.append(BroadcomWiFi(board, chips))
        bt = bt_board_names(current, board)
        if bt:
            parts.append(BroadcomBluetooth(board, bt))
    if mt7932.OUT_RAM in current:
        parts.append(MediaTekMT7932())
    if n1 is None:
        n1 = any(centauri.owned(k) for k in current) or has_n1()
    if n1:
        model = model or mac_board()
        if model and centauri.MODEL.fullmatch(model):
            parts.append(CentauriN1(model))
    return parts


def owned_in(manifest, parts):
    return {k: v for k, v in manifest.items() if any(p.owns(k) for p in parts)}



def others_can_read(options):
    """Whether a vfat mount's options (findmnt OPTIONS) let users other than
    root read its files: vfat takes file permissions from fmask (or umask)."""
    for opt in options.split(","):
        name, _, value = opt.partition("=")
        if name in ("fmask", "umask") and value:
            try:
                return not int(value, 8) & 0o004
            except ValueError:
                return False
    return False


def find_esp(run=subprocess.run, dt=DT, root="/"):
    """(path of the system ESP, the mountpoint when this tool mounted it).
    The device tree's ESP PARTUUID unless a .builder marker says otherwise,
    else /boot/efi or /boot holding aurora or legacy m1n1, as mount_sys_esp."""
    r = pathlib.Path(root)
    uuid_val = _dt_string_raw(DT_ESP, dt)
    if uuid_val:
        try:
            uuidlib.UUID(uuid_val)
        except ValueError:
            uuid_val = None
    # LEGACY-ASAHI(2027-02-28): aura before the rename writes only the asahi, name.
    uuid = uuid_val or _dt_string_raw("chosen/asahi,efi-system-partition", dt) or ""
    builder = (r / "boot/efi/.builder").exists() or (r / "boot/.builder").exists()
    if uuid and not builder:
        dev = r / "dev/disk/by-partuuid" / uuid.lower()
        device = os.path.realpath(dev) if dev.exists() else None
        if device is None:
            p = run(["blkid", "-o", "device", "-t", f"PARTUUID={uuid}"], capture_output=True)
            out = p.stdout.decode().split() if p.returncode == 0 else []
            device = out[0] if out else None
        if device is None:
            raise Refused(f"the system ESP (PARTUUID {uuid}) was not found")
        p = run(["findmnt", "-n", "-r", "-o", "TARGET,OPTIONS", "--source", device],
                capture_output=True)
        lines = p.stdout.decode().splitlines() if p.returncode == 0 else []
        mounts = [m for m in (ln.split(" ", 1) for ln in lines if ln.strip())
                  if m[0] not in TRANSIENT_ESP_MOUNTS]
        rw = [m for m in mounts if len(m) == 2 and "rw" in m[1].split(",")]
        if rw:
            if others_can_read(rw[0][1]):
                log.warning(f"The system ESP is mounted at {rw[0][0]} with files every user "
                            "can read; the firmware package written there is readable too")
            return pathlib.Path(rw[0][0]), None
        if mounts:
            raise NotNow(f"the system ESP {device} is mounted read only at {mounts[0][0]}")
        os.makedirs(MOUNTPOINT, mode=0o700, exist_ok=True)
        p = run(["mount", "-t", "vfat", "-o", ESP_MOUNT_OPTIONS, device, MOUNTPOINT],
                capture_output=True)
        if p.returncode != 0:
            raise NotNow(f"could not mount the system ESP {device}: {p.stderr.decode().strip()}")
        return pathlib.Path(MOUNTPOINT), MOUNTPOINT
    for cand in ("boot/efi", "boot"):
        if (r / cand / "aurora").exists() or (r / cand / "m1n1").exists():
            log.warning(f"System ESP not identified in the device tree, using /{cand}")
            return r / cand, None
    raise Refused("the system ESP was not found: no aurora,efi-system-partition in the device "
                  "tree and no aurora or m1n1 directory under /boot/efi or /boot")


@contextlib.contextmanager
def system_esp(esp=None):
    if esp is not None:
        yield pathlib.Path(esp)
        return
    path, mounted = find_esp()
    try:
        yield path
    finally:
        if mounted:
            p = subprocess.run(["umount", mounted], capture_output=True)
            if p.returncode != 0:
                log.warning(f"could not unmount the system ESP at {mounted}: "
                            f"{p.stderr.decode().strip()}")


# ---------------------------------------------------------------- rebuild

def tar_entries(tree, prefix=RAW_PREFIX):
    """(TarInfo, file or None) for a raw firmware tree ({rel: bytes | Staged |
    ('link', target)}) under prefix (firmware/wifi/), directories first, as
    the installer writes them. Staged files are opened one at a time."""
    dirs = set()
    for rel in tree:
        parts = rel.split("/")[:-1]
        for i in range(1, len(parts) + 1):
            dirs.add("/".join(parts[:i]))

    def info(name, kind, mode):
        ti = tarfile.TarInfo(name)
        ti.type, ti.mode, ti.uname, ti.gname, ti.mtime = kind, mode, "root", "wheel", 0
        return ti
    yield info(prefix.rstrip("/"), tarfile.DIRTYPE, 0o755), None
    for d in sorted(dirs):
        yield info(prefix + d, tarfile.DIRTYPE, 0o755), None
    for rel in sorted(tree):
        v = tree[rel]
        if isinstance(v, tuple):
            ti = info(prefix + rel, tarfile.SYMTYPE, 0o755)
            ti.linkname = v[1]
            yield ti, None
        elif isinstance(v, Staged):
            ti = info(prefix + rel, tarfile.REGTYPE, 0o644)
            ti.size = v.size
            with open(v.path, "rb") as f:
                yield ti, f
        else:
            ti = info(prefix + rel, tarfile.REGTYPE, 0o644)
            ti.size = len(v)
            yield ti, io.BytesIO(v)


def rebuild_all_firmware(old, new, trees):
    """old all_firmware with each prefix's part replaced by its tree
    (trees: {prefix: tree}, or one tree for firmware/wifi/)."""
    if not isinstance(trees, dict) or not all(
            isinstance(k, str) and k.endswith("/")
            and (k.startswith("firmware/") or k == CentauriN1.PREFIX) for k in trees):
        trees = {RAW_PREFIX: trees}
    with tarfile.open(old, mode="r:gz") as src, tarfile.open(new, mode="w:gz") as dst:
        wrote = set()
        for m in src:
            name = m.name[2:] if m.name.startswith("./") else m.name
            prefix = next((p for p in trees
                           if name.rstrip("/") + "/" == p or name.startswith(p)), None)
            if prefix is not None:
                if prefix not in wrote:
                    for ti, fd in tar_entries(trees[prefix], prefix):
                        dst.addfile(ti, fd)
                    wrote.add(prefix)
                continue
            dst.addfile(m, src.extractfile(m) if m.isfile() else None)
        for prefix in trees:
            if prefix not in wrote:
                for ti, fd in tar_entries(trees[prefix], prefix):
                    dst.addfile(ti, fd)


def link_target(tar, m):
    """The regular file member a hard link member m names, or None.

    The target is the last member of that name before m, as tar resolves it.
    A chain of hard links is followed; a target that is missing, that is not
    a regular file (a directory, a device, a symbolic link) or that loops
    gives None."""
    seen = set()
    while m.islnk():
        want = os.path.normpath(m.linkname)
        if want in seen:
            return None
        seen.add(want)
        target = None
        for c in tar.members:
            if c is m:
                break
            if os.path.normpath(c.name) == want:
                target = c
        if target is None:
            return None
        m = target
    return m if m.isfile() else None


def member_data(tar, m):
    """The data of a file member of tar, or None. A hard link member (the
    installer writes the copies of a file as hard links) reads as its target,
    as tar extracts it; one whose target is not a regular file in the archive
    (missing, a directory or symbolic link, a loop) reads as None, a file the
    archive lacks."""
    if m.islnk():
        target = link_target(tar, m)
        if target is None:
            log.info(f"{m.name}: hard link to {m.linkname}, which is not a file in the archive")
            return None
        m = target
    if m.isfile():
        f = tar.extractfile(m)
        if f is not None:
            return f.read()
    return None


def raw_tree(all_fw, prefix):
    """{rel: sha256 | 'link:'+target} of all_firmware's prefix part."""
    out = {}
    with tarfile.open(all_fw, mode="r:gz") as tar:
        for m in tar:
            name = m.name[2:] if m.name.startswith("./") else m.name
            if not name.startswith(prefix) or m.isdir():
                continue
            rel = name[len(prefix):]
            if m.issym():
                out[rel] = "link:" + m.linkname
                continue
            data = member_data(tar, m)
            if data is not None:
                out[rel] = sha256(data)
    return out


def raw_extract(all_fw, prefix, dest):
    """Writes all_firmware's prefix part under dest as stage_tree lays out a
    macOS directory: files, and links that stay inside the tree. A hard link
    member is written as a regular copy of its target (member_data)."""
    dest = pathlib.Path(dest)
    dest.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tarfile.open(all_fw, mode="r:gz") as tar:
        for m in tar:
            name = m.name[2:] if m.name.startswith("./") else m.name
            if not name.startswith(prefix) or m.isdir():
                continue
            rel = name[len(prefix):].split("/")
            if any(c in ("", ".", "..") or "\0" in c for c in rel):
                continue
            path = dest.joinpath(*rel)
            if m.issym() and (m.linkname.startswith("/") or ".." in m.linkname.split("/")):
                continue
            data = None if m.issym() else member_data(tar, m)
            if not m.issym() and data is None:
                continue
            path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            # A later member of the same name wins, as tar extracts it.
            if path.is_symlink() or path.is_file():
                path.unlink()
            if m.issym():
                os.symlink(m.linkname, path)
            else:
                with open(path, "xb") as f:
                    f.write(data)


def raw_converts_to(all_fw, part, new, tmp):
    """Whether all_firmware's raw trees for part convert to new ({name: sha}).

    all_firmware holds the raw trees a later conversion on Linux rebuilds
    vendorfw from, so this is the property that matters, not byte equality
    with the macOS directory: the installer took its trees from the Recovery
    image, which leaves out files no converter reads (the UART and USB
    Bluetooth .hex/.dfu/.msf images, for one).

    A raw tree that does not read or convert (a damaged archive, a member
    the converter chokes on) does not give new either: False, and the
    update rebuilds all_firmware from the macOS tree, which did convert."""
    if not part.sources or not all(prefix for _, prefix, _ in part.sources):
        return True
    staged = {}
    try:
        for n, (src, prefix, _) in enumerate(part.sources):
            staged[src] = pathlib.Path(tmp) / f"raw-{part.key}-{n}"
            raw_extract(all_fw, prefix, staged[src])
    except (OSError, EOFError, tarfile.TarError, zlib.error) as e:
        log.info(f"all_firmware's raw {part.label} trees do not read: {e}")
        return False
    try:
        got = part.convert(staged)
    except Exception as e:
        # The converter took the macOS tree a moment ago, so whatever it
        # raises here is about all_firmware's copy.
        log.info(f"all_firmware's raw {part.label} trees do not convert: {e!r}")
        return False
    return {k: v.sha for k, v in got.items()} == new


def owned_bytes(vendorfw, owns):
    """Bytes of the owned files' data in vendorfw's firmware.tar (links are free)."""
    with tarfile.open(pathlib.Path(vendorfw) / "firmware.tar") as tar:
        return sum(m.size for m in tar.getmembers() if m.isreg() and owns(m.name))


def files_bytes(files):
    """Bytes of files' data as FWPackage stores it (one copy per content)."""
    return sum(len(f.data) for f in {f.sha: f for f in files.values()}.values())


ESP_ALL_FIRMWARE_RELS = (
    "aurora/all_firmware.tar.gz",
    "asahi/all_firmware.tar.gz",
)
ALL_FIRMWARE_PATH_FILE = "all_firmware.path"


def esp_all_firmware(esp):
    """Return the ESP's all_firmware.tar.gz path: prefer aurora/, fall back to legacy asahi/."""
    esp = pathlib.Path(esp)
    aurora_fw = esp / "aurora" / "all_firmware.tar.gz"
    asahi_fw = esp / "asahi" / "all_firmware.tar.gz"
    if aurora_fw.is_file():
        return aurora_fw
    if asahi_fw.is_file():
        # LEGACY-ASAHI(2027-02-28): older installs keep all_firmware.tar.gz under asahi/.
        return asahi_fw
    if (esp / "aurora").is_dir() and not (esp / "asahi").is_dir():
        return aurora_fw
    return asahi_fw


def leftovers(esp):
    """The <path>.new copies an interrupted commit (or a cleanup that failed
    after the swap) left on the ESP. Only commit writes them, and the next
    commit replaces them, so their space is free for the next change."""
    esp = pathlib.Path(esp)
    return [p for p in (
        esp / "vendorfw.new",
        esp / "aurora" / "all_firmware.tar.gz.new",
        esp / "asahi" / "all_firmware.tar.gz.new",
    ) if os.path.lexists(p)]


def check_idle(esp):
    """Never guess a missing transaction from loose ESP files. Older versions
    left duplicate .new copies; preserve these privately before reclaiming space."""
    if any(os.path.lexists(esp / (rel + ".old")) for rel in SLOTS):
        raise Transient("unclaimed .old firmware; inspect the previous transaction")
    paths = leftovers(esp)
    if paths:
        raw = esp_all_firmware(esp)
        staged = snapshot(esp, ".new")
        vendor = esp / "vendorfw.new"
        if (set(paths) != {vendor, raw.with_name(raw.name + ".new")}
                or not raw.is_file() or staged[str(raw.relative_to(esp))] != file_sha256(raw)
                or not esp_archive(esp) or fingerprint(vendor / "firmware.cpio") != esp_archive(esp)
                or fingerprint(vendor / "manifest.txt") != fingerprint(esp / VENDOR / "manifest.txt")):
            raise Transient("unrecognized firmware staging files; preserve them for review")
        # A partial legacy vendor copy may have an unfinished tar, but it
        # must not contain foreign files or a different set of extras.
        if (not (vendor / "firmware.tar").is_file()
                or package_extras(vendor) != package_extras(esp / VENDOR)):
            raise Transient("unrecognized vendor staging files; preserve them for review")


def preserve_legacy(esp, root):
    check_idle(esp)
    paths = leftovers(esp)
    saved = pathlib.Path(tempfile.mkdtemp(prefix="interrupted-", dir=root))
    for path in paths:
        copy_verified(path, saved / path.name)
        if fingerprint(path, path == paths[0]) != fingerprint(saved / path.name, path == paths[0]):
            raise Transient("incomplete copy of previous firmware staging files")
    sync_dir(root)
    for path in paths:
        remove(path)
        sync_dir(path.parent)


def free_space(esp):
    """Free bytes on the ESP, counting the space leftovers hold."""
    st = os.statvfs(esp)
    return st.f_bavail * st.f_frsize + sum(
        tree_size(p) for p in leftovers(esp) if not p.is_symlink())


def require_space(esp, need):
    if free_space(esp) < need:
        raise NoSpace(need)


def raw_wifi(all_fw):
    """{rel: sha256 | 'link:'+target} of all_firmware's firmware/wifi/."""
    return raw_tree(all_fw, RAW_PREFIX)


def tree_digest(tree):
    return {rel: ("link:" + v[1]) if isinstance(v, tuple) else
            v.sha if isinstance(v, Staged) else sha256(v) for rel, v in tree.items()}


def rebuild_vendorfw(old_dir, new_dir, files, owns=None):
    """vendorfw with the names owns() accepts (brcm/brcmfmac* by default)
    replaced by files ({name: FWFile}) and every other file kept with its
    mode, in update_firmware's order (the radios first)."""
    owns = owns or (lambda name: name.startswith(PKG_PREFIX))
    kept = []
    with tarfile.open(pathlib.Path(old_dir) / "firmware.tar") as tar:
        for m in tar.getmembers():
            if m.isdir() or owns(m.name):
                continue
            src = m
            while src.islnk():
                src = tar.getmember(src.linkname)
            kept.append((m.name, FWFile(m.name, tar.extractfile(src).read()), src.mode))
    pkg = FWPackage(str(new_dir))
    pkg.add_files(files.items())
    for name, data, mode in kept:
        pkg.add_file(name, data, mode=mode)
    pkg.close()


def package_extras(vendorfw):
    """Files in vendorfw/ besides the package itself (u-boot/...): {rel: sha}.

    Ignores macOS AppleDouble (._*) and .DS_Store metadata files created when
    macOS writes to the FAT32 ESP.
    """
    out = {}
    for parent, _, names in os.walk(vendorfw):
        for n in names:
            if n.startswith("._") or n == ".DS_Store":
                continue
            full = os.path.join(parent, n)
            rel = os.path.relpath(full, vendorfw)
            if rel not in ("firmware.tar", "firmware.cpio", "manifest.txt"):
                out[rel] = file_sha256(full)
    return out


def tar_modes(path):
    with tarfile.open(path) as tar:
        out = {}
        for m in tar.getmembers():
            src = m
            while src.islnk():
                src = tar.getmember(src.linkname)
            if not m.isdir():
                out[m.name] = src.mode
        return out


def check_package(old_dir, new_dir, files, owns=None):
    """Refuse unless the new package keeps every old file outside the
    replaced set by path, hash and mode and holds exactly the new set."""
    owns = owns or (lambda name: name.startswith(PKG_PREFIX))
    old = parse_manifest((pathlib.Path(old_dir) / "manifest.txt").read_text("ascii"))
    new = parse_manifest((pathlib.Path(new_dir) / "manifest.txt").read_text("ascii"))
    lost = [k for k in sorted(old) if not owns(k) and new.get(k) != old[k]]
    old_m = tar_modes(pathlib.Path(old_dir) / "firmware.tar")
    new_m = tar_modes(pathlib.Path(new_dir) / "firmware.tar")
    lost += [k for k in sorted(old_m) if not owns(k) and k in old and new_m.get(k) != old_m[k]]
    old_x, new_x = package_extras(old_dir), package_extras(new_dir)
    lost += [k for k in sorted(old_x) if new_x.get(k) != old_x[k]]
    if lost:
        raise Refused(f"the rebuilt vendorfw would lose or change {len(lost)} other file(s): "
                      + ", ".join(lost[:6]) + (" ..." if len(lost) > 6 else ""))
    want = {k: v.sha for k, v in files.items()}
    if {k: v for k, v in new.items() if owns(k)} != want:
        raise Refused("the rebuilt vendorfw does not hold exactly the converted set")
    with tarfile.open(pathlib.Path(new_dir) / "firmware.tar") as tar:
        for name, digest in want.items():
            m = tar.getmember(name)
            while m.islnk():
                m = tar.getmember(m.linkname)
            if sha256(tar.extractfile(m).read()) != digest:
                raise Refused(f"firmware.tar disagrees with its manifest: {name}")
    if not (pathlib.Path(new_dir) / "firmware.cpio").is_file():
        raise Refused("the rebuilt vendorfw has no firmware.cpio")


# ---------------------------------------------------------------- commit

AT_FDCWD, RENAME_EXCHANGE = -100, 2


def exchange(a, b):
    """Atomically swap two paths on one filesystem; False when the kernel or
    filesystem cannot (nothing changed)."""
    if not sys.platform.startswith("linux"):
        return False
    try:
        fn = ctypes.CDLL(None, use_errno=True).renameat2
    except (OSError, AttributeError):
        return False
    fn.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    fn.restype = ctypes.c_int
    if fn(AT_FDCWD, os.fsencode(a), AT_FDCWD, os.fsencode(b), RENAME_EXCHANGE) == 0:
        return True
    e = ctypes.get_errno()
    if e in (errno.EINVAL, errno.ENOSYS, errno.EOPNOTSUPP, errno.ENOTSUP):
        return False
    raise OSError(e, os.strerror(e), str(a))


# Only private state authorizes recovery. The ESP supplies bytes, never paths
# or a decision about which generation to trust. Include the inactive raw
# location and unchanged files too, even for a vendor-only update.
VENDOR = "vendorfw"
SLOTS = (*ESP_ALL_FIRMWARE_RELS, VENDOR)


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def move(src, dst):
    os.rename(src, dst)
    sync_dir(dst.parent)


def fingerprint(path, directory=False, depth=0):
    """One bounded identity per slot, including empty directories and extras."""
    if depth > 64:
        raise Transient(f"unexpected nesting under {path}")
    try:
        mode = path.lstat().st_mode
    except FileNotFoundError:
        return None
    if not directory and stat.S_ISREG(mode):
        return file_sha256(path)
    if not directory or not stat.S_ISDIR(mode):
        raise Transient(f"unexpected file type at {path}; check the firmware transaction")
    h = hashlib.sha256()
    for child in sorted(path.iterdir()):
        is_dir = stat.S_ISDIR(child.lstat().st_mode)
        digest = fingerprint(child, is_dir, depth + 1)
        if digest is None:
            raise Transient(f"{child} disappeared during the firmware check")
        h.update(os.fsencode(child.name) + b"\0" + bytes([is_dir]) + bytes.fromhex(digest))
    return h.hexdigest()


def snapshot(esp, suffix=""):
    for rel in ESP_ALL_FIRMWARE_RELS:
        parent = (esp / rel).parent
        if parent.is_symlink() or (parent.exists() and not parent.is_dir()):
            raise Transient(f"unexpected raw firmware directory {parent}")
    return {rel: fingerprint(esp / (rel + suffix), rel == VENDOR) for rel in SLOTS}


def seal(record):
    # Detect a damaged record. Trust comes from the private state directory.
    return sha256(json.dumps(record, sort_keys=True).encode())


def check_entry(esp, entry):
    if not isinstance(entry, dict) or entry.get("schema") != 1 or entry.get("check") != seal(
            {k: v for k, v in entry.items() if k != "check"}):
        raise Unbound("incomplete or legacy rebind record; preserve the backup and inspect both archives")
    valid_paths = [[VENDOR]] + [[rel, VENDOR] for rel in ESP_ALL_FIRMWARE_RELS]
    if (entry.get("paths") not in valid_paths
            or not {"previous", "digest", "cpio", "pin"} <= entry.keys()
            or not isinstance(entry.get("done"), dict)
            or not isinstance(entry.get("backup"), str)
            or not isinstance(entry.get("saved"), str)
            or any(not isinstance(entry.get(k), dict) or set(entry[k]) != set(SLOTS)
                   for k in ("before", "after"))):
        raise Unbound("invalid firmware transaction")
    done = entry["done"]
    if done.get("result") == "updated" or done.get("pending") is not None:
        check_pending(done.get("pending"))
    if entry.get("esp") != str(esp.resolve()):
        raise Unbound("the pending firmware change belongs to another ESP")
    backup = pathlib.Path(entry["backup"])
    if not private_backup(backup) or fingerprint(backup, True) != entry["saved"]:
        raise Unbound("firmware recovery backup changed or is missing; leaving the ESP alone")


def private_backup(path):
    if (not path.is_absolute() or not path.name.startswith(BACKUP_PREFIX)
            or path.resolve() != path or not path.is_dir()):
        return False
    for directory in (path, path.parent):
        info = directory.stat()
        if info.st_uid != os.getuid() or info.st_mode & 0o022:
            return False
    return True


def helper_required(entry):
    # Older journals cannot distinguish an optional helper from one without a pin.
    return entry.get("helper_required") is not False or entry["pin"] is not None


def checked_pin(esp, entry, out, run):
    sb = secure_boot(esp, out, run, required=helper_required(entry))
    return read_pin(sb[1]) if sb else None


def check_generation(esp, entry, made, out=print, run=subprocess.run):
    check_entry(esp, entry)
    expected = entry["after" if made else "before"]
    if snapshot(esp) != expected:
        raise Unbound("the ESP firmware is not the one this tool built or checked; keep the backup")
    digest = entry["digest" if made else "previous"]
    check_vendorfw(esp / VENDOR, "sha256:" + (digest or entry["cpio"]))
    pin = checked_pin(esp, entry, out, run)
    if pin != entry["pin"] and not (made and entry["pin"] and digest and pin == "sha256:" + digest):
        raise Unbound("the secure boot pin changed during firmware recovery")
    return digest


def transaction(esp, pairs, backup, digest, done, pin, helper_required):
    if not private_backup(backup):
        raise Transient("untrusted firmware backup directory")
    before = snapshot(esp)
    after = dict(before)
    for src, cur in pairs:
        rel = str(cur.relative_to(esp))
        if rel not in SLOTS or before[rel] is None:
            raise Transient(f"missing or unexpected firmware destination {cur}")
        after[rel] = fingerprint(src, rel == VENDOR)
        if after[rel] is None:
            raise Transient(f"missing staged firmware {src}")
    paths = [str(cur.relative_to(esp)) for _, cur in pairs]
    previous = esp_archive(esp)
    if not previous:
        raise Transient("missing previous firmware.cpio")
    check_vendorfw(esp / VENDOR, pin if pin is not None else "sha256:" + previous)
    cpio = file_sha256(pairs[-1][0] / "firmware.cpio")
    check_vendorfw(pairs[-1][0], "sha256:" + (digest or cpio))
    check_idle(esp)
    # A trusted backup must describe the very same pair, including a raw
    # archive that did not change. Never infer a vendor-only rollback from a
    # missing raw backup made by this version.
    if done.get("result") == "updated":
        for _, cur in pairs:
            if fingerprint(backup / cur.name, cur.name == VENDOR) != before[str(cur.relative_to(esp))]:
                raise Transient("the ESP changed while backing up firmware")
        done["rollback"] = {"backup": str(backup), "before": before, "after": after, "paths": paths}
    fsync_tree(backup)
    sync_dir(backup.parent)
    entry = dict(schema=1, esp=str(esp.resolve()), before=before, after=after,
                 backup=str(backup), saved=fingerprint(backup, True), pin=pin,
                 helper_required=helper_required,
                 previous=previous, digest=digest, cpio=cpio, done=done,
                 paths=paths)
    entry["check"] = seal(entry)
    return entry


def reconcile(esp, entry, out, run=subprocess.run, *, recover=False):
    """Validate every slot before touching any. Roll forward only from a
    complete staged pair. A cut before the first rename leaves the old pair."""
    check_entry(esp, entry)
    live, new, old = (snapshot(esp, suffix) for suffix in ("", ".new", ".old"))
    before, after = entry["before"], entry["after"]
    made = live != before or live == after
    if live not in (before, after):
        # Neither a missing sibling nor a reversed pair is a valid prefix
        # of the raw-first commit. Both generations must still be present.
        seen_old = False
        for rel in entry["paths"]:
            a, b = before[rel], after[rel]
            if a == b:
                continue
            if seen_old and live[rel] != a:
                raise Unbound("firmware swap order is inconsistent")
            seen_old = live[rel] != b
            if new[rel] is None and old[rel] is None:
                raise Unbound(f"missing recovery copy for {rel}")
    if (not recover or entry.get("published")) and live != after:
        raise Unbound("the ESP firmware is not the one this tool built or checked")
    target, other = (after, before) if made else (before, after)
    repairs, cleanup = [], []
    for rel in SLOTS:
        cur = esp / rel
        staged, saved = esp / (rel + ".new"), esp / (rel + ".old")
        a, b = before[rel], after[rel]
        layout = live[rel], new[rel], old[rel]
        if layout == (target[rel], None, None):
            continue
        if rel not in entry["paths"]:
            raise Unbound(f"unexpected firmware change at {cur}")
        if layout == (target[rel], other[rel], None):
            cleanup.append(staged)
        elif made and layout == (b, None, a):
            cleanup.append(saved)
        elif made and layout == (None, b, a):
            repairs.append((staged, cur))
            cleanup.append(saved)
        elif made and layout == (a, b, None):
            repairs.extend([(cur, saved), (staged, cur)])
            cleanup.append(saved)
        else:
            raise Unbound(f"missing, mixed or unrelated firmware at {cur}; preserve the recovery copies")
    if repairs:
        if checked_pin(esp, entry, out, run) != entry["pin"]:
            raise Unbound("the secure boot pin changed before firmware recovery")
        for src, dst in repairs:
            move(src, dst)
    digest = check_generation(esp, entry, made, out, run)
    # A process may have died between rename and the corresponding sync.
    if recover:
        for rel in entry["paths"]:
            sync_dir((esp / rel).parent)
    for path in cleanup:
        remove(path)
        sync_dir(path.parent)
    return made, digest


def swap_in(new, cur, swap=exchange):
    """Put new at cur; the old content ends at new. Returns an undo."""
    old = pathlib.Path(str(cur) + ".old")
    if os.path.lexists(old):
        raise Transient(f"{old} is in the way; move it aside first")
    if swap(new, cur):
        sync_dir(cur.parent)
    else:
        move(cur, old)
        try:
            move(new, cur)
        except OSError:
            # A failed directory sync may follow a successful rename.
            if not os.path.lexists(cur):
                move(old, cur)
            raise
        move(old, new)

    def undo():
        move(cur, old)
        move(new, cur)
        move(old, new)
    return undo


def fsync_tree(path):
    path = pathlib.Path(path)
    items = [path] if path.is_file() else \
        [pathlib.Path(p) / n for p, _, ns in os.walk(path) for n in ns]
    for f in items:
        fd = os.open(f, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)

    if path.is_dir():
        for directory, _, _ in os.walk(path, topdown=False):
            sync_dir(directory)
    sync_dir(path.parent)


def tree_hashes(path):
    path = pathlib.Path(path)
    if path.is_file():
        return {"": file_sha256(path)}
    return {os.path.relpath(os.path.join(p, n), path): file_sha256(os.path.join(p, n))
            for p, _, ns in os.walk(path) for n in ns}


def copy_verified(src, dst):
    src, dst = pathlib.Path(src), pathlib.Path(dst)
    if src.is_dir():
        # File data only: the ESP (vfat) refuses most metadata changes.
        for parent, _, names in os.walk(src):
            target = dst / os.path.relpath(parent, src)
            target.mkdir(parents=True, exist_ok=False)
            for name in names:
                shutil.copyfile(os.path.join(parent, name), target / name)
    else:
        shutil.copyfile(src, dst)
    fsync_tree(dst)
    if tree_hashes(src) != tree_hashes(dst):
        raise Transient(f"the copy at {dst} does not match {src}")


def remove(path):
    path = pathlib.Path(path)
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    elif path.exists() or path.is_symlink():
        path.unlink()


def tree_size(path):
    path = pathlib.Path(path)
    if path.is_file():
        return path.stat().st_size
    return sum(os.path.getsize(os.path.join(p, n)) for p, _, ns in os.walk(path) for n in ns)


def commit(esp, pairs, backup, swap=exchange, *, entry=None):
    """The Fedora refresh helper also calls this for one vendor-only swap."""
    esp = pathlib.Path(esp)
    staging = [(src, pathlib.Path(str(cur) + ".new"), cur) for src, cur in pairs]
    if entry is None and len(pairs) != 1:
        raise Transient("a paired firmware change requires a durable intent")
    if any(os.path.lexists(esp / (rel + suffix)) for suffix in (".old", ".new") for rel in SLOTS):
        raise Transient("unexpected firmware staging files; check the previous transaction")
    if entry is None:
        src, new, cur = staging[0]
        if os.path.lexists(new) or os.path.lexists(str(cur) + ".old"):
            raise Transient("unexpected staging files for the single firmware swap")
        original = fingerprint(cur, src.is_dir())
    undo = []
    try:
        for src, new, _ in staging:
            copy_verified(src, new)
        if entry is not None:
            check_generation(esp, entry, False)
            for _, new, cur in staging:
                rel = str(cur.relative_to(esp))
                if fingerprint(new, rel == VENDOR) != entry["after"][rel]:
                    raise Transient(f"staged firmware changed at {new}")
        for _, new, cur in staging:
            undo.append(swap_in(new, cur, swap))
    except Exception as e:
        # Do not blindly undo a rename that may have succeeded before an
        # error. Only unwind whole, recognized swaps, in reverse order.
        if entry is not None:
            live = snapshot(esp)
            expected = dict(entry["before"])
            for rel in entry["paths"][:len(undo)]:
                expected[rel] = entry["after"][rel]
            staged = snapshot(esp, ".new")
            if live != expected or any(snapshot(esp, ".old").values()) or any(
                    staged[rel] != entry["before" if i < len(undo) else "after"][rel]
                    for i, rel in enumerate(entry["paths"])):
                raise Transient(f"interrupted firmware swap ({e}); preserve {backup}") from e
            for restore in reversed(undo):
                restore()
            check_generation(esp, entry, False)
            for _, new, _ in staging:
                remove(new)
                sync_dir(new.parent)
            raise Transient(f"the swap failed and was undone, the ESP is unchanged: {e}") from e
        raise Transient(f"interrupted firmware swap ({e}); preserve {backup}") from e
    if entry is not None:
        reconcile(esp, entry, print)
    else:
        src, new, cur = staging[0]
        if (fingerprint(cur, src.is_dir()) != fingerprint(src, src.is_dir())
                or fingerprint(new, src.is_dir()) != original):
            raise Transient(f"the published package changed; preserve {backup}")
        remove(new)
        sync_dir(cur.parent)


# ---------------------------------------------------------------- secure boot

def secure_boot(esp, out=print, run=subprocess.run, *, required=False):
    """(aurora-secboot, its status) when it is set up for this ESP, else None."""
    tool = shutil.which(SECBOOT)
    if not tool:
        if required:
            raise Unbound("aurora-secboot unavailable; keeping the pending rebind")
        return None
    try:
        st = json.loads(run([tool, "status", "--json"], check=True, capture_output=True,
                            text=True).stdout)
    except (OSError, subprocess.CalledProcessError, ValueError) as e:
        raise Transient(f"aurora-secboot status failed ({e})") from e
    if required and (not isinstance(st, dict) or type(st.get("config_present")) is not bool):
        raise Unbound("aurora-secboot configuration status unknown")
    if not st.get("config_present"):
        return None
    try:
        same = os.path.samefile(st["esp"], esp)
    except (KeyError, OSError):
        same = False
    if not same:
        if required:
            raise Unbound("aurora-secboot did not confirm the pending ESP")
        log.warning(f"aurora-secboot uses another ESP ({st.get('esp')}); its vendor firmware pin is "
                    "left alone")
        out(f"aurora-secboot uses another ESP ({st.get('esp')}); its vendor firmware pin is left alone")
        return None
    return tool, st


def read_pin(st):
    """aurora-secboot's vendor firmware pin (sha256:<digest> or none, or
    whatever the file holds), or None when nothing is pinned."""
    try:
        return (pathlib.Path(st["key_dir"]) / SECBOOT_PIN).read_text().strip()
    except FileNotFoundError:
        return None


def cpio_files(data):
    """{name: (mode, bytes)} of the files in a newc archive, hard links
    resolved; directories are left out and anything else is refused."""
    entries, bodies, off = [], {}, 0
    while True:
        off = (off + 3) & ~3
        head = data[off:off + 110]
        if len(head) < 110 or head[:6] not in (b"070701", b"070702"):
            raise Refused("firmware.cpio is not a newc archive")
        try:
            f = [int(head[6 + 8 * i:14 + 8 * i], 16) for i in range(13)]
            name = data[off + 110:off + 110 + f[11] - 1].decode("ascii")
        except ValueError:
            raise Refused("firmware.cpio has a malformed header") from None
        ino, mode, size = f[0], f[1], f[6]
        off = (off + 110 + f[11] + 3) & ~3
        if name == "TRAILER!!!":
            return {n: (m, bodies[i]) for n, i, m in entries}
        body = data[off:off + size]
        if len(body) != size:
            raise Refused("firmware.cpio is truncated")
        off += size
        if stat.S_ISDIR(mode):
            continue
        if not stat.S_ISREG(mode):
            raise Refused(f"firmware.cpio holds {name}, which is not a file")
        # A hard link's data is in one of its entries; the others are empty.
        if size or ino not in bodies:
            bodies[ino] = body
        entries.append((name, ino, mode & 0o777))


def tar_files(path):
    """{name: (mode, bytes)} of firmware.tar's files, hard links resolved."""
    out = {}
    with tarfile.open(path) as tar:
        for m in tar.getmembers():
            if m.isdir():
                continue
            src, hops = m, 0
            while src.islnk() and hops < 64:
                src, hops = tar.getmember(src.linkname), hops + 1
            if not src.isfile():
                raise Refused(f"firmware.tar holds {m.name}, which is not a file")
            out[m.name] = (src.mode & 0o777, tar.extractfile(src).read())
    return out


def check_vendorfw(vendorfw, pin):
    """Refuse unless vendorfw/ is the package aurora-secboot's pin names:
    firmware.cpio, the only part a signed boot uses, has the pinned digest,
    and firmware.tar and manifest.txt, which a rebuild keeps files from,
    hold what it holds. Returns the digest."""
    vendorfw = pathlib.Path(vendorfw)
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", pin or ""):
        raise Refused(f"aurora-secboot's vendor firmware pin is {pin or 'empty'!r}, not an archive digest: "
                      "signed boots trust no archive, so a new one needs the owner to remove the pin")
    try:
        data = (vendorfw / "firmware.cpio").read_bytes()
    except OSError as e:
        raise Refused(f"cannot read {vendorfw / 'firmware.cpio'}: {e}") from e
    if "sha256:" + sha256(data) != pin:
        raise Refused(f"{vendorfw / 'firmware.cpio'} is not the archive aurora-secboot's pin names: "
                      "signed boots refuse it, and nothing is built on it")
    files = cpio_files(data)
    _, manifest = files.pop("vendorfw/.vendorfw.manifest", (None, None))
    try:
        if manifest is None or (vendorfw / "manifest.txt").read_bytes() != manifest:
            raise Refused(f"{vendorfw / 'manifest.txt'} is not the manifest in the pinned firmware.cpio")
        if {f"vendorfw/{k}": v for k, v in tar_files(vendorfw / "firmware.tar").items()} != files:
            raise Refused(f"{vendorfw / 'firmware.tar'} does not hold what the pinned firmware.cpio holds")
    except (OSError, KeyError, tarfile.TarError) as e:
        raise Refused(f"{vendorfw} does not read as the pinned package: {e}") from e
    return sha256(data)


def rebind_secure_boot(esp, digest, out=print, run=subprocess.run, *, required=False):
    """Make aurora-secboot's pin and UKIs name the archive this tool put on
    the ESP: digest is its firmware.cpio's, as built or checked here, or
    None for one nothing checked.

    A signed boot unpacks only the vendorfw/firmware.cpio whose digest its
    UKI command line carries (aurora.vendorfw=), and aurora-secboot takes
    that digest from the pin in its key directory, which is the only source
    of truth: the pin follows a change only to an archive built from checked
    files (the restore image's, and those of the pinned package), and only
    when the ESP holds exactly that archive. Then each UKI is rebuilt, as
    kernel-install does; otherwise the next signed boot refuses the radio
    firmware and the boot check puts the previous files back."""
    try:
        sb = secure_boot(esp, out, run, required=required)
    except Transient as e:
        raise Unbound(f"{e}; signed boots refuse the ESP's new vendor firmware until its pin and "
                      f"UKIs follow it") from e
    if sb is None:
        return
    tool, st = sb
    pin = pathlib.Path(st["key_dir"]) / SECBOOT_PIN
    if read_pin(st) is not None:
        if digest is None:
            raise Unbound(f"the restored vendor firmware was backed up without a secure boot pin to check "
                          f"it against, so it is not pinned: signed boots refuse it until the owner removes "
                          f"{pin} and rebuilds the UKIs")
        try:
            on_esp = file_sha256(pathlib.Path(esp) / "vendorfw" / "firmware.cpio")
        except OSError as e:
            on_esp = f"unreadable ({e})"
        if on_esp != digest:
            raise Unbound("the ESP's firmware.cpio is not the one this tool built or checked, so it is not "
                          "pinned: signed boots refuse it")
        partial = pin.with_name(f".{SECBOOT_PIN}.new")
        try:
            fd = os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                f.write(f"sha256:{digest}\n")
                f.flush()
                os.fsync(f.fileno())
            os.replace(partial, pin)
            sync_dir(pin.parent)
        except OSError as e:
            raise Unbound(f"could not pin the ESP's new vendor firmware in {pin} ({e}); signed boots "
                          f"refuse it until the pin and UKIs follow it") from e
        out(f"Pinned the new vendor firmware for secure boot in {pin}")
    for kver in [u["kernel"] for u in st.get("ukis", []) if u.get("kernel")]:
        # kernel-install's step: it builds the UKI and, on the secure path,
        # the boot loader copy too.
        if run([tool, "hook", "add", kver]).returncode:
            raise Unbound(f"the UKI of {kver} was not rebuilt; signed boots refuse the ESP's new "
                          f"vendor firmware until 'aurora-secboot hook add {kver}' succeeds")


# Keep the transaction until the complete generation is durable and the
# pin and UKIs have followed it. The hook may need to run again on restart.

def esp_archive(esp):
    """The digest of the ESP's vendorfw/firmware.cpio, or None."""
    try:
        return file_sha256(pathlib.Path(esp) / "vendorfw" / "firmware.cpio")
    except OSError:
        return None


def publish(esp, pairs, backup, swap, entry, state_dir, out):
    state = read_state(state_dir)
    done = entry["done"]
    if "rebind" in state:
        # A hand revert can supersede a failed hook only on a complete pair.
        if done["result"] != "reverted by hand":
            raise Unbound("finish the pending firmware change first")
        reconcile(esp, state["rebind"], out)
    check_entry(esp, entry)
    state["rebind"] = entry
    write_state(state, state_dir)
    if leftovers(esp):
        preserve_legacy(esp, backup.parent)
    commit(esp, pairs, backup, swap, entry=entry)
    check_generation(esp, entry, True, out)
    if read_state(state_dir) != state:
        raise Unbound("firmware intent changed during publication")
    # A subsequent failed hook must never turn into an apparent cancellation.
    completed = {k: v for k, v in entry.items() if k != "check"}
    completed["published"] = True
    completed["check"] = seal(completed)
    if done["result"] == "updated":
        state = {}
    write_state(dict(apply_fields(state, done), rebind=completed), state_dir)
    if done["result"] == "updated":
        prune_backups(backup.parent, current=backup)
    bind(esp, entry["digest"], state_dir, out)


def apply_fields(state, fields):
    for k, v in fields.items():
        if v is None:
            state.pop(k, None)
        else:
            state[k] = v
    return state


def bind(esp, digest, state_dir=None, out=print, run=subprocess.run):
    """rebind_secure_boot, then clear the "rebind" entry that the caller
    wrote with its change. On failure the entry stays for the next run."""
    st = read_state(state_dir)
    entry = st.get("rebind")
    if check_generation(esp, entry, True, out, run) != digest:
        raise Unbound("requested pin differs from the firmware transaction")
    rebind_secure_boot(esp, digest, out, run, required=helper_required(entry))
    check_generation(esp, entry, True, out, run)
    if read_state(state_dir) != st:
        raise Unbound("firmware state changed during binding")
    del st["rebind"]
    write_state(st, state_dir)


def resume_rebind(esp, state, state_dir=None, out=print, run=subprocess.run):
    """Finish an interrupted or failed rebind before anything else. A boot
    check still pending starts again at the next boot, since this boot may
    have used a UKI that named the previous archive. Returns the state."""
    esp = pathlib.Path(esp)
    if state != read_state(state_dir):
        raise Unbound("firmware state changed before recovery")
    if "rebind" not in state:
        check_idle(esp)
        return state
    entry = state["rebind"]
    out("Finishing the last radio firmware change")
    made, digest = reconcile(esp, entry, out, run, recover=True)
    if read_state(state_dir) != state:
        raise Unbound("firmware state changed before binding")
    rebind_secure_boot(esp, digest, out, run, required=helper_required(entry))
    check_generation(esp, entry, made, out, run)
    state = read_state(state_dir)
    if state.get("rebind") != entry:
        raise Unbound("firmware state changed during recovery")
    if made:
        if entry["done"].get("result") == "updated":
            state = {}
        apply_fields(state, entry["done"])
    # One write: clearing the retry record and restarting the boot check
    # must land together, or an interruption between two writes would let
    # this boot (which may have used the stale UKI) pass the check.
    if state.get("pending"):
        mark_staged(state["pending"])
    state.pop("rebind", None)
    write_state(state, state_dir)
    return state


# ---------------------------------------------------------------- state

def unique_fields(items):
    fields = dict(items)
    if len(fields) != len(items):
        raise ValueError("duplicate firmware state field")
    return fields


def read_state(state_dir=None):
    state_dir = state_dir or STATE_DIR
    path = pathlib.Path(state_dir) / "state.json"
    try:
        for item in (path.parent, path):
            info = item.lstat()
            if (info.st_uid != os.getuid() or info.st_mode & 0o022
                    or not (stat.S_ISREG if item == path else stat.S_ISDIR)(info.st_mode)):
                raise Unbound("unexpected ownership, permissions or type in firmware state")
        with path.open("rb") as f:
            data = f.read(STATE_LIMIT + 1)
        if len(data) <= STATE_LIMIT:
            state = json.loads(data, object_pairs_hook=unique_fields)
            if isinstance(state, dict):
                if "pending" in state:
                    check_pending(state["pending"])
                return state
    except FileNotFoundError:
        return {}
    except (ValueError, RecursionError, OSError) as e:
        raise Unbound(f"cannot read firmware state: {e}") from e
    raise Unbound("malformed or oversized firmware state")


STATE_LIMIT = 1 << 20


def write_state(state, state_dir=None):
    d = pathlib.Path(state_dir or STATE_DIR)
    d.mkdir(mode=0o700, parents=True, exist_ok=True)
    # Durable before it counts: the record of a change to the ESP must
    # survive a power loss that the ESP change itself survives.
    data = json.dumps(state, indent=1, sort_keys=True) + "\n"
    if len(data) > STATE_LIMIT:
        raise Unbound("firmware state is too large")
    with tempfile.NamedTemporaryFile(mode="w", dir=d, delete=False) as f:
        tmp = f.name
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, d / "state.json")
    sync_dir(d)
    sync_dir(d.parent)


def prune_backups(backup_root, keep=KEEP_BACKUPS, current=None):
    with contextlib.suppress(OSError):
        olds = sorted(p for p in pathlib.Path(backup_root).iterdir()
                      if p.name.startswith(BACKUP_PREFIX) and p.is_dir())
        for p in olds[:-keep] if keep else olds:
            if p != current:
                shutil.rmtree(p, ignore_errors=True)


# ---------------------------------------------------------------- update

def plan(esp, macos=None, board=None, out=print):
    """What update would do: a dict with the chosen macOS and this Mac's
    radio parts. Raises Refused."""
    esp = pathlib.Path(esp)
    vendorfw, all_fw = esp / "vendorfw", esp_all_firmware(esp)
    for p in (vendorfw / "manifest.txt", vendorfw / "firmware.tar", vendorfw / "firmware.cpio"):
        if not p.is_file():
            raise Refused(f"{p} is missing; this does not look like an Aurora system ESP")
    manifest = parse_manifest((vendorfw / "manifest.txt").read_text("ascii"))
    parts = radio_parts(manifest, board)
    if not parts:
        raise Refused("the ESP's vendorfw has no radio firmware this tool follows")
    if macos is None:
        macos = restore_image()[0]
    out(f"Source: {macos.describe()}")
    return {"esp": esp, "vendorfw": vendorfw, "all_fw": all_fw, "macos": macos,
            "manifest": manifest, "parts": parts, "board": board,
            "current": owned_in(manifest, parts)}


def has_dir(vol, path):
    try:
        return vol.resolve(path)[1] == 4
    except apfs_ro.ApfsError:
        return False


def update(esp, macos=None, board=None, dry_run=False, backup_root=None,
           state_dir=None, out=print, swap=exchange, probe=None, log_text=None):
    """Returns "identical", "dry-run" or "updated", or raises Refused/NotNow."""
    check_idle(pathlib.Path(esp))
    if "rebind" in read_state(state_dir):
        raise Unbound("finish the pending firmware change first")
    backup_root = pathlib.Path(backup_root or BACKUP_ROOT)
    p = plan(esp, macos, board, out)
    esp, vendorfw, all_fw, macos = p["esp"], p["vendorfw"], p["all_fw"], p["macos"]
    # The rebuild keeps every other file of the ESP's package, so on the
    # secure path that package must be the one aurora-secboot pinned.
    sb = secure_boot(esp, out)
    pin = read_pin(sb[1]) if sb else None
    if pin is not None:
        check_vendorfw(vendorfw, pin)
    with tempfile.TemporaryDirectory(prefix="aurora-wifi-firmware-") as tmp:
        tmp = pathlib.Path(tmp)
        parts, files, trees, same, raw_same = [], {}, {}, True, True
        has_raw = all_fw.is_file()
        for part in p["parts"]:
            gone = part.unavailable(macos)
            if gone:
                out(f"{part.label}: macOS {macos.build} has {gone}; "
                    f"the ESP's files stay")
                continue
            staged = {}
            for n, (src, prefix, want) in enumerate(part.sources):
                staged[src] = tmp / f"{part.key}-{n}"
                tree = part.stage(macos, src, staged[src], want)
                if prefix and has_raw:
                    trees[prefix] = tree
            new = part.convert(staged)
            missing = part.missing(new, p["current"])
            if missing:
                raise Refused(f"macOS {macos.build}'s {part.label} firmware lacks what this Mac "
                              f"loads: " + ", ".join(missing))
            cur = {k: v for k, v in p["current"].items() if part.follows(k)}
            part_same = cur == {k: v.sha for k, v in new.items()}
            same = same and part_same
            out(f"{part.label}: ESP {len(cur)} files, macOS {len(new)} files"
                + (" (the same)" if part_same else ""))
            for name, fw in sorted(part.expect(new).items()):
                out(f"  {name}: ESP {p['current'].get(name, 'none')[:16]}  macOS {fw[:16]}")
            if has_raw and any(prefix for _, prefix, _ in part.sources):
                raw_same = raw_same and raw_converts_to(
                    all_fw, part, {k: v.sha for k, v in new.items()}, tmp)
            parts.append(part)
            files.update(sorted(new.items()))
        if not parts:
            raise Refused(f"macOS {macos.build} ships none of the radio firmware on the ESP")
        owns = lambda name: any(part.owns(name) for part in parts)  # noqa: E731
        if same and raw_same:
            out(f"The ESP already holds macOS {macos.build}'s radio firmware. Nothing to do.")
            return "identical"

        # The ESP must take a second vendorfw (and all_firmware, when its raw
        # trees change) beside the current one before the swap. Refuse before
        # building anything when even the new vendorfw cannot fit: the current
        # package plus the converted set's growth in both firmware.tar and
        # firmware.cpio. all_firmware is left to the exact check below, as
        # its new size is only known once it is built (a newer macOS can ship
        # fewer files). This floor stays under that check's need: tar and cpio
        # headers move it by kilobytes, the check adds 4 MiB.
        growth = files_bytes(files) - owned_bytes(vendorfw, owns)
        require_space(esp, max(0, tree_size(vendorfw) + 2 * growth))

        staged = tmp / "vendorfw"
        staged.mkdir()
        rebuild_vendorfw(vendorfw, staged, files, owns)
        check_package(vendorfw, staged, files, owns)
        built = file_sha256(staged / "firmware.cpio")
        new_fw = tmp / "all_firmware.tar.gz"
        if not raw_same:
            try:
                rebuild_all_firmware(all_fw, new_fw, trees)
            except (EOFError, gzip.BadGzipFile, tarfile.TarError, zlib.error) as e:
                # Its other members (fud_firmware, ...) cannot be carried over.
                raise Refused(f"{all_fw} does not read ({e}); the ESP's files stay") from e
            for prefix, tree in trees.items():
                if raw_tree(new_fw, prefix) != tree_digest(tree):
                    raise Refused("the rebuilt all_firmware does not hold exactly the macOS tree")
        if not dry_run:
            # The drivers that are up now must be up after the change.
            probe = probe or radio_probe
            optional = [x for part in parts for x in part.probes if x not in part.always]
            text = (log_text if log_text is not None else kernel_log()) if optional else ""
            required = sorted({x for part in parts for x in part.always}
                              | {x for x in optional if probe(x, text)})
        require_space(esp, tree_size(staged) + (0 if raw_same else new_fw.stat().st_size)
                      + (4 << 20))
        out("Check passed: the rebuilt vendorfw keeps every other file by path, hash and mode "
            "and holds exactly the converted set.")
        if dry_run:
            out(f"Dry run: would back up to {backup_root}/{BACKUP_PREFIX}<time>-<id> and replace "
                + ("" if raw_same else f"{all_fw.relative_to(esp)} and ")
                + "vendorfw/. Nothing was changed.")
            return "dry-run"

        os.makedirs(backup_root, mode=0o700, exist_ok=True)
        backup = pathlib.Path(tempfile.mkdtemp(
            prefix=time.strftime(BACKUP_PREFIX + "%Y%m%d-%H%M%S-"), dir=backup_root))
        if not raw_same:
            copy_verified(all_fw, backup / "all_firmware.tar.gz")
            (backup / ALL_FIRMWARE_PATH_FILE).write_text(str(all_fw.relative_to(esp)) + "\n")
        copy_verified(vendorfw, backup / "vendorfw")
        if pin is not None:
            # Checked against it above; a revert re-pins only a backup that matches.
            (backup / SECBOOT_PIN).write_text(pin + "\n")
        out(f"Backed up the ESP files to {backup}")
        pairs = ([] if raw_same else [(new_fw, all_fw)]) + [(staged, vendorfw)]
        expect = {}
        for part in parts:
            expect.update(part.expect(files))
        record = {"build": macos.build, "version": macos.version, "board": macos.board,
                  "device": macos.device,
                  "volume": macos.volume.name, "result": "updated", "tool": tool_digest(),
                  "parts": [part.key for part in parts],
                  "pending": {"backup": str(backup), "expect": expect, "probes": required,
                              "parts": [part.key for part in parts]}}
        mark_staged(record["pending"])
        entry = transaction(esp, pairs, backup, built, record, pin, sb is not None)
        publish(esp, pairs, backup, swap, entry, state_dir, out)
        out(f"Done: macOS {macos.build}'s radio firmware is on the ESP and loads at the next boot. "
            f"The previous files are in {backup}.")
        return "updated"


# ---------------------------------------------------------------- verify / revert

def boot_id():
    with contextlib.suppress(OSError, ValueError):
        raw = pathlib.Path("/proc/sys/kernel/random/boot_id").read_text().strip()
        ident = uuidlib.UUID(raw)
        if ident.version == 4 and str(ident) == raw.lower():
            return str(ident)
    return None


def kernel_log(run=subprocess.run):
    for cmd in (["journalctl", "-k", "-b", "0", "--no-pager", "-o", "cat"], ["dmesg"]):
        try:
            p = run(cmd, capture_output=True, text=True, errors="replace")
        except OSError:
            continue
        if p.returncode == 0 and p.stdout:
            return p.stdout
    return ""


def unpacked(name, roots=("/run/aurora-firmware/vendorfw", "/lib/firmware/vendor",
                          "/usr/lib/firmware/vendor")):
    for r in roots:
        f = pathlib.Path(r) / name
        if f.is_file():
            return file_sha256(f)
    return None


HCIGETDEVINFO = 0x800448D3   # _IOR('H', 211, int)
HCI_UP = 1


def hci_up(index):
    """Whether HCI device index is up (setup done, firmware running); None
    when this Python cannot ask."""
    try:
        s = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_RAW, socket.BTPROTO_HCI)
    except (AttributeError, OSError):
        return None
    with s:
        # struct hci_dev_info: dev_id u16, name[8], bdaddr[6], flags u32, ...
        buf = bytearray(struct.pack("<H", index) + bytes(126))
        try:
            fcntl.ioctl(s.fileno(), HCIGETDEVINFO, buf, True)
        except OSError:
            return None
        return bool(struct.unpack_from("<I", buf, 16)[0] & HCI_UP)


def radio_probe(name, text, sys_root=None, up=hci_up):
    """brcmfmac: it reported a running firmware. net:<driver>: a network
    interface of that driver exists (<driver> may list alternatives, a|b). link:<driver>: one is associated
    (operstate up). hci:<driver>: a Bluetooth controller of that driver is up."""
    if name == "brcmfmac":
        return UP.search(text) is not None
    kind, _, driver = name.partition(":")
    drivers = driver.split("|")     # any of these drivers
    root = pathlib.Path(sys_root or SYS) / "class" / {"net": "net", "link": "net",
                                                     "hci": "bluetooth"}[kind]
    with contextlib.suppress(OSError):
        for dev in sorted(root.iterdir()):
            if os.path.basename(os.path.realpath(dev / "device" / "driver")) not in drivers:
                continue
            if kind == "net":
                return True
            if kind == "link":
                with contextlib.suppress(OSError):
                    if (dev / "operstate").read_text().strip() == "up":
                        return True
                continue
            m = re.fullmatch(r"hci([0-9]+)", dev.name)
            if m:
                state = up(int(m[1]))
                return True if state is None else state
    return False


PART_TYPES = {cls.key: cls for cls in (BroadcomWiFi, BroadcomBluetooth, MediaTekMT7932, CentauriN1)}


def failure(text, keys):
    """The first kernel log words that say one of these parts did not come up."""
    lines = text.splitlines()
    for key in keys:
        for driver, words in PART_TYPES[key].failures():
            for line in lines:
                if words in line and (driver is None or driver in line):
                    return words
    return None


def check_pending(pending):
    def text(value):
        return isinstance(value, str) and bool(value.strip()) and "\x00" not in value

    if not isinstance(pending, dict) or not text(pending.get("backup")):
        raise Unbound("invalid pending firmware record")
    expect = pending.get("expect")
    if isinstance(expect, str) and text(pending.get("name")):  # older single-file record
        expect = {pending["name"]: expect}
    parts = pending.get("parts", ["wifi"])
    probes = pending.get("probes", ["brcmfmac"])
    count = pending.get("unlinked", 0)
    if (not isinstance(expect, dict) or not expect
            or any(not text(k) or not text(v) or not re.fullmatch(r"[0-9a-f]{64}", v)
                   for k, v in expect.items())
            or not isinstance(parts, list) or not parts or not all(map(text, parts))
            or not isinstance(probes, list) or not all(map(text, probes))
            or type(count) is not int or not 0 <= count < LINK_BOOTS
            or (pending.get("boot_id") is not None and not text(pending["boot_id"]))
            or type(pending.get("await_boot", False)) is not bool):
        raise Unbound("invalid pending firmware check; preserving the backup")


def mark_staged(pending):
    pending["boot_id"] = boot_id()
    if pending["boot_id"] is None:
        pending["await_boot"] = True
    else:
        pending.pop("await_boot", None)


def staged_this_boot(pending):
    current = boot_id()
    if pending.get("await_boot") and not (current and pending.get("boot_id")):
        return True
    return bool(current) and pending.get("boot_id") == current


def verify(state, esp, out=print, log_text=None, wait=VERIFY_WAIT, sleep=time.sleep,
           unpacked_sha=unpacked, swap=exchange, state_dir=None, probe=None):
    """The first boot after a change: did the drivers come up with the new
    firmware? "ok", "reverted" or "waiting" (still the boot that changed it,
    or only Wi-Fi has not associated yet: LINK_BOOTS boots have to agree)."""
    if "pending" not in state:
        return "ok"
    pend = state["pending"]
    check_pending(pend)
    current = boot_id()
    # The first readable ID may still belong to the publication boot.
    # Record it without charging a retry and wait for a distinct boot.
    if pend.get("await_boot") and not (current and pend.get("boot_id")):
        if current:
            pend["boot_id"] = current
            write_state(state, state_dir)
        out("Boot ID unavailable at publication or verification; keeping firmware pending "
            "until a different boot can be confirmed.")
        return "waiting"
    if current and pend.get("boot_id") == current:
        return "waiting"
    probe = probe or radio_probe
    expect = pend.get("expect") or {}
    if isinstance(expect, str):     # a change made by an earlier version: one Wi-Fi file
        expect = {pend["name"]: expect}
    required = pend.get("probes", ["brcmfmac"])
    keys = [k for k in pend.get("parts", ["wifi"]) if k in PART_TYPES]
    got = {name: unpacked_sha(name) for name in expect}
    deadline = time.monotonic() + wait
    while True:
        text = log_text() if callable(log_text) else (log_text if log_text is not None else kernel_log())
        bad = failure(text, keys)
        up = {x: probe(x, text) for x in required}
        if all(up.values()) or bad or time.monotonic() >= deadline:
            break
        sleep(3)
    down = [x for x, ok in up.items() if not ok]
    if got == expect and not down and not bad:
        fw = UP.search(text)
        out(f"The drivers came up with macOS {state.get('build')}'s firmware"
            + (f": {fw[1]} version {fw[3]}" if fw else f" ({', '.join(required)})"))
        state.pop("pending", None)
        state["result"] = "verified"
        if fw:
            state["firmware"] = fw[3]
        state["esp_wifi"] = esp_wifi_digest(esp)
        write_state(state, state_dir)
        return "ok"
    unlinked = pend.get("unlinked", 0) + 1
    if got == expect and not bad and all(x.startswith("link:") for x in down) \
            and not CONNECT_FAILED.search(text):
        if not current:
            out("Wi-Fi has not connected. Boot ID unavailable; leaving the retry count unchanged.")
            return "waiting"
        if unlinked < LINK_BOOTS:
            pend.pop("await_boot", None)
            pend.update(unlinked=unlinked, boot_id=current)
            write_state(state, state_dir)
            out(f"The drivers came up with macOS {state.get('build')}'s firmware, but Wi-Fi has not "
                f"connected (start {unlinked} of {LINK_BOOTS}). Keeping it; the next start checks again.")
            return "waiting"
    why = (f"the kernel reported '{bad}'" if bad else
           "the unpacked firmware is not the one put on the ESP" if got != expect else
           f"{', '.join(down)} did not come up within {wait} s")
    out(f"The new radio firmware did not come up ({why}); putting the previous files back.")
    done = {"pending": None, "result": "reverted", "refused_build": state.get("build"),
            "refused_version": state.get("version")}
    revert(esp, pathlib.Path(pend["backup"]), out=out, swap=swap, state_dir=state_dir, done=done)
    return "reverted"


def backup_field(path):
    # Both the raw path and the saved pin are short ASCII lines.
    if not path.is_file():
        raise Refused(f"invalid firmware backup metadata at {path}")
    try:
        with path.open("rb") as f:
            line = f.read(129)
        if len(line) > 128:
            raise Refused(f"oversized firmware backup metadata at {path}")
        return line.decode("ascii").strip()
    except UnicodeError as e:
        raise Refused(f"invalid firmware backup metadata at {path}") from e


def legacy_remainder(raw, prefixes):
    """Bound converter input and hash the members rebuild_all_firmware preserves."""
    digest = hashlib.sha256()
    budget = STAGE_BUDGET
    with tarfile.open(raw, "r:gz") as archive:
        for item in archive:
            name = item.name.removeprefix("./")
            if name.startswith(prefixes) or name.rstrip("/") + "/" in prefixes:
                if item.isdir():
                    continue
                if any(c in ("", ".", "..") for c in name.split("/")):
                    raise Refused("ambiguous legacy raw firmware path")
                if item.issym() and not item.linkname.startswith("/") and ".." not in item.linkname.split("/"):
                    continue
                src = link_target(archive, item)
                if src is None or src.size > budget:
                    raise Refused("invalid or oversized legacy raw firmware")
                budget -= src.size
                continue
            # Members outside the replaced trees must still agree in order,
            # name, mode, link target and contents.
            digest.update(json.dumps([name, item.type.hex(), item.mode, item.linkname, item.size]).encode())
            if item.isfile():
                with archive.extractfile(item) as f:
                    digest.update(hashlib.file_digest(f, "sha256").digest())
        # tar iteration can stop before gzip verifies the trailer.
        for block in iter(lambda: archive.fileobj.read(65536), b""):
            if block.strip(b"\0"):
                raise Refused("unexpected data after the legacy firmware archive")
    return digest.digest()


def legacy_generation(vendor, raw, parts):
    """Check actual package bytes and convert the entire historical radio set.

    Older releases wrote every board, newer ones only the selected board.
    Filtering to today's board could overlook a substituted archive or an
    addition from a subsequent Fedora refresh.
    """
    manifest = parse_manifest((vendor / "manifest.txt").read_text("ascii"))
    files = {k: (mode, sha256(data)) for k, (mode, data) in tar_files(vendor / "firmware.tar").items()}
    if {k: digest for k, (_, digest) in files.items()} != manifest:
        raise Refused("legacy firmware package disagrees with its manifest")
    other = dict(files)
    converters = {
        "wifi": (RAW_PREFIX, WiFiFWCollection, lambda k: k.startswith(PKG_PREFIX)),
        "bluetooth": (RAW_BT_PREFIX, BluetoothFWCollection, lambda k: k.startswith(BT_PREFIX)),
        "centauri": (CentauriN1.PREFIX, centauri.CentauriFWCollection, centauri.owned),
    }
    if raw is not None and any(part not in converters for part in parts):
        raise Refused("no converter for the legacy raw firmware")
    rest = legacy_remainder(raw, tuple(converters[k][0] for k in parts)) if raw else None
    for part in parts:
        if part == "mt7932" and raw is None:
            other = {k: v for k, v in other.items() if not mt7932.owned(k)}
            continue
        if part not in converters:
            raise Refused("unknown legacy firmware part")
        prefix, collection, owns = converters[part]
        expected = {k: v for k, v in manifest.items() if owns(k)}
        other = {k: v for k, v in other.items() if not owns(k)}
        if raw is None:
            continue
        with tempfile.TemporaryDirectory(prefix="aurora-rollback-") as tmp:
            raw_extract(raw, prefix, tmp)
            got = {k: v.sha for k, v in collection(tmp).files()}
        if not expected or got != expected:
            raise Refused(f"legacy raw firmware does not match vendorfw for {part}")
    return manifest, (other, package_extras(vendor), rest)


def check_rollback(state, entry):
    """A missing archive and marker are not evidence of a vendor-only update."""
    backup, paths = entry["backup"], entry["paths"]
    pending = state.get("pending") or {}
    if not isinstance(pending, dict) or (pending and pending.get("backup") != backup):
        raise Refused("the selected backup does not belong to the pending firmware change")
    live, saved = entry["before"], entry["after"]
    if "rollback" in state:
        expected = {"backup": backup, "before": saved, "after": live}
        receipt = state["rollback"]
        if receipt == dict(expected, paths=paths):
            return
        # The first paired receipts recorded both slots but omitted the path list.
        changed = [rel for rel in ESP_ALL_FIRMWARE_RELS if live[rel] != saved[rel]]
        if receipt == expected and paths == changed + [VENDOR]:
            return
        raise Unbound("the backup or current firmware no longer matches the recorded pair")

    # A legacy backup lacks hashes. Require a known update and independently
    # verify both generations before allowing the older files to replace live ones.
    if pending and live == saved:
        raise Refused("the legacy backup duplicates the live generation")
    parts = pending.get("parts")
    if not pending and entry["done"].get("result") == "reverted by hand" and len(paths) == 2:
        # Standalone Wi-Fi backups predate pending state and the path marker.
        parts = ["wifi"]
    elif (not isinstance(parts, list) or not parts or parts != state.get("parts")
          or len(parts) > len(PART_TYPES) or not all(isinstance(k, str) for k in parts)
          or len(set(parts)) != len(parts)):
        raise Refused("unknown legacy firmware update; preserve the backup")
    if len(paths) == 1 and any(live[rel] is not None for rel in ESP_ALL_FIRMWARE_RELS):
        if parts != [MediaTekMT7932.key]:
            raise Refused("cannot establish a vendor-only rollback with live raw firmware; "
                          "preserve the backup and check the missing raw archive and path")
    esp, backup = pathlib.Path(entry["esp"]), pathlib.Path(backup)
    raw = esp / paths[0] if len(paths) == 2 else None
    if raw and parts == [MediaTekMT7932.key]:
        raise Refused("inconsistent vendor-only MT7932 rollback")
    try:
        current, live_other = legacy_generation(esp / VENDOR, raw, parts)
        previous, saved_other = legacy_generation(backup / VENDOR, backup / raw.name if raw else None, parts)
    except Refused:
        raise
    except Exception as e:
        raise Refused(f"cannot validate the legacy firmware pair: {e}") from e
    expect = pending.get("expect")
    if pending and (not isinstance(expect, dict) or not expect
                    or any(current.get(k) != v for k, v in expect.items())):
        raise Refused("live firmware disagrees with the pending update")
    # A vendor-only MT7932 update also creates aliases of the versioned images.
    added = current.keys() - previous.keys()
    if parts == [MediaTekMT7932.key]:
        if not all(mt7932.owned(k) for k in expect):
            raise Refused("inconsistent vendor-only MT7932 rollback")
        for alias, prefix in ((mt7932.ALIAS_B0, "mediatek/MT7932B0_"),
                              (mt7932.ALIAS_B1, "mediatek/MT7932B1_"),
                              (mt7932.ALIAS_PTX, "mediatek/MT7932_PTB_")):
            if any(k.startswith(prefix) and v == current.get(alias) for k, v in current.items()):
                added.discard(alias)
    if live_other != saved_other or (not raw and added):
        raise Refused("legacy rollback would change unrelated firmware or lose added files")


def revert(esp, backup=None, out=print, swap=exchange, backup_root=None, state_dir=None, done=None):
    """Put a backup's files back; returns the restored archive's checked
    digest, or None. An isolated backup root may also host standalone state."""
    if done is None:
        done = {"pending": None, "result": "reverted by hand"}
        if state_dir is None and backup_root is not None:
            state_dir = backup_root
    backup_root = backup_root or BACKUP_ROOT
    esp = pathlib.Path(esp)
    if backup is None:
        olds = sorted(p for p in pathlib.Path(backup_root).iterdir()
                      if p.name.startswith(BACKUP_PREFIX) and p.is_dir()) \
            if pathlib.Path(backup_root).is_dir() else []
        if not olds:
            raise Refused(f"no radio firmware backup in {backup_root}")
        backup = olds[-1]
    backup = pathlib.Path(backup)
    if not private_backup(backup):
        raise Refused("invalid radio firmware backup")
    raw = backup / "all_firmware.tar.gz"
    marker = backup / ALL_FIRMWARE_PATH_FILE
    for child in backup.iterdir():
        if child.name not in (raw.name, marker.name, VENDOR, SECBOOT_PIN):
            raise Refused(f"unexpected firmware backup entry {child}")
    fingerprint(backup, True)
    pairs = []
    if raw.exists() and not raw.is_file():
        raise Refused("invalid raw firmware backup")
    if marker.exists() and not raw.is_file():
        raise Refused("the backup is missing its raw firmware archive")
    if raw.is_file():
        dst = esp_all_firmware(esp)
        if marker.exists():
            if backup_field(marker) != str(dst.relative_to(esp)):
                raise Refused("raw firmware backup path does not match the active archive")
        elif sum((esp / rel).is_file() for rel in ESP_ALL_FIRMWARE_RELS) != 1:
            raise Refused("ambiguous raw firmware backup path")
        pairs.append((raw, dst))
    if not (backup / "vendorfw" / "manifest.txt").is_file():
        raise Refused(f"{backup} holds no vendorfw")
    # The secure boot pin the backup was checked against when it was made:
    # restore only what still matches it. A backup without one is restored
    # but not pinned (rebind_secure_boot).
    restored = None
    if (backup / SECBOOT_PIN).exists():
        restored = check_vendorfw(backup / "vendorfw", backup_field(backup / SECBOOT_PIN))
    pairs.append((backup / "vendorfw", esp / "vendorfw"))
    sb = secure_boot(esp, out)
    pin = read_pin(sb[1]) if sb else None
    entry = transaction(esp, pairs, backup, restored, done, pin, sb is not None)
    check_rollback(read_state(state_dir), entry)
    publish(esp, pairs, backup, swap, entry, state_dir, out)
    out(f"Restored the ESP's radio firmware files from {backup}; they load at the next boot.")
    return restored


# ---------------------------------------------------------------- main

def status(esp, board, out=print):
    vendorfw = pathlib.Path(esp) / "vendorfw" / "manifest.txt"
    manifest = parse_manifest(vendorfw.read_text("ascii")) if vendorfw.is_file() else {}
    out(f"Broadcom board: {board or 'none'}")
    with contextlib.suppress(Refused):
        for part in radio_parts(manifest, board):
            names = sorted(k for k in manifest if part.owns(k))
            out(f"{part.label}: {len(names)} files on the ESP")
            shown = part.expect({k: FWFile(k, b"") for k in names}) or {}
            for name in sorted(shown):
                out(f"  {name}: ESP {manifest[name][:16]}; unpacked: "
                    f"{(unpacked(name) or 'none')[:16]}")
    text = kernel_log()
    up = UP.search(text)
    if board:
        out(f"Running Wi-Fi firmware: {up[1]} {up[3]} ({up[2]})" if up
            else "Running Wi-Fi firmware: not reported")
    for x in ("hci:hci_bcm4377", "net:mt7932-fullmac", "hci:mt7932_bt_pcie", CentauriN1.NET):
        if radio_probe(x, text):
            out(f"Up: {x}")
    out(f"Source: the macOS {os_fw_version() or '(unknown)'} restore image for {mac_board() or '(unknown)'}")
    st = read_state()
    if st:
        out("Last run: " + json.dumps(st, sort_keys=True))


_TOOL = None


def tool_digest():
    """sha256 of the code that decides a refusal or a match: this file,
    apfs_ro and the asahi_firmware modules loaded, so a fixed or newer tool
    checks again."""
    global _TOOL
    if _TOOL is None:
        files = {"aurora_wifi_firmware": __file__, "restore-images.json": ipsw.CATALOG}
        files.update((n, m.__file__) for n, m in list(sys.modules.items())
                     if (n == "asahi_firmware" or n.startswith("asahi_firmware."))
                     and getattr(m, "__file__", None))
        h = hashlib.sha256()
        for name in sorted(files):
            h.update(f"{name} {file_sha256(files[name])}\n".encode())
        _TOOL = h.hexdigest()
    return _TOOL


def remembered(error):
    """Whether a boot remembers this refusal: only what the same inputs and
    the same tool give again. A copy or swap that failed (Transient) is
    tried again at the next boot."""
    return isinstance(error, Refused) and not isinstance(error, Transient)


def refusal(error, macos, esp):
    """What a refused boot remembers: the reason, and the inputs that decide
    it (the macOS build, the ESP's radio set and this tool's code) so an
    unchanged Mac does not read, convert and stage the same trees at every
    boot."""
    return {"build": macos.build, "device": macos.device, "board": macos.board, "version": macos.version,
            "esp_wifi": esp_wifi_digest(esp),
            "tool": tool_digest(), "reason": str(error), "need": getattr(error, "need", None)}


def source_key():
    """What decides the source, read without the network: this Mac's board
    and its stub firmware version. (None, None) when either is unknown."""
    board, version = mac_board(), os_fw_version()
    return (board, version) if board and version else (None, None)


def same_source(record, key):
    return bool(record) and key[0] is not None and (record.get("board"), record.get("version")) == key


def refusal_stands(refused, key, esp):
    """True while nothing a remembered refusal depended on has changed: the
    same board and stub firmware version (so the same restore image), the
    same ESP radio set, the same tool and,
    for a lack of space, still too little free space on the ESP (counting
    what an earlier run's leftovers hold, which the next try removes)."""
    if not same_source(refused, key) \
            or not refused.get("esp_wifi") or refused["esp_wifi"] != esp_wifi_digest(esp) \
            or refused.get("tool") != tool_digest():
        return False
    need = refused.get("need")
    if need is None:
        return True
    return free_space(esp) < need


def wait_for_network():
    """Request the distribution's usual boot wait only when we need it."""
    # Type=exec has already finished the start job. Do not displace a
    # conflicting job (e.g. shutdown). As with Wants=, the actual probe or
    # image read decides the outcome if the target cannot be started.
    try:
        subprocess.run(["systemctl", "--no-ask-password", "--job-mode=fail",
                        "start", "network-online.target"], check=False)
    except OSError as e:
        log.warning("Could not request network startup: %s", e)


def main(argv=None):
    ap = argparse.ArgumentParser(prog="aurora-wifi-firmware", description=__doc__.split("\n\n")[0])
    ap.add_argument("cmd", nargs="?", default="update",
                    choices=["status", "check", "update", "boot", "revert"])
    ap.add_argument("--esp", help="the system ESP (default: the one the device tree names)")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args(argv)
    logging.basicConfig(level=logging.INFO if a.verbose else logging.WARNING,
                        format="%(name)s: %(message)s")
    if os.geteuid() != 0:
        print("aurora-wifi-firmware: run as root", file=sys.stderr)
        return 1
    try:
        board = wifi_board()
        with system_esp(a.esp) as esp:
            if a.cmd == "status":
                status(esp, board)
                return 0
            if a.cmd == "revert":
                # The boot unit leaves this macOS build alone from now on;
                # `update` (or a newer macOS) brings it back.
                st = read_state()
                done = {"result": "reverted by hand", "pending": None,
                        "refused_build": st.get("build"), "refused_version": st.get("version")}
                revert(esp, done=done)
                return 0
            state = read_state()
            if a.cmd in ("boot", "update"):
                recovering = "rebind" in state
                state = resume_rebind(esp, state)
                if a.cmd == "boot" and recovering and state.get("pending"):
                    print("Firmware recovery finished; checking the drivers on a later boot.")
                    return 0
            waited = False
            if a.cmd == "boot":
                # Preserve the full association window before a rollback.
                pending = state.get("pending") or {}
                if any(p.startswith("link:") for p in pending.get("probes", [])) and \
                        not staged_this_boot(pending):
                    wait_for_network()
                    waited = True
                if verify(state, esp) == "waiting":
                    return 0
                state = read_state()
            manifest = esp / "vendorfw" / "manifest.txt"
            if manifest.is_file() and not radio_parts(
                    parse_manifest(manifest.read_text("ascii")), board):
                print("The ESP holds no Wi-Fi or Bluetooth firmware this tool follows; "
                      "nothing to do.")
                return 0
            # At boot, everything that decides the outcome is known without the
            # network: the source is the restore image of this board and stub
            # firmware version, so a pair already checked against this ESP
            # package by this tool (and its catalog) needs no second read. A
            # new stub firmware, ESP package or tool reads the image once.
            key = source_key()
            if a.cmd == "boot" and same_source(state, key) \
                    and state.get("result") in ("verified", "identical") \
                    and not state.get("pending") \
                    and state.get("esp_wifi") and state.get("esp_wifi") == esp_wifi_digest(esp) \
                    and state.get("tool") == tool_digest():
                print(f"The ESP holds the macOS {key[1]} restore image's radio firmware "
                      f"({state.get('build')}, checked before). Nothing to do.")
                return 0
            if a.cmd == "boot" and refusal_stands(state.get("refused"), key, esp):
                why = state["refused"].get("reason", "")
                print(f"The macOS {key[1]} restore image's radio firmware was refused for this ESP "
                      f"before ({why}); nothing changed since (run 'aurora-wifi-firmware update' "
                      f"to try again).")
                return 1
            if a.cmd == "boot" and same_source(state, key) and key[1] == state.get("refused_version"):
                why = "was put back by hand" if state.get("result") == "reverted by hand" \
                    else "did not come up here before"
                print(f"The macOS {key[1]} restore image's radio firmware {why}; keeping the current "
                      f"files (run 'aurora-wifi-firmware update' to use it).")
                return 0
            if a.cmd == "boot" and not waited:
                wait_for_network()
            found = restore_image()
            try:
                r = update(esp, found[0], board, dry_run=a.cmd == "check")
            except Refused as e:
                if remembered(e) and a.cmd in ("boot", "update"):
                    write_state(dict(state, refused=refusal(e, found[0], esp)))
                raise
            if r == "identical" and a.cmd != "check":
                write_state(dict(state, build=found[0].build, version=found[0].version, board=found[0].board,
                                 device=found[0].device, volume=found[0].volume.name,
                                 result="verified" if state.get("result") == "verified"
                                 and state.get("build") == found[0].build else "identical",
                                 esp_wifi=esp_wifi_digest(esp), tool=tool_digest(),
                                 refused_build=None, refused_version=None, refused=None))
            return 0
    except Unbound as e:
        print(f"Secure boot: {e}", file=sys.stderr)
        return 1
    except Refused as e:
        print(f"Refused: {e}", file=sys.stderr)
        return 1
    except NotNow as e:
        print(f"Not now: {e}", file=sys.stderr)
        return 2
    except apfs_ro.ApfsError as e:
        print(f"Not now: the restore image's System volume could not be read: {e}", file=sys.stderr)
        return 2
    except (ipsw.IpswUnavailable, ipsw.aea_ro.AeaUnavailable, remotezip.RemoteZipUnavailable) as e:
        print(f"Not now: the restore image cannot be read now: {e}", file=sys.stderr)
        return 2
    except ipsw.aea_ro.AeaError as e:
        print(f"Refused: the restore image failed authentication: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except Exception:
        logging.exception("internal error; nothing was changed unless a message above says so")
        sys.exit(3)
