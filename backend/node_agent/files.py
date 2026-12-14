"""tus 1.0.0 resumable chunked upload handler, workspace file listing, and HTTP Range download."""

from __future__ import annotations

import base64
import inspect
import json
import mimetypes
import os
import re
import shutil
import threading
import uuid
from pathlib import Path
from typing import Any, Awaitable, Callable, Optional

from fastapi import APIRouter, HTTPException, Query, Request, Response

from ._protocol import FileEntry, now_ms

TUS_RESUMABLE_VERSION = "1.0.0"
TUS_EXTENSIONS = "creation,termination"
MAX_TUS_UPLOAD_BYTES = 1024 * 1024 * 1024  # 1 GiB safety cap

_RANGE_RE = re.compile(r"^bytes=(\d*)-(\d*)$")


class TusError(RuntimeError):
    """Base error for tus 1.0.0 operations."""


class TusNotFoundError(TusError):
    """Raised when a tus upload_id does not exist."""


class TusOffsetMismatchError(TusError):
    """Raised when PATCH Upload-Offset does not match server's current Upload-Offset."""

    def __init__(self, expected_offset: int, received_offset: int) -> None:
        super().__init__(
            f"Upload-Offset mismatch: server expects {expected_offset}, client sent {received_offset}"
        )
        self.expected_offset = expected_offset
        self.received_offset = received_offset


class RangeNotSatisfiableError(ValueError):
    """Raised when an HTTP Range header cannot be satisfied for the target file."""

    def __init__(self, file_size: int, message: str = "Requested range not satisfiable") -> None:
        super().__init__(message)
        self.file_size = file_size


def sanitize_filename(raw_name: str, *, fallback: Optional[str] = None) -> str:
    """Sanitize a filename against path traversal and illegal characters."""
    cleaned = (raw_name or "").replace("\x00", "").strip()
    # Reject explicit directory separators or traversal attempts
    if "/" in cleaned or "\\" in cleaned:
        cleaned = cleaned.replace("\\", "/").split("/")[-1].strip()
    if not cleaned or cleaned in {".", ".."}:
        if fallback:
            return fallback
        raise ValueError("Invalid or empty filename")
    # Strip Windows-forbidden filename characters while keeping UTF-8 filenames intact
    cleaned = re.sub(r'[<>:"|?*\x00-\x1f]', "_", cleaned).strip(". ")
    if not cleaned or cleaned in {".", ".."}:
        if fallback:
            return fallback
        raise ValueError("Filename became empty after sanitization")
    return cleaned


def parse_tus_metadata(header_value: Optional[str]) -> dict[str, str]:
    """Decode tus 1.0.0 `Upload-Metadata` header (`key base64_val,key2 base64_val2`)."""
    result: dict[str, str] = {}
    if not header_value:
        return result
    for entry in header_value.split(","):
        item = entry.strip()
        if not item:
            continue
        parts = item.split(None, 1)
        key = parts[0].strip()
        if not key:
            continue
        if len(parts) == 1:
            result[key] = ""
            continue
        b64_raw = parts[1].strip()
        padding = "=" * (-len(b64_raw) % 4)
        try:
            decoded = base64.b64decode((b64_raw + padding).encode("ascii"), validate=False)
            result[key] = decoded.decode("utf-8", errors="replace")
        except Exception:
            result[key] = b64_raw
    return result


def parse_http_range(range_header: str, file_size: int) -> tuple[int, int]:
    """Parse a single HTTP `Range: bytes=...` header into inclusive `(start, end)` bounds."""
    if file_size <= 0:
        raise RangeNotSatisfiableError(file_size, "Cannot satisfy range request on empty file")

    header = (range_header or "").strip()
    if "," in header:
        # Handle single byte-range requests cleanly (use first range if standard single-range expected)
        raise RangeNotSatisfiableError(file_size, "Multipart ranges are not supported")

    match = _RANGE_RE.match(header)
    if not match:
        raise RangeNotSatisfiableError(file_size, f"Malformed Range header: {range_header!r}")

    start_str, end_str = match.group(1), match.group(2)
    if not start_str and not end_str:
        raise RangeNotSatisfiableError(file_size, "Empty Range bounds")

    if not start_str:
        # Suffix range: bytes=-N (last N bytes)
        suffix = int(end_str)
        if suffix <= 0:
            raise RangeNotSatisfiableError(file_size, "Suffix length must be positive")
        start = max(0, file_size - suffix)
        end = file_size - 1
    else:
        start = int(start_str)
        end = int(end_str) if end_str else file_size - 1
        if start >= file_size:
            raise RangeNotSatisfiableError(file_size, "Range start beyond EOF")
        if end < start:
            raise RangeNotSatisfiableError(file_size, "Range end before range start")
        end = min(end, file_size - 1)

    return start, end


class TusFileManager:
    """Manages tus 1.0.0 resumable uploads, workspace `inbox`/`outbox` listing, and Range downloads."""

    def __init__(self, workspace_dir: str | Path, *, max_upload_bytes: int = MAX_TUS_UPLOAD_BYTES) -> None:
        self.workspace_dir = Path(workspace_dir)
        self.inbox_dir = self.workspace_dir / "inbox"
        self.outbox_dir = self.workspace_dir / "outbox"
        self.tus_dir = self.workspace_dir / ".tus_uploads"
        self.max_upload_bytes = int(max_upload_bytes)
        self._lock = threading.RLock()

    def ensure_dirs(self) -> None:
        self.inbox_dir.mkdir(parents=True, exist_ok=True)
        self.outbox_dir.mkdir(parents=True, exist_ok=True)
        self.tus_dir.mkdir(parents=True, exist_ok=True)

    def _meta_path(self, upload_id: str) -> Path:
        safe_id = sanitize_filename(upload_id)
        return self.tus_dir / f"{safe_id}.json"

    def _part_path(self, upload_id: str) -> Path:
        safe_id = sanitize_filename(upload_id)
        return self.tus_dir / f"{safe_id}.part"

    def _write_meta(self, upload_id: str, record: dict[str, Any]) -> None:
        meta_path = self._meta_path(upload_id)
        tmp_path = self.tus_dir / f"{upload_id}.json.tmp"
        tmp_path.write_text(json.dumps(record, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp_path, meta_path)

    def _read_meta(self, upload_id: str) -> Optional[dict[str, Any]]:
        try:
            meta_path = self._meta_path(upload_id)
        except ValueError:
            return None
        if not meta_path.exists():
            return None
        return json.loads(meta_path.read_text(encoding="utf-8"))

    def create_upload(
        self,
        upload_length: int,
        *,
        upload_metadata: Optional[str] = None,
    ) -> tuple[dict[str, Any], Optional[Path]]:
        """Initialize a new tus 1.0.0 upload session and pre-create its `.part` file."""
        if upload_length < 0:
            raise ValueError("Upload-Length must be non-negative")
        if upload_length > self.max_upload_bytes:
            raise ValueError(f"Upload-Length exceeds limit ({self.max_upload_bytes} bytes)")

        self.ensure_dirs()
        upload_id = uuid.uuid4().hex
        parsed_meta = parse_tus_metadata(upload_metadata)
        raw_filename = parsed_meta.get("filename") or parsed_meta.get("name") or f"{upload_id}.bin"
        filename = sanitize_filename(raw_filename, fallback=f"{upload_id}.bin")

        record: dict[str, Any] = {
            "upload_id": upload_id,
            "filename": filename,
            "upload_length": int(upload_length),
            "upload_offset": 0,
            "metadata": parsed_meta,
            "created_at_ms": now_ms(),
            "completed": False,
            "final_path": None,
        }

        with self._lock:
            part_path = self._part_path(upload_id)
            part_path.write_bytes(b"")
            finalized_path: Optional[Path] = None
            if upload_length == 0:
                finalized_path = self._finalize_locked(upload_id, record)
            else:
                self._write_meta(upload_id, record)
            return record, finalized_path

    def get_upload(self, upload_id: str) -> dict[str, Any]:
        """Fetch current tus upload state (for `HEAD /files/tus/{upload_id}`)."""
        with self._lock:
            record = self._read_meta(upload_id)
            if record is None:
                raise TusNotFoundError(f"Unknown tus upload_id '{upload_id}'")
            return record

    def patch_upload(
        self,
        upload_id: str,
        *,
        upload_offset: int,
        chunk: bytes,
    ) -> tuple[dict[str, Any], Optional[Path]]:
        """Append a chunk at `upload_offset`; finalize into `<workspace_dir>/inbox/` when complete."""
        with self._lock:
            record = self._read_meta(upload_id)
            if record is None:
                raise TusNotFoundError(f"Unknown tus upload_id '{upload_id}'")

            current_offset = int(record["upload_offset"])
            upload_length = int(record["upload_length"])

            if upload_offset != current_offset:
                raise TusOffsetMismatchError(current_offset, upload_offset)

            if record.get("completed"):
                if chunk:
                    raise ValueError("Upload is already completed")
                return record, Path(record["final_path"]) if record.get("final_path") else None

            new_offset = current_offset + len(chunk)
            if new_offset > upload_length:
                raise ValueError(
                    f"Chunk exceeds Upload-Length: {new_offset} > {upload_length}"
                )

            part_path = self._part_path(upload_id)
            if not part_path.exists():
                part_path.write_bytes(b"")

            # Open, seek, write, flush, and close immediately (Windows-safe file handle lifecycle).
            with open(part_path, "r+b") as fh:
                fh.seek(current_offset)
                if chunk:
                    fh.write(chunk)
                fh.flush()

            record["upload_offset"] = new_offset
            finalized_path: Optional[Path] = None
            if new_offset == upload_length:
                finalized_path = self._finalize_locked(upload_id, record)
            else:
                self._write_meta(upload_id, record)

            return record, finalized_path

    def _finalize_locked(self, upload_id: str, record: dict[str, Any]) -> Path:
        self.inbox_dir.mkdir(parents=True, exist_ok=True)
        part_path = self._part_path(upload_id)
        dest_path = self.inbox_dir / record["filename"]
        try:
            os.replace(part_path, dest_path)
        except OSError:
            shutil.move(str(part_path), str(dest_path))

        record["completed"] = True
        record["completed_at_ms"] = now_ms()
        record["final_path"] = str(dest_path)
        self._write_meta(upload_id, record)
        return dest_path

    def delete_upload(self, upload_id: str) -> bool:
        """Terminate and remove a tus upload session."""
        with self._lock:
            existed = False
            for path in (self._part_path(upload_id), self._meta_path(upload_id)):
                if path.exists():
                    path.unlink(missing_ok=True)
                    existed = True
            return existed

    def list_files(self, area: Optional[str] = None) -> list[FileEntry]:
        """Return `FileEntry` objects across `inbox` and `outbox` (or a single specified area)."""
        self.ensure_dirs()
        areas: list[tuple[str, Path]]
        if area == "inbox":
            areas = [("inbox", self.inbox_dir)]
        elif area == "outbox":
            areas = [("outbox", self.outbox_dir)]
        elif area == "workspace":
            areas = [("workspace", self.workspace_dir)]
        else:
            areas = [("inbox", self.inbox_dir), ("outbox", self.outbox_dir)]

        entries: list[FileEntry] = []
        for area_name, directory in areas:
            if not directory.exists():
                continue
            for item in sorted(directory.iterdir(), key=lambda p: p.name.lower()):
                if item.name.startswith("."):
                    continue
                if area_name == "workspace" and item.name in {"inbox", "outbox"}:
                    continue
                try:
                    stat = item.stat()
                except OSError:
                    continue
                entries.append(
                    FileEntry(
                        name=item.name,
                        size_bytes=0 if item.is_dir() else int(stat.st_size),
                        modified_ms=int(stat.st_mtime * 1000),
                        is_dir=item.is_dir(),
                        area=area_name,  # type: ignore[arg-type]
                    )
                )
        return entries

    def resolve_download_path(self, filename: str, *, area: Optional[str] = None) -> Optional[Path]:
        """Safely locate a downloadable file inside `inbox` or `outbox`."""
        try:
            safe_name = sanitize_filename(filename)
        except ValueError:
            return None

        search_dirs: list[Path]
        if area == "inbox":
            search_dirs = [self.inbox_dir]
        elif area == "outbox":
            search_dirs = [self.outbox_dir]
        else:
            search_dirs = [self.inbox_dir, self.outbox_dir, self.workspace_dir]

        for base_dir in search_dirs:
            candidate = (base_dir / safe_name).resolve()
            try:
                candidate.relative_to(base_dir.resolve())
            except ValueError:
                continue
            if candidate.is_file():
                return candidate
        return None

    def read_file_slice(
        self,
        path: Path,
        *,
        range_header: Optional[str] = None,
    ) -> tuple[bytes, int, Optional[tuple[int, int]]]:
        """Read either full file bytes or an exact HTTP `Range` slice `(start, end)`."""
        file_size = path.stat().st_size
        if not range_header:
            return path.read_bytes(), file_size, None

        start, end = parse_http_range(range_header, file_size)
        length = end - start + 1
        with open(path, "rb") as fh:
            fh.seek(start)
            data = fh.read(length)
        return data, file_size, (start, end)


def _check_tus_version(request: Request) -> None:
    tus_header = request.headers.get("tus-resumable")
    if tus_header is not None and tus_header.strip() != TUS_RESUMABLE_VERSION:
        raise HTTPException(
            status_code=412,
            detail=f"Unsupported Tus-Resumable version '{tus_header}'. Expected '{TUS_RESUMABLE_VERSION}'.",
            headers={"Tus-Version": TUS_RESUMABLE_VERSION},
        )


def build_files_router(
    file_manager: TusFileManager,
    *,
    on_upload_complete: Optional[Callable[[Path, dict[str, Any]], Awaitable[None] | None]] = None,
) -> APIRouter:
    """Build FastAPI router exposing tus 1.0.0 upload, file list, and HTTP Range download endpoints."""
    router = APIRouter(tags=["files"])

    async def _notify_complete(path: Path, record: dict[str, Any]) -> None:
        if on_upload_complete is None:
            return
        outcome = on_upload_complete(path, record)
        if inspect.isawaitable(outcome):
            await outcome

    @router.options("/files/tus")
    async def tus_options() -> Response:
        return Response(
            status_code=204,
            headers={
                "Tus-Resumable": TUS_RESUMABLE_VERSION,
                "Tus-Version": TUS_RESUMABLE_VERSION,
                "Tus-Extension": TUS_EXTENSIONS,
                "Tus-Max-Size": str(file_manager.max_upload_bytes),
            },
        )

    @router.post("/files/tus")
    async def tus_create(request: Request) -> Response:
        _check_tus_version(request)
        raw_len = request.headers.get("upload-length")
        if raw_len is None:
            raise HTTPException(status_code=400, detail="Missing required Upload-Length header")
        try:
            upload_length = int(raw_len.strip())
        except ValueError as exc:
            raise HTTPException(status_code=400, detail="Upload-Length must be an integer") from exc

        upload_metadata = request.headers.get("upload-metadata")
        initial_body = await request.body()
        try:
            record, finalized_path = file_manager.create_upload(
                upload_length,
                upload_metadata=upload_metadata,
            )
            if initial_body and finalized_path is None:
                record, finalized_path = file_manager.patch_upload(
                    record["upload_id"],
                    upload_offset=0,
                    chunk=initial_body,
                )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

        if finalized_path is not None:
            await _notify_complete(finalized_path, record)

        upload_id = record["upload_id"]
        location = f"/files/tus/{upload_id}"
        headers = {
            "Location": location,
            "Tus-Resumable": TUS_RESUMABLE_VERSION,
            "Upload-Offset": str(record["upload_offset"]),
            "Upload-Length": str(record["upload_length"]),
        }
        return Response(
            content=json.dumps(
                {
                    "upload_id": upload_id,
                    "filename": record["filename"],
                    "upload_length": record["upload_length"],
                    "upload_offset": record["upload_offset"],
                    "location": location,
                    "completed": record["completed"],
                }
            ),
            status_code=201,
            media_type="application/json",
            headers=headers,
        )

    @router.head("/files/tus/{upload_id}")
    async def tus_head(upload_id: str, request: Request) -> Response:
        _check_tus_version(request)
        try:
            record = file_manager.get_upload(upload_id)
        except TusNotFoundError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc

        return Response(
            status_code=200,
            headers={
                "Tus-Resumable": TUS_RESUMABLE_VERSION,
                "Upload-Offset": str(record["upload_offset"]),
                "Upload-Length": str(record["upload_length"]),
                "Cache-Control": "no-store",
            },
        )

    @router.patch("/files/tus/{upload_id}")
    async def tus_patch(upload_id: str, request: Request) -> Response:
        _check_tus_version(request)
        content_type = (request.headers.get("content-type") or "").split(";")[0].strip().lower()
        if content_type and content_type not in {
            "application/offset+octet-stream",
            "application/octet-stream",
        }:
            raise HTTPException(
                status_code=415,
                detail=f"Invalid Content-Type '{content_type}'; expected 'application/offset+octet-stream'",
            )

        raw_offset = request.headers.get("upload-offset")
        if raw_offset is None:
            raise HTTPException(status_code=400, detail="Missing required Upload-Offset header")
        try:
            upload_offset = int(raw_offset.strip())
        except ValueError as exc:
            raise HTTPException(status_code=400, detail="Upload-Offset must be an integer") from exc

        chunk = await request.body()
        try:
            record, finalized_path = file_manager.patch_upload(
                upload_id,
                upload_offset=upload_offset,
                chunk=chunk,
            )
        except TusNotFoundError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        except TusOffsetMismatchError as exc:
            raise HTTPException(
                status_code=409,
                detail=str(exc),
                headers={
                    "Tus-Resumable": TUS_RESUMABLE_VERSION,
                    "Upload-Offset": str(exc.expected_offset),
                },
            ) from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

        if finalized_path is not None:
            await _notify_complete(finalized_path, record)

        return Response(
            status_code=204,
            headers={
                "Tus-Resumable": TUS_RESUMABLE_VERSION,
                "Upload-Offset": str(record["upload_offset"]),
                "Upload-Length": str(record["upload_length"]),
            },
        )

    @router.delete("/files/tus/{upload_id}")
    async def tus_delete(upload_id: str, request: Request) -> Response:
        _check_tus_version(request)
        existed = file_manager.delete_upload(upload_id)
        if not existed:
            raise HTTPException(status_code=404, detail=f"Unknown tus upload_id '{upload_id}'")
        return Response(status_code=204, headers={"Tus-Resumable": TUS_RESUMABLE_VERSION})

    @router.get("/files/list")
    async def files_list(area: Optional[str] = Query(default=None)) -> dict[str, Any]:
        entries = file_manager.list_files(area=area)
        return {"files": [entry.model_dump(mode="json") for entry in entries]}

    @router.get("/files/download/{filename}")
    async def files_download(
        filename: str,
        request: Request,
        area: Optional[str] = Query(default=None),
    ) -> Response:
        target = file_manager.resolve_download_path(filename, area=area)
        if target is None:
            raise HTTPException(status_code=404, detail=f"File '{filename}' not found")

        mime_type, _ = mimetypes.guess_type(target.name)
        media_type = mime_type or "application/octet-stream"
        range_header = request.headers.get("range")

        try:
            data, file_size, byte_range = file_manager.read_file_slice(
                target,
                range_header=range_header,
            )
        except RangeNotSatisfiableError as exc:
            return Response(
                status_code=416,
                headers={
                    "Content-Range": f"bytes */{exc.file_size}",
                    "Accept-Ranges": "bytes",
                },
            )

        if byte_range is not None:
            start, end = byte_range
            return Response(
                content=data,
                status_code=206,
                media_type=media_type,
                headers={
                    "Content-Range": f"bytes {start}-{end}/{file_size}",
                    "Content-Length": str(len(data)),
                    "Accept-Ranges": "bytes",
                    "Content-Disposition": f'attachment; filename="{target.name}"',
                },
            )

        return Response(
            content=data,
            status_code=200,
            media_type=media_type,
            headers={
                "Content-Length": str(file_size),
                "Accept-Ranges": "bytes",
                "Content-Disposition": f'attachment; filename="{target.name}"',
            },
        )

    return router
