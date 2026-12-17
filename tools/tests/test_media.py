from __future__ import annotations

import hashlib
import io
import json
import shutil
import subprocess
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

from tools.build.media import (
    ARCHIVES,
    Archive,
    _extract_programs,
    _validate_audio_encoders,
    fetch_bundle,
    main,
)


class MediaBinaryFetcherTests(unittest.TestCase):
    def test_unsupported_platform_architecture_pair_fails_before_download(
        self,
    ) -> None:
        with (
            tempfile.TemporaryDirectory() as directory,
            self.assertRaisesRegex(ValueError, "linux/arm"),
        ):
            fetch_bundle("linux", "arm", binary_root=Path(directory))

    def test_all_targets_iterates_only_available_platform_architectures(
        self,
    ) -> None:
        with (
            mock.patch("sys.argv", ["melody-fetch-media"]),
            mock.patch("tools.build.media.fetch_bundle") as fetch,
        ):
            main()

        self.assertEqual(
            [(call.args[0], call.args[1]) for call in fetch.call_args_list],
            list(ARCHIVES),
        )

    def test_windows_bundles_are_static_builds(self) -> None:
        # Only ffmpeg.exe and ffprobe.exe are extracted and shipped, so a
        # "-shared" build would leave them without the DLLs they load.
        for (platform_name, _), archive in ARCHIVES.items():
            if platform_name == "windows":
                self.assertNotIn("-shared", archive.filename)

    def test_every_bundle_is_pinned_by_release_and_checksum(self) -> None:
        # A floating release ("latest") would ship whatever was built that day.
        for key, archive in ARCHIVES.items():
            with self.subTest(target=key):
                self.assertRegex(archive.sha256, r"^[0-9a-f]{64}$")
                self.assertNotIn("latest", archive.url)
                self.assertNotIn("master", archive.filename)
                self.assertIn(archive.version, archive.url)

    def test_rejects_missing_audio_encoders(self) -> None:
        result = subprocess.CompletedProcess(
            args=[], returncode=0, stdout=" A....D aac AAC encoder\n", stderr=""
        )
        with (
            mock.patch("tools.build.media.subprocess.run", return_value=result),
            self.assertRaisesRegex(RuntimeError, "libmp3lame, libopus"),
        ):
            _validate_audio_encoders(Path("ffmpeg.exe"))

    def test_cache_detects_damaged_binary_and_invalid_metadata(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source_archive = root / "fixture.zip"
            with zipfile.ZipFile(source_archive, "w") as package:
                package.writestr("bin/ffmpeg.exe", b"good-ffmpeg")
                package.writestr("bin/ffprobe.exe", b"good-ffprobe")
            sha256 = hashlib.sha256(source_archive.read_bytes()).hexdigest()
            archive = Archive("fixture.zip", sha256, version="fixture-v1")
            output = root / "output"

            def download(_url: str, destination: Path) -> None:
                shutil.copy2(source_archive, destination)

            with (
                mock.patch.dict(ARCHIVES, {("windows", "x86_64"): archive}),
                mock.patch(
                    "tools.build.media._download", side_effect=download
                ) as fetch,
                mock.patch("tools.build.media._validate_audio_encoders"),
            ):
                target = fetch_bundle("windows", "x86_64", binary_root=output)
                metadata = json.loads((target / "bundle.json").read_text())
                self.assertEqual(
                    metadata["program_sha256"]["ffmpeg.exe"],
                    hashlib.sha256(b"good-ffmpeg").hexdigest(),
                )
                fetch_bundle("windows", "x86_64", binary_root=output)
                self.assertEqual(fetch.call_count, 1)

                (target / "ffmpeg.exe").write_bytes(b"damaged")
                fetch_bundle("windows", "x86_64", binary_root=output)
                self.assertEqual(fetch.call_count, 2)
                self.assertEqual((target / "ffmpeg.exe").read_bytes(), b"good-ffmpeg")

                (target / "bundle.json").write_text("{invalid", encoding="utf-8")
                fetch_bundle("windows", "x86_64", binary_root=output)
                self.assertEqual(fetch.call_count, 3)

    def test_a_new_pin_replaces_the_cached_bundle(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            pins = []
            for version in ("first", "second"):
                source = root / f"{version}.zip"
                with zipfile.ZipFile(source, "w") as package:
                    package.writestr("ffmpeg.exe", version)
                    package.writestr("ffprobe.exe", version)
                digest = hashlib.sha256(source.read_bytes()).hexdigest()
                pins.append(
                    (source, Archive(f"{version}.zip", digest, version=version))
                )
            current = [0]

            def download(_url: str, destination: Path) -> None:
                shutil.copy2(pins[current[0]][0], destination)

            with (
                mock.patch(
                    "tools.build.media._download", side_effect=download
                ) as fetch,
                mock.patch("tools.build.media._validate_audio_encoders"),
            ):
                with mock.patch.dict(ARCHIVES, {("windows", "x86_64"): pins[0][1]}):
                    target = fetch_bundle(
                        "windows", "x86_64", binary_root=root / "output"
                    )
                    fetch_bundle("windows", "x86_64", binary_root=root / "output")
                self.assertEqual(fetch.call_count, 1)
                current[0] = 1
                with mock.patch.dict(ARCHIVES, {("windows", "x86_64"): pins[1][1]}):
                    fetch_bundle("windows", "x86_64", binary_root=root / "output")
                self.assertEqual(fetch.call_count, 2)
                self.assertEqual((target / "ffmpeg.exe").read_bytes(), b"second")

    def test_unsupported_cli_target_fails(self) -> None:
        with (
            mock.patch(
                "sys.argv",
                [
                    "melody-fetch-media",
                    "--platform",
                    "linux",
                    "--architecture",
                    "arm",
                ],
            ),
            mock.patch("tools.build.media.fetch_bundle") as fetch,
            self.assertRaises(SystemExit) as error,
        ):
            main()
        self.assertEqual(error.exception.code, 2)
        fetch.assert_not_called()

    def test_nested_android_archive_extracts_both_programs(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            nested_archive = root / "ffmpeg.tar.xz"
            with tarfile.open(nested_archive, mode="w:xz") as package:
                for name, contents in (
                    ("bin/ffmpeg", b"android-ffmpeg"),
                    ("bin/ffprobe", b"android-ffprobe"),
                ):
                    member = tarfile.TarInfo(name)
                    member.size = len(contents)
                    package.addfile(member, io.BytesIO(contents))

            outer_archive = root / "android.zip"
            with zipfile.ZipFile(outer_archive, mode="w") as package:
                package.write(nested_archive, "ffmpeg.tar.xz")

            original_read = zipfile.ZipExtFile.read

            def bounded_read(stream, size=-1):
                if size < 0:
                    raise AssertionError("Nested archive was read without a size limit")
                return original_read(stream, size)

            with mock.patch.object(zipfile.ZipExtFile, "read", bounded_read):
                extracted = _extract_programs(outer_archive, root / "output")

            self.assertEqual(extracted["ffmpeg"].read_bytes(), b"android-ffmpeg")
            self.assertEqual(extracted["ffprobe"].read_bytes(), b"android-ffprobe")


if __name__ == "__main__":
    unittest.main()
