import base64
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "prepare-distribution-release.py"
spec = importlib.util.spec_from_file_location("distribution_release", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


def delivery_model(profile, run="41"):
    """A model of the published development delivery lineage."""
    repository = {"fedora": "fedora-aurora", "arch": "alarm-aurora", "nixos": "nixos-aurora",
                  "omarchy": "omarchy-aurora", "debian": "debian-aurora", "ubuntu": "ubuntu-aurora"}[profile.split("-")[0]]
    name = f"{profile}-build-{run}.zip"
    return {"status": "enabled", "installationProfile": profile, "evidenceRevision": f"image-build-{run}",
            "payloadArtifact": {"sourceURL": f"https://github.com/aurora-silicon/{repository}/releases/download/"
                                             f"payload-{profile}-{run}/{name}",
                                "fileName": name, "sizeBytes": 1}}


class DistributionReleaseTests(unittest.TestCase):
    def setUp(self):
        mode = patch.dict(os.environ, {"AURORA_ENABLE_OMARCHY": "0"})
        mode.start()
        self.addCleanup(mode.stop)
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "Packaging").mkdir()
        (self.root / "Packaging/identity.conf").write_text(
            'INSTALLER_PUBLIC_BASE="https://delivery.invalid"\nINSTALLER_STREAM_PATH="native"\n'
            'INSTALLER_HELPER_IDENTIFIER="invalid.example.installer.helper"\n')
        self.profiles = self.root / "profiles"
        self.key = self.root / "private.pem"
        subprocess.run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", str(self.key)], check=True)
        der = subprocess.check_output(["openssl", "pkey", "-in", str(self.key), "-pubout", "-outform", "DER"])
        self.public = der[-32:]
        release = self.root / "Release"
        release.mkdir()
        (release / "trust-root.ed25519.pub").write_bytes(self.public)
        import hashlib
        fingerprint = "sha256:" + hashlib.sha256(self.public).hexdigest()
        for profile in module.PROFILES + (module.OMARCHY_PROFILE,) + module.DEBIAN_PROFILES:
            directory = self.profiles / profile
            directory.mkdir(parents=True)
            descriptor = {"schema_version": 3, "default_channel": "testing", "trust_root_fingerprint": fingerprint,
                          "helper_mach_service_name": "invalid.example.installer.helper",
                          "helper_code_signing_requirement": 'identifier "invalid.example.installer.helper"',
                          "channels": {channel: {"catalog_url": "https://delivery.invalid/native/Profiles/"
                                                 + profile + "/channels/" + ("edge-alpha" if channel == "edge" else channel) + "/catalog.signed.json"}
                                       for channel in ("stable", "rc", "testing", "edge")}}
            (directory / "release.json").write_text(json.dumps(descriptor))
            (directory / "trust-root.ed25519.pub").write_bytes(self.public)
            catalog = {"channel": "testing", "schemaVersion": 5, "sequence": 1,
                       "models": [delivery_model(profile)]}
            (directory / "catalog.json").write_text(json.dumps(catalog))
            self.sign(directory)
        (release / "release.json").write_text(json.dumps(descriptor))

    def sign(self, directory):
        subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", str(self.key), "-rawin", "-in",
                        str(directory / "catalog.json"), "-out", str(directory / "catalog.json.sig")], check=True)

    def test_complete_authenticated_set(self):
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES))
        self.assertEqual((output / "catalog.json").read_bytes(),
                         (self.profiles / "fedora-gnome/catalog.json").read_bytes())

    def test_complete_native_only_set(self):
        for profile in module.PROFILES + module.DEBIAN_PROFILES:
            directory = self.profiles / profile
            catalog = json.loads((directory / "catalog.json").read_text())
            catalog["installer"] = {"minimumVersion": "0.1.0", "latestVersion": "0.1.0"}
            (directory / "catalog.json").write_text(json.dumps(catalog))
            self.sign(directory)
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES))
        self.assertEqual(json.loads((output / "catalog.json").read_text())["schemaVersion"], 5)

    def declare(self, channel):
        for profile in module.PROFILES + module.DEBIAN_PROFILES:
            directory = self.profiles / profile
            catalog = json.loads((directory / "catalog.json").read_text())
            catalog["channel"] = channel
            (directory / "catalog.json").write_text(json.dumps(catalog))
            self.sign(directory)

    def test_a_delivery_declaring_testing_is_the_bundled_default(self):
        self.declare("testing")
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual(json.loads((output / "catalog.json").read_text())["channel"], "testing")

    def create_stable_catalogs(self, tag="v0.1.0-alpha.23"):
        # Every delivered profile, Debian included, needs its Stable catalog.
        for profile in module.PROFILES + module.DEBIAN_PROFILES:
            directory = self.profiles / profile
            stable = directory / "channels/stable"
            stable.mkdir(parents=True, exist_ok=True)
            catalog = json.loads((directory / "catalog.json").read_bytes())
            catalog.update(channel="stable", sequence=2)
            catalog["installer"] = {
                "downloadURL": "https://github.com/aurora-silicon/aurora-installer/releases/tag/" + tag
            }
            raw = json.dumps(catalog).encode()
            (stable / "catalog.json").write_bytes(raw)
            self.sign(stable)
            signature = (stable / "catalog.json.sig").read_bytes()
            (stable / "catalog.signed.json").write_text(json.dumps({
                "schema_version": 1, "catalog": base64.b64encode(raw).decode(),
                "signature": base64.b64encode(signature).decode()
            }))
        return tag

    def test_seals_all_profiles_from_the_selected_stable_baseline(self):
        tag = self.create_stable_catalogs()
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True, stable_release_tag=tag)
        for profile in module.PROFILES:
            bundled = output / "Profiles" / profile
            source = self.profiles / profile / "channels/stable"
            descriptor = json.loads((bundled / "release.json").read_bytes())
            self.assertEqual(descriptor["default_channel"], "stable")
            self.assertTrue(descriptor["channels"]["testing"]["catalog_url"].endswith(
                "/channels/testing/catalog.signed.json"))
            for name in ("catalog.json", "catalog.json.sig"):
                self.assertEqual((bundled / name).read_bytes(), (source / name).read_bytes())
        self.assertEqual(json.loads((output / "release.json").read_bytes())["default_channel"], "stable")
        self.assertEqual((output / "catalog.json").read_bytes(),
                         (output / "Profiles/fedora-gnome/catalog.json").read_bytes())

    def test_a_stable_default_floors_stable_at_its_seal_and_testing_at_the_delivery(self):
        tag = self.create_stable_catalogs()
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True, stable_release_tag=tag)
        for profile in module.PROFILES:
            floor = json.loads((output / "Profiles" / profile / "catalog-floor.json").read_text())
            # Stable is the sealed default (sequence 2); Testing is fetched and
            # floored at the delivery's verified base catalog (sequence 1).
            self.assertEqual(floor["minimum_sequence"], {"stable": 2, "testing": 1})

    def test_refuses_a_stable_envelope_with_different_detached_bytes(self):
        tag = self.create_stable_catalogs()
        directory = self.profiles / "fedora-gnome/channels/stable"
        path = directory / "catalog.signed.json"
        envelope = json.loads(path.read_bytes())
        envelope["catalog"] = base64.b64encode(b"{}").decode()
        path.write_text(json.dumps(envelope))
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                ValueError, "Stable envelope differs from its detached catalog"):
            module.prepare(self.profiles, output, sealed=True, stable_release_tag=tag)
        self.assertFalse(output.exists())

    def test_refuses_stable_catalogs_for_a_different_release(self):
        self.create_stable_catalogs()
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                ValueError, "Stable catalog names a different installer release"):
            module.prepare(self.profiles, output, sealed=True, stable_release_tag="v0.1.0-alpha.22")
        self.assertFalse(output.exists())

    def test_stable_default_accepts_final_rc_beta_and_alpha_release_tags(self):
        for tag in ("v0.1.0", "v0.1.0-rc.1", "v0.2.0-beta.1", "v0.1.0-alpha.28"):
            with self.subTest(tag=tag):
                self.create_stable_catalogs(tag=tag)
                output = self.root / f"output-{tag}"
                with patch.object(module, "ROOT", self.root):
                    module.prepare(self.profiles, output, sealed=True, stable_release_tag=tag)
                catalog = json.loads((output / "Profiles/fedora-gnome/catalog.json").read_text())
                self.assertEqual(
                    catalog["installer"]["downloadURL"],
                    "https://github.com/aurora-silicon/aurora-installer/releases/tag/" + tag,
                )

    def test_stable_default_refuses_invalid_release_tags(self):
        for tag in ("v0.1.0-alpha.0", "v0.1.0-beta.0", "v0.1.0-rc.0", "v0.1.0-preview.1", "0.1.0", "v0.1.0-", "v0.1"):
            with self.subTest(tag=tag):
                output = self.root / f"output-invalid-{tag}"
                with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                        ValueError, "invalid Stable installer release tag"):
                    module.prepare(self.profiles, output, sealed=True, stable_release_tag=tag)
                self.assertFalse(output.exists())

    def test_a_delivery_signed_for_another_channel_emits_no_release(self):
        for channel in ("stable", "rc", "edge", "", 5):
            with self.subTest(channel=channel):
                self.declare(channel)
                output = self.root / f"output-{channel}"
                with patch.object(module, "ROOT", self.root), self.assertRaises(ValueError):
                    module.prepare(self.profiles, output, sealed=True)
                self.assertFalse(output.exists())

    def rewrite(self, profile, edit):
        directory = self.profiles / profile
        catalog = json.loads((directory / "catalog.json").read_text())
        edit(catalog)
        (directory / "catalog.json").write_text(json.dumps(catalog))
        self.sign(directory)

    def set_default(self, channel):
        for path in [self.root / "Release/release.json"] + [self.profiles / p / "release.json"
                                                            for p in module.PROFILES + module.DEBIAN_PROFILES]:
            descriptor = json.loads(path.read_text())
            descriptor["default_channel"] = channel
            path.write_text(json.dumps(descriptor))

    def test_an_undeclared_bundled_default_is_refused(self):
        # Every channel's bundled default catalog must declare that channel,
        # including Testing deliveries matching the former development lineage.
        self.rewrite("fedora-kde", lambda catalog: catalog.pop("channel", None))
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                ValueError, "the bundled default catalog must declare testing: fedora-kde"):
            module.prepare(self.profiles, output, sealed=True)
        self.assertFalse(output.exists())

    def test_the_bundled_default_must_be_the_default_channel(self):
        self.set_default("stable")
        output = self.root / "output"
        self.rewrite("fedora-gnome", lambda catalog: catalog.pop("channel", None))
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                ValueError, "must declare stable"):
            module.prepare(self.profiles, output, sealed=True)
        self.declare("testing")
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                ValueError, "must declare stable"):
            module.prepare(self.profiles, output, sealed=True)
        self.assertFalse(output.exists())
        self.declare("stable")
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual(json.loads((output / "catalog.json").read_text())["channel"], "stable")

    def test_default_accepts_present_profiles_and_opt_in_requires_omarchy(self):
        import shutil
        shutil.rmtree(self.profiles / module.OMARCHY_PROFILE)
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            with patch.dict(os.environ, {"AURORA_ENABLE_OMARCHY": "1"}):
                with self.assertRaisesRegex(ValueError, "missing omarchy-hyprland"):
                    module.prepare(self.profiles, output, sealed=True)
                self.assertFalse(output.exists())
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES))

    def test_opt_in_adds_the_signed_omarchy_profile(self):
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), patch.dict(os.environ, {"AURORA_ENABLE_OMARCHY": "1"}):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES) | {module.OMARCHY_PROFILE})
        for name in ("catalog.json", "catalog.json.sig"):
            self.assertEqual((output / "Profiles" / module.OMARCHY_PROFILE / name).read_bytes(),
                             (self.profiles / module.OMARCHY_PROFILE / name).read_bytes())

    def test_debian_profiles_are_included_when_present_and_require_all_three(self):
        import shutil
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES))
        for profile in module.DEBIAN_PROFILES:
            for name in ("catalog.json", "catalog.json.sig"):
                self.assertEqual((output / "Profiles" / profile / name).read_bytes(),
                                 (self.profiles / profile / name).read_bytes())
        shutil.rmtree(output)
        shutil.rmtree(self.profiles / "debian-gnome")
        with patch.object(module, "ROOT", self.root):
            with self.assertRaisesRegex(ValueError, "missing debian-gnome"):
                module.prepare(self.profiles, output, sealed=True)
        self.assertFalse(output.exists())
        for profile in ("debian-kde", "debian-minimal"):
            shutil.rmtree(self.profiles / profile)
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()}, set(module.PROFILES))

    def test_ubuntu_profiles_are_included_when_present_and_require_both(self):
        import hashlib, shutil
        fingerprint = "sha256:" + hashlib.sha256(self.public).hexdigest()
        for profile in module.UBUNTU_PROFILES:
            directory = self.profiles / profile
            directory.mkdir(parents=True)
            descriptor = {"schema_version": 3, "default_channel": "testing", "trust_root_fingerprint": fingerprint,
                          "helper_mach_service_name": "invalid.example.installer.helper",
                          "helper_code_signing_requirement": 'identifier "invalid.example.installer.helper"',
                          "channels": {channel: {"catalog_url": "https://delivery.invalid/native/Profiles/"
                                                 + profile + "/channels/" + ("edge-alpha" if channel == "edge" else channel) + "/catalog.signed.json"}
                                       for channel in ("stable", "rc", "testing", "edge")}}
            (directory / "release.json").write_text(json.dumps(descriptor))
            (directory / "trust-root.ed25519.pub").write_bytes(self.public)
            (directory / "catalog.json").write_text(json.dumps({
                "schemaVersion": 5, "channel": "testing", "sequence": 1, "models": [delivery_model(profile)]}))
            self.sign(directory)
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES) | set(module.UBUNTU_PROFILES))
        self.assertEqual(module.UBUNTU_PROFILES, ("ubuntu-gnome", "ubuntu-minimal"))
        shutil.rmtree(output)
        shutil.rmtree(self.profiles / "ubuntu-minimal")
        with patch.object(module, "ROOT", self.root):
            with self.assertRaisesRegex(ValueError, "missing ubuntu-minimal"):
                module.prepare(self.profiles, output, sealed=True)
        self.assertFalse(output.exists())

    def test_engine_pinning_catalogs_emit_no_release(self):
        directory = self.profiles / "fedora-kde"
        catalog = json.loads((directory / "catalog.json").read_text())
        catalog["schemaVersion"] = 4
        (directory / "catalog.json").write_text(json.dumps(catalog))
        self.sign(directory)
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(ValueError, "native-only schema 5"):
            module.prepare(self.profiles, output)
        self.assertFalse(output.exists())
        catalog["schemaVersion"] = 5
        catalog["models"][0]["engineArtifact"] = {"fileName": "engine.tar.gz"}
        (directory / "catalog.json").write_text(json.dumps(catalog))
        self.sign(directory)
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(ValueError, "execution archive"):
            module.prepare(self.profiles, output)
        self.assertFalse(output.exists())

    def test_tampered_catalog_emits_no_partial_release(self):
        directory = self.profiles / "nixos-minimal"
        with (directory / "catalog.json").open("a") as stream:
            stream.write(" ")
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaises(subprocess.CalledProcessError):
            module.prepare(self.profiles, output)
        self.assertFalse(output.exists())

    def test_valid_signature_cannot_substitute_another_profile(self):
        directory = self.profiles / "arch-kde"
        catalog = json.loads((directory / "catalog.json").read_text())
        catalog["models"][0]["installationProfile"] = "fedora-kde"
        (directory / "catalog.json").write_text(json.dumps(catalog))
        self.sign(directory)
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaises(ValueError):
            module.prepare(self.profiles, output)
        self.assertFalse(output.exists())

    def test_descriptor_must_use_the_configured_host(self):
        directory = self.profiles / "fedora-kde"
        descriptor = json.loads((directory / "release.json").read_text())
        descriptor["channels"]["edge"]["catalog_url"] = "https://foreign.invalid/catalog.signed.json"
        (directory / "release.json").write_text(json.dumps(descriptor))
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaises(ValueError):
            module.prepare(self.profiles, output)
        self.assertFalse(output.exists())

    def test_named_build_binds_root_and_all_profiles_without_changing_signed_catalogs(self):
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True, signing_team="TESTTEAM01")
        expected = ('anchor apple generic and identifier "invalid.example.installer.helper" '
                    'and certificate leaf[subject.OU] = "TESTTEAM01"')
        descriptors = [output / "release.json"] + [output / "Profiles" / p / "release.json" for p in module.PROFILES]
        for descriptor in descriptors:
            self.assertEqual(json.loads(descriptor.read_text())["helper_code_signing_requirement"], expected)
        for profile in module.PROFILES:
            for name in ("catalog.json", "catalog.json.sig", "trust-root.ed25519.pub"):
                self.assertEqual((output / "Profiles" / profile / name).read_bytes(),
                                 (self.profiles / profile / name).read_bytes())

    def test_invalid_team_and_changed_helper_emit_no_partial_named_release(self):
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaises(ValueError):
            module.prepare(self.profiles, output, signing_team='bad"team')
        self.assertFalse(output.exists())
        path = self.profiles / "arch-minimal/release.json"
        descriptor = json.loads(path.read_text())
        descriptor["helper_mach_service_name"] = "invalid.example.foreign.helper"
        path.write_text(json.dumps(descriptor))
        with patch.object(module, "ROOT", self.root), self.assertRaises(ValueError):
            module.prepare(self.profiles, output, signing_team="TESTTEAM01")
        self.assertFalse(output.exists())

    def resequence(self, profile, sequence):
        directory = self.profiles / profile
        catalog = json.loads((directory / "catalog.json").read_text())
        catalog["sequence"] = sequence
        (directory / "catalog.json").write_text(json.dumps(catalog))
        self.sign(directory)

    def test_each_profile_records_its_verified_catalog_sequence_as_the_testing_floor(self):
        for index, profile in enumerate(module.PROFILES):
            self.resequence(profile, 1700000000 + index)
        for sealed in (True, False):
            with self.subTest(sealed=sealed):
                output = self.root / f"output-{sealed}"
                with patch.object(module, "ROOT", self.root):
                    module.prepare(self.profiles, output, sealed=sealed)
                manifest = json.loads((output / "profile-manifest.json").read_text())
                for index, profile in enumerate(module.PROFILES):
                    path = output / "Profiles" / profile / "catalog-floor.json"
                    self.assertTrue(path.is_file() and not path.is_symlink())
                    self.assertEqual(path.stat().st_mode & 0o022, 0)
                    self.assertEqual(json.loads(path.read_text()), {
                        "schema_version": 1, "minimum_sequence": {"testing": 1700000000 + index}})
                    self.assertEqual(manifest["profiles"][profile]["sequence"], 1700000000 + index)
                # The floor is per profile; the root descriptor has no catalog of its own.
                self.assertFalse((output / "catalog-floor.json").exists())

    def test_the_floor_is_the_only_addition_to_the_emitted_release(self):
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        delivered = ("catalog.json", "catalog.json.sig", "release.json", "trust-root.ed25519.pub")
        self.assertEqual({entry.name for entry in output.iterdir()},
                         {"Profiles", "catalog.json", "catalog.json.sig", "release.json",
                          "trust-root.ed25519.pub", "profile-manifest.json"})
        for profile in module.PROFILES:
            self.assertEqual({entry.name for entry in (output / "Profiles" / profile).iterdir()},
                             set(delivered) | {"catalog-floor.json"})
            for name in ("catalog.json", "catalog.json.sig", "trust-root.ed25519.pub"):
                self.assertEqual((output / "Profiles" / profile / name).read_bytes(),
                                 (self.profiles / profile / name).read_bytes())
            # The bundled descriptor stays schema 3 with its exact key set.
            self.assertEqual(json.loads((output / "Profiles" / profile / "release.json").read_text()),
                             json.loads((self.profiles / profile / "release.json").read_text()))
        unsealed = self.root / "unsealed"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, unsealed)
        for profile in module.PROFILES:
            self.assertEqual({entry.name for entry in (unsealed / "Profiles" / profile).iterdir()},
                             {"release.json", "trust-root.ed25519.pub", "catalog-floor.json"})

    def test_a_catalog_without_a_usable_sequence_emits_no_release(self):
        for sequence in (0, -1, 1 << 64, True, 1.5, "7", None):
            with self.subTest(sequence=sequence):
                self.resequence("arch-gnome", sequence)
                output = self.root / "output"
                with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(ValueError, "sequence"):
                    module.prepare(self.profiles, output, sealed=True)
                self.assertFalse(output.exists())


    def envelope(self, profile, directory_name, catalog, key=None, signature=None):
        """Writes Profiles/<profile>/channels/<directory_name>/catalog.signed.json."""
        import base64
        directory = self.profiles / profile / "channels" / directory_name
        directory.mkdir(parents=True, exist_ok=True)
        payload = json.dumps(catalog).encode()
        (directory / "payload.json").write_bytes(payload)
        subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", str(key or self.key), "-rawin", "-in",
                        str(directory / "payload.json"), "-out", str(directory / "payload.sig")], check=True)
        if signature is None:
            signature = (directory / "payload.sig").read_bytes()
        for name in ("payload.json", "payload.sig"):
            (directory / name).unlink()
        (directory / "catalog.signed.json").write_text(json.dumps({
            "schema_version": 1, "catalog": base64.b64encode(payload).decode(),
            "signature": base64.b64encode(signature).decode()}))
        return directory / "catalog.signed.json"

    @staticmethod
    def channel_catalog(sequence, channel=None, profile=None):
        catalog = {"schemaVersion": 5, "sequence": sequence,
                   "models": [] if profile is None else [{"status": "enabled", "installationProfile": profile}]}
        if channel is not None:
            catalog["channel"] = channel
        return catalog

    def publish_all_channels(self):
        """The delivery layout at aurora-distributions main: every profile has
        stable, rc, edge-alpha, testing and the legacy edge alias."""
        expected = {}
        for index, profile in enumerate(module.PROFILES + (module.OMARCHY_PROFILE,)):
            self.envelope(profile, "stable", self.channel_catalog(1600000000 + index, "stable"))
            self.envelope(profile, "rc", self.channel_catalog(1610000000 + index, "rc"))
            self.envelope(profile, "edge-alpha", self.channel_catalog(1620000000 + index, "edge", profile))
            # Neither is read for a floor: Testing's comes from catalog.json,
            # and channels/edge is the legacy Testing alias no build fetches.
            self.envelope(profile, "testing", self.channel_catalog(1630000000 + index))
            self.envelope(profile, "edge", self.channel_catalog(1640000000 + index))
            expected[profile] = {"testing": 1, "stable": 1600000000 + index,
                                 "rc": 1610000000 + index, "edge": 1620000000 + index}
        return expected

    def test_every_fetched_channel_gets_the_floor_of_its_verified_signed_catalog(self):
        expected = self.publish_all_channels()
        for sealed in (True, False):
            with self.subTest(sealed=sealed):
                output = self.root / f"output-{sealed}"
                with patch.object(module, "ROOT", self.root):
                    module.prepare(self.profiles, output, sealed=sealed)
                for profile in module.PROFILES:
                    directory = output / "Profiles" / profile
                    self.assertEqual(json.loads((directory / "catalog-floor.json").read_text()), {
                        "schema_version": 1, "minimum_sequence": expected[profile]})
                    # Only the floor is emitted; the channel envelopes stay
                    # on the delivery and are fetched at runtime.
                    self.assertFalse((directory / "channels").exists())
                    self.assertEqual(
                        {entry.name for entry in directory.iterdir()},
                        ({"catalog.json", "catalog.json.sig"} if sealed else set())
                        | {"release.json", "trust-root.ed25519.pub", "catalog-floor.json"})
                # The sealed default is unchanged: Testing's floor is the
                # sealed catalog's own sequence.
                if sealed:
                    self.assertEqual(json.loads((output / "catalog.json").read_text())["sequence"],
                                     expected["fedora-kde"]["testing"])

    def test_a_channel_without_a_signed_catalog_in_the_delivery_gets_no_floor(self):
        self.envelope("arch-kde", "rc", self.channel_catalog(1700000005, "rc"))
        self.envelope("arch-kde", "edge-alpha", self.channel_catalog(1700000006))
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        floor = lambda profile: json.loads(
            (output / "Profiles" / profile / "catalog-floor.json").read_text())["minimum_sequence"]
        # An empty Edge catalog that declares no channel is what the app
        # accepts for Edge, so it is floored too.
        self.assertEqual(floor("arch-kde"), {"testing": 1, "rc": 1700000005, "edge": 1700000006})
        self.assertEqual(floor("fedora-kde"), {"testing": 1})

    def test_an_unverified_channel_catalog_emits_no_release(self):
        import base64
        import shutil
        other = self.root / "other.pem"
        subprocess.run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", str(other)], check=True)

        def foreign_key():
            self.envelope("nixos-kde", "stable", self.channel_catalog(9, "stable"), key=other)

        def tampered():
            path = self.envelope("nixos-kde", "rc", self.channel_catalog(9, "rc"))
            envelope = json.loads(path.read_text())
            envelope["catalog"] = base64.b64encode(json.dumps(self.channel_catalog(99, "rc")).encode()).decode()
            path.write_text(json.dumps(envelope))

        def short_signature():
            self.envelope("nixos-kde", "rc", self.channel_catalog(9, "rc"), signature=b"x" * 63)

        def another_channel():
            # A validly signed Testing catalog can't stand in for Stable.
            self.envelope("nixos-kde", "stable", self.channel_catalog(9, "testing"))

        def stable_as_edge():
            self.envelope("nixos-kde", "edge-alpha", self.channel_catalog(9, "stable"))

        def another_profile():
            self.envelope("nixos-kde", "edge-alpha", self.channel_catalog(9, "edge", "fedora-kde"))

        def unusable_sequence():
            self.envelope("nixos-kde", "rc", self.channel_catalog(1 << 64, "rc"))

        def old_schema():
            catalog = self.channel_catalog(9, "rc")
            catalog["schemaVersion"] = 4
            self.envelope("nixos-kde", "rc", catalog)

        def extra_key():
            path = self.envelope("nixos-kde", "rc", self.channel_catalog(9, "rc"))
            envelope = json.loads(path.read_text())
            envelope["note"] = "x"
            path.write_text(json.dumps(envelope))

        def not_base64():
            path = self.envelope("nixos-kde", "rc", self.channel_catalog(9, "rc"))
            envelope = json.loads(path.read_text())
            envelope["catalog"] = "not base64!"
            path.write_text(json.dumps(envelope))

        def symlinked():
            path = self.envelope("nixos-kde", "testing", self.channel_catalog(9, "rc"))
            (self.profiles / "nixos-kde/channels/rc").mkdir(parents=True)
            (self.profiles / "nixos-kde/channels/rc/catalog.signed.json").symlink_to(path)

        def directory_in_place():
            (self.profiles / "nixos-kde/channels/rc/catalog.signed.json").mkdir(parents=True)

        cases = [(foreign_key, subprocess.CalledProcessError), (tampered, subprocess.CalledProcessError),
                 (short_signature, ValueError), (another_channel, ValueError), (stable_as_edge, ValueError),
                 (another_profile, ValueError), (unusable_sequence, ValueError), (old_schema, ValueError),
                 (extra_key, ValueError), (not_base64, ValueError), (symlinked, ValueError),
                 (directory_in_place, ValueError)]
        for arrange, error in cases:
            with self.subTest(arrange.__name__):
                shutil.rmtree(self.profiles / "nixos-kde/channels", ignore_errors=True)
                arrange()
                output = self.root / "output"
                with patch.object(module, "ROOT", self.root), self.assertRaises(error):
                    module.prepare(self.profiles, output, sealed=True)
                self.assertFalse(output.exists())


def extract_workflow_step_run(workflow_path, step_name):
    lines = workflow_path.read_text().splitlines()
    marker = f"- name: {step_name}"
    for index, line in enumerate(lines):
        if line.strip() == marker:
            step_indent = len(line) - len(line.lstrip())
            for run_index in range(index + 1, len(lines)):
                current = lines[run_index]
                if current.strip() and (len(current) - len(current.lstrip())) <= step_indent:
                    break
                if current.strip() == "run: |":
                    body_indent = None
                    script = []
                    for body_line in lines[run_index + 1:]:
                        if body_line.strip():
                            indent = len(body_line) - len(body_line.lstrip())
                            if body_indent is None:
                                body_indent = indent
                            if indent < body_indent:
                                break
                            script.append(body_line[body_indent:])
                        elif body_indent is not None:
                            script.append("")
                    return "\n".join(script) + "\n"
    raise AssertionError(f"missing workflow step run block: {step_name}")


class NativeInstallerDmgWorkflowTagTests(unittest.TestCase):
    WORKFLOW = Path(__file__).resolve().parents[3] / ".github/workflows/native-installer-dmg.yml"

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        uname_shim = self.bin / "uname"
        uname_shim.write_text("#!/bin/sh\necho arm64\n")
        uname_shim.chmod(0o755)
        self.gh_log = self.root / "gh-args.json"
        gh_shim = self.bin / "gh"
        gh_shim.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            "from pathlib import Path\n"
            "Path(os.environ['GH_ARGS_LOG']).write_text(json.dumps(sys.argv[1:]))\n"
        )
        gh_shim.chmod(0o755)

    def tearDown(self):
        self.temporary.cleanup()

    def run_step(self, step_name, env, cwd=None):
        script = extract_workflow_step_run(self.WORKFLOW, step_name)
        merged_env = os.environ.copy()
        merged_env["PATH"] = f"{self.bin}:{merged_env.get('PATH', '')}"
        merged_env["GH_ARGS_LOG"] = str(self.gh_log)
        merged_env.update(env)
        return subprocess.run(
            ["bash", "-c", script],
            cwd=cwd or self.root,
            env=merged_env,
            capture_output=True,
            text=True,
        )

    def write_notes(self, workspace, relpath="docs/releases/0.2.0-beta.md", content="# Aurora Installer 0.2.0 Beta 2\n\n## Known issues\n- Sample item.\n"):
        path = workspace / relpath
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        return relpath

    def test_validate_immutable_inputs_accepts_final_rc_beta_and_alpha_tags(self):
        notes_path = self.write_notes(self.root)
        for release_tag, stable_tag in (
            ("v0.1.0", ""),
            ("v0.1.0-rc.1", ""),
            ("v0.1.0-beta.1", ""),
            ("v0.1.0-alpha.28", ""),
            ("v0.1.0", "v0.1.0"),
            ("v0.1.0", "v0.1.0-rc.1"),
            ("v0.1.0", "v0.1.0-beta.1"),
            ("v0.1.0-rc.2", "v0.1.0-alpha.28"),
        ):
            with self.subTest(release_tag=release_tag, stable_tag=stable_tag):
                result = self.run_step("Validate immutable inputs", {
                    "PROFILES_REVISION": "a" * 40,
                    "APP_VERSION": "0.1.0",
                    "RELEASE_TAG": release_tag,
                    "STABLE_RELEASE_TAG": stable_tag,
                    "LOCAL_PAYLOAD_TEST": "false",
                    "PUBLISH_RELEASE": "true",
                    "GITHUB_WORKSPACE": str(self.root),
                    "NOTES_PATH": notes_path,
                })
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_validate_immutable_inputs_rejects_bad_or_mismatched_tags(self):
        notes_path = self.write_notes(self.root)
        cases = (
            ("0.1.0", "v0.1.0-alpha.0", ""),
            ("0.1.0", "v0.1.0-beta.0", ""),
            ("0.1.0", "v0.1.0-rc.0", ""),
            ("0.1.0", "v0.1.0-preview.1", ""),
            ("0.1.0", "0.1.0", ""),
            ("0.2.0", "v0.1.0", ""),
            ("0.1.0", "v0.1.0", "v0.1.0-alpha.0"),
            ("0.1.0", "v0.1.0", "v0.1.0-beta.0"),
            ("0.1.0", "v0.1.0", "v0.1.0-rc.0"),
            ("0.1.0", "v0.1.0", "v0.1.0-preview.1"),
            ("0.1.0", "v0.1.0", "0.1.0"),
        )
        for app_version, release_tag, stable_tag in cases:
            with self.subTest(app_version=app_version, release_tag=release_tag, stable_tag=stable_tag):
                result = self.run_step("Validate immutable inputs", {
                    "PROFILES_REVISION": "a" * 40,
                    "APP_VERSION": app_version,
                    "RELEASE_TAG": release_tag,
                    "STABLE_RELEASE_TAG": stable_tag,
                    "LOCAL_PAYLOAD_TEST": "false",
                    "PUBLISH_RELEASE": "true",
                    "GITHUB_WORKSPACE": str(self.root),
                    "NOTES_PATH": notes_path,
                })
                self.assertNotEqual(result.returncode, 0)

    def test_validate_immutable_inputs_enforces_notes_path(self):
        workspace = self.root / "repo"
        workspace.mkdir()
        outside = self.root / "outside.md"
        outside.write_text("# Outside\n", encoding="utf-8")
        valid_rel = self.write_notes(workspace)
        empty_rel = self.write_notes(workspace, "docs/releases/empty.md", "   \n\t\n")
        (workspace / "docs/releases/subdir").mkdir(parents=True, exist_ok=True)
        (workspace / "docs/releases/link.md").symlink_to(outside)

        # Artifact-only runs (publish-release=false) may omit notes_path.
        result = self.run_step("Validate immutable inputs", {
            "PROFILES_REVISION": "a" * 40,
            "APP_VERSION": "0.2.0",
            "RELEASE_TAG": "v0.2.0-beta.2",
            "STABLE_RELEASE_TAG": "",
            "LOCAL_PAYLOAD_TEST": "false",
            "PUBLISH_RELEASE": "false",
            "GITHUB_WORKSPACE": str(workspace),
            "NOTES_PATH": "",
        })
        self.assertEqual(result.returncode, 0, result.stderr)

        # Publishing requires a clean, non-empty, in-repo regular file.
        for bad_path in (
            "",
            "   ",
            "docs/releases/missing.md",
            empty_rel,
            "docs/releases/subdir",
            "docs/releases/link.md",
            "../outside.md",
            "docs/../../outside.md",
            "./docs/releases/0.2.0-beta.md",
            "/etc/hosts",
            "docs\\releases\\0.2.0-beta.md",
            f" {valid_rel}",
        ):
            with self.subTest(bad_path=bad_path):
                result = self.run_step("Validate immutable inputs", {
                    "PROFILES_REVISION": "a" * 40,
                    "APP_VERSION": "0.2.0",
                    "RELEASE_TAG": "v0.2.0-beta.2",
                    "STABLE_RELEASE_TAG": "",
                    "LOCAL_PAYLOAD_TEST": "false",
                    "PUBLISH_RELEASE": "true",
                    "GITHUB_WORKSPACE": str(workspace),
                    "NOTES_PATH": bad_path,
                })
                self.assertNotEqual(result.returncode, 0, f"expected failure for {bad_path!r}")

    def test_only_standard_build_uses_release_artifact_and_filename(self):
        outputs = self.root / "outputs"
        for flavour in ("aurora", "omarchy"):
            for playground in ("0", "1"):
                for local in ("0", "1"):
                    with self.subTest(flavour=flavour, playground=playground, local=local):
                        outputs.write_text("")
                        result = self.run_step("Select DMG artifact", {
                            "APP_VERSION": "0.2.0",
                            "AURORA_FLAVOUR": flavour,
                            "AURORA_PLAYGROUND": playground,
                            "AURORA_LOCAL_PAYLOAD_TEST_BUILD": local,
                            "GITHUB_OUTPUT": str(outputs),
                        })
                        self.assertEqual(result.returncode, 0, result.stderr)
                        names = dict(line.split("=", 1) for line in outputs.read_text().splitlines())
                        standard = flavour == "aurora" and playground == local == "0"
                        self.assertEqual(names["artifact"] == "notarized-installer-dmg", standard)
                        self.assertEqual(names["filename"] == "Aurora-Installer-0.2.0.dmg", standard)
                        if (flavour, playground, local) == ("aurora", "0", "1"):
                            self.assertEqual(names["artifact"], "test-local-payload-installer-dmg")
                            self.assertEqual(names["filename"], "Aurora-Installer-0.2.0-local-test.dmg")

    def test_publish_rejects_wrong_or_extra_dmg_before_release_creation(self):
        download = self.root / "download"
        download.mkdir()
        notes = self.write_notes(self.root)
        for filenames in ((), ("Aurora-Installer-0.2.0-playground.dmg",),
                          ("Aurora-Installer-0.1.0.dmg",), ("Aurora-Installer-0.2.0.dmg", "other.dmg")):
            with self.subTest(filenames=filenames):
                for filename in filenames:
                    (download / filename).write_bytes(b"dmg")
                result = self.run_step("Publish the notarized installer release", {
                    "APP_VERSION": "0.2.0",
                    "RELEASE_TAG": "v0.2.0-beta.1",
                    "GITHUB_WORKSPACE": str(self.root),
                    "NOTES_PATH": notes,
                })
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Expected exactly one release DMG", result.stderr)
                self.assertFalse(self.gh_log.exists())
                for filename in filenames:
                    (download / filename).unlink()

    def test_publish_step_sets_title_and_prerelease_flag_by_tag_kind(self):
        cases = (
            ("0.1.0", "v0.1.0-alpha.28", True, "Aurora Installer 0.1.0 Alpha 28"),
            ("0.1.0", "v0.1.0-beta.1", True, "Aurora Installer 0.1.0 Beta 1"),
            ("0.1.0", "v0.1.0-rc.2", True, "Aurora Installer 0.1.0 RC 2"),
            ("0.1.0", "v0.1.0", False, "Aurora Installer 0.1.0"),
            ("0.2.0", "v0.2.0-alpha.1", True, "Aurora Installer 0.2.0 Alpha 1"),
            ("0.2.0", "v0.2.0-beta.1", True, "Aurora Installer 0.2.0 Beta 1"),
        )
        for app_version, release_tag, expect_prerelease, expected_title in cases:
            with self.subTest(release_tag=release_tag):
                workdir = self.root / f"pub-{release_tag}"
                (workdir / "download").mkdir(parents=True)
                (workdir / f"download/Aurora-Installer-{app_version}.dmg").write_bytes(b"dmg")
                notes_rel = self.write_notes(workdir)
                if self.gh_log.exists():
                    self.gh_log.unlink()
                result = self.run_step("Publish the notarized installer release", {
                    "GH_TOKEN": "stub",
                    "PROFILES_REVISION": "b" * 40,
                    "APP_VERSION": app_version,
                    "RELEASE_TAG": release_tag,
                    "GITHUB_SHA": "c" * 40,
                    "GITHUB_SERVER_URL": "https://github.com",
                    "GITHUB_REPOSITORY": "aurora-silicon/aurora-installer",
                    "GITHUB_RUN_ID": "12345",
                    "GITHUB_WORKSPACE": str(workdir),
                    "NOTES_PATH": notes_rel,
                }, cwd=workdir)
                self.assertEqual(result.returncode, 0, result.stderr)
                argv = json.loads(self.gh_log.read_text())
                self.assertEqual(argv[:4], ["release", "create", release_tag, f"download/Aurora-Installer-{app_version}.dmg"])
                self.assertEqual("--prerelease" in argv, expect_prerelease)
                title_index = argv.index("--title")
                self.assertEqual(argv[title_index + 1], expected_title)

    def test_publish_step_rejects_invalid_or_mismatched_tags(self):
        for app_version, release_tag in (
            ("0.1.0", "v0.1.0-alpha.0"),
            ("0.1.0", "v0.1.0-beta.0"),
            ("0.1.0", "v0.1.0-rc.0"),
            ("0.1.0", "v0.1.0-preview.1"),
            ("0.1.0", "0.1.0"),
            ("0.2.0", "v0.1.0"),
        ):
            with self.subTest(app_version=app_version, release_tag=release_tag):
                workdir = self.root / f"bad-{app_version}-{release_tag}"
                (workdir / "download").mkdir(parents=True)
                (workdir / f"download/Aurora-Installer-{app_version}.dmg").write_bytes(b"dmg")
                notes_rel = self.write_notes(workdir)
                if self.gh_log.exists():
                    self.gh_log.unlink()
                result = self.run_step("Publish the notarized installer release", {
                    "GH_TOKEN": "stub",
                    "PROFILES_REVISION": "b" * 40,
                    "APP_VERSION": app_version,
                    "RELEASE_TAG": release_tag,
                    "GITHUB_SHA": "c" * 40,
                    "GITHUB_SERVER_URL": "https://github.com",
                    "GITHUB_REPOSITORY": "aurora-silicon/aurora-installer",
                    "GITHUB_RUN_ID": "12345",
                    "GITHUB_WORKSPACE": str(workdir),
                    "NOTES_PATH": notes_rel,
                }, cwd=workdir)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.gh_log.exists())

    def test_publish_step_composes_authored_notes_and_verification_footer(self):
        import hashlib
        dmg_bytes = b"notarized-dmg-payload"
        expected_sha = hashlib.sha256(dmg_bytes).hexdigest()
        authored = "# Aurora Installer 0.2.0 Beta 2\n\n## Known issues\n- Sample known issue.\n"
        for omarchy, mentioned, ubuntu in (("true", True, "true"), ("false", False, "false"), ("", False, "")):
            with self.subTest(omarchy=omarchy, ubuntu=ubuntu):
                workdir = self.root / f"notes-{omarchy or 'unset'}"
                (workdir / "download").mkdir(parents=True)
                (workdir / "download/Aurora-Installer-0.2.0.dmg").write_bytes(dmg_bytes)
                notes_rel = self.write_notes(workdir, content=authored)
                result = self.run_step("Publish the notarized installer release", {
                    "GH_TOKEN": "stub",
                    "PROFILES_REVISION": "b" * 40,
                    "APP_VERSION": "0.2.0",
                    "RELEASE_TAG": "v0.2.0-beta.2",
                    "GITHUB_SHA": "c" * 40,
                    "GITHUB_SERVER_URL": "https://github.com",
                    "GITHUB_REPOSITORY": "aurora-silicon/aurora-installer",
                    "GITHUB_RUN_ID": "12345",
                    "GITHUB_WORKSPACE": str(workdir),
                    "NOTES_PATH": notes_rel,
                    "OMARCHY": omarchy,
                    "UBUNTU": ubuntu,
                }, cwd=workdir)
                self.assertEqual(result.returncode, 0, result.stderr)
                notes = (workdir / "notes.md").read_text(encoding="utf-8")
                self.assertTrue(notes.startswith("# Aurora Installer 0.2.0 Beta 2\n\n## Known issues\n- Sample known issue.\n\n---"))
                self.assertIn(f"- **Source:** `{'c' * 40}`", notes)
                self.assertIn(f"- **Profiles:** `{'b' * 40}`", notes)
                self.assertIn("https://github.com/aurora-silicon/aurora-installer/actions/runs/12345", notes)
                self.assertIn(f"- **DMG SHA-256 (`Aurora-Installer-0.2.0.dmg`):** `{expected_sha}`", notes)
                self.assertIn("for twelve distribution profiles", notes)
                self.assertEqual("and Omarchy" in notes, mentioned)
                self.assertEqual("plus two Ubuntu profiles" in notes, ubuntu == "true")

    def test_publish_step_rejects_missing_empty_or_escaping_notes_path(self):
        outside = self.root / "outside-pub.md"
        outside.write_text("# Escaped\n", encoding="utf-8")
        for label, bad_path in (
            ("empty", ""),
            ("missing", "docs/releases/none.md"),
            ("traversal", "../outside-pub.md"),
            ("absolute", "/etc/hosts"),
            ("symlink", "docs/releases/link.md"),
            ("blank-file", "docs/releases/blank.md"),
        ):
            with self.subTest(label=label):
                workdir = self.root / f"bad-pub-{label}"
                (workdir / "download").mkdir(parents=True)
                (workdir / "download/Aurora-Installer-0.2.0.dmg").write_bytes(b"dmg")
                (workdir / "docs/releases").mkdir(parents=True)
                (workdir / "docs/releases/blank.md").write_text("  \n", encoding="utf-8")
                (workdir / "docs/releases/link.md").symlink_to(outside)
                if self.gh_log.exists():
                    self.gh_log.unlink()
                result = self.run_step("Publish the notarized installer release", {
                    "GH_TOKEN": "stub",
                    "PROFILES_REVISION": "b" * 40,
                    "APP_VERSION": "0.2.0",
                    "RELEASE_TAG": "v0.2.0-beta.2",
                    "GITHUB_SHA": "c" * 40,
                    "GITHUB_SERVER_URL": "https://github.com",
                    "GITHUB_REPOSITORY": "aurora-silicon/aurora-installer",
                    "GITHUB_RUN_ID": "12345",
                    "GITHUB_WORKSPACE": str(workdir),
                    "NOTES_PATH": bad_path,
                }, cwd=workdir)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.gh_log.exists())


CORE_PROFILES = sorted(f"{distribution}-{desktop}" for distribution in ("fedora", "arch", "nixos", "debian")
                       for desktop in ("kde", "gnome", "minimal"))
UBUNTU_PROFILES = ["ubuntu-gnome", "ubuntu-minimal"]


def extract_heredoc(script, tag):
    """The body of the `<<'TAG'` here-document in a step script."""
    lines = script.splitlines()
    start = next(index for index, line in enumerate(lines) if line.rstrip().endswith(f"<<'{tag}'"))
    end = next(index for index in range(start + 1, len(lines)) if lines[index] == tag)
    return "\n".join(lines[start + 1:end]) + "\n"


class NativeInstallerDmgWorkflowOmarchyTests(unittest.TestCase):
    """Only the Omarchy flavour bundles Omarchy and builds with it enabled; the
    Aurora flavour links to Omarchy's own installer."""

    WORKFLOW = NativeInstallerDmgWorkflowTagTests.WORKFLOW

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        # The step installs Homebrew's OpenSSL when it is missing; nothing
        # here needs it.
        brew = self.bin / "brew"
        brew.write_text("#!/bin/sh\nexit 0\n")
        brew.chmod(0o755)
        self.workspace = self.root / "workspace"
        self.source = self.workspace / "delivery/site/installer/Profiles"
        self.package = self.root / "macOS"
        (self.package / "Release").mkdir(parents=True)
        (self.package / "Release/trust-root.ed25519.pub").write_bytes(bytes(32))
        self.runner_temp = self.root / "runner"
        self.runner_temp.mkdir()
        self.github_env = self.root / "github-env"
        self.github_output = self.root / "github-output"

    def publish(self, profile, *, missing=()):
        directory = self.source / profile
        for channel in ("stable", "rc", "edge-alpha"):
            (directory / "channels" / channel).mkdir(parents=True)
            (directory / "channels" / channel / "catalog.signed.json").write_text("{}")
        for name in ("release.json", "trust-root.ed25519.pub", "catalog.json", "catalog.json.sig"):
            if name not in missing:
                (directory / name).write_text(f"{profile} {name}")

    def run_script(self, script, env, cwd=None):
        merged = os.environ.copy()
        merged.update({"PATH": f"{self.bin}:{merged.get('PATH', '')}", "GITHUB_WORKSPACE": str(self.workspace),
                       "RUNNER_TEMP": str(self.runner_temp), "GITHUB_ENV": str(self.github_env),
                       "GITHUB_OUTPUT": str(self.github_output)})
        merged.update(env)
        return subprocess.run(["bash", "-c", script], cwd=cwd or self.package, env=merged,
                              capture_output=True, text=True)

    def load(self, flavour="aurora"):
        script = extract_workflow_step_run(self.WORKFLOW, "Load the current signed distribution catalogs")
        return self.run_script(script, {"AURORA_FLAVOUR": flavour, "STABLE_RELEASE_TAG": ""})

    def loaded(self):
        return sorted(path.name for path in (self.runner_temp / "alpha-catalogs/Profiles").iterdir())

    def test_the_aurora_flavour_never_bundles_omarchy(self):
        for profile in CORE_PROFILES + ["omarchy-hyprland"]:
            self.publish(profile)
        result = self.load()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.loaded(), sorted(CORE_PROFILES))
        self.assertEqual(self.github_env.read_text(), "AURORA_ENABLE_OMARCHY=0\nAURORA_BUNDLE_UBUNTU=0\n")
        self.assertEqual(self.github_output.read_text(), "omarchy=false\nubuntu=false\n")

    def test_the_omarchy_flavour_bundles_and_enables_omarchy(self):
        for profile in CORE_PROFILES + ["omarchy-hyprland"]:
            self.publish(profile)
        result = self.load(flavour="omarchy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.loaded(), sorted(CORE_PROFILES + ["omarchy-hyprland"]))
        omarchy = self.runner_temp / "alpha-catalogs/Profiles/omarchy-hyprland"
        for name in ("release.json", "trust-root.ed25519.pub", "catalog.json", "catalog.json.sig"):
            self.assertEqual((omarchy / name).read_text(), f"omarchy-hyprland {name}")
        for channel in ("stable", "rc", "edge-alpha"):
            self.assertTrue((omarchy / "channels" / channel / "catalog.signed.json").is_file(), channel)
        self.assertEqual(self.github_env.read_text(), "AURORA_ENABLE_OMARCHY=1\nAURORA_BUNDLE_UBUNTU=0\n")
        self.assertEqual(self.github_output.read_text(), "omarchy=true\nubuntu=false\n")

    def test_without_an_omarchy_profile_the_release_is_built_without_omarchy(self):
        for profile in CORE_PROFILES:
            self.publish(profile)
        result = self.load()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.loaded(), CORE_PROFILES)
        self.assertEqual(self.github_env.read_text(), "AURORA_ENABLE_OMARCHY=0\nAURORA_BUNDLE_UBUNTU=0\n")
        self.assertEqual(self.github_output.read_text(), "omarchy=false\nubuntu=false\n")

    def test_published_ubuntu_profiles_are_bundled_both_or_none(self):
        for profile in CORE_PROFILES + UBUNTU_PROFILES:
            self.publish(profile)
        result = self.load()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.loaded(), sorted(CORE_PROFILES + UBUNTU_PROFILES))
        for profile in UBUNTU_PROFILES:
            for channel in ("stable", "rc", "edge-alpha"):
                self.assertTrue((self.runner_temp / "alpha-catalogs/Profiles" / profile / "channels" / channel
                                 / "catalog.signed.json").is_file(), (profile, channel))
        self.assertEqual(self.github_env.read_text(), "AURORA_ENABLE_OMARCHY=0\nAURORA_BUNDLE_UBUNTU=1\n")
        self.assertEqual(self.github_output.read_text(), "omarchy=false\nubuntu=true\n")
        shutil.rmtree(self.source / "ubuntu-minimal")
        shutil.rmtree(self.runner_temp / "alpha-catalogs")
        self.github_env.unlink()
        self.assertNotEqual(self.load().returncode, 0)
        self.assertFalse(self.github_env.exists())

    def test_pairing_requires_ubuntu_exactly_when_it_is_bundled(self):
        with_ubuntu = CORE_PROFILES + UBUNTU_PROFILES
        for bundled, ubuntu, accepted in ((CORE_PROFILES, "0", True), (with_ubuntu, "1", True),
                                          (with_ubuntu, "0", False), (CORE_PROFILES, "1", False),
                                          (CORE_PROFILES + ["ubuntu-gnome"], "1", False)):
            with self.subTest(bundled=len(bundled), ubuntu=ubuntu):
                result = self.pair(bundled, "0", ubuntu=ubuntu)
                self.assertEqual(result.returncode == 0, accepted, result.stderr)

    def test_an_incomplete_omarchy_profile_stops_the_release(self):
        for missing in ("release.json", "trust-root.ed25519.pub", "catalog.json", "catalog.json.sig"):
            with self.subTest(missing=missing):
                shutil.rmtree(self.source, ignore_errors=True)
                shutil.rmtree(self.runner_temp / "alpha-catalogs", ignore_errors=True)
                self.github_env.unlink(missing_ok=True)
                for profile in CORE_PROFILES:
                    self.publish(profile)
                self.publish("omarchy-hyprland", missing=(missing,))
                result = self.load(flavour="omarchy")
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.github_env.exists())

    def test_the_omarchy_flavour_needs_the_omarchy_profile(self):
        for profile in CORE_PROFILES:
            self.publish(profile)
        result = self.load(flavour="omarchy")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("the Omarchy flavour needs omarchy-hyprland", result.stderr)
        self.assertFalse(self.github_env.exists())
        self.publish("omarchy-hyprland")
        shutil.rmtree(self.runner_temp / "alpha-catalogs")
        result = self.load(flavour="omarchy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.github_env.read_text(), "AURORA_ENABLE_OMARCHY=1\nAURORA_BUNDLE_UBUNTU=0\n")

    def pair(self, bundled, enabled, *, omarchy_models=None, ubuntu="0", held=None, offered=None):
        """Runs the pairing step for a sealed local-payload build (no network)."""
        supported = ["apple,j700", "apple,j413"]
        keys = self.workspace / "delivery/keys"
        keys.mkdir(parents=True, exist_ok=True)
        for name in ("supported-models.json", "supported-models-58.json"):
            (keys / name).write_text(json.dumps({"supported": supported}))
        (keys / "supported-models-65.json").write_text(json.dumps({"supported": ["apple,j274"]}))
        (keys / "held-models.json").write_text(json.dumps(
            {model: {"reason": "test", "fixed_profiles": fixed} for model, fixed in (held or {}).items()}))
        (self.package / "scripts").mkdir(exist_ok=True)
        (self.package / "scripts/supported-models.json").write_text(json.dumps({"supported": supported}))
        profiles = self.runner_temp / "alpha-catalogs/Profiles"
        shutil.rmtree(profiles, ignore_errors=True)
        for profile in bundled:
            models = omarchy_models if profile == "omarchy-hyprland" and omarchy_models else supported
            models = (offered or {}).get(profile, models)
            (profiles / profile).mkdir(parents=True)
            (profiles / profile / "catalog.json").write_text(json.dumps({
                "schemaVersion": 5,
                "installer": {"minimumVersion": "0.2.0", "latestVersion": "0.2.0",
                              "downloadURL": "https://github.com/aurora-silicon/aurora-installer/releases/tag/"
                                             "v0.2.0-alpha.3"},
                "models": [{"status": "enabled", "deviceIdentifier": model, "installationProfile": profile}
                           for model in models]}))
        script = extract_workflow_step_run(self.WORKFLOW, "Require catalogs paired with this execution contract")
        return self.run_script(script, {"APP_VERSION": "0.2.0", "RELEASE_TAG": "v0.2.0-alpha.3",
                                        "LOCAL_PAYLOAD_TEST": "true", "AURORA_ENABLE_OMARCHY": enabled,
                                        "AURORA_BUNDLE_UBUNTU": ubuntu})

    def test_pairing_requires_omarchy_exactly_when_it_is_enabled(self):
        with_omarchy = CORE_PROFILES + ["omarchy-hyprland"]
        for bundled, enabled, accepted in ((CORE_PROFILES, "0", True), (with_omarchy, "1", True),
                                           (with_omarchy, "0", False), (CORE_PROFILES, "1", False)):
            with self.subTest(omarchy="omarchy-hyprland" in bundled, enabled=enabled):
                result = self.pair(bundled, enabled)
                self.assertEqual(result.returncode == 0, accepted, result.stderr)

    def test_a_bundled_omarchy_admits_the_same_macs_as_every_profile(self):
        result = self.pair(CORE_PROFILES + ["omarchy-hyprland"], "1", omarchy_models=["apple,j700"])
        self.assertNotEqual(result.returncode, 0)

    def test_only_macs_the_delivery_holds_back_may_be_missing(self):
        neo, everything = ["apple,j700"], ["apple,j700", "apple,j413"]
        held_everywhere = {profile: neo for profile in CORE_PROFILES}
        held_in_one = {CORE_PROFILES[0]: neo}
        others = CORE_PROFILES[1:]
        for name, held, offered, accepted in (
                ("held in every profile", {"apple,j413": []}, held_everywhere, True),
                ("missing without a hold", {}, held_everywhere, False),
                ("missing in one profile without a hold", {}, held_in_one, False),
                ("held, but still offered", {"apple,j413": []}, {}, False),
                ("held, but still offered in one", {"apple,j413": []},
                 {**held_everywhere, CORE_PROFILES[0]: everything}, False),
                ("held in one profile", {"apple,j413": others}, held_in_one, True),
                ("another Mac is missing", {"apple,j700": []}, held_everywhere, False),
                ("held Mac that isn't published", {"apple,j999": []}, {}, False)):
            with self.subTest(name):
                result = self.pair(CORE_PROFILES, "0", held=held, offered=offered)
                self.assertEqual(result.returncode == 0, accepted, result.stderr)

    def test_the_finished_app_carries_omarchy_exactly_when_it_is_enabled(self):
        package = extract_workflow_step_run(self.WORKFLOW, "Sign, notarize and package the tiny application")
        check = extract_heredoc(package, "PYPROFILES")
        with_omarchy = CORE_PROFILES + ["omarchy-hyprland"]
        for bundled, enabled, ubuntu, accepted in (
                (CORE_PROFILES, "0", "0", True), (with_omarchy, "1", "0", True),
                (with_omarchy, "0", "0", False), (CORE_PROFILES, "1", "0", False),
                (with_omarchy + UBUNTU_PROFILES, "1", "1", True),
                (with_omarchy + UBUNTU_PROFILES, "1", "0", False), (with_omarchy, "1", "1", False)):
            with self.subTest(bundled=len(bundled), enabled=enabled, ubuntu=ubuntu):
                app = self.root / "app"
                shutil.rmtree(app, ignore_errors=True)
                profiles = app / "Release/Profiles"
                for profile in bundled:
                    (profiles / profile).mkdir(parents=True)
                    (profiles / profile / "catalog-floor.json").write_text(
                        json.dumps({"minimum_sequence": {"testing": 7}}))
                    (profiles / profile / "release.json").write_text(json.dumps({"default_channel": "testing"}))
                manifest = self.root / "profile-manifest.json"
                manifest.write_text(json.dumps({"sealed": False,
                                                "profiles": {profile: {"sequence": 7} for profile in bundled}}))
                result = subprocess.run(
                    ["python3", "-", str(profiles), str(manifest)], input=check, capture_output=True, text=True,
                    env={**os.environ, "STABLE_RELEASE_TAG": "", "AURORA_LOCAL_PAYLOAD_TEST_BUILD": "0",
                         "AURORA_ENABLE_OMARCHY": enabled, "AURORA_BUNDLE_UBUNTU": ubuntu})
                self.assertEqual(result.returncode == 0, accepted, result.stderr)


if __name__ == "__main__":
    unittest.main()
