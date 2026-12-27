"""
Dataset downloader and archive extractor for RDD2022 (Road Damage Dataset 2022).
Handles official country subsets, checksum verification, and structured unpacking.
"""

import hashlib
from pathlib import Path
import stat
import sys
import tarfile
import tempfile
from typing import Dict, Optional
import zipfile

import requests
from tqdm import tqdm


class RDDDatasetDownloader:
    """
    Manages downloading and extracting official RDD2022 subsets.
    """

    OFFICIAL_SUBSET_URLS = {
        "Japan": "https://bigdatacup.s3.amazonaws.com/2022/CrOperation/RDD2022/Japan.tar.gz",
        "India": "https://bigdatacup.s3.amazonaws.com/2022/CrOperation/RDD2022/India.tar.gz",
        "Czech": "https://bigdatacup.s3.amazonaws.com/2022/CrOperation/RDD2022/Czech.tar.gz",
    }

    # Pinned SHA-256 checksums for official subsets (hex lowercase).
    # If a subset or custom URL has no pinned hash and no companion .sha256 file,
    # verification fails closed unless allow_unverified=True (--allow-unverified).
    OFFICIAL_SUBSET_SHA256: Dict[str, str] = {}

    def __init__(self, target_dir: str | Path = "data/raw", allow_unverified: bool = False):
        self.target_dir = Path(target_dir)
        self.target_dir.mkdir(parents=True, exist_ok=True)
        self.allow_unverified = allow_unverified

    @staticmethod
    def compute_sha256(file_path: Path, chunk_size: int = 1024 * 1024) -> str:
        """Computes the streaming SHA-256 hex digest of a file."""
        digest = hashlib.sha256()
        with open(file_path, "rb") as f:
            for chunk in iter(lambda: f.read(chunk_size), b""):
                digest.update(chunk)
        return digest.hexdigest()

    @classmethod
    def _resolve_expected_sha256(
        cls, file_path: Path, expected_sha256: Optional[str] = None
    ) -> Optional[str]:
        """Resolves expected SHA-256 from argument or companion .sha256 manifest."""
        if expected_sha256:
            return expected_sha256.strip().lower()
        sidecar = Path(f"{file_path}.sha256")
        if sidecar.is_file():
            content = sidecar.read_text(encoding="utf-8").strip()
            if content:
                return content.split()[0].lower()
        return None

    def verify_sha256(
        self,
        file_path: Path,
        expected_sha256: Optional[str] = None,
        allow_unverified: Optional[bool] = None,
    ) -> str:
        """
        Verifies a file's SHA-256 checksum against an expected digest or companion .sha256 file.
        Fails closed if the checksum mismatches or if no checksum is available unless
        allow_unverified=True (--allow-unverified) is explicitly set.
        """
        actual = self.compute_sha256(file_path)
        expected = self._resolve_expected_sha256(file_path, expected_sha256)
        unverified_ok = self.allow_unverified if allow_unverified is None else allow_unverified

        if expected is None:
            if unverified_ok:
                return actual
            raise ValueError(
                f"No pinned SHA-256 checksum found for '{file_path.name}'. "
                "Provide expected_sha256, a companion .sha256 file, or pass allow_unverified=True (--allow-unverified)."
            )

        if actual != expected:
            raise ValueError(
                f"SHA-256 checksum mismatch for '{file_path.name}': "
                f"expected {expected}, got {actual}"
            )
        return actual

    def download_file(self, url: str, output_path: Path) -> Path:
        """Downloads a remote file with streaming progress bar."""
        if output_path.exists() and output_path.stat().st_size > 0:
            print(f"Archive already exists at: {output_path}")
            return output_path

        output_path.parent.mkdir(parents=True, exist_ok=True)
        print(f"Downloading {url} -> {output_path}...")

        response_tmp: Optional[Path] = None
        try:
            with requests.get(url, stream=True, timeout=60) as response:
                response.raise_for_status()
                total_size = int(response.headers.get("content-length", 0))
                chunk_size = 1024 * 1024  # 1MB chunks

                with tempfile.NamedTemporaryFile(
                    dir=str(output_path.parent),
                    prefix=f".{output_path.name}.",
                    suffix=".tmp",
                    delete=False,
                ) as f, tqdm(
                    desc=output_path.name,
                    total=total_size,
                    unit="B",
                    unit_scale=True,
                    unit_divisor=1024,
                ) as bar:
                    response_tmp = Path(f.name)
                    for chunk in response.iter_content(chunk_size=chunk_size):
                        if chunk:
                            f.write(chunk)
                            bar.update(len(chunk))

            response_tmp.replace(output_path)
            response_tmp = None
        finally:
            if response_tmp is not None and response_tmp.exists():
                response_tmp.unlink(missing_ok=True)

        return output_path

    @staticmethod
    def _validate_member_path(member_name: str, dest: Path) -> Path:
        """Validates an archive member name against path traversal and absolute paths."""
        if not member_name:
            raise ValueError("Empty archive member name is not allowed.")
        normalized = member_name.replace("\\", "/")
        member_rel = Path(normalized)
        if member_rel.is_absolute() or ".." in member_rel.parts:
            raise ValueError(f"Unsafe archive member path detected: '{member_name}'")

        dest_resolved = dest.resolve()
        member_resolved = (dest_resolved / member_rel).resolve()
        if not member_resolved.is_relative_to(dest_resolved):
            raise ValueError(
                f"Archive member '{member_name}' escapes destination '{dest_resolved}'."
            )
        return member_resolved

    @classmethod
    def _safe_extract_tar(cls, tar: tarfile.TarFile, dest: Path) -> None:
        """Safely extracts tar members after rejecting links and path traversal."""
        for member in tar.getmembers():
            if member.issym() or member.islnk():
                raise ValueError(
                    f"Unsafe link member in tar archive rejected: '{member.name}'"
                )
            cls._validate_member_path(member.name, dest)

        if sys.version_info >= (3, 12):
            tar.extractall(path=str(dest), filter="data")
        else:
            tar.extractall(path=str(dest))

    @classmethod
    def _safe_extract_zip(cls, zf: zipfile.ZipFile, dest: Path) -> None:
        """Safely extracts zip members after rejecting symlinks and path traversal."""
        for info in zf.infolist():
            mode = info.external_attr >> 16
            if stat.S_ISLNK(mode):
                raise ValueError(
                    f"Unsafe symlink member in zip archive rejected: '{info.filename}'"
                )
            cls._validate_member_path(info.filename, dest)

        zf.extractall(path=str(dest))

    def extract_archive(self, archive_path: Path, extract_to: Optional[Path] = None) -> Path:
        """Safely extracts .tar.gz or .zip archives."""
        extract_to = extract_to or self.target_dir
        extract_to.mkdir(parents=True, exist_ok=True)
        print(f"Extracting {archive_path.name} to {extract_to}...")

        if tarfile.is_tarfile(str(archive_path)):
            with tarfile.open(str(archive_path), "r:*") as tar:
                self._safe_extract_tar(tar, extract_to)
        elif zipfile.is_zipfile(str(archive_path)):
            with zipfile.ZipFile(str(archive_path), "r") as zf:
                self._safe_extract_zip(zf, extract_to)
        else:
            raise ValueError(f"Unsupported archive format: {archive_path}")

        print("Extraction complete.")
        return extract_to

    def download_country_subset(
        self,
        country: str = "Japan",
        expected_sha256: Optional[str] = None,
        allow_unverified: Optional[bool] = None,
    ) -> Path:
        """Downloads, verifies SHA-256 checksum, and extracts a specific country subset."""
        if country not in self.OFFICIAL_SUBSET_URLS:
            raise ValueError(f"Unknown country subset '{country}'. Choose from: {list(self.OFFICIAL_SUBSET_URLS.keys())}")

        url = self.OFFICIAL_SUBSET_URLS[country]
        archive_name = f"{country}.tar.gz"
        archive_path = self.target_dir / archive_name

        self.download_file(url, archive_path)
        pinned_hash = expected_sha256 or self.OFFICIAL_SUBSET_SHA256.get(country)
        self.verify_sha256(
            archive_path,
            expected_sha256=pinned_hash,
            allow_unverified=allow_unverified,
        )
        extracted_path = self.extract_archive(archive_path, self.target_dir / country)
        return extracted_path
