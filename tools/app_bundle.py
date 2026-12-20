#!/usr/bin/env python3
# tools/app_bundle.py — increment A0 of docs/AeroSLS-App-Bundle-Plan-v0.1.md:
# the bundle header, the canonical form the identity digest is taken over, a
# host-side reader/writer, and the pin that refuses a layout or version drift
# by name.
#
# ─── Why this is host-side Python and not kernel C ─────────────────────────
# A0 is deliberately source-only (§5, §6 of the plan): this host has no gcc,
# no binutils and no qemu, so anything under kernel/ could be written here and
# never built, never booted, and never once observed to behave. The header is a
# format, and a format is verifiable by round-tripping bytes on the host that
# writes and reads them. A1 replaces this writer with the kernel's capture
# path; the format, and this file's refusals, stay the contract.
#
# ─── What a bundle is ──────────────────────────────────────────────────────
#
#     header (512 bytes) | record (EnvCkptRecord) | payload | extent
#
# The header is fixed-size and little-endian. The three parts that follow are
# opaque byte strings to this tool: the record is `struct EnvCkptRecord`
# (kernel/env_ckpt.h) with the layout pinned below, the payload is the
# sidecars' captured frames (kernel/env_payload.h) and the extent is the
# environment's 1 MiB durable device (kernel/env_storage.h).
#
# ─── The digest, and the canonical form it is taken over ───────────────────
# SHA-256 over
#
#     canonical_header || canonical_record || payload || extent
#
# where the canonical forms drop exactly the facts that §4 re-keys at import:
#
#     header.digest           (the value being computed)
#     header.captured_partition / captured_index  (provenance, not identity)
#     record.sequence, partition_id, index, console_id, chans, state_lba
#
# This is §2.1's rule and it is the whole point of the canonical form: an
# imported bundle must digest identically before and after import, or the
# digest records where a bundle sits rather than what it contains. The
# placement offsets are NOT hardcoded guesses — `pin` re-derives them from
# kernel/env_ckpt.h by walking the struct, and refuses if they disagree with
# the table below.
#
# Each part also carries its own digest (`record_digest`, `payload_digest`,
# `extent_digest`) so an import can refuse the part that is wrong instead of
# the whole bundle, and a version (`BUNDLE_VERSION` here, the record's own
# `version` field inside the record) so a bundle written against a different
# layout is refused by name rather than misread.
#
# ─── Classes: plain, cold, warm ────────────────────────────────────────────
# `write` builds three kinds of bundle. A plain bundle (no flags) is A0's. A
# cold bundle (`--manifest`) carries no usable record and launches through A1b's
# path. A WARM bundle (`--warm-record`) carries a full EnvCkptRecord with the
# bundle mark (ENV_CKPT_FLAG_FROM_BUNDLE) plus the captured payload, which is
# the input A2's import gate reads. The bundle mark lives in the RECORD, not in
# the header's flags word, so a warm bundle stays readable by the A1a reader.
#
# ─── Refusals are named, not just non-zero ─────────────────────────────────
# Every refusal is a code, so a smoke can require the RIGHT one and a kernel
# import can map it onto the same refusal surface the rest of this subsystem
# uses. Exit 1 means "refused" and the code is on stderr; exit 2 means this
# tool could not evaluate the bundle at all (missing file, bad argument),
# which must never look like a pass.
#
# ─── Stdlib only, on purpose ───────────────────────────────────────────────
# This runs on CI's verify job and on a fresh build host before anything is
# installed. `tests/app_bundle_check.sh` enforces the allowlist.

import argparse
import hashlib
import os
import re
import struct
import sys
import tempfile

# ─── Header format ─────────────────────────────────────────────────────────
MAGIC = b"SLSAB001"
BUNDLE_VERSION = 1
HEADER_SIZE = 512
DIGEST_LEN = 32
NAME_MAX = 64
APP_VERSION_MAX = 32
ARCH_MAX = 16

# Field offsets, in the order the header is laid down. Kept as constants
# because the digest zeroes specific runs; `_header()` and the offsets must
# stay in step, which `_static_header_check()` asserts at import time.
OFF_MAGIC = 0
OFF_VERSION = 8
OFF_HEADER_SIZE = 12
OFF_DIGEST = 16
OFF_RECORD_DIGEST = 48
OFF_PAYLOAD_DIGEST = 80
OFF_EXTENT_DIGEST = 112
OFF_RECORD_LEN = 144
OFF_PAYLOAD_LEN = 152
OFF_EXTENT_LEN = 160
OFF_RECORD_VERSION = 168
OFF_RECORD_SIZE = 172
OFF_CAPTURED_PARTITION = 176
OFF_CAPTURED_INDEX = 180
OFF_FLAGS = 184
OFF_NAME_LEN = 188
OFF_NAME = 192
OFF_APP_VERSION = 256
OFF_ARCH = 288
OFF_RESERVED = 304
OFF_MANIFEST_LEN = 304   # u64 at the head of the reserved run (A1b, cold)
OFF_MANIFEST_ZONE = 312  # everything from here to the end of the header is zero

# ─── A1b: the cold class, as a LENGTH ──────────────────────────────────────
# A cold bundle must carry a packed 310 sidecar manifest AND the app's image
# bytes, because cap_create_sidecar() runs from a manifest and there is no
# execve. Rather than move every header field (which would break every A0
# reader for a content change), the cold layout rides only the head of the
# reserved run:
#
#     reserved[0..8]   =>  manifest_len (u64); zero means a plain bundle
#     nonzero          =>  payload = manifest || image
#
# There is no flag to disagree with the length. A1a's kernel reader zero-checks
# that whole run, so an old reader refuses a cold bundle by name instead of
# treating it as a blob of image bytes it does not understand. No flag bit is
# defined yet, so any nonzero flags word is refused by name.
AB_KNOWN_FLAGS = 0x0

DIGEST_RUN = (OFF_DIGEST, DIGEST_LEN)
PROVENANCE_RUNS = ((OFF_CAPTURED_PARTITION, 4), (OFF_CAPTURED_INDEX, 4))

# "<" little-endian, no implicit padding: 8 + 4 + 4 + 4*32 + 3*8 + 6*4
# + 64 + 32 + 16 + 208 = 512.
_HEADER = struct.Struct(
    "<8sII32s32s32s32sQQQIIIIII64s32s16s208s")

# ─── Record pin ────────────────────────────────────────────────────────────
# Mirrors kernel/env_ckpt.h. `pin` re-derives every one of these from the
# header itself and refuses a disagreement, so this table cannot rot into a
# comment: a field inserted in the middle of struct EnvCkptRecord moves a
# placement offset here and the pin goes red by name.
RECORD_MAGIC = 0x534C53454E564B31   # "SLSENVK1"
RECORD_VERSION = 2
RECORD_SIZE = 784
RECORD_NAME_LEN = 24
RECORD_MAX_REGIONS = 3
RECORD_MAX_TASKS = 10
RECORD_MAX_CHANS = 4
REGION_SIZE = 16
TASK_SIZE = 64

# The placement facts §4 re-keys, as (offset, length) runs into the record.
# Zeroed in canonical form only for a record whose version is RECORD_VERSION:
# a version this tool does not know is refused before canonicalization, never
# guessed at.
PLACEMENT_RUNS = (
    (16, 8),    # sequence
    (24, 4),    # partition_id
    (28, 4),    # index
    (36, 4),    # console_id
    (56, 16),   # chans[4]
    (72, 8),    # state_lba
)
REC_OFF_MAGIC = 0
REC_OFF_VERSION = 8
REC_OFF_SIZE = 12

# The rest of the record, as offsets, for the WARM writer (A2). PLACEMENT_RUNS
# above already pins sequence/partition/index/console/chans/state_lba; these are
# the fields a warm record must also survive a round trip with. `pin` walks the
# struct and refuses if any of them moves, so neither table can rot alone.
REC_OFF_FLAGS = 40
REC_OFF_N_TASKS = 44
REC_OFF_N_REGIONS = 48
REC_OFF_N_CHANS = 52
REC_OFF_STATE_SECTORS = 80
REC_OFF_STATE_BYTES = 88
REC_OFF_REGIONS = 96
REC_OFF_TASKS = 144

# The two flag bits a warm record carries, from kernel/env_ckpt.h. The bundle
# mark is what A2's admission gate requires and what the crash-replay path
# refuses; `pin` refuses if the header moves either value.
REC_FLAG_QUIESCED = 0x0001
REC_FLAG_FROM_BUNDLE = 0x0004

# ─── The warm class (A2's input) ───────────────────────────────────────────
# Until A3 captures a real environment, A2's import gate needs a bundle whose
# RECORD is a full warm record: three kind-labelled regions, two sidecar tasks,
# four channels, a storage extent and the bundle mark. `write --warm-record`
# synthesizes exactly that from the layout pinned above, so the record cannot
# drift away from kernel/env_ckpt.h. The placement it describes is fixed and
# printed by the host test; a real capture replaces these values, not the shape.
WARM_SEQUENCE = 41          # deliberately NOT a boot's first sequence
WARM_PARTITION_ID = 1
WARM_INDEX = 0
WARM_REGIONS = (
    # base, frames, kind (POSIX heap, ramdisk heap, ramdisk storage)
    (0x100000, 1024, 1),
    (0x200000, 64, 2),
    (0x300000, 256, 3),
)
WARM_CHANS = (0x11, 0x12, 0x13, 0x14)
WARM_STATE_LBA = 1130496
WARM_TASKS = (
    # name, kind, cap_count, entry, stack_bottom, stack_top
    ("aerosls.posix.0", 0, 5, 0x401000, 0x700000, 0x701000),
    ("drv.ramdisk.0", 1, 4, 0x402000, 0x702000, 0x703000),
)

# ─── Refusals ──────────────────────────────────────────────────────────────
AB_REFUSE_TRUNCATED = "AB_REFUSE_TRUNCATED"
AB_REFUSE_MAGIC = "AB_REFUSE_MAGIC"
AB_REFUSE_HEADER_SIZE = "AB_REFUSE_HEADER_SIZE"
AB_REFUSE_VERSION = "AB_REFUSE_VERSION"
AB_REFUSE_RESERVED = "AB_REFUSE_RESERVED"
AB_REFUSE_LENGTH = "AB_REFUSE_LENGTH"
AB_REFUSE_RECORD_MAGIC = "AB_REFUSE_RECORD_MAGIC"
AB_REFUSE_RECORD_VERSION = "AB_REFUSE_RECORD_VERSION"
AB_REFUSE_RECORD_SIZE = "AB_REFUSE_RECORD_SIZE"
AB_REFUSE_RECORD_DIGEST = "AB_REFUSE_RECORD_DIGEST"
AB_REFUSE_PAYLOAD_DIGEST = "AB_REFUSE_PAYLOAD_DIGEST"
AB_REFUSE_EXTENT_DIGEST = "AB_REFUSE_EXTENT_DIGEST"
AB_REFUSE_DIGEST = "AB_REFUSE_DIGEST"
AB_REFUSE_PIN = "AB_REFUSE_PIN"
AB_REFUSE_FLAGS = "AB_REFUSE_FLAGS"
AB_REFUSE_MANIFEST = "AB_REFUSE_MANIFEST"


class BundleRefusal(Exception):
    def __init__(self, code, detail):
        Exception.__init__(self, "%s: %s" % (code, detail))
        self.code = code
        self.detail = detail


def _refuse(code, detail):
    raise BundleRefusal(code, detail)


def _static_header_check():
    """The offsets above and the struct format must describe one header."""
    if _HEADER.size != HEADER_SIZE:
        raise BundleRefusal(AB_REFUSE_HEADER_SIZE,
                            "header struct is %d bytes, not %d"
                            % (_HEADER.size, HEADER_SIZE))
    # Touching every field by offset once catches a typo here at import time
    # rather than after a digest mismatch on someone's bundle.
    expected = (OFF_MAGIC, OFF_VERSION, OFF_HEADER_SIZE, OFF_DIGEST,
                OFF_RECORD_DIGEST, OFF_PAYLOAD_DIGEST, OFF_EXTENT_DIGEST,
                OFF_RECORD_LEN, OFF_PAYLOAD_LEN, OFF_EXTENT_LEN,
                OFF_RECORD_VERSION, OFF_RECORD_SIZE, OFF_CAPTURED_PARTITION,
                OFF_CAPTURED_INDEX, OFF_FLAGS, OFF_NAME_LEN, OFF_NAME,
                OFF_APP_VERSION, OFF_ARCH, OFF_RESERVED)
    units = re.findall(r"(\d*)([a-zA-Z])", _HEADER.format[1:])
    if len(units) != len(expected):
        raise BundleRefusal(AB_REFUSE_HEADER_SIZE,
                            "header has %d fields, offsets list %d"
                            % (len(units), len(expected)))
    sizes = {"s": 1, "I": 4, "Q": 8}
    off = 0
    for (count, code), want in zip(units, expected):
        if off != want:
            raise BundleRefusal(AB_REFUSE_HEADER_SIZE,
                                "field %r starts at %d, offsets say %d"
                                % (code, off, want))
        if code not in sizes:
            raise BundleRefusal(AB_REFUSE_HEADER_SIZE,
                                "unhandled header code %r" % code)
        off += int(count or 1) * sizes[code]
    if off != HEADER_SIZE:
        raise BundleRefusal(AB_REFUSE_HEADER_SIZE,
                            "fields end at %d, header is %d"
                            % (off, HEADER_SIZE))


def _sha(data):
    return hashlib.sha256(data).digest()


def _zero_runs(buf, runs):
    out = bytearray(buf)
    for off, length in runs:
        out[off:off + length] = b"\x00" * length
    return bytes(out)


def canonical_header(header):
    """The header as the identity digest sees it: no digest, no provenance."""
    return _zero_runs(header, (DIGEST_RUN,) + PROVENANCE_RUNS)


def canonical_record(record, record_version):
    """The record with its placement facts zeroed (§2.1, §4)."""
    if record_version != RECORD_VERSION:
        _refuse(AB_REFUSE_RECORD_VERSION,
                "record version %d has no canonical form in this tool"
                % record_version)
    return _zero_runs(record, PLACEMENT_RUNS)


def _pack_header(h):
    return _HEADER.pack(
        MAGIC, h["version"], HEADER_SIZE,
        h["digest"], h["record_digest"], h["payload_digest"],
        h["extent_digest"],
        h["record_len"], h["payload_len"], h["extent_len"],
        h["record_version"], h["record_size"],
        h["captured_partition"], h["captured_index"],
        h["flags"], h["name_len"],
        h["name"], h["app_version"], h["arch"],
        h["manifest_len"].to_bytes(8, "little") + b"\x00" * 200)


def _unpack_header(raw):
    (magic, version, header_size, digest, record_digest, payload_digest,
     extent_digest, record_len, payload_len, extent_len, record_version,
     record_size, captured_partition, captured_index, flags, name_len,
     name, app_version, arch, reserved) = _HEADER.unpack(raw)
    return {
        "magic": magic, "version": version, "header_size": header_size,
        "digest": digest, "record_digest": record_digest,
        "payload_digest": payload_digest, "extent_digest": extent_digest,
        "record_len": record_len, "payload_len": payload_len,
        "extent_len": extent_len, "record_version": record_version,
        "record_size": record_size,
        "captured_partition": captured_partition,
        "captured_index": captured_index, "flags": flags,
        "name_len": name_len, "name": name, "app_version": app_version,
        "arch": arch, "reserved": reserved,
    }


def _text_field(value, limit, what):
    if not isinstance(value, str):
        _refuse(AB_REFUSE_LENGTH, "%s must be text" % what)
    try:
        raw = value.encode("ascii")
    except UnicodeEncodeError:
        _refuse(AB_REFUSE_LENGTH, "%s must be ASCII" % what)
    if len(raw) == 0 or len(raw) > limit:
        _refuse(AB_REFUSE_LENGTH, "%s must be 1..%d bytes" % (what, limit))
    return raw.ljust(limit, b"\x00")


def build_bundle(record, payload, extent, name, app_version, arch,
                 captured_partition=0, captured_index=0, flags=0,
                 manifest=b""):
    """Serialize a bundle. Returns bytes; the digest is computed last.

    `manifest` is the A1b cold class: its bytes go in front of `payload` (the
    image), the header's flags word says so, and its length rides the head of
    the reserved run. Empty means "a plain bundle", byte-for-byte what A0
    wrote.
    """
    if flags & ~AB_KNOWN_FLAGS:
        _refuse(AB_REFUSE_FLAGS,
                "flags 0x%x carry bits this format does not define" % flags)
    manifest_len = 0
    if manifest:
        manifest_len = len(manifest)
        payload = manifest + payload
    name_raw = _text_field(name, NAME_MAX, "app name")
    version_raw = _text_field(app_version, APP_VERSION_MAX, "app version")
    arch_raw = _text_field(arch, ARCH_MAX, "target arch")

    if len(record) != RECORD_SIZE:
        _refuse(AB_REFUSE_RECORD_SIZE,
                "record is %d bytes, this format pins %d"
                % (len(record), RECORD_SIZE))
    if record[REC_OFF_MAGIC:REC_OFF_MAGIC + 8] != \
            struct.pack("<Q", RECORD_MAGIC):
        _refuse(AB_REFUSE_RECORD_MAGIC, "record does not start with SLSENVK1")
    (rec_version,) = struct.unpack_from("<I", record, REC_OFF_VERSION)
    (rec_size,) = struct.unpack_from("<I", record, REC_OFF_SIZE)
    if rec_version != RECORD_VERSION:
        _refuse(AB_REFUSE_RECORD_VERSION,
                "record says version %d, format is %d"
                % (rec_version, RECORD_VERSION))
    if rec_size != RECORD_SIZE:
        _refuse(AB_REFUSE_RECORD_SIZE,
                "record says size %d, format is %d" % (rec_size, RECORD_SIZE))

    rec_canon = canonical_record(record, rec_version)
    record_digest = _sha(rec_canon)
    payload_digest = _sha(payload)
    extent_digest = _sha(extent)

    header = {
        "version": BUNDLE_VERSION, "digest": b"\x00" * DIGEST_LEN,
        "record_digest": record_digest,
        "payload_digest": payload_digest,
        "extent_digest": extent_digest,
        "record_len": len(record), "payload_len": len(payload),
        "extent_len": len(extent),
        "record_version": rec_version, "record_size": rec_size,
        "captured_partition": captured_partition,
        "captured_index": captured_index, "flags": flags,
        "name_len": len(name_raw), "name": name_raw,
        "app_version": version_raw, "arch": arch_raw,
        "manifest_len": manifest_len,
    }
    header["digest"] = _sha(canonical_header(_pack_header(header)) +
                            rec_canon + payload + extent)
    return _pack_header(header) + record + payload + extent


def read_bundle(raw):
    """Verify and split a bundle. Refuses by name, never half-accepts."""
    if len(raw) < HEADER_SIZE:
        _refuse(AB_REFUSE_TRUNCATED,
                "%d bytes is less than one %d-byte header"
                % (len(raw), HEADER_SIZE))
    h = _unpack_header(raw[:HEADER_SIZE])
    if h["magic"] != MAGIC:
        _refuse(AB_REFUSE_MAGIC, "magic is %r, expected %r"
                % (h["magic"], MAGIC))
    if h["header_size"] != HEADER_SIZE:
        _refuse(AB_REFUSE_HEADER_SIZE,
                "header says %d bytes, format is %d"
                % (h["header_size"], HEADER_SIZE))
    if h["version"] != BUNDLE_VERSION:
        _refuse(AB_REFUSE_VERSION,
                "bundle version %d, this format encodes %d"
                % (h["version"], BUNDLE_VERSION))
    # A1b: the reserved run's head is the cold layout's manifest length. The
    # rest of the run must still be zero, and a plain bundle must leave the
    # whole run zero — so an A0 bundle and a cold bundle never share bytes
    # under one version.
    manifest_len, reserved_rest = struct.unpack_from("<Q", h["reserved"], 0)[0], h["reserved"][8:]
    if reserved_rest != b"\x00" * 200:
        _refuse(AB_REFUSE_RESERVED, "reserved bytes past the manifest length are not zero")
    if h["flags"] & ~AB_KNOWN_FLAGS:
        _refuse(AB_REFUSE_FLAGS,
                "flags 0x%x carry bits this format does not define" % h["flags"])

    total = HEADER_SIZE + h["record_len"] + h["payload_len"] + h["extent_len"]
    if total != len(raw):
        _refuse(AB_REFUSE_LENGTH,
                "parts declare %d bytes, file is %d"
                % (total, len(raw)))

    off = HEADER_SIZE
    record = raw[off:off + h["record_len"]]
    off += h["record_len"]
    payload = raw[off:off + h["payload_len"]]
    off += h["payload_len"]
    extent = raw[off:off + h["extent_len"]]

    if h["record_version"] != RECORD_VERSION:
        _refuse(AB_REFUSE_RECORD_VERSION,
                "bundle carries record version %d, this tool pins %d"
                % (h["record_version"], RECORD_VERSION))
    if h["record_size"] != RECORD_SIZE or len(record) != RECORD_SIZE:
        _refuse(AB_REFUSE_RECORD_SIZE,
                "bundle carries a %d-byte record (declares %d), pinned %d"
                % (len(record), h["record_size"], RECORD_SIZE))
    if record[REC_OFF_MAGIC:REC_OFF_MAGIC + 8] != \
            struct.pack("<Q", RECORD_MAGIC):
        _refuse(AB_REFUSE_RECORD_MAGIC, "record does not start with SLSENVK1")
    (rec_version,) = struct.unpack_from("<I", record, REC_OFF_VERSION)
    (rec_size,) = struct.unpack_from("<I", record, REC_OFF_SIZE)
    if rec_version != h["record_version"]:
        _refuse(AB_REFUSE_RECORD_VERSION,
                "record says version %d, header says %d"
                % (rec_version, h["record_version"]))
    if rec_size != h["record_size"]:
        _refuse(AB_REFUSE_RECORD_SIZE,
                "record says size %d, header says %d"
                % (rec_size, h["record_size"]))
    if h["name_len"] == 0 or h["name_len"] > NAME_MAX:
        _refuse(AB_REFUSE_LENGTH, "name length %d out of range" % h["name_len"])

    # The cold split: payload = manifest || image. The manifest is opaque to
    # this tool (the kernel's 310 parser owns its shape); only its length is
    # the format's business, and it must fit inside the payload it shares.
    if manifest_len != 0:
        if manifest_len > len(payload):
            _refuse(AB_REFUSE_MANIFEST,
                    "manifest says %d bytes, payload holds %d"
                    % (manifest_len, len(payload)))
        manifest, image = payload[:manifest_len], payload[manifest_len:]
        if len(image) == 0:
            _refuse(AB_REFUSE_MANIFEST, "the cold payload carries no image bytes")
    else:
        manifest, image = b"", payload

    rec_canon = canonical_record(record, rec_version)

    if _sha(rec_canon) != h["record_digest"]:
        _refuse(AB_REFUSE_RECORD_DIGEST,
                "record content does not match its digest")
    if _sha(payload) != h["payload_digest"]:
        _refuse(AB_REFUSE_PAYLOAD_DIGEST,
                "payload content does not match its digest")
    if _sha(extent) != h["extent_digest"]:
        _refuse(AB_REFUSE_EXTENT_DIGEST,
                "extent content does not match its digest")

    want = _sha(canonical_header(raw[:HEADER_SIZE]) + rec_canon +
                payload + extent)
    if want != h["digest"]:
        _refuse(AB_REFUSE_DIGEST,
                "bundle digest %s, computed %s"
                % (h["digest"].hex(), want.hex()))

    return {"header": h, "record": record, "payload": payload,
            "manifest": manifest, "image": image,
            "extent": extent, "digest": h["digest"]}


# ─── The pin: derive the record layout from the header, not from memory ────
_C_TYPE = {
    "uint8_t": (1, 1),
    "uint16_t": (2, 2),
    "uint32_t": (4, 4),
    "uint64_t": (8, 8),
    "char": (1, 1),
}
_DEFINE_RE = re.compile(
    r"^\s*#define\s+([A-Za-z_][A-Za-z0-9_]*)\s+(0x[0-9A-Fa-f]+|[0-9]+)[uUlL]*\s*$",
    re.MULTILINE)
_FIELD_RE = re.compile(
    r"^\s*([A-Za-z_][A-Za-z0-9_ ]*?)\s+([A-Za-z_][A-Za-z0-9_]*)\s*"
    r"(?:\[\s*([A-Za-z_][A-Za-z0-9_]*|[0-9]+)\s*\])?\s*;\s*$")


def _strip_comments(text):
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


def _defines(text):
    out = {}
    for name, value in _DEFINE_RE.findall(text):
        try:
            out[name] = int(value, 0)
        except ValueError:
            out[name] = int(value)
    return out


def _struct_body(text, name):
    match = re.search(r"struct\s+%s\s*\{" % re.escape(name), text)
    if not match:
        return None
    depth = 1
    pos = match.end()
    start = pos
    while pos < len(text) and depth:
        if text[pos] == "{":
            depth += 1
        elif text[pos] == "}":
            depth -= 1
        pos += 1
    if depth:
        return None
    return text[start:pos - 1]


def _resolve_dim(dim, defs):
    if dim is None:
        return None
    try:
        return int(dim, 0)
    except ValueError:
        pass
    if dim not in defs:
        _refuse(AB_REFUSE_PIN, "array bound %r is not a number or a #define"
                % dim)
    return defs[dim]


def _layout(text, name, defs, cache):
    """Compute (size, align, offsets) for one struct, C rules, no packing.

    Every non-blank declaration line must be understood: a line this parser
    cannot read is a REFUSAL, not a skip. Skipping one would leave the pinned
    size and offsets green while the header described a field the tool never
    accounted for (a bitfield, a comma declaration, a wrapped line) -- the
    exact silent drift this pin exists to catch.
    """
    if name in cache:
        return cache[name]
    body = _struct_body(text, name)
    if body is None:
        _refuse(AB_REFUSE_PIN, "struct %s is not in the header" % name)
    size_of = {}
    off = 0
    align = 1
    offsets = {}
    for line in body.splitlines():
        if not line.strip():
            continue
        field = _FIELD_RE.match(line)
        if not field:
            _refuse(AB_REFUSE_PIN,
                    "struct %s: unrecognised declaration %r"
                    % (name, line.strip()))
        type_name, field_name, dim = field.groups()
        type_name = " ".join(type_name.split())
        if type_name in _C_TYPE:
            elem_size, elem_align = _C_TYPE[type_name]
        elif type_name.startswith("struct "):
            sub = _layout(text, type_name.split(None, 1)[1], defs, cache)
            elem_size, elem_align = sub[0], sub[1]
        else:
            _refuse(AB_REFUSE_PIN,
                    "struct %s: cannot size type %r" % (name, type_name))
        count = _resolve_dim(dim, defs)
        count = 1 if count is None else count
        off = (off + elem_align - 1) // elem_align * elem_align
        offsets[field_name] = off
        size_of[field_name] = elem_size * count
        off += elem_size * count
        align = max(align, elem_align)
    size = (off + align - 1) // align * align
    cache[name] = (size, align, offsets)
    return cache[name]


def pin(root):
    """Refuse by name if kernel/env_ckpt.h and this tool's table disagree."""
    path = os.path.join(root, "kernel", "env_ckpt.h")
    if not os.path.isfile(path):
        _refuse(AB_REFUSE_PIN, "%s is missing" % path)
    with open(path, "r", encoding="utf-8") as handle:
        text = _strip_comments(handle.read())
    defs = _defines(text)

    wanted = (
        ("ENV_CKPT_REC_MAGIC", RECORD_MAGIC),
        ("ENV_CKPT_REC_VERSION", RECORD_VERSION),
        ("ENV_CKPT_NAME_LEN", RECORD_NAME_LEN),
        ("ENV_CKPT_MAX_REGIONS", RECORD_MAX_REGIONS),
        ("ENV_CKPT_MAX_TASKS", RECORD_MAX_TASKS),
        ("ENV_CKPT_MAX_CHANS", RECORD_MAX_CHANS),
        ("ENV_CKPT_FLAG_QUIESCED", REC_FLAG_QUIESCED),
        ("ENV_CKPT_FLAG_FROM_BUNDLE", REC_FLAG_FROM_BUNDLE),
    )
    for macro, expected in wanted:
        if macro not in defs:
            _refuse(AB_REFUSE_PIN, "%s is not defined" % macro)
        if defs[macro] != expected:
            _refuse(AB_REFUSE_PIN,
                    "%s is %d in the header, %d in this tool"
                    % (macro, defs[macro], expected))

    cache = {}
    region = _layout(text, "EnvCkptRegion", defs, cache)
    task = _layout(text, "EnvCkptTask", defs, cache)
    record = _layout(text, "EnvCkptRecord", defs, cache)
    if region[0] != REGION_SIZE:
        _refuse(AB_REFUSE_PIN, "struct EnvCkptRegion is %d bytes, pinned %d"
                % (region[0], REGION_SIZE))
    if task[0] != TASK_SIZE:
        _refuse(AB_REFUSE_PIN, "struct EnvCkptTask is %d bytes, pinned %d"
                % (task[0], TASK_SIZE))
    if record[0] != RECORD_SIZE:
        _refuse(AB_REFUSE_PIN, "struct EnvCkptRecord is %d bytes, pinned %d"
                % (record[0], RECORD_SIZE))

    field_to_run = {
        "sequence": 0, "partition_id": 1, "index": 2, "console_id": 3,
        "chans": 4, "state_lba": 5,
    }
    for field, slot in field_to_run.items():
        if field not in record[2]:
            _refuse(AB_REFUSE_PIN, "struct EnvCkptRecord has no %r" % field)
    runs = tuple((record[2][field], length)
                 for field, (_, length) in zip(field_to_run,
                                               PLACEMENT_RUNS))
    # Recompute lengths from the header's own field sizes as well: a widened
    # chans array must move both the offset table AND the zeroed run.
    sizes = {"sequence": 8, "partition_id": 4, "index": 4, "console_id": 4,
             "chans": 4 * defs["ENV_CKPT_MAX_CHANS"], "state_lba": 8}
    want_runs = tuple((record[2][field], sizes[field])
                      for field in ("sequence", "partition_id", "index",
                                    "console_id", "chans", "state_lba"))
    if runs != want_runs or runs != PLACEMENT_RUNS:
        _refuse(AB_REFUSE_PIN,
                "placement runs are %r, header says %r, tool pins %r"
                % (runs, want_runs, PLACEMENT_RUNS))

    # The warm record's own fields, one by one: a field inserted before any of
    # them moves a stamp into the wrong bytes, and the round trip would still
    # "work" while describing a different record.
    for field, off in (("flags", REC_OFF_FLAGS),
                       ("n_tasks", REC_OFF_N_TASKS),
                       ("n_regions", REC_OFF_N_REGIONS),
                       ("n_chans", REC_OFF_N_CHANS),
                       ("state_sectors", REC_OFF_STATE_SECTORS),
                       ("state_bytes", REC_OFF_STATE_BYTES),
                       ("regions", REC_OFF_REGIONS),
                       ("tasks", REC_OFF_TASKS)):
        if record[2][field] != off:
            _refuse(AB_REFUSE_PIN,
                    "struct EnvCkptRecord.%s is at %d, this tool stamps %d"
                    % (field, record[2][field], off))
    for field, off in (("base", 0), ("frames", 8), ("kind", 12)):
        if region[2][field] != off:
            _refuse(AB_REFUSE_PIN,
                    "struct EnvCkptRegion.%s is at %d, this tool stamps %d"
                    % (field, region[2][field], off))
    for field, off in (("name", 0), ("kind", 24), ("leader", 25),
                       ("thread_index", 26), ("group_id", 28),
                       ("cap_count", 32), ("entry", 40),
                       ("stack_bottom", 48), ("stack_top", 56)):
        if task[2][field] != off:
            _refuse(AB_REFUSE_PIN,
                    "struct EnvCkptTask.%s is at %d, this tool stamps %d"
                    % (field, task[2][field], off))

    return {
        "record_size": record[0],
        "region_size": region[0],
        "task_size": task[0],
        "runs": runs,
    }


# ─── CLI ───────────────────────────────────────────────────────────────────
def _read_file(path):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError as exc:
        raise _Precondition("cannot read %s: %s" % (path, exc))


def _write_file(path, data):
    try:
        with open(path, "wb") as handle:
            handle.write(data)
    except OSError as exc:
        raise _Precondition("cannot write %s: %s" % (path, exc))


class _Precondition(Exception):
    pass


def _synthesize_record():
    """A stamped, all-zero EnvCkptRecord — the A1b fixture's record.

    The cold import path stages the manifest and the image and never reads the
    record, so the fixture only has to satisfy the record's own identity: the
    magic, the version and the size the header declares. Building it HERE, in
    the tool that owns the format, keeps the record layout out of the Makefile.
    """
    rec = bytearray(RECORD_SIZE)
    struct.pack_into("<Q", rec, 0, RECORD_MAGIC)
    struct.pack_into("<I", rec, 8, RECORD_VERSION)
    struct.pack_into("<I", rec, 12, RECORD_SIZE)
    return bytes(rec)


def _synthesize_warm_record(sequence=WARM_SEQUENCE, partition_id=WARM_PARTITION_ID,
                            index=WARM_INDEX, bases=None, chans=None,
                            state_lba=WARM_STATE_LBA):
    """A full warm EnvCkptRecord for A2's import gate to read.

    Everything env_ckpt_valid() requires is here (three distinct region kinds
    with nonzero frames, resolvable task entries, known flag bits), plus the
    bundle mark. The record is written with the offsets the pin derives from
    kernel/env_ckpt.h, never with guessed numbers.
    """
    rec = bytearray(RECORD_SIZE)
    struct.pack_into("<Q", rec, REC_OFF_MAGIC, RECORD_MAGIC)
    struct.pack_into("<I", rec, REC_OFF_VERSION, RECORD_VERSION)
    struct.pack_into("<I", rec, REC_OFF_SIZE, RECORD_SIZE)
    struct.pack_into("<Q", rec, 16, sequence)                # sequence
    struct.pack_into("<I", rec, 24, partition_id)
    struct.pack_into("<I", rec, 28, index)
    struct.pack_into("<I", rec, 32, 100)                     # env_id
    struct.pack_into("<I", rec, 36, index)                   # console_id
    chans = WARM_CHANS if chans is None else chans
    struct.pack_into("<I", rec, REC_OFF_FLAGS,
                     REC_FLAG_QUIESCED | REC_FLAG_FROM_BUNDLE)
    struct.pack_into("<I", rec, REC_OFF_N_TASKS, len(WARM_TASKS))
    struct.pack_into("<I", rec, REC_OFF_N_REGIONS, len(WARM_REGIONS))
    struct.pack_into("<I", rec, REC_OFF_N_CHANS, RECORD_MAX_CHANS)
    for i in range(RECORD_MAX_CHANS):
        struct.pack_into("<I", rec, 56 + 4 * i, chans[i])     # chans
    struct.pack_into("<Q", rec, 72, state_lba)               # state_lba
    struct.pack_into("<Q", rec, REC_OFF_STATE_SECTORS, 2048)
    struct.pack_into("<I", rec, REC_OFF_STATE_BYTES, 1048576)

    regions = WARM_REGIONS if bases is None else tuple(
        (bases[i], WARM_REGIONS[i][1], WARM_REGIONS[i][2])
        for i in range(len(WARM_REGIONS)))
    for i, (base, frames, kind) in enumerate(regions):
        off = REC_OFF_REGIONS + i * REGION_SIZE
        struct.pack_into("<Q", rec, off, base)
        struct.pack_into("<I", rec, off + 8, frames)
        struct.pack_into("<I", rec, off + 12, kind)

    for i, task in enumerate(WARM_TASKS):
        name, kind, caps, entry, stack_bottom, stack_top = task
        off = REC_OFF_TASKS + i * TASK_SIZE
        raw = name.encode("ascii")
        if len(raw) >= RECORD_NAME_LEN:
            _refuse(AB_REFUSE_LENGTH,
                    "task name %r does not fit %d bytes"
                    % (name, RECORD_NAME_LEN))
        rec[off:off + RECORD_NAME_LEN] = raw.ljust(RECORD_NAME_LEN, b"\x00")
        struct.pack_into("<B", rec, off + 24, kind)
        struct.pack_into("<I", rec, off + 32, caps)          # cap_count
        struct.pack_into("<Q", rec, off + 40, entry)
        struct.pack_into("<Q", rec, off + 48, stack_bottom)
        struct.pack_into("<Q", rec, off + 56, stack_top)
    return bytes(rec)


def _cmd_write(args):
    manifest = _read_file(args.manifest) if args.manifest else b""
    if args.warm_record:
        record = _synthesize_warm_record(args.warm_sequence, bases=args.warm_base,
                                         chans=args.warm_chan,
                                         state_lba=args.warm_state_lba)
    elif args.record_fixture:
        record = _synthesize_record()
    else:
        record = _read_file(args.record)
    extent = _read_file(args.extent) if args.extent else b""
    bundle = build_bundle(
        record, _read_file(args.payload),
        extent, args.name, args.app_version, args.arch,
        args.captured_partition, args.captured_index, args.flags, manifest)
    _write_file(args.out, bundle)
    print("wrote %s (%d bytes)" % (args.out, len(bundle)))


def _cmd_read(args):
    parsed = read_bundle(_read_file(args.bundle))
    if args.digest_only:
        print(parsed["digest"].hex())
        return
    h = parsed["header"]
    print("bundle    %s v%d" % (args.bundle, h["version"]))
    print("app       %s %s (%s)" % (
        h["name"].rstrip(b"\x00").decode("ascii"),
        h["app_version"].rstrip(b"\x00").decode("ascii"),
        h["arch"].rstrip(b"\x00").decode("ascii")))
    print("digest    %s" % parsed["digest"].hex())
    print("record    %d bytes, v%d, digest %s" % (
        h["record_len"], h["record_version"], h["record_digest"].hex()))
    print("payload   %d bytes, digest %s" % (
        h["payload_len"], h["payload_digest"].hex()))
    print("extent    %d bytes, digest %s" % (
        h["extent_len"], h["extent_digest"].hex()))
    if parsed["manifest"]:
        print("cold      manifest %d bytes, image %d bytes" % (
            len(parsed["manifest"]), len(parsed["image"])))
    print("captured  partition %d index %d" % (
        h["captured_partition"], h["captured_index"]))


def _cmd_extract(args):
    parsed = read_bundle(_read_file(args.bundle))
    parts = [("record", args.record or "record.bin"),
             ("payload", args.payload or "payload.bin"),
             ("extent", args.extent or "extent.bin")]
    if parsed["manifest"]:
        parts.append(("manifest", "manifest.bin"))
        parts.append(("image", "image.bin"))
    for key, name in parts:
        path = os.path.join(args.dir, name)
        _write_file(path, parsed[key])
        print("%s -> %s (%d bytes)" % (key, path, len(parsed[key])))


def _cmd_pin(args):
    layout = pin(args.root)
    print("PIN OK kernel/env_ckpt.h: record v%d size %d, region %d, task %d"
          % (RECORD_VERSION, layout["record_size"], layout["region_size"],
             layout["task_size"]))
    print("placement %s" % " ".join(
        "%d+%d" % (off, length) for off, length in layout["runs"]))


def main(argv):
    _static_header_check()
    parser = argparse.ArgumentParser(
        description="AeroSLS app bundle reader/writer (plan increment A0)")
    sub = parser.add_subparsers(dest="command")

    write = sub.add_parser("write", help="serialize a bundle")
    write.add_argument("--record")
    write.add_argument("--record-fixture", action="store_true",
                       help="ignore --record and synthesize a stamped, all-zero"
                            " EnvCkptRecord (the A1b import fixture)")
    write.add_argument("--warm-record", action="store_true",
                       help="ignore --record and synthesize a WARM EnvCkptRecord:"
                            " three regions, two sidecar tasks, four channels,"
                            " the bundle mark set (A2's input)")
    write.add_argument("--warm-sequence", type=int,
                       default=WARM_SEQUENCE,
                       help="sequence the synthesized warm record carries"
                            " (default %d)" % WARM_SEQUENCE)
    write.add_argument("--warm-base", type=lambda s: int(s, 0), action="append",
                       help="override a synthesized warm region's base; repeat"
                            " %d times, in record order (POSIX heap, ramdisk"
                            " heap, ramdisk storage)" % len(WARM_REGIONS))
    write.add_argument("--warm-chan", type=lambda s: int(s, 0), action="append",
                       help="override a synthesized warm record's captured"
                            " channels; repeat %d times, in record order"
                            % len(WARM_CHANS))
    write.add_argument("--warm-state-lba", type=int, default=WARM_STATE_LBA,
                       help="captured extent LBA the synthesized warm record"
                            " carries (default %d)" % WARM_STATE_LBA)
    write.add_argument("--payload")
    write.add_argument("--extent",
                       help="optional; omitted means a zero-length extent")
    write.add_argument("--out")
    write.add_argument("--name", default="app")
    write.add_argument("--app-version", default="0.1")
    write.add_argument("--arch", default="x86_64")
    write.add_argument("--captured-partition", type=int, default=0)
    write.add_argument("--captured-index", type=int, default=0)
    write.add_argument("--flags", type=int, default=0)
    write.add_argument("--manifest", help="cold class: packed 310 manifest;\n"
                       "its bytes are stored in front of --payload (the image)")
    write.set_defaults(func=_cmd_write)

    read = sub.add_parser("read", help="verify and describe a bundle")
    read.add_argument("bundle")
    read.add_argument("--digest-only", action="store_true")
    read.set_defaults(func=_cmd_read)

    extract = sub.add_parser("extract", help="verify and write out the parts")
    extract.add_argument("bundle")
    extract.add_argument("--dir", default=".")
    extract.add_argument("--record")
    extract.add_argument("--payload")
    extract.add_argument("--extent")
    extract.set_defaults(func=_cmd_extract)

    pin_cmd = sub.add_parser("pin", help="refuse layout drift in env_ckpt.h")
    pin_cmd.add_argument("--root",
                         default=os.path.dirname(os.path.dirname(
                             os.path.abspath(__file__))))
    pin_cmd.set_defaults(func=_cmd_pin)

    args = parser.parse_args(argv)
    if not getattr(args, "func", None):
        parser.print_help(sys.stderr)
        return 2
    if getattr(args, "warm_chan", None) and len(args.warm_chan) != len(WARM_CHANS):
        sys.stderr.write(
            "AB_ABORT: --warm-chan takes exactly %d values (one per recorded"
            " channel)\n" % len(WARM_CHANS))
        return 2
    if getattr(args, "warm_base", None) and len(args.warm_base) != len(WARM_REGIONS):
        sys.stderr.write(
            "AB_ABORT: --warm-base takes exactly %d values (one per region, in"
            " record order: POSIX heap, ramdisk heap, ramdisk storage)\n"
            % len(WARM_REGIONS))
        return 2
    try:
        args.func(args)
    except BundleRefusal as refusal:
        sys.stderr.write("%s: %s\n" % (refusal.code, refusal.detail))
        return 1
    except _Precondition as exc:
        sys.stderr.write("AB_ABORT: %s\n" % exc)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
