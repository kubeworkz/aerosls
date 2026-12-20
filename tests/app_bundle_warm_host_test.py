#!/usr/bin/env python3
"""
tests/app_bundle_warm_host_test.py — A2's input: a WARM bundle.

─── What this drives ─────────────────────────────────────────────────────
The REAL tools/app_bundle.py, loaded as a module, so nothing here can grade a
reimplementation of the format. A warm bundle is a full EnvCkptRecord carrying
ENV_CKPT_FLAG_FROM_BUNDLE plus the captured payload; that is what A2's import
gate (kernel/app_bundle_admit.c) reads. Until A3 captures a real environment,
`write --warm-record` synthesizes the record from the offsets `pin` derives
from kernel/env_ckpt.h — so this test's first clause is the pin itself.

The claims, each one clause:

  1. The record layout and the two flag bits agree with kernel/env_ckpt.h.
  2. The synthesized record is a WARM record: three distinct region kinds,
     two sidecar tasks, four channels, both flag bits, and a sequence.
  3. It round-trips byte-for-byte through build_bundle()/read_bundle(), and
     the parts come back identical, not merely digestible.
  4. The CLI writes and reads the same bundle (`write --warm-record`), and the
     digest it prints equals the in-memory one.
  5. The digest covers CONTENT, not placement: a warm record with another
     sequence, partition and index digests identically, and differs in bytes.
  6. A bad digest is refused BY NAME, for each part and for the bundle.
  7. A bad version is refused BY NAME, for the bundle and for the record.
  8. Vacuity control: the untouched warm bundle is accepted.

Exit 0 when every clause holds, 1 when one fails, 2 when the tool cannot load.
"""

import argparse
import importlib.util
import os
import struct
import subprocess
import sys
import tempfile


def load_tool(root):
    path = os.path.join(root, "tools", "app_bundle.py")
    if not os.path.isfile(path):
        sys.stderr.write("ABORT: %s is missing\n" % path)
        raise SystemExit(2)
    spec = importlib.util.spec_from_file_location("app_bundle_warm", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


passed = 0
failed = 0


def check(cond, msg):
    global passed, failed
    if cond:
        print("ok:   %s" % msg)
        passed += 1
    else:
        print("FAIL: %s" % msg)
        failed += 1


def expect_refusal(tool, raw, code, label):
    try:
        tool.read_bundle(raw)
    except tool.BundleRefusal as refusal:
        check(refusal.code == code,
              "%s is refused %s by name (got %s)"
              % (label, code, refusal.code))
        return
    check(False, "%s is refused %s by name (nothing was refused)"
          % (label, code))


def flip(raw, offset):
    out = bytearray(raw)
    out[offset] ^= 0xFF
    return bytes(out)


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=os.path.dirname(os.path.dirname(
        os.path.abspath(__file__))))
    args = parser.parse_args(argv)
    root = args.root

    tool = load_tool(root)
    print("=== app_bundle warm bundle: A2's input ===\n")

    # ── 1. The layout and the flag bits are kernel/env_ckpt.h's, not guesses ──
    try:
        layout = tool.pin(root)
        check(layout["record_size"] == tool.RECORD_SIZE,
              "the pin agrees with kernel/env_ckpt.h: record is %d bytes"
              % tool.RECORD_SIZE)
        check(len(layout["runs"]) == len(tool.PLACEMENT_RUNS),
              "the pin finds all %d placement runs the canonical form zeroes"
              % len(tool.PLACEMENT_RUNS))
    except tool.BundleRefusal as refusal:
        check(False, "the pin agrees with kernel/env_ckpt.h (refused %s: %s)"
              % (refusal.code, refusal.detail))

    # ── 2. The record is a WARM record ───────────────────────────────────────
    record = tool._synthesize_warm_record()
    check(len(record) == tool.RECORD_SIZE,
          "the synthesized record is %d bytes" % tool.RECORD_SIZE)
    (magic, version, size) = struct.unpack_from("<QII", record, 0)
    check(magic == tool.RECORD_MAGIC and version == tool.RECORD_VERSION
          and size == tool.RECORD_SIZE,
          "the record self-describes (magic, version %d, size %d)"
          % (tool.RECORD_VERSION, tool.RECORD_SIZE))
    (sequence,) = struct.unpack_from("<Q", record, 16)
    (flags,) = struct.unpack_from("<I", record, tool.REC_OFF_FLAGS)
    (n_tasks,) = struct.unpack_from("<I", record, tool.REC_OFF_N_TASKS)
    (n_regions,) = struct.unpack_from("<I", record, tool.REC_OFF_N_REGIONS)
    (n_chans,) = struct.unpack_from("<I", record, tool.REC_OFF_N_CHANS)
    check(sequence == tool.WARM_SEQUENCE,
          "the record carries a sequence (%d) the import can renumber"
          % sequence)
    check(flags & tool.REC_FLAG_FROM_BUNDLE and flags & tool.REC_FLAG_QUIESCED,
          "the record carries the bundle mark (0x%04x) and the quiesced bit — "
          "the A2 gate refuses a record without the mark" % flags)
    check(n_regions == 3 and n_tasks == 2 and n_chans == 4,
          "the record names 3 regions, 2 sidecar tasks and 4 channels")
    kinds = [struct.unpack_from("<I", record,
                                tool.REC_OFF_REGIONS + i * tool.REGION_SIZE + 12)[0]
             for i in range(n_regions)]
    check(kinds == [1, 2, 3],
          "the regions are the three DISTINCT kinds in order (POSIX heap, "
          "ramdisk heap, ramdisk storage) — a duplicate kind is a different "
          "environment")
    frames = [struct.unpack_from("<I", record,
                                 tool.REC_OFF_REGIONS + i * tool.REGION_SIZE + 8)[0]
              for i in range(n_regions)]
    check(all(f > 0 for f in frames),
          "every region has a nonzero frame count (%s)" % frames)
    names = [record[tool.REC_OFF_TASKS + i * tool.TASK_SIZE:
                    tool.REC_OFF_TASKS + i * tool.TASK_SIZE + tool.RECORD_NAME_LEN]
             .rstrip(b"\x00").decode("ascii") for i in range(n_tasks)]
    check(names == ["aerosls.posix.0", "drv.ramdisk.0"],
          "the tasks are named for the sidecars the restore would re-register")

    # ── 3. Round trip through the format, in memory ──────────────────────────
    payload = bytes((i * 13 + 3) & 0xFF for i in range(4096))
    extent = bytes((i * 29 + 17) & 0xFF for i in range(2048))
    bundle = tool.build_bundle(record, payload, extent, "app", "0.1", "x86_64")
    parsed = tool.read_bundle(bundle)

    check(parsed["record"] == record,
          "the record comes back byte-for-byte (the warm mark survives)")
    check(parsed["payload"] == payload,
          "the payload comes back byte-for-byte (%d bytes)" % len(payload))
    check(parsed["extent"] == extent,
          "the extent comes back byte-for-byte (%d bytes)" % len(extent))
    check(len(parsed["digest"]) == tool.DIGEST_LEN,
          "a verified bundle carries its %d-byte identity digest"
          % tool.DIGEST_LEN)
    check(parsed["header"]["record_len"] == tool.RECORD_SIZE
          and parsed["header"]["record_version"] == tool.RECORD_VERSION,
          "the header describes a %d-byte record, version %d"
          % (tool.RECORD_SIZE, tool.RECORD_VERSION))
    check(parsed["header"]["flags"] == 0,
          "the header's flags word stays 0: the bundle mark lives in the "
          "RECORD, so the A1a kernel reader still accepts the file")

    # ── 4. The CLI writes and reads the same bundle ──────────────────────────
    tmp = tempfile.mkdtemp(prefix="warm-bundle-")
    try:
        ppath = os.path.join(tmp, "payload.bin")
        epath = os.path.join(tmp, "extent.bin")
        bpath = os.path.join(tmp, "bundle.bin")
        with open(ppath, "wb") as handle:
            handle.write(payload)
        with open(epath, "wb") as handle:
            handle.write(extent)
        write = subprocess.run(
            [sys.executable, os.path.join(root, "tools", "app_bundle.py"),
             "write", "--warm-record", "--payload", ppath, "--extent", epath,
             "--out", bpath, "--name", "app"],
            capture_output=True, text=True)
        check(write.returncode == 0,
              "the CLI writes a warm bundle (write --warm-record): %s"
              % (write.stdout.strip() or write.stderr.strip()))
        with open(bpath, "rb") as handle:
            from_cli = handle.read()
        check(from_cli == bundle,
              "the CLI's warm bundle is byte-identical to the in-memory one")
        read = subprocess.run(
            [sys.executable, os.path.join(root, "tools", "app_bundle.py"),
             "read", "--digest-only", bpath],
            capture_output=True, text=True)
        check(read.returncode == 0
              and read.stdout.strip() == parsed["digest"].hex(),
              "reading the CLI's file returns the same identity digest")
    finally:
        for name in os.listdir(tmp):
            os.unlink(os.path.join(tmp, name))
        os.rmdir(tmp)

    # ── 5. Identity is content, not placement ────────────────────────────────
    other = tool._synthesize_warm_record(sequence=tool.WARM_SEQUENCE + 1,
                                         partition_id=2, index=1)
    check(other != record,
          "a warm record with another sequence, partition and index has "
          "different bytes")
    other_bundle = tool.build_bundle(other, payload, extent, "app", "0.1",
                                     "x86_64")
    check(tool.read_bundle(other_bundle)["digest"] == parsed["digest"],
          "…and the same identity digest: the import can re-key placement "
          "without changing what the bundle IS")

    # ── 6. A bad digest is refused by name ───────────────────────────────────
    rec_off = tool.HEADER_SIZE
    pay_off = rec_off + len(record)
    expect_refusal(tool, flip(bundle, pay_off + 7),
                   tool.AB_REFUSE_PAYLOAD_DIGEST, "a flipped payload byte")
    # env_id at record offset 32 is CONTENT, so the record keeps a readable
    # shape and only its digest disagrees.
    expect_refusal(tool, flip(bundle, rec_off + 32),
                   tool.AB_REFUSE_RECORD_DIGEST, "a flipped record content byte")
    expect_refusal(tool, flip(bundle, tool.OFF_NAME),
                   tool.AB_REFUSE_DIGEST,
                   "a flipped header byte no part digest covers (the app name)")

    # ── 7. A bad version is refused by name ──────────────────────────────────
    bad_version = bytearray(bundle)
    struct.pack_into("<I", bad_version, tool.OFF_VERSION,
                     tool.BUNDLE_VERSION + 1)
    expect_refusal(tool, bytes(bad_version), tool.AB_REFUSE_VERSION,
                   "a bundle version this build does not encode")
    bad_rec_version = bytearray(bundle)
    struct.pack_into("<I", bad_rec_version, tool.OFF_RECORD_VERSION,
                     tool.RECORD_VERSION + 1)
    expect_refusal(tool, bytes(bad_rec_version), tool.AB_REFUSE_RECORD_VERSION,
                   "a header claiming another record version")
    # The record's OWN version field moves too: a header that still agrees with
    # itself is refused when the record says a layout this tool does not know.
    # Spliced rather than rebuilt, because build_bundle() refuses to WRITE a
    # record of another version — the reader is what must refuse it here.
    bad_record = bytearray(record)
    struct.pack_into("<I", bad_record, tool.REC_OFF_VERSION,
                     tool.RECORD_VERSION + 1)
    expect_refusal(tool, bundle[:rec_off] + bytes(bad_record) + bundle[pay_off:],
                   tool.AB_REFUSE_RECORD_VERSION,
                   "a record whose own version field moved")

    # ── 8. Vacuity control ──────────────────────────────────────────────────
    check(tool.read_bundle(bundle)["digest"] == parsed["digest"],
          "the untouched warm bundle is still accepted (the refusals above "
          "were the mutation, not the file)")

    print("\n%d passed, %d failed" % (passed, failed))
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
