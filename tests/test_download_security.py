"""Unit tests for archive extraction safety and SHA-256 verification in download.py."""

import hashlib
import io
import stat
import tarfile
import zipfile
from pathlib import Path

import pytest

from road_damage.data.download import RDDDatasetDownloader


def _create_zip(path: Path, entries: list[tuple[str, bytes, int | None]]) -> None:
    with zipfile.ZipFile(path, "w") as zf:
        for name, data, mode in entries:
            info = zipfile.ZipInfo(name)
            if mode is not None:
                info.external_attr = mode << 16
            zf.writestr(info, data)


def _create_tar_gz(
    path: Path,
    entries: list[tuple[str, bytes, bytes, str]],
) -> None:
    with tarfile.open(path, "w:gz") as tar:
        for name, data, type_flag, linkname in entries:
            info = tarfile.TarInfo(name=name)
            info.type = type_flag
            if linkname:
                info.linkname = linkname
            if type_flag == tarfile.REGTYPE:
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
            else:
                tar.addfile(info)


def test_zip_slip_traversal_rejected(tmp_path: Path) -> None:
    downloader = RDDDatasetDownloader(tmp_path / "dl")
    archive = tmp_path / "evil.zip"
    _create_zip(archive, [("../evil.txt", b"pwned", None)])

    with pytest.raises(ValueError, match="Unsafe archive member path"):
        downloader.extract_archive(archive, tmp_path / "out")

    assert not (tmp_path / "evil.txt").exists()


def test_zip_symlink_rejected(tmp_path: Path) -> None:
    downloader = RDDDatasetDownloader(tmp_path / "dl")
    archive = tmp_path / "symlink.zip"
    _create_zip(archive, [("link.txt", b"/etc/passwd", stat.S_IFLNK | 0o777)])

    with pytest.raises(ValueError, match="Unsafe symlink member"):
        downloader.extract_archive(archive, tmp_path / "out")


def test_tar_slip_traversal_rejected(tmp_path: Path) -> None:
    downloader = RDDDatasetDownloader(tmp_path / "dl")
    archive = tmp_path / "evil.tar.gz"
    _create_tar_gz(archive, [("../evil.txt", b"pwned", tarfile.REGTYPE, "")])

    with pytest.raises(ValueError, match="Unsafe archive member path"):
        downloader.extract_archive(archive, tmp_path / "out")

    assert not (tmp_path / "evil.txt").exists()


def test_tar_symlink_and_hardlink_rejected(tmp_path: Path) -> None:
    downloader = RDDDatasetDownloader(tmp_path / "dl")

    sym_archive = tmp_path / "sym.tar.gz"
    _create_tar_gz(sym_archive, [("sym.txt", b"", tarfile.SYMTYPE, "/etc/passwd")])
    with pytest.raises(ValueError, match="Unsafe link member"):
        downloader.extract_archive(sym_archive, tmp_path / "out_sym")

    lnk_archive = tmp_path / "lnk.tar.gz"
    _create_tar_gz(lnk_archive, [("lnk.txt", b"", tarfile.LNKTYPE, "/etc/passwd")])
    with pytest.raises(ValueError, match="Unsafe link member"):
        downloader.extract_archive(lnk_archive, tmp_path / "out_lnk")


def test_valid_archives_extract_safely(tmp_path: Path) -> None:
    downloader = RDDDatasetDownloader(tmp_path / "dl")

    zpath = tmp_path / "ok.zip"
    _create_zip(zpath, [("nested/ok.txt", b"hello", None)])
    zout = downloader.extract_archive(zpath, tmp_path / "zout")
    assert (zout / "nested" / "ok.txt").read_bytes() == b"hello"

    tpath = tmp_path / "ok.tar.gz"
    _create_tar_gz(tpath, [("nested/ok.txt", b"world", tarfile.REGTYPE, "")])
    tout = downloader.extract_archive(tpath, tmp_path / "tout")
    assert (tout / "nested" / "ok.txt").read_bytes() == b"world"


def test_sha256_verification_pass_mismatch_and_fail_closed(tmp_path: Path) -> None:
    downloader = RDDDatasetDownloader(tmp_path / "dl")
    sample = tmp_path / "sample.bin"
    payload = b"road-damage-dataset-payload"
    sample.write_bytes(payload)
    expected = hashlib.sha256(payload).hexdigest()

    assert downloader.verify_sha256(sample, expected_sha256=expected) == expected

    with pytest.raises(ValueError, match="SHA-256 checksum mismatch"):
        downloader.verify_sha256(sample, expected_sha256="0" * 64)

    with pytest.raises(ValueError, match="No pinned SHA-256 checksum"):
        downloader.verify_sha256(sample)

    assert downloader.verify_sha256(sample, allow_unverified=True) == expected

    sidecar = tmp_path / "sample.bin.sha256"
    sidecar.write_text(f"{expected}  sample.bin\n", encoding="utf-8")
    assert downloader.verify_sha256(sample) == expected
