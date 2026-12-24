#!/bin/sh
""":"
# sh reads these lines and python sees one string. The narrow sudo rule has
# the kernel run this file as root, so the python that runs it, and the
# environment it runs in, are chosen here, before any python can run. On
# macOS /usr/bin/python3 only launches the python of the selected developer
# directory, which may be an Xcode a user owns, so root runs the Command
# Line Tools' own python instead, and only while every file of it, and every
# directory above it, is root's and writable by nobody else. Each program is
# named by absolute path: sudo on macOS passes the caller's PATH through.
# root_python_framework_ok applies the same rule before the sudo rule is
# installed.
#
# Where sudoers passes the rest of the caller's environment on, that is
# theirs to choose too, and libraries read it as they load, before any line
# of python could clear it: OPENSSL_CONF names a file that can name code to
# load. So root's python starts from an empty environment. It keeps who
# called sudo and the locale, unless that is a path, which would name a file
# to load as well (sudo's own test: no "/" and no "%"), and gets a fixed
# PATH. ROOT_ENVIRONMENT below lists the same names.
if [ "$(/usr/bin/id -u)" = 0 ]; then
  p=/usr/bin/python3
  if [ "$(/usr/bin/uname -s)" = Darwin ]; then
    f=/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework
    above="/ /Library /Library/Developer /Library/Developer/CommandLineTools
      /Library/Developer/CommandLineTools/Library
      /Library/Developer/CommandLineTools/Library/Frameworks"
    for d in $above; do
      [ -z "$(/usr/bin/find "$d" -prune '(' '!' -user 0 -o -perm -0020 -o -perm -0002 ')' -print 2>&1)" ] || f=
    done
    if [ -n "$f" ] && [ -d "$f" ] && [ ! -L "$f" ] && [ -x "$f/Versions/Current/bin/python3" ] &&
        [ -z "$(/usr/bin/find "$f" '(' '!' -user 0 -o '(' '!' -type l '(' -perm -0020 -o -perm -0002 ')' ')' ')' -print 2>&1)" ]; then
      p="$f/Versions/Current/bin/python3"
    else
      echo "swarmbar: no python here that only root can change; install the Command Line Tools (xcode-select --install)" >&2
      exit 1
    fi
  fi
  set -- "$p" -I "$0" "$@"
  for kept in "SUDO_UID=$SUDO_UID" "SUDO_USER=$SUDO_USER" "LANG=$LANG" "LC_ALL=$LC_ALL" "LC_CTYPE=$LC_CTYPE"; do
    case "$kept" in
      *=|*/*|*%*) ;;
      *) set -- "$kept" "$@" ;;
    esac
  done
  exec /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin "$@"
fi
exec /usr/bin/python3 -I "$0" "$@"
":"""

"""SwarmBar remote helper.

Ships bytes, never verdicts. It lists agent state files for all seven tools
and returns their bytes at their true offsets; the Mac writes those into a
sparse mirror and runs the same monitors it runs locally, so every parser
stays a single implementation.

Constraints that are not negotiable:
  * python 3.9 compatible. macOS hosts ship stock Apple 3.9.6.
  * No GNU-only userland. `ps --no-headers` and `find -printf` fail on
    Darwin, and a failed `ps` piped into a filter yields an empty list
    that reads exactly like "no sessions".
  * Read-only. This never writes to any agent's state. Its own files
    under ~/.swarmbar/ (the hook sockets and their lock) are the exception.

The interpreter is named by absolute path, never found through env: the
narrow sudo rule runs this file as root with the caller's PATH wherever
sudoers sets no secure_path, as on stock macOS, so `env python3` would let
the caller pick the program root runs. The sh prologue above picks it, so
that on macOS it is never /usr/bin/python3's choice either. -I keeps
PYTHON* variables, the user site and the script's directory off the
module path.
"""

import sys

# The probe must leave nothing behind, and python's own bytecode cache is a
# write like any other: Apple's python 3.9 keeps it under ~/Library/Caches.
# Set before any other import so none of them writes one either.
if sys.argv[1:2] == ["probe"]:
    sys.dont_write_bytecode = True

# `python3 - probe` and `python3 file apply -` start here without -I. Python
# then looks for every module in the directory it was started in, or the
# file's own, before its own library. Over ssh the first is the login user's
# home, sudo stays in it, and a json.py there would be run as root.
if __name__ == "__main__" and not (sys.flags.isolated or getattr(sys.flags, "safe_path", False)):
    del sys.path[0]

import os

# All a root helper keeps of the environment it was started with: who called
# sudo, and the locale. An allowlist, because what any library reads is not
# this file's to know: a variable left in could choose where root writes
# (TMPDIR, TEMP, TMP) or what it loads (OPENSSL_CONF). The sh prologue keeps
# the same names and sets the same PATH.
ROOT_ENVIRONMENT = ("SUDO_UID", "SUDO_USER", "LANG", "LC_ALL", "LC_CTYPE")
ROOT_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"


def drop_callers_environment():
    """Leaves this process ROOT_ENVIRONMENT and ROOT_PATH. A value holding a
    "/" or a "%" goes too: a locale named by a path is a file to load."""
    for name, value in list(os.environ.items()):
        if name not in ROOT_ENVIRONMENT or "/" in value or "%" in value:
            del os.environ[name]
    os.environ["PATH"] = ROOT_PATH


# Before anything else is imported. The prologue has already done it for the
# installed helper, but `sudo python3 -` (the probe) and `sudo python3 file
# apply -` start here, and hashlib reads OpenSSL's configuration as it loads.
if __name__ == "__main__" and os.geteuid() == 0:
    drop_callers_environment()

import base64
import collections
import contextlib
import errno
import fcntl
import fnmatch
import hashlib
import heapq
import http.server
import json
import platform
import re
import select
import selectors
import shutil
import signal
import socket
import socketserver
import stat as stat_module
import struct
import subprocess
import tempfile
import threading
import time
import unicodedata
import uuid
import zlib

# 2 added "created" to every session record. Additive: an older Mac
# ignores the field and an older helper simply omits it.
# 3 frames every request with an "id" that the response echoes, and lets the
# helper push unsolicited {"event": ...} lines that carry no id. Its snapshot
# is an incremental file manifest, replacing phase 1a's "sessions".
PROTOCOL_VERSION = 3

# Fixed for the life of the process. A Mac that sees it change knows the
# helper restarted underneath it and that anything cached is stale.
STREAM_ID = os.urandom(8).hex()

# The stream main was given. Socket threads push events while the request
# loop answers, so every line goes through write_text, which writes one at a
# time, or two JSON objects could interleave mid-line.
_OUT = sys.stdout


class OutputTurn(object):
    """Whose turn it is to write to the Mac: one line at a time, and an
    answer before any event.

    A lock let events go first. While one home floods, the event writer has
    its next line ready the moment the last is written, and it took the lock
    back before the answer waiting for it had woken: python hands a lock to
    whoever is there, not to whoever waited longest. On a slow link that
    put several lines of megabytes ahead of an answer, and the Mac ends a
    helper it has waited 30 seconds for, for every home on the host."""

    def __init__(self):
        self.changed = threading.Condition()
        self.writing = False
        self.answers = 0

    def take(self, answer):
        with self.changed:
            if answer:
                self.answers += 1
            while self.writing or (self.answers and not answer):
                self.changed.wait()
            if answer:
                self.answers -= 1
            self.writing = True

    def give(self):
        with self.changed:
            self.writing = False
            self.changed.notify_all()


_TURN = OutputTurn()


def valid_text(text):
    """`text` as real Unicode. A name with a byte that is not UTF-8 comes
    out of os.listdir, os.readlink and the like holding a lone surrogate
    (surrogateescape), which json.dumps writes as an escape such as
    \\udcff. Swift's JSONDecoder refuses that, and with it the whole line,
    so one such name on a host would blind the Mac to every session there.
    The escaped bytes go back to bytes and decode with U+FFFD for each one
    that is not UTF-8; bytes that were valid all along come back as what
    they were. Any other lone surrogate becomes U+FFFD too."""
    if text.isascii():
        return text
    try:
        text.encode("utf-8")
        return text
    except UnicodeEncodeError:
        pass
    try:
        return text.encode("utf-8", "surrogateescape").decode("utf-8", "replace")
    except UnicodeEncodeError:
        return "".join("\ufffd" if 0xD800 <= ord(c) <= 0xDFFF else c for c in text)


def valid_unicode(value):
    """`value` with every string in it, dict keys included, made valid."""
    if isinstance(value, str):
        return valid_text(value)
    if isinstance(value, dict):
        return dict((valid_unicode(key), valid_unicode(item)) for key, item in value.items())
    if isinstance(value, (list, tuple)):
        return [valid_unicode(item) for item in value]
    return value


# The longest integer JSON from a user's files or sockets may hold. Turning
# a run of decimal digits into an int takes quadratic time on a python
# without the digit limit 3.11 added (the stock macOS 3.9 the root helper
# runs on there), and the GIL is held throughout: one user's few MB of
# digits stalls every thread of the root helper for minutes, Grok's hook
# answers among them. 4300 is the limit python itself settled on.
INT_DIGITS_MAX = 4300


def bounded_int(text):
    if len(text.lstrip("-")) > INT_DIGITS_MAX:
        raise ValueError("integer too long")
    return int(text)


def loads_untrusted(text):
    """json.loads for text another user wrote: an integer longer than
    INT_DIGITS_MAX raises ValueError before it is ever converted."""
    return json.loads(text, parse_int=bounded_int)


def json_line(obj):
    """One line of JSON for the Mac, every string in it valid Unicode."""
    return json.dumps(valid_unicode(obj)) + "\n"


def write_text(line, answer=False):
    """The only function that writes to the output stream."""
    _TURN.take(answer)
    try:
        _OUT.write(line)
        _OUT.flush()
    finally:
        _TURN.give()


def write_line(obj):
    """Answers a request."""
    write_text(json_line(obj), answer=True)

# Only files touched inside this window are worth shipping. Matches
# ClaudeCodeMonitor.discoveryWindow on the Mac. A Codex rollout that is still
# open is listed however old it is (held_rollouts), and so are the events of a
# session that Grok has open (is_open_in_grok).
DISCOVERY_WINDOW_SECONDS = 8 * 60 * 60

TAIL_BYTES = 64 * 1024

# Ceiling for the growing tail read, matching ClaudeCodeMonitor.maxTailBytes
# on the Mac. A single record larger than this is pathological; giving up
# keeps a runaway file from being read whole on every poll.
MAX_TAIL_BYTES = 4 * 1024 * 1024

# Ceiling for the head read, matching CodexMonitor.maxHeadBytes. Codex's
# first line carries base_instructions and runs to about 19 KB, so the
# window grows from HEAD_BYTES until it holds a newline.
HEAD_BYTES = 32 * 1024
MAX_HEAD_BYTES = 1024 * 1024

# How many of a head's lines are looked at for Claude's first timestamp. It
# sits on one of the first few records (the 39th at the latest across a
# thousand and more real transcripts), while a megabyte of a hostile one's
# holds a million lines. RemoteMirror.headTimestamp reads the same head on
# the Mac.
HEAD_LINES_MAX = 256

# A "whole" file over this is listed in `omitted` rather than shipped. These
# are small JSON indexes and sqlite databases; anything this size is not
# what the Mac's monitor expects, and re-shipping it on every change would
# swamp the channel.
WHOLE_MAX_BYTES = 16 * 1024 * 1024


class _Sentinel(object):
    """Distinguishable non-string results from tail_of."""

    def __init__(self, name):
        self.name = name

    def __repr__(self):
        return self.name


# The window grew to the ceiling and still held no complete record.
OVERSIZED = _Sentinel("OVERSIZED")
# The file holds no complete record at all: one partial line, still being
# written, with no newline anywhere in it.
INCOMPLETE = _Sentinel("INCOMPLETE")

# A backup directory is shape-identical to a live root: it is prefixed
# .claude and it contains projects/. On one real host,
# /root/.claude-work.pre-symlink-backup/projects held hundreds of transcripts.
# Only a stale mtime keeps it out today, and that protection disappears
# the moment a backup is taken recently. So exclude by name, explicitly.
BACKUP_MARKERS = ("backup", ".bak", "-bak", ".pre-", ".old", "-old", ".copy", "~")


def is_backup_name(name):
    lowered = name.lower()
    return any(marker in lowered for marker in BACKUP_MARKERS)


def owned_home(path):
    """Whether a directory is somebody's home: a passwd entry's pw_dir
    resolves to it, the entry's uid owns it, and nobody else can write it.

    Darwin's /Users/Shared sits beside the homes, root-owned and mode 1777.
    Taken as a home it was root's, so a hardlink any user planted in it
    was read by the probe and written by root. Checking the owner's own
    entry, not merely the owner, keeps out every shared directory like it.
    """
    try:
        import pwd
        real = real_path(path)
        info = os.stat(real)
        if not stat_module.S_ISDIR(info.st_mode) or not only_owner_can_write(info):
            return False
        return real_path(pwd.getpwuid(info.st_uid).pw_dir) == real
    except (ImportError, KeyError, OSError):
        return False


def resolved_home(path):
    """Where a home really is, or the path as it stands when that cannot be
    told. An account's home may lie where another user can write, a bot's in
    its keeper's say, and a chain of links put in its way there may cost
    that account its home, never every other home its place in the reply
    (real_path)."""
    try:
        return real_path(path)
    except OSError:
        return path


def home_refusal(path):
    """Why owned_home refuses a directory that is somebody's home, or None
    when it is accepted or is nobody's home at all. A refused home's users
    vanish from the snapshot and the probe, so the refusal is reported
    rather than silent; a directory that is nobody's home (lost+found,
    /Users/Shared) hides no one and says nothing."""
    if owned_home(path):
        return None
    try:
        import pwd
        real = resolved_home(path)
        owners = [entry for entry in pwd.getpwall()
                  if entry.pw_dir and resolved_home(entry.pw_dir) == real]
    except (ImportError, OSError):
        return None
    if not owners:
        return None
    try:
        info = os.stat(real)
    except OSError as error:
        return "cannot examine it: %s" % error.strerror
    if not stat_module.S_ISDIR(info.st_mode):
        return "it is not a directory"
    if info.st_uid not in [entry.pw_uid for entry in owners]:
        return "it is not owned by its user"
    if not only_owner_can_write(info):
        return "someone other than its owner can write to it"
    return "it is not its owner's home"


def refused_homes():
    """(path, reason) for each candidate home owned_home refuses. None under
    the test override, which names its homes outright."""
    if os.environ.get("SWARMBAR_HELPER_HOMES"):
        return []
    refused = []
    for path in home_candidates():
        reason = home_refusal(path)
        if reason is not None:
            refused.append((path, reason))
    return refused


def home_candidates():
    """Where homes may be, before owned_home has a say."""
    if os.geteuid() != 0:
        return [os.path.expanduser("~")]
    homes = []
    if platform.system() == "Darwin":
        homes.append("/var/root")
        parent = "/Users"
    else:
        homes.append("/root")
        parent = "/home"
    try:
        for entry in sorted(os.listdir(parent)):
            homes.append(os.path.join(parent, entry))
    except OSError:
        pass
    return homes


def home_dirs():
    """The homes to scan. Darwin and Linux differ.

    SWARMBAR_HELPER_HOMES (colon-separated) replaces discovery so tests never
    read a real home. Without it, root sees every home, while any other user
    sees only its own: listing /home as an unprivileged user would offer
    directories it cannot read. Either way a directory is a home only when
    owned_home says so, and that holds for discovery, the probe, the hook
    homes and setup writes alike.

    Each home is listed once, however many names lead to it. A rename that
    leaves the old name a link to the new gave one account two homes, so
    most of its sessions were listed twice. And names that differ only in
    case are one directory on the Mac, which takes two homes there for two
    accounts and reads neither (RemoteMirror.sharedHomes).
    """
    override = os.environ.get("SWARMBAR_HELPER_HOMES")
    if override:
        return [h for h in override.split(":") if h and os.path.isdir(h)]
    named = collections.OrderedDict()
    for path in home_candidates():
        if owned_home(path):
            named.setdefault(resolved_home(path), []).append(path)
    return [names[0] if len(names) == 1 else home_name(real, names)
            for real, names in named.items()]


def home_name(real, names):
    """Which of `names`, all leading to the directory `real`, a home goes
    by. What its owner's passwd entry says comes first: that is $HOME to
    their agents, whose own records spell the paths in it so, and the Mac
    reads a Kimi session only from beneath the home's name. Then the
    directory's own name, then the first."""
    given = None
    try:
        import pwd
        given = os.path.normpath(pwd.getpwuid(os.stat(real).st_uid).pw_dir)
    except (ImportError, KeyError, OSError):
        pass
    return next((name for name in (given, real) if name in names), names[0])


def inside(path, directory):
    """Whether `path` is strictly beneath `directory`, both already real."""
    return path.startswith(directory.rstrip("/") + "/")


def cross_user(home):
    """The uid owning `home` when it is not this process's own, else None.
    Reading another user's home as root is where that user decides what
    root opens, so those reads are the ones held to the owner's own files.
    A home that cannot be examined is treated as another user's, owned by
    nobody, so nothing in it passes."""
    _, uid, _ = home_owner(home)
    if uid is None:
        return -1
    return uid if uid != os.geteuid() else None


def top_level(home):
    """(names, whole): the sorted names at a home's top level, read only up
    to MAX_ROOT_LISTING, and whether that was all of them. Its owner
    chooses how many there are, so reading and sorting all of them on every
    snapshot let one home grow every snapshot's time."""
    names = []
    with os.scandir(home) as entries:
        for entry in entries:
            if len(names) >= MAX_ROOT_LISTING:
                return names, False
            names.append(entry.name)
    return sorted(names), True


def claude_roots(warnings, walks=None, deadline=None):
    """<home>/.claude*/projects, excluding backup directories and second
    names for a root already found.

    Globbing must happen here, inside the privileged process. Running
    `sudo -n ls -d /root/.claude*` from an unprivileged shell returns
    nothing at all, because that shell cannot read /root so the glob never
    expands and is passed through literally. Every literal path in the same
    command succeeds, which is what makes the failure so convincing.

    In another user's home (cross_user) a root counts only when it resolves
    inside that home to a directory that user owns, so a link cannot pass
    off someone else's transcripts, or a root-only directory, as theirs.
    Dedupe never drops a root that lives in its own home: such roots are
    taken first, and one that resolves outside its home (only this
    process's own home may have one) is a second name only when nothing
    in its own home already holds that directory.

    `walks` holds each home's HomeWalk, and stands in for home_dirs. Every
    home is looked at here before any is walked, since a second name can
    lead into any of them, so this has its own share of the time, a home's
    and in all, the whole of it over by `deadline`. A home not looked at
    whole is stopped, and the snapshot keeps its mirror as it was.
    """
    if walks is None:
        walks = collections.OrderedDict((home, HomeWalk(home)) for home in home_dirs())
    # A host's only home has all the time there is, as in candidates: one
    # with many profiles on a slow disk was cut here with nearly all of it
    # left, and then nothing of the home was listed, on any snapshot.
    ends = time.monotonic() + (ROOT_BUDGET_SECONDS if len(walks) > 1 else FILE_BUDGET_SECONDS)
    if deadline is not None:
        ends = min(ends, deadline)
    found, said = {}, {}
    for index, home in enumerate(in_turn(walks)):
        said[home] = []
        seconds = part_of(ends - time.monotonic(), len(walks) - index, ROOT_SECONDS_PER_HOME)
        with walks[home].turn(seconds, ROOT_SECONDS_PER_HOME):
            found[home] = home_claude_roots(home, walks[home], said[home])
    # In the homes' own order, whichever was looked at first: the Mac logs
    # the warnings again whenever they change.
    for home in walks:
        warnings.extend(said[home])
    roots = [root for home in walks for root in found[home]]
    # Deduped by realpath, but returned as found: a root symlinked elsewhere
    # still has to mirror under the home it was found in, or its files lose
    # their place relative to that home.
    kept = set()
    seen = set()
    for projects, resolved, at_home in roots:
        if at_home and resolved not in seen:
            seen.add(resolved)
            kept.add(projects)
    for projects, resolved, at_home in roots:
        if not at_home and resolved not in seen:
            seen.add(resolved)
            kept.add(projects)
    return [projects for projects, _, _ in roots if projects in kept]


def home_claude_roots(home, walk, warnings):
    """[(projects, real path, whether that lies in the home)] for one home.
    A partial look may leave out a live root, and a root left out would read
    as its sessions having ended, so it stops the home's walk: past
    MAX_ROOT_LISTING names at the top level, or past the home's share."""
    # Before the listing too: once the time for every home is up, listing
    # each one left would spend the files' time as well, on every snapshot.
    if not walk.going():
        return []
    try:
        entries, whole = top_level(home)
    except OSError:
        return []
    if not whole:
        walk.stop("more than %d entries at its top level, the rest not listed" % MAX_ROOT_LISTING)
        return []
    # The home's owner chooses how many names warn here, and the Mac counts
    # every warning, so only a share is named and the rest are counted.
    noted = [0]

    def note(message):
        noted[0] += 1
        if noted[0] <= MAX_ROOT_WARNINGS_PER_HOME:
            warnings.append(message)
    found = []
    for entry in entries:
        if not entry.startswith(".claude"):
            continue
        if is_backup_name(entry):
            note("skipped backup-looking root: %s" % os.path.join(home, entry))
            continue
        if not walk.going():
            break
        projects = os.path.join(home, entry, "projects")
        try:
            root = claude_root(projects, walk)
        except NotShipped:
            note("skipped root that leads outside its user's own files: %s" % projects)
            continue
        except OSError as error:
            # There, but not to be resolved: not looked at, never gone.
            walk.missed(projects, "resolve", error)
            continue
        if root is not None:
            found.append((projects,) + root)
    if noted[0] > MAX_ROOT_WARNINGS_PER_HOME:
        warnings.append("skipped %d more backup-looking or outside roots in %s"
                        % (noted[0] - MAX_ROOT_WARNINGS_PER_HOME, home))
    return found


def claude_root(projects, walk):
    """(real path, whether it lies in its home) of a projects directory, or
    None when there is none. In another user's home it must lie there and be
    theirs, or this raises NotShipped."""
    if walk.foreign is None:
        if not os.path.isdir(projects):
            return None
        resolved = real_path(projects)
        return resolved, inside(resolved, walk.real_home)
    at, info = walk.find(projects)
    if not stat_module.S_ISDIR(info.st_mode):
        return None
    if info.st_uid != walk.foreign:
        raise NotShipped(errno.EPERM, "not its home's owner's own")
    return os.path.join(walk.real_home, *at), True


# The most names one path may take to resolve: its own, and those the text of
# each link on it adds. An honest path takes a few dozen, links and all,
# while one link's text alone may name two thousand.
MAX_RESOLVED_NAMES = 256


def real_path(path):
    """What os.path.realpath answers, in a bounded number of steps: at most
    LINK_HOPS_MAX links, as the kernel allows, and MAX_RESOLVED_NAMES
    names, then ELOOP. Fails only with OSError.

    os.path.realpath bounds neither, and any user may build a chain of
    links in their own home. Before Python 3.13 it follows each link in a
    frame of its own, so a chain of a thousand raised RecursionError past
    every handler expecting OSError; from 3.13 on it follows any number to
    the end. Either way every name leading into the chain cost all of it.

    As there, a name that is missing or cannot be examined is taken as it
    stands, so a path to nothing resolves to where it would be. The path
    is followed wherever it leads; what may be touched in another user's
    home is HomeWalk.find's to say.
    """
    if not path.startswith("/"):
        path = os.path.join(os.getcwd(), path)
    current, links, names = "/", 0, path.count("/")
    pending = path.split("/")[::-1]
    while pending:
        if links > LINK_HOPS_MAX or names > MAX_RESOLVED_NAMES:
            raise OSError(errno.ELOOP, os.strerror(errno.ELOOP), path)
        name = pending.pop()
        if name in ("", "."):
            continue
        if name == "..":
            current = os.path.dirname(current)
            continue
        current = os.path.join(current, name)
        try:
            if not stat_module.S_ISLNK(os.lstat(current).st_mode):
                continue
            target = os.readlink(current)
        except OSError:
            continue
        except ValueError:
            # A null byte, which no file's name holds.
            raise OSError(errno.EINVAL, os.strerror(errno.EINVAL), path)
        links += 1
        names += target.count("/") + 1
        current = "/" if target.startswith("/") else os.path.dirname(current)
        pending.extend(target.split("/")[::-1])
    return current


class NotShipped(OSError):
    """A file the snapshot must not read, with the reason."""


class LeadsOutside(NotShipped):
    """A path in another user's home that a link takes out of it. `where` is
    the path it goes on to, from the words of the link alone: nothing there
    was looked at."""

    def __init__(self, code=errno.EPERM, reason="leads outside its home", where=None):
        NotShipped.__init__(self, code, reason)
        self.where = where


# What a walk keeps of a directory it could not place: what it takes to raise
# the error again, never the error. One that was raised holds every frame it
# passed through, the snapshot's own among them with all they have built, in
# a circle only a full collection frees. Tens of megabytes stayed in memory
# that way after each reply was sent, and a home of a hundred thousand files
# where directories belong took half a gigabyte.
Unplaced = collections.namedtuple("Unplaced", "kind code reason")


DIRECTORY_FLAGS = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | os.O_NOFOLLOW


def owned_child_fd(directory, name, uid):
    """A descriptor for `name` in the directory open as `directory`, no
    link followed, which must be `uid`'s own directory."""
    fd = os.open(name, DIRECTORY_FLAGS, dir_fd=directory)
    try:
        if os.fstat(fd).st_uid != uid:
            raise NotShipped(errno.EPERM, "not its home's owner's own")
    except BaseException:
        os.close(fd)
        raise
    return fd


def owned_dir_fd(real_home, uid, parts):
    """A descriptor for real_home/parts..., reached one component at a time
    with no link followed, every directory on the way `uid`'s own, checked
    on the descriptors themselves. `real_home` must already be a realpath.
    Raises OSError (NotShipped for a wrong owner); a link on the way is
    ELOOP or ENOTDIR, and a missing one FileNotFoundError."""
    fd = os.open(real_home, DIRECTORY_FLAGS)
    try:
        if os.fstat(fd).st_uid != uid:
            raise NotShipped(errno.EPERM, "not its home's owner's own")
        for part in parts:
            child = owned_child_fd(fd, part, uid)
            os.close(fd)
            fd = child
    except BaseException:
        os.close(fd)
        raise
    return fd


def shipped_opener(home):
    """The `opener` for one read of a file in `home`, by the rules the
    snapshot's own reads follow (HomeWalk.opener)."""
    walk = HomeWalk(home)

    def opener(name, flags):
        try:
            return walk.opener(name, flags)
        finally:
            walk.close()
    return opener


def whole_lines(data):
    """Drops a dangling final line.

    A session actively being worked on is normally mid-write, so the file
    on disk commonly ends without a trailing newline. Trimming that partial
    line means what is shipped is always whole records, never a truncated
    fragment of the last one.
    """
    if data and not data.endswith(b"\n"):
        last_newline = data.rfind(b"\n")
        data = data[:last_newline + 1] if last_newline != -1 else b""
    return data


def metered(handle, count, meter):
    """handle.read(count), its bytes added to `meter`, a list holding one
    count, when there is one. What is read costs the home it is read from
    whether or not any of it ships."""
    data = handle.read(count)
    if meter is not None:
        meter[0] += len(data)
    return data


def tail_window(path, size, start=TAIL_BYTES, opener=None, meter=None):
    """Locates the trailing complete records of a JSONL file.

    Starts at `start` bytes and doubles until the window holds at least one
    complete record, mirroring ClaudeCodeMonitor.tail(of:) on the Mac. A
    single record larger than the window would otherwise leave nothing
    complete behind it, and shipping the empty result is far worse remotely
    than locally: the Mac's parser returns nil for it, the record never
    reaches `incomingIds`, and SessionStore.sync DELETES the row. The
    session is on screen one poll and gone the next, with no warning on
    either side, and the window is open exactly when a session is busiest.
    Reading from offset 0 always counts as complete.

    Returns (offset, data, first): `data` is the file's raw bytes from
    `offset` up to `size`, and `first` is where the first complete record
    starts within it. Returns None if the file cannot be read, or the
    OVERSIZED / INCOMPLETE sentinels when no complete record could be
    obtained. The read stops at `size` so the bytes always agree with the
    stat the caller reports, even while the file is being appended to.
    `opener` is how the file is opened, as for open() (see shipped_opener),
    and `meter` counts what is read (metered): each byte once, since a
    wider window reads only what lies in front of the one before.
    """
    try:
        with open(path, "rb", opener=opener) as handle:
            window, held, data = start, size, b""
            while True:
                offset = size - window if size > window else 0
                handle.seek(offset)
                front = metered(handle, held - offset, meter)
                if data and len(front) < held - offset:
                    # Cut short meanwhile: the two would not meet.
                    return None
                data, held = front + data, offset
                newline = data.find(b"\n")
                if offset == 0:
                    return (0, data, 0) if newline != -1 else INCOMPLETE
                # The window's first newline ends the partial first record.
                # Anything after it is whole; nothing after it means one
                # oversized record fills the window and it has to grow.
                if newline != -1 and data.find(b"\n", newline + 1) != -1:
                    return offset, data, newline + 1
                if window >= MAX_TAIL_BYTES:
                    return OVERSIZED
                window = min(window * 2, MAX_TAIL_BYTES)
    except OSError:
        return None


def tail_of(path, size):
    """The trailing complete lines of a JSONL file, as text.

    Returns the tail, or whatever tail_window returned in place of one. The
    caller must omit OVERSIZED and INCOMPLETE records rather than ship an
    empty tail.
    """
    found = tail_window(path, size)
    if not isinstance(found, tuple):
        return found
    _, data, first = found
    return whole_lines(data[first:]).decode("utf-8", "replace")


def tail_chunk(path, size, start=TAIL_BYTES, opener=None, meter=None):
    """The tail as one chunk at its true offset: ((offset, bytes), covered).

    Unlike tail_of, the chunk runs through `size`, partial last line
    included, so the next poll's growth chunk starts exactly where this one
    ends and the mirror never holds a hole. It also starts one byte early,
    on the newline that ends the record before it. Everything ahead of the
    chunk is a hole in the Mac's sparse mirror, which reads back as zeros;
    without that newline the zeros and the first shipped record would read
    as one line, and a reader that drops a partial first line would drop
    a real record with it.

    `covered` is where the read window began. No newline lies between it
    and the chunk, so a tail reader whose window starts anywhere from
    `covered` on sees the same lines in the mirror as in the file.
    """
    found = tail_window(path, size, start, opener, meter)
    if not isinstance(found, tuple):
        return found
    offset, data, first = found
    if first > 0:
        first -= 1
    return (offset + first, data[first:]), offset


def head_chunk(path, size, opener=None, meter=None):
    """The first line, newline included, as (0, bytes).

    Grows from HEAD_BYTES the way CodexMonitor.headText does. With no
    newline inside MAX_HEAD_BYTES it ships what it read, which is what
    headText would have handed the parser locally.
    """
    try:
        with open(path, "rb", opener=opener) as handle:
            data = b""
            window = HEAD_BYTES
            limit = min(size, MAX_HEAD_BYTES)
            while len(data) < limit:
                piece = metered(handle, min(window, limit - len(data)), meter)
                if not piece:
                    break
                data += piece
                newline = data.find(b"\n")
                if newline != -1:
                    return 0, data[:newline + 1]
                window *= 2
            return 0, data
    except OSError:
        return None


def has_timestamp(line):
    """Whether a JSONL line is an object with a top-level string timestamp.

    A blank line, or one that does not open an object, is told without the
    decoder, which is what each line costs. A line nested deeper than the
    decoder will go raises RecursionError, not ValueError, and is just as
    malformed: one user's transcript must not fail the whole host's
    snapshot."""
    if not line.startswith(b"{"):
        return False
    try:
        record = loads_untrusted(line.decode("utf-8"))
    except (ValueError, RecursionError):
        return False
    return isinstance(record, dict) and isinstance(record.get("timestamp"), str)


def stamped_head_chunk(path, size, limit=None, opener=None, meter=None):
    """Claude's head: (0, bytes) from the start through the first complete
    line carrying a top-level timestamp, newline included.

    The Mac dates a session from that timestamp when the remote reports no
    birth time, which is always on Linux. A first-line-only head almost
    never has one: most transcripts open with a `last-prompt` record that
    carries none, and the first timestamp is on a record soon after it.
    With no such line among the first HEAD_LINES_MAX, or within `limit`
    (MAX_HEAD_BYTES), this ships the first line alone, exactly as head_chunk
    would. Both caps matter: the file's owner chooses how its bytes split
    into lines, and looking at every line of a megabyte of short ones took
    seconds, for each such file, with every other home waiting. Read a
    piece at a time as head_chunk reads, so a head found early costs no more
    than it holds.
    """
    limit = min(size, MAX_HEAD_BYTES if limit is None else limit)
    data = b""
    window = HEAD_BYTES
    start = looked = 0
    try:
        with open(path, "rb", opener=opener) as handle:
            while len(data) < limit and looked < HEAD_LINES_MAX:
                piece = metered(handle, min(window, limit - len(data)), meter)
                if not piece:
                    break
                data += piece
                window *= 2
                while looked < HEAD_LINES_MAX:
                    newline = data.find(b"\n", start)
                    if newline == -1:
                        break
                    if has_timestamp(data[start:newline]):
                        return 0, data[:newline + 1]
                    start = newline + 1
                    looked += 1
    except OSError:
        return None
    first = data.find(b"\n")
    return 0, data if first == -1 else data[:first + 1]


def whole_chunk(path, size, opener=None, meter=None):
    try:
        with open(path, "rb", opener=opener) as handle:
            return 0, metered(handle, size, meter)
    except OSError:
        return None


def created_time(stat):
    """The file's birth time where the platform records one, else None.

    Darwin has st_birthtime. Linux does not expose it through os.stat
    before python 3.12, and st_ctime is no substitute: POSIX requires
    write() to update ctime, so for any file inside the discovery window it
    equals mtime. A null tells the Mac to derive the start from the head
    record instead of trusting a date that is really the last write.
    """
    birth = getattr(stat, "st_birthtime", None)
    return birth if birth else None


# One row of SPECS. `tail_start` is the first tail window for "tail" and
# "head_tail"; `gate`, when set, is a predicate a matched path must pass;
# `stamped_head` makes a "head_tail" head run to the first timestamped line;
# `kept`, when set, is a predicate that lists a windowed file whatever its age;
# `empty` lists a "tail" file with nothing in it as read, and not as omitted;
# `newest` has the directories its first wildcard finds gone through by when
# they last changed, the newest first (HomeWalk.newest_first).
Spec = collections.namedtuple(
    "Spec", "tool pattern mode windowed tail_start gate stamped_head kept empty newest",
    defaults=(TAIL_BYTES, None, False, None, False, False))

# Patterns under this prefix expand only beneath the Claude config dirs
# that claude_roots accepts, so backups are skipped and a symlinked second
# name for a root does not list its files twice.
CLAUDE_PREFIX = ".claude*/"


def has_presence_lock(path, walk):
    """conversations/<id>.db* only while presence/<id>.lock exists.

    Antigravity keeps the lock open for the life of the session, so this
    ships the databases of running conversations and none of the ended
    ones, which can be many and large. The lock is looked for as `walk`
    (the home's HomeWalk) allows, so in another user's home a linked
    presence directory never tells whether some other file exists.
    """
    conversation = os.path.basename(path).rsplit(".db", 1)[0]
    agy = os.path.dirname(os.path.dirname(path))
    return walk.holds(os.path.join(agy, "presence", conversation + ".lock"))


# As much of active_sessions.json as is read to tell which sessions are open.
# The Mac takes no list with more than two thousand names in it.
OPEN_GROK_MAX_BYTES = 256 * 1024


def open_grok_sessions(walk):
    """The ids in the home's active_sessions.json, read once a snapshot. A
    list that cannot be read names none, and then everything goes by its age:
    the Mac reads the same list, and without it offers no Approve."""
    if walk.open_grok is None:
        walk.open_grok = set()
        try:
            with open(os.path.join(walk.home, ".grok", "active_sessions.json"), "rb",
                      opener=walk.opener) as handle:
                entries = loads_untrusted(handle.read(OPEN_GROK_MAX_BYTES + 1).decode("utf-8"))
        except (OSError, ValueError, RecursionError):
            entries = None
        for entry in entries if isinstance(entries, list) else ():
            names = [entry.get(key) for key in GROK_SESSION_KEYS] if isinstance(entry, dict) \
                else [entry]
            walk.open_grok.update(name for name in names if isinstance(name, str))
    return walk.open_grok


def is_open_in_grok(path, walk):
    """Whether sessions/<project>/<id>/events.jsonl is of a session that Grok
    has open.

    One process holds every session opened in it, and its terminal can show
    any of their prompts. One that asked yesterday has written nothing since,
    so its age says nothing, as with held_rollouts. Left out for it, without
    a word, it was one the Mac could not rule out, and an old tab took
    Approve from every other session of its process."""
    return os.path.basename(os.path.dirname(path)) in open_grok_sessions(walk)


def is_below_open_grok(path, walk):
    """The same for sessions/<project>/<id>/subagents/<id>/meta.json, of the
    session that started the subagent."""
    return is_open_in_grok(os.path.dirname(os.path.dirname(path)), walk)


def _kimi_family(tool, root):
    return [
        Spec(tool, root + "/session_index.jsonl", "tail", False, MAX_TAIL_BYTES),
        Spec(tool, root + "/sessions/*/*/state.json", "whole", True),
        Spec(tool, root + "/sessions/*/*/agents/main/wire.jsonl", "tail", True),
    ]


_AGY = ".gemini/antigravity-cli/"

# What each tool's monitor reads, relative to a home. Kimi session dirs are
# <root>/sessions/wd_<name>_<hash>/session_<uuid>, so two fixed levels
# stand in for a ** walk through whatever else lives under sessions/.
#
# sqlite databases ship with their -wal but never their -shm. The files
# are read at different instants, and a -shm index left over from an older
# -wal can steer a reader to the wrong frames; without one, the Mac's
# SQLiteSnapshot copies the pair and lets sqlite rebuild the index.
SPECS = (
    [
        # There can be hundreds of projects, most of them long past, and one's
        # folder last changed when a session started there.
        Spec("claude", CLAUDE_PREFIX + "projects/*/*.jsonl", "head_tail", True,
             stamped_head=True, newest=True),
        Spec("claude", CLAUDE_PREFIX + "sessions/*.json", "whole", False),
        # CodexMonitor.parsedStatus falls back from 64 KB to 1 MB to 4 MB
        # when the newest records are ones its parser skips, so the mirror
        # has to hold the widest of those windows from the first ship.
        Spec("codex", ".codex/sessions/**/rollout-*.jsonl", "head_tail", True,
             MAX_TAIL_BYTES),
    ]
    + _kimi_family("kimi", ".kimi-code")
    + _kimi_family("bearcode", ".bearcode")
    + [
        Spec("opencode", ".local/share/opencode/opencode.db", "whole", False),
        Spec("opencode", ".local/share/opencode/opencode.db-wal", "whole", False),
        Spec("grok", ".grok/active_sessions.json", "whole", False),
        Spec("grok", ".grok/sessions/*/*/summary.json", "whole", True),
        # In this order. The first says that a prompt is open, the second
        # which call it is about, and the press is held to the first as it
        # was read (grok_events_quiet). A prompt answered between the two
        # reads leaves its mark past that. Read the other way round, the
        # next prompt would stand beside the last call.
        #
        # The first is made with the session and stays empty until somebody
        # uses that. Such a session asks nothing, which the Mac has to be
        # told: with the file left out like any other empty one, an unused
        # tab took Approve from every other session of its process. Grok only
        # ever adds to it, so it is empty for no other reason.
        Spec("grok", ".grok/sessions/*/*/events.jsonl", "tail", True, kept=is_open_in_grok,
             empty=True),
        Spec("grok", ".grok/sessions/*/*/updates.jsonl", "tail", True),
        Spec("grok", ".grok/sessions/*/*/subagents/*", "dir", False),
        # What says that a subagent is over once its events, which say so as
        # well, are too old to be listed.
        Spec("grok", ".grok/sessions/*/*/subagents/*/meta.json", "whole", False,
             gate=is_below_open_grok),
        Spec("antigravity", _AGY + "presence/*.lock", "listing", False),
        Spec("antigravity", _AGY + "history.jsonl", "tail", False),
        Spec("antigravity", _AGY + "conversation_summaries.db", "whole", False),
        Spec("antigravity", _AGY + "conversation_summaries.db-wal", "whole", False),
        Spec("antigravity", _AGY + "brain/*/.system_generated/logs/transcript.jsonl",
             "tail", True),
        Spec("antigravity", _AGY + "conversations/*.db", "whole", False,
             gate=has_presence_lock),
        Spec("antigravity", _AGY + "conversations/*.db-wal", "whole", False,
             gate=has_presence_lock),
    ]
)

# What this process has shipped, per path: Shipped(size, mtime, covered,
# last_newline, end). `covered` is where the mirror's tail begins,
# `last_newline` the offset of the last newline shipped, and `end` what the
# shipped bytes end in (end_of); all three are None for whole files. Per
# process on purpose: a new helper has a new STREAM_ID, the Mac discards its
# mirror on seeing one, and everything ships fresh. A path that leaves the
# manifest leaves this too, so if it comes back it ships fresh rather than as
# growth against bytes the Mac no longer holds. Only snapshot() replaces it,
# and only once the response is fully built.
Shipped = collections.namedtuple("Shipped", "size mtime covered last_newline end", defaults=(None,))
SHIPPED = {}

# The same for each file that the last snapshot left out (still_kept). That it
# was not looked at does not say it is gone, and the Mac keeps its copy of all
# that is in `omitted`, so the file goes on from there when its turn comes
# again. Forgotten, everything in a home that was cut short shipped whole each
# time the home was reached, and homes that take turns sent the same
# megabytes for good.
#
# But the Mac remembers nothing of a file it is not told of, and may have let
# the copy go for want of room. So the first record after a gap has `since`:
# when the file had last changed as it was sent before. The Mac looks whether
# that is what it has, and if not waits for the file to ship whole. An older
# one would take its copy on trust, so this is only for a Mac whose request
# says that it looks.
KEPT = {}

# Files read to no purpose, per path: Barren(size, mtime, reason). One with
# no complete record costs up to MAX_TAIL_BYTES to find that out and ships
# nothing, so SHIPPED never holds it, and it was read again on every poll.
# While its size and mtime stand the answer does too. Kept as SHIPPED is,
# and for no more files than a home may list.
Barren = collections.namedtuple("Barren", "size mtime reason")
BARREN = {}

# Each home's place in the order the next snapshot takes them, the lowest
# first (in_turn, next_place). Like SHIPPED, only snapshot() replaces it.
PLACE_IN_TURN = {}


# How much of the end of what was shipped has to be there still for what
# follows it to pass for growth.
END_BYTES = 4096


def end_of(data):
    """(count, digest) of the last END_BYTES of `data`, or of all of it."""
    last = data[-END_BYTES:]
    return len(last), hashlib.sha256(last).digest()


def ship_decision(prev_size, prev_mtime, size, mtime):
    """What to ship for a file: "none", "growth" or "fresh".

    Growth is only trusted when the file got longer by no more than one
    tail's ceiling; a shrink, a same-size rewrite or a huge jump means the
    bytes the Mac holds may no longer be a prefix of the file, so it starts
    over with a reset. A file written over and past its old size looks just
    like growth, the more so after snapshots that left it out (KEPT), so
    file_chunks also looks whether what was shipped still ends where it did.
    """
    if prev_size is None:
        return "fresh"
    if size == prev_size and mtime == prev_mtime:
        return "none"
    if prev_size < size <= prev_size + MAX_TAIL_BYTES:
        return "growth"
    return "fresh"


def reader_offset(size, last_break, start):
    """Where ClaudeCodeMonitor.tail(of:startingAt:) starts its last window.

    It doubles from `start` until the window holds a newline with at least
    one byte after it, so all it needs to know is where the last such
    newline is (`last_break`, or -1 for none). It gives up at the ceiling.
    """
    window = min(start, MAX_TAIL_BYTES)
    while True:
        offset = size - window if size > window else 0
        if offset == 0 or offset <= last_break or window >= MAX_TAIL_BYTES:
            return offset
        window = min(window * 2, MAX_TAIL_BYTES)


def growth_is_mirrored(prev, size, data, start):
    """Whether appending `data` keeps the mirror's tail equal to the file's.

    A growth chunk holding one record bigger than the reader's window makes
    the reader double back past it, and if that reaches ahead of
    prev.covered the mirror answers from its hole. The widest reader the
    Mac runs on this file starts at `start`, and any narrower one lands
    later, so checking that one covers them all.
    """
    inner = data.rfind(b"\n", 0, len(data) - 1)
    last_break = prev.size + inner if inner != -1 else prev.last_newline
    return reader_offset(size, last_break, start) >= prev.covered


def growth_chunk(path, start, size, opener=None, meter=None):
    try:
        with open(path, "rb", opener=opener) as handle:
            handle.seek(start)
            return start, metered(handle, size - start, meter)
    except OSError:
        return None


def omission_reason(found):
    """Why a chunk read produced nothing shippable."""
    if found is None:
        return "unreadable"
    if found is OVERSIZED:
        return "no complete record within %d bytes" % MAX_TAIL_BYTES
    if found is INCOMPLETE:
        return "no complete record yet"
    return None


def last_newline_in(chunks, fallback):
    """Offset of the last newline across chunks, later chunks winning."""
    found = fallback
    for offset, data in chunks:
        index = data.rfind(b"\n")
        if index != -1:
            found = offset + index
    return found


def file_chunks(spec, path, size, mtime, prev, opener=None, meter=None):
    """(reset, [(offset, bytes)], Shipped or None) for one file, or what to
    omit it for: a reason string, or OVERSIZED or INCOMPLETE when it was
    read for a complete record and holds none. `prev` is SHIPPED's entry,
    or None. Every read opens the file through `opener` (see
    shipped_opener) and adds to `meter` (see metered)."""
    if spec.mode == "listing":
        return False, [], None
    if spec.mode == "whole" and size > WHOLE_MAX_BYTES:
        return "too large"
    decision = ship_decision(prev.size if prev else None,
                             prev.mtime if prev else None, size, mtime)
    if decision == "none":
        return False, [], prev
    if spec.mode == "whole":
        found = whole_chunk(path, size, opener, meter)
        return omission_reason(found) or (
            True, [found], Shipped(size, mtime, None, None))
    if decision == "growth":
        known, digest = prev.end or (0, None)
        found = growth_chunk(path, prev.size - known, size, opener, meter)
        reason = omission_reason(found)
        if reason:
            return reason
        data, grown = found[1], (prev.size, found[1][known:])
        if (digest is None or end_of(data[:known]) == prev.end) \
                and growth_is_mirrored(prev, size, grown[1], spec.tail_start):
            return False, [grown], Shipped(
                size, mtime, prev.covered, last_newline_in([grown], prev.last_newline), end_of(data))
    tail = tail_chunk(path, size, spec.tail_start, opener, meter)
    if tail is INCOMPLETE and size == 0 and spec.empty:
        return True, [(0, b"")], Shipped(size, mtime, 0, -1)
    if tail in (OVERSIZED, INCOMPLETE):
        return tail
    reason = omission_reason(tail)
    if reason:
        return reason
    chunk, covered = tail
    chunks = [chunk]
    if spec.mode == "head_tail":
        head = (stamped_head_chunk if spec.stamped_head else head_chunk)(
            path, size, opener=opener, meter=meter)
        reason = omission_reason(head)
        if reason:
            return reason
        chunks = [head, chunk]
    return True, chunks, Shipped(size, mtime, covered, last_newline_in([chunk], -1), end_of(chunk[1]))


def has_magic(part):
    return any(character in part for character in "*?[")


# How many directory entries one snapshot examines in any one home. A real
# agent tree holds a few thousand; past this the rest of that home's
# directories are reported as not looked at, and no other home waits. Each
# is held as a whole path, which its owner can make thousands of characters
# long, so an entry counts once for every so many its directory's path has.
MAX_WALK_ENTRIES = 100000
WALK_ENTRY_PATH = 256

# How many of a home's directories a walk keeps open at once, enough for
# every agent's own layout.
MAX_HELD_DIRECTORIES = 8


class HomeWalk(object):
    """How one snapshot looks into one home, and where what it could not
    look at is recorded (`unreadable`, path -> reason).

    In another user's home (cross_user) that user chooses every name and
    where every link leads, so a path there is followed by `find`, never by
    the kernel: one component at a time from the home's own descriptor,
    through directories that user owns. A link is read instead of followed.
    One whose text leads elsewhere in the same home goes on from there, as
    a dotfiles checkout needs; one whose text leaves the home ends there,
    before anything it names is touched. A stat alone would mount what an
    automounter keeps at that path, or wait on a mount that has stalled,
    and every other home would wait too. So a path that leads outside reads
    the same whatever lies behind it.

    Where a directory leads is worked out once a snapshot, not once for
    every name in it, and the directory last looked in stays open for the
    next name, so whoever makes a walk must `close` it.

    How many looks a home takes, how slow each is and how many fail are its
    owner's to choose too, so `going` is asked before every one: past the
    home's share the walk is `stopped`, for the reason that holds, and
    nothing more of the home is looked at this snapshot.
    """

    def __init__(self, home):
        self.home = home.rstrip("/") or "/"
        self.unreadable = {}
        self.foreign = cross_user(home)
        self.real_home = resolved_home(home)
        self.left = MAX_WALK_ENTRIES
        # When this turn at looking ends and whether that is a full share of
        # the time, and the most of a share that any turn has used.
        self.until, self.full, self.used = None, True, 0.0
        self.stopped = None
        # Which limit of its own, if any, left some of the home out, and
        # whether a total ran out where the home's own share had not.
        self.short, self.cut_off = None, False
        # The tools that were gone through to the end, and those of which
        # something could not be looked at (candidates).
        self.done, self.failed = set(), set()
        # The home as spelled and as it really is, by components: a link
        # may name it either way (/home/u when /home is itself a link).
        self.spelled = [part for part in self.home.split("/") if part]
        self.real = [part for part in self.real_home.split("/") if part]
        # directory -> where it leads, as (components below the home, links
        # and names that took), or Unplaced.
        self.places = {self.home: ((), 0, 0)}
        # The directories `directory` keeps open, each beneath the last.
        self.held = []
        # What open_grok_sessions found, once it has looked.
        self.open_grok = None

    def close(self):
        while self.held:
            os.close(self.held.pop()[1])

    @contextlib.contextmanager
    def turn(self, seconds, share):
        """Within it the home may be looked at for `seconds`, which are
        fewer than its `share` only when the total ends first (part_of)."""
        began = time.monotonic()
        self.until, self.full = began + seconds, seconds >= share
        try:
            yield
        finally:
            self.used = max(self.used, (time.monotonic() - began) / share)
            self.close()
            # As many as the home has directories, so no home's outlast it.
            self.places = {self.home: ((), 0, 0)}

    def going(self):
        """Whether more of the home may be looked at this snapshot."""
        if self.stopped is None:
            if len(self.unreadable) >= MAX_FAILED_LOOKS_PER_HOME:
                self.stop("%d paths could not be looked at, the rest not listed"
                          % len(self.unreadable))
            elif self.until is not None and time.monotonic() >= self.until:
                self.stop("out of time to look at it, the rest not listed", not self.full)
        return self.stopped is None

    def stop(self, reason, cut_off=False):
        """Looks no further into the home, for `reason`: a limit of its
        own, or with `cut_off` one that all of the homes share."""
        if self.stopped is None:
            self.stopped = reason
            if cut_off:
                self.cut_off = True
            else:
                self.short = self.short or reason

    def directory(self, at):
        """A descriptor on one of this user's own directories, by its
        components below the home, each on the way opened from the one
        above it with no link followed. It and the few above it stay open
        until another is wanted, so going through a tree opens each of its
        directories about once. Only a few, however deep the tree goes:
        descriptors are the whole process's, every home's hooks included."""
        while self.held and at[:len(self.held[-1][0])] != self.held[-1][0]:
            os.close(self.held.pop()[1])
        if not self.held:
            self.held.append(((), owned_dir_fd(self.real_home, self.foreign, ())))
        above, fd = self.held[-1]
        for name in at[len(above):]:
            above, fd = above + (name,), owned_child_fd(fd, name, self.foreign)
            self.held.append((above, fd))
            if len(self.held) > MAX_HELD_DIRECTORIES:
                os.close(self.held.pop(0)[1])
        return fd

    def follow(self, place, name, missing=False):
        """(components below the home, links, names, lstat result) of where
        `name` leads in a directory already placed, the links and names
        counted from the home down. Past LINK_HOPS_MAX links or
        MAX_RESOLVED_NAMES names it is ELOOP. With `missing` a name that is
        not there, or cannot be examined, is taken as it stands, and there
        may be no lstat result."""
        at, links, names = place
        names += 1
        # How far above the home a ".." has climbed. The way back down is
        # the home's own real path, so it needs no look at anything.
        above = 0
        pending, info = [name], None
        while pending:
            part = pending.pop()
            if part in ("", "."):
                continue
            if part == "..":
                if at:
                    at, info = at[:-1], None
                else:
                    above = min(above + 1, len(self.real))
                continue
            if above:
                if part != self.real[-above]:
                    raise self.leaves(above, [part] + pending[::-1])
                above -= 1
                continue
            try:
                info = os.stat(part, dir_fd=self.directory(at), follow_symlinks=False)
            except OSError as error:
                if not missing or isinstance(error, NotShipped):
                    raise
                at, info = at + (part,), None
                continue
            if not stat_module.S_ISLNK(info.st_mode):
                if pending and not stat_module.S_ISDIR(info.st_mode) and not missing:
                    raise OSError(errno.ENOTDIR, os.strerror(errno.ENOTDIR))
                at += (part,)
                continue
            target, info = os.readlink(part, dir_fd=self.directory(at)), None
            links += 1
            names += target.count("/") + 1
            if links > LINK_HOPS_MAX or names > MAX_RESOLVED_NAMES:
                raise OSError(errno.ELOOP, os.strerror(errno.ELOOP))
            steps = target.split("/")
            if target.startswith("/"):
                at, above = (), len(self.real)
                # All but the last, which when empty asks for a directory.
                steps = [step for step in steps[:-1] if step not in ("", ".")] + steps[-1:]
                if steps[:len(self.spelled)] == self.spelled:
                    steps, above = steps[len(self.spelled):], 0
            pending.extend(reversed(steps))
        if above:
            raise self.leaves(above, [])
        if info is None and not missing:
            info = os.fstat(self.directory(at))
        return at, links, names, info

    def leaves(self, above, names):
        """LeadsOutside for a path that goes on to `names` from so many
        directories `above` the home."""
        return LeadsOutside(where="/" + "/".join(
            self.real[:-above] + [name for name in names if name not in ("", ".")]))

    def place(self, directory):
        """Where a directory leads, as `places` holds it, each directory
        on the way worked out the first time it is asked for. One that is
        not to be found, or is no directory, fails the same way every time
        after, and is never opened to find out."""
        if directory != self.home and not inside(directory, self.home):
            raise LeadsOutside()
        beneath = []
        while directory not in self.places:
            directory, name = os.path.split(directory)
            beneath.append(name)
        found = self.places[directory]
        while beneath and not isinstance(found, Unplaced):
            name = beneath.pop()
            directory = os.path.join(directory, name)
            try:
                at, links, names, info = self.follow(found, name)
                if not stat_module.S_ISDIR(info.st_mode):
                    raise OSError(errno.ENOTDIR, os.strerror(errno.ENOTDIR))
                found = at, links, names
            except OSError as error:
                found = Unplaced(type(error), error.errno, error.strerror)
            self.places[directory] = found
        if isinstance(found, Unplaced):
            raise found.kind(found.code, found.reason)
        return found

    def find(self, path):
        """(components below the home, lstat result) of where a path in
        another user's home leads. Raises OSError when it leads out of the
        home (LeadsOutside), takes too long to follow (ELOOP), passes a
        directory that is not theirs (NotShipped), or is not there."""
        if path in self.places:
            at = self.place(path)[0]
            return at, os.fstat(self.directory(at))
        directory, name = os.path.split(path)
        at, _, _, info = self.follow(self.place(directory), name)
        return at, info

    def stat(self, path):
        """os.stat, which in another user's home follows only what `find`
        does."""
        return os.stat(path) if self.foreign is None else self.find(path)[1]

    def lstat(self, path):
        """os.lstat, which in another user's home looks only in a directory
        that `find` leads to."""
        if self.foreign is None:
            return os.lstat(path)
        directory, name = os.path.split(path)
        return os.stat(name, dir_fd=self.directory(self.place(directory)[0]), follow_symlinks=False)

    def leads_to(self, path):
        """The real path of a path in the home, as `stat` may look."""
        if self.foreign is None:
            return real_path(path)
        return os.path.join(self.real_home, *self.find(path)[0])

    def target(self, path):
        """Where a path in the home leads, or would: what real_path says,
        with a name that is missing or cannot be examined taken as it
        stands. In another user's home it goes no further than `find` does,
        and says (LeadsOutside.where) where a link out of it goes on to."""
        if self.foreign is None:
            return real_path(path)
        if not inside(path, self.home):
            raise LeadsOutside(where=path)
        place, names = ((), 0, 0), path[len(self.home):].split("/")[::-1]
        while names:
            try:
                place = self.follow(place, names.pop(), missing=True)[:3]
            except LeadsOutside as error:
                error.where = "/".join([error.where] + names[::-1])
                raise
        return os.path.join(self.real_home, *place[0])

    def holds(self, path):
        """Whether `path` exists, as `stat` may look."""
        if self.foreign is None:
            return os.path.exists(path)
        try:
            self.find(path)
            return True
        except OSError:
            return False

    def opener(self, name, flags):
        """The `opener` every read of a file here goes through.

        Never blocking: a FIFO swapped in after the stat opens at once and
        is refused, rather than stalling the one request loop every hook
        reply waits on. Only a regular file is read, and in another user's
        home only their own, both checked on the descriptor actually
        opened, in the directory `find` leads to. A link in the home that
        leads anywhere else, to /etc/shadow or to another user's
        transcripts, is not read.
        """
        flags |= os.O_NONBLOCK
        if self.foreign is None:
            fd = os.open(name, flags)
        else:
            at, _ = self.find(name)
            if not at:
                raise NotShipped(errno.EINVAL, "not a regular file")
            fd = os.open(at[-1], flags | os.O_NOFOLLOW, dir_fd=self.directory(at[:-1]))
        try:
            info = os.fstat(fd)
            if not stat_module.S_ISREG(info.st_mode):
                raise NotShipped(errno.EINVAL, "not a regular file")
            if self.foreign is not None and info.st_uid != self.foreign:
                raise NotShipped(errno.EPERM, "not its home's owner's own")
        except BaseException:
            os.close(fd)
            raise
        return fd

    def missed(self, path, doing, error):
        """Records a path that is there but could not be looked at. One
        that is simply not there says nothing."""
        if isinstance(error, LeadsOutside):
            self.unreadable[path] = error.strerror
        elif error.errno not in (errno.ENOENT, errno.ENOTDIR):
            self.unreadable[path] = "cannot %s: %s" % (doing, error.strerror)

    def list(self, directory, directories=False):
        """Names in a directory, or with `directories` only those of real
        directories in it, links left out. A directory that is not there is
        empty; one that is there but cannot be read is recorded, never read
        as empty. Only as many entries as the walk has left are read, so
        one directory of any size costs at most the home's budget, and one
        holding more is recorded as only partly looked at."""
        if not self.going():
            return []
        if self.left <= 0:
            self.over_budget(directory, "not looked at")
            return []
        weight = 1 + len(directory) // WALK_ENTRY_PATH
        try:
            names, read, whole = self.read_names(
                directory if self.foreign is None else self.directory(self.place(directory)[0]),
                directories, self.left // weight)
        except OSError as error:
            self.missed(directory, "list", error)
            return []
        self.left -= (read + 1) * weight
        if not whole and self.stopped is None:
            self.over_budget(directory, "only partly looked at")
        return sorted(names)

    def newest_first(self, paths):
        """Returns `paths`, what one directory lists, by when each last
        changed, the newest first. One that cannot be looked at comes last,
        to be looked at again there and said to be so. Yields None after
        each look, as expand_pattern does after a listing: there may be so
        many that the other tools' part of the time would go to it."""
        changed = []
        for path in paths:
            if not self.going():
                return []
            try:
                changed.append((-self.stat(path).st_mtime, path))
            except OSError:
                changed.append((0, path))
            yield None
        return [path for _, path in sorted(changed)]

    def over_budget(self, directory, how):
        self.short = self.short or "over its home's walk budget"
        self.unreadable[directory] = "over its home's walk budget, " + how

    def read_names(self, directory, directories, limit):
        """(names, read, whole): names from a directory, a path or a
        descriptor, how many entries that read, at most `limit` and no more
        once the home's time is up, and whether that was all of them.
        Whether an entry is a directory comes with it, where the file
        system says so."""
        names, read = [], 0
        with os.scandir(directory) as entries:
            for entry in entries:
                if read >= limit or (read % 256 == 255 and not self.going()):
                    return names, read, False
                read += 1
                if not directories or is_real_directory(entry):
                    names.append(entry.name)
        return names, read, True


def matching(directory, part, walk, directories=False):
    """Entries of `directory` matching one pattern component, as `walk` (a
    HomeWalk) may list them, only real directories when asked. Like glob, a
    wildcard never matches a hidden name unless the component asks for one."""
    hidden = part.startswith(".")
    return [os.path.join(directory, name)
            for name in walk.list(directory, directories)
            if (hidden or not name.startswith("."))
            and fnmatch.fnmatchcase(name, part)]


def is_real_directory(entry):
    """Whether a directory entry is a directory and not a link to one."""
    try:
        return entry.is_dir(follow_symlinks=False)
    except OSError:
        return False


# How far below its start a "**" walk goes. Codex nests sessions/YYYY/MM/DD,
# three levels; anything this deep is not an agent's layout, and a tree
# deep enough to overflow a recursive walk is one user's way to fail every
# snapshot of a host watched as root.
MAX_WALK_DEPTH = 32


def subdirectories(directory, walk):
    """`directory` and every directory beneath it, for "**", depth first and
    the last names first: Codex names its directories by date, so whichever
    budget runs out, it is the oldest that go without. Symlinked directories
    are not followed, so a link loop cannot run forever, and are told apart
    without following them. Iterative and bounded at MAX_WALK_DEPTH: a
    directory past it is recorded in the walk's `unreadable` and not
    entered, so it reads as not looked at rather than as empty. The base
    itself is listed as `walk` allows, so in another user's home a linked
    base leading out of it walks nothing."""
    pending = [(directory, 0)]
    while pending and walk.going():
        current, depth = pending.pop()
        yield current
        children = matching(current, "*", walk, directories=True)
        if children and depth >= MAX_WALK_DEPTH:
            walk.unreadable[current] = "deeper than %d levels, not walked" % MAX_WALK_DEPTH
            continue
        pending.extend((path, depth + 1) for path in children)


def expand_pattern(base, pattern, walk, newest=False):
    """Candidate paths for a glob pattern under `base`, each as it is
    found, so a walk stopped on the way has given the first of them, or with
    `newest` those in the directories that changed last (see Spec).

    glob.glob would do, except that it reads a directory it may not open
    as an empty one, and "found nothing" must never look like "could not
    look". This records such directories in the walk's `unreadable`
    instead. Literal components are joined without a check; the caller
    decides, after its own check of where the path leads.

    None comes after the last of each directory listed, since one may take
    its time and hold nothing that matches: whoever goes through these can
    turn to something else there too (candidates).
    """
    part, _, rest = pattern.partition("/")
    if part == "**":
        found = subdirectories(base, walk)
    elif has_magic(part):
        found = matching(base, part, walk)
        if newest:
            found, newest = (yield from walk.newest_first(found)), False
    else:
        found = [os.path.join(base, part)]
    for path in found:
        if not walk.going():
            return
        if rest:
            yield from expand_pattern(path, rest, walk, newest)
        else:
            yield path
    if has_magic(part):
        yield None


def expand(specs, walk, claude_dirs):
    """(spec, path) for every candidate of one tool's `specs` in one home,
    in a stable order, as its `walk` may look, None among the paths as in
    expand_pattern. `claude_dirs` are the home's Claude config dirs.

    The expansion runs here, inside the privileged process, never in a
    calling shell that cannot read the homes it names.
    """
    for spec in specs:
        if spec.pattern.startswith(CLAUDE_PREFIX):
            rest = spec.pattern[len(CLAUDE_PREFIX):]
            bases = claude_dirs
        else:
            rest = spec.pattern
            bases = [walk.home]
        for base in bases:
            # Anything a hostile tree can make the walk raise costs this
            # base the rest of this one pattern, reported as not looked at,
            # never the snapshot.
            try:
                for path in expand_pattern(base, rest, walk, spec.newest):
                    yield spec, path
            except Exception as error:
                walk.unreadable[base] = "cannot expand %s: %s" % (rest, type(error).__name__)


def in_turn(homes):
    """`homes` in the order this snapshot takes them.

    The totals keep a snapshot inside the Mac's timeout and its limits, and
    a few homes that use all their shares can use up a total. Taken in the
    same order every time, whichever homes came after them would never be
    looked at again, so the order follows from the last snapshot."""
    return sorted(homes, key=lambda home: PLACE_IN_TURN.get(home, 0))


def next_place(home, used, cut_off):
    """`home`'s place in the next snapshot's order: the more it `used` of
    its shares (1 is all of one), in quarters, the later it comes, wearing
    off by one a snapshot. One that a total `cut_off` had no full turn, so
    it only moves forward, ahead of every home that had one before long."""
    waited = PLACE_IN_TURN.get(home, 0) - 1
    return waited if cut_off else max(min(int(used * 4), 4), waited)


def part_of(left, homes, share):
    """How long the next of so many `homes` may be looked at, with `left`
    seconds for all of them: its `share` at least, for as long as there is
    any time, and an even part of what is left where that is more.

    A share alone is not enough for an honest home on a slow disk. It was cut
    on every snapshot, and at the same place, with most of the time unused.
    Homes that take long come last (in_turn), so they have what the others
    did not need, and a home that takes all it can get still leaves the rest
    of them as much each as it had."""
    return min(left, max(share, left / homes))


def candidates(walks, claude_dirs, deadline):
    """(spec, home, path) for every candidate of every spec, a home at a
    time, each for as long as its part of the time lasts (part_of) and none
    past `deadline`. `claude_dirs` maps each home to its own.

    Of a home's time every tool has an even part, and one with more to look
    at than fits in it goes on when the others have had theirs. Gone
    through one after the other, whatever came after a tool that was slow
    to look through was left out, and the same tools every time. Nor do
    they take turns from one snapshot to the next, since a row is only as
    new as the last snapshot that listed its files.

    Each walk is told which tools were gone through to the end before it
    stopped, and of which of them something could not be looked at, for
    left_out."""
    tools = collections.OrderedDict()
    for spec in SPECS:
        tools.setdefault(spec.tool, []).append(spec)
    for index, home in enumerate(in_turn(walks)):
        walk = walks[home]
        if walk.unreadable:
            # A Claude profile could not be looked at, and nothing that a
            # stopped home is named with would say which.
            walk.failed.update(tools)
        seconds = part_of(deadline - time.monotonic(), len(walks) - index, FILE_SECONDS_PER_HOME)
        with walk.turn(seconds, FILE_SECONDS_PER_HOME):
            waiting = [(tool, expand(specs, walk, claude_dirs.get(home, ())))
                       for tool, specs in tools.items()]
            while waiting:
                looking, waiting = waiting, []
                for place, (tool, found) in enumerate(looking):
                    began, failed = time.monotonic(), len(walk.unreadable)
                    part = (walk.until - began) / (len(looking) - place)
                    for spec, path in found:
                        if path is not None:
                            yield spec, home, path
                        # Not after a path the pattern names outright, which
                        # may be a database with its WAL to come: the further
                        # apart the two are read, the less they match.
                        if has_magic(spec.pattern) and time.monotonic() - began >= part:
                            waiting.append((tool, found))
                            break
                    else:
                        if walk.stopped is None:
                            walk.done.add(tool)
                    if len(walk.unreadable) > failed:
                        walk.failed.add(tool)


def left_out(home, walk, claude_dirs):
    """The one record for all that a stopped home was not looked at for. It
    keeps the home's mirror as it was: could not look, not nothing there.

    The Mac answers a row by keys only where every file the row is told from
    was read, and beneath an omitted directory nothing counts as read
    (RemoteStateVouch). With the home named as a whole, one with more Claude
    history than there was time for had no Codex or Grok row that could be
    answered, though all of theirs had been read. So where tools were gone
    through to the end, and there was nothing of theirs that could not be
    looked at, `only` names the directories of the rest: what was left out
    is all in those. An older Mac goes by `path` alone, for the whole home."""
    record = {"path": home, "reason": walk.stopped}
    whole = walk.done - walk.failed
    directories = dict((tool, [os.path.join(walk.home, relative)]) for tool, relative in TOOL_STATE_DIRS)
    directories["claude"] = list(claude_dirs)
    rest = [directory for tool in TOOL_ORDER if tool not in whole for directory in directories[tool]]
    if whole and 0 < len(rest) <= MAX_LEFT_OUT_NAMED \
            and sum(encoded_size(directory) for directory in rest) <= MAX_LEFT_OUT_BYTES:
        record["only"] = rest
    return record


def still_kept(omitted, homes, listed, shipped, shipped_before):
    """The KEPT to commit: what the Mac has of files that `shipped`, this
    snapshot's, does not list and that `omitted` covers, by name or by a
    directory above them. `homes` are the homes by their directories, and
    `listed` counts what each lists. With that, no home is remembered for
    more files than it may list, since its owner could have others left out
    every time."""
    names = set()
    for record in omitted:
        names.update(record.get("only", (record["path"],)))
    kept, count = {}, collections.Counter(listed)
    for memory in (shipped_before, KEPT):
        for path, record in memory.items():
            if path in shipped or path in kept:
                continue
            above, covered = path, path in names
            while above not in homes and above != "/":
                above = os.path.dirname(above)
                covered = covered or above in names
            home = homes.get(above)
            if covered and home is not None and count[home] < MAX_FILES_PER_HOME:
                kept[path] = record
                count[home] += 1
    return kept


def stat_or_note(path, walk):
    """walk.stat, or None. A path that is simply gone stays silent; one that
    exists but cannot be examined, or leads out of another user's home, is
    recorded as not looked at."""
    try:
        return walk.stat(path)
    except OSError as error:
        walk.missed(path, "examine", error)
        return None


def ancestors(home, path):
    """Directories between `path` and `home`, the home itself excluded."""
    found = []
    parent = os.path.dirname(path)
    prefix = home.rstrip("/") + "/"
    while parent.startswith(prefix):
        found.append(parent)
        parent = os.path.dirname(parent)
    return found


def stat_entry(path, info):
    return {"path": path, "mtime": info.st_mtime, "created": created_time(info)}


# What one snapshot reads from any one home, and in all. Each home's owner
# decides how much state it holds, and a file over a budget is read whole
# into memory and then base64 inside one reply line, so without these a few
# sparse files could grow the root helper by gigabytes and push the reply
# past the Mac's line cap, failing every user's view of the host. It is what
# is read that counts, whether or not any of it ships: files that end in an
# omission once cost nothing here and hundreds of megabytes of reading. A
# file left over is omitted, so the Mac keeps what it has, and ships on a
# later snapshot: anything already shipped costs nothing to list again. One
# home fits a whole file at WHOLE_MAX_BYTES, and the total fits two such
# homes.
HOME_BYTES_BUDGET = 20 * 1024 * 1024
SNAPSHOT_BYTES_BUDGET = 48 * 1024 * 1024
MAX_FILES_PER_HOME = 4096
# And what holding them costs the Mac. Its mirror is sparse, but its file
# system allocates and zero-fills the gap before a chunk written less than
# ZERO_FILL_REACH past what is there, so a file that ships a few hundred
# bytes, a head and a far-off tail, costs up to that much writing. The Mac
# bounds the same estimate with the same numbers (RemoteMirror), and a
# snapshot past them, which one home of sparse files could make every time,
# was refused whole.
ZERO_FILL_REACH = 16 * 1024 * 1024
HOME_FILL_BUDGET = 512 * 1024 * 1024
SNAPSHOT_FILL_BUDGET = 1536 * 1024 * 1024
# And the records it lists, per home and in all: each file and each of its
# chunks, each directory, and each omission or path not looked at. Empty
# files cost nothing against the byte budgets, and the Mac refuses a
# snapshot past 200,000 records (homes, warnings, processes and their open
# files counted too), so one home's few hundred thousand empty files would
# otherwise fail the whole host's view on every poll. A home over its share
# is summarised as one omission of the home itself, which keeps its whole
# mirror as it was: could not look, not nothing there. A file is at most
# three records, so a full file budget leaves a quarter of the share for
# directories and omissions.
MAX_RECORDS_PER_HOME = 16384
SNAPSHOT_RECORDS_BUDGET = 131072
# And the time it takes to look. A home's owner chooses how much there is to
# look at and how slow each look is, while the Mac waits 30 seconds for a
# snapshot and then kills the helper, and the next one starts the same work
# over: one home that could use all of that up blinded the whole host. So
# looking through the homes' files has a total and each home a share of it,
# or more where the others leave it more (part_of). Finding the Claude roots,
# done for every home before any is walked, has a smaller total and share
# within the same time, but a host's only home has all ten seconds for both.
# Nor does the helper look on in a home where so many paths could not be
# looked at. Past any of these a home is summarised as one over its records
# is, and in_turn sees that a total does not fall on the same homes every time.
FILE_BUDGET_SECONDS = 10
FILE_SECONDS_PER_HOME = 2.5
ROOT_BUDGET_SECONDS = 2.5
ROOT_SECONDS_PER_HOME = 0.5
MAX_FAILED_LOOKS_PER_HOME = 1024
# How many directories a stopped home's one record may name, and in how many
# bytes of the reply (left_out): six tools' own, and more Claude profiles than
# anybody keeps. It lies outside the home's share, so both are small.
MAX_LEFT_OUT_NAMED = 16
MAX_LEFT_OUT_BYTES = 4096
# From the start of a snapshot to the end of its files. The processes come
# first, within limits of their own, and what they leave of this bounds the
# files as well, since the Mac waits for the two together.
SNAPSHOT_SECONDS = 22
# The rest of what the Mac counts is bounded too, since an account sizes
# each: the names at a home's top level (read for Claude roots), the
# warnings they raise, agent-named processes (any user may name one so),
# and the files each holds open. Past a share, warnings are counted rather
# than named, a user's processes are left out and the user named in
# processes_over (could not look, not none running), and a process's open
# files read as open_failed. With homes allowed a generous thousand, the
# worst case of everything stays inside the Mac's 200,000.
MAX_ROOT_LISTING = 4096
MAX_ROOT_WARNINGS_PER_HOME = 16
MAX_WARNINGS = 1024
MAX_AGENT_PROCESSES_PER_USER = 256
MAX_AGENT_PROCESSES = 2048
MAX_OPEN_PER_PROCESS = 64
MAX_OPEN_PER_USER = 1024
MAX_OPEN_TOTAL = 8192
# What looking at an agent process costs is its owner's to choose as well:
# every descriptor of a codex or agy is read, up to the process's hard
# limit, and each process costs subprocesses (an lsof or two on Darwin, a
# tmux capture per agy in a pane), each with a timeout but none across
# them. So descriptors are capped per process, per user and in all before
# they are read, a process past a cap reading as open_failed, and all of a
# snapshot's per-process work draws on a time share per user and a total,
# a round at a time as tmux_panes does. A user past either has none of
# their processes listed and is named in processes_over.
MAX_FDS_PER_PROCESS = 4096
MAX_FDS_PER_USER = 32768
MAX_FDS_TOTAL = 262144
LSOF_OUTPUT_MAX = 8 * 1024 * 1024
PROCESS_CALL_SECONDS = 5
PROCESS_SECONDS_PER_USER = 4
PROCESS_BUDGET_SECONDS = 8
# The whole of it together, from the first ps to the last look. Each stage
# has a budget of its own, which several users could between them spend one
# after the other, and the Mac waits 30 seconds for a whole snapshot, files
# included, before it gives the helper up.
PROCESSES_SECONDS = 15
# And the bytes all of that takes in the reply line, which the Mac refuses
# whole past 256 MB. Counting records is not enough: a path is its owner's
# to name, up to 4096 bytes, and json_line writes each byte that is not
# UTF-8 as a six-byte escape, so one home's paths alone could make a line
# of hundreds of megabytes. Each record is charged its strings as they
# will be encoded plus a fixed allowance for its keys and numbers, against
# a share per home and a total, beside the record budgets and with the
# same summary past them. Chunk payloads are the byte budgets' above, and
# their base64 is a third more. A warning is cut past its own bound, and a
# user's processes past theirs are left out like those over the count,
# named in processes_over. Everything together stays well inside the cap.
MAX_TEXT_BYTES_PER_HOME = 8 * 1024 * 1024
SNAPSHOT_TEXT_BUDGET = 64 * 1024 * 1024
RECORD_TEXT_OVERHEAD = 160
CHUNK_TEXT_OVERHEAD = 48
MAX_WARNING_BYTES = 4096
MAX_PROCESS_BYTES_PER_USER = 8 * 1024 * 1024
MAX_PROCESS_BYTES = 32 * 1024 * 1024


def encoded_size(text):
    """The bytes `text` takes in the reply line, as json_line writes it."""
    return len(json.dumps(valid_text(text)))


# The longest name and path the Mac's mirror is known to hold. Foundation
# spells a name decomposed, and APFS takes 255 characters of that spelling,
# so a name Linux allows (255 bytes) can be one the Mac refuses: 86 of
# U+0390 are 172 bytes here and 258 characters there. The kernel takes 1024
# bytes a path, and the mirror's own root on the Mac uses some of it. A
# path past either is omitted, charged to its own home, rather than sent
# for the Mac to fail on.
MAX_MIRROR_NAME_UNITS = 255
MAX_MIRROR_PATH_BYTES = 768


def mac_name_units(name):
    """An upper bound on the characters the Mac counts in `name`, a valid
    string: its full canonical decomposition, in UTF-16 units. The Mac
    leaves some characters whole, and none decomposes further than NFD."""
    if name.isascii():
        return len(name)
    return len(unicodedata.normalize("NFD", name).encode("utf-16-le")) // 2


def mac_path_bytes(path):
    """An upper bound on the bytes the Mac spells `path`, a valid string,
    in. Per character, since the Mac leaves some whole that NFD shortens
    (U+2126 is three bytes, its decomposition two)."""
    if path.isascii():
        return len(path)
    return sum(max(len(character.encode("utf-8")),
                   len(unicodedata.normalize("NFD", character).encode("utf-8")))
               for character in path)


def mirrorable(path):
    """Whether the Mac's mirror can hold `path`, in the form it is sent."""
    text = valid_text(path)
    if mac_path_bytes(text) > MAX_MIRROR_PATH_BYTES:
        return False
    return all(mac_name_units(name) <= MAX_MIRROR_NAME_UNITS for name in text.split("/"))


def path_text(path, reason=None):
    """What a dir or omission record naming `path` costs the reply."""
    cost = RECORD_TEXT_OVERHEAD + encoded_size(path)
    if reason is not None:
        cost += encoded_size(reason)
    return cost


def held_rollouts(processes):
    """{user: {file name: real paths}} of the Codex rollouts each user's
    own codex processes hold open.

    A rollout stops being written exactly while its prompt waits, so its
    age says nothing about whether one does. A subagent that had asked the
    evening before was left out by age, without a word, and the Mac took
    its session's one fresh request for the only one: the key that meant
    yes to it approved the subagent's. One that is still open is listed
    however old it is. Only the user's own process says so, since anyone
    may hold a file open that they can read."""
    held = {}
    for entry in processes or ():
        if entry.get("comm") == "codex":
            names = held.setdefault(entry.get("user"), {})
            for path in entry.get("open") or ():
                names.setdefault(os.path.basename(path), set()).add(path)
    return held


def is_held(path, walk, held):
    """Whether a file is one of those `held` open, a home's share of
    held_rollouts. Told by name first, since resolving every old rollout a
    home has kept would cost a look at each."""
    paths = held.get(os.path.basename(path))
    try:
        return bool(paths) and walk.leads_to(path) in paths
    except OSError:
        # Perhaps it is: listed, whatever fails about it is said.
        return True


def read_cost(spec, info, prev):
    """The most a file can take to read this snapshot: nothing when it is
    unchanged since it last shipped or too large to ship, its size when
    shipped whole, and the widest tail, with a head where one ships,
    otherwise. Growth read and then found not to be enough comes on top."""
    if spec.mode == "listing":
        return 0
    if ship_decision(prev.size if prev else None, prev.mtime if prev else None,
                     info.st_size, info.st_mtime) == "none":
        return 0
    if spec.mode == "whole":
        return info.st_size if info.st_size <= WHOLE_MAX_BYTES else 0
    head = min(info.st_size, MAX_HEAD_BYTES) if spec.mode == "head_tail" else 0
    return min(info.st_size, MAX_TAIL_BYTES) + head


def fill_cost(spec, info, prev):
    """The most a file's gap can be this snapshot, before it is read: one
    that ships fresh, all of it past the first tail window, is a gap up to
    ZERO_FILL_REACH ahead of its tail."""
    if spec.mode not in ("tail", "head_tail") or info.st_size <= spec.tail_start \
            or ship_decision(prev.size if prev else None, prev.mtime if prev else None,
                             info.st_size, info.st_mtime) != "fresh":
        return 0
    return min(info.st_size, ZERO_FILL_REACH)


def fill_estimate(chunks):
    """What the Mac may have to fill to write a fresh file's chunks, by the
    sum RemoteMirror.estimatedFill makes: each gap before one, in offset
    order, up to ZERO_FILL_REACH. Growth lands where the mirror ends, so it
    opens none."""
    end = fill = 0
    for offset, data in sorted(chunks, key=lambda chunk: chunk[0]):
        fill += min(max(offset - end, 0), ZERO_FILL_REACH)
        end = max(end, offset + len(data))
    return fill


def manifest(now, warnings, shipped_before, barren=None, turns=None, held=None, until=None, kept=None):
    """files, dirs, omitted, and the SHIPPED map to commit if the snapshot
    that asked for them completes. It never touches SHIPPED itself. `barren`,
    `turns` and `kept`, when given, are filled with the BARREN, PLACE_IN_TURN
    and KEPT to commit beside it, and without `kept` no file goes on from
    KEPT either. `held` is each home's part of held_rollouts, and `until` the
    time by which the looking must be over, whatever is left of its own
    budget."""
    held = held or {}
    kept_before = {} if kept is None else KEPT
    deadline = time.monotonic() + FILE_BUDGET_SECONDS
    if until is not None:
        deadline = min(deadline, until)
    # What could not be looked at stays with each home's walk, so it counts
    # against its own home.
    walks = collections.OrderedDict((home, HomeWalk(home)) for home in home_dirs())
    spelled = dict((walk.home, home) for home, walk in walks.items())
    claude_dirs = {}
    for projects in claude_roots(warnings, walks, deadline):
        directory = os.path.dirname(projects)
        claude_dirs.setdefault(spelled[os.path.dirname(directory)], []).append(directory)
    files, dirs, omitted = [], {}, []
    seen = set()
    shipped = {}
    listed = collections.Counter()
    # What a file costs, against each home's share and the total: used[what]
    # is counted by home, and by None for all of them.
    budgets = {"byte": (HOME_BYTES_BUDGET, SNAPSHOT_BYTES_BUDGET),
               "fill": (HOME_FILL_BUDGET, SNAPSHOT_FILL_BUDGET)}
    used = dict((what, collections.Counter()) for what in budgets)
    records, records_total = collections.Counter(), 0
    texts, text_total = collections.Counter(), 0

    def take(home, count, text):
        """Whether `home` may list `count` more records, taking `text`
        bytes of the reply line. The first refusal stops its walk: nothing
        more of it is listed this snapshot."""
        nonlocal records_total, text_total
        if walks[home].stopped:
            return False
        own = records[home] + count > MAX_RECORDS_PER_HOME \
            or texts[home] + text > MAX_TEXT_BYTES_PER_HOME
        if own or records_total + count > SNAPSHOT_RECORDS_BUDGET \
                or text_total + text > SNAPSHOT_TEXT_BUDGET:
            walks[home].stop("over its home's record budget, the rest not listed", not own)
            return False
        records[home] += count
        records_total += count
        texts[home] += text
        text_total += text
        return True

    def omit(home, path, reason):
        """Lists one omission of `home`'s, if its share allows."""
        if take(home, 1, path_text(path, reason)):
            omitted.append({"path": path, "reason": reason})

    def fits(home, path, what, amount):
        """Whether `amount` more fits the budget for `what`. A file that
        does not is omitted, for a later snapshot to ship."""
        share, total = budgets[what]
        own = used[what][home] + amount > share
        if not amount or not (own or used[what][None] + amount > total):
            return True
        walks[home].cut_off = walks[home].cut_off or not own
        omit(home, path, "over this snapshot's %s budget, ships later" % what)
        return False

    def spend(home, what, amount):
        used[what][home] += amount
        used[what][None] += amount

    with contextlib.closing(candidates(walks, claude_dirs, deadline)) as looks:
        for spec, home, path in looks:
            walk = walks[home]
            if path in seen or path in walk.unreadable:
                continue
            # Another user's link out of their home is never followed, not
            # even to stat or to learn whether its target exists: what it
            # leads to is not theirs to show, so it reads the same whatever
            # is there (HomeWalk.find).
            info = stat_or_note(path, walk)
            if info is None:
                continue
            is_dir = stat_module.S_ISDIR(info.st_mode)
            if (spec.mode == "dir") != is_dir:
                continue
            if not is_dir and not stat_module.S_ISREG(info.st_mode):
                continue
            if spec.windowed and now - info.st_mtime >= DISCOVERY_WINDOW_SECONDS \
                    and not is_held(path, walk, held.get(home, {})) \
                    and not (spec.kept is not None and spec.kept(path, walk)):
                continue
            # The gate runs on names the home's owner chose, so whatever it
            # raises is that one path's, recorded as not looked at, never
            # the snapshot's.
            try:
                gated = spec.gate is not None and not spec.gate(path, walk)
            except Exception as error:
                walk.unreadable[path] = "cannot examine: %s" % type(error).__name__
                continue
            if gated:
                continue
            seen.add(path)
            # A name the Mac cannot hold would fail there, so it costs its
            # own home one omission here. Its ancestors are its prefixes,
            # so every one listed below passes too.
            if not mirrorable(path):
                omit(home, path, "its name is longer than the Mac's mirror can hold")
                continue
            if is_dir:
                if not take(home, 1, path_text(path)):
                    continue
                dirs[path] = stat_entry(path, info)
            else:
                if listed[home] >= MAX_FILES_PER_HOME:
                    walk.short = walk.short or "over its home's file budget"
                    omit(home, path, "over its home's file budget")
                    continue
                # Counted however it ends, or files that all end in an
                # omission would never reach the limit.
                listed[home] += 1
                known = BARREN.get(path)
                if known is not None \
                        and (known.size, known.mtime) == (info.st_size, info.st_mtime):
                    omit(home, path, known.reason)
                    if barren is not None:
                        barren[path] = known
                    continue
                prev = shipped_before.get(path) or kept_before.get(path)
                if not fits(home, path, "byte", read_cost(spec, info, prev)) \
                        or not fits(home, path, "fill", fill_cost(spec, info, prev)):
                    continue
                # One file's failure is that file's omission, never the
                # snapshot's: a user who can plant a file must not be able
                # to blind the host for everyone.
                meter = [0]
                try:
                    result = file_chunks(spec, path, info.st_size, info.st_mtime,
                                         prev, walk.opener, meter)
                except Exception as error:
                    result = "cannot read: %s" % type(error).__name__
                spend(home, "byte", meter[0])
                if result in (OVERSIZED, INCOMPLETE):
                    result = omission_reason(result)
                    if barren is not None:
                        barren[path] = Barren(info.st_size, info.st_mtime, result)
                # Omitting the file says nothing about the session, which is
                # recoverable on the next poll. Shipping it empty would wipe
                # the Mac's copy and delete its row, which is not.
                if not isinstance(result, tuple):
                    omit(home, path, result)
                    continue
                reset, chunks, record = result
                # Growth that had to ship fresh after all opens a gap too.
                fill = fill_estimate(chunks) if reset else 0
                if not fits(home, path, "fill", fill):
                    continue
                if not take(home, 1 + len(chunks),
                            path_text(path) + CHUNK_TEXT_OVERHEAD * len(chunks)):
                    continue
                spend(home, "fill", fill)
                item = stat_entry(path, info)
                item.update({
                    "size": info.st_size,
                    "reset": reset,
                    "chunks": [[offset, base64.b64encode(data).decode("ascii")]
                               for offset, data in chunks],
                })
                if prev is not None and path not in shipped_before and not reset:
                    item["since"] = prev.mtime
                files.append(item)
                if record is not None:
                    shipped[path] = record
            for parent in ancestors(home, path):
                if parent in dirs:
                    continue
                parent_info = stat_or_note(parent, walk)
                if parent_info is not None:
                    if not take(home, 1, path_text(parent)):
                        break
                    dirs[parent] = stat_entry(parent, parent_info)
    notes = []
    for home, walk in walks.items():
        for path in sorted(walk.unreadable):
            reason = walk.unreadable[path]
            if not take(home, 1, path_text(path, reason)):
                break
            notes.append({"path": path, "reason": reason})
    omitted.extend(sorted(notes, key=lambda note: note["path"]))
    # One record for all the rest of each home that was stopped, outside its
    # share: there is one per home, and the homes are root's to make.
    omitted.extend(left_out(home, walk, claude_dirs.get(home, ()))
                   for home, walk in walks.items() if walk.stopped)
    if kept is not None:
        kept.update(still_kept(omitted, spelled, listed, shipped, shipped_before))
    # The Mac keeps what it has of whatever is omitted and says nothing of
    # it, so these are the one word a person can find about rows that are
    # old or missing. A home with more than a limit of its own allows is
    # named, and so is a host's only home, which has every total to itself.
    # Which of several a total leaves out changes every time, and the Mac
    # logs all of the warnings again whenever one does, so those are not.
    takes_turns = False
    for home, walk in walks.items():
        short = walk.short or (walk.stopped if len(walks) == 1 else None)
        if short:
            warnings.append("home %s only partly looked at, so its rows may be out of date: %s"
                            % (home, short))
        elif walk.stopped:
            takes_turns = True
    if takes_turns:
        warnings.append("not every home fits in one snapshot, so they take turns and their rows "
                        "may be out of date")
    if turns is not None:
        for home, walk in walks.items():
            most = max([walk.used, records[home] / MAX_RECORDS_PER_HOME,
                        texts[home] / MAX_TEXT_BYTES_PER_HOME]
                       + [used[what][home] / budgets[what][0] for what in budgets])
            turns[home] = next_place(home, most, walk.cut_off)
    return files, [dirs[path] for path in sorted(dirs)], omitted, shipped


def home_entries(warnings, omitted=None):
    """The homes scanned, each with its owner, and a warning for any home
    that cannot be listed: a glob there finds nothing, which must not read
    as nothing being there.

    Such a home also goes into `omitted` when a list is passed. The warning
    is free text for a person; the omission is what tells the Mac not to
    sweep its mirror of that home empty. A home owned_home refuses is
    reported the same way: its users' sessions are not looked at, which
    must not read as there being none."""
    entries = []
    for home, reason in refused_homes():
        warnings.append("refused home %s: %s" % (home, reason))
        if omitted is not None:
            omitted.append({"path": home, "reason": "refused: %s" % reason})
    for home in home_dirs():
        # Only whether it opens matters, so one name is read, not all of
        # them: its owner chooses how many there are, and a whole listing
        # on every snapshot let one home grow every snapshot's time.
        try:
            with os.scandir(home) as names:
                for _ in names:
                    break
        except OSError as error:
            warnings.append("cannot list home %s: %s" % (home, error))
            if omitted is not None:
                omitted.append({"path": home, "reason": "cannot list: %s" % error.strerror})
        entries.append({"path": home, "user": home_owner(home)[0]})
    return entries


def home_owner(home):
    """(user, uid, gid) of a home. The user is the owner's name, or the
    home's basename when there is none; hook events carry the same name as
    the snapshot's homes. uid and gid are None when the home cannot be
    examined."""
    user, uid, gid = os.path.basename(home), None, None
    try:
        info = os.stat(home)
        uid, gid = info.st_uid, info.st_gid
    except OSError:
        return user, uid, gid
    try:
        import pwd
        entry = pwd.getpwuid(uid)
        user, gid = entry.pw_name, entry.pw_gid
    except (ImportError, KeyError):
        pass
    return user, uid, gid


# How long a child that was killed is waited for. The kill works at once on
# any ordinary child, so one still there after this may stay for good.
REAP_SECONDS = 1
# Children of one user and one program that may be left behind like that at
# once. Past it no more are started until one of them has gone.
MAX_UNREAPED = 2
# What a child may print on either stream when its caller names no limit.
CHILD_OUTPUT_MAX = 8 * 1024 * 1024

# The children left behind, by (uid, program).
_UNREAPED = {}
_UNREAPED_LOCK = threading.Lock()


class ChildrenStuck(subprocess.SubprocessError):
    """Nothing runs: the child never got as far as its program, or earlier
    children like it never went away and no more are started."""


class OutputTooLarge(subprocess.SubprocessError):
    pass


def unreaped(key):
    """How many children under `key` were killed and are still there.
    Whoever's have ended by now are reaped on the way, so each is reaped
    soon after it can be and nothing ever waits for one."""
    with _UNREAPED_LOCK:
        for each in list(_UNREAPED):
            _UNREAPED[each] = [child for child in _UNREAPED[each] if child.poll() is None]
            if not _UNREAPED[each]:
                del _UNREAPED[each]
        return len(_UNREAPED.get(key, ()))


def check_unreaped(key):
    """Raises ChildrenStuck when `key` has MAX_UNREAPED children left."""
    if unreaped(key) >= MAX_UNREAPED:
        raise ChildrenStuck("earlier %s processes for uid %s never ended" % (key[1], key[0]))


def kill_child(proc, key, group=False):
    """Kills a child, with the whole process group when it leads one, and
    waits REAP_SECONDS for it to be gone.

    SIGKILL is no promise of that. A child that runs as another user is
    theirs to hold up: one they trace stays a zombie only they can release,
    and one reading a file off their own FUSE filesystem cannot die before
    that filesystem answers. A wait with no limit would hand them the
    thread doing the waiting, and the request loop every user shares with
    it. So past the limit the child is left to be reaped later (unreaped),
    and counted, so that retries never pile up."""
    if group:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
    try:
        proc.kill()
    except OSError:
        pass
    try:
        proc.wait(timeout=REAP_SECONDS)
    except subprocess.TimeoutExpired:
        with _UNREAPED_LOCK:
            _UNREAPED.setdefault(key, []).append(proc)


class LateStart(object):
    """A child whose start has not come back, kept where children that
    cannot be reaped are (unreaped): it is gone once the start has ended
    and so has whatever it started."""

    def __init__(self, child, thread):
        self.child = child
        self.thread = thread

    def poll(self):
        if self.thread.is_alive():
            return None
        if not self.child.pid:
            return -1
        try:
            self.child.kill()
        except OSError:
            pass
        return self.child.poll()


def start_child(argv, seconds, key, **options):
    """subprocess.Popen(argv, **options), or ChildrenStuck when the child has
    not reached its program in `seconds`.

    Popen itself waits, with no limit, until it has. A child started as
    another user already has their uid by then, so they can stop it on the
    way, or have the program, or the interpreter its first line names, load
    from a filesystem of their own that never answers. Such a start
    therefore runs on a thread. One that is late is killed, which ends it
    unless it cannot die yet, and then it is left behind like any child
    that cannot be reaped.

    It also gets a session of its own, whatever the caller asked for. A
    process may open the terminal of the session it is in, whatever its
    uid, and the setup command runs this helper in a terminal, so a child
    left in that session is one its user can take over to type into the
    shell of whoever ran the command, often root's.

    Descriptors in `pass_fds` are this call's from here on, and closed once
    the start is over. A caller that closed one while a late start was still
    on its way would have that child inherit whatever had been given the
    same number by then, which may be another user's."""
    passed = options.get("pass_fds", ())
    if options.get("user") is None:
        try:
            return subprocess.Popen(argv, **options)
        finally:
            for fd in passed:
                os.close(fd)
    options["start_new_session"] = True
    # Made before it is started, so its pid can be read while it is.
    child = subprocess.Popen.__new__(subprocess.Popen)
    child.pid = None
    failed = []

    def start():
        try:
            child.__init__(argv, **options)
        except BaseException as error:
            failed.append(error)
        finally:
            for fd in passed:
                os.close(fd)
    thread = threading.Thread(target=start, name="swarmbar-start")
    thread.daemon = True
    try:
        thread.start()
    except RuntimeError as error:
        for fd in passed:
            os.close(fd)
        raise ChildrenStuck("cannot start %s: %s" % (key[1], error))
    thread.join(max(seconds, 0))
    late = thread.is_alive()
    if late:
        if child.pid:
            try:
                os.kill(child.pid, signal.SIGKILL)
            except OSError:
                pass
        thread.join(REAP_SECONDS)
    if thread.is_alive():
        with _UNREAPED_LOCK:
            _UNREAPED.setdefault(key, []).append(LateStart(child, thread))
    elif failed:
        raise failed[0]
    elif late:
        close_pipes(child)
        kill_child(child, key)
    if late:
        raise ChildrenStuck("%s did not start" % key[1])
    return child


def close_pipes(proc):
    for stream in (proc.stdin, proc.stdout, proc.stderr):
        if stream is not None:
            stream.close()


def run_command(argv, timeout=5, input=None, **options):
    """The one place the helper starts a subprocess (ps, tmux, lsof, kimi
    doctor, visudo).

    Tests replace this so no unit test ever inspects a real process. It
    raises OSError or SubprocessError like subprocess.run, and callers decide
    whether a failure matters. `input` is bytes for the child's stdin (tmux
    load-buffer reads the paste text there); None gives it an empty one.
    Never this process's own: that is the Mac's request stream, config
    contents and replies included, and a tmux client hands its descriptors
    to its server, which may be any user's. A child holding it could read
    requests meant for the helper, and every byte it read would be lost.
    `options` go to subprocess as they are: env, cwd, and user, group and
    extra_groups to run as someone other than root, which always comes with
    start_new_session (start_child). With that, a timeout kills the child's
    whole process group, since a wrapper script that execs node can leave a
    grandchild running after its own pid is gone.

    A grandchild can also leave the group with setsid, as a daemonizing
    tool does, and killpg never reaches it. With start_new_session and an
    `env` given, every descendant inherits a marker of this call's own, and
    whatever still carries it once the call is over is killed, whether the
    call finished or timed out, unless `sweep` is false. Such a grandchild
    may also hold the output pipes open, so they are closed after a timeout
    rather than read out: the call returns either way, never waiting on a
    process it did not start.

    `output_limit` (bytes, CHILD_OUTPUT_MAX unless given) bounds each output
    stream, which may be someone else's to choose, as a tmux client's is its
    server's: past it the child is killed and OutputTooLarge raised.
    `line_limit` (bytes) cuts every line to that as it is read, for a
    listing whose lines are as long as other people make them, and
    `output_limit` then bounds what is kept.

    A child that was killed and still does not go is not waited for beyond
    REAP_SECONDS (kill_child), nor one that never reaches its program
    (start_child), and once MAX_UNREAPED of them are left, ChildrenStuck is
    raised instead of starting another. They are counted against the user
    the child runs as, or against `charge`, the uid whose process it was
    asked about, since that is who can hold it up.
    """
    limits = options.pop("output_limit", CHILD_OUTPUT_MAX), options.pop("line_limit", None)
    sweep = options.pop("sweep", True)
    charge = options.pop("charge", None)
    runs_as = options.get("user", os.geteuid())
    key = (runs_as if charge is None else charge, os.path.basename(argv[0]))
    check_unreaped(key)
    own_group = bool(options.get("start_new_session")) or options.get("user") is not None
    marker = None
    if own_group and sweep and options.get("env") is not None:
        marker = os.urandom(8).hex()
        options["env"] = dict(options["env"], **{RUN_MARKER: marker})
    began = time.monotonic()
    proc = start_child(argv, timeout, key,
                       stdin=subprocess.DEVNULL if input is None else subprocess.PIPE,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, **options)
    try:
        out, err = read_child(proc, argv, began, timeout, limits, input)
    except BaseException:
        kill_child(proc, key, group=own_group)
        raise
    finally:
        close_pipes(proc)
        if marker is not None:
            kill_marked(marker, runs_as)
    return subprocess.CompletedProcess(argv, proc.returncode, out, err)


def cut_lines(data, begun, limit):
    """(kept, begun): `data`, the next bytes of a stream, with every line in
    it cut to `limit` bytes, and how much of its last line has been kept so
    far. `begun` is that count for the line `data` carries on."""
    lines = data.split(b"\n")
    kept = [lines[0][:max(limit - begun, 0)]] + [line[:limit] for line in lines[1:]]
    return b"\n".join(kept), len(kept[-1]) + (begun if len(lines) == 1 else 0)


def read_child(proc, argv, began, timeout, limits, input):
    """(stdout, stderr) of a child that is not trusted with either: read as
    they come, never more kept of one than `limits` allows (run_command's
    output_limit and line_limit), and never past `timeout` seconds after
    `began`, by when it must also have ended. `input` is written to its
    stdin alongside, without blocking, so a child that prints instead of
    reading cannot hold the write up either."""
    limit, line_limit = limits
    buffers = {proc.stdout: bytearray(), proc.stderr: bytearray()}
    begun = dict.fromkeys(buffers, 0)
    pending = memoryview(input or b"")
    deadline = began + timeout
    # poll, not select: select fails outright on a descriptor past 1024.
    with selectors.PollSelector() as streams:
        for stream in buffers:
            streams.register(stream, selectors.EVENT_READ)
        if pending:
            os.set_blocking(proc.stdin.fileno(), False)
            streams.register(proc.stdin, selectors.EVENT_WRITE)
        elif input is not None:
            proc.stdin.close()
        while streams.get_map():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise subprocess.TimeoutExpired(argv, timeout)
            for ready, _ in streams.select(remaining):
                stream = ready.fileobj
                if stream is proc.stdin:
                    try:
                        pending = pending[os.write(stream.fileno(), pending[:64 * 1024]):]
                    except BlockingIOError:
                        pass
                    except BrokenPipeError:
                        # The child stopped reading; what it says decides.
                        pending = pending[:0]
                    if not pending:
                        streams.unregister(stream)
                        stream.close()
                    continue
                data = os.read(stream.fileno(), 64 * 1024)
                if not data:
                    streams.unregister(stream)
                    continue
                if line_limit is not None:
                    data, begun[stream] = cut_lines(data, begun[stream], line_limit)
                buffers[stream].extend(data)
                if len(buffers[stream]) > limit:
                    raise OutputTooLarge("more than %d bytes of output" % limit)
    proc.wait(timeout=max(deadline - time.monotonic(), 0.01))
    return bytes(buffers[proc.stdout]), bytes(buffers[proc.stderr])


# The environment variable run_command marks a call's descendants with.
RUN_MARKER = "SWARMBAR_RUN"


# How long looking for a call's leftovers may take, and what is read of one
# process's environment.
SWEEP_SECONDS = 5
ENVIRON_MAX = 1024 * 1024


def kill_marked(marker, uid):
    """SIGKILLs every process of `uid`, the user a run_command call ran as,
    whose environment carries that call's marker. The marker is random per
    call, so only its descendants can carry it. Linux reads it from /proc.
    On Darwin ps -E is asked, which shows it only where the system lets it,
    so there this is a best effort. Only that user's processes are looked
    at, and whatever they do to the look costs only its time."""
    needle = ("%s=%s" % (RUN_MARKER, marker)).encode("ascii")
    pids = []
    if platform.system() != "Darwin":
        pids = look_for((uid, "environment"), lambda: marked_in_proc(needle, uid), SWEEP_SECONDS) or []
    else:
        try:
            listing = run_command(["ps", "-x", "-E", "-ww", "-o", "pid=,command=", "-u", str(uid)],
                                  timeout=SWEEP_SECONDS, charge=uid).stdout
        except (OSError, subprocess.SubprocessError):
            listing = b""
        for line in listing.split(b"\n"):
            fields = line.split()
            if fields and fields[0].isdigit() and needle in fields[1:]:
                pids.append(int(fields[0]))
    for pid in pids:
        if pid == os.getpid():
            continue
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass


def marked_in_proc(needle, uid):
    """The pids of `uid`'s processes whose environment holds `needle`. One
    that made itself undumpable belongs to root in /proc, so root's are
    looked at as well."""
    found = []
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            if os.stat("/proc/" + entry).st_uid in (uid, 0) \
                    and needle in proc_bytes(int(entry), "environ", ENVIRON_MAX).split(b"\0"):
                found.append(int(entry))
        except OSError:
            continue
    return found


# Looks still running past their time, by (uid of the processes looked at,
# what was read).
_LATE = {}
_LATE_LOCK = threading.Lock()


def late_looks(key):
    """How many looks under `key` ran out of time and are still running."""
    with _LATE_LOCK:
        for each in list(_LATE):
            _LATE[each] = [thread for thread in _LATE[each] if thread.is_alive()]
            if not _LATE[each]:
                del _LATE[each]
        return len(_LATE.get(key, ()))


def look_for(key, work, seconds):
    """work(), a read through /proc of the processes of one user, or None
    when it raised, did not finish in `seconds`, or could not be begun.

    A process's arguments and environment are read out of its own memory,
    which its user can arrange not to have at hand, and unlike a child a
    read in this process cannot be killed. So it runs on a thread, and
    while one that ran out of time is stuck no other is started under its
    `key`, that user and what is read: those are processes that could not
    be looked at, and nobody else waits. Only a late one counts. Hooks are
    decided side by side, and beside a snapshot, so another that is merely
    under way must not stand for one that is stuck."""
    result = []

    def run():
        try:
            result.append(work())
        except Exception:
            pass
    if late_looks(key):
        return None
    thread = threading.Thread(target=run, name="swarmbar-look")
    thread.daemon = True
    try:
        thread.start()
    except RuntimeError:
        return None
    thread.join(max(seconds, 0))
    if thread.is_alive():
        with _LATE_LOCK:
            _LATE.setdefault(key, []).append(thread)
    return result[0] if result else None


def proc_bytes(pid, name, limit):
    """The first `limit` bytes of /proc/<pid>/<name>. Linux only."""
    fd = os.open("/proc/%d/%s" % (pid, name), os.O_RDONLY)
    try:
        return os.read(fd, limit)
    finally:
        os.close(fd)


def proc_link(pid, name):
    """Where the link /proc/<pid>/<name> leads, as text. Linux only."""
    return os.readlink("/proc/%d/%s" % (pid, name))


def proc_names(pid, name, limit):
    """bounded_names of the directory /proc/<pid>/<name>. Linux only."""
    return bounded_names("/proc/%d/%s" % (pid, name), limit)


# What reading a process in /proc says when it has ended, or when this user
# is not shown it (hidepid): there is no such process to be seen.
NOT_THERE = (errno.ENOENT, errno.ESRCH, errno.EACCES, errno.EPERM)


def process_cwd(pid, timeout=5, uid=None):
    """Portable enough for both fleets. /proc is Linux only. `uid` is the
    process's own user, whom an lsof that never ends is counted against."""
    if platform.system() != "Darwin":
        try:
            return os.readlink("/proc/%d/cwd" % pid)
        except OSError:
            return ""
    try:
        out = run_command(
            ["lsof", "-a", "-p", str(pid), "-d", "cwd", "-Fn"], timeout=timeout,
            output_limit=LSOF_OUTPUT_MAX, charge=uid,
        ).stdout.decode("utf-8", "replace")
    except (OSError, subprocess.SubprocessError):
        return ""
    # As parse_ps: a line ends at a newline and nowhere else.
    for line in out.split("\n"):
        if line.startswith("n"):
            return line[1:]
    return ""


AGENT_COMMANDS = ("claude", "codex", "kimi", "kimi-code", "opencode", "grok", "agy",
                  "bearcode")
# The Kimi family, whose processes are told apart only by working directory.
# A session of theirs is answered only into the process its own hook came
# from, so their processes carry a start time (process_start) and their
# PermissionRequest names that process (peer_agent).
KIMI_AGENTS = ("kimi", "kimi-code", "bearcode")
# Claude and Grok name their process by pid in a record of their own
# (sessions/<pid>.json, active_sessions.json), which outlives it. The Mac
# holds such a pid to having started no later than its record, so their
# processes carry an absolute start time (process_started_at).
RECORDED_PID_AGENTS = ("claude", "grok")
# BearCode runs as a bare node process, so its comm says nothing. Its command
# line is the only thing that identifies it.
BEARCODE_ARGS = "bearcode-cli/apps/kimi-code/dist/main.mjs"
ANCESTRY_LIMIT = 32
SCREEN_LINES = 60


def user_for(uid, printed):
    """The account name for a uid, or the name ps printed when that fails.

    procps cuts a long user name to fit its column (`longuser+`, or the
    bare uid), and the Mac matches each process to a home by the full
    owner name, so a truncated one would quietly drop every session that
    user runs. The uid is never truncated.
    """
    try:
        import pwd
        return pwd.getpwuid(uid).pw_name
    except (ImportError, KeyError, OverflowError):
        return printed


def parse_ps(text):
    """Rows of `ps -o pid=,ppid=,uid=,user=,tty=,comm=,args=`, args kept whole.

    The first six fields never contain whitespace except that comm might
    (a Linux kernel thread name, say), so this splits on the first six runs
    and treats everything after as args. A comm with a space therefore bleeds
    its tail into args; no agent's comm has one. comm may be a full path on
    Darwin, so only its basename is kept, and what was printed as "raw". A
    tty of ? or ?? means none. The user comes from the uid, and the printed
    name is only the fallback. The uid is kept for matching a process to a
    tmux server's owner and is never shipped.

    Rows end at a newline and nowhere else. str.splitlines also breaks at
    characters ps prints as they are (U+2028 is one), and a process's user
    chooses its arguments, so it let anyone write rows of their own.
    """
    rows = []
    for line in text.split("\n"):
        parts = line.split(None, 6)
        if len(parts) < 6:
            continue
        try:
            pid, ppid, uid = int(parts[0]), int(parts[1]), int(parts[2])
        except ValueError:
            continue
        rows.append({
            "pid": pid, "ppid": ppid, "uid": uid, "user": user_for(uid, parts[3]),
            "tty": terminal_name(parts[4]), "raw": parts[5],
            "comm": parts[5].split("/")[-1],
            "args": parts[6].strip() if len(parts) > 6 else "",
        })
    return rows


def terminal_name(printed):
    return "" if printed in ("?", "??", "-") else printed


# The process table is asked for without anybody's arguments. ps prints
# every process's, up to 128 KB each on Linux and 1 MB on Darwin, their users
# choose how long they are, and children share their parent's, so a few
# thousand idle processes of any local account made every listing cost this
# process gigabytes. Its rows are short and it is read under limits: a row
# is cut to TABLE_LINE_MAX, a user is listed up to MAX_ROWS_PER_USER and all
# of them to MAX_ROWS, the largest left out first.
TABLE_SECONDS = 10
TABLE_LINE_MAX = 512
TABLE_BYTES_MAX = 64 * 1024 * 1024
MAX_ROWS_PER_USER = 16384
MAX_ROWS = 131072

# How ps is asked for a process's name on Linux, last, where a space in it
# cannot shift another column, and how many characters of it that shows.
# Never as comm. For that, ucomm, args and cmd alike, procps 4 reads the
# arguments and the environment of every process on the host, up to 128 KB of
# each, and holds them all before it picks out a terminal's processes or
# prints a line: a few thousand idle ones of any account cost root's ps
# gigabytes for every listing and every key press. fname is the start of the
# same name, from what ps reads of a process whatever it is asked (as are the
# other columns asked for here: looked up in procps 3.3.17, 4.0.2, 4.0.4,
# 4.0.5 and what followed). It does not mark a process that has ended, as comm
# does in most of those, so wherever it is asked for the state is as well.
# Darwin's ps reads arguments only to print them.
LINUX_NAME = ",fname="
LINUX_NAME_SHOWN = 8

# One process: its place in the listing, and what the table says of it.
# `comm` is Linux's; Darwin's table has none (process_table).
Listed = collections.namedtuple("Listed", "at pid ppid uid tty comm")


class TableUnread(Exception):
    """The process table could not be read, with the reason."""


class ProcessTable(object):
    """`rows`: {uid: [Listed]}, by the real uid, the user who started them.
    `names`: {uid: user name as ps printed it, which may be cut}. `crowded`:
    the uids with more processes than are listed, none of whose are in
    `rows`."""

    def __init__(self):
        self.rows = {}
        self.names = {}
        self.crowded = set()

    def leave_out(self, uid):
        self.crowded.add(uid)
        return len(self.rows.pop(uid))


def whole_name(pid, shown):
    """The name of a process on Linux, whose ps showed `shown` of it
    (LINUX_NAME). It is read from /proc only where ps may have cut it and
    what it showed begins a name looked for, so thousands of processes cost
    a read for each of the few called like an agent. "" for one that has
    ended. Raises OSError when it could not be looked at."""
    if len(shown) < LINUX_NAME_SHOWN \
            or not any(name.startswith(shown) for name in AGENT_COMMANDS + (HELPER_COMM,)):
        return shown
    try:
        name = proc_bytes(pid, "comm", 64)
    except OSError as error:
        if error.errno in NOT_THERE:
            return ""
        raise
    return name.decode("utf-8", "replace").strip().split("/")[-1]


def process_table():
    """Every process on the host, from one ps that asks for no arguments,
    nor for anything else its user may write that ps prints as it is.
    Raises TableUnread.

    Linux's name is short and printed with its control characters replaced
    (LINUX_NAME). On Darwin comm is argv[0], as long as its process makes
    it, and ucomm the name of the file that runs, printed with any line
    break in it: a program named for the purpose got a second row, which
    could give anybody's process another parent or user. So no name is asked
    for there. Agents are told by their arguments (agent_rows), and what
    else needs a name asks for it apart from all this (pids_named).

    A process that has ended keeps its name until its parent takes note,
    which some never do. On Linux that alone made an agent of it: a session
    long over read as live, and its open files, by then only root's to look
    at, as ones that could not be read. So there the state is asked for as
    well, and one that has ended is left out. Darwin's ps has <defunct>
    where its arguments were."""
    columns = "pid=,ppid=,uid=,ruid=,user=,tty="
    if platform.system() != "Darwin":
        columns += ",stat=" + LINUX_NAME
    try:
        # -axo is portable; GNU long flags are not, nor is its user:64= width.
        done = run_command(["ps", "-axo", columns], timeout=TABLE_SECONDS,
                           line_limit=TABLE_LINE_MAX, output_limit=TABLE_BYTES_MAX)
    except (OSError, subprocess.SubprocessError) as error:
        raise TableUnread("ps failed: %s" % error)
    if done.returncode != 0:
        raise TableUnread("ps exited %d: %s" % (
            done.returncode, done.stderr[:WORDS_MAX].decode("utf-8", "replace").strip()))
    table, total = ProcessTable(), 0
    for at, line in enumerate(done.stdout.split(b"\n")):
        parts = line.decode("utf-8", "replace").split(None, 7)
        if len(parts) < 6:
            continue
        try:
            pid, ppid, uid, ruid = [int(part) for part in parts[:4]]
        except ValueError:
            continue
        table.names.setdefault(uid, parts[4])
        # Linux's two. A name may be empty.
        state, name = (parts[6:] + ["", ""])[:2]
        if ruid in table.crowded or state[:1] in ("Z", "X"):
            continue
        try:
            name = whole_name(pid, name.strip().split("/")[-1])
        except OSError as error:
            raise TableUnread("cannot read the name of process %d: %s" % (pid, error.strerror))
        mine = table.rows.setdefault(ruid, [])
        mine.append(Listed(at, pid, ppid, uid, terminal_name(parts[5]), name))
        total += 1
        if len(mine) > MAX_ROWS_PER_USER:
            total -= table.leave_out(ruid)
        elif total > MAX_ROWS:
            total -= table.leave_out(max(table.rows, key=lambda each: len(table.rows[each])))
    if not table.names and done.stdout.strip():
        # A real ps always lists at least itself. Output nothing parses is a
        # failure, not "no agents".
        raise TableUnread("ps output could not be parsed")
    return table


def pids_named(table, wanted, seconds):
    """The pids whose program goes by a name `wanted` says yes to, by
    `table` or, on Darwin, by a listing of its own, given `seconds`. None
    when that could not be read.

    Darwin's names are their users' to choose, line breaks and all (see
    process_table), so one may claim a name for any pid. What is found is
    therefore only where to look, or how many there seem to be, and a pid
    is left out only when no row gives it a wanted name."""
    if platform.system() != "Darwin":
        return set(each.pid for listed in table.rows.values() for each in listed if wanted(each.comm))
    try:
        done = run_command(["ps", "-axo", "pid=,ucomm="], timeout=max(seconds, 0.01),
                           line_limit=TABLE_LINE_MAX, output_limit=TABLE_BYTES_MAX)
    except (OSError, subprocess.SubprocessError):
        return None
    if done.returncode != 0:
        return None
    rows = [line.split(None, 1) for line in done.stdout.decode("utf-8", "replace").split("\n")]
    return set(int(row[0]) for row in rows
               if len(row) == 2 and row[0].isdigit() and wanted(row[1].strip()))


# What is read of one process's arguments: its program's path and, for
# BearCode, its script's, with room for the options before it. No agent is
# named by anything further on.
ARGS_MAX = 4096
# Processes whose arguments are read at a time, so what is held of them is
# never more than this many. Not fewer: on Darwin each ps looks through
# every process on the host, however few it is asked about.
ARGS_BATCH = 256
# What reading them may take, at a time, for one user and for all. ps is
# not what is slow on Darwin: the arguments are, and those are their user's.
ARGS_CALL_SECONDS = 2
ARGS_SECONDS_PER_USER = 3
ARGS_BUDGET_SECONDS = 6


def arguments(uid, pids, seconds):
    """{pid: arguments} for these processes of `uid`, joined by spaces as ps
    prints them and cut to ARGS_MAX bytes. One that has ended is left out,
    and None is all of them when they could not be read in `seconds`."""
    if seconds <= 0:
        return None
    if platform.system() != "Darwin":
        return look_for((uid, "arguments"), lambda: dict((pid, proc_arguments(pid)) for pid in pids),
                        seconds)
    try:
        done = run_command(["ps", "-ww", "-o", "pid=,args=", "-p", ",".join(str(pid) for pid in pids)],
                           timeout=seconds, line_limit=ARGS_MAX, charge=uid)
    except (OSError, subprocess.SubprocessError):
        return None
    # ps exits 1, and says nothing, when none of them is left.
    if done.returncode != 0 and (done.stdout or done.stderr):
        return None
    found = {}
    for line in done.stdout.split(b"\n"):
        parts = line.decode("utf-8", "replace").split(None, 1)
        if parts and parts[0].isdigit():
            found[int(parts[0])] = parts[1].strip() if len(parts) > 1 else ""
    return found


def proc_arguments(pid):
    """arguments() for one process, from /proc; "" when it has none. It may
    never come back, so it is only ever called through look_for."""
    try:
        data = proc_bytes(pid, "cmdline", ARGS_MAX)
    except OSError as error:
        if error.errno in NOT_THERE:
            return ""
        raise
    return data.rstrip(b"\0").replace(b"\0", b" ").decode("utf-8", "replace").strip()


def agent_rows(uid, user_name, batch, seconds):
    """([(place, row)], left out): the agents among `batch`, some of one
    user's own processes, and how many more are named like one but were
    started by another user (real_uids). None when their arguments could not
    be read in `seconds`. `user_name` is asked only once there is one: an
    account may have processes under thousands of uids, and looking up a
    name may be a round trip to another host."""
    args = arguments(uid, [each.pid for each in batch], seconds)
    if args is None:
        return None
    named = []
    for each in batch:
        row = {"pid": each.pid, "ppid": each.ppid, "uid": uid, "tty": each.tty,
               "comm": each.comm, "args": args.get(each.pid, "")}
        name = agent_name(row)
        if name:
            row.update(comm=name, user=user_name(uid))
            named.append((each.at, row))
    started_by = real_uids([row["pid"] for _, row in named])
    mine = [(at, row) for at, row in named if started_by.get(row["pid"], uid) == uid]
    return mine, len(named) - len(mine)


def find_agents(listed, user_name, seconds, first=()):
    """({uid: [(place, row)]}, left out) for `listed`, {uid: [Listed]}: the
    agents among each user's own processes, None for a user whose arguments
    could not be read in time (`seconds` for everybody), and agent_rows'
    count of the rest.

    Every process is asked, since an agent may run under any program's name:
    one that renamed itself, one started by a path, BearCode as a bare node.
    On Linux that is one read of up to ARGS_MAX for each, in this process:
    ps could only do it for everybody's, and all of them (LINUX_NAME).
    Only an agent's arguments are kept, and no more agents of a user than
    one past their share, which is enough to say they are over it.

    A batch at a time, and always the user who has taken the least time so
    far (those in `first` before anybody else, and then whoever has fewer
    processes). Arguments that are slow to read so spend their own user's
    time, and everybody quicker is done before it adds up."""
    found, borrowed = {}, 0
    deadline = time.monotonic() + seconds
    waiting = [(uid not in first, 0.0, len(mine), uid) for uid, mine in listed.items()]
    heapq.heapify(waiting)
    read = dict.fromkeys(listed, 0)
    while waiting:
        later, spent, size, uid = heapq.heappop(waiting)
        agents = found.setdefault(uid, [])
        batch = listed[uid][read[uid]:read[uid] + ARGS_BATCH]
        if not batch or len(agents) > MAX_AGENT_PROCESSES_PER_USER:
            continue
        began = time.monotonic()
        rows = agent_rows(uid, user_name, batch,
                          min(ARGS_CALL_SECONDS, ARGS_SECONDS_PER_USER - spent, deadline - began))
        if rows is None:
            found[uid] = None
            continue
        agents += rows[0]
        borrowed += rows[1]
        read[uid] += ARGS_BATCH
        heapq.heappush(waiting, (later, spent + time.monotonic() - began, size, uid))
    return found, borrowed


def agent_name(row):
    """The agent a ps row is, or None.

    On Darwin `comm` is a full path, cut to 16 characters (/Users/u/.local/)
    unless it is the last column, so its basename can be garbage and an agent
    started by absolute path would silently vanish. When comm's basename is
    not an agent, argv[0] (the first token of args) is tried instead.
    BearCode is a bare node process and is recognised by its script path.
    """
    if row["comm"] in AGENT_COMMANDS:
        return row["comm"]
    if BEARCODE_ARGS in row["args"]:
        return "bearcode"
    tokens = row["args"].split(None, 1)
    if tokens:
        name = tokens[0].split("/")[-1]
        if name in AGENT_COMMANDS:
            return name
    return None


def bounded_names(directory, limit):
    """(names, whole): up to `limit` names in `directory`, sorted, and
    whether that was all of them. Raises OSError as listdir does."""
    names = []
    with os.scandir(directory) as entries:
        for entry in entries:
            if len(names) >= limit:
                return sorted(names), False
            names.append(entry.name)
    return sorted(names), True


# Anyone may fill /tmp with names, and their own tmux-* directory, and
# both were listed and sorted in full on every snapshot. A user's
# directory is found by its name (tmux names it for the uid that runs the
# server), and only TMUX_DIRECTORY_ENTRIES of its names are read, its
# "default" always. /tmp itself is listed only when no users are named,
# and then only up to TMP_LISTING_MAX names.
TMUX_DIRECTORY_ENTRIES = 64
TMP_LISTING_MAX = 65536


def tmux_socket(path, uids=None):
    """[(path, owner uid)] for the one socket at `path` when tmux_sockets
    would report it, else []: a tmux-* directory directly under /tmp or
    TMUX_TMPDIR, it and the socket real and owned by one uid, in `uids`
    when given. Nothing is listed."""
    directory, name = os.path.split(path)
    parent, entry = os.path.split(directory)
    roots = ["/tmp"] + ([os.environ["TMUX_TMPDIR"]] if os.environ.get("TMUX_TMPDIR") else [])
    if not name or not entry.startswith("tmux-") \
            or os.path.realpath(parent) not in [os.path.realpath(root) for root in roots]:
        return []
    try:
        dir_info = os.lstat(directory)
        info = os.lstat(path)
    except OSError:
        return []
    if not stat_module.S_ISDIR(dir_info.st_mode) or not stat_module.S_ISSOCK(info.st_mode) \
            or info.st_uid != dir_info.st_uid or (uids is not None and info.st_uid not in uids):
        return []
    return [(path, info.st_uid)]


def tmux_sockets(uids=None, skipped=None):
    """[(path, owner uid)] for every tmux server socket in a tmux-* directory
    under /tmp or TMUX_TMPDIR.

    The owner is read without following links, and a socket counts only
    when it and its tmux-* directory are real (no links) and owned by the
    same uid, as tmux itself lays them out. Which uid owns a socket decides
    who a client of it runs as and which processes its panes may claim, so
    a socket another user planted in someone else's directory, or a link to
    one, is left out rather than trusted.

    `uids`, when given, looks up only tmux-<uid> for each, owned by that
    uid. A directory holding more names than were read is appended to
    `skipped`, so its other servers read as not looked at."""
    roots = ["/tmp"]
    custom = os.environ.get("TMUX_TMPDIR")
    if custom:
        roots.append(custom)
    found = []
    seen = set()
    for root in roots:
        if uids is not None:
            directories = [("tmux-%d" % uid, uid) for uid in sorted(uids)]
        else:
            try:
                names, _ = bounded_names(root, TMP_LISTING_MAX)
            except OSError:
                continue
            directories = [(name, None) for name in names if name.startswith("tmux-")]
        for name, expected in directories:
            directory = os.path.join(root, name)
            try:
                dir_info = os.lstat(directory)
                if not stat_module.S_ISDIR(dir_info.st_mode):
                    continue
                if expected is not None and dir_info.st_uid != expected:
                    continue
                entries, whole = bounded_names(directory, TMUX_DIRECTORY_ENTRIES)
            except OSError:
                continue
            if not whole:
                if skipped is not None:
                    skipped.append(directory)
                if "default" not in entries:
                    entries.insert(0, "default")
            for entry in entries:
                path = os.path.join(directory, entry)
                if path in seen:
                    continue
                try:
                    info = os.lstat(path)
                except OSError:
                    continue
                if not stat_module.S_ISSOCK(info.st_mode) or info.st_uid != dir_info.st_uid:
                    continue
                seen.add(path)
                found.append((path, info.st_uid))
    return found


def tmux_identity(uid):
    """subprocess options that run a tmux client as the owner of the server
    it connects to, or None when this process must not connect at all.

    A tmux client does what its server tells it, up to running a program
    and opening files the server names, so a client never has more
    privilege than the server's owner. Root runs it as that owner (uid, gid
    and the owner's groups, all three) unless the owner is root. Anyone
    else connects only to their own servers. {} means run as this
    process."""
    euid = os.geteuid()
    if uid == euid:
        return {}
    if euid != 0:
        return None
    try:
        import pwd
        entry = pwd.getpwuid(uid)
    except (ImportError, KeyError, OverflowError):
        return None
    return {"user": uid, "group": entry.pw_gid,
            "extra_groups": supplementary_groups(entry.pw_name, entry.pw_gid), "cwd": "/"}


# Where a root helper looks for tmux. The pinned root PATH holds only
# directories nobody but root can change, and Homebrew's are not among
# them (/opt/homebrew/bin belongs to the admin user who installed it), so a
# macOS host would find no tmux at all. Each candidate here is vetted
# against the uid the client will run as instead (tmux_program), so the
# root-only directories come first and serve every server.
TMUX_DIRECTORIES = ("/usr/bin", "/bin", "/usr/local/bin", "/opt/homebrew/bin",
                    "/home/linuxbrew/.linuxbrew/bin")


def path_trusted_for(path, uid):
    """Whether only root or `uid` can have changed a file: it and every
    directory above it belong to one of the two and nobody else can write
    them (only_owner_can_write). For uid 0 this is root_only_path."""
    current = path
    while True:
        try:
            info = os.lstat(current)
        except OSError:
            return False
        if info.st_uid not in (0, uid) or not only_owner_can_write(info):
            return False
        parent = os.path.dirname(current)
        if parent == current:
            return True
        current = parent


# Links followed while resolving one candidate, as the kernel bounds it.
LINK_HOPS_MAX = 40


def trusted_target(path, uid):
    """The real path `path` leads to, resolved a component at a time, when
    every link followed on the way sits in a directory only root or `uid`
    can change (path_trusted_for), else None. Whoever can change a link
    chooses where it leads, so vetting only the file it ends at would let
    them pick any trusted file, a root-owned program that is not tmux
    among them."""
    current = "/"
    pending = [part for part in path.split("/") if part]
    hops = LINK_HOPS_MAX
    while pending:
        name = pending.pop(0)
        if name == ".":
            continue
        if name == "..":
            current = os.path.dirname(current)
            continue
        candidate = os.path.join(current, name)
        try:
            info = os.lstat(candidate)
            if not stat_module.S_ISLNK(info.st_mode):
                current = candidate
                continue
            hops -= 1
            if hops < 0 or not path_trusted_for(current, uid):
                return None
            target = os.readlink(candidate)
        except OSError:
            return None
        if target.startswith("/"):
            current = "/"
        pending = [part for part in target.split("/") if part] + pending
    return current


def tmux_program(uid, directories=TMUX_DIRECTORIES):
    """The tmux to run a client with, as `uid`, the owner of the server it
    connects to (tmux_identity).

    Not root: "tmux", found on this process's own PATH, which is the login
    user's and theirs to choose, as it always was. Root: an absolute path,
    never a PATH lookup, to a tmux that nobody but root and `uid` can have
    changed, resolved through links so the file that runs is the file that
    was vetted, and reached only through links that nobody else can change
    either (trusted_target). The client runs as `uid`, so a tmux that `uid`
    owns grants nothing `uid` did not already have, while one anybody else
    could replace would run as `uid` on their behalf. For root's own servers that
    leaves root-only builds, exactly what the pinned PATH allows. None when
    no candidate qualifies, and that server is not contacted."""
    if os.geteuid() != 0:
        return "tmux"
    for directory in directories:
        real = trusted_target(os.path.join(directory, "tmux"), uid)
        if real is None:
            continue
        try:
            info = os.stat(real)
        except OSError:
            continue
        if not stat_module.S_ISREG(info.st_mode) or not info.st_mode & 0o111:
            continue
        if path_trusted_for(real, uid):
            return real
    return None


# What a tmux client the root helper starts keeps of this process's
# environment.
TMUX_CLIENT_ENV = ("PATH", "LANG", "LC_ALL", "LC_CTYPE")


def tmux_command(socket_path, uid, args, input=None, timeout=5):
    """One tmux client call against the server at `socket_path`, owned by
    `uid`, run as that owner. None when it must not run or could not."""
    ids = tmux_identity(uid)
    if ids is None:
        return None
    program = tmux_program(uid)
    if program is None:
        return None
    argv = [program, "-S", socket_path] + args
    options = dict(ids)
    if ids or os.geteuid() == 0:
        # A client root starts needs nothing of root's environment but where
        # programs live and the locale, whoever owns the server. Under sudo
        # the rest, and the working directory, are the caller's. Without
        # the locale tmux takes the client for a non-UTF-8 terminal and
        # capture-pane turns the selector's symbols into underscores.
        options["env"] = dict((name, os.environ[name]) for name in TMUX_CLIENT_ENV
                              if name in os.environ)
        options.setdefault("cwd", "/")
    if input is not None:
        options["input"] = input
    # What comes back is the server's to choose, and any user can run one
    # that streams without end, load-buffer's paste or not.
    options["output_limit"] = TMUX_OUTPUT_MAX
    # Its server may have the client run a program, so it never shares this
    # process's session, or the terminal that session may have. What it runs
    # is the server's own user's and not hunted for (sweep): that would read
    # every process of theirs on every call.
    options.update(start_new_session=True, sweep=False)
    try:
        return run_command(argv, timeout=timeout, **options)
    except (OSError, subprocess.SubprocessError):
        return None


# What tmux_panes may spend. A healthy server lists its panes in
# milliseconds, but any user can make sockets under /tmp/tmux-* that accept
# and never answer, as many as they like, and the request loop waits on
# every call. So each call gets TMUX_LIST_SECONDS, each user at most
# TMUX_SOCKETS_PER_USER servers, and all of them together
# TMUX_PANES_BUDGET_SECONDS. A tmux client's output is capped at
# TMUX_OUTPUT_MAX, far above any real capture or pane list.
TMUX_LIST_SECONDS = 2
TMUX_SOCKETS_PER_USER = 8
TMUX_PANES_BUDGET_SECONDS = 8
TMUX_OUTPUT_MAX = 1024 * 1024
# Whether a pane is in copy mode, or another of tmux's: 1, or 0 for none.
# Somebody who scrolls up in one puts it there.
PANE_IN_MODE = "#{?pane_in_mode,1,0}"
# The most digits a pid a server claims may have. int() is quadratic on a
# python without the digit limit (bounded_int), and the field is the
# server's to choose, so anything longer is skipped unconverted.
PID_DIGITS_MAX = 10


def tmux_panes(uids=None, only=None, skipped=None, seconds=TMUX_PANES_BUDGET_SECONDS):
    """(pane pid, server owner uid) -> {"socket", "id"} across every server
    this process may contact.

    A server's claim that a pid sits in one of its panes is only its word,
    so each claim is filed under the uid that owns the server and only
    ever matched to a process of that same uid (pane_for). One user's
    server naming another user's agent therefore never routes that agent's
    keys or replies to itself.

    tmux missing, a dead socket and a server this process may not contact
    all just contribute nothing. Panes being null is a normal state, never
    processes_failed.

    `uids`, when given, limits it to servers of those users, the only ones
    pane_for could match, and `only` to the one server at that socket, whose
    panes then carry the "tty" they are as well, as "typed" how many panes
    what is typed there goes to (every one of the window while its
    synchronize-panes is on), and as "mode" whether tmux takes it itself.
    Servers are taken a round at a time, each user's first (its "default"
    first) before anyone's second, within the budgets above and `seconds`
    in all, so one user's silent sockets cannot use up the time before
    another user's server is reached. A server not contacted is appended to
    `skipped`, so it reads as not looked at rather than as having no panes.
    """
    wanted = os.path.realpath(only) if only is not None else None
    by_uid = collections.OrderedDict()
    # The one server asked about is examined where it is, not found by
    # listing.
    sockets = tmux_socket(only, uids) if only is not None else tmux_sockets(uids, skipped)
    for socket_path, uid in sockets:
        if uids is not None and uid not in uids:
            continue
        if wanted is not None and os.path.realpath(socket_path) != wanted:
            continue
        by_uid.setdefault(uid, []).append(socket_path)
    for paths in by_uid.values():
        paths.sort(key=lambda path: (os.path.basename(path) != "default", path))
    asked = ["#{pane_id}", "#{pane_pid}"]
    if only is not None:
        asked += ["#{pane_tty}", "#{?pane_synchronized,#{window_panes},1}", PANE_IN_MODE]
    panes = {}
    deadline = time.monotonic() + seconds
    rounds = max([len(paths) for paths in by_uid.values()] or [0])
    for index in range(rounds):
        for uid, paths in by_uid.items():
            if index >= len(paths):
                continue
            socket_path = paths[index]
            remaining = deadline - time.monotonic()
            if index >= TMUX_SOCKETS_PER_USER or remaining <= 0:
                if skipped is not None:
                    skipped.append(socket_path)
                continue
            done = tmux_command(socket_path, uid,
                                ["list-panes", "-a", "-F", " ".join(asked)],
                                timeout=min(TMUX_LIST_SECONDS, remaining))
            if done is None or done.returncode != 0:
                continue
            for line in done.stdout.decode("utf-8", "replace").splitlines():
                fields = line.split()
                if len(fields) != len(asked) or len(fields[1]) > PID_DIGITS_MAX:
                    continue
                try:
                    key = (int(fields[1]), uid)
                except ValueError:
                    continue
                pane = {"socket": socket_path, "id": fields[0]}
                if only is not None:
                    pane.update(tty=fields[2], typed=fields[3], mode=fields[4])
                # The first server to claim a pid keeps it.
                panes.setdefault(key, pane)
    return panes


def pane_leader(pid, parents, panes, uid):
    """The process some pane of `panes` was started with, `pid` itself or
    the nearest one above it, or None. Only panes of a server owned by the
    agent's own uid count.

    Bounded so a ppid cycle (or a pathological chain) terminates.
    """
    current = pid
    for _ in range(ANCESTRY_LIMIT):
        if (current, uid) in panes:
            return current
        current = parents.get(current)
        if current is None:
            return None
    return None


def pane_for(pid, parents, panes, uid):
    """The pane an agent lives in, found by walking up its parents."""
    return panes.get((pane_leader(pid, parents, panes, uid), uid))


def agent_above(pid, agents, parents):
    """The pid of the nearest agent that started this one, directly or
    through other processes, or None. `agents` is {pid: row} of every agent
    listed. The Mac offers no keys to two agents that share a pane, and tells
    by this that a launcher and its agent, or an agent and its worker, are
    one (is_no_rival): what stands between them is no agent, and has no
    record."""
    for _ in range(ANCESTRY_LIMIT):
        pid = parents.get(pid)
        if pid is None or pid in agents:
            return pid
    return None


def keys_could_reach(row, agents, parents, terminal):
    """Whether what is typed at `terminal`, its pane's, could be for this
    agent. False where a press is refused whenever it comes
    (target_still_there), as far as the table tells: the agent is a server,
    or is on another terminal or none. A DIRECTORY_AGENTS one may stand for
    another of its name above it (stands_for), so any of those will do.
    `agents` is {pid: row} of every agent. "" for `terminal` is one that is
    not known.

    A row whose process names a pane is offered Approve, Deny and Reply, and
    a refused Approve shows nothing. So one that could never take a key says
    from the start that it is answered in its terminal."""
    pid = row["pid"]
    for _ in range(ANCESTRY_LIMIT):
        each = agents.get(pid)
        if each is not None and (each["comm"], each["uid"]) == (row["comm"], row["uid"]) \
                and each["tty"] and terminal in ("", each["tty"]) and not is_server(each):
            return True
        if row["comm"] not in DIRECTORY_AGENTS or pid not in parents:
            return False
        pid = parents[pid]
    return False


PROC_FD = "/proc/%d/fd"


def proc_fd_links(pid, limit=None):
    """Link targets of a pid's fds, or None when the directory is unreadable.

    With `limit`, at most limit + 1 descriptors are read, one entry each (""
    for one whose link could not be read), so a list longer than `limit`
    says the process holds more than that and was not read in full."""
    links = []
    base = PROC_FD % pid
    try:
        with os.scandir(base) as names:
            for entry in names:
                if limit is not None and len(links) > limit:
                    break
                try:
                    links.append(os.readlink(os.path.join(base, entry.name)))
                except OSError:
                    if limit is not None:
                        links.append("")
    except OSError:
        return None
    return links


def held_files(comm, pid, limit=None, timeout=5, uid=None):
    """(paths, status, read) for files a codex or agy process holds open:
    status "read", "failed" when the read itself failed, so a failure never
    reads as "holds nothing", or "over" when the process holds more than
    `limit` descriptors; `read` is how many descriptors were read. `uid` is
    as for process_cwd.
    """
    if comm == "codex":
        def wanted(path):
            return path.endswith(".jsonl") and "/.codex/sessions/" in path
    elif comm == "agy":
        def wanted(path):
            return path.endswith(".lock") and "/presence/" in path
    else:
        return [], "read", 0
    if platform.system() == "Darwin":
        try:
            out = run_command(["lsof", "-n", "-P", "-a", "-p", str(pid), "-Fn"],
                              timeout=timeout, output_limit=LSOF_OUTPUT_MAX, charge=uid)
        except OutputTooLarge:
            return [], "over", 0
        except (OSError, subprocess.SubprocessError):
            return [], "failed", 0
        if out.returncode != 0 and not out.stdout.strip():
            return [], "failed", 0
        text = out.stdout.decode("utf-8", "replace")
        # As parse_ps: a line ends at a newline and nowhere else.
        links = [line[1:] for line in text.split("\n") if line.startswith("n")]
    else:
        links = proc_fd_links(pid, limit)
        if links is None:
            return [], "failed", 0
    if limit is not None and len(links) > limit:
        return [], "over", len(links)
    return [path for path in links if wanted(path)], "read", len(links)


def pane_screen(pane, timeout=5):
    text = pane_text(pane, timeout)
    if text is None:
        return None
    return "\n".join(text.splitlines()[-SCREEN_LINES:])


def process_start(pid):
    """A token for when `pid` started: the same for the life of the process,
    and different for a later process handed the same pid. None when it
    cannot be read. Only ever compared with another token made here, on
    the same host.

    Linux's is starttime from /proc/<pid>/stat, in clock ticks since boot.
    Darwin has no /proc, so its is ps's lstart."""
    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
        return None
    try:
        data = proc_bytes(pid, "stat", 4096)
    except OSError:
        data = None
    if data is not None:
        # comm sits in parentheses and may hold spaces or a ")" itself, so
        # fields are counted from the last ")": starttime, field 22, is the
        # 20th after it.
        fields = data[data.rfind(b")") + 1:].split()
        if len(fields) > 19 and fields[19].isdigit():
            return fields[19].decode("ascii")
        return None
    if platform.system() != "Darwin":
        return None
    try:
        done = run_command(["ps", "-o", "lstart=", "-p", str(pid)], timeout=PEER_PS_TIMEOUT)
    except (OSError, subprocess.SubprocessError):
        return None
    text = " ".join(done.stdout.decode("utf-8", "replace").split())
    return text if done.returncode == 0 and text else None


def process_started_at(pid):
    """When `pid` started, in seconds since 1970 by this host's clock, or
    None when it cannot be read. Built from process_start's token: Linux's
    is clock ticks after the boot time /proc/stat records, Darwin's is ps's
    lstart, whole seconds in local time."""
    token = process_start(pid)
    if token is None:
        return None
    if token.isdigit():
        boot = boot_time()
        try:
            hertz = os.sysconf("SC_CLK_TCK")
        except (AttributeError, ValueError, OSError):
            return None
        if boot is None or hertz <= 0:
            return None
        return boot + int(token) / float(hertz)
    try:
        return time.mktime(time.strptime(token, "%a %b %d %H:%M:%S %Y"))
    except (ValueError, OverflowError):
        return None


def boot_time():
    """The btime of /proc/stat, when this host booted in seconds since 1970,
    or None where there is none. Read each time: a stepped clock moves it."""
    try:
        with open("/proc/stat", "rb") as handle:
            data = handle.read(1 << 20)
    except OSError:
        return None
    for line in data.splitlines():
        fields = line.split()
        if len(fields) == 2 and fields[0] == b"btime" and fields[1].isdigit():
            return int(fields[1])
    return None


def real_uids(pids):
    """{pid: real uid} for those of `pids` it can read. Linux's comes from
    /proc/<pid>/status, the first number on its Uid line; elsewhere one ps
    call answers for all of them. A pid missing from the answer is unknown.
    """
    found = {}
    if not pids:
        return found
    if platform.system() != "Darwin":
        for pid in pids:
            try:
                status = proc_bytes(pid, "status", 16384)
            except OSError:
                continue
            for line in status.split(b"\n"):
                fields = line.split()
                if fields[:1] == [b"Uid:"] and len(fields) > 1 and fields[1].isdigit():
                    found[pid] = int(fields[1])
                    break
        return found
    try:
        done = run_command(["ps", "-o", "pid=,ruid=", "-p", ",".join(str(pid) for pid in pids)],
                           timeout=PROCESS_CALL_SECONDS)
    except (OSError, subprocess.SubprocessError):
        return found
    for line in done.stdout.decode("utf-8", "replace").splitlines():
        fields = line.split()
        if len(fields) == 2 and fields[0].isdigit() and fields[1].isdigit():
            found[int(fields[0])] = int(fields[1])
    return found


def agent_processes(warnings, screens=True, over=None, owners=None, first=()):
    """Live agent processes.

    `screens` False is for the probe. It leaves out the pane captures and
    the "screen" field, which cost a tmux call per agy, and names the pane
    of every process in one, since what is counted there is who is outside
    tmux. Otherwise a process names its pane only where keys_could_reach
    says that keys typed there could be for it.

    Any user may name a process after an agent, so a user with more than
    MAX_AGENT_PROCESSES_PER_USER, or whose processes no longer fit in
    MAX_AGENT_PROCESSES, has none listed and is appended to `over` when a
    list is passed: their table was not looked at, which must not read as
    no agent running. Users are fitted smallest first, so one cannot crowd
    out the rest.

    So has a user with more processes of any kind than are looked at
    (process_table), or whose arguments could not be read in the time they
    are given: only theirs are left out.

    ps prints the effective user, so a process whose real uid differs (a
    set-uid program, which anyone may start under an agent's name, as often
    as they like) is not listed at all: charged to root, it pushed root's
    own agents out. No agent runs set-uid; sudo and su set both.

    `owners`, when given, is the uids owning the snapshot's homes, the only
    users whose processes the Mac reads. Processes under any other uid (an
    account with subordinate uids may run one under each of thousands) are
    not looked at or listed: fitted after the owners only by count, they
    still spent the descriptor, open-file, time and byte totals as equals.
    Those other users are counted in one warning rather than named in
    `over`, which is about homes. `first` is for a caller that names no
    owners, as the probe, which counts everybody's agents: the uids looked
    at before anyone else."""
    stop = time.monotonic() + PROCESSES_SECONDS
    try:
        table = process_table()
    except TableUnread as error:
        warnings.append(str(error))
        return None

    def homeless(uid):
        return owners is not None and uid not in owners

    names = {}

    def user_name(uid):
        if uid not in names:
            names[uid] = user_for(uid, table.names.get(uid, str(uid)))
        return names[uid]

    def not_listed(uid, why):
        user = user_name(uid)
        warnings.append("agent processes of %s not listed: %s" % (user, why))
        if over is not None:
            over.append(user)
    for uid in sorted(table.crowded):
        if not homeless(uid):
            not_listed(uid, "too many processes to look at")
    # Only to count those that are not looked at, so names will do.
    named = pids_named(table, lambda name: name in AGENT_COMMANDS,
                       min(ARGS_CALL_SECONDS, stop - time.monotonic())) or ()
    own, borrowed, strangers = {}, 0, 0
    for uid, listed in table.rows.items():
        borrowed += sum(1 for each in listed if each.uid != uid and each.pid in named)
        if not homeless(uid):
            own[uid] = [each for each in listed if each.uid == uid]
        elif any(each.uid == uid and each.pid in named for each in listed):
            strangers += 1
    by_user, more = find_agents(own, user_name,
                                min(ARGS_BUDGET_SECONDS, stop - time.monotonic()), first)
    borrowed += more
    for uid in sorted(uid for uid in by_user if by_user[uid] is None):
        not_listed(uid, "out of time to read their arguments")
        del by_user[uid]
    if borrowed:
        warnings.append("%d agent-named processes not listed: started by another user than "
                        "the one they run as" % borrowed)
    fitted, kept = 0, []
    for uid, mine in sorted(by_user.items(), key=lambda item: (item[0] not in first, len(item[1]))):
        if len(mine) > MAX_AGENT_PROCESSES_PER_USER or fitted + len(mine) > MAX_AGENT_PROCESSES:
            not_listed(uid, "%d is over the budget" % len(mine))
            continue
        fitted += len(mine)
        kept.append(uid)
    # In the order ps listed them.
    agents = [row for _, row in sorted((entry for uid in kept for entry in by_user[uid]),
                                       key=lambda entry: entry[0])]
    skipped = []
    panes = tmux_panes(uids=set(row["uid"] for row in agents), skipped=skipped,
                       seconds=min(TMUX_PANES_BUDGET_SECONDS, stop - time.monotonic())) \
        if agents else {}
    if skipped:
        warnings.append("%d tmux servers not contacted (over the per-user or time budget): %s"
                        % (len(skipped), ", ".join(skipped[:5])))
    everyone = dict((each.pid, each) for listed in table.rows.values() for each in listed)
    parents = dict((pid, each.ppid) for pid, each in everyone.items())
    listed_agents = dict((row["pid"], row) for row in agents)
    # The open files listed and the descriptors read, per user and in all.
    # One process may hold any number of descriptors on matching paths, so
    # past a share its list reads as open_failed (unknown), never as
    # holding nothing.
    open_used, fds_used, fds_total = collections.Counter(), collections.Counter(), [0]
    spent = collections.Counter()
    deadline = min(time.monotonic() + PROCESS_BUDGET_SECONDS, stop)

    def left(uid, began=None):
        """What `uid` has left, counting the look begun at `began` so far:
        each call in a look is cut to that, not to the share as it stood
        before the look, or one process whose lsof never finishes got the
        whole share once per call and could spend the total."""
        now = time.monotonic()
        used = spent[uid] + (now - began if began is not None else 0)
        return min(PROCESS_SECONDS_PER_USER - used, deadline - now)

    def look_at(row):
        uid, pid = row["uid"], row["pid"]
        began = time.monotonic()

        def call_timeout():
            return min(PROCESS_CALL_SECONDS, left(uid, began))
        leader = pane_leader(pid, parents, panes, uid)
        pane = panes.get((leader, uid))
        terminal = everyone[leader].tty if leader in everyone else ""
        entry = dict(row)
        del entry["uid"]
        limit = min(MAX_FDS_PER_PROCESS, MAX_FDS_PER_USER - fds_used[uid],
                    MAX_FDS_TOTAL - fds_total[0])
        if limit <= 0 and row["comm"] in ("codex", "agy"):
            paths, status, read = [], "spent", 0
        else:
            paths, status, read = held_files(row["comm"], pid, limit=max(limit, 0),
                                             timeout=max(call_timeout(), 0.01), uid=uid)
        fds_used[uid] += read
        fds_total[0] += read
        if status == "read":
            # The same file held through several descriptors is one entry.
            paths = list(collections.OrderedDict.fromkeys(paths))
            if len(paths) > MAX_OPEN_PER_PROCESS \
                    or open_used[uid] + len(paths) > MAX_OPEN_PER_USER:
                warnings.append("open files of pid %d not listed: %d is over the budget"
                                % (pid, len(paths)))
                paths = []
                entry["open_failed"] = True
            else:
                open_used[uid] += len(paths)
        elif status in ("over", "spent"):
            warnings.append("open files of pid %d not read: over the descriptor budget" % pid)
            entry["open_failed"] = True
        else:
            warnings.append("cannot read open files of pid %d" % pid)
            entry["open_failed"] = True
        timeout = call_timeout()
        entry.update({
            "cwd": process_cwd(pid, timeout=timeout, uid=uid) if timeout > 0 else "",
            "pane": pane if not screens or keys_could_reach(row, listed_agents, parents, terminal) else None,
            "open": paths,
        })
        above = agent_above(pid, listed_agents, parents)
        if above is not None:
            entry["agent_above"] = above
        if is_codex_server(row) and uid in (first if owners is None else owners):
            # The sessions whose files it holds are answered through it
            # (codex_answer). No pane has them, so this is what says that
            # Approve and Deny can work for them here: a helper from before
            # it could do that sends no such field, and the Mac then offers
            # neither.
            entry["server"] = True
        if row["comm"] in KIMI_AGENTS:
            entry["started"] = process_start(pid) if call_timeout() > 0 else None
        if row["comm"] in RECORDED_PID_AGENTS and call_timeout() > 0:
            entry["started_at"] = process_started_at(pid)
        if screens:
            timeout = call_timeout()
            entry["screen"] = pane_screen(dict(pane, uid=uid), timeout=timeout) \
                if pane and row["comm"] == "agy" and timeout > 0 else None
        return entry

    # A round at a time, each user's next process before anyone's after
    # that, in the order users were fitted (home owners first), so one
    # user's slow processes spend their own share and cannot use up the
    # total before another user's are reached.
    queues = collections.OrderedDict((uid, []) for uid in kept)
    for position, row in enumerate(agents):
        queues[row["uid"]].append((position, row))
    looked, late = {}, []
    for index in range(max([len(queue) for queue in queues.values()] or [0])):
        for uid, queue in queues.items():
            if index >= len(queue) or uid in late:
                continue
            if left(uid) <= 0:
                late.append(uid)
                continue
            started = time.monotonic()
            position, row = queue[index]
            looked[position] = look_at(row)
            spent[uid] += time.monotonic() - started
            # A call cut short by the budget read as unknown, which must
            # not be shipped as an answer.
            if left(uid) <= 0:
                late.append(uid)
    for uid in late:
        warnings.append("agent processes of %s not listed: out of time to look at them"
                        % queues[uid][0][1]["user"])
        if over is not None:
            over.append(queues[uid][0][1]["user"])
    if strangers:
        warnings.append("agent processes of %d users who own no home not listed" % strangers)
    processes, listed_uids = [], []
    for position in sorted(looked):
        uid = agents[position]["uid"]
        if uid not in late:
            processes.append(looked[position])
            listed_uids.append(uid)
    # The snapshot's total is fitted a user at a time, smallest first, as
    # the processes themselves are. Spent in ps order, it let whichever
    # user came first leave a later user's process unknown; now a user
    # past it is the one holding the most, and only that user's processes
    # read as open_failed.
    fitted = 0
    for uid in sorted([uid for uid in open_used if uid not in late],
                      key=lambda uid: open_used[uid]):
        if fitted + open_used[uid] <= MAX_OPEN_TOTAL:
            fitted += open_used[uid]
            continue
        for entry, owner in zip(processes, listed_uids):
            if owner == uid and entry["open"]:
                warnings.append("open files of pid %d not listed: the snapshot's total "
                                "is spent" % entry["pid"])
                entry["open"] = []
                entry["open_failed"] = True
    return processes


def bounded_warning(text):
    """`text`, cut when it would take more than MAX_WARNING_BYTES of the
    reply. A warning may quote a name a home's owner chose."""
    if encoded_size(text) <= MAX_WARNING_BYTES:
        return text
    # No character encodes to more than twelve bytes (a surrogate pair).
    return valid_text(text)[:(MAX_WARNING_BYTES - 64) // 12] + "... (cut)"


def fit_process_text(processes, warnings, over):
    """`processes` without the users whose records take more than their
    share of the reply, or no longer fit in the total; each user left out
    is appended to `over`. A process record carries its args, cwd, open
    files and pane screen, all its user's to size, so this is the count
    budget's rule for bytes: their table was not looked at, which must not
    read as no agent running. Users are fitted smallest first, so one
    cannot crowd out the rest."""
    if processes is None:
        return None
    by_user = collections.OrderedDict()
    for entry in processes:
        by_user.setdefault(entry.get("user"), []).append(entry)
    sizes = dict((user, sum(len(json_line(entry)) for entry in mine))
                 for user, mine in by_user.items())
    fitted, kept = 0, set()
    for user in sorted(by_user, key=lambda name: sizes[name]):
        if sizes[user] > MAX_PROCESS_BYTES_PER_USER or fitted + sizes[user] > MAX_PROCESS_BYTES:
            warnings.append("agent processes of %s not listed: %d bytes is over the budget"
                            % (user, sizes[user]))
            if user not in over:
                over.append(user)
            continue
        fitted += sizes[user]
        kept.add(user)
    return [entry for entry in processes if entry.get("user") in kept]


def snapshot(since=False):
    """One look at the whole host. `since` is whether the Mac looks at what
    a file goes on from after snapshots that left it out (KEPT)."""
    now, began = time.time(), time.monotonic()
    warnings = []
    home_omitted = []
    homes = home_entries(warnings, home_omitted)
    over = []
    # The uids owning the homes listed, whose processes are fitted first.
    owners = set(uid for uid in (home_owner(home["path"])[1] for home in homes)
                 if uid is not None)
    # Before the files, since which rollouts are listed follows from which
    # are open. With no table they are listed by age alone, and the Mac,
    # told so, takes no keys.
    processes = agent_processes(warnings, over=over, owners=owners)
    held = held_rollouts(processes)
    processes = fit_process_text(processes, warnings, over)
    barren, turns, kept = {}, {}, {} if since else None
    files, dirs, omitted, shipped = manifest(
        now, warnings, SHIPPED, barren, turns,
        dict((home["path"], held.get(home["user"], {})) for home in homes),
        began + SNAPSHOT_SECONDS, kept)
    # An unlistable home can also surface from the manifest's own walk, so
    # each path is reported once.
    named = set(item["path"] for item in home_omitted)
    omitted = home_omitted + [item for item in omitted if item["path"] not in named]
    # Every warning is a record the Mac counts. The sources are each
    # bounded, and this bounds their sum, and each one's bytes.
    if len(warnings) > MAX_WARNINGS:
        left = len(warnings) - (MAX_WARNINGS - 1)
        warnings = warnings[:MAX_WARNINGS - 1] + ["%d more warnings not listed" % left]
    warnings = [bounded_warning(warning) for warning in warnings]
    payload = {
        "ok": True,
        "protocol": PROTOCOL_VERSION,
        "stream": STREAM_ID,
        "hostname": platform.node(),
        "system": platform.system(),
        "now": now,
        "homes": homes,
        "files": files,
        "dirs": dirs,
        "omitted": omitted,
        "warnings": warnings,
    }
    # None means ps itself failed. An empty list would be indistinguishable
    # from "no agents running", and that is exactly the failure this
    # protocol exists to make visible.
    if processes is None:
        payload["processes"] = []
        payload["processes_failed"] = True
    else:
        payload["processes"] = processes
        payload["processes_failed"] = False
    # Users whose processes were left out over the budget. Their sessions
    # are not looked at this snapshot, not ended.
    payload["processes_over"] = over
    # Last, after everything that can raise. A snapshot that fails never
    # reaches the Mac, so it must not count its chunks as shipped either, or
    # the next one would send growth on top of bytes the mirror never got.
    for memory, after in ((SHIPPED, shipped), (KEPT, kept or {}), (BARREN, barren), (PLACE_IN_TURN, turns)):
        memory.clear()
        memory.update(after)
    return payload


def ping():
    try:
        import pwd
        user = pwd.getpwuid(os.geteuid()).pw_name
    except (ImportError, KeyError):
        user = ""
    with open(os.path.abspath(__file__), "rb") as handle:
        digest = hashlib.sha256(handle.read()).hexdigest()
    return {
        "ok": True,
        "protocol": PROTOCOL_VERSION,
        "sha256": digest,
        "euid": os.geteuid(),
        "user": user,
        "system": platform.system(),
        "python": platform.python_version(),
        "stream": STREAM_ID,
    }


# The files setup may write, relative to a home. Task 19's write_file
# enforces this list; the probe reports the first five, the agents' own
# config files, so the Mac can plan edits against the exact bytes it read.
# The rest are SwarmBar's own bridge files.
ALLOWED = (
    ".claude*/settings.json",
    ".kimi-code/config.toml",
    ".bearcode/config.toml",
    ".config/opencode/opencode.json",
    ".config/opencode/opencode.jsonc",
    ".config/opencode/plugins/swarmbar-remote.js",
    ".swarmbar/swarmbar-remote-hook.sh",
    ".swarmbar/swarmbar-remote-kimi-hook.sh",
)
CONFIG_TOOLS = (
    ("claude", ALLOWED[0]),
    ("kimi", ALLOWED[1]),
    ("bearcode", ALLOWED[2]),
    ("opencode", ALLOWED[3]),
    ("opencode", ALLOWED[4]),
)
# Past this a config's sha256 is still reported but its text is not: the
# setup plan cannot edit what it did not read, and no real config is this big.
CONFIG_TEXT_MAX = 256 * 1024
# Each tool's state directory, which says the tool is in use in a home.
# Claude is found the way discovery finds it, through HomeLook.profiles.
TOOL_STATE_DIRS = (
    ("codex", ".codex"),
    ("kimi", ".kimi-code"),
    ("bearcode", ".bearcode"),
    ("opencode", ".local/share/opencode"),
    ("grok", ".grok"),
    ("antigravity", ".gemini/antigravity-cli"),
)
# The order the probe lists tools in, matching AgentTool.allCases on the Mac.
TOOL_ORDER = ("claude", "codex", "kimi", "bearcode", "opencode", "grok", "antigravity")
# A bridge is installed when its config names it and the file the config
# names is there: an entry pointing at a missing script answers nothing.
BRIDGE_FILES = (
    ("claude", ALLOWED[6]),
    ("kimi", ALLOWED[7]),
    ("bearcode", ALLOWED[7]),
    ("opencode", ALLOWED[5]),
)
# The order the probe lists a home's bridge files in.
BRIDGE_PATHS = (ALLOWED[6], ALLOWED[7], ALLOWED[5])
BRIDGE_MARK = b"swarmbar-remote"
HELPER_PATHS = ("/usr/local/lib/swarmbar-helper",)
USER_HELPER = ".swarmbar/swarmbar-helper"
SUDO_SECONDS = 5


# A home's owner chooses how many .claude* profiles it holds and how big
# each config and backup is, and the probe runs as root over every home in
# one reply the Mac reads up to 32 MB of. So each home has a share: its top
# level is read only up to MAX_ROOT_LISTING names (top_level), only the
# first MAX_PROBE_PROFILES_PER_HOME profiles are looked at, its config texts
# take at most PROBE_TEXT_PER_HOME of the reply as encoded, and at most
# MAX_PROBE_WARNINGS_PER_HOME of its warnings are named. Homes are fitted
# into PROBE_TEXT_TOTAL smallest first. A config past a share keeps its
# path and hash but not its text, which the plan reads as one it cannot
# edit; a home past its profile share is named as only partly looked at,
# and its Claude setup reads as could not tell.
MAX_PROBE_PROFILES_PER_HOME = 32
PROBE_TEXT_PER_HOME = 4 * 1024 * 1024
PROBE_TEXT_TOTAL = 16 * 1024 * 1024
MAX_PROBE_WARNINGS_PER_HOME = 16
# How long all the homes may be looked at together (look_at_homes), and the
# time from the start of the probe by which that ends. The processes come
# before it, within limits of their own, and sudo, which may take
# SUDO_SECONDS, after. The Mac gives up on a probe after 20 seconds, and a
# host it gave up on can be neither checked nor set up, for anybody.
PROBE_HOMES_SECONDS = 10
PROBE_SECONDS = 13


def fit_config_text(entries, budget):
    """(bytes kept, entries cut): drops the text and backup_text of each
    of a home's config entries past `budget` bytes of the reply, keeping
    its path and hash."""
    used, cut = 0, 0
    for entry in entries:
        texts = [entry.get(key) for key in ("text", "backup_text")]
        size = sum(encoded_size(text) for text in texts if text is not None)
        if used + size <= budget:
            used += size
            continue
        cut += 1
        entry["text"] = None
        if entry.get("backup_text") is not None:
            entry["backup_text"] = None
            entry["backup_unreadable"] = True
    return used, cut


# The most the probe reads of any one file. Configs, bridges and the helper
# are all far smaller. The probe runs as root over every home, and a home's
# user decides how big their files are: a 1 TiB sparse config read whole
# would fail the probe for the whole host. Past this a file is unreadable.
PROBE_READ_MAX = WHOLE_MAX_BYTES
PROBE_READ_BLOCK = 1024 * 1024

# What a file holds, as far as the probe asks: its sha256, its bytes when
# there are few enough, and whether BRIDGE_MARK is among them.
Contents = collections.namedtuple("Contents", "sha256 data marked")


def bounded_digest(handle, limit=None, over=None):
    """The Contents of what `handle` reads, gone through in blocks, or None
    past PROBE_READ_MAX or once `over()`. The bytes come back only when
    there are at most `limit` of them (any number up to the ceiling for
    None)."""
    digest = hashlib.sha256()
    kept = bytearray()
    total, marked, before = 0, False, b""
    while True:
        if over is not None and over():
            return None
        block = handle.read(min(PROBE_READ_BLOCK, PROBE_READ_MAX + 1 - total))
        if not block:
            break
        total += len(block)
        if total > PROBE_READ_MAX:
            return None
        digest.update(block)
        # Part of the mark may have come with the block before.
        marked = marked or BRIDGE_MARK in before + block
        before = block[1 - len(BRIDGE_MARK):]
        if kept is not None:
            if limit is not None and total > limit:
                kept = None
            else:
                kept.extend(block)
    return Contents(digest.hexdigest(), bytes(kept) if kept is not None else None, marked)


def file_digest(path, opener=None, uid=None, over=None):
    """The sha256 of a regular file, or None when it cannot be read, is not
    a regular file, is not `uid`'s when one is given, or is larger than
    PROBE_READ_MAX or than can be read before `over()`. Opened without
    blocking, so a FIFO is refused rather than waited on, and through
    `opener` when one is given."""
    if opener is None:
        def opener(name, flags):
            return os.open(name, flags | os.O_NONBLOCK)
    try:
        with open(path, "rb", opener=opener) as handle:
            info = os.fstat(handle.fileno())
            if not stat_module.S_ISREG(info.st_mode) or (uid is not None and info.st_uid != uid):
                return None
            held = bounded_digest(handle, 0, over)
            return held and held.sha256
    except OSError:
        return None


def owner_only_path(home, resolved, uid):
    """Whether every directory from the home down to a file is owned by
    `uid` and writable by nobody else, the file included and links not
    followed. Anything less and someone else chose what sits at that
    path: a hardlink to /etc/sudoers in a shared directory has exactly
    the right name."""
    real_home = resolved_home(home).rstrip("/")
    if uid is None or not resolved.startswith(real_home + "/"):
        return False
    current = real_home
    for part in [""] + resolved[len(real_home) + 1:].split("/"):
        current = os.path.join(current, part) if part else current
        try:
            info = os.lstat(current)
        except OSError:
            return False
        if info.st_uid != uid or not only_owner_can_write(info) \
                or stat_module.S_ISLNK(info.st_mode):
            return False
    return True


# What a HomeLook says of a path in place of what is there: nothing is, or it
# could not be looked at, or it is not its home's owner's own, as where a link
# takes it out of the home, or there was no time left to look.
ABSENT, UNKNOWN, REFUSED, UNSEEN = "absent", "unknown", "refused", "unseen"


def is_there(found):
    """Whether what a HomeLook has of a path is its lstat result."""
    return isinstance(found, os.stat_result)


class TurnOver(Exception):
    """The time for a home is up, and it has another turn to come."""


class HomeLook(object):
    """One home as the probe looks at it.

    The probe's questions overlap: whether a profile has its hooks, what its
    settings say and whether it has any are three of them about one file. So
    where a path leads and what a file holds is found out once, and answers
    whatever else is asked about it.

    In another user's home this goes no further than a snapshot does
    (HomeWalk). What a link there leads out to is not touched, so nobody can
    have root wait on a mount that has stalled, and it reads the same
    whatever is there. This process's own home is looked at as its links
    have it. Whoever makes one must `close` it, or look within a `turn`.

    How long all of this takes is the home's owner's to choose as well, so
    `over` is asked before every look. Past the time for the home nothing
    more is looked at, and what was not is UNSEEN: it may be there.
    """

    def __init__(self, home):
        self.home = home
        self.uid = home_owner(home)[1]
        self.walk = HomeWalk(home)
        self.found = {}
        # When this turn at looking ends, whether it is the last, and whether
        # there was more to look at than fitted in it.
        self.until, self.last, self.cut = None, True, False

    def close(self):
        self.walk.close()

    @contextlib.contextmanager
    def turn(self, seconds, last):
        """Within it the home may be looked at for `seconds`. One that is
        not its last ends with TurnOver when they are up, and what was found
        by then stands for the next."""
        self.until, self.last = time.monotonic() + seconds, last
        try:
            yield
        except TurnOver:
            # A home that waits for its next turn holds no more text than one
            # that is done, which is what has room in the reply.
            texts = [held.data for held in self.found.values() if isinstance(held, Contents) and held.data]
            if sum(map(len, texts)) > PROBE_TEXT_PER_HOME:
                self.found.clear()
            raise
        finally:
            self.close()

    def over(self):
        """Whether the time for this home is up, which in a turn that is not
        its last raises TurnOver."""
        if self.until is None or time.monotonic() < self.until:
            return False
        if not self.last:
            raise TurnOver()
        self.cut = True
        return True

    def once(self, look, path, unseen=UNSEEN):
        # By name: a method kept here would hold this look in a circle.
        key = look.__name__, path
        if key not in self.found:
            if self.over():
                return unseen
            self.found[key] = look(path)
        return self.found[key]

    def profiles(self):
        """(dirs, whole): the first MAX_PROBE_PROFILES_PER_HOME of a home's
        .claude* directories (may_be_directory), from at most
        MAX_ROOT_LISTING names at its top level, and whether that was all of
        them. Backups are left out by name, the same way claude_roots leaves
        them out of discovery, and so is .claude.json, which is Claude Code's
        own file. With no time to look for any the usual one stands for them:
        with none listed, Undo would take away the script their hooks run."""
        return self.once(self.look_for_profiles, self.home, ([os.path.join(self.home, ".claude")], False))

    def look_for_profiles(self, home):
        try:
            entries, whole = top_level(home)
        except OSError:
            return [], True
        found = []
        for entry in entries:
            if not entry.startswith(".claude") or entry.startswith(".claude.json") or is_backup_name(entry):
                continue
            if self.may_be_directory(os.path.join(home, entry)):
                if len(found) >= MAX_PROBE_PROFILES_PER_HOME:
                    return found, False
                found.append(os.path.join(home, entry))
        return found, whole

    def lead(self, path):
        """(where, found): the real path of what `path` leads to, and its
        lstat result or ABSENT, UNKNOWN, REFUSED or UNSEEN."""
        return self.once(self.look_where, path, (path, UNSEEN))

    def look_where(self, path):
        try:
            if self.walk.foreign is None:
                where = real_path(path)
                return where, os.lstat(where)
            at, info = self.walk.find(path)
            return os.path.join(self.walk.real_home, *at), info
        except NotShipped:
            found = REFUSED
        except FileNotFoundError:
            found = ABSENT
        except OSError:
            # Could not resolve is could not look, never absent.
            found = UNKNOWN
        try:
            return self.walk.target(path), found
        except LeadsOutside as error:
            # By which the Mac tells that it is not this home's to set up.
            return error.where, found
        except OSError:
            return path, found

    def itself(self, path):
        """The lstat result of `path`, a link there not followed, or ABSENT,
        UNKNOWN, REFUSED or UNSEEN. Absent only when there is no such entry:
        a directory on the way that cannot be searched hides the file, and
        that is could not look, never not there."""
        return self.once(self.look_at, path)

    def look_at(self, path):
        try:
            return self.walk.lstat(self.spelled(path))
        except NotShipped:
            return REFUSED
        except FileNotFoundError:
            return ABSENT
        except OSError:
            return UNKNOWN

    def spelled(self, where):
        """A real path in another user's home as the walk takes it, by the
        name the home goes by."""
        if self.walk.foreign is None or not inside(where, self.walk.real_home):
            return where
        return os.path.join(self.walk.home, *self.below(where))

    def may_be_directory(self, path):
        """Whether `path` leads to a directory, or to what may be one for all
        that can be told. In another user's home a link that leads out may
        lead to a profile, and is not to read as none."""
        found = self.lead(path)[1]
        if is_there(found):
            return stat_module.S_ISDIR(found.st_mode)
        return found == UNSEEN or (found != ABSENT and self.walk.foreign is not None)

    def owns(self, directory):
        """Whether a tool's state directory belongs to the home it was found
        in, or may for want of time to look. In another user's home it must
        resolve inside that home to a directory that user owns, the rule
        claude_roots applies, so a link cannot pass off someone else's
        profile as theirs and have setup write there in their name. This
        process's own home is taken as it is."""
        found = self.lead(directory)[1]
        if not is_there(found):
            return found == UNSEEN
        return stat_module.S_ISDIR(found.st_mode) and self.walk.foreign in (None, found.st_uid)

    def read(self, where):
        """The Contents of the file at a real path, with no more than
        CONFIG_TEXT_MAX of its bytes. REFUSED unless it is the home owner's
        own all the way down: run as root, reading it would hand its
        contents to whoever planted it. UNKNOWN when it cannot be read, is no
        regular file or is larger than PROBE_READ_MAX, and UNSEEN."""
        return self.once(self.look_into, where)

    def look_into(self, where):
        try:
            if not self.owned_down_to(where):
                return REFUSED
            with open(where, "rb", opener=self.opener) as handle:
                info = os.fstat(handle.fileno())
                if info.st_uid != self.uid or not only_owner_can_write(info):
                    return REFUSED
                if not stat_module.S_ISREG(info.st_mode):
                    return UNKNOWN
                return bounded_digest(handle, CONFIG_TEXT_MAX, self.over) or UNKNOWN
        except NotShipped:
            return REFUSED
        except OSError:
            return UNKNOWN

    def owned_down_to(self, where):
        """owner_only_path of a real path. In another user's home that is
        told by the descriptors of the directories above it."""
        if self.walk.foreign is None:
            return owner_only_path(self.home, where, self.uid)
        parts = self.below(where)
        return all(only_owner_can_write(os.fstat(self.walk.directory(parts[:count])))
                   for count in range(len(parts)))

    def opener(self, where, flags):
        """Opens a real path: through no link, though it may have become one
        since, and never blocking."""
        flags |= os.O_NOFOLLOW | os.O_NONBLOCK
        if self.walk.foreign is None:
            return os.open(where, flags)
        parts = self.below(where)
        return os.open(parts[-1], flags, dir_fd=self.walk.directory(parts[:-1]))

    def below(self, where):
        """The components of a real path below the home."""
        return tuple(where[len(self.walk.real_home):].strip("/").split("/"))


def text_of(held):
    """The text of a file a HomeLook read, or None when it could not be
    read, holds more than CONFIG_TEXT_MAX or is not UTF-8."""
    if not isinstance(held, Contents) or held.data is None:
        return None
    try:
        return held.data.decode("utf-8")
    except UnicodeDecodeError:
        return None


def home_configs(look, warnings):
    """The agent config files in a home that exist, each once by realpath.

    Each readable one carries backup_text: its .backup-swarmbar, if any,
    read just as carefully. Undo writes those bytes back when they mean what
    removing SwarmBar's entries made, so the user gets their own file,
    formatting and all. One that is there and could not be read adds
    "backup_unreadable": true, or the Mac would take it for a config that
    never had one.

    One that exists but cannot be read is still listed, with a null hash
    and text and a warning: dropping it would make the plan create a file
    that is already there, and could-not-read would read as absent. So is
    one that is not the home owner's own all the way down (HomeLook.read).

    Each entry carries the file's dev and ino, so the Mac can plan one
    write for profiles that share one file by hardlink: two realpaths, one
    file, and a second write would find the hash it expected already gone."""
    configs = []
    seen = set()
    for tool, pattern in CONFIG_TOOLS:
        if pattern.startswith(".claude*/"):
            candidates = [os.path.join(d, pattern[len(".claude*/"):]) for d in look.profiles()[0]]
        else:
            candidates = [os.path.join(look.home, pattern)]
        for candidate in candidates:
            path, found = look.lead(candidate)
            there = is_there(found)
            if path in seen or found == ABSENT or (there and not stat_module.S_ISREG(found.st_mode)):
                continue
            seen.add(path)
            entry = {"tool": tool, "path": path, "sha256": None, "text": None,
                     "dev": found.st_dev if there else None, "ino": found.st_ino if there else None}
            configs.append(entry)
            held = look.read(path) if there else found
            if held == REFUSED:
                warnings.append("refusing %s config %s: it is not the home owner's own" % (tool, path))
                continue
            if held in (UNKNOWN, UNSEEN):
                warnings.append("cannot read %s config %s%s"
                                % (tool, path, "" if there else ": cannot look in its directory"))
                continue
            entry["sha256"], entry["text"] = held.sha256, text_of(held)
            backup = look.itself(path + BACKUP_SUFFIX)
            if is_there(backup):
                backup = look.read(path + BACKUP_SUFFIX)
            entry["backup_text"] = text_of(backup)
            if entry["backup_text"] is None and backup != ABSENT:
                entry["backup_unreadable"] = True
    return configs


def owned_state(look, path):
    """("absent", None), ("present", sha256) or ("unreadable", None) for a
    file the setup plan may write. Absent only when lstat says there is no
    such file: anything else that stops the read is unreadable, which must
    never plan as a new file. The read is the configs' own: refused unless
    the file is the home owner's all the way down."""
    if look.itself(path) == ABSENT:
        return "absent", None
    where, found = look.lead(path)
    held = look.read(where) if is_there(found) else None
    return ("present", held.sha256) if isinstance(held, Contents) else ("unreadable", None)


def home_bridges(look, warnings):
    """SwarmBar's three remote bridge files in a home, each {"path",
    "sha256"}, the sha256 null when the file is absent. One there that
    cannot be read adds "unreadable": true and a warning, so the plan can
    replace a current copy, skip an identical one, and never take a file it
    could not read for a missing one."""
    found = []
    for relative in BRIDGE_PATHS:
        path = os.path.join(look.home, relative)
        state, digest = owned_state(look, path)
        entry = {"path": path, "sha256": digest}
        if state == "unreadable":
            entry["unreadable"] = True
            warnings.append("cannot read bridge file %s" % path)
        found.append(entry)
    return found


def home_claude_dirs(look, warnings):
    """Every Claude config dir in use in a home (one with projects/), once
    by realpath, each {"path", "settings": "present" | "missing" |
    "unreadable"}. A profile with no settings.json still needs hooks, and
    only this says where it is."""
    dirs = []
    seen = set()
    for directory in look.profiles()[0]:
        if not look.may_be_directory(os.path.join(directory, "projects")):
            continue
        real, found = look.lead(directory)
        if found == UNKNOWN:
            warnings.append("cannot resolve Claude config dir %s" % directory)
            continue
        if not look.owns(directory):
            # A link to another account's profile, reported here, would
            # have setup create that account's settings.json running this
            # home's script as them. Only after this holds is a missing
            # settings.json this home's to create.
            warnings.append("skipped Claude config dir that leads outside its user's own files: %s"
                            % directory)
            continue
        if real in seen:
            continue
        seen.add(real)
        state = owned_state(look, os.path.join(directory, "settings.json"))[0]
        if state == "unreadable":
            warnings.append("cannot read Claude settings in %s" % real)
        dirs.append({"path": real, "settings": "missing" if state == "absent" else state})
    return dirs


def mentions_bridge(look, path):
    """True or False, or None when the file is there but cannot be read, or
    is not the home owner's own all the way down. Like the config reads, it
    refuses rather than reads: one bit is still a read of a file someone
    else planted."""
    where, found = look.lead(path)
    if found == ABSENT:
        return False
    held = look.read(where) if is_there(found) else None
    return held.marked if isinstance(held, Contents) else None


def home_tools(look):
    """Which tools have their state directory in a home, in TOOL_ORDER.
    Each directory counts only where HomeLook.owns says it is the home's,
    and as well where there was no time to look: a tool that is not listed
    reads as one with nothing to set up."""
    present = set()
    if any(look.may_be_directory(os.path.join(d, "projects")) and look.owns(d)
           for d in look.profiles()[0]):
        present.add("claude")
    for tool, relative in TOOL_STATE_DIRS:
        if look.owns(os.path.join(look.home, relative)):
            present.add(tool)
    return [tool for tool in TOOL_ORDER if tool in present]


def home_installed(look, warnings):
    """(installed, unknown): which tools' remote bridges are in place in a
    home, and which could not be told because a config could not be read
    or the bridge file could not be looked for, each in TOOL_ORDER.

    Claude counts only when every config dir it is used from names the
    bridge, so a second profile without hooks still reads as not set up. One
    that is known not to be the home's own (HomeLook.owns) is not asked: no
    session of it is ever listed and setup may not write there, so a link
    out of the home to a log folder, named like a profile, would have kept
    the whole host from reading as set up. home_claude_dirs names it."""
    installed, unknown = set(), set()
    for tool, bridge in BRIDGE_FILES:
        if tool == "claude":
            dirs, whole = look.profiles()
            found = [mentions_bridge(look, os.path.join(d, "settings.json")) for d in dirs
                     if (look.owns(d) or look.lead(d)[1] == UNKNOWN)
                     and look.may_be_directory(os.path.join(d, "projects"))]
            if not whole:
                # The rest may lack the hooks that the ones listed have.
                found.append(None)
        else:
            # Only the configs that are there, or may be: a missing
            # opencode.json beside an .jsonc that cannot be read is could
            # not tell, and its False must not decide it.
            paths = [os.path.join(look.home, pattern) for name, pattern in CONFIG_TOOLS if name == tool]
            found = [mentions_bridge(look, path) for path in paths if look.lead(path)[1] != ABSENT]
            # One OpenCode config naming the bridge is enough, and one that
            # cannot be read leaves the rest unable to say no.
            if True in found:
                found = [True]
            elif None in found:
                found = [None]
        if not found or False in found:
            continue
        # The configs name the bridge, or may. Whether the file they name
        # is there decides it, and a directory that cannot be searched
        # leaves that unknown rather than missing.
        path = os.path.join(look.home, bridge)
        there = look.lead(path)[1]
        if there == ABSENT or (is_there(there) and not stat_module.S_ISREG(there.st_mode)):
            continue
        if not is_there(there):
            unknown.add(tool)
            warnings.append("cannot tell whether %s is set up in %s: cannot look for %s"
                            % (tool, look.home, path))
        elif None in found:
            unknown.add(tool)
            warnings.append("cannot tell whether %s is set up in %s: a config cannot be read "
                            "or is not the home owner's own" % (tool, look.home))
        else:
            installed.add(tool)
    return ([tool for tool in TOOL_ORDER if tool in installed],
            [tool for tool in TOOL_ORDER if tool in unknown])


def installed_helpers():
    """{"path", "sha256"} for each helper installed for every user. sha256
    is None when the file is there but cannot be read, as root's (mode 700)
    cannot be by anyone else, or is not root's, or is larger than any
    helper."""
    def opener(name, flags):
        return os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK)
    found = []
    for path in HELPER_PATHS:
        try:
            if stat_module.S_ISREG(os.lstat(path).st_mode):
                found.append({"path": path, "sha256": file_digest(path, opener, 0)})
        except OSError:
            continue
    return found


def home_helper(look):
    """The same, in a list, for the copy in a home, or [] when there is
    none. Opened as the snapshot opens files in that home (HomeWalk.opener),
    so in another user's home a link out of it, to a file that never ends, is
    never read."""
    path = os.path.join(look.home, USER_HELPER)
    found = look.itself(path)
    if found in (ABSENT, UNKNOWN) or (is_there(found) and stat_module.S_ISDIR(found.st_mode)):
        return []
    digest = file_digest(path, look.walk.opener, look.uid, look.over) if look.uid is not None else None
    return [{"path": path, "sha256": digest}]


def home_report(look):
    """(what the probe says of one home, by the reply's names for it, how
    many bytes of the reply its config texts take, and its warnings). Which
    tools are there comes first, since that decides what else matters should
    the home be cut short."""
    noted = []
    report = {"tools": home_tools(look)}
    report["installed"], report["installed_unknown"] = home_installed(look, noted)
    report["configs"] = home_configs(look, noted)
    report["bridges"] = home_bridges(look, noted)
    report["claude_dirs"] = home_claude_dirs(look, noted)
    report["helper"] = home_helper(look)
    if look.cut:
        noted.insert(0, "home %s only partly looked at, and the rest reads as could not tell: out of time"
                     % look.home)
    elif not look.profiles()[1]:
        noted.insert(0, "Claude profiles in %s only partly looked at: more than %d"
                     % (look.home, MAX_PROBE_PROFILES_PER_HOME))
    size, cut = fit_config_text(report["configs"], PROBE_TEXT_PER_HOME)
    if cut:
        noted.insert(0, "texts of %d configs in %s not sent: over the home's share" % (cut, look.home))
    return report, size, noted


def look_at_homes(homes, ends):
    """{home: its home_report}, all of them looked at by `ends`. What the
    probe says of a home whose look raised is None.

    Each has an even part of the time that is left, so no home can cost
    another its own. A home that could use more goes on once all have had
    their turn, with what the rest did not need: a probe is made once, and
    one cut short here has no next time, as it would in a snapshot (in_turn),
    to come first. After that the rest of it is UNSEEN."""
    said, looks = {}, collections.OrderedDict((home, None) for home in homes)
    for last in (False, True):
        waiting = list(looks)
        for index, home in enumerate(waiting):
            seconds = part_of(ends - time.monotonic(), len(waiting) - index, 0)
            try:
                looks[home] = look = looks[home] or HomeLook(home)
                with look.turn(seconds, last):
                    said[home] = home_report(look)
            except TurnOver:
                continue
            except Exception as error:
                # Every name read here is the home owner's to choose, so
                # whatever the look raises costs that home, left out of the
                # reply with a warning (not looked at, so nothing is planned
                # there), never every other home's view.
                said[home] = None, 0, ["home %s not looked at: %s" % (home, type(error).__name__)]
            del looks[home]
    return said


def own_digest():
    """This file's sha256 when it runs from a file, as the installed root
    helper does under the narrow sudo rule; None when it came from stdin."""
    path = globals().get("__file__")
    if not path or not os.path.isfile(path):
        return None
    return file_digest(path)


def sudo_ok():
    try:
        return run_command(["sudo", "-n", "true"], timeout=SUDO_SECONDS).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def probe():
    """What the setup wizard needs to know about a host, read-only.

    It runs as `python3 -I -B - probe` with this file on stdin, before the
    helper is installed anywhere, and as `/usr/local/lib/swarmbar-helper
    probe` under the narrow sudo rule for the view of every user. It writes nothing and starts nothing that
    outlives it: no hook homes, sockets, ~/.swarmbar or writer thread.
    """
    began, warnings = time.monotonic(), []
    homes = home_entries(warnings)
    paths = [home["path"] for home in homes]
    # Everybody's, since the login user is told what they would not see, but
    # those with a home here before any system account's.
    processes = agent_processes(warnings, screens=False,
                                first=set(home_owner(path)[1] for path in paths))
    try:
        import pwd
        user = pwd.getpwuid(os.geteuid()).pw_name
    except (ImportError, KeyError):
        user = ""
    said = look_at_homes(paths, min(time.monotonic() + PROBE_HOMES_SECONDS, began + PROBE_SECONDS))
    for path in paths:
        noted = said[path][2]
        warnings.extend(noted[:MAX_PROBE_WARNINGS_PER_HOME])
        if len(noted) > MAX_PROBE_WARNINGS_PER_HOME:
            warnings.append("%d more warnings about %s not listed"
                            % (len(noted) - MAX_PROBE_WARNINGS_PER_HOME, path))
    homes = [home for home in homes if said[home["path"]][0] is not None]
    reports = collections.OrderedDict((home["path"], said[home["path"]][0]) for home in homes)
    # Smallest first, so one home's texts cannot crowd out the rest.
    total = 0
    for path in sorted(reports, key=lambda path: said[path][1]):
        if total + said[path][1] <= PROBE_TEXT_TOTAL:
            total += said[path][1]
            continue
        fit_config_text(reports[path]["configs"], 0)
        warnings.append("config texts in %s not sent: over the probe's total" % path)
    if len(warnings) > MAX_WARNINGS:
        left = len(warnings) - (MAX_WARNINGS - 1)
        warnings = warnings[:MAX_WARNINGS - 1] + ["%d more warnings not listed" % left]
    warnings = [bounded_warning(warning) for warning in warnings]

    def table(key):
        return dict((path, report[key]) for path, report in reports.items())
    return {
        "ok": True,
        "protocol": PROTOCOL_VERSION,
        "system": platform.system(),
        "python": platform.python_version(),
        "hostname": platform.node(),
        "user": user,
        "euid": os.geteuid(),
        "sudo_ok": sudo_ok(),
        "homes": homes,
        "processes": processes if processes is not None else [],
        "processes_failed": processes is None,
        "tools": table("tools"),
        "installed": table("installed"),
        "installed_unknown": table("installed_unknown"),
        "configs": table("configs"),
        "bridges": table("bridges"),
        "claude_dirs": table("claude_dirs"),
        # Every path above is a realpath. The Mac relates each to its home
        # by these, since a home can be spelled through a link (Darwin's
        # /var/root is /private/var/root).
        "real_homes": dict((path, resolved_home(path)) for path in reports),
        "helper": installed_helpers() + [copy for report in reports.values() for copy in report["helper"]],
        "self_sha256": own_digest(),
        "warnings": warnings,
    }


def probe_main():
    """One JSON object on stdout and exit 0, whatever happens: the Mac
    reads a failure from the object, not from the exit status."""
    try:
        result = probe()
    except Exception as error:
        # The version rides along so an old python reads as too old, not as
        # an unexplained failure.
        result = {"ok": False, "protocol": PROTOCOL_VERSION,
                  "python": platform.python_version(),
                  "error": "probe failed: %s" % error}
    sys.stdout.write(json_line(result))
    sys.stdout.flush()


PANE_ID = re.compile(r"^%[0-9]+$")
KEY_GAP_DEFAULT = 0.08
# For all the keys of one request. This process answers one request at a
# time, and whoever runs the tmux server decides how long each key takes.
KEYS_SECONDS = 10
KEY_GAP_MAX = 0.5
# ESC[200~ and ESC[201~ as send-keys -H hex, the bracketed paste markers.
PASTE_START = ["1b", "5b", "32", "30", "30", "7e"]
PASTE_END = ["1b", "5b", "32", "30", "31", "7e"]
NAMED_KEYS = {"UP": "Up", "DOWN": "Down", "ESC": "Escape", "\n": "Enter"}
# C0 controls other than newline and tab, plus DEL. ESC is the one that
# matters: it could close the bracketed paste early or open a sequence.
PASTE_STRIP = re.compile("[\x00-\x08\x0b-\x1f\x7f]")


def paste_buffer_name():
    """A buffer of this request's own. Two Macs share a helper's tmux server,
    and a shared name lets one paste the other's text."""
    return "swarmbar-%d-%s" % (os.getpid(), uuid.uuid4().hex)


def valid_expect_more(entries):
    """Whether `entries` is a list of {"text": non-empty str, "before": int
    of at least 0}."""
    if not isinstance(entries, list):
        return False
    for entry in entries:
        if not isinstance(entry, dict):
            return False
        text, before = entry.get("text"), entry.get("before")
        if not isinstance(text, str) or not text:
            return False
        if isinstance(before, bool) or not isinstance(before, int) or before < 0:
            return False
    return True


def valid_expect(entries):
    """Whether `entries` is a list whose items are each a string, which must
    be on the press-time screen, or {"once": non-empty str}, which must be
    there exactly once (non-overlapping, as str.count counts).

    An item may also be {"grok_events": {"path": str, "size": int}}, which
    is checked against a file rather than the screen (grok_events_quiet),
    or {"option": {"number": 1 to 9, "label": non-empty str}}, which the
    bottom-most line drawn as that option must carry exactly
    (option_label_at), or {"no_selector": {"typed": str}}, which the screen
    must not satisfy (shows_selector), or {"kimi_block": {"lines": [str]}},
    a Kimi-family prompt panel that must be the last on screen
    (kimi_block_at_bottom; valid_kimi_block bounds it), or {"prompt":
    {"rows": [str], "not_above": [str], "once": [str]}}, a whole prompt that
    the screen must still end in (prompt_still_shown; valid_prompt), or
    {"codex_rollout": {"path": str, "size": int}}, a Codex session's rollout
    as the Mac read it (codex_rollout_as_read).

    Helpers older than the "once" form require every item to be a string
    and answer "bad keys" to anything else, so a Mac that sends "once" to
    one gets nothing pressed rather than a weaker check. The same holds for
    "grok_events", "option", "no_selector", "kimi_block", "prompt" and
    "codex_rollout" on a helper from before them."""
    if not isinstance(entries, list):
        return False
    for entry in entries:
        if isinstance(entry, str):
            continue
        if isinstance(entry, dict) and set(entry) in ({"grok_events"}, {"codex_rollout"}):
            if not all(valid_anchor(anchor) for anchor in entry.values()):
                return False
            continue
        if isinstance(entry, dict) and set(entry) == {"option"}:
            if not valid_option(entry["option"]):
                return False
            continue
        if isinstance(entry, dict) and set(entry) == {"kimi_block"}:
            if not valid_kimi_block(entry["kimi_block"]):
                return False
            continue
        if isinstance(entry, dict) and set(entry) == {"prompt"}:
            if not valid_prompt(entry["prompt"]):
                return False
            continue
        if isinstance(entry, dict) and set(entry) == {"no_selector"}:
            spec = entry["no_selector"]
            if not isinstance(spec, dict) or set(spec) != {"typed"} \
                    or not isinstance(spec["typed"], str):
                return False
            continue
        if not isinstance(entry, dict) or set(entry) != {"once"}:
            return False
        if not isinstance(entry["once"], str) or not entry["once"]:
            return False
    return True


def valid_anchor(anchor):
    """Whether `anchor` is {"path": non-empty str, "size": int of at least
    0}: a file, and how much of it the Mac has read."""
    if not isinstance(anchor, dict) or set(anchor) != {"path", "size"}:
        return False
    path, size = anchor["path"], anchor["size"]
    if not isinstance(path, str) or not path:
        return False
    return not isinstance(size, bool) and isinstance(size, int) and size >= 0


def valid_option(option):
    """Whether `option` is {"number": int 1 to 9, "label": non-empty str}."""
    if not isinstance(option, dict) or set(option) != {"number", "label"}:
        return False
    number, label = option["number"], option["label"]
    if isinstance(number, bool) or not isinstance(number, int) or not 1 <= number <= 9:
        return False
    return isinstance(label, str) and bool(label)


# A Kimi panel is a header, a blank, a body of at most five rows, a blank,
# its options, a blank and the key hint, so 32 lines is well past any panel
# the Mac accepts (KimiAnswerCheck.promptBlock), and a line is one row of a
# pane, which no terminal draws 4096 columns wide.
KIMI_BLOCK_MAX_LINES = 32
KIMI_BLOCK_MAX_LINE = 4096


def valid_kimi_block(spec):
    """Whether `spec` is {"lines": [str]}: 2 to KIMI_BLOCK_MAX_LINES lines,
    each at most KIMI_BLOCK_MAX_LINE characters, none holding CR or LF or
    ending in a space or tab (the screen is compared right-trimmed, so such
    a line could never match), and the first and last not empty (the
    panel's header and its key hint)."""
    if not isinstance(spec, dict) or set(spec) != {"lines"}:
        return False
    lines = spec["lines"]
    if not isinstance(lines, list) or not 2 <= len(lines) <= KIMI_BLOCK_MAX_LINES:
        return False
    for line in lines:
        if not isinstance(line, str) or len(line) > KIMI_BLOCK_MAX_LINE:
            return False
        if "\n" in line or "\r" in line or line != line.rstrip(" \t"):
            return False
    return bool(lines[0]) and bool(lines[-1])


def kimi_block_at_bottom(screen, lines):
    """Whether the screen's lines, right-trimmed of spaces and tabs, hold
    `lines` whole and in a row, and nothing after the last such copy reads
    as an option (opens "N." with N 1 to 9 once OPTION_EDGES are trimmed).

    Every Kimi prompt draws the same options, so the label at a digit says
    nothing about which request is asked. The Mac sends the panel it read,
    header to key hint, for the request its row showed, and the digit goes
    only while that panel is still the one at the bottom: the prompt can be
    answered at the terminal and the next request drawn between the Mac's
    capture and the press. A copy higher up is agent text. The local press
    makes the same check (TerminalFocuser.optionLineHandlers,
    blockStillAtBottom), split the same way, leftmost and without overlap."""
    kept = [line.rstrip(" \t") for line in re.split("\r\n|\r|\n", screen)]
    shown = "\n" + "\n".join(kept) + "\n"
    pieces = shown.split("\n" + "\n".join(lines) + "\n")
    if len(pieces) < 2:
        return False
    for line in pieces[-1].split("\n"):
        text = line.strip(OPTION_EDGES)
        if len(text) > 1 and text[0] in "123456789" and text[1] == ".":
            return False
    return True


# A prompt can be as tall as the pane it is drawn in, and as wide, since the
# gate for a new file draws all of it. No pane comes near these.
PROMPT_MAX_ROWS = 1024
PROMPT_MAX_ROW = 4096
PROMPT_MAX_OPENINGS = 16


def valid_prompt(spec):
    """Whether `spec` is {"rows": [str], "not_above": [str], "once": [str]},
    all three there, in the bounds above and with no line break in any: `rows`
    as prompt_still_shown compares them, so at least one, none ending in a
    space or tab and the last not empty, and no opening empty."""
    if not isinstance(spec, dict) or set(spec) != {"rows", "not_above", "once"}:
        return False
    for name, most in (("rows", PROMPT_MAX_ROWS), ("not_above", PROMPT_MAX_OPENINGS), ("once", PROMPT_MAX_OPENINGS)):
        lines = spec[name]
        if not isinstance(lines, list) or len(lines) > most:
            return False
        for line in lines:
            if not isinstance(line, str) or len(line) > PROMPT_MAX_ROW or "\n" in line or "\r" in line:
                return False
    rows = spec["rows"]
    return bool(rows) and bool(rows[-1]) and all(row == row.rstrip(" \t") for row in rows) \
        and all(spec["not_above"]) and all(spec["once"])


def prompt_still_shown(screen, prompt):
    """Whether `screen` still ends in the prompt the Mac read off it: its
    rows are the last ones that are not blank, the row right above them opens
    with nothing in `not_above`, and exactly one row of the whole screen opens
    with something in `once`, when that names anything. Rows are compared
    right-trimmed of spaces and tabs, character for character, and an opening
    leaves leading spaces aside.

    Codex, Grok and Antigravity draw the same options in the same places
    whatever they ask about, so an option's label said nothing of which
    request the keys would answer. The Mac's readers (CodexPromptScreen,
    GrokPromptScreen, AgyPromptScreen) have told from these rows that they
    draw the very request its row shows, and what to press for it. This is
    PromptScreen.stillShows there, which defines it, and is held to the same
    cases."""
    rows = [row.rstrip(" \t") for row in re.split("\r\n|\r|\n", screen)]
    while rows and not rows[-1]:
        rows.pop()
    start = len(rows) - len(prompt["rows"])
    if start < 0 or rows[start:] != prompt["rows"]:
        return False

    def opens(row, openings):
        return row.lstrip(" ").startswith(tuple(openings))
    if start > 0 and opens(rows[start - 1], prompt["not_above"]):
        return False
    return not prompt["once"] or sum(opens(row, prompt["once"]) for row in rows) == 1


# What a line of a selector may carry around its "N. Label": cursor markers,
# box edges (light, Grok 1.0's heavy, a left eighth block), spaces and tabs.
# TerminalFocuser.optionLineHandlers trims the same set on this Mac.
OPTION_EDGES = "\u25b6\u25ba>\u276f\u203a\u279c\u2502\u2503\u258f \t"


def option_label_at(screen, number):
    """The label on the bottom-most line drawn as option `number`, or None
    when no line is. Each line is trimmed of OPTION_EDGES, and one that
    then opens with "N." is that option; the label is the rest, trimmed of
    spaces and tabs. The bottom-most wins because the selector is drawn
    last, below any prose or command echo that quotes an option.

    The local digit answer reads the screen the same way
    (TerminalFocuser.optionLineHandlers), and a label found anywhere else
    proves nothing: the prompt can be answered at the terminal and redrawn
    with another option at that digit while the old label still shows in
    the agent's text."""
    prefix = "%d." % number
    found = None
    for line in re.split("\r\n|\r|\n", screen):
        text = line.strip(OPTION_EDGES)
        if text.startswith(prefix):
            found = text[len(prefix):].strip(" \t")
    return found


# A selector's cursor markers, as TuiPromptLayout.cursorMarkers lists them.
CURSOR_MARKERS = "\u25b6\u25ba>\u276f\u203a\u279c"


def trim_edges(text, edges):
    """`text` without any run of whitespace or `edges` at either end, as
    Swift's trimmingCharacters(in:) trims a set."""
    start, end = 0, len(text)
    while start < end and (text[start].isspace() or text[start] in edges):
        start += 1
    while end > start and (text[end - 1].isspace() or text[end - 1] in edges):
        end -= 1
    return text[start:end]


def radio_option(line):
    """(number, label, marked) for a Grok 1.0 radio line such as "2 (●) Yes,
    proceed", or None, read as TuiPromptLayout.radioOption reads it."""
    if not line or line[0] not in "123456789" or line[1:2] != " ":
        return None
    button = line[1:].lstrip(" ")
    if button.startswith("(\u25cf)"):
        marked = True
    elif button.startswith("(\u25cb)"):
        marked = False
    else:
        return None
    rest = button[3:]
    if not rest.startswith(" "):
        return None
    label = rest.strip().split("  ")[0]
    return (int(line[0]), label, marked) if label else None


def shows_selector(screen, typed=""):
    """Whether the screen shows a selector or a permission dialog rather
    than a composer, by TerminalFocuser.showsSelector's rule: a key hint
    for arrows ("↑/↓ ...") as the last line, or a highlighted option line
    ("❯ 1. Yes", "> 1. Approve", Grok's "2 (●) Yes, proceed").

    `typed` is the reply just pasted. A composer draws it after its own
    prompt marker, so a reply opening "1. rebase first" reads as a marked
    option; a line that is one of the reply's own lines is the composer.

    A reply's Enter is pressed into a selector's cursor otherwise, which
    confirms whatever option it sits on: over a permission gate, often the
    approve."""
    lines = [line.strip() for line in screen.split("\n")]
    typed_lines = set(line.strip() for line in typed.split("\n") if line.strip())
    last = next((line for line in reversed(lines) if line), None)
    if last is not None and last.startswith("\u2191/\u2193") and last not in typed_lines:
        return True
    for raw in lines:
        line = trim_edges(raw, "\u2502\u2503\u258f")
        radio = radio_option(line)
        if radio is not None:
            if radio[2] and line not in typed_lines:
                return True
            continue
        if not line or line[0] not in CURSOR_MARKERS:
            continue
        option = trim_edges(line, CURSOR_MARKERS)
        dot = option.find(".")
        if dot <= 0:
            continue
        digits = option[:dot]
        # Bounded before int(): the screen is the agent's to draw, and a
        # long run of digits is quadratic to convert (PID_DIGITS_MAX).
        if not re.match(r"^[+-]?[0-9]{1,9}$", digits) or not 1 <= int(digits) <= 9:
            continue
        if not option[dot + 1:].strip():
            continue
        if option not in typed_lines:
            return True
    return False


def expectations_hold(screen, expect, expect_more):
    """Whether the press-time screen still shows what the Mac read.
    "grok_events" and "codex_rollout" items are not about the screen;
    grok_events_quiet and codex_rollout_as_read check them."""
    for entry in expect:
        if isinstance(entry, str):
            if entry not in screen:
                return False
        elif "once" in entry and screen.count(entry["once"]) != 1:
            return False
        elif "option" in entry and option_label_at(
                screen, entry["option"]["number"]) != entry["option"]["label"]:
            return False
        elif "no_selector" in entry and shows_selector(screen, entry["no_selector"]["typed"]):
            return False
        elif "kimi_block" in entry and not kimi_block_at_bottom(
                screen, entry["kimi_block"]["lines"]):
            return False
        elif "prompt" in entry and not prompt_still_shown(screen, entry["prompt"]):
            return False
    # str.count is non-overlapping, as the Mac counts.
    return not any(screen.count(m["text"]) <= m["before"] for m in expect_more)


def shipped_file(path, uid):
    """(home, parts) of a file this process has shipped from a home of
    `uid`'s: that home, and the names that lead to the file from there. None
    for any other path. The Mac names the file and the keys go to a pid in a
    pane, so without the owner a row carried with a stale pid could aim at
    another user's agent while its own file stayed as it was."""
    if path not in SHIPPED:
        return None
    home = next((h for h in home_dirs() if inside(path, h)), None)
    if home is None or home_owner(home)[1] != uid:
        return None
    parts = path[len(home.rstrip("/")) + 1:].split("/")
    return None if any(part in ("", ".", "..") for part in parts) else (home, parts)


def grok_events_quiet(anchor, uid):
    """Whether nothing written to a Grok session's events.jsonl since the
    Mac read it records a permission prompt opening or closing, or a phase
    change.

    Every Grok gate draws the same options with the cursor in the same
    place, so a prompt answered at the terminal and another gated in its
    place leave the screen reading exactly as the Mac saw it. Grok writes
    both to events.jsonl, so the Mac sends the file's size as of the request
    its row showed, and anything of the kind past that size sends nothing.

    Only a path this process shipped as a Grok session's events.jsonl is
    read, through the same opener as the snapshot reads, and only in a home
    owned by `uid`, the user whose server the keys go to (shipped_file; the
    press-time target check holds the pid to that same user). Anything that
    cannot be vouched for reads as changed: a file that shrank, more growth
    than one tail, a record still being written, a line that does not parse
    or has no type.
    """
    path, size = anchor["path"], anchor["size"]
    home, parts = shipped_file(path, uid) or (None, [])
    if len(parts) != 5 or parts[:2] != [".grok", "sessions"] or parts[4] != "events.jsonl":
        return False
    try:
        with open(path, "rb", opener=shipped_opener(home)) as handle:
            end = os.fstat(handle.fileno()).st_size
            if end < size or end - size > MAX_TAIL_BYTES:
                return False
            handle.seek(size)
            data = handle.read(end - size)
    except OSError:
        return False
    if data and not data.endswith(b"\n"):
        return False
    for raw in data.split(b"\n")[:-1]:
        if not raw.strip():
            continue
        try:
            record = loads_untrusted(raw.decode("utf-8"))
        except ValueError:
            return False
        kind = record.get("type") if isinstance(record, dict) else None
        if not isinstance(kind, str) or kind == "phase_changed" or "permission" in kind:
            return False
    return True


def codex_rollout_as_read(anchor, uid):
    """Whether a Codex session's rollout is as long as it was when the Mac
    read from it the request that waits.

    Codex draws neither the folder a command runs in nor a tab in it, so the
    prompt that follows one answered at the terminal can look just like it.
    What the first came to is written down before Codex asks about the next,
    and so is the next call. A rollout is only ever added to, and while its
    prompt waits nothing of the turn is, but for what a call beside it came
    to, and then the person is asked to look again.

    Read by the same rules as grok_events_quiet, of which files and whose.
    """
    home, parts = shipped_file(anchor["path"], uid) or (None, [])
    if len(parts) < 3 or parts[:2] != [".codex", "sessions"] \
            or not (parts[-1].startswith("rollout-") and parts[-1].endswith(".jsonl")):
        return False
    try:
        with open(anchor["path"], "rb", opener=shipped_opener(home)) as handle:
            return os.fstat(handle.fileno()).st_size == anchor["size"]
    except OSError:
        return False


def tmux_key_args(key):
    """The send-keys arguments for one key. Anything unnamed is sent literally
    with -l, and "--" ends option parsing so a literal such as "-x" or "Up"
    is never read as a flag or a key name."""
    if key in NAMED_KEYS:
        return [NAMED_KEYS[key]]
    return ["-l", "--", key]


def valid_pane(pane):
    """The pane with its socket resolved, or None when it is not drivable.

    The pane comes off the wire, so it is checked as hostile input: the id
    must be a bare pane id, and the socket must be <root>/tmux-*/<name>
    exactly, root being /tmp or TMUX_TMPDIR, as tmux_sockets reports it.
    Only the root is resolved through links. The tmux-* entry and the
    socket are read without following any, and must be a real directory
    and a real socket owned by one uid, as tmux_sockets requires.

    That owner rides along as "uid": every tmux call runs as it, and a pid
    named beside the pane must belong to it. Reading it through a link
    would let whoever owns a tmux-* entry in /tmp, which is anyone, swap
    the entry for a link to root's directory while it is read and back
    while tmux connects, and have a root client obey their server. Read
    from the entry itself, the uid is the one person able to swap it, and
    a client run as them gains nothing a swap could point it at.
    """
    if not isinstance(pane, dict):
        return None
    pane_id, sock = pane.get("id"), pane.get("socket")
    if not isinstance(pane_id, str) or not PANE_ID.match(pane_id):
        return None
    if not isinstance(sock, str) or not os.path.isabs(sock) or os.path.normpath(sock) != sock:
        return None
    directory, name = os.path.split(sock)
    parent, entry = os.path.split(directory)
    if not entry.startswith("tmux-") or not name:
        return None
    roots = ["/tmp"]
    if os.environ.get("TMUX_TMPDIR"):
        roots.append(os.environ["TMUX_TMPDIR"])
    real_root = None
    for root in roots:
        if parent in (os.path.normpath(root), os.path.realpath(root)):
            real_root = os.path.realpath(root)
            break
    if real_root is None:
        return None
    real_dir = os.path.join(real_root, entry)
    real = os.path.join(real_dir, name)
    try:
        dir_info = os.lstat(real_dir)
        info = os.lstat(real)
    except OSError:
        return None
    if not stat_module.S_ISDIR(dir_info.st_mode) or not stat_module.S_ISSOCK(info.st_mode) \
            or info.st_uid != dir_info.st_uid:
        return None
    return {"socket": real, "id": pane_id, "uid": dir_info.st_uid}


def tmux_run(pane, args, input=None, timeout=5):
    """One tmux call against the pane's own server, as the server's owner.
    Returns the completed process, or None when tmux could not or must not
    run at all."""
    return tmux_command(pane["socket"], pane["uid"], args, input=input, timeout=timeout)


def pane_text(pane, timeout=5):
    """The VISIBLE screen of a pane, or None when it cannot be read. No pane
    read in the helper has a -S, so scrollback never counts. A label that
    lingers in history must not confirm a prompt that has moved."""
    done = tmux_run(pane, ["capture-pane", "-p", "-t", pane["id"]], timeout=timeout)
    if done is None or done.returncode != 0:
        return None
    return done.stdout.decode("utf-8", "replace")


def pane_view(pane):
    """{"text", "columns", "in_mode"}: a pane's visible screen, how wide the
    pane is, and whether it is in a mode of tmux's (PANE_IN_MODE). None when
    it cannot be read.

    The Mac works out from the width how a prompt must have wrapped its
    command, so it is asked for in the call that reads the screen: tmux does
    nothing else between the two."""
    done = tmux_run(pane, ["display-message", "-p", "-t", pane["id"], "#{pane_width} " + PANE_IN_MODE, ";",
                           "capture-pane", "-p", "-t", pane["id"]])
    if done is None or done.returncode != 0:
        return None
    said, _, text = done.stdout.decode("utf-8", "replace").partition("\n")
    drawn_in = re.fullmatch("([0-9]{1,5}) ([01])", said)
    if drawn_in is None:
        return None
    return {"text": text, "columns": int(drawn_in.group(1)), "in_mode": drawn_in.group(2) == "1"}


# A terminal as tmux names a pane's (#{pane_tty}): Linux's, then Darwin's.
TERMINAL_PATH = re.compile(r"^/dev/(pts/|ttys)[0-9]{1,7}$")
# What a press may spend on its terminal's processes, and how many of them
# there may be. Both are the pane's own user's to use up.
TERMINAL_SECONDS = 5
MAX_ON_TERMINAL = 1024
# The states ps gives a process that is running or waiting for something:
# R and S everywhere, D on Linux, I and U on Darwin. Anything else is
# stopped, ended or not known.
RUNNING_STATES = ("R", "S", "D", "I", "U")


def on_terminal(terminal, uid, seconds):
    """{pid: row} for the processes whose controlling terminal this is, each
    with its pid, ppid, uid, pgid, tpgid (the terminal's foreground group),
    sess, stat, comm and args, and for an agent `input`, what its standard
    input is (open_descriptors), and `reads` (reads_terminal). None when
    they could not be looked at. Nothing else on the host is asked about, so
    what other users run cannot make a press late. `uid` is the pane's
    owner, whom looking at them is charged to."""
    if not isinstance(terminal, str) or not TERMINAL_PATH.match(terminal):
        return None
    deadline = time.monotonic() + seconds
    columns = "pid=,ppid=,uid=,pgid=,tpgid=,sess=,stat="
    if platform.system() != "Darwin":
        # As in process_table: Darwin's could be more than a name.
        columns += LINUX_NAME
    try:
        done = run_command(["ps", "-o", columns, "-t", terminal], timeout=seconds,
                           line_limit=TABLE_LINE_MAX)
    except (OSError, subprocess.SubprocessError):
        return None
    if done.returncode != 0:
        return None
    rows = {}
    for line in done.stdout.split(b"\n"):
        parts = line.decode("utf-8", "replace").split(None, 7)
        try:
            pid, ppid, owner, pgid, tpgid = [int(part) for part in parts[:5]]
        except ValueError:
            continue
        if len(parts) < 7:
            return None
        try:
            name = whole_name(pid, parts[7].strip().split("/")[-1]) if len(parts) > 7 else ""
        except OSError:
            return None
        rows[pid] = {"pid": pid, "ppid": ppid, "uid": owner, "pgid": pgid, "tpgid": tpgid,
                     "sess": parts[5], "stat": parts[6], "comm": name}
    if len(rows) > MAX_ON_TERMINAL:
        return None
    pids = sorted(rows)
    for start in range(0, len(pids), ARGS_BATCH):
        args = arguments(uid, pids[start:start + ARGS_BATCH], deadline - time.monotonic())
        if args is None:
            return None
        for pid in pids[start:start + ARGS_BATCH]:
            rows[pid]["args"] = args.get(pid, "")
    agents = [pid for pid in pids if agent_name(rows[pid])]
    held = open_descriptors(agents, uid, deadline - time.monotonic())
    for pid in agents:
        mine = held.get(pid)
        rows[pid].update(input=mine.get(0, (None, ""))[0] if mine else None,
                         reads=reads_terminal(mine, terminal))
    return rows


# The most of one descriptor's /proc/<pid>/fdinfo that is read. Its flags
# come second.
FDINFO_MAX = 256


def open_descriptors(pids, uid, seconds):
    """{pid: {number: (path, access)}} for these processes of `uid`: every
    descriptor each holds, by the path it was opened under, or which pipe or
    socket it is ("pipe:..." and "socket:..."), and for a terminal how: "r",
    "w" or "u" for both. One whose descriptors could not all be read is left
    out."""
    if not pids or seconds <= 0:
        return {}
    if platform.system() != "Darwin":
        found, deadline = {}, time.monotonic() + seconds
        for pid in pids:
            if time.monotonic() >= deadline:
                break
            try:
                held = proc_descriptors(pid)
            except (OSError, ValueError):
                continue
            if held is not None:
                found[pid] = held
        return found
    try:
        # One look for all of them. It exits 1 when one has ended, and what
        # it says of the rest still stands. It escapes a line break in a
        # path, so no file's name can add to it.
        done = run_command(["lsof", "-n", "-P", "-a", "-p", ",".join(str(pid) for pid in pids),
                            "-d", "0-1048575", "-Fpfatdn"], timeout=seconds, charge=uid)
    except (OSError, subprocess.SubprocessError):
        return {}
    found, mine, fields = {}, {}, {}
    for line in done.stdout.decode("utf-8", "replace").split("\n"):
        kind, value = line[:1], line[1:]
        if kind == "p" and value.isdigit():
            mine = found[int(value)] = {}
        elif kind == "f":
            fields = {"f": value}
        elif kind and kind != "n":
            fields[kind] = value
        elif kind and fields.get("f", "").isdigit():
            # The name comes last. A pipe has none once its other end is
            # gone, but always a device, which is the pipe.
            family = {"PIPE": "pipe:", "FIFO": "pipe:", "unix": "socket:"}.get(fields.get("t"))
            mine[int(fields["f"])] = (family + fields.get("d", "") if family else value,
                                      fields.get("a", "").strip() or "u")
    return found


def proc_descriptors(pid):
    """open_descriptors for one process, from /proc, or None when it holds
    more than MAX_FDS_PER_PROCESS."""
    numbers, whole = proc_names(pid, "fd", MAX_FDS_PER_PROCESS)
    if not whole:
        return None
    held = {}
    for number in numbers:
        try:
            path, access = proc_link(pid, "fd/" + number), ""
            if path == "/dev/tty" or TERMINAL_PATH.match(path):
                info = proc_bytes(pid, "fdinfo/" + number, FDINFO_MAX)
                flags = [line.split()[1] for line in info.split(b"\n") if line.startswith(b"flags:")]
                # The low two bits: O_RDONLY, O_WRONLY, O_RDWR.
                access = "rwuu"[int(flags[0], 8) & 3] if flags else "u"
        except FileNotFoundError:
            # Closed since they were listed.
            continue
        held[int(number)] = path, access
    return held


def passed_on(path):
    """Whether this standard input, when a process and its child share it,
    shows that the one handed it to the other: the terminal does, and one
    and the same pipe or socket. Two of them given /dev/null do not."""
    return bool(path) and path != "/dev/null" and path not in ("pipe:", "socket:")


def reads_terminal(held, terminal):
    """Whether a process takes what is typed at `terminal`, its own, by what
    it holds open (open_descriptors). None when that cannot be told.

    One that has the terminal as its standard input does. With its input
    piped in, an agent opens the terminal by itself for the keyboard, as
    /dev/tty, and holds that for as long as it runs. One that only prints
    there may hold the terminal a second time as well: Node and Bun open it
    again, by its name and for both ways, for an output or error that leads
    to it. So a descriptor like that says nothing beside such an output, and
    without one it is a doubt."""
    if held is None:
        return None
    ours = (terminal, "/dev/tty")
    path = held.get(0, (None, ""))[0]
    if path in ours:
        return True
    others = [each for number, each in held.items() if number > 2 and each[0] in ours and each[1] != "w"]
    if any(each != (terminal, "u") for each in others):
        return True
    if path is None or path != "/dev/null" and not path.startswith(("pipe:", "socket:")):
        return None
    prints = any(held.get(number, ("", ""))[0] in ours for number in (1, 2))
    return False if prints or not others else None


# How each agent is started when it is there for another program, or answers
# once and ends, rather than to talk to a person: an agent often runs
# another as its MCP server. From each tool's own help, and only what says so
# plainly. The first words after the program and its own options.
SERVER_WORDS = {
    "codex": ("mcp-server", "app-server", "exec-server", "exec", "e", "proto"),
    "claude": ("mcp serve", "-p", "--print", "--input-format"),
    "kimi": ("acp", "-p", "--prompt"),
    "kimi-code": ("acp", "-p", "--prompt"),
    "bearcode": ("acp", "-p", "--prompt"),
    "opencode": ("serve", "acp", "run"),
    "grok": ("agent", "-p", "--single", "--prompt-file", "--prompt-json"),
    "agy": ("acp", "server", "-p", "--print", "--prompt", "--input-format"),
}
# The options of each that take the next word as their value, from the same
# help. Not one whose value may hold spaces, as a prompt does or a pattern
# like Bash(mkdir -p *): where it ends cannot be told, since arguments are
# shown with only spaces between them. An option that is not here leaves its
# value to be read as the start of a prompt, so as no server.
KIMI_VALUE_OPTIONS = ("-S --session -r --resume -m --model --output-format --skills-dir --agent "
                      "--agent-file --add-dir --environment --environment-cwd --worktree-base")
VALUE_OPTIONS = {
    "codex": "-c --config --enable --disable --remote --remote-auth-token-env --env -i --image -m --model "
             "--local-provider -p --profile -s --sandbox -C --cd --add-dir -a --ask-for-approval",
    "claude": "--add-dir --agent --append-system-prompt-file --betas --debug-file --effort --fallback-model "
              "--file --max-budget-usd --max-turns --mcp-config --model --output-format --permission-mode "
              "--permission-prompt-tool --plugin-dir -r --resume --session-id --setting-sources --settings "
              "--system-prompt-file --tools",
    "kimi": KIMI_VALUE_OPTIONS,
    "kimi-code": KIMI_VALUE_OPTIONS,
    "bearcode": KIMI_VALUE_OPTIONS,
    "opencode": "--server --port --hostname -s --session -m --model --agent --log-level",
    "grok": "--add-dir --agent --cwd --debug-file --leader-socket -m --model --max-turns --output-format "
            "--permission-mode -r --resume --reasoning-effort --effort -s --session-id --sandbox "
            "--system-prompt-file --tools --worktree-ref",
    "agy": "--add-dir --agent --conversation --effort --hub-port --log-file --mode --model --output-format "
           "--print-timeout --project -r --resume --settings",
}


def server_words(row):
    """The arguments of an agent that is there for another program, from the
    ones that say so (SERVER_WORDS) on, whichever options of its own come
    before that. None for any other. One that renamed itself says nothing."""
    name, words = agent_name(row), row["args"].split()
    program = next((index for index, word in enumerate(words)
                    if word.split("/")[-1] == name or word.endswith(BEARCODE_ARGS)), None)
    words = words[program + 1:] if program is not None else []
    valued = VALUE_OPTIONS.get(name, "").split()
    while words:
        # --print=x says what --print x does.
        said = [words[0].split("=", 1)[0]] + words[1:]
        if any(said[:len(known.split())] == known.split() for known in SERVER_WORDS.get(name, ())):
            return said
        if not words[0].startswith("-") or words[0] == "--":
            return None
        value = words[0] in valued and len(words) > 1 and not words[1].startswith("-")
        words = words[2 if value else 1:]
    return None


def is_server(row):
    """Whether an agent's arguments say it is there for another program."""
    return server_words(row) is not None


def is_codex_server(row):
    """Whether this is the server Codex runs the sessions of a Codex home in,
    where a second client can reach it (CODEX_SOURCE): `codex app-server` told
    to listen at `unix://`, which without a path is the home's own place for
    it. One that an editor starts speaks to that editor alone, over a pipe, and
    `app-server daemon` and `app-server proxy` are no servers themselves.

    One of before 0.150 looks the same from here, and every answer through it
    is refused: its requests do not say what `kind` they are."""
    said = " ".join(server_words(row) or ()).replace("--listen=", "--listen ") + " "
    return agent_name(row) == "codex" and said.startswith("app-server ") and " --listen unix:// " in said


# A launcher starts its agent as soon as it runs itself. One agent that
# starts another has been talked to first.
LAUNCH_SECONDS = 5
# What a tool's launcher may be a script for. No agent is a shell script,
# but one may be node's.
SHELLS = ("sh", "bash", "dash", "zsh", "ksh", "fish")
SCRIPT_RUNNERS = SHELLS + ("node", "bun")


def script_runner(row, name):
    """What runs the script this process is, when the script goes by `name`,
    as a tool's own launchers do: "bash" for "/bin/bash /home/a/bin/codex",
    "node" for "node /x/codex.js". None for anything else."""
    words = row["args"].split()
    runner, words = os.path.basename(words[0]) if words else "", words[1:]
    # "#!/bin/sh -e" puts an option first. Not one with a c in it, which
    # may be the -c that runs a command: an agent's own tools use that.
    while runner in SHELLS and words and words[0].startswith("-") and "c" not in words[0]:
        words = words[1:]
    named = words and os.path.splitext(os.path.basename(words[0]))[0] == name
    return runner if named and runner in SCRIPT_RUNNERS else None


def launched(parent, child, rows):
    """Whether `parent` is only what `child`, an agent of the same name, was
    started by, so that the two are one session: an npm shim or a wrapper
    script goes by its tool's name too. The child must be its own, directly
    or through others in `rows`, the same user's, and in the same process
    group.

    A shell script of that name is no agent, whatever it did first and
    however long that took. Anything else may be the agent itself, which can
    start another. So it must have acted as a launcher does: started the
    child right after itself, with its own standard input, and through
    nothing but the tool's own scripts, if through anything. One agent's
    tools start another by a shell's -c or with other input, and what a
    model reads can have it do that within seconds."""
    if child["uid"] != parent["uid"] or child["pgid"] != parent["pgid"] \
            or not descends(child, parent["pid"], rows):
        return False
    name = agent_name(parent)
    if script_runner(parent, name) in SHELLS:
        return True
    between = child["ppid"]
    while between != parent["pid"]:
        if script_runner(rows[between], name) is None:
            return False
        between = rows[between]["ppid"]
    if child["input"] != parent["input"] or not passed_on(child["input"]):
        return False
    began, followed = process_started_at(parent["pid"]), process_started_at(child["pid"])
    return began is not None and followed is not None and 0 <= followed - began <= LAUNCH_SECONDS


def descends(row, pid, rows):
    """Whether `row` was started by process `pid`, directly or through others
    in `rows`."""
    for _ in range(ANCESTRY_LIMIT):
        if row is None:
            return False
        if row["ppid"] == pid:
            return True
        row = rows.get(row["ppid"])
    return False


# The agents whose sessions the Mac matches to a process by its name and
# working directory alone, taking the newest. Every other row names the one
# process that has its session, from a record of the tool's or a file it
# holds, and stands for no other. For Codex that is as a rule not the one on
# the terminal: since 0.157 its sessions run in a server in the background,
# one for all of a home's, and the program that started it may be showing
# any of them.
DIRECTORY_AGENTS = KIMI_AGENTS + ("opencode",)


def stands_for(pid, comm, rows, uid, deadline):
    """The process on the terminal (`rows`) that a DIRECTORY_AGENTS row means
    by `pid`: that one, or, when the newest of the name is something its
    agent started, the nearest one above it of the same name that reads the
    terminal. OpenCode starts its background service in the project's
    directory, off the terminal, and runs its language servers with its own
    program. None when there is none, or `pid` is not `uid`'s `comm`."""
    for step in range(ANCESTRY_LIMIT):
        try:
            row = rows.get(pid) or process_row(pid, deadline - time.monotonic(), uid)
        except (OSError, subprocess.SubprocessError):
            return None
        same = row is not None and agent_name(row) == comm and row["uid"] == uid
        if row is None or step == 0 and not same:
            return None
        if same and pid in rows and row["reads"] is not False:
            return row
        pid = row["ppid"]
    return None


def is_no_rival(other, target, rows):
    """Whether another agent on the target's terminal is proved not to be the
    one that would take what is typed there.

    Either it holds nothing open that it could read the terminal by, and
    says it is a server or is the target's own worker, the same program
    started by it. Without one of those it may only not have opened the
    terminal yet. Or the two are one agent and its launcher. Anything less
    and the prompt on the screen may be its."""
    same = agent_name(other) == agent_name(target)
    if other["reads"] is False and (is_server(other) or same and descends(other, target["pid"], rows)):
        return True
    return same and (launched(other, target, rows) or launched(target, other, rows))


def target_still_there(pid, comm, pane):
    """Whether what is typed into `pane` now goes to `pid`, still the agent
    `comm`, and to no other agent.

    Read fresh at press time. A pane the Mac learned from a snapshot can be
    seconds old by the time a key goes to it: the agent may have exited and
    left a shell, its pid may belong to something else, or the pane may have
    been reused. Nor is being in the pane enough. An agent suspended, or put
    in the background, leaves the pane to the shell or to another agent
    started after it, and one agent can start another in the same pane; a
    key for one then answers the other's prompt, which nobody was shown. So
    the target must be running, in the foreground group of the pane's own
    terminal, reading that terminal, and alone among agents there but for
    the ones proved to take no keys (is_no_rival). And what is typed into
    the pane must go to it and to no other pane as well. One in a mode of
    tmux's keeps the keys for itself, and tmux calls them sent all the same,
    while a paste goes past the mode to the agent without the markers that
    were to stand round it. Any doubt, a failed ps included, reads as
    changed.
    """
    uid, deadline = pane.get("uid"), time.monotonic() + TERMINAL_SECONDS
    # Only the pane's own server can confirm it, so only it is contacted.
    panes = tmux_panes(uids={uid}, only=pane.get("socket", ""))
    ways = set((entry["tty"], entry["typed"], entry["mode"])
               for entry in panes.values() if entry["id"] == pane.get("id"))
    if len(ways) != 1:
        return False
    terminal, typed, mode = ways.pop()
    if typed != "1" or mode != "0":
        return False
    rows = on_terminal(terminal, uid, deadline - time.monotonic())
    if not rows:
        return False
    row = stands_for(pid, comm, rows, uid, deadline) if comm in DIRECTORY_AGENTS else rows.get(pid)
    if row is None or agent_name(row) != comm:
        return False
    # The pane's server must be the agent's own user's, the same rule the
    # snapshot applies, or another user's server could take its keys.
    if row["uid"] != uid:
        return False
    # One session has a terminal at a time, so any other shown for it is on
    # another terminal of the same number, as a container has its own pts/0.
    rows = dict((each["pid"], each) for each in rows.values() if each["sess"] == row["sess"])
    found = pane_for(row["pid"], dict((each["pid"], each["ppid"]) for each in rows.values()),
                     panes, uid)
    if found is None or found.get("id") != pane.get("id") \
            or os.path.realpath(found.get("socket", "")) != os.path.realpath(pane.get("socket", "")):
        return False
    if row["stat"][:1] not in RUNNING_STATES or row["pgid"] <= 0 or row["pgid"] != row["tpgid"]:
        return False
    if is_server(row) or row["reads"] is not True:
        return False
    return all(is_no_rival(other, row, rows) for other in rows.values()
               if other["pid"] != row["pid"] and agent_name(other)
               and other["stat"][:1] not in ("Z", "X"))


def target_refusal(request, pane, malformed):
    """The reply refusing a keys or paste request whose `pid` and `comm` no
    longer describe its pane, or None to go ahead. A request carrying
    neither is not checked; one carrying only one, or either of the wrong
    type, is refused with `malformed`."""
    has_pid, has_comm = "pid" in request, "comm" in request
    if not (has_pid or has_comm):
        return None
    pid, comm = request.get("pid"), request.get("comm")
    if not (has_pid and has_comm) or isinstance(pid, bool) \
            or not isinstance(pid, int) or not isinstance(comm, str):
        return {"ok": False, "error": malformed}
    if not target_still_there(pid, comm, pane):
        return {"sent": False, "reason": "changed"}
    return None


def handle_tmux(request):
    """capture, keys and paste. Keys are confirmed against a fresh capture of
    the visible screen taken immediately before sending, and any missing
    expectation sends nothing, because a prompt that moved under the Mac's
    read could otherwise take a keystroke meant for another prompt.

    Response shapes the Mac decodes (the request id is added by main):
      capture: {"text": str, "columns": int, "in_mode": bool} (pane_view),
        or {"ok": false, "error": "capture failed"}
      keys and paste: {"sent": true}, or {"sent": false, "reason": r} with r
        "changed" (an expect string was absent, or an expect_more count did
        not rise), "capture failed" (the confirming read failed), "load
        failed" (paste only: the text never reached tmux, so nothing was
        typed), or "send failed" (plus "sent_count" for keys, how many keys
        landed first; for paste, some of the text may be in the pane).
      any command: {"ok": false, "error": "bad pane" | "bad keys" | "bad text"
        | "bad target"}

    keys and paste may carry `pid` (int) and `comm` (str), always together.
    With them the target is re-read before anything is sent, and a pid that
    is gone, is another agent, no longer sits in this pane, or is not the
    one agent the pane's input goes to (target_still_there) answers
    "changed". A malformed pair answers "bad keys" for keys and "bad target"
    for paste.

    An `expect` item may be {"once": str} instead of a string: that text
    must be on the screen exactly once. The cursor line of a walk is sent
    this way, as the local path checks it, because a second copy is agent
    text drawn to look like the selector. A malformed item answers "bad
    keys".

    An `expect` item may also be {"grok_events": {"path": str, "size":
    int}}: a Grok answer presses only while nothing written to that
    session's events.jsonl past `size` opens or closes a prompt, and only
    when that session's home belongs to the pane's server owner
    (grok_events_quiet), and answers "changed" otherwise. Or it may be
    {"codex_rollout": {"path": str, "size": int}}: a Codex answer presses only
    while that session's rollout, in such a home, is no longer than `size`
    (codex_rollout_as_read), and answers "changed" otherwise.

    An `expect` item may also be {"option": {"number": int, "label": str}}: a digit
    answer presses only while the bottom-most line drawn as that option
    carries exactly that label (option_label_at), and answers "changed"
    otherwise.

    An `expect` item may also be {"kimi_block": {"lines": [str]}}: a
    Kimi-family digit is pressed only while that panel, header to key hint,
    is the last copy on the screen and nothing below it reads as an option
    (kimi_block_at_bottom), and answers "changed" otherwise. A block outside
    valid_kimi_block's bounds answers "bad keys".

    An `expect` item may also be {"prompt": {"rows": [str], "not_above":
    [str], "once": [str]}}: an answer to Codex, Grok or Antigravity is
    pressed only while the screen still ends in that very prompt, drawn whole
    for the request the row showed (prompt_still_shown), and answers
    "changed" otherwise. One outside valid_prompt's bounds answers "bad
    keys".

    An `expect` item may also be {"no_selector": {"typed": str}}: a reply's
    Enter is pressed only while the screen shows no selector or permission
    dialog, apart from the reply's own lines (shows_selector), and answers
    "changed" otherwise.

    keys may also carry `expect_more`, a list of {"text": str, "before":
    int}: each text must occur more times on the press-time screen than
    `before`, the count the Mac read before it pasted. A short reply such
    as "ok" is usually on screen already, so presence alone would confirm a
    paste that never landed. A malformed list answers "bad keys".
    """
    pane = valid_pane(request.get("pane"))
    # A server this process may not contact as its owner is not drivable.
    if pane is None or tmux_identity(pane["uid"]) is None:
        return {"ok": False, "error": "bad pane"}
    command = request.get("cmd")
    if command == "capture":
        return pane_view(pane) or {"ok": False, "error": "capture failed"}
    if command == "paste":
        text = request.get("text")
        if not isinstance(text, str):
            return {"ok": False, "error": "bad text"}
        # A reply pasted into a pane that now holds a shell or another agent
        # is text the Mac never meant there, so the target is re-read first.
        refused = target_refusal(request, pane, "bad target")
        if refused is not None:
            return refused
        # The local reply's form, verified live on all seven tools: the
        # bracket markers are sent explicitly and the text goes between them
        # with -r. paste-buffer -p would bracket only when the pane's app has
        # enabled the mode, which tmux 3.4 cannot report, and without -r tmux
        # turns every LF into CR, an Enter, so a multi-line reply would
        # submit line by line before the Mac ever checked the screen. No
        # Enter follows: the Mac decides separately whether to submit.
        # Stripping controls means the text itself can never carry ESC, so
        # it cannot close the paste early or open a sequence of its own.
        text = PASTE_STRIP.sub("", text)

        def step(args, data=None):
            done = tmux_run(pane, args, input=data)
            return done is not None and done.returncode == 0

        buffer = paste_buffer_name()
        close = ["send-keys", "-t", pane["id"], "-H"] + PASTE_END
        # Nothing has reached the pane yet, so this one says so: the Mac
        # reports it as nothing sent, where every later failure may have
        # left text in the composer.
        if not step(["load-buffer", "-b", buffer, "-"], text.encode("utf-8")):
            return {"sent": False, "reason": "load failed"}

        def failed():
            # Best effort: the paste has already failed, and a buffer left
            # behind holds the reply's text on the server.
            step(["delete-buffer", "-b", buffer])
            return {"sent": False, "reason": "send failed"}
        if not step(["send-keys", "-t", pane["id"], "-H"] + PASTE_START):
            return failed()
        if not step(["paste-buffer", "-r", "-d", "-b", buffer, "-t", pane["id"]]):
            # ESC[200~ is out, so close it whatever happened, or the pane's
            # app stays in paste mode and takes the next keys as text.
            step(close)
            return failed()
        if not step(close):
            return failed()
        return {"sent": True}
    keys, expect = request.get("keys"), request.get("expect") or []
    expect_more = request.get("expect_more", [])
    if not isinstance(keys, list) or not all(isinstance(k, str) for k in keys) \
            or not valid_expect(expect) or not valid_expect_more(expect_more):
        return {"ok": False, "error": "bad keys"}
    refused = target_refusal(request, pane, "bad keys")
    if refused is not None:
        return refused
    gap = request.get("gap", KEY_GAP_DEFAULT)
    if not isinstance(gap, (int, float)) or isinstance(gap, bool) or gap < 0:
        gap = KEY_GAP_DEFAULT
    gap = min(gap, KEY_GAP_MAX)
    if expect or expect_more:
        screen = pane_text(pane)
        if screen is None:
            return {"sent": False, "reason": "capture failed"}
        if not expectations_hold(screen, expect, expect_more):
            return {"sent": False, "reason": "changed"}
        # Read after the screen, so the last thing checked before the keys
        # is the tool's own record of which prompt is open.
        records = {"grok_events": grok_events_quiet, "codex_rollout": codex_rollout_as_read}
        if not all(records[name](entry[name], pane["uid"]) for entry in expect if isinstance(entry, dict)
                   for name in records if name in entry):
            return {"sent": False, "reason": "changed"}
    until = time.monotonic() + KEYS_SECONDS
    for index, key in enumerate(keys):
        if index:
            time.sleep(gap)
            if time.monotonic() > until:
                return {"sent": False, "reason": "too slow", "sent_count": index}
        done = tmux_run(pane, ["send-keys", "-t", pane["id"]] + tmux_key_args(key))
        if done is None or done.returncode != 0:
            return {"sent": False, "reason": "send failed", "sent_count": index}
    return {"sent": True}


# The hook relay. Remote bridge scripts post each hook to a Unix socket in
# the agent user's own home, ~/.swarmbar/hook.sock, and this relays it to
# every connected Mac over the ssh channel. File permissions replace the
# loopback token: the directory is 700 and the sockets 600, owned by the
# home's owner, so only that user and root can post or listen.
#
# Several helpers can run on one host, one per connected Mac, but a bridge
# connects to one socket. So per home the helper holding hook.lock is the
# owner: it serves hook.sock and broker.sock. Every other helper is a
# follower: it connects to broker.sock, relays what the owner sends it to
# its own Mac, and keeps trying the lock so it takes over when the owner
# exits.
#
# Running as root, the helper never creates, binds or changes anything in a
# user's home itself. Each of those steps runs in a child process started as
# the home's owner, and the child hands back only file descriptors.
# Done as root, a user could hardlink a root-owned file in as hook.lock for
# root to hand over, or swap ~/.swarmbar for a link between a check and a
# bind.
#
# Broker protocol, newline-delimited JSON over broker.sock:
#   owner -> follower:
#     a Mac event, verbatim, which the follower writes to its own Mac
#       unchanged: {"event": "hook", ...} or {"event": "hook_resolved", ...};
#     {"type": "held", "rid": str}, just before the hook event of a request
#       the owner is holding, so the follower knows which rows to clear if
#       the owner dies holding them;
#     {"type": "pending", "rids": [str]}, first on every connection: the
#       holds still open. Each is then replayed as "held" plus its hook
#       event, so a follower that reconnects can still answer it, and one
#       that missed a resolution while away can clear the row.
#   follower -> owner:
#     {"type": "reply", "rid": str, "body": {...}}, its Mac's hook_reply. The
#       first reply for a rid, from any Mac, answers it.
# Connecting is registering. There is no other handshake.
#
# Every hook event carries "held": true while the owner is holding that
# request for a decision, so a Mac shows Approve only when an answer can
# still land, and false when it was already answered {} (not holdable, a
# Grok refusal, unreadable Grok state, the hold cap). Replays carry true.

# The steps that act inside a home, as python source. Run as root, they run
# in a child started with `python3 -I -S -c STEP_SOURCE <step> <dir> <fd>`
# that is already the home's owner (uid, gid and its groups, umask 177), and
# hand back descriptors over the socketpair whose number is <fd>. Run as
# the owner, the same text is exec'd once into _STEPS and called
# in-process. Inline source, because under root the helper file is root's,
# mode 700, and the child cannot read it. exec, not fork, because a fork of
# this threaded process can deadlock in the child on any lock another
# thread held, and python 3.12 says so on stderr.
STEP_SOURCE = r'''
import base64
import errno
import fcntl
import hashlib
import json
import os
import shutil
import socket
import stat
import sys

HOOK_SOCKET = "hook.sock"
BROKER_SOCKET = "broker.sock"
HOOK_LOCK = "hook.lock"


class StepError(Exception):
    """A home whose sockets cannot be set up, with the reason."""


def step_prepare(directory, umask_lock):
    """~/.swarmbar (700, this user's own, never through a link) and its
    lock file. Returns [directory fd, lock fd]."""
    try:
        os.mkdir(directory, 0o700)
    except FileExistsError:
        pass
    dir_fd = os.open(directory, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
    try:
        info = os.fstat(dir_fd)
        if not stat.S_ISDIR(info.st_mode):
            raise StepError(".swarmbar is not a directory")
        if info.st_uid != os.geteuid():
            raise StepError(".swarmbar has another owner")
        if stat.S_IMODE(info.st_mode) != 0o700:
            os.fchmod(dir_fd, 0o700)
        lock_fd = os.open(HOOK_LOCK, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600,
                          dir_fd=dir_fd)
        lock = os.fstat(lock_fd)
        # A second link is someone else's file wearing this name.
        if not stat.S_ISREG(lock.st_mode) or lock.st_uid != os.geteuid() \
                or lock.st_nlink != 1:
            os.close(lock_fd)
            raise StepError("%s is not this user's own file" % HOOK_LOCK)
    except BaseException:
        os.close(dir_fd)
        raise
    return [dir_fd, lock_fd]


def step_bind(directory, umask_lock):
    """Removes whatever a crashed owner left and binds both sockets, 600 by
    umask: the child's was set when it started, and in-process it is set
    here under the lock, since a umask is process-wide. Returns
    [hook fd, broker fd], listening."""
    fds = []
    try:
        for name in (HOOK_SOCKET, BROKER_SOCKET):
            path = os.path.join(directory, name)
            try:
                os.unlink(path)
            except FileNotFoundError:
                pass
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                if umask_lock is None:
                    sock.bind(path)
                else:
                    with umask_lock:
                        previous = os.umask(0o177)
                        try:
                            sock.bind(path)
                        finally:
                            os.umask(previous)
                sock.listen(16)
            except BaseException:
                sock.close()
                raise
            fds.append(sock.detach())
    except BaseException:
        for fd in fds:
            os.close(fd)
        raise
    return fds


def step_connect(directory, umask_lock):
    """A connection to the owner's broker. Returns [fd]."""
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        sock.connect(os.path.join(directory, BROKER_SOCKET))
    except BaseException:
        sock.close()
        raise
    return [sock.detach()]


def step_clear(directory, umask_lock):
    """Removes the relay's own files from ~/.swarmbar (both sockets and the
    lock), then the directory itself once nothing else is in it. Never
    through a link, never a directory, and only in this user's own
    ~/.swarmbar. Anything else in it, such as a bridge script Undo has not
    removed, stays, and so does the directory, which is reported as an
    error so root never has to look inside the home to learn it. Returns
    [].

    Nothing goes while anyone holds the lock. That is a helper which has come
    since, and it would go on serving sockets that no agent could find."""
    try:
        dir_fd = os.open(directory, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
    except FileNotFoundError:
        return []
    lock_fd = None
    try:
        info = os.fstat(dir_fd)
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid():
            raise StepError(".swarmbar is not this user's own directory")
        try:
            lock_fd = os.open(HOOK_LOCK, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise StepError("another SwarmBar is using it")
        except OSError:
            # None there, or nothing a helper could have locked.
            pass
        for name in (HOOK_SOCKET, BROKER_SOCKET, HOOK_LOCK):
            try:
                entry = os.stat(name, dir_fd=dir_fd, follow_symlinks=False)
            except FileNotFoundError:
                continue
            if not stat.S_ISDIR(entry.st_mode):
                os.unlink(name, dir_fd=dir_fd)
        left = os.listdir(dir_fd)
    finally:
        os.close(dir_fd)
        if lock_fd is not None:
            os.close(lock_fd)
    if left:
        raise StepError("other files are still in it")
    os.rmdir(directory)
    return []


BY_KIND = {"prepare": step_prepare, "bind": step_bind, "connect": step_connect,
           "clear": step_clear}

BACKUP_SUFFIX = ".backup-swarmbar"
# A job is a few config files' worth of JSON. Past this the parent is not
# one this child should be listening to.
MAX_JOB_BYTES = 16 * 1024 * 1024


def refusal(error):
    return {"ok": False, "error": error}


def write_bytes(handle, data):
    """Replaces a file's bytes through an open handle, so the inode, and
    with it every hardlink, stays the one the user had."""
    handle.seek(0)
    handle.truncate()
    handle.write(data)
    handle.flush()
    os.fsync(handle.fileno())


class Refused(Exception):
    """A file job refused, with the error the response carries."""


DIRECTORY_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0)


def only_owner_can_write(info):
    """Whether nobody but the owner of `info` can write it. The one rule for
    the home check, the write walk and the probe's reads.

    Other-writable never passes. Group-writable passes only through a
    user-private group: Ubuntu's umask 002 makes a user's own directories
    775 under a group named for them, and refusing those would refuse the
    login user's own config. The group must be the owner's primary group,
    have no member but the owner, and be no one else's primary group.
    """
    mode = info.st_mode
    if mode & 0o002:
        return False
    if not mode & 0o020:
        return True
    try:
        import grp
        import pwd
        owner = pwd.getpwuid(info.st_uid)
        if info.st_gid != owner.pw_gid:
            return False
        if any(member != owner.pw_name for member in grp.getgrgid(info.st_gid).gr_mem):
            return False
        return not any(entry.pw_gid == info.st_gid and entry.pw_name != owner.pw_name
                       for entry in pwd.getpwall())
    except (ImportError, KeyError, OSError):
        return False


def checked_directory(fd):
    """A directory this user owns and nobody else can write, or Refused.
    Anything less and someone else decides what its names point at."""
    info = os.fstat(fd)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() \
            or not only_owner_can_write(info):
        os.close(fd)
        raise Refused("not allowed")
    return fd


def open_directory(name, parent_fd=None):
    try:
        if parent_fd is None:
            fd = os.open(name, DIRECTORY_FLAGS)
        else:
            fd = os.open(name, DIRECTORY_FLAGS, dir_fd=parent_fd)
    except OSError as error:
        if error.errno in (errno.ELOOP, errno.ENOTDIR):
            raise Refused("not allowed")
        raise
    return checked_directory(fd)


def walk_to_parent(job, create):
    """An fd on the directory that holds the target, reached from the home
    one component at a time with O_NOFOLLOW, every step checked by
    checked_directory. Nothing is resolved by path after the parent
    process checked the allowlist, so a link swapped in anywhere along
    the way refuses the job instead of steering it. With `create`, a
    missing directory is made 700 (~/.swarmbar must be 700 for the hook
    steps) and the mode set outright, since a umask would narrow it.
    Returns (fd, leaf name); None as fd when a directory is missing and
    `create` is false."""
    home, target = job["home"], job["target"]
    if not target.startswith(home.rstrip("/") + "/"):
        raise Refused("not allowed")
    parts = target[len(home.rstrip("/")) + 1:].split("/")
    fd = open_directory(home)
    try:
        for part in parts[:-1]:
            try:
                child = open_directory(part, fd)
            except FileNotFoundError:
                if not create:
                    os.close(fd)
                    return None, parts[-1]
                try:
                    os.mkdir(part, 0o700, dir_fd=fd)
                except FileExistsError:
                    pass
                child = os.open(part, DIRECTORY_FLAGS, dir_fd=fd)
                try:
                    os.fchmod(child, 0o700)
                except BaseException:
                    os.close(child)
                    raise
                child = checked_directory(child)
            os.close(fd)
            fd = child
    except BaseException:
        try:
            os.close(fd)
        except OSError:
            pass
        raise
    return fd, parts[-1]


def take_backup(parent_fd, leaf, current, mode):
    """The one-time backup beside the file: written from the bytes the hash
    just matched, through the directory fd, O_EXCL and O_NOFOLLOW, with the
    original's mode. One already there is kept, since it is the file as it
    was before SwarmBar first changed it, but only when it is this user's
    own regular file. Returns the backup's name."""
    name = leaf + BACKUP_SUFFIX
    try:
        info = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        info = None
    if info is not None:
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
            raise Refused("backup path is not a file")
        return name
    try:
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600,
                     dir_fd=parent_fd)
    except FileExistsError:
        raise Refused("backup path is not a file")
    with os.fdopen(fd, "wb") as handle:
        try:
            handle.write(current)
            handle.flush()
            os.fsync(fd)
            os.fchmod(fd, mode)
        except BaseException:
            try:
                os.unlink(name, dir_fd=parent_fd)
            except OSError:
                pass
            raise
    return name


def drop_backup(parent_fd, leaf):
    """Takes away the backup that earlier versions left beside one of
    SwarmBar's own files when they replaced it. It is only their old script,
    and with the file itself gone nothing would come back for it. Never what
    is not a file of this user's, and never a reason for the file to stay."""
    name = leaf + BACKUP_SUFFIX
    try:
        info = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
        if stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid():
            os.unlink(name, dir_fd=parent_fd)
    except OSError:
        pass


def file_write(job):
    """The write half of write_file, run as the home's owner.

    Root never opens a path in a user's home: as root this runs in a child
    that already is the owner. The parent checked the allowlist; this
    checks the path still resolves where it did, walks to it by descriptor
    (walk_to_parent), and refuses a file that is not this user's own, which
    is what a hardlink to someone else's file looks like. A second link to
    the user's own file is fine: that is how profiles share one config.
    Then the precondition hash, the backup where the job wants one, and the
    write in place.
    """
    try:
        return write_checked(job)
    except Refused as refused:
        return refusal(str(refused))


def write_checked(job):
    path, target = job["path"], job["target"]
    if os.path.realpath(path) != target:
        return refusal("not allowed")
    data = base64.b64decode(job["content_b64"])
    expect = job["expect_sha256"]
    try:
        parent_fd, leaf = walk_to_parent(job, create=expect == "absent")
    except OSError as error:
        return refusal("cannot open: %s" % (error.strerror or error))
    if parent_fd is None:
        return refusal("changed")
    try:
        try:
            fd = os.open(leaf, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent_fd)
        except FileNotFoundError:
            return create_file(job, data, parent_fd, leaf)
        except OSError as error:
            if error.errno == errno.ELOOP:
                return refusal("not allowed")
            return refusal("cannot open: %s" % (error.strerror or error))
        with os.fdopen(fd, "r+b") as handle:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
                return refusal("not allowed")
            current = handle.read()
            if expect == "absent" or hashlib.sha256(current).hexdigest() != expect:
                return refusal("changed")
            backup = None
            if job["backup"]:
                try:
                    backup = take_backup(parent_fd, leaf, current, stat.S_IMODE(info.st_mode))
                except OSError as error:
                    return refusal("cannot back up: %s" % (error.strerror or error))
                backup = os.path.join(os.path.dirname(target), backup)
            try:
                write_bytes(handle, data)
            except Exception as error:
                # The bytes the hash just matched, which are the backup's when
                # this call took it. An older backup would also undo whatever
                # the user changed since, so it is not the one written back.
                try:
                    write_bytes(handle, current)
                    restored = "restored"
                except Exception:
                    restored = "not restored" + (", the backup is at %s" % backup if backup else "")
                return refusal("write failed: %s; %s"
                               % (getattr(error, "strerror", None) or error, restored))
        return {"ok": True, "written": True, "backup": backup}
    finally:
        os.close(parent_fd)


def create_file(job, data, parent_fd, leaf):
    """A file the plan expected to be absent. O_EXCL makes "absent" hold at
    the moment of creation, and the mode is set outright since a umask
    would otherwise narrow it."""
    if job["expect_sha256"] != "absent":
        return refusal("changed")
    mode = job["mode"]
    try:
        fd = os.open(leaf, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode,
                     dir_fd=parent_fd)
    except FileExistsError:
        return refusal("changed")
    except OSError as error:
        if error.errno == errno.ELOOP:
            return refusal("not allowed")
        return refusal("cannot create: %s" % (error.strerror or error))
    with os.fdopen(fd, "wb") as handle:
        try:
            os.fchmod(fd, mode)
            write_bytes(handle, data)
        except Exception as error:
            try:
                os.unlink(leaf, dir_fd=parent_fd)
            except OSError:
                pass
            return refusal("write failed: %s" % (getattr(error, "strerror", None) or error))
    return {"ok": True, "written": True, "backup": None}


def file_remove(job):
    """The remove half of remove_file, run as the home's owner and reached
    the same way as a write. Already gone counts as done, so undo can run
    twice."""
    path, target = job["path"], job["target"]
    if os.path.realpath(path) != target:
        return refusal("not allowed")
    try:
        parent_fd, leaf = walk_to_parent(job, create=False)
    except Refused as refused:
        return refusal(str(refused))
    except OSError as error:
        return refusal("cannot open: %s" % (error.strerror or error))
    if parent_fd is None:
        return {"ok": True, "removed": False}
    try:
        try:
            info = os.stat(leaf, dir_fd=parent_fd, follow_symlinks=False)
            if not stat.S_ISREG(info.st_mode):
                return refusal("not allowed")
        except FileNotFoundError:
            pass
        # First, so a run cut short here leaves the file, which the next one
        # finds, and not the backup, which none would.
        drop_backup(parent_fd, leaf)
        try:
            os.unlink(leaf, dir_fd=parent_fd)
        except FileNotFoundError:
            return {"ok": True, "removed": False}
        except OSError as error:
            return refusal("cannot remove: %s" % (error.strerror or error))
        return {"ok": True, "removed": True}
    finally:
        os.close(parent_fd)


FILE_BY_KIND = {"write": file_write, "remove": file_remove}


def read_job(channel):
    """The job the parent sends, behind its length in eight bytes (as_job in
    the helper), so that nothing here waits to see the stream end. macOS
    has a blocked reader miss that a few times in a hundred thousand: the
    child sat with a whole job in hand until the write was given up."""
    with channel.makefile("rb") as pipe:
        size = int.from_bytes(pipe.read(8), "big")
        if size > MAX_JOB_BYTES:
            raise StepError("job too large")
        job = pipe.read(size)
    if len(job) < size or not size:
        raise StepError("job cut short")
    return json.loads(job.decode("utf-8"))


def run_child(argv):
    """The child's whole life: one step, its descriptors, its file result
    or its error back to the parent, and nothing on any standard stream."""
    channel = socket.socket(fileno=int(argv[3]))
    try:
        work = FILE_BY_KIND.get(argv[1])
        if work is not None:
            channel.sendall(json.dumps(work(read_job(channel))).encode("utf-8"))
            return
        step = BY_KIND.get(argv[1])
        if step is None:
            raise StepError("unknown step")
        socket.send_fds(channel, [b"ok"], step(argv[2], None))
    except Exception as error:
        text = getattr(error, "strerror", None) or str(error)
        try:
            channel.sendall(("error:" + text).encode("utf-8", "replace"))
        except OSError:
            pass


if __name__ == "__main__" and len(sys.argv) == 4:
    run_child(sys.argv)
'''

_STEPS = {"__name__": "swarmbar_steps"}
exec(compile(STEP_SOURCE, "<swarmbar-steps>", "exec"), _STEPS)
STEP_BY_KIND = _STEPS["BY_KIND"]
StepError = _STEPS["StepError"]
only_owner_can_write = _STEPS["only_owner_can_write"]


HOOK_DIR = ".swarmbar"
HOOK_SOCKET = _STEPS["HOOK_SOCKET"]
BROKER_SOCKET = _STEPS["BROKER_SOCKET"]
HOOK_LOCK = _STEPS["HOOK_LOCK"]
BACKUP_SUFFIX = _STEPS["BACKUP_SUFFIX"]

# A home with any of these installed is a hook home and gets a socket.
HOOK_MARKERS = (
    HOOK_DIR + "/swarmbar-remote-hook.sh",
    HOOK_DIR + "/swarmbar-remote-kimi-hook.sh",
    ".config/opencode/plugins/swarmbar-remote.js",
)

# Larger bodies are answered {} and never forwarded. A hook payload is a
# tool call; this is far past any real one.
MAX_HOOK_BODY = 256 * 1024
# An oversized body up to this is read and discarded, so its client gets the
# {} rather than a broken pipe mid-send. Past it the connection just closes.
MAX_HOOK_DRAIN = 4 * 1024 * 1024
# A body may come in chunks, and each is a few lines of python to take
# whatever is in it: 256 KB a byte at a time, from as many connections as one
# home may have, kept every thread here waiting for minutes. A client sends
# one chunk for each write it makes, and what follows the last is a handful
# of header lines that are read and forgotten.
MAX_HOOK_CHUNKS = 1024
MAX_HOOK_TRAILERS = 16
# A held request gives up just inside the bridge's own curl -m 350, so the
# agent hears {} rather than a dropped connection.
HOLD_SECONDS = 345
# How long this helper's Mac may go unheard before it no longer counts as
# able to answer. The Mac polls every 10 s, so this is three missed polls
# and some slack for a slow snapshot. Only stdin EOF says a Mac is gone,
# and a sleeping laptop or a changed network never sends one: sshd keeps
# the session until TCP keepalive gives up, about two hours by default.
# Until then every hold would wait out HOLD_SECONDS with nobody to answer
# it, stalling each Claude Code and OpenCode prompt on the host for six
# minutes. A Mac that is wrongly taken for quiet costs nothing worse than
# the agent showing its own prompt.
MAC_QUIET_SECONDS = 45
# Holds per home at once. Past it a request is answered {} at once.
MAX_HOLDS = 32
# How often a hold checks that its client is still there.
HOLD_POLL_SECONDS = 0.5
# How often a follower whose owner has gone tries the lock.
LOCK_RETRY_SECONDS = 2.0
# How long a server's loop can take to notice that it is to end.
SERVE_POLL_SECONDS = 0.5
# How long that is waited for, for a home that is taken down. Nothing holds an
# honest one up, but a home's owner can: their own step made the socket, and
# another process of theirs that has it too can take the connection a loop
# was about to, which leaves the loop waiting for the next. A helper that
# waited with it would keep the lock of every home it had yet to let go of.
STOP_SECONDS = 2
# The peer and its ancestors, at most this many names.
PEER_DEPTH = 8
# A process name is a file name, at most 255 bytes. A longer one is a
# process's own argv0, which its user chooses, and is left out of the
# chain: no agent's name is that long, and every name rides each event.
PEER_NAME_MAX = 255
# The whole decision to hold, peer lookup and Grok checks together, runs on
# a thread given this long. Grok counts a hook that takes about 3 seconds as
# consent, so a decision that is late is a refusal, answered {}.
DECIDE_SECONDS = 1.5
PEER_PS_TIMEOUT = 1
# A process_start token: clock ticks on Linux, an lstart date on Darwin.
AGENT_START_MAX = 64
# Reading the request itself. A client that connects and says nothing must
# not hold a thread forever.
HOOK_READ_TIMEOUT = 10
# A follower that stops reading is dropped rather than allowed to stall
# the owner's broadcasts.
BROKER_SEND_TIMEOUT = 2
# What a follower sends its owner is replies: the id of a request and the
# decision for it. Anyone who can reach a home's broker can send it what they
# like, so a longer line is never parsed and ends the connection.
MAX_REPLY_LINE = 64 * 1024
# What a follower takes from its broker for one hook event, which may be the
# home's own user rather than another helper, so nothing it relays may be
# bigger than a home's own socket would take: a rid as the owner makes one
# (uuid4().hex, with room to spare), an account no longer than http.server
# lets a header line run, and a whole event line no longer than the most an
# owner sends for a body at MAX_HOOK_BODY, which python's escaping can grow
# to six bytes for each one read. For one event line past 4 MB the Mac goes
# without the event, and an older one drops its whole channel, every home's
# holds with it. A longer line from the broker is never parsed: it ends the
# connection.
RELAYED_RID = re.compile(r"^[0-9A-Za-z_-]{1,64}$")
HOOK_HEADER_MAX = 65536
MAX_RELAYED_EVENT = 2 * 1024 * 1024
# The request line and headers of one hook request together. http.server
# takes a hundred header lines of 64 KB, and joins folded ones into a single
# header as long as all of them.
HOOK_HEAD_MAX = 2 * HOOK_HEADER_MAX
# What the Mac's JSON readers take of a hook's body. python reads and writes
# more: NaN and the infinities, integers of any length, nesting past 512. A
# line holding one is refused whole over there, so the request in it would
# be held with nobody told of it, and any user can send one. Both limits are
# well inside the Mac's and far past any tool call.
MAC_JSON_DEPTH = 256
MAC_INT_LIMIT = 10 ** 100
# Events for this helper's Mac wait for the one writer thread, at most this
# many and this many bytes of them. A Mac that stops reading costs dropped
# events, never a stalled request: a held request whose event is dropped is
# answered {} at once.
EMIT_QUEUE_SIZE = 4096
EMIT_QUEUE_BYTES = 32 * 1024 * 1024
# One root helper serves every home's sockets, and any user can opt their
# home in with a marker file, so each home gets a fixed share of what that
# process has: connections served at once on its hook socket (a hold is
# one, and MAX_HOLDS bounds those) and its broker (one per other helper
# following it), the time a whole hook request may take to arrive, and
# events waiting for this helper's Mac. Past a budget a connection is
# closed at once without an answer, and an event is dropped, so one home's
# owner never silences another home's hooks.
MAX_HOOK_CONNECTIONS = 64
MAX_FOLLOWERS = 8
HOOK_REQUEST_SECONDS = 10
EMIT_HOME_SHARE = 512
EMIT_HOME_BYTES = 4 * 1024 * 1024
# What one home may send over time, by its socket and by a broker alike. A
# share of the queue bounds only what waits, and a Mac that reads as fast as
# it is written to keeps nothing waiting, so a home posting events in a loop
# reached the Mac at full speed, where one budget serves the whole host, and
# took every other home's held requests down with the connection. Each home
# draws on a bucket of events and one of bytes that fill at a steady rate up
# to a burst. Bytes are counted as they come, headers and all, and again as
# they go, since the line to the Mac can be six times as long.
#
# The numbers sit past anything honest. Kimi Code and BearCode fire most
# often, once for a tool call and three times for one that asks first:
# twenty agents in one home, each starting eight that ask in the same
# instant, are 480 events, and each finishing three a second without a pause
# is 60 a second. A body is text a model wrote, a few hundred bytes a second
# from each agent, and the byte burst takes fifteen at MAX_HOOK_BODY, in and
# out.
HOME_EVENT_BURST = 512
HOME_EVENTS_PER_SECOND = 64
HOME_BYTE_BURST = 8 * 1024 * 1024
HOME_BYTES_PER_SECOND = 1024 * 1024
# And what one home's sockets may have of this process's time, in processor
# seconds. python runs one thread at a time. Bytes that are cheap to send can
# be dear to take, nested lists or a million blank lines above all, and with
# one home's threads busy a snapshot waits its turn after each file it looks
# at, until the Mac gives up on the helper every home shares. So a home pays
# for the time its own threads take, whatever took it, and one that owes is
# not heard until it has paid. What its broker or a follower sends is left
# unread meanwhile. Its agents are not kept waiting, since Grok takes a hook
# that runs past 3 seconds for consent: their connections are closed, or
# answered {}, at once, and each shows its own prompt.
#
# An event costs about a fifth of a millisecond, and one that asks, whose
# process and all above it are looked up, up to twenty-five on macOS, where
# that is a ps for each. Those 480 are four and a half seconds at the most,
# and what twenty agents send in an ordinary minute is a small part of one.
HOME_WORK_BURST = 5
HOME_WORK_PER_SECOND = 0.2
# A debt smaller than this many seconds is left to grow, so that a broker at
# its home's limit waits now and then rather than after every line.
MIN_REST_SECONDS = 0.05
# Closing a connection takes a little time too, and a home's owner can make
# them without end. One is closed each this many seconds, which with sixteen
# waiting to be accepted still keeps none of them long.
REFUSAL_SECONDS = 0.02
# How long a request waits for its home's others to be gone through. Past it
# the request is answered {}, with time left in Grok's 3 seconds for the
# decision that would have followed.
TURN_SECONDS = 1
# Decisions to hold (permission_check) running at once for one home. A
# decision answered {} at DECIDE_SECONDS cannot be stopped, so its thread
# runs on, and it counts here until it really ends: past this share a
# PermissionRequest is answered {} with no decision started, and one home's
# slow Grok state never piles up threads in the process every home shares.
MAX_DECIDING = 8
# sun_path is 104 bytes on Darwin and 108 on Linux, NUL included.
MAX_SOCKET_PATH = 103
# None runs each home step in a child exactly when running as root. True runs
# the child path as an ordinary user, for tests; SWARMBAR_HELPER_STEP_CHILD=1
# sets it for a whole helper process, never a root one (pin_root_path runs
# only after this is read).
STEP_CHILD = True if os.environ.get("SWARMBAR_HELPER_STEP_CHILD") == "1" \
    and os.geteuid() != 0 else None
# A step child that has not answered by then is killed.
USER_STEP_SECONDS = 5
# ~/.grok/active_sessions.json past this counts as Grok unread. It holds a
# few hundred bytes for each open session. Every request that might be held
# has it parsed anew, which holds up every home's threads for as long as that
# takes, and its owner chooses what is in it.
GROK_INDEX_MAX_BYTES = 512 * 1024
# Entries of ~/.grok/sessions looked at before the session counts as Grok
# unexamined. Grok makes one per working directory; past this the listing
# is one user's input sized to slow the decision every home waits behind.
GROK_SESSION_DIRS_MAX = 4096

HOOK_PATH = re.compile(r"^/hook/([A-Za-z0-9_]+)$")
GROK_SESSION_KEYS = ("id", "session_id", "sessionId", "sessionID")

# os.umask is process-wide. Binding under a tight umask creates each socket
# 600 from the start, with no chmod by path afterwards. A step child starts
# with that umask and needs no lock.
_UMASK_LOCK = threading.Lock()


def peer_names(peer):
    """A peer chain as events carry it: strings no longer than
    PEER_NAME_MAX, at most PEER_DEPTH of them. Anything else is left out,
    which never makes a name an agent's."""
    if not isinstance(peer, list):
        return []
    return [name for name in peer
            if isinstance(name, str) and len(name) <= PEER_NAME_MAX][:PEER_DEPTH]


def nearest_agent(peer):
    """The first agent walking up from the client: the one that ran the hook."""
    for name in peer:
        if name in AGENT_COMMANDS:
            return name
    return None


def is_holdable(event, peer):
    """Whether a hook may be held for a decision from a Mac, by its peer.

    Only Claude Code answers through its hook response, so only its
    PermissionRequest is held. Grok imports Claude-compatible hooks and
    reaches this same socket with the same script, but Grok 0.2.118 treats
    a hook that times out as consent, so a held Grok prompt is an approved
    one. A chain containing grok is answered at once, and so is one that
    does not prove claude, or whose nearest agent is another one, since the
    agent that ran the hook is the one waiting on it. OpenCode's event comes
    only from SwarmBar's own plugin, which holds on purpose.
    """
    if event == "OpenCodePermission":
        return True
    return (event == "PermissionRequest" and "claude" in peer and "grok" not in peer
            and nearest_agent(peer) == "claude")


def names_session(value, session_id):
    """Whether parsed JSON names a session: as a bare string in a list, as a
    key, or under one of GROK_SESSION_KEYS, at any depth. Broader than the
    file's shape needs, which only ever refuses more."""
    level = [value]
    while level:
        inner = []
        for item in level:
            if isinstance(item, dict):
                if session_id in item or any(item.get(key) == session_id for key in GROK_SESSION_KEYS):
                    return True
                inner.extend(item.values())
            elif isinstance(item, list):
                if session_id in item:
                    return True
                inner.extend(item)
        level = inner
    return False


def index_names(data, session_id, turn):
    """Whether active_sessions.json, as read, names a session. One that is
    not JSON counts as if it did. `turn` is held while it is gone through,
    so that however many of a home's requests ask at once, they have one
    thread of this process between them."""
    with turn:
        try:
            return names_session(loads_untrusted(data.decode("utf-8")), session_id)
        except (ValueError, RecursionError):
            return True


def grok_session(home, session_id, turn=contextlib.nullcontext()):
    """Whether a session might be Grok's, mirroring HookServer.originTool:
    named in ~/.grok/active_sessions.json, or a ~/.grok/sessions/*/<id>
    directory. A session id that cannot be checked, or Grok state that
    exists but cannot be read, counts as Grok: the cost is one prompt
    answered in the terminal, where the other mistake approves it. `turn` is
    for index_names."""
    if not isinstance(session_id, str) or not session_id or "/" in session_id \
            or "\0" in session_id or session_id in (".", ".."):
        return True
    foreign = cross_user(home)
    if foreign is not None:
        return grok_session_walked(resolved_home(home), foreign, session_id, turn)
    grok = os.path.join(home, ".grok")
    try:
        # Not followed, and never blocking on a FIFO: this may run as root
        # on a path the user controls.
        fd = os.open(os.path.join(grok, "active_sessions.json"),
                     os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        fd = None
    except OSError:
        return True
    if fd is not None:
        try:
            info = os.fstat(fd)
            if not stat_module.S_ISREG(info.st_mode) or info.st_size > GROK_INDEX_MAX_BYTES:
                return True
            data = os.read(fd, GROK_INDEX_MAX_BYTES + 1)
        except OSError:
            return True
        finally:
            os.close(fd)
        if index_names(data, session_id, turn):
            return True
    sessions = os.path.join(grok, "sessions")
    try:
        directories = session_dir_names(sessions)
    except FileNotFoundError:
        return False
    except OSError:
        return True
    if directories is None:
        return True
    # lexists, like the Swift fileExists: any entry by that name counts,
    # even a dangling link.
    return any(os.path.lexists(os.path.join(sessions, name, session_id))
               for name in directories)


def session_dir_names(directory):
    """Names in ~/.grok/sessions (a path or a descriptor), or None when
    there are more than GROK_SESSION_DIRS_MAX: the rest are never read, and
    the session counts as Grok. Raises OSError as os.scandir does."""
    names = []
    with os.scandir(directory) as entries:
        for entry in entries:
            if len(names) >= GROK_SESSION_DIRS_MAX:
                return None
            names.append(entry.name)
    return names


def grok_dir_parts(real_home, uid):
    """The components from `real_home` down to that user's Grok directory:
    [".grok"], or, when ~/.grok is that user's link, the path its text
    names. Nothing is followed to find it: the link is read, never looked
    through, so where it leads cannot change how soon the hook is answered.
    The text must name a place inside the home without "..", and the walk
    of it (owned_dir_fd) then follows no further link and passes only
    directories the user owns. Anything else raises NotShipped, which
    counts as Grok, as before.

    Lexical on purpose: without "..", and with no link on the way (the
    walk refuses one), the path the text names is the path the kernel
    would resolve, so nothing outside the home is ever touched."""
    fd = os.open(real_home, DIRECTORY_FLAGS)
    try:
        if os.fstat(fd).st_uid != uid:
            raise NotShipped(errno.EPERM, "not its home's owner's own")
        info = os.stat(".grok", dir_fd=fd, follow_symlinks=False)
        if not stat_module.S_ISLNK(info.st_mode):
            return [".grok"]
        if info.st_uid != uid:
            raise NotShipped(errno.EPERM, "not its home's owner's own")
        target = os.readlink(".grok", dir_fd=fd)
    finally:
        os.close(fd)
    if not target.startswith("/"):
        target = real_home.rstrip("/") + "/" + target
    parts = [part for part in target.split("/") if part not in ("", ".")]
    if ".." in parts:
        raise NotShipped(errno.EPERM, "leads outside its home")
    path = "/" + "/".join(parts)
    if not inside(path, real_home):
        raise NotShipped(errno.EPERM, "leads outside its home")
    return path[len(real_home.rstrip("/")) + 1:].split("/")


def grok_session_walked(real_home, uid, session_id, turn):
    """grok_session for another user's home, run as root: every path is
    reached from the home down with no link followed, through directories
    that user owns. Their link to a directory only root can search is
    never looked through, so whether a name exists there cannot change the
    answer, or how soon it comes. Grok state that is there but not plainly
    theirs counts as Grok, as unreadable state does.

    A ~/.grok that is a link to elsewhere in the same home (a dotfiles
    checkout) is read where it points, so that user's Claude sessions still
    get held approvals: see grok_dir_parts."""
    try:
        grok = owned_dir_fd(real_home, uid, grok_dir_parts(real_home, uid))
    except FileNotFoundError:
        return False
    except OSError:
        return True
    try:
        try:
            fd = os.open("active_sessions.json", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                         dir_fd=grok)
        except FileNotFoundError:
            fd = None
        except OSError:
            return True
        if fd is not None:
            try:
                info = os.fstat(fd)
                if not stat_module.S_ISREG(info.st_mode) or info.st_uid != uid \
                        or info.st_size > GROK_INDEX_MAX_BYTES:
                    return True
                data = os.read(fd, GROK_INDEX_MAX_BYTES + 1)
            except OSError:
                return True
            finally:
                os.close(fd)
            if index_names(data, session_id, turn):
                return True
        try:
            sessions = os.open("sessions", DIRECTORY_FLAGS, dir_fd=grok)
        except FileNotFoundError:
            return False
        except OSError:
            return True
        try:
            if os.fstat(sessions).st_uid != uid:
                return True
            names = session_dir_names(sessions)
        except OSError:
            return True
        if names is None:
            return True
        try:
            for name in names:
                try:
                    directory = os.open(name, DIRECTORY_FLAGS, dir_fd=sessions)
                except OSError:
                    continue
                try:
                    # Any entry by that name counts, even a dangling link,
                    # as lexists does for the user's own home.
                    os.stat(session_id, dir_fd=directory, follow_symlinks=False)
                    return True
                except OSError:
                    pass
                finally:
                    os.close(directory)
            return False
        finally:
            os.close(sessions)
    finally:
        os.close(grok)


def peer_pid(sock):
    """The pid of the process on the other end of a Unix socket, or None."""
    try:
        if hasattr(socket, "SO_PEERCRED"):
            size = struct.calcsize("3i")
            pid, _, _ = struct.unpack(
                "3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, size))
            return pid or None
        if platform.system() == "Darwin":
            # SOL_LOCAL is 0 and LOCAL_PEERPID 0x002; python names neither.
            return struct.unpack("i", sock.getsockopt(0, 0x002, 4))[0] or None
    except (OSError, struct.error):
        return None
    return None


def peer_uid(sock):
    """The uid on the other end of a Unix socket, or None."""
    try:
        if hasattr(socket, "SO_PEERCRED"):
            size = struct.calcsize("3i")
            _, uid, _ = struct.unpack(
                "3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, size))
            return uid
        if platform.system() == "Darwin":
            # LOCAL_PEERCRED (0x001 at SOL_LOCAL) is a struct xucred:
            # u_int cr_version, uid_t cr_uid, short cr_ngroups, gid_t[16].
            raw = sock.getsockopt(0, 0x001, 76)
            return struct.unpack_from("=II", raw, 0)[1]
    except (OSError, struct.error):
        return None
    return None


def peer_chain(sock):
    """Names of the peer process and its ancestors, nearest first.

    Each name is resolved the way the process table resolves one, so an
    agent started by absolute path on Darwin, whose comm is truncated, still
    reads as the agent. Anything else keeps its raw comm. Any failure is an
    empty list, which is never held. Tests replace this.
    """
    return [process_label(row) for _, row in peer_walk(sock)]


def peer_agent(sock):
    """The Kimi Code or BearCode process that ran the hook on the other end
    of `sock`, as {"pid", "name", "start"}, or None.

    Their processes are told apart only by working directory, so a Mac that
    answers a session by keystrokes must aim at the process the session's
    own prompt came from, not at whichever one shares its directory: that
    once typed a dead session's Approve into a live one's prompt. The
    bridge is a child of the agent that ran the hook and is still waiting
    on this socket, so the nearest agent above it is that process. Only
    the nearest: a Kimi further up the chain did not run this hook. Its
    start time goes with it, so a pid handed to a new process later is
    never taken for it. Tests replace this.
    """
    for pid, row in peer_walk(sock):
        name = agent_name(row)
        if name is None:
            continue
        if name not in KIMI_AGENTS:
            return None
        start = process_start(pid)
        return {"pid": pid, "name": name, "start": start} if start else None
    return None


def valid_agent(agent):
    """A relayed hook's agent process as peer_agent shapes it, or None. A
    follower's broker may be the home's own user, so its word is taken
    only in this shape."""
    if not isinstance(agent, dict):
        return None
    pid, name, start = agent.get("pid"), agent.get("name"), agent.get("start")
    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 1 \
            or not isinstance(name, str) or name not in KIMI_AGENTS \
            or not isinstance(start, str) or not start or len(start) > AGENT_START_MAX:
        return None
    return {"pid": pid, "name": name, "start": start}


def home_agent(agent, uid):
    """`agent` as valid_agent shapes it, but only while this helper itself
    sees that pid running as `uid`, the home's owner, as the agent `name`,
    with the start token `start`. None otherwise, and when any of it cannot
    be read.

    A follower's broker may be the home's own user, and a pid and start
    token of anyone's process are readable by everyone on the host. Taken
    on its word, that user could name another account's, or root's, Kimi
    process beside a request of their own, and the Mac would aim Approve
    at that process's pane. The start token is read after the table, so a
    pid handed to a new process in between does not pass either."""
    agent = valid_agent(agent)
    if agent is None or isinstance(uid, bool) or not isinstance(uid, int):
        return None
    try:
        row = process_row(agent["pid"], PEER_PS_TIMEOUT, uid)
    except (OSError, subprocess.SubprocessError):
        return None
    if row is None or row["uid"] != uid or agent_name(row) != agent["name"]:
        return None
    if process_start(agent["pid"]) != agent["start"]:
        return None
    return agent


def peer_walk(sock):
    """[(pid, row)] for the peer of a Unix socket and its ancestors, nearest
    first and at most PEER_DEPTH of them, each a process_row. Only these are
    asked for, one after another, so how many processes the host runs, and
    how long anybody makes their arguments, cannot make a decision late.
    An empty list when any of them could not be looked at: a chain cut
    short could leave out the Grok further up, which must never be held."""
    pid = peer_pid(sock)
    if not pid:
        return []
    deadline = time.monotonic() + PEER_PS_TIMEOUT
    walk, seen, uid = [], set(), peer_uid(sock)
    try:
        while pid > 0 and pid not in seen and len(walk) < PEER_DEPTH:
            row = process_row(pid, deadline - time.monotonic(), uid)
            if row is None:
                break
            seen.add(pid)
            walk.append((pid, row))
            pid = row["ppid"]
    except (OSError, subprocess.SubprocessError):
        return []
    return walk


def process_row(pid, seconds, charge):
    """One process as parse_ps gives it (pid, ppid, uid, raw, comm, args cut
    to ARGS_MAX), or None when there is no such process to be seen. Raises
    OSError or SubprocessError when it could not be looked at in `seconds`.
    `charge` is the user a ps that never ends is counted against. On Linux
    a read of its arguments that never ends counts against whoever started
    the process."""
    if seconds <= 0:
        raise subprocess.TimeoutExpired("ps", seconds)
    if platform.system() != "Darwin":
        try:
            stat = proc_bytes(pid, "stat", 4096)
            status = proc_bytes(pid, "status", 16384)
        except OSError as error:
            if error.errno in NOT_THERE:
                return None
            raise
        # comm sits in parentheses and may hold spaces or a ")" itself.
        raw = stat[stat.find(b"(") + 1:stat.rfind(b")")].decode("utf-8", "replace")
        uids = [line.split() for line in status.split(b"\n") if line.startswith(b"Uid:")]
        try:
            # Real, effective, saved, fs. ps prints the effective one.
            ppid, started_by, uid = (int(stat[stat.rfind(b")") + 1:].split()[1]),
                                     int(uids[0][1]), int(uids[0][2]))
        except (IndexError, ValueError):
            raise subprocess.SubprocessError("/proc did not describe process %d" % pid)
        args = look_for((started_by, "process"), lambda: proc_arguments(pid), seconds)
        if args is None:
            raise subprocess.SubprocessError("could not read the arguments of process %d" % pid)
        return {"pid": pid, "ppid": ppid, "uid": uid, "raw": raw, "comm": raw.split("/")[-1],
                "args": args}
    done = run_command(["ps", "-ww", "-o", "pid=,ppid=,uid=,user=,tty=,comm=,args=", "-p", str(pid)],
                       timeout=seconds, line_limit=ARGS_MAX, charge=charge)
    rows = [row for row in parse_ps(done.stdout.decode("utf-8", "replace")) if row["pid"] == pid]
    if done.returncode != 0 and (done.stdout or done.stderr) or len(rows) > 1:
        raise subprocess.SubprocessError("ps did not describe process %d" % pid)
    return rows[0] if rows else None


def process_label(row):
    """An agent's resolved name, else the comm basename. Darwin cuts comm,
    a full path, to 16 characters, so a comm that is a strict prefix of
    argv0 is a truncated one and argv0's basename names it instead."""
    name = agent_name(row)
    if name:
        return name
    argv0 = row["args"].split(None, 1)[0] if row["args"] else ""
    if argv0 != row["raw"] and argv0.startswith(row["raw"]):
        return argv0.split("/")[-1]
    return row["comm"].lstrip("-") or "?"


def bounded(work, seconds, default):
    """work() on a daemon thread, or `default` when it raises or has not
    finished in `seconds`. A late result is discarded."""
    result = []

    def run():
        try:
            result.append(work())
        except Exception:
            pass
    thread = threading.Thread(target=run, name="swarmbar-bounded")
    thread.daemon = True
    thread.start()
    thread.join(seconds)
    return result[0] if result else default


def hook_homes():
    """Homes with a remote bridge installed, in home_dirs order. Whatever
    one home's tree makes the look raise costs that home its hub, never
    every other home theirs."""
    found = []
    for home in home_dirs():
        try:
            marked = has_bridge_marker(home)
        except Exception:
            marked = False
        if marked:
            found.append(home)
    return found


def has_bridge_marker(home):
    """Whether one of HOOK_MARKERS is a regular file in `home`, opened the
    way the snapshot opens files there (shipped_opener): in another user's
    home, never through a link out of it and only their own file. A marker
    they linked to a path only root can see is no marker, whether or not
    that path exists."""
    opener = shipped_opener(home)
    for marker in HOOK_MARKERS:
        try:
            fd = opener(os.path.join(home, marker), os.O_RDONLY)
        except OSError:
            continue
        os.close(fd)
        return True
    return False


class HookHomeError(Exception):
    """A home whose hook socket cannot be served, with the reason."""


def error_text(error):
    return getattr(error, "strerror", None) or str(error)


# The most of somebody else's words that is passed on.
WORDS_MAX = 1000


def inert(text):
    """`text` as it may be shown to a person, on a terminal above all: cut
    to WORDS_MAX characters, and every one that is not printable (ESC and
    the other controls, line breaks, the marks that reorder text) spelled
    out as its escape, so it can be read but does nothing."""
    shown = "".join(c if c.isprintable() else c.encode("unicode_escape").decode("ascii")
                    for c in text[:WORDS_MAX])
    return shown + ("..." if len(text) > WORDS_MAX else "")


def supplementary_groups(user, gid):
    """The owner's groups, always passed to the child: left out, it would
    keep root's."""
    try:
        groups = os.getgrouplist(user, gid)
    except (OSError, KeyError, TypeError):
        groups = [gid]
    try:
        limit = os.sysconf("SC_NGROUPS_MAX")
    except (OSError, ValueError):
        limit = 16
    return groups[:max(limit, 1)]


# What step children are counted as when they cannot be reaped (kill_child).
STEP_NAME = "step"


def spawn_step(owner, kind, directory, child, *held):
    """A step child: STEP_SOURCE run with `kind`, or CODEX_SOURCE for
    CODEX_STEP, as the owner when this is root (uid, gid and the owner's
    groups, always all three), in a session of its own, umask 177, no
    environment to speak of and nothing on stdio. `child` is its end of the
    socketpair, and `held` are descriptors it has open for as long as it
    lives."""
    user, uid, gid = owner
    ids = {}
    if os.geteuid() == 0:
        ids = {"user": uid, "group": gid, "extra_groups": supplementary_groups(user, gid)}
    source = CODEX_SOURCE if kind == CODEX_STEP else STEP_SOURCE
    # Copies, since start_child closes what it passes on in its own time.
    passed = []
    try:
        for fd in (child.fileno(),) + held:
            passed.append(os.dup(fd))
    except OSError:
        for fd in passed:
            os.close(fd)
        raise
    return start_child(
        [sys.executable, "-I", "-S", "-c", source, kind, directory, str(passed[0])],
        USER_STEP_SECONDS, (uid, STEP_NAME),
        umask=0o177, cwd="/", env={"PATH": "/usr/bin:/bin"},
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, pass_fds=passed, close_fds=True,
        start_new_session=True, **ids)


def as_job(data):
    """`data` as a step child is sent it: its length first, for the child
    must not depend on seeing the end of the stream (read_job). Nor is the
    stream shut behind it: a child that has answered may be gone by then,
    and macOS makes an error of shutting one with nobody at the other end."""
    return len(data).to_bytes(8, "big") + data


# What each step hands back, slot by slot: "dir" and "file" are the
# owner's own, "socket" a Unix stream socket.
STEP_FDS = {"prepare": ("dir", "file"), "bind": ("socket", "socket"),
            "connect": ("socket",), "clear": ()}


def step_fds_fit(kind, fds, uid):
    """Whether a step child handed back exactly what `kind` makes. The
    child runs as the home's owner, who may take it over where same-uid
    attach is allowed, so its descriptors are its word: root later unlinks
    socket names through the directory one, and unpacks them by count."""
    wanted = STEP_FDS.get(kind)
    if wanted is None or len(fds) != len(wanted):
        return False
    for fd, want in zip(fds, wanted):
        try:
            info = os.fstat(fd)
        except OSError:
            return False
        if want == "socket":
            if not stat_module.S_ISSOCK(info.st_mode):
                return False
            probe = socket.socket(fileno=fd)
            try:
                if probe.family != socket.AF_UNIX or probe.type != socket.SOCK_STREAM:
                    return False
            finally:
                probe.detach()
        elif info.st_uid != uid or not (stat_module.S_ISDIR(info.st_mode) if want == "dir"
                                         else stat_module.S_ISREG(info.st_mode)):
            return False
    return True


def end_step(proc, key):
    """A step child that has answered has nothing left to do, so it ends by
    itself or is killed. Neither is waited for without limit."""
    try:
        proc.wait(timeout=REAP_SECONDS)
    except subprocess.TimeoutExpired:
        kill_child(proc, key)


def run_as_user(owner, kind, directory, *held):
    """Runs one step ("prepare", "bind", "connect" or "clear") as the home's owner
    and returns the descriptors it produced.

    As root, or when STEP_CHILD is set, the step runs in a child python
    started as the owner, which passes the descriptors back over a
    socketpair. Otherwise the helper already is the owner and runs the same
    step in-process, or the home is not its to serve.

    The child may outlive this process, so whatever has to stay locked until
    the step is over is in `held`: it has those descriptors too, and a lock
    on one lasts until the last of them is closed.
    """
    user, uid, gid = owner
    root = os.geteuid() == 0
    child_path = STEP_CHILD if STEP_CHILD is not None else root
    if not root and os.geteuid() != uid:
        raise HookHomeError("home has another owner")
    if not child_path:
        try:
            return STEP_BY_KIND[kind](directory, _UMASK_LOCK)
        except StepError as error:
            raise HookHomeError(str(error))
    key = (uid, STEP_NAME)
    try:
        check_unreaped(key)
    except ChildrenStuck as error:
        raise HookHomeError(str(error))
    parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        try:
            proc = spawn_step(owner, kind, directory, child, *held)
        except (OSError, subprocess.SubprocessError, ValueError) as error:
            raise HookHomeError("cannot start a step as the owner: %s" % error_text(error))
        finally:
            child.close()
        try:
            parent.settimeout(USER_STEP_SECONDS)
            data, fds, _, _ = socket.recv_fds(parent, 4096, 8)
        except BaseException as error:
            kill_child(proc, key)
            if not isinstance(error, OSError):
                raise
            raise HookHomeError("step did not finish: %s" % error_text(error))
    finally:
        parent.close()
    end_step(proc, key)
    if data != b"ok" or not step_fds_fit(kind, fds, uid):
        for fd in fds:
            os.close(fd)
        if data == b"ok":
            raise HookHomeError("step answered with descriptors it does not make")
        raise HookHomeError(inert(data.decode("utf-8", "replace")[len("error:"):]) or "step failed")
    return fds


# Setup writes. Config files change only through write_file, which holds
# them to ALLOWED, to the hash the plan was made against and to a one-time
# backup. As root each write runs in a step child that is the home's owner,
# so root never opens a path inside a user's home.
#
# remove_file takes only SwarmBar's own bridge files: the plugin and the
# two scripts. An agent's config is edited back, never deleted. Those three
# get no backup either: it would be of SwarmBar's own old script.
REMOVABLE = (ALLOWED[5], ALLOWED[6], ALLOWED[7])
SHA256_HEX = re.compile(r"[0-9a-f]{64}")
# Far past any config or bridge script.
WRITE_MAX_BYTES = 4 * 1024 * 1024
# fsync on a slow disk is the long part. The whole job, not each read.
FILE_STEP_SECONDS = 30
# A file step answers with one small result object.
FILE_REPLY_MAX = 64 * 1024


def matches_allowed(relative, patterns):
    """Whether a path relative to a home is one the patterns name, compared
    a component at a time. The one wildcard, .claude*, means a directory
    whose name starts with .claude and is not a backup, the same rule
    discovery and the probe use."""
    parts = relative.split("/")
    for pattern in patterns:
        wanted = pattern.split("/")
        if len(wanted) != len(parts):
            continue
        ok = True
        for want, part in zip(wanted, parts):
            if want == ".claude*":
                ok = part.startswith(".claude") and not is_backup_name(part)
            else:
                ok = part == want
            if not ok:
                break
        if ok:
            return True
    return False


def allowed_target(path, patterns=ALLOWED):
    """(home, realpath) when a path may be written, else None.

    The path must be absolute, with no ".." component and no NUL. Its
    realpath must sit inside a home from home_dirs(), and inside the same
    home the path itself names, so a symlink can move a write within a home
    (one profile linked to another) but never out of it. The realpath,
    relative to that home, must match a pattern. home is as home_dirs()
    spells it, matching the probe and the snapshot.

    In another user's home a link that leaves it is not followed to find
    that out (HomeWalk.target). Its owner chooses where it leads, a mount
    that has stalled say, and every other home's requests wait for this one.
    """
    if not isinstance(path, str) or not path or "\x00" in path or not os.path.isabs(path):
        return None
    if ".." in path.split("/"):
        return None
    lexical = os.path.normpath(path)
    for home in home_dirs():
        named = next((name for name in (home, resolved_home(home)) if inside(lexical, name)), None)
        if named is None:
            continue
        with contextlib.closing(HomeWalk(home)) as walk:
            try:
                resolved = walk.target(os.path.join(walk.home, lexical[len(named):].lstrip("/")))
            except OSError:
                continue
        if inside(resolved, walk.real_home) \
                and matches_allowed(resolved[len(walk.real_home):].lstrip("/"), patterns):
            return home, resolved
    return None


def run_file_step(owner, kind, job):
    """Runs a file job ("write" or "remove") as the home's owner and returns
    its result.

    As root, or when STEP_CHILD is set, the job goes to a step child over
    the socketpair as JSON and its result comes back the same way.
    Otherwise the helper already is the owner, or the home is not its to
    write.
    """
    user, uid, gid = owner
    root = os.geteuid() == 0
    if uid is None or (not root and os.geteuid() != uid):
        return {"ok": False, "error": "not allowed"}
    child_path = STEP_CHILD if STEP_CHILD is not None else root
    if not child_path:
        try:
            return _STEPS["FILE_BY_KIND"][kind](job)
        except Exception as error:
            return {"ok": False, "error": error_text(error)}
    key = (uid, STEP_NAME)
    try:
        check_unreaped(key)
    except ChildrenStuck as error:
        return {"ok": False, "error": "cannot start a write as the owner: %s" % error}
    parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        try:
            proc = spawn_step(owner, kind, "-", child)
        except (OSError, subprocess.SubprocessError, ValueError) as error:
            return {"ok": False, "error": "cannot start a write as the owner: %s"
                    % error_text(error)}
        finally:
            child.close()
        chunks, size = [], 0
        try:
            deadline = time.monotonic() + FILE_STEP_SECONDS
            parent.settimeout(FILE_STEP_SECONDS)
            parent.sendall(as_job(json.dumps(job).encode("utf-8")))
            while True:
                # The child runs as the home's owner, so how much it says
                # and how slowly are the owner's to choose.
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise socket.timeout("timed out")
                parent.settimeout(remaining)
                chunk = parent.recv(65536)
                if not chunk:
                    break
                size += len(chunk)
                if size > FILE_REPLY_MAX:
                    raise OSError(errno.EMSGSIZE, "reply too long")
                chunks.append(chunk)
        except BaseException as error:
            kill_child(proc, key)
            if not isinstance(error, OSError):
                raise
            return {"ok": False, "error": "write did not finish: %s" % error_text(error)}
    finally:
        parent.close()
    end_step(proc, key)
    reply = b"".join(chunks)
    if reply.startswith(b"error:"):
        return {"ok": False, "error": inert(reply[len("error:"):].decode("utf-8", "replace"))}
    return file_reply(kind, job, reply) or {"ok": False, "error": "write step failed"}


def file_reply(kind, job, reply):
    """A file step child's answer, when it is one the step here could have
    given (STEP_SOURCE's file_write and file_remove), else None. The child
    runs as the home's owner, who may take it over where same-uid attach is
    allowed, so its answer is their word: only the known fields are passed
    on, each of its own type, the backup only where one is ever made, and
    an error's text inert."""
    try:
        result = loads_untrusted(reply.decode("utf-8"))
    except (ValueError, RecursionError):
        return None
    if not isinstance(result, dict):
        return None
    if result.get("ok") is False and isinstance(result.get("error"), str):
        return {"ok": False, "error": inert(result["error"])}
    if result.get("ok") is not True:
        return None
    if kind == "remove" and isinstance(result.get("removed"), bool):
        return {"ok": True, "removed": result["removed"]}
    if kind == "write" and result.get("written") is True \
            and result.get("backup", "") in (None, "%s%s" % (job.get("target"), BACKUP_SUFFIX)):
        return {"ok": True, "written": True, "backup": result["backup"]}
    return None


def write_file(request):
    """{path, content_b64, expect_sha256, mode}: replaces an allowed file
    whose sha256 is expect_sha256, or creates one with `mode` when it is
    "absent". Answers {"ok": true, "written": true, "backup": path or null}
    or {"ok": false, "error": "not allowed" | "changed" | why}. A config that
    is replaced has a backup, and one of SwarmBar's own files none."""
    path = request.get("path")
    content = request.get("content_b64")
    expect = request.get("expect_sha256")
    mode = request.get("mode", 0o644)
    if not isinstance(content, str) or not isinstance(expect, str) \
            or (expect != "absent" and not SHA256_HEX.fullmatch(expect)) \
            or isinstance(mode, bool) or not isinstance(mode, int) or not 0 <= mode <= 0o777:
        return {"ok": False, "error": "malformed request"}
    try:
        data = base64.b64decode(content, validate=True)
    except (ValueError, TypeError):
        return {"ok": False, "error": "malformed request"}
    if len(data) > WRITE_MAX_BYTES:
        return {"ok": False, "error": "too large"}
    target = allowed_target(path)
    if target is None:
        return {"ok": False, "error": "not allowed"}
    home, resolved = target
    job = {"path": path, "target": resolved, "home": resolved_home(home),
           "content_b64": content, "expect_sha256": expect, "mode": mode}
    job["backup"] = not resolved.endswith(REMOVABLE)
    return run_file_step(home_owner(home), "write", job)


def remove_file(request):
    """{path}: removes one of SwarmBar's bridge files, and the backup an
    earlier version may have left beside it. Answers {"ok": true, "removed":
    true | false} for the file itself, or {"ok": false, "error"}."""
    path = request.get("path")
    target = allowed_target(path, REMOVABLE)
    if target is None:
        return {"ok": False, "error": "not allowed"}
    home, resolved = target
    job = {"path": path, "target": resolved, "home": resolved_home(home)}
    return run_file_step(home_owner(home), "remove", job)


# Answering a Codex request through Codex's own server.
#
# Since 0.157 a plain `codex` runs its sessions in one server per Codex home,
# a process in the background with no terminal, and an earlier one does where
# somebody started such a server. No pane has it, so there is nowhere to type
# an answer. The server takes answers itself: a second client that joins the
# session is sent the request that waits, with its exact command and folder,
# and answers it by its number.
#
# CODEX_SOURCE is SwarmBar/Monitors/CodexServer.swift, which does the same on
# the Mac, in python: the same checks in the same order, ending the same ways
# in the same time. What is changed in one is changed in the other.
#
# It is source, like STEP_SOURCE and for the same reasons, and always runs in
# a child that is the home's owner, whether this is root or that user already.
# So root never opens, lists or connects to anything of a user's, and an
# exchange that hangs, on a home whose file server is gone say, can be killed
# from outside whoever runs it.
CODEX_SOURCE = r'''
"""Answers one Codex approval through the server of one Codex home.

The server checks nothing about an answer. Everything is checked here, and a
check that cannot be made ends it. Three of the server's habits shape the
code:

  * A request's number is one counter for all of its sessions, and starts at
    0 again when it does. Any client can approve any request by its number,
    even one it never saw. So a number is used only on the connection that
    brought it, once, and is never kept.
  * Any reply to a request is an answer to it: "method not found" refuses the
    command. And requests come to clients that asked for none. So every
    request but the one is left alone, without a reply of any kind.
  * Joining a session that is not waiting can load it, or set its queued work
    going. So the server is asked first whether it waits.

Connect, answer, leave. It never starts, stops or updates a server. What a
later server says that it does not know ends in a refusal, not a guess.
"""
import base64
import errno
import hashlib
import json
import os
import re
import select
import socket
import stat
import struct
import sys
import time

# How SwarmBar introduces itself. The server takes on the name of whoever
# connects: it puts it in the User-Agent of every session's requests to the
# model provider, and writes it into new sessions as where they came from.
# This name, which Codex's own check of its server uses, is one of the two it
# does not take on. The title says who it really is.
CLIENT = {"name": "codex_app_server_daemon", "title": "SwarmBar", "version": "0"}

# The one kind of request answered here.
APPROVAL = "item/commandExecution/requestApproval"
# What a plain command request may hold. Any other field means Codex is asking
# for something this version cannot show.
KNOWN = frozenset((
    "kind", "threadId", "turnId", "itemId", "startedAtMs", "approvalId", "environmentId", "reason",
    "networkApprovalContext", "command", "cwd", "commandActions", "additionalPermissions",
    "proposedExecpolicyAmendment", "proposedNetworkPolicyAmendments", "availableDecisions"))
# Live output of a busy session, which is of no use here.
UNNEEDED = [
    "item/agentMessage/delta", "item/commandExecution/outputDelta", "item/fileChange/outputDelta",
    "item/fileChange/patchUpdated", "item/plan/delta", "item/reasoning/summaryPartAdded",
    "item/reasoning/summaryTextDelta", "item/reasoning/textDelta", "item/mcpToolCall/progress",
    "thread/tokenUsage/updated", "account/rateLimits/updated", "turn/diff/updated", "turn/plan/updated"]
# Nobody but root can put another program in these places. The person is shown
# the command alone, so a shell from anywhere else, a program called `bash` in
# the project say, would run unseen.
SHELLS = ("/bin/zsh", "/bin/bash", "/bin/sh", "/usr/bin/zsh", "/usr/bin/bash", "/usr/bin/sh")
# The most a handshake's reply may hold.
HEAD_MAX = 16 * 1024
# As INT_DIGITS_MAX in the helper: turning a longer one into an int takes
# quadratic time before python 3.11.
DIGITS_MAX = 4300


class Limits(object):
    """Seconds, and bytes read."""

    # Everything, from connect to close.
    seconds = 6.0
    # For the request to come once the session is joined.
    appear = 1.5
    # With no call id to go by, for a second request like the first.
    settle = 0.15
    # For the server to say the request is settled, and then, after a no, that
    # the command was refused.
    confirm = 2.0
    # For an approved command to end. After that it is still running.
    running = 0.4
    bytes = 8 << 20
    # One message.
    message = 4 << 20


class LookLimits(Limits):
    """The same for a look at how sessions stand, which is part of a poll."""

    seconds = 1.5


class Stop(Exception):
    """Why an exchange ended early, as one of the helper's CODEX_REASONS."""

    def __init__(self, reason):
        Exception.__init__(self, reason)
        self.reason = reason


def failed(error):
    """The Stop after a failed system call. Only "it is not there" says that
    no server is. A place that could not be looked at may well hold one."""
    if error.errno in (errno.ENOENT, errno.ENOTDIR):
        return Stop("no_server")
    return Stop("unchecked")


# The exchange.

def exchange(ask, answering, base, limits=Limits):
    """Answers the one request `ask` names, or does not, and returns the word
    for how that ended: "answered", or one of the helper's CODEX_REASONS.
    `answering` is called right before the answer goes out, and never when
    none does. Only tests give a `base` other than /tmp, or other limits."""
    try:
        path, real = locate(ask["codex_home"], base)
        link = Link(path, Heard(ask), limits)
        try:
            return converse(ask, link, real, answering, limits)
        finally:
            link.close()
    except Stop as stop:
        return stop.reason


def look(ask, base, limits=LookLimits):
    """How the sessions of ask["look"] stand, a digit each and in order: "1"
    for one that waits on an approval, and "0" for the rest, and for all that
    the server was not there to say, or could not be asked or understood
    about. It joins no session, and answers nothing."""
    said = ""
    try:
        path, real = locate(ask["codex_home"], base)
        link = Link(path, Heard(ask), limits)
        try:
            greet(ask, link, real)
            for thread in ask["look"]:
                said += str(int(standing(thread, link) is None))
        finally:
            link.close()
    except Stop:
        pass
    return said.ljust(len(ask["look"]), "0")


def greet(ask, link, real):
    """Introduces this client, and makes sure whose server it is."""
    # Without experimentalApi the server leaves out that a command also asks
    # for extra permissions, and says nothing about leaving it out.
    hello, _ = link.call("initialize", {"clientInfo": CLIENT, "capabilities": {
        "experimentalApi": True, "optOutNotificationMethods": UNNEEDED}})
    if hello is None:
        raise Stop("unclear")
    # Compared as text. The path is the server's word, and looking up a path
    # somebody else chose can hang on a mount for good.
    if hello.get("codexHome") not in (ask["codex_home"], real):
        raise Stop("misplaced")
    link.send({"method": "initialized"})


def converse(ask, link, real, answering, limits):
    """All that is said to the server and heard from it, in order."""
    thread, allow = ask["thread"], ask["allow"]
    greet(ask, link, real)
    why = standing(thread, link)
    if why is not None:
        raise Stop(why)
    # Joining replays what waits. Nothing else may go along: a setting sent
    # here can have the session restarted with it, and without excludeTurns
    # its whole history comes back, megabytes of it.
    joined, error = link.call("thread/resume", {"threadId": thread, "excludeTurns": True})
    if joined is None:
        data = error.get("data")
        draining = isinstance(data, dict) and data.get("reason") == "serverShuttingDown"
        raise Stop("restarting") if draining else Stop("unclear")
    appears = time.monotonic() + limits.appear
    while not link.heard.named and link.next(appears) is not None:
        pass
    # Asked again, so that whatever was settled meanwhile has been heard.
    why = standing(thread, link)
    if why is not None:
        raise Stop("not_waiting" if why == "not_loaded" else why)
    if ask["call"] is None:
        # Waiting requests are handed over one at a time, and the reply above
        # can overtake the second. With no id to go by, one like the first
        # must be given the time to show itself.
        settled = time.monotonic() + limits.settle
        while link.next(settled) is not None:
            pass

    # `cancel` is what ESC does: it ends the turn, and with it anything else
    # the turn is waiting on. `decline` would let the turn go on.
    decision = "accept" if allow else "cancel"
    asked = link.heard.pick(decision)
    answering()
    # From here on the answer may have gone out, whatever goes wrong. So
    # nothing below says that it did not, and nothing sends it again.
    try:
        link.send({"id": asked.number, "result": {"decision": decision}})
        confirmed = time.monotonic() + limits.confirm
        while asked.number not in link.heard.resolved:
            if link.next(confirmed) is None:
                return "unconfirmed"
        # The first answer counts and a later one is dropped without a word,
        # so only what became of the command tells whose this was. A refusal
        # is told at once. An approved command can run for hours.
        told = time.monotonic() + (limits.running if allow else limits.confirm)
        while link.heard.fate(asked) is None and link.next(told) is not None:
            pass
    except Exception:
        return "unconfirmed"
    fate = link.heard.fate(asked)
    if fate == RAN:
        return "answered" if allow else "overtaken"
    if fate == REFUSED:
        return "overtaken" if allow else "answered"
    if fate == STOPPED and allow:
        return "stopped"
    if fate == CUT_SHORT and not allow:
        return "answered"
    return "answered" if fate is None and allow else "unconfirmed"


def standing(thread, link):
    """Why the session cannot be answered, by what the server says of it, or
    None when it has it loaded and waiting on an approval of some kind.
    "not_loaded" is its own word that it does not hold it. A question that
    changes nothing."""
    result, error = link.call("thread/read", {"threadId": thread})
    if result is None:
        # How it speaks of a session it has no record of. Any other error is
        # a look that failed, which says nothing.
        unknown = error.get("message") == "thread not loaded: " + thread
        return "not_loaded" if unknown else "unclear"
    session = result.get("thread")
    status = session.get("status") if isinstance(session, dict) and session.get("id") == thread else None
    if not isinstance(status, dict):
        return "unclear"
    kind = status.get("type")
    if kind == "notLoaded":
        return "not_loaded"
    if kind in ("idle", "systemError"):
        return "not_waiting"
    if kind != "active":
        return "unclear"
    flags = status.get("activeFlags")
    if not isinstance(flags, list):
        return "unclear"
    if "waitingOnApproval" not in flags:
        # A question to the person is no approval. Whatever else it waits on
        # may be one, by the name a later server has for it.
        return "not_waiting" if all(flag == "waitingOnUserInput" for flag in flags) else "unclear"
    # Codex leaves a subagent's prompt on the terminal after another client
    # answers it, looking as if it still waited.
    return "subagent" if session.get("parentThreadId") is not None else None


# What the server says.

# What became of a command that was asked about.
#
# STOPPED is by an ESC at the moment of its approval, say, or by another
# client's reply that Codex could not read. Codex does not say how far it got,
# and after such an ESC it had often started. CUT_SHORT is its turn, and
# nothing was said of the command. A no does that, and so does an ESC after a
# yes, with the command running on. After our no it has to do, because servers
# before 0.179 say no more.
RAN, REFUSED, STOPPED, CUT_SHORT, UNCLEAR = "ran", "refused", "stopped", "cut short", "unclear"


class Asked(object):
    """One request the server sent on this connection."""

    def __init__(self, number, method, params):
        # None when it is no whole number, which could not be given back
        # exactly.
        self.number = number
        self.method = method
        self.params = params
        # The command itself, out of the shell line, when it can be read.
        self.script = script_of(params.get("command")) if method == APPROVAL else None

    def shows(self, ask):
        """Whether it asks for the command and folder the row showed, to the
        character."""
        where = folder(self.params.get("cwd"))
        return self.script is not None and self.script == ask["command"] \
            and where is not None and where == folder(ask["cwd"])


def folder(path):
    """A whole path without a slash at the end, or None for anything else.
    Codex keeps the slash a workdir ends in, and with or without one it is the
    same folder, whatever its name links to."""
    return path.rstrip("/") if isinstance(path, str) and path.startswith("/") else None


class Heard(object):
    """What has come over this connection that bears on one session's
    request."""

    def __init__(self, ask):
        self.ask = ask
        # The session's requests the click may mean: the ones with the row's
        # call id or, without one, with its command and folder.
        self.named = []
        # The numbers of settled requests.
        self.resolved = set()
        self.numbers, self.repeated = set(), set()
        # What the end of this session's commands and turns says, by id.
        self.items, self.turns = {}, {}

    def note(self, message):
        method, params = message.get("method"), message.get("params")
        if not isinstance(method, str):
            return
        if not isinstance(params, dict):
            params = {}
        mine = params.get("threadId") == self.ask["thread"]
        if message.get("id") is not None:
            number = whole_number(message["id"])
            if number is not None:
                (self.repeated if number in self.numbers else self.numbers).add(number)
            if not mine:
                return
            asked, call = Asked(number, method, params), self.ask["call"]
            if asked.shows(self.ask) if call is None else params.get("itemId") == call:
                self.named.append(asked)
        elif method == "serverRequest/resolved":
            self.resolved.add(whole_number(params.get("requestId")))
        elif method == "item/completed" and mine:
            item = params.get("item")
            if isinstance(item, dict) and isinstance(item.get("id"), str):
                status, code = item.get("status"), item.get("exitCode")
                self.items[item["id"]] = (
                    RAN if status == "completed" or status == "failed" and code is not None
                    else STOPPED if status == "failed" else REFUSED if status == "declined" else UNCLEAR)
        elif method == "turn/completed" and mine:
            turn = params.get("turn")
            if isinstance(turn, dict) and isinstance(turn.get("id"), str):
                self.turns[turn["id"]] = CUT_SHORT if turn.get("status") == "interrupted" else UNCLEAR

    def pick(self, decision):
        """The one request to answer."""
        # The server has said that the session waits, so when nothing fits,
        # something waits all the same. It may be the row's own: the server
        # keeps some requests from this client without a word, and without a
        # call id one in a shell not known here goes unseen. Only a request
        # that came and was then settled is over.
        if not self.named:
            raise Stop("unmatched")
        waiting = [asked for asked in self.named if asked.number is None or asked.number not in self.resolved]
        if not waiting:
            raise Stop("gone")
        if len(waiting) > 1:
            raise Stop("several")
        asked, params = waiting[0], waiting[0].params
        # Without the two ids nothing would tell what became of it.
        if asked.number is None or asked.number in self.repeated \
                or not isinstance(params.get("itemId"), str) or not isinstance(params.get("turnId"), str):
            raise Stop("unclear")
        if asked.method != APPROVAL:
            raise Stop("anything")
        more = extra(params)
        if more is not None:
            raise Stop(more)
        if asked.script is None:
            raise Stop("unreadable")
        if not asked.shows(self.ask):
            raise Stop("different")
        offered = params.get("availableDecisions")
        if not isinstance(offered, list) or decision not in offered:
            raise Stop("not_offered")
        return asked

    def fate(self, asked):
        """What became of the command, or None while nothing has been said.

        Before 0.179 a refused command is not spoken of at all. There only the
        interrupted turn shows it."""
        return self.items.get(asked.params["itemId"]) or self.turns.get(asked.params["turnId"])


def extra(params):
    """What a request asks for beyond one yes or no to one command started
    here, or None when that is all it is. Input to a terminal is the one to
    watch: it carries the id of the command that opened the terminal."""
    if params.get("kind") == "writeStdin":
        return "input"
    if params.get("kind") != "command" or params.get("approvalId") is not None:
        return "anything"
    if params.get("networkApprovalContext") is not None \
            or params.get("proposedNetworkPolicyAmendments") is not None:
        return "network"
    if params.get("additionalPermissions") is not None:
        return "permissions"
    if not KNOWN.issuperset(params):
        return "unknown"
    return None if params.get("environmentId") == "local" else "environment"


def whole_number(value):
    """A JSON whole number the server can count to, or None. True is an int to
    python, and 7.0 is equal to 7."""
    return value if type(value) is int and -(1 << 63) <= value < 1 << 63 else None


def bounded_int(text):
    if len(text) > DIGITS_MAX:
        raise ValueError("integer too long")
    return int(text)


def message_in(data):
    """The JSON object a text frame holds. Whatever else it holds, however
    deep or long, ends the exchange and does no more."""
    try:
        message = json.loads(data.decode("utf-8"), parse_int=bounded_int)
    except (ValueError, RecursionError):
        raise Stop("unclear")
    if not isinstance(message, dict):
        raise Stop("unclear")
    return message


# The shell line.

def script_of(line):
    """The command itself out of `/bin/zsh -lc '...'`, or None when the line is
    anything else."""
    argv = words(line) if isinstance(line, str) else None
    if argv is None or len(argv) != 3 or argv[0] not in SHELLS or argv[1] not in ("-lc", "-c"):
        return None
    return argv[2]


# Stretches of a shell line that mean only themselves, bare and between double
# quotes, taken whole: a command may be megabytes long.
BARE = re.compile(r"""[^ \t\n'"\\]+""")
QUOTED = re.compile(r"""[^"\\]+""")


def words(line):
    """Splits a shell line into words, or None when it is no plain list of
    them. Codex joins a command's argument list with shell quoting, and this
    undoes exactly that."""
    found, word, at, end = [], None, 0, len(line)
    while at < end:
        letter = line[at]
        if letter in " \t\n":
            if word is not None:
                found.append("".join(word))
            word = None
            at += 1
            continue
        if word is None:
            word = []
        if letter == "'":
            close = line.find("'", at + 1)
            if close < 0:
                return None
            word.append(line[at + 1:close])
            at = close + 1
        elif letter == '"':
            at += 1
            while True:
                plain = QUOTED.match(line, at)
                if plain:
                    word.append(plain.group())
                    at = plain.end()
                if at >= end:
                    return None
                letter = line[at]
                at += 1
                if letter == '"':
                    break
                # A backslash means itself but before these.
                if at < end and line[at] in '$`"\\\n':
                    letter = "" if line[at] == "\n" else line[at]
                    at += 1
                word.append(letter)
        elif letter == "\\":
            if at + 1 >= end:
                return None
            word.append("" if line[at + 1] == "\n" else line[at + 1])
            at += 2
        else:
            plain = BARE.match(line, at)
            word.append(plain.group())
            at = plain.end()
    if word is not None:
        found.append("".join(word))
    return found


# Finding the server.

def locate(home, base):
    """(socket, real home): the socket of this home's server, if it is exactly
    where Codex puts it and nobody else could have put it there, and the home
    with its links followed.

    Codex keeps the sockets of all of a user's servers in one folder of that
    user's own, and leaves a link to it in the home. The socket is named after
    the link: the hash of the link's own path with every link before it
    followed. So a link that points anywhere else, at another home's server
    included, is not the one Codex made. Before 0.156 there was no link: the
    socket itself was there."""
    real = followed(home)
    link = followed(real + "/app-server-control") + "/app-server-control.sock"
    try:
        owner = os.stat(real).st_uid
        target = os.readlink(link)
    except OSError as error:
        if error.errno != errno.EINVAL:
            raise failed(error)
        # No link, so the socket itself, of a server from before 0.156. One
        # that was killed, or whose host restarted, leaves it in the home for
        # good, and whether anyone still listens only connecting tells.
        return own_socket(link, owner), real
    root, name = followed(base), hashlib.sha256(os.fsencode(link)).hexdigest()
    expected = "%s/codex-daemon-%d" % (root, owner)
    path = expected + "/" + name
    # A server that is killed leaves its link behind. In a home that was moved
    # since, or copied from another user or host, that link does not fit, and
    # Codex starts no server over it: it tells the person to do without one,
    # and the sessions run in their terminals. A refusal would keep every
    # answer from those. So where nothing is at its end, nor at this home's own
    # place, there is no server.
    if absent(name, expected) and leads_to_nothing(target, root):
        raise Stop("no_server")
    if target != path:
        raise Stop("misplaced")
    # Anyone can make a folder of that name in /tmp first. Only the owner's
    # own, closed to everyone else, vouches for what is in it.
    try:
        around = os.lstat(expected)
    except OSError as error:
        raise failed(error)
    if not stat.S_ISDIR(around.st_mode) or around.st_mode & 0o777 != 0o700 or around.st_uid != owner:
        raise Stop("misplaced")
    return own_socket(path, owner), real


def own_socket(path, owner):
    """`path`, if a socket of the home's owner is there and that is who this
    runs as."""
    # This runs as whoever the session is. A home of theirs may be a link into
    # somebody else's, whose server is not theirs to talk to; root above all
    # would be let in there.
    if owner != os.geteuid():
        raise Stop("misplaced")
    try:
        found = os.lstat(path)
    except OSError as error:
        raise failed(error)
    if not stat.S_ISSOCK(found.st_mode) or found.st_uid != owner:
        raise Stop("misplaced")
    return path


def absent(name, around):
    """Whether a look says that nothing called `name` is in the folder
    `around`. A folder that is a link is not looked into: anyone can make one
    in /tmp, and where it leads can hang."""
    try:
        if stat.S_ISDIR(os.lstat(around).st_mode):
            os.lstat(around + "/" + name)
        return False
    except OSError as error:
        return error.errno == errno.ENOENT


# Where Codex puts a socket: some user's folder, and a hash.
PLACE = re.compile(r"((.+)/codex-daemon-[0-9]+)/([0-9a-f]{64})")


def leads_to_nothing(end, root):
    """Whether a link ends where Codex puts a socket for some home, user or
    host, and nothing is there. Any other path is not looked up: one that
    somebody else chose can hang on a mount for good."""
    place = PLACE.fullmatch(end)
    # The folder goes by its name where the link was made. That is /tmp on
    # Linux and /private/tmp on macOS, whichever of the two this is.
    return place is not None and place.group(2) in (root, "/private/tmp", "/tmp") \
        and absent(place.group(3), place.group(1))


def followed(path):
    """`path`, which must be there, with its links followed."""
    try:
        real = os.path.realpath(path)
        os.stat(real)
    except OSError as error:
        raise failed(error)
    except RecursionError:
        # A chain of links python follows in a frame each before 3.13. The
        # kernel follows no more than 40.
        raise Stop("unchecked")
    return real


def peer_owner(sock):
    """The user the process at the other end runs as, or None."""
    try:
        if getattr(socket, "SO_PEERCRED", None) is not None:
            # Linux's struct ucred: the pid, then the uid and gid, unsigned.
            # They are the server's from when it began to listen.
            return struct.unpack("iII", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]
        # Darwin's LOCAL_PEERCRED, 1 at SOL_LOCAL, which is 0. Python names
        # neither. A struct xucred: its version, the uid, and the groups.
        return struct.unpack_from("II", sock.getsockopt(0, 1, 76))[1]
    except (OSError, struct.error):
        return None


# The connection.

class Link(object):
    """A WebSocket on a unix socket, carrying one JSON message per text frame.

    Every wait ends at the exchange's one deadline, for reading and for
    writing alike, so a server that stalls anywhere, or never reads what it is
    sent, costs no more than that."""

    def __init__(self, path, heard, limits):
        self.heard, self.limits = heard, limits
        self.deadline = time.monotonic() + limits.seconds
        self.frames = Frames(limits.message)
        self.received, self.calls = 0, 0
        # Whether the server can still make sense of a frame from here.
        self.speaking = False
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            self.sock.setblocking(False)
            self.connect(path)
            if peer_owner(self.sock) != os.geteuid():
                raise Stop("misplaced")
            self.upgrade()
        except BaseException:
            self.close()
            raise

    def close(self):
        """Says goodbye if there is room for it, without waiting, and
        closes."""
        if self.speaking:
            try:
                self.sock.send(masked(8, b"\x03\xe8"))
            except OSError:
                pass
        self.sock.close()

    def connect(self, path):
        try:
            self.sock.connect(path)
        except OSError as error:
            # A server that crashed leaves its socket behind, with nobody
            # listening. macOS says the same of one whose queue is full, where
            # Linux says to try again. The terminal path, which this leads to,
            # asks for its own proof.
            raise Stop("no_server") if error.errno == errno.ECONNREFUSED else failed(error)

    def upgrade(self):
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        self.write(("GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                    "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % key).encode("ascii"))
        head = b""
        while b"\r\n\r\n" not in head:
            if len(head) > HEAD_MAX:
                raise Stop("unclear")
            head += self.receive()
        head, _, rest = head.partition(b"\r\n\r\n")
        if not accepts(head, key):
            raise Stop("unclear")
        self.frames.append(rest)
        self.speaking = True

    def send(self, message):
        self.write(masked(1, json.dumps(message, separators=(",", ":"), sort_keys=True).encode("ascii")))

    def call(self, method, params):
        """Asks and waits for the reply, hearing whatever else comes first:
        (result, None), or (None, error)."""
        self.calls += 1
        self.send({"id": self.calls, "method": method, "params": params})
        while True:
            message = self.next()
            if "method" in message or whole_number(message.get("id")) != self.calls:
                continue
            if isinstance(message.get("error"), dict):
                return None, message["error"]
            if not isinstance(message.get("result"), dict):
                raise Stop("unclear")
            return message["result"], None

    def next(self, by=None):
        """The next message, heard, or None when `by` came first."""
        while True:
            event = self.frames.next()
            if event is None:
                data = self.receive(by)
                if data is None:
                    return None
                self.frames.append(data)
            elif event[0] == 9:
                self.write(masked(10, event[1]))
            elif event[0] == 8:
                raise Stop("closed")
            else:
                message = message_in(event[1])
                self.heard.note(message)
                return message

    def receive(self, by=None):
        """What has arrived, or None when `by` came first."""
        while True:
            if not self.ready(select.POLLIN, self.deadline if by is None else min(by, self.deadline)):
                if time.monotonic() >= self.deadline:
                    raise Stop("slow")
                return None
            try:
                data = self.sock.recv(64 * 1024)
            except BlockingIOError:
                continue
            except OSError:
                data = b""
            if not data:
                self.speaking = False
                raise Stop("closed")
            self.received += len(data)
            if self.received > self.limits.bytes:
                raise Stop("unclear")
            return data

    def write(self, data):
        # Half a frame sent leaves the server waiting for its rest, and
        # nothing after it would be read for what it is.
        spoke, self.speaking = self.speaking, False
        while data:
            if not self.ready(select.POLLOUT, self.deadline):
                raise Stop("slow")
            try:
                data = data[self.sock.send(data):]
            except BlockingIOError:
                continue
            except OSError:
                raise Stop("closed")
        self.speaking = spoke

    def ready(self, what, by):
        """Whether the socket is ready before `by`. An end that has gone is
        ready too: the read or write that follows finds out."""
        waiting = select.poll()
        waiting.register(self.sock, what)
        while True:
            left = by - time.monotonic()
            if left <= 0:
                return False
            if waiting.poll(int(min(left, 60) * 1000) + 1):
                return True


def accepts(head, key):
    """Whether a response's head accepts the WebSocket that `key` asked for."""
    lines = [line[:-1] if line.endswith(b"\r") else line for line in head.split(b"\n")]
    if lines[0].split(b" ")[:2] != [b"HTTP/1.1", b"101"]:
        return False
    fields = [line.partition(b":") for line in lines[1:]]
    proofs = [value.strip() for name, _, value in fields if value and name.lower() == b"sec-websocket-accept"]
    digest = hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()
    return proofs == [base64.b64encode(digest)]


class Frames(object):
    """The server's side of the WebSocket, taken apart as its bytes arrive."""

    def __init__(self, limit):
        # The most one message may hold, however many pieces it comes in.
        self.limit = limit
        self.data = bytearray()
        # Where the next frame starts in `data`.
        self.start = 0
        # A message begun and not finished.
        self.text = None

    def append(self, more):
        del self.data[:self.start]
        self.start = 0
        self.data += more

    def next(self):
        """What the next whole frame says, as its code (1 for a message, 8 for
        the end, 9 for a ping) and what it holds, or None until more bytes
        come. A size is judged as soon as it is announced, before any of it is
        waited for."""
        while len(self.data) - self.start >= 2:
            first, short = self.data[self.start], self.data[self.start + 1]
            last, code = first & 0x80, first & 0x0F
            # The three bits between belong to extensions, and none was asked
            # for. A server never masks.
            if first & 0x70 or short & 0x80:
                raise Stop("unclear")
            if code in (0, 1):
                fits = (self.text is not None) == (code == 0)
            else:
                fits = code in (8, 9, 10) and last and short < 126
            if not fits:
                raise Stop("unclear")
            body = self.start + (2 if short < 126 else 4 if short == 126 else 10)
            if body > len(self.data):
                return None
            size = short if short < 126 else int.from_bytes(self.data[self.start + 2:body], "big")
            if size > self.limit - len(self.text or b""):
                raise Stop("unclear")
            if body + size > len(self.data):
                return None
            held = self.data[body:body + size]
            self.start = body + size
            if code in (8, 9):
                return code, held
            if code == 10:
                continue
            if self.text is None:
                self.text = bytearray()
            self.text += held
            if last:
                whole, self.text = self.text, None
                return 1, whole
        return None


def masked(code, payload):
    """A whole frame from a client, which must mask what it sends."""
    size, mask = len(payload), os.urandom(4)
    head = bytes([0x80 | code])
    if size < 126:
        head += bytes([0x80 | size])
    elif size < 65536:
        head += bytes([0x80 | 126]) + size.to_bytes(2, "big")
    else:
        head += bytes([0x80 | 127]) + size.to_bytes(8, "big")
    return head + mask + bytes(byte ^ mask[at % 4] for at, byte in enumerate(payload))


def run_child(argv):
    """The child's whole life: the request off the pipe, behind its length
    (read_job in STEP_SOURCE says why), the exchange, and one word back. A "!"
    goes ahead of an answer, so that whatever becomes of this process then, it
    is known that the answer may have gone out; and when there is nobody to
    tell, none does. Or, where only a look was asked for, its digits."""
    channel = socket.socket(fileno=int(argv[3]))
    with channel.makefile("rb") as pipe:
        ask = json.loads(pipe.read(int.from_bytes(pipe.read(8), "big")).decode("utf-8"))
    if "look" in ask:
        word = look(ask, ask["base"])
    else:
        word = exchange(ask, lambda: channel.sendall(b"!"), ask["base"])
    channel.sendall(word.encode("ascii") + b"\n")


if __name__ == "__main__" and len(sys.argv) == 4:
    run_child(sys.argv)
'''

# How an exchange can end other than "answered", and the outcome each comes
# to. The Mac has a sentence for every one of these codes (CodexServer.Reason
# there) and maps them by name, and a test there reads this list, so a code is
# added, renamed or taken out in both places. "not_served" means that another
# process holds the session, or none, and its terminal is where to answer it;
# "refused" that nothing was answered; "unconfirmed" that the answer was sent,
# or may have been, and must not be sent again.
CODEX_REASONS = {
    "no_server": "not_served",
    "not_loaded": "not_served",
    "unchecked": "refused",
    "misplaced": "refused",
    "unclear": "refused",
    "slow": "refused",
    "closed": "refused",
    "restarting": "refused",
    "not_waiting": "refused",
    "subagent": "refused",
    "gone": "refused",
    "several": "refused",
    "different": "refused",
    "not_offered": "refused",
    "anything": "refused",
    "unmatched": "refused",
    "input": "refused",
    "network": "refused",
    "permissions": "refused",
    "environment": "refused",
    "unknown": "refused",
    "unreadable": "refused",
    "unconfirmed": "unconfirmed",
    "overtaken": "unconfirmed",
    "stopped": "unconfirmed",
}
# All that the child of an exchange can say, word for word, and what the Mac
# is told of it. A "!" says that the answer is about to go out.
CODEX_WORDS = dict(((b"!" if outcome == "unconfirmed" else b"") + reason.encode("ascii") + b"\n",
                    (outcome, reason)) for reason, outcome in CODEX_REASONS.items())
CODEX_WORDS[b"!answered\n"] = ("answered", None)
CODEX_WORD_MAX = max(len(word) for word in CODEX_WORDS)

# The step of a child that runs CODEX_SOURCE (spawn_step).
CODEX_STEP = "codex"
# The folder that Codex's servers keep the folders of their sockets in.
CODEX_SOCKETS = "/tmp"
# From starting the child to its last word: the exchange's own six seconds, and
# what a busy host needs to get a python going.
CODEX_SECONDS = 8
# In bytes. A row shows no more than 32,000 characters of a command, and the
# other texts are ids and paths.
CODEX_COMMAND_MAX = 1024 * 1024
CODEX_TEXT_MAX = 64 * 1024
CODEX_THREAD = re.compile(r"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
# The same as CODEX_SECONDS for a look, and the most sessions of one.
CODEX_LOOK_SECONDS = 2.5
CODEX_LOOK_MAX = 64


def codex_answer(request):
    """{home, thread, call, command, cwd, allow}: answers the request that a
    Codex session of `home` waits on, through the server that runs it.

    `thread` is the session's id. `call` is the call id the rollout gives the
    request, or null in code mode, where the server names it by an id the
    rollout never holds. `command` is the exact command the row showed, and
    `cwd` the absolute folder it runs in, as Codex spells it. The Codex home is
    the home's .codex.

    Answers {"ok": true, "outcome": o, "reason": r}, `o` being "answered",
    with no reason (null), or the outcome CODEX_REASONS gives the reason. Or
    {"ok": false, "error": why} when nothing was asked of any server: the
    request is malformed, the home is not this helper's to serve, or its
    owner's child could not be started. It takes CODEX_SECONDS and a moment
    more at the most."""
    if not codex_request_fits(request):
        return {"ok": False, "error": "malformed request"}
    home, owner = codex_home_of(request)
    if owner is None:
        return {"ok": False, "error": "not allowed"}
    job = dict((name, request[name]) for name in ("call", "command", "cwd", "allow"))
    job.update(thread=request["thread"].lower(), codex_home=os.path.join(home, ".codex"), base=CODEX_SOCKETS)
    return codex_exchange(owner, json.dumps(job).encode("ascii"))


def codex_home_of(request):
    """(home, owner) of the home a request names, or (None, None) when it is
    not this helper's to serve. Compared with each home as text, so that
    nothing is ever looked up by a path the request names."""
    home = next((each for each in home_dirs() if request["home"] in (each, resolved_home(each))), None)
    owner = home_owner(home) if home is not None else (None, None, None)
    if owner[1] is None or os.geteuid() not in (0, owner[1]):
        return None, None
    return home, owner


def codex_waiting(request):
    """{home, threads}: which of these Codex sessions of `home` wait on an
    approval, by the word of the server that runs them. The Mac asks it of
    sessions that have stood still for a moment: a rollout does not say that a
    prompt is up which a rule of the person's or the `untrusted` policy raised.

    Answers {"ok": true, "waiting": [thread]}, or {"ok": false, "error": why}
    when nothing was asked of any server, or its owner's child was not heard
    from in CODEX_LOOK_SECONDS."""
    threads = request.get("threads")
    if set(request) - {"id", "cmd"} != {"home", "threads"} or not isinstance(request["home"], str) \
            or not isinstance(threads, list) or not 0 < len(threads) <= CODEX_LOOK_MAX \
            or not all(isinstance(each, str) and CODEX_THREAD.fullmatch(each) for each in threads):
        return {"ok": False, "error": "malformed request"}
    home, owner = codex_home_of(request)
    if owner is None:
        return {"ok": False, "error": "not allowed"}
    job = {"look": [each.lower() for each in threads], "thread": "", "call": None, "command": "", "cwd": "",
           "codex_home": os.path.join(home, ".codex"), "base": CODEX_SOCKETS}
    said = codex_look(owner, json.dumps(job).encode("ascii"), len(threads))
    if said is None:
        return {"ok": False, "error": "no word from its owner's child"}
    return {"ok": True, "waiting": [each for each, digit in zip(threads, said) if digit == "1"]}


def codex_look(owner, job, count):
    """The `count` digits a child of `owner`'s says of the sessions in `job`,
    or None when it could not be started, or did not say them in time. It is
    theirs, as codex_exchange has it, so it can say nothing else."""
    key, deadline, said = (owner[1], STEP_NAME), time.monotonic() + CODEX_LOOK_SECONDS, b""
    parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        try:
            check_unreaped(key)
            proc = spawn_step(owner, CODEX_STEP, "-", child)
        except (OSError, subprocess.SubprocessError, ValueError):
            return None
        finally:
            child.close()
        whole = None
        try:
            parent.settimeout(CODEX_LOOK_SECONDS)
            parent.sendall(as_job(job))
            while len(said) <= count:
                parent.settimeout(max(deadline - time.monotonic(), 0))
                heard = parent.recv(count + 1 - len(said))
                if not heard:
                    break
                said += heard
            whole = re.fullmatch(rb"([01]{%d})\n" % count, said)
        except Exception:
            pass
        finally:
            if whole is None:
                kill_child(proc, key)
        if whole is None:
            return None
        end_step(proc, key)
        return whole.group(1).decode("ascii")
    finally:
        parent.close()


def codex_request_fits(request):
    """Whether a codex_answer request is one this can carry out: every field
    there, of its type and size, and none this does not know. A field is there
    to be checked, and one left out or passed over would be a check less."""
    limits = {"home": CODEX_TEXT_MAX, "thread": CODEX_TEXT_MAX, "call": CODEX_TEXT_MAX,
              "command": CODEX_COMMAND_MAX, "cwd": CODEX_TEXT_MAX}
    if set(request) - {"id", "cmd"} != set(limits) | {"allow"} or not isinstance(request["allow"], bool):
        return False
    for name, limit in limits.items():
        text = request[name]
        if name == "call" and text is None:
            continue
        try:
            if not isinstance(text, str) or len(text.encode("utf-8")) > limit:
                return False
        except UnicodeEncodeError:
            return False
    return CODEX_THREAD.fullmatch(request["thread"]) is not None and request["call"] != "" \
        and request["cwd"].startswith("/")


def codex_exchange(owner, job):
    """codex_answer's reply, once a child of `owner`'s has carried out `job` or
    could not.

    The child runs as the home's owner, who may take it over where same-uid
    attach is allowed, so what it says is their word, and it can say nothing
    but CODEX_WORDS. One that says anything else may have sent the answer. One
    that ends or is killed in silence has not, for it says so before it sends
    one.

    The job goes to it over the socketpair, never in its arguments or its
    environment, where the command could be read. And everything together has
    CODEX_SECONDS, so no owner's server, or child, holds up the requests of
    others for longer."""
    key, deadline, said = (owner[1], STEP_NAME), time.monotonic() + CODEX_SECONDS, b""
    parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)

    def left():
        return max(deadline - time.monotonic(), 0)

    def listen():
        nonlocal said
        while len(said) <= CODEX_WORD_MAX:
            parent.settimeout(left())
            heard = parent.recv(CODEX_WORD_MAX)
            if not heard:
                return
            said += heard
    try:
        try:
            check_unreaped(key)
            proc = spawn_step(owner, CODEX_STEP, "-", child)
        except (OSError, subprocess.SubprocessError, ValueError) as error:
            return {"ok": False, "error": "cannot start an exchange as the owner: %s" % error_text(error)}
        finally:
            child.close()
        try:
            parent.settimeout(left())
            parent.sendall(as_job(job))
            listen()
        except Exception:
            # An error from here on does not tell whether an answer went out.
            # What the child has said does.
            pass
        finally:
            silence = "unchecked" if left() else "slow"
            if said not in CODEX_WORDS:
                kill_child(proc, key)
        if said in CODEX_WORDS:
            end_step(proc, key)
        else:
            # It says nothing more now, so this is all there is to know.
            try:
                listen()
            except Exception:
                pass
    finally:
        parent.close()
    unsaid = ("unconfirmed", "unconfirmed") if said else ("refused", silence)
    outcome, reason = CODEX_WORDS.get(said, unsaid)
    return {"ok": True, "outcome": outcome, "reason": reason}


# kimi_events. The [[hooks]] schema of a Kimi-family build is a strict
# enum, and one name it does not know drops the whole hooks section (see
# CLAUDE.md, "Things not to do"). The enum is printed verbatim when doctor
# meets a name it does not know, so a throwaway home holding one bogus
# event lists exactly what that build allows.
KIMI_BINARIES = ("kimi", "kimi-code", "bearcode")
KIMI_PROBE_EVENT = "SwarmBarProbeEvent"
KIMI_PROBE_CONFIG = '[[hooks]]\nevent = "%s"\ncommand = "true"\n' % KIMI_PROBE_EVENT
KIMI_DOCTOR_SECONDS = 15
EVENT_NAME = re.compile(r"^[A-Z][A-Za-z0-9]*$")
ANSI_ESCAPE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def accepted_events(text):
    """The event names a doctor error lists after "expected one of", in
    order, or None when it lists none.

    Today's builds print `expected one of "PreToolUse"|"Stop"|...`. Quoted
    names are taken whatever the quotes and separators; with no quotes the
    list is split on |, commas, "or" and "and". A line naming the event
    field is preferred, since other config errors print the same phrase.
    """
    lines = ANSI_ESCAPE.sub("", text or "").splitlines()
    ordered = [l for l in lines if "event" in l] + [l for l in lines if "event" not in l]
    for line in ordered:
        index = line.lower().find("expected one of")
        if index < 0:
            continue
        rest = line[index + len("expected one of"):]
        names = re.findall(r"[\"'`]([A-Za-z][A-Za-z0-9_]*)[\"'`]", rest)
        if not names:
            names = [part.strip(" \t:[]().") for part in
                     re.split(r"\s*(?:[|,]|\bor\b|\band\b)\s*", rest)]
        found = []
        for name in names:
            if EVENT_NAME.match(name) and name != KIMI_PROBE_EVENT and name not in found:
                found.append(name)
        if found:
            return found
    return None


def kimi_executable(binary):
    """The vetted realpath of the build a kimi_events request names, or None."""
    build = kimi_build(binary)
    return build[1] if build is not None else None


def kimi_build(binary):
    """(found, realpath) of the build a kimi_events request names, or None.

    A plain name must be one of the family's own and is found on PATH;
    anything else must be an absolute path to an executable file. Either
    way the name it was asked by, or the file it resolves to, must be a
    Kimi-family name, or the BearCode bundle agent_name recognizes, so a
    request cannot run an arbitrary program. The realpath is what runs,
    never a name that could be repointed in between."""
    if not isinstance(binary, str) or not binary or "\x00" in binary:
        return None
    if binary in KIMI_BINARIES:
        # A relative PATH entry would find whatever the current directory
        # holds.
        found = shutil.which(binary)
        if not found or not os.path.isabs(found):
            return None
    elif os.path.isabs(binary) and ".." not in binary.split("/"):
        found = binary
    else:
        return None
    try:
        real = real_path(found)
    except OSError:
        return None
    if not os.path.isfile(real) or not os.access(real, os.X_OK):
        return None
    if os.path.basename(found) in KIMI_BINARIES or os.path.basename(real) in KIMI_BINARIES \
            or real.endswith("/" + BEARCODE_ARGS):
        return found, real
    return None


def link_locations(path):
    """Where each symlink on the way from `path` to its file lives: the
    link itself, inside its own directory's realpath. Whoever can change
    one of those can repoint the name, so each is vetted like the file it
    leads to. None for a chain too long to follow."""
    locations = []
    current = path
    for _ in range(40):
        if not os.path.islink(current):
            return locations
        try:
            location = os.path.join(real_path(os.path.dirname(current)),
                                    os.path.basename(current))
            target = os.readlink(location)
        except OSError:
            return None
        locations.append(location)
        current = os.path.join(os.path.dirname(location), target)
    return None


def root_only_path(path):
    """Whether only root can have changed a file: it and every directory
    above it are root's and writable by nobody else."""
    current = path
    while True:
        try:
            info = os.lstat(current)
        except OSError:
            return False
        if info.st_uid != 0 or not only_owner_can_write(info):
            return False
        parent = os.path.dirname(current)
        if parent == current:
            return True
        current = parent


def doctor_identity(home, executable, found=None):
    """subprocess options that run doctor as the owner of the home being
    configured, or None when it must not run at all. As root, it runs as
    root only for root's own home and only a build nobody but root can
    have changed: anything else would hand root to whoever could. That
    holds for the name it was found by as much as for the file, since a
    link in a directory someone else can write is theirs to repoint, so
    every link from `found` to the file is vetted too. Another user's home
    gets the same rule with that user beside root (path_trusted_for): the
    request names the build, and one owned or reachable by a third account
    would run that account's program as the home's owner. {} means run as
    this process."""
    user, uid, gid = home_owner(home)
    if uid is None:
        return None
    if os.geteuid() != 0:
        return {} if uid == os.geteuid() else None
    links = link_locations(found) if found is not None else []
    if uid == 0:
        if links is None or not root_only_path(executable) \
                or not all(root_only_path(link) for link in links):
            return None
        return {}
    if links is None or not path_trusted_for(executable, uid) \
            or not all(path_trusted_for(link, uid) for link in links):
        return None
    return {"user": uid, "group": gid, "extra_groups": supplementary_groups(user, gid)}


def same_entry(info, other):
    return (info.st_dev, info.st_ino) == (other.st_dev, other.st_ino)


def kimi_probe_home(readable):
    """A new directory holding the probe config and nothing else, for doctor
    to be pointed at, as its path. `readable` lets another user's doctor
    read it: the config names a bogus event and nothing more, so there is
    nothing in it to keep private. Raises OSError.

    Root writes here, so once the directory is made it is only ever reached
    through a descriptor, opened without following a link; the config is
    created in it, never opened; and both get their modes through their
    descriptors. Whoever could rename either, or put a link in its place,
    then changes nothing outside. A directory of root's own moved into its
    place would still be opened up to everyone, so it must also be as it
    was made, empty and owned by whoever made the config. And if either
    name no longer leads to what was made, doctor is not run on it."""
    path = tempfile.mkdtemp(prefix="swarmbar-kimi-")
    directory, config = os.open(path, DIRECTORY_FLAGS), None
    try:
        made = os.fstat(directory)
        if os.listdir(directory):
            raise OSError(errno.EPERM, "the directory made for it was replaced")
        config = os.open("config.toml", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                         0o600, dir_fd=directory)
        with os.fdopen(config, "w") as handle:
            handle.write(KIMI_PROBE_CONFIG)
            handle.flush()
            if os.fstat(config).st_uid != made.st_uid:
                raise OSError(errno.EPERM, "the directory made for it was replaced")
            if readable:
                os.fchmod(config, 0o644)
                os.fchmod(directory, 0o755)
            if not same_entry(os.fstat(config), os.stat("config.toml", dir_fd=directory,
                                                        follow_symlinks=False)) \
                    or not same_entry(made, os.lstat(path)):
                raise OSError(errno.EPERM, "the directory made for it was replaced")
    except BaseException:
        # Only the entry made here goes, and the directory only once it is
        # empty: what is in one that was put in its place is not this one's.
        try:
            if config is not None:
                os.unlink("config.toml", dir_fd=directory)
            os.rmdir(path)
        except OSError:
            pass
        raise
    finally:
        os.close(directory)
    return path


def kimi_events(request):
    """{binary, home}: the hook event names that build accepts, asked as
    the owner of the home being configured, as {"events": [...]}, or
    {"events": null, "error": why}."""
    binary = request.get("binary")
    build = kimi_build(binary)
    found, executable = build if build is not None else (None, None)
    if executable is None:
        if binary in KIMI_BINARIES:
            return {"events": None, "error": "%s is not on PATH" % binary}
        return {"events": None, "error": "not a Kimi-family binary"}
    home = request.get("home")
    homes = dict((resolved_home(h), h) for h in home_dirs())
    home = homes.get(resolved_home(home)) if isinstance(home, str) and "\x00" not in home else None
    if home is None:
        return {"events": None, "error": "not a home"}
    # The sudo rule lets its login send any request, and the Mac never
    # asks this through it, so a program the request names runs only as
    # the login who invoked sudo.
    if narrow_rule_run() and home_owner(home)[1] != sudo_caller_uid():
        return {"events": None, "error": "refused under the SwarmBar sudo rule for %s" % home}
    ids = doctor_identity(home, executable, found)
    if ids is None:
        return {"events": None, "error": "will not run %s for %s" % (executable, home)}
    try:
        temp = kimi_probe_home(readable=bool(ids))
    except OSError as error:
        return {"events": None, "error": "cannot make a config for doctor: %s" % error_text(error)}
    try:
        real_home = resolved_home(home)
        if ids:
            # Never root's PATH for another user: the system's, then the
            # owner's own, where kimi and bun-installed builds live.
            search = ":".join(["/usr/local/bin", "/usr/bin", "/bin",
                               os.path.join(real_home, ".local", "bin"),
                               os.path.join(real_home, ".bun", "bin")])
        else:
            search = os.environ.get("PATH") or "/usr/local/bin:/usr/bin:/bin"
        env = {"PATH": search, "HOME": real_home, "KIMI_CODE_HOME": temp}
        if os.environ.get("LANG"):
            env["LANG"] = os.environ["LANG"]
        try:
            done = run_command([executable, "doctor"], timeout=KIMI_DOCTOR_SECONDS,
                               env=env, cwd=temp, start_new_session=True, **ids)
        except subprocess.TimeoutExpired:
            return {"events": None, "error": "doctor timed out"}
        except (OSError, subprocess.SubprocessError, ValueError) as error:
            return {"events": None, "error": "cannot run doctor: %s" % error_text(error)}
    finally:
        shutil.rmtree(temp, ignore_errors=True)
    text = (done.stdout or b"").decode("utf-8", "replace") + "\n" \
        + (done.stderr or b"").decode("utf-8", "replace")
    events = accepted_events(text)
    if events is None:
        return {"events": None, "error": "doctor did not list the events it accepts"}
    return {"events": events}


def read_lines(sock, stopping, limit):
    """Lines from a socket that has a timeout, until EOF, `stopping()` or a
    line longer than `limit`, which is never handed over: parsing one holds
    up every thread of this process until it is done.

    The broker's sockets carry a send timeout, which python applies to
    reads as well, so a quiet connection times out on every read and is
    simply read again."""
    # A bytearray, since a long line comes in many reads, and joining each to
    # the last copied all of the line so far.
    buffered = bytearray()
    while True:
        try:
            chunk = sock.recv(65536)
        except socket.timeout:
            if stopping():
                return
            continue
        except OSError:
            return
        if not chunk:
            return
        buffered += chunk
        if b"\n" in chunk:
            # All at once: taking them one by one copied the rest of the
            # read for each, and the other end chooses how short they are.
            lines = bytes(buffered).split(b"\n")
            buffered = bytearray(lines.pop())
            for line in lines:
                if len(line) > limit:
                    return
                yield line
        if len(buffered) > limit:
            return


def parse_line(line):
    """A JSON object, or None for anything else, deeply nested input included."""
    try:
        message = loads_untrusted(line.decode("utf-8"))
    except (ValueError, RecursionError):
        return None
    return message if isinstance(message, dict) else None


def mac_can_read(value):
    """Whether the Mac can read parsed JSON once this helper has written it
    out again. See MAC_JSON_DEPTH. A level at a time: a call for each value
    cost ten times what parsing them did."""
    level = [value]
    for _ in range(MAC_JSON_DEPTH):
        inner = []
        for item in level:
            if isinstance(item, dict):
                inner.extend(item.values())
            elif isinstance(item, list):
                inner.extend(item)
            elif isinstance(item, float):
                # Not 0 for the infinities, nor for NaN, which equals nothing.
                if item - item != 0:
                    return False
            elif isinstance(item, int) and not -MAC_INT_LIMIT < item < MAC_INT_LIMIT:
                return False
        if not inner:
            return True
        level = inner
    return False


def encode_lines(messages):
    return b"".join((json.dumps(message) + "\n").encode("utf-8") for message in messages)


def client_gone(sock):
    """Whether a held client has hung up. A bridge sends nothing after its
    request, so a readable socket that peeks empty is one at EOF. poll, not
    select, because select fails outright on a descriptor past 1024, and a
    check that cannot be made keeps holding: the deadline still bounds it."""
    try:
        poller = select.poll()
        poller.register(sock, select.POLLIN)
        if not poller.poll(0):
            return False
        return sock.recv(1, socket.MSG_PEEK) == b""
    except (socket.timeout, BlockingIOError, InterruptedError, ValueError):
        return False
    except OSError:
        return True


def can_write(sock):
    """Whether a short message fits a connection now, without waiting for
    the other end to read. Not one that has been closed since."""
    try:
        poller = select.poll()
        poller.register(sock, select.POLLOUT)
        return bool(poller.poll(0))
    except (OSError, ValueError):
        return False


def drop_connection(sock):
    """Closes a connection so its peer sees EOF, never an answer."""
    try:
        sock.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass


def read_hook_body(handler):
    """The request body, or None when it is too large or malformed."""
    handler.rfile.limit = None
    if "chunked" in handler.headers.get("Transfer-Encoding", "").lower():
        # node's http.request sends chunked unless told a length, and the
        # OpenCode plugin posts through it.
        chunks, held = [], 0
        for _ in range(MAX_HOOK_CHUNKS + 1):
            line = handler.rfile.readline(1024)
            try:
                size = int(line.split(b";", 1)[0].strip(), 16)
            except ValueError:
                return None
            if size == 0:
                for _ in range(MAX_HOOK_TRAILERS):
                    if not handler.rfile.readline(1024).strip():
                        break
                return b"".join(chunks)
            held += size
            if size < 0 or held > MAX_HOOK_BODY:
                return None
            chunk = handler.rfile.read(size)
            if len(chunk) != size:
                return None
            chunks.append(chunk)
            handler.rfile.readline(1024)
        return None
    try:
        length = int(handler.headers.get("Content-Length", "0"))
    except ValueError:
        return None
    if length < 0:
        return None
    if length > MAX_HOOK_BODY:
        while 0 < length <= MAX_HOOK_DRAIN:
            chunk = handler.rfile.read(min(length, 65536))
            if not chunk:
                break
            length -= len(chunk)
        return None
    data = handler.rfile.read(length) if length else b""
    return data if len(data) == length else None


class CountedReader(object):
    """A connection as http.server reads a request from it. All that comes is
    counted, since its home pays for the whole of it, and a head that goes on
    past HOOK_HEAD_MAX is refused the way one of too many lines is."""

    def __init__(self, stream):
        self.stream = stream
        self.taken = 0
        # Until the head is in. A body has limits of its own.
        self.limit = HOOK_HEAD_MAX

    def counted(self, data):
        self.taken += len(data)
        if self.limit is not None and self.taken > self.limit:
            raise http.client.HTTPException("more than %d bytes" % self.limit)
        return data

    def readline(self, size=-1):
        return self.counted(self.stream.readline(size))

    def read(self, size=-1):
        return self.counted(self.stream.read(size))

    def close(self):
        self.stream.close()


class LoopEnded(Exception):
    """Raised in a server's loop to leave it."""


class _QuietServer(socketserver.ThreadingUnixStreamServer):
    """One home's socket. `limit` is how many connections it serves at
    once; one past it is closed as it is accepted, before any thread or
    answer, so a home's owner holding connections open spends only their
    own home's share of this process. The time its threads take is counted
    against the home too, and while it owes any, every connection is closed
    that way."""
    daemon_threads = True
    hub = None
    limit = None

    def __init__(self, *args, **kwargs):
        socketserver.ThreadingUnixStreamServer.__init__(self, *args, **kwargs)
        self.active = 0
        self.active_lock = threading.Lock()
        # The thread its loop runs on, once that has begun, and whether the
        # loop is to end. Not shutdown(): that waits, with no limit, for a
        # loop that may be held up or may never have begun.
        self.loop = None
        self.ending = False

    def serve(self):
        """Begins the loop."""
        loop = threading.Thread(target=self.run_loop, name="swarmbar-hook-server")
        loop.daemon = True
        loop.start()
        self.loop = loop

    def run_loop(self):
        try:
            self.serve_forever(poll_interval=SERVE_POLL_SECONDS)
        except LoopEnded:
            pass

    def service_actions(self):
        """Each time round the loop, at every poll and after every
        connection."""
        self.hub.count()
        if self.ending:
            raise LoopEnded()

    def get_request(self):
        try:
            return socketserver.ThreadingUnixStreamServer.get_request(self)
        except OSError:
            # Most likely there is no descriptor to spare, and on Linux the
            # connection then goes on waiting. Without a rest the loop would
            # be back for it at once, over and over, and its home would pay
            # for what others had used up.
            self.hub.stopped.wait(REFUSAL_SECONDS)
            raise

    def verify_request(self, request, client_address):
        if self.hub.refuses():
            self.hub.stopped.wait(REFUSAL_SECONDS)
            return False
        with self.active_lock:
            if self.limit is not None and self.active >= self.limit:
                return False
            self.active += 1
        return True

    def process_request(self, request, client_address):
        try:
            socketserver.ThreadingUnixStreamServer.process_request(self, request, client_address)
        except BaseException:
            self.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            socketserver.ThreadingUnixStreamServer.process_request_thread(
                self, request, client_address)
        finally:
            self.release()
            self.hub.count()

    def release(self):
        with self.active_lock:
            self.active -= 1

    def handle_error(self, request, client_address):
        # A held client dropped at exit fails its final flush. socketserver
        # would print a traceback to stderr, which is the ssh channel's.
        pass


class HookHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = HOOK_READ_TIMEOUT
    request_read = False

    def setup(self):
        # HOOK_READ_TIMEOUT bounds one read, and a client sending a byte
        # every few seconds would never meet it. The whole request, line,
        # headers and body, must be in by HOOK_REQUEST_SECONDS, or the
        # connection is dropped unanswered. A held request is read long
        # before its wait begins, so holding is untouched.
        http.server.BaseHTTPRequestHandler.setup(self)
        self.rfile = CountedReader(self.rfile)
        self.reaper = threading.Timer(HOOK_REQUEST_SECONDS, self.reap)
        self.reaper.daemon = True
        self.reaper.start()

    def reap(self):
        if not self.request_read:
            drop_connection(self.connection)

    def finish(self):
        self.reaper.cancel()
        try:
            http.server.BaseHTTPRequestHandler.finish(self)
        except OSError:
            pass

    def log_message(self, format, *args):
        pass

    def do_POST(self):
        self.close_connection = True
        self.server.hub.handle_post(self)

    def answer(self, obj):
        data = json.dumps(obj).encode("utf-8")
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(data)
            self.wfile.flush()
        except OSError:
            pass


class BrokerHandler(socketserver.BaseRequestHandler):
    def handle(self):
        hub = self.server.hub
        conn = self.request
        # The 700 directory already keeps everyone else out; this holds even
        # if it were opened. None means the platform would not say, which
        # leaves the directory as the only bound.
        uid = peer_uid(conn)
        if uid is not None and uid not in (hub.uid, 0):
            return
        conn.settimeout(BROKER_SEND_TIMEOUT)
        if not hub.add_follower(conn):
            return
        try:
            for line in read_lines(conn, hub.stop_waiting, MAX_REPLY_LINE):
                with hub.turn:
                    message = parse_line(line)
                if message and message.get("type") == "reply":
                    hub.resolve(message.get("rid"), message.get("body"))
                hub.rest()
        finally:
            hub.remove_follower(conn)


class Held(object):
    """One request waiting for a Mac's decision, and the lines that announce
    it to a follower, kept for those that connect while it waits. Encoded,
    since it may wait for minutes, and parsed, 256 KB of nested lists take
    up some 7 MB."""

    def __init__(self, conn, lines):
        self.conn = conn
        self.lines = lines
        self.done = threading.Event()
        self.body = None
        self.dropped = False
        # Whether this helper's own Mac is told of it.
        self.told = False


# Processor seconds the calling thread has had. Tests replace this.
thread_seconds = time.thread_time


# The relay's locks, in the order a thread may take them: a home's
# `transition`, its `turn`, its `lock`, the send lock of one of its followers
# or `broker_send`, and last the relay's own. Something is waited for, each
# time with a limit, with only three of them held: a step with `transition`,
# and the other end of a connection with the two for sending. Neither a step
# nor another helper needs any of them. Every other lock is for looking
# something up, or for parsing, and is let go of before a thread, a socket, a
# child or the Mac is waited for. What is waited for may need it, and then
# neither comes back, nor does anybody else who asks for that lock.
class HookHome(object):
    """The hook socket for one home, as its owner or as a follower."""

    def __init__(self, relay, home):
        self.relay = relay
        self.home = home
        self.user, self.uid, self.gid = home_owner(home)
        self.directory = os.path.join(home, HOOK_DIR)
        self.lock = threading.Lock()
        # Held across taking ownership and across giving it up, so close()
        # can never release the descriptors a takeover is using.
        self.transition = threading.Lock()
        self.stopped = threading.Event()
        self.closing = False
        self.role = None
        self.dir_fd = None
        self.lock_fd = None
        self.servers = []
        self.followers = {}
        self.pending = {}
        self.broker = None
        self.broker_send = threading.Lock()
        # Follower side: rids the owner holds, and rids whose replayed hook
        # event this Mac already has.
        self.relayed = set()
        self.replayed = set()
        self.error = None
        # Decisions running for this home, past their deadline or not.
        self.deciding = 0
        # Held by whichever thread is parsing or encoding what this home
        # sent. python runs one thread at a time and gives each that is busy
        # the same turn, so sixty-four of one home's left a sixty-fifth of
        # the time for everybody else.
        self.turn = threading.Lock()
        # What each of this home's threads had last been counted for.
        self.counted = threading.local()

    def owner(self):
        return self.user, self.uid, self.gid

    # What this home takes of the process every home shares

    def count(self):
        """Counts against this home the processor time the calling thread
        has had since it last did. Whatever takes something this home's owner
        sent runs on a thread that works for this home alone, and each of
        those calls this, so a thing is paid for by what it took and not by
        what it looks like."""
        now = thread_seconds()
        spent, self.counted.seconds = now - getattr(self.counted, "seconds", 0), now
        self.relay.charge(self.home, work=spent)

    def stop_waiting(self):
        """Whether a thread that waits for something from this home is to
        stop, which it asks each time it wakes with nothing to do. It pays for
        having woken there and then, and what the home earns meanwhile covers
        that many times over. Left until something came, a few microseconds
        each time were seconds after a day, and a home's first requests after
        a quiet weekend were turned away for them."""
        self.count()
        return self.closing

    def refuses(self):
        """Whether this home owes time, so that whoever is asking for some
        goes unheard. Each that does is counted as an event dropped."""
        self.count()
        return self.relay.refuses(self.home)

    def rest(self, sent=False):
        """Where a thread stops between one thing it takes from this home's
        broker or a follower and the next, for as long as the home owes time,
        and with `sent`, events and bytes too. No other home waits with it."""
        self.count()
        owed = self.relay.owed(self.home, sent)
        while owed > MIN_REST_SECONDS and not self.stopped.wait(min(owed, 1)):
            owed = self.relay.owed(self.home, sent)

    # Setup

    def start(self):
        for name in (HOOK_SOCKET, BROKER_SOCKET):
            if len(os.path.join(self.directory, name).encode("utf-8")) > MAX_SOCKET_PATH:
                raise HookHomeError("socket path too long")
        if self.uid is None:
            raise HookHomeError("cannot examine home")
        try:
            self.dir_fd, self.lock_fd = run_as_user(self.owner(), "prepare", self.directory)
        except (OSError, HookHomeError) as error:
            raise HookHomeError(error_text(error))
        with self.transition:
            if self.try_lock():
                try:
                    self.become_owner()
                except (OSError, HookHomeError) as error:
                    self.release()
                    raise HookHomeError(error_text(error))
                return
        self.role = "follower"
        thread = threading.Thread(target=self.follow, name="swarmbar-follower")
        thread.daemon = True
        thread.start()

    def try_lock(self):
        try:
            fcntl.flock(self.lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except (OSError, TypeError):
            return False

    def become_owner(self):
        """Binds and serves both sockets, or neither: a home with a loop for
        only one of them would seem to be served and never be tried again.
        Only the lock holder ever gets here, and its step holds the lock with
        it, so the stale ones that removes are never a live owner's, even
        when this helper has gone before the step is done. The caller holds
        `transition`."""
        if self.closing:
            return
        fds = run_as_user(self.owner(), "bind", self.directory, self.lock_fd)
        servers = []
        try:
            for name, handler in ((HOOK_SOCKET, HookHandler), (BROKER_SOCKET, BrokerHandler)):
                server = _QuietServer(os.path.join(self.directory, name), handler,
                                      bind_and_activate=False)
                servers.append(server)
                server.socket.close()
                server.socket = socket.socket(fileno=fds.pop(0))
                server.hub = self
                server.limit = MAX_HOOK_CONNECTIONS if handler is HookHandler else MAX_FOLLOWERS
            for server in servers:
                server.serve()
        except (OSError, RuntimeError) as error:
            # No descriptor to spare, or no thread.
            for fd in fds:
                os.close(fd)
            self.take_down(servers)
            raise HookHomeError(error_text(error))
        with self.lock:
            self.servers = servers
            self.role = "owner"
            self.error = None

    def take_down(self, servers):
        """Ends the loops of `servers` and closes their sockets."""
        for server in servers:
            server.ending = True
        deadline = time.monotonic() + STOP_SECONDS
        for server in servers:
            if server.loop is not None:
                server.loop.join(max(deadline - time.monotonic(), 0))
            server.server_close()

    # Follower

    def follow(self):
        """Relays the owner's events until the connection drops, then tries
        the lock at once, so a clean owner exit hands over immediately.
        Otherwise it waits LOCK_RETRY_SECONDS between rounds."""
        while not self.closing:
            if self.take_over():
                return
            # Not while this helper's Mac could be shown nothing: see leave.
            conn = self.connect_broker() if self.relay.has_room(self.home) else None
            if conn is not None:
                self.read_broker(conn)
                if self.take_over():
                    return
            # Each round is paid for as it is made: see stop_waiting.
            self.count()
            if self.stopped.wait(LOCK_RETRY_SECONDS):
                return

    def take_over(self):
        """True when this follower is done following: it took the lock, or
        it is closing."""
        with self.transition:
            if self.closing:
                return True
            if not self.try_lock():
                return False
            # The owner is really gone, and whatever it held died with it:
            # the agent has fallen back to its own prompt.
            lost, self.relayed, self.replayed = self.relayed, set(), set()
            for rid in sorted(lost):
                self.relay.emit(self.resolved(rid))
            try:
                self.become_owner()
                return True
            except (OSError, HookHomeError) as error:
                self.error = error_text(error)
                fcntl.flock(self.lock_fd, fcntl.LOCK_UN)
                return False

    def connect_broker(self):
        try:
            (fd,) = run_as_user(self.owner(), "connect", self.directory)
        except (OSError, HookHomeError, ValueError):
            return None
        conn = socket.socket(fileno=fd)
        conn.settimeout(BROKER_SEND_TIMEOUT)
        with self.lock:
            if self.closing:
                conn.close()
                return None
            self.broker = conn
        return conn

    def read_broker(self, conn):
        """Relays until the connection drops. Dropping clears nothing: the
        owner may simply have let this follower go, and its holds are still
        open. Only a resolution, the owner's "pending" list on reconnect, or
        taking the lock from a dead owner clears a row.

        The broker may be the home's own user, sending as fast as this
        reads. So each line is counted before it is parsed, whatever it
        turns out to be, and the next is not looked at while the home owes
        for the last: past its rate a flood waits on its own socket. Nothing
        is dropped for that, since an owner sends no more than its home may,
        and what it does send may come bunched together."""
        try:
            for line in read_lines(conn, self.stop_waiting, MAX_RELAYED_EVENT):
                self.relay.charge(self.home, size=len(line))
                message = parse_line(line)
                if message is not None:
                    self.relay_message(message)
                self.rest(sent=True)
        finally:
            with self.lock:
                self.broker = None
            conn.close()

    def resolved(self, rid):
        """The event that ends a hold. It names its home, so that it counts
        against that home and no other."""
        return {"event": "hook_resolved", "rid": rid, "home": self.home}

    def leave(self):
        """Lets the owner go, because it is holding a request this helper's
        Mac cannot be shown: it is not reading, and as much waits for it as
        may. The owner counts each follower as a Mac that could answer, so
        one that stayed would have an agent wait out the hold for nobody.
        Only this helper leaves. The owner's own Mac, or another behind it,
        may well have the request on screen, and an answer from here, even an
        empty one, would take it from them. Once its Mac reads again this
        helper is back (follow), and is told of every hold still open."""
        conn = self.broker
        if conn is not None:
            drop_connection(conn)

    def relay_message(self, message):
        kind, rid = message.get("type"), message.get("rid")
        if not isinstance(rid, str):
            rid = None
        if kind == "pending":
            rids = message.get("rids")
            still = set(r for r in rids if isinstance(r, str)) if isinstance(rids, list) else set()
            for gone in sorted(self.relayed - still):
                self.relay.emit(self.resolved(gone))
            self.relayed &= still
            self.replayed &= still
            return
        if kind == "held":
            if rid is not None and RELAYED_RID.match(rid):
                if rid in self.relayed:
                    self.replayed.add(rid)
                elif len(self.relayed) < MAX_HOLDS:
                    # An owner holds at most MAX_HOLDS here at once, so a
                    # broker announcing more is not one, and its extra
                    # holds are relayed as plain events.
                    self.relayed.add(rid)
            return
        event = message.get("event")
        if event == "hook" and rid in self.replayed:
            # A replay of a hold this Mac already shows.
            self.replayed.discard(rid)
            return
        if event == "hook_resolved":
            # Only a hold this broker announced is its to end.
            if rid not in self.relayed:
                return
            self.relayed.discard(rid)
            self.replayed.discard(rid)
            self.relay.emit(self.resolved(rid))
            return
        if event == "hook":
            self.relay.charge(self.home, events=1)
            rebuilt = self.followed_hook(message)
            if rebuilt is None:
                if rid in self.relayed:
                    # Nothing any Mac could take, so nobody will hear of it.
                    # The owner is told to let the agent go rather than have
                    # it wait out the hold.
                    self.forward_reply(rid, {})
            elif not self.relay.emit(rebuilt) and rebuilt["held"]:
                # Forgotten, or a replay of it would pass for one this Mac
                # already shows.
                self.relayed.discard(rid)
                self.leave()

    def followed_hook(self, message):
        """A hook event from the broker, rebuilt for this helper's Mac, or
        None when it is malformed.

        The broker is whoever holds this home's lock, which may be the
        home's own user rather than another SwarmBar helper. So nothing it
        says about whose event this is stands: the home and user are this
        hub's own, and the event can reach only this home's rows. It is
        held only when the broker announced the hold first, as the owner
        does; the rest is checked for shape and taken as data."""
        rid, path, body = message.get("rid"), message.get("path"), message.get("body")
        if not isinstance(rid, str) or not RELAYED_RID.match(rid) or not isinstance(path, str) \
                or not HOOK_PATH.match(path) or not isinstance(body, dict) \
                or not mac_can_read(body):
            return None
        account = message.get("account")
        if isinstance(account, str) and len(account) > HOOK_HEADER_MAX:
            return None
        rebuilt = {
            "event": "hook",
            "rid": rid,
            "home": self.home,
            "user": self.user,
            "path": path,
            "account": account if isinstance(account, str) else None,
            "peer": peer_names(message.get("peer")),
            # Only a process this helper sees running as this home's owner,
            # never another account's that the broker named.
            "agent": home_agent(message.get("agent"), self.uid),
            "body": body,
            "held": message.get("held") is True and rid in self.relayed,
        }
        try:
            if len(json_line(rebuilt)) > MAX_RELAYED_EVENT:
                return None
        except (ValueError, TypeError, RecursionError):
            return None
        return rebuilt

    def forward_reply(self, rid, body):
        """Passes a reply on to the owner this home is followed at. True once
        it is sent, and only for a hold that owner has announced and not
        ended, since no other could take it.

        Never waited for. The thread that answers the Mac's requests, for
        every home, passes these on, and a broker that does not read could
        otherwise keep it for BROKER_SEND_TIMEOUT each time."""
        conn = self.broker
        if conn is None or rid not in self.relayed:
            return False
        with self.broker_send:
            try:
                if not can_write(conn):
                    return False
                conn.sendall(encode_lines([{"type": "reply", "rid": rid, "body": body}]))
                return True
            except OSError:
                drop_connection(conn)
                return False

    # Owner

    def add_follower(self, conn):
        """Registers a follower and replays the open holds to it. The send
        lock is taken before the follower is visible to broadcasts, so
        nothing about a hold can reach it ahead of the replay."""
        send_lock = threading.Lock()
        with self.lock:
            if self.closing:
                return False
            self.followers[conn] = send_lock
            open_holds = [(rid, held.lines) for rid, held in self.pending.items()
                          if not held.done.is_set()]
            send_lock.acquire()
        try:
            conn.sendall(encode_lines([{"type": "pending", "rids": [rid for rid, _ in open_holds]}])
                         + b"".join(lines for _, lines in open_holds))
        except OSError:
            drop_connection(conn)
        finally:
            send_lock.release()
        return True

    def remove_follower(self, conn):
        with self.lock:
            self.followers.pop(conn, None)

    def follower_count(self):
        with self.lock:
            return len(self.followers)

    def broadcast(self, lines, wait=True):
        """Sends encoded lines to every follower in one write each. One that
        cannot take them in BROKER_SEND_TIMEOUT is dropped, and reconnects.
        Without `wait`, one that cannot take them now goes without."""
        with self.lock:
            followers = list(self.followers.items())
        for conn, send_lock in followers:
            failed = False
            if not send_lock.acquire(blocking=wait):
                continue
            try:
                if wait or can_write(conn):
                    conn.sendall(lines)
            except OSError:
                failed = True
            finally:
                send_lock.release()
            if failed:
                drop_connection(conn)
                self.remove_follower(conn)

    def publish(self, message, lines=None):
        """To every follower first, then queued for this helper's Mac, so a
        Mac that is not reading delays nobody. Returns whether that Mac will
        see it. `lines` is what followers are sent, when it is not just the
        message."""
        if lines is None and self.follower_count():
            with self.turn:
                lines = encode_lines([message])
        if lines is not None:
            self.broadcast(lines)
        with self.turn:
            return self.relay.emit(message)

    def resolve(self, rid, body):
        """Answers a held request with the first reply to reach it. True
        when that was this one: a reply that came second settled nothing,
        and its Mac must not say that it did."""
        if not isinstance(rid, str) or not isinstance(body, dict):
            return False
        with self.lock:
            held = self.pending.get(rid)
            if held is None or held.done.is_set():
                return False
            held.body = body
            held.done.set()
        return True

    def permission_check(self, sock, body):
        """(peer, holdable, agent) for a PermissionRequest. The Grok session
        check runs only for a chain that already proves claude. The agent
        process (peer_agent) is looked up only where the nearest agent is a
        Kimi-family one: it is never held, and the Mac answers it by
        keystrokes only into that process, so it must be this home's
        owner's (home_agent)."""
        peer = peer_names(peer_chain(sock))
        if nearest_agent(peer) in KIMI_AGENTS:
            return peer, False, home_agent(peer_agent(sock), self.uid)
        if not is_holdable("PermissionRequest", peer):
            return peer, False, None
        return peer, not grok_session(self.home, body.get("session_id"), self.turn), None

    def decide(self, sock, body):
        """permission_check, bounded at DECIDE_SECONDS and by this home's
        MAX_DECIDING share. A late or refused decision is ([], False, None):
        answered {} at once, so the agent shows its own prompt."""
        refused = ([], False, None)
        with self.lock:
            if self.deciding >= MAX_DECIDING:
                return refused
            self.deciding += 1

        def work():
            try:
                return self.permission_check(sock, body)
            finally:
                self.count()
                with self.lock:
                    self.deciding -= 1
        try:
            return bounded(work, DECIDE_SECONDS, refused)
        except RuntimeError:
            # No thread could be started, so work() never ran.
            with self.lock:
                self.deciding -= 1
            return refused

    def hear(self, body, size):
        """The body of a request that took `size` bytes, parsed, or None when
        it is no JSON object the Mac could read, or its home is not to be
        heard. A request that is over its home's rate, or whose home owes
        time, is answered like any that is not forwarded, before it is parsed
        or anything is looked up for it: no Mac hears of it, so nothing could
        answer it, and its agent shows its own prompt."""
        if not self.relay.admit(self.home, size):
            return None
        if not self.turn.acquire(timeout=TURN_SECONDS):
            self.relay.drop(self.home)
            return None
        try:
            # Asked again, since as many as a home may have can all be
            # accepted before the first of them is counted.
            if self.refuses():
                return None
            payload = parse_line(body)
            if payload is not None and not mac_can_read(payload):
                payload = None
            self.count()
            return payload
        finally:
            self.turn.release()

    def handle_post(self, handler):
        match = HOOK_PATH.match(handler.path)
        try:
            body = read_hook_body(handler)
        except OSError:
            body = None
        handler.request_read = True
        account = handler.headers.get("X-Claude-Account", "").strip() or None
        payload = self.hear(body, handler.rfile.taken) if body is not None else None
        # A follower takes no longer account either (followed_hook).
        if match is None or payload is None or self.closing \
                or (account is not None and len(account) > HOOK_HEADER_MAX):
            handler.answer({})
            return
        event = match.group(1)
        # Only a PermissionRequest needs the peer, and it is bounded: a late
        # decision is a refusal. Every other event is answered without one.
        peer, holdable, agent = [], event == "OpenCodePermission", None
        if event == "PermissionRequest":
            peer, holdable, agent = self.decide(handler.connection, payload)
        message = {
            "event": "hook",
            "rid": uuid.uuid4().hex,
            "home": self.home,
            "user": self.user,
            "path": "/hook/" + event,
            "account": account,
            "peer": peer,
            "agent": agent,
            "body": payload,
            "held": holdable,
        }
        if holdable:
            # The message has it, and hold lets go of it there.
            del body, payload
            self.hold(handler, message)
            return
        # Answered before anything else happens, Grok above all: the Macs
        # are only told afterwards, for status.
        handler.answer({})
        self.publish(message)

    def can_answer(self, held):
        """Whether any Mac could answer a hold: this helper's own, if it was
        told of it and has been heard from lately, or one behind a follower,
        which leaves when its Mac cannot be told."""
        return (held.told and self.relay.mac_live()) or self.follower_count() > 0

    def hold(self, handler, message):
        rid = message["rid"]
        with self.turn:
            held = Held(handler.connection, encode_lines([{"type": "held", "rid": rid}, message]))
        deadline = time.monotonic() + HOLD_SECONDS
        with self.lock:
            if self.closing:
                drop_connection(held.conn)
                return
            full = len(self.pending) >= MAX_HOLDS
            if not full:
                self.pending[rid] = held
        if full:
            message["held"] = False
            handler.answer({})
            self.publish(message)
            return
        held.told = self.publish(message, held.lines)
        # From here on its lines are enough: see Held.
        message.clear()
        if not self.can_answer(held):
            # No Mac will see this request, or none is awake to answer it,
            # and waiting out the hold would only stall the agent.
            self.resolve(rid, {})
        # What it took so far, rather than when the wait is over.
        self.count()
        gone = False
        while not held.done.is_set():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            if held.done.wait(min(HOLD_POLL_SECONDS, remaining)):
                break
            # Each look is paid for as it is made: see stop_waiting.
            self.count()
            if client_gone(held.conn):
                gone = True
                break
            if not self.can_answer(held):
                # The Mac went quiet mid-hold, or the last follower left, and
                # nobody is there to answer instead: let the agent show its
                # own prompt.
                self.resolve(rid, {})
        with self.lock:
            self.pending.pop(rid, None)
            dropped, body = held.dropped, held.body
        if dropped:
            # The helper is exiting. The connection was shut with no answer,
            # so the agent falls back to its own prompt.
            return
        if not gone:
            handler.answer(body if body is not None else {})
        # A few words, which wait for no turn: until they are out, a row goes
        # on offering Approve.
        over = self.resolved(rid)
        self.broadcast(encode_lines([over]))
        self.relay.emit(over)

    # Shutdown

    def release(self):
        for name in ("lock_fd", "dir_fd"):
            fd = getattr(self, name)
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass
                setattr(self, name, None)

    def close(self):
        """Drops every held request with no answer, then gives up the
        sockets and the lock, in that order, so the next helper can take
        over the moment its broker connection closes."""
        with self.lock:
            self.closing = True
            dropped = list(self.pending.items())
            for _, held in dropped:
                held.dropped = True
                held.done.set()
                drop_connection(held.conn)
            broker = self.broker
        self.stopped.set()
        if dropped:
            # Whoever has no room for it finds out when the connection goes,
            # which is next. Waited for, a few followers of one home's owner
            # that never read would keep every home after it as it is.
            self.broadcast(encode_lines([self.resolved(rid) for rid, _ in dropped]), wait=False)
        with self.transition:
            with self.lock:
                servers, self.servers = self.servers, []
                followers = list(self.followers)
            if servers and self.dir_fd is not None:
                # unlinkat through the directory this helper opened. Removing
                # a name never touches the file behind it.
                for name in (HOOK_SOCKET, BROKER_SOCKET):
                    try:
                        os.unlink(name, dir_fd=self.dir_fd)
                    except OSError:
                        pass
            self.release()
        for conn in followers:
            drop_connection(conn)
        if broker is not None:
            drop_connection(broker)
        self.take_down(servers)


class HomeShare(object):
    """One home's part of this helper and of its line to its Mac: what the
    home may still send and have done for it, what of it waits, and the
    holds the Mac has been told of and not yet that they are over. Read and
    changed under the relay's lock."""

    def __init__(self, now):
        self.events, self.bytes, self.work = HOME_EVENT_BURST, HOME_BYTE_BURST, HOME_WORK_BURST
        self.filled = now
        # Lines as they will be written, oldest first, so that what they
        # take is what they are counted as.
        self.lines = collections.deque()
        self.lines_bytes = 0
        # Bytes written for this home, in step with the others' (next_line).
        self.sent = 0
        self.told = set()
        # Since the last snapshot: dropped for being over the rate, dropped
        # for want of room while the Mac was not reading, and whether any of
        # this home's threads had to wait for it to pay.
        self.hurried = 0
        self.unread = 0
        self.slowed = False

    @property
    def waiting(self):
        return len(self.lines)

    def fill(self, now):
        since, self.filled = max(0, now - self.filled), now
        self.events = min(HOME_EVENT_BURST, self.events + since * HOME_EVENTS_PER_SECOND)
        self.bytes = min(HOME_BYTE_BURST, self.bytes + since * HOME_BYTES_PER_SECOND)
        self.work = min(HOME_WORK_BURST, self.work + since * HOME_WORK_PER_SECOND)

    def take(self, size, now):
        """One event of `size` bytes from the allowance, when it is there."""
        self.fill(now)
        if self.events < 1 or self.bytes < size:
            return False
        self.events -= 1
        self.bytes -= size
        return True


class HookRelay(object):
    """Every hook home this helper serves or follows. `emit` takes one line
    for this helper's Mac; it is write_text except in tests. Events wait for
    one writer thread, so a Mac that stops reading never stalls a request or
    another Mac, and each home has its own share of the wait and of the
    line, so one home's events never stand in another's way."""

    def __init__(self, emit=None, clock=None):
        self.write = emit if emit is not None else write_text
        # Monotonic, and injectable so tests can let a Mac go quiet.
        self.clock = clock if clock is not None else time.monotonic
        # The helper was started by its Mac a moment ago.
        self.last_heard = self.clock()
        self.hubs = {}
        self.lock = threading.Lock()
        self.closed = False
        self.shares = {}
        # The shares with an event waiting, and where the one written last
        # stood in bytes (next_line).
        self.turns = []
        self.reached = 0
        self.ready = threading.Condition(self.lock)
        # All that waits, in events and in bytes.
        self.waiting = 0
        self.waiting_bytes = 0
        self.queue_size = EMIT_QUEUE_SIZE
        writer = threading.Thread(target=self.drain, name="swarmbar-emit")
        writer.daemon = True
        writer.start()

    def heard(self):
        """Notes a request from this helper's Mac, which proves it is awake
        and reading."""
        with self.lock:
            self.last_heard = self.clock()

    def mac_live(self):
        """Whether this helper's Mac was heard from recently enough to
        answer a hold. See MAC_QUIET_SECONDS."""
        with self.lock:
            last = self.last_heard
        return self.clock() - last <= MAC_QUIET_SECONDS

    def share(self, home):
        """A home's share, made on first use. The caller holds the lock."""
        if home not in self.shares:
            self.shares[home] = HomeShare(self.clock())
        return self.shares[home]

    def admit(self, home, size):
        """Whether a home may send one more event, of `size` bytes as it
        arrived. Asked once for each, on its way in and before any work is
        done for it. One that may not is counted against that home and goes
        nowhere."""
        with self.lock:
            share = self.share(home)
            if share.take(size, self.clock()):
                return True
            share.hurried += 1
            return False

    def refuses(self, home):
        """Whether a home owes time and is not to be heard, counting one
        more event dropped when it does."""
        with self.lock:
            share = self.share(home)
            share.fill(self.clock())
            if share.work >= 0:
                return False
            share.hurried += 1
            return True

    def drop(self, home):
        """Counts an event that went nowhere because its home had too much
        else going."""
        with self.lock:
            self.share(home).hurried += 1

    def charge(self, home, events=0, size=0, work=0):
        """Counts what a home has had, whether or not it had that much left:
        what it owes is what it waits for (owed)."""
        with self.lock:
            share = self.share(home)
            share.fill(self.clock())
            share.events -= events
            share.bytes -= size
            share.work -= work

    def owed(self, home, sent=False):
        """Seconds until a home will have paid for the time it has had, and
        with `sent`, for the events and bytes too: what a thread reading its
        broker or a follower waits for. 0 when it owes nothing."""
        with self.lock:
            share = self.share(home)
            share.fill(self.clock())
            waits = [-share.work / HOME_WORK_PER_SECOND]
            if sent:
                waits += [-share.events / HOME_EVENTS_PER_SECOND, -share.bytes / HOME_BYTES_PER_SECOND]
            owed = max(0, *waits)
            share.slowed = share.slowed or owed > MIN_REST_SECONDS
            return owed

    def fits(self, share, size):
        """Whether one more line of `size` may wait for the Mac. The caller
        holds the lock."""
        return share.waiting < EMIT_HOME_SHARE and self.waiting < self.queue_size \
            and share.lines_bytes + size <= EMIT_HOME_BYTES \
            and self.waiting_bytes + size <= EMIT_QUEUE_BYTES

    def has_room(self, home):
        """Whether a home's next event may wait for the Mac, however long."""
        with self.lock:
            return self.fits(self.share(home), MAX_RELAYED_EVENT)

    def emit(self, message):
        """Queues an event for this helper's Mac. False when it was dropped:
        as much as may wait is waiting, for its home or in all.

        The end of a hold is never dropped, since the row would go on
        offering Approve for a request that is over. It takes a place no
        flood can fill: there is one for each held request the Mac was told
        of, and those were let in under their home's share and rate. One
        the Mac was never told of has nothing to end and is not sent, or a
        broker could send them without end."""
        home, rid = message.get("home"), message.get("rid")
        line = json_line(message)
        size = len(line)
        with self.lock:
            share = self.share(home)
            if message.get("event") == "hook_resolved":
                if rid not in share.told:
                    return False
                share.told.discard(rid)
                share.events -= 1
            elif not self.fits(share, size):
                share.unread += 1
                return False
            elif message.get("held"):
                share.told.add(rid)
            if not share.lines:
                share.sent = max(share.sent, self.reached)
                self.turns.append(share)
            share.lines.append(line)
            share.lines_bytes += size
            share.bytes -= size
            self.waiting += 1
            self.waiting_bytes += size
            self.ready.notify()
        return True

    def next_line(self):
        """The next line to write: from the home that has had the least
        written for it, the longest waiting where that is even. One line
        each in turn would hold a home of short events to one for every long
        one of another's, on a link slow enough for lines to wait. A home
        that has been quiet starts level with the rest. The caller holds the
        lock and knows there is one."""
        share = min(self.turns, key=lambda share: share.sent)
        self.turns.remove(share)
        self.reached = share.sent
        line = share.lines.popleft()
        share.sent += len(line)
        if share.lines:
            self.turns.append(share)
        share.lines_bytes -= len(line)
        self.waiting -= 1
        self.waiting_bytes -= len(line)
        return line

    def drain(self):
        while True:
            with self.lock:
                if not self.turns:
                    if self.closed:
                        return
                    self.ready.wait(0.2)
                    continue
                line = self.next_line()
            try:
                self.write(line)
            except Exception:
                # The Mac is gone or going. Its helper exits on stdin EOF.
                pass

    def dropped_warnings(self):
        """What each home lost since the last call, a line for each reason."""
        warnings = []
        with self.lock:
            for home, share in sorted(self.shares.items(), key=lambda item: str(item[0])):
                if share.hurried:
                    warnings.append("dropped %d hook events from %s: over the rate one home may send"
                                    % (share.hurried, home))
                if share.unread:
                    warnings.append("dropped %d hook events from %s: the Mac was not reading"
                                    % (share.unread, home))
                if share.slowed:
                    warnings.append("slowed hook events from %s: more at once than one home may send"
                                    % home)
                share.hurried = share.unread = 0
                share.slowed = False
        return warnings

    def refresh(self):
        """Starts a hub for every newly qualifying home and keeps the rest.
        Returns warnings: homes that cannot be served, which are retried on
        the next refresh, and events dropped since the last one."""
        warnings = self.dropped_warnings()
        for home in hook_homes():
            with self.lock:
                if self.closed:
                    return warnings
                hub = self.hubs.get(home)
            if hub is not None:
                if hub.error:
                    warnings.append("hook socket for %s: %s" % (home, hub.error))
                continue
            hub = HookHome(self, home)
            # Whose steps are being waited for, for refresh_hooks to name.
            self.setting_up = home
            try:
                hub.start()
            except Exception as error:
                # One home is never a reason to leave the rest unserved.
                hub.release()
                warnings.append("hook socket unavailable for %s: %s" % (home, error))
                continue
            finally:
                self.setting_up = None
            with self.lock:
                late = self.closed
                if not late:
                    self.hubs[home] = hub
            if late:
                # The Mac has gone meanwhile. Not under the lock: taking a
                # home down waits for its accept loops, and those ask the
                # relay about every connection.
                hub.close()
                return warnings
        return warnings

    def handle_reply(self, request):
        """The hook_reply request. The rid is answered here when this helper
        holds it, and otherwise passed to the owner holding it, when this
        helper follows that one. With neither, the request is over or never
        was, and saying ok would have the Mac tell its user that an answer
        was delivered which nothing was there to take."""
        rid, body = request.get("rid"), request.get("body")
        if not isinstance(rid, str) or not isinstance(body, dict):
            return {"ok": False, "error": "bad reply"}
        with self.lock:
            hubs = list(self.hubs.values())
        if any(hub.resolve(rid, body) for hub in hubs) \
                or any(hub.forward_reply(rid, body) for hub in hubs):
            return {"ok": True}
        return {"ok": False, "error": "no request here is waiting for that answer"}

    def close(self):
        with self.lock:
            self.closed = True
            hubs = list(self.hubs.values())
        for hub in hubs:
            hub.close()


# The pasted command: `python3 swarmbar-helper.py apply <blob>`, the blob
# being base64 of zlib-compressed JSON, a list of operations. It is how a
# host is set up when the Mac cannot do it over ssh itself (no passwordless
# sudo), so a person runs it, with sudo when every user is watched. It is
# also the only way the narrow sudo rule is ever installed.
SUDOERS_PATH = "/etc/sudoers.d/swarmbar"
SUDOERS_USER = re.compile(r"[a-z_][a-z0-9_-]*[$]?")
SUDOERS_USER_MAX = 32
VISUDO_PATHS = ("/usr/sbin/visudo",)
# A blob is a few configs and maybe the helper's own source. Bounded, so a
# small blob cannot expand into gigabytes.
MAX_OPERATIONS_BYTES = 8 * 1024 * 1024


def narrow_rule_run():
    """Whether this is the installed root helper run by a login user through
    the narrow sudo rule. That rule lets the user run the helper with any
    arguments, so the operations that set the rule up, and the pasted
    command that carries them, must not work through it: the user could
    otherwise widen the rule or replace the program it names."""
    path = globals().get("__file__")
    if not path or os.geteuid() != 0:
        return False
    if os.path.realpath(path) != os.path.realpath(HELPER_PATHS[0]):
        return False
    return os.environ.get("SUDO_UID", "0") not in ("", "0")


def sudo_caller_uid():
    """The uid that invoked sudo, or None when it is not known."""
    try:
        return int(os.environ.get("SUDO_UID", ""))
    except ValueError:
        return None


NARROW_RULE_REFUSAL = {"ok": False, "error": "refused under the SwarmBar sudo rule; "
                       "run the setup command with sudo instead"}


# Where a root helper looks for the programs it starts (ps, tmux, lsof,
# visudo, sudo, a kimi doctor in root's own home). Only those of these
# that nobody but root can change are kept.
ROOT_PATH_CANDIDATES = ("/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin",
                        "/sbin", "/bin", "/snap/bin")


def trusted_root_path(candidates=ROOT_PATH_CANDIDATES):
    """A PATH of the candidate directories only root can change: each one,
    and every directory above it, root's and writable by nobody else. A
    directory that is a link is left out, its target is listed in its own
    right."""
    def real_directory(path):
        try:
            return stat_module.S_ISDIR(os.lstat(path).st_mode)
        except OSError:
            return False
    return ":".join(directory for directory in candidates
                    if real_directory(directory) and root_only_path(directory))


def root_temporary_directory(candidates=("/tmp", "/var/tmp")):
    """The first of `candidates` where root may make a file that nobody else
    can rename or replace: root's own directory, reached through directories
    only root can change, and sticky if others may write in it. None when
    there is none."""
    for path in candidates:
        try:
            real = os.path.realpath(path)
            info = os.stat(real)
        except OSError:
            continue
        if stat_module.S_ISDIR(info.st_mode) and info.st_uid == 0 \
                and (info.st_mode & stat_module.S_ISVTX or only_owner_can_write(info)) \
                and root_only_path(os.path.dirname(real)):
            return real
    return None


def pin_root_path():
    """Replaces PATH with trusted_root_path() when this runs as root, before
    anything starts a program. Under sudo the caller's PATH can arrive
    intact, and every bare name the helper runs (ps, tmux, lsof, sudo,
    visudo, and whatever those start) would otherwise be the caller's
    choice of program, run as root.

    Everything else the caller's environment could choose goes too
    (drop_callers_environment). That takes the SWARMBAR_HELPER_* test
    overrides, which name homes outright with no owned_home check, and
    TMUX_TMPDIR, which names where servers are looked for. Temporary files
    go where only root can move them, never where a variable, or the
    working directory python falls back on, would put them."""
    if os.geteuid() != 0:
        return
    drop_callers_environment()
    os.environ["PATH"] = trusted_root_path() or "/usr/bin:/bin"
    # Root's own directory on every system, if one it may not write in.
    tempfile.tempdir = root_temporary_directory() or "/"


def fsync_directory(directory):
    """Makes a rename in `directory` durable. Best effort: the file is in
    place either way, and a filesystem that cannot sync a directory is not
    a reason to report the install as failed."""
    try:
        fd = os.open(directory, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    except OSError:
        return
    try:
        os.fsync(fd)
    except OSError:
        pass
    finally:
        os.close(fd)


def visudo_path():
    for path in VISUDO_PATHS:
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return shutil.which("visudo")


def helper_destination():
    """Where install_helper puts the helper: root's copy, the one the sudo
    rule names, or the login user's own."""
    if os.geteuid() == 0:
        return HELPER_PATHS[0]
    return os.path.join(os.path.expanduser("~"), USER_HELPER)


def own_bytes():
    path = globals().get("__file__")
    if not path or not os.path.isfile(path):
        return None
    with open(path, "rb") as handle:
        return handle.read()


def install_helper(request, source=None):
    """{dest, expect_sha256}: this file, installed atomically (a temp file
    beside it, then a rename) at helper_destination(), mode 700. It is
    SwarmBar's own file, so replacing the inode is right, unlike an agent's
    config. The bytes are read once, hashed and written as read, so
    expect_sha256, when given, checks exactly what is installed.

    As root the directory must be root's and writable by nobody else: the
    sudo rule runs whatever sits at that path as root, so a directory
    another user can write would let them choose it. The user's own copy
    goes in ~/.swarmbar, which must be theirs and not a link.
    """
    if narrow_rule_run():
        return NARROW_RULE_REFUSAL
    dest = request.get("dest")
    if not isinstance(dest, str) or dest != helper_destination():
        return {"ok": False, "error": "not allowed"}
    expect = request.get("expect_sha256")
    if expect is not None and (not isinstance(expect, str) or not SHA256_HEX.fullmatch(expect)):
        return {"ok": False, "error": "malformed request"}
    if source is None:
        try:
            source = own_bytes()
        except OSError:
            source = None
    if source is None:
        return {"ok": False, "error": "cannot read the helper itself"}
    digest = hashlib.sha256(source).hexdigest()
    if expect is not None and digest != expect:
        return {"ok": False, "error": "changed"}
    directory = os.path.dirname(dest)
    try:
        if os.geteuid() == 0:
            os.makedirs(directory, 0o755, exist_ok=True)
            info = os.stat(directory)
            if info.st_uid != 0 or not only_owner_can_write(info):
                return {"ok": False, "error": "%s is writable by another user" % directory}
        else:
            try:
                os.mkdir(directory, 0o700)
            except FileExistsError:
                pass
            info = os.lstat(directory)
            if not stat_module.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid():
                return {"ok": False, "error": "%s is not this user's own directory" % directory}
            if stat_module.S_IMODE(info.st_mode) != 0o700:
                os.chmod(directory, 0o700)
        fd, temp = tempfile.mkstemp(prefix=".swarmbar-helper.", dir=directory)
    except OSError as error:
        return {"ok": False, "error": "cannot install: %s" % error_text(error)}
    try:
        with os.fdopen(fd, "wb") as handle:
            os.fchmod(fd, 0o700)
            handle.write(source)
            handle.flush()
            os.fsync(fd)
        os.replace(temp, dest)
        fsync_directory(directory)
    except OSError as error:
        return {"ok": False, "error": "cannot install: %s" % error_text(error)}
    finally:
        if os.path.lexists(temp):
            os.unlink(temp)
    return {"ok": True, "installed": dest, "sha256": digest}


# The python the sh prologue at the top of this file runs a root helper with
# on macOS. A test holds the two equal.
ROOT_PYTHON_FRAMEWORK = "/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework"


def root_python_framework_ok(top=ROOT_PYTHON_FRAMEWORK, owner=0, stop=None):
    """Whether the prologue would run the python in `top`: a real directory
    holding Versions/Current/bin/python3, where it and every directory
    above it (up to `stop`, a test's stand-in for the root) belong to
    `owner` and are writable by neither group nor others, and so is every
    entry under it, links excepted from the mode alone. The prologue's
    find applies exactly this; only_owner_can_write's user-private-group
    allowance is deliberately not made, so the two never disagree."""
    current = top
    try:
        if not stat_module.S_ISDIR(os.lstat(top).st_mode):
            return False
        while current != stop:
            info = os.lstat(current)
            if info.st_uid != owner or info.st_mode & 0o022:
                return False
            parent = os.path.dirname(current)
            if parent == current:
                break
            current = parent
        if not os.access(os.path.join(top, "Versions", "Current", "bin", "python3"), os.X_OK):
            return False
        for directory, dirs, files in os.walk(top, onerror=_raise):
            for name in dirs + files:
                info = os.lstat(os.path.join(directory, name))
                if info.st_uid != owner:
                    return False
                if not stat_module.S_ISLNK(info.st_mode) and info.st_mode & 0o022:
                    return False
    except OSError:
        return False
    return True


def _raise(error):
    raise error


def root_interpreter_ok():
    """Whether the python the sudo rule would run is one only root can
    change. Elsewhere than macOS the prologue runs /usr/bin/python3, as
    the #! line always did."""
    if platform.system() != "Darwin":
        return True
    return root_python_framework_ok()


def install_sudoers(request):
    """{user}: /etc/sudoers.d/swarmbar, letting one user run the root helper
    and nothing else without a password. Root only. The rule is written
    to a temp file, checked by visudo, and only then renamed into place,
    mode 440. The temp name has a dot in it, which sudo's includedir skips,
    so an unchecked rule is never live. Once in place the whole
    configuration is checked again, and a failure takes the rule back out:
    a sudoers that does not parse locks everyone out of sudo."""
    if os.geteuid() != 0:
        return {"ok": False, "error": "needs root"}
    if narrow_rule_run():
        return NARROW_RULE_REFUSAL
    user = request.get("user")
    if not isinstance(user, str) or len(user) > SUDOERS_USER_MAX \
            or not SUDOERS_USER.fullmatch(user):
        return {"ok": False, "error": "bad user name"}
    try:
        import pwd
        pwd.getpwnam(user)
    except (ImportError, KeyError):
        return {"ok": False, "error": "no such user: %s" % user}
    # The rule would run the helper as root through its prologue, which
    # refuses any python someone besides root could change. A rule it
    # could never use would only grant what nobody should rely on.
    if not root_interpreter_ok():
        return {"ok": False, "error": "no python here that only root can change, so the "
                "sudo rule could not start the helper; install the Command Line Tools "
                "(xcode-select --install)"}
    visudo = visudo_path()
    if visudo is None:
        return {"ok": False, "error": "visudo not found"}
    rule = "%s ALL=(root) NOPASSWD: %s\n" % (user, HELPER_PATHS[0])
    temp = None
    try:
        fd, temp = tempfile.mkstemp(prefix=".swarmbar.", dir=os.path.dirname(SUDOERS_PATH))
        with os.fdopen(fd, "w") as handle:
            os.fchmod(fd, 0o440)
            handle.write(rule)
            handle.flush()
            os.fsync(fd)
        try:
            checked = run_command([visudo, "-cf", temp], timeout=10)
        except (OSError, subprocess.SubprocessError) as error:
            return {"ok": False, "error": "cannot run visudo: %s" % error_text(error)}
        if checked.returncode != 0:
            said = (checked.stderr or checked.stdout or b"").decode("utf-8", "replace").strip()
            return {"ok": False, "error": "visudo rejected the rule: %s" % said}
        os.replace(temp, SUDOERS_PATH)
        fsync_directory(os.path.dirname(SUDOERS_PATH))
    except OSError as error:
        return {"ok": False, "error": "cannot install the rule: %s" % error_text(error)}
    finally:
        if temp is not None and os.path.lexists(temp):
            os.unlink(temp)
    try:
        whole = run_command([visudo, "-c"], timeout=10)
        failed = whole.returncode != 0
        said = (whole.stderr or whole.stdout or b"").decode("utf-8", "replace").strip()
    except (OSError, subprocess.SubprocessError) as error:
        failed, said = True, error_text(error)
    if failed:
        try:
            os.unlink(SUDOERS_PATH)
            fsync_directory(os.path.dirname(SUDOERS_PATH))
            undone = "the rule was removed"
        except OSError as error:
            undone = "and removing it failed: %s" % error_text(error)
        return {"ok": False, "error": "sudo configuration did not check with the rule in "
                "place (%s); %s" % (said, undone)}
    return {"ok": True, "installed": SUDOERS_PATH}


# Removing a host. Exactly the rule install_sudoers writes, so a rule
# someone wrote by hand, or changed since, is never deleted.
SUDOERS_RULE = re.compile(r"[a-z_][a-z0-9_-]*[$]? ALL=\(root\) NOPASSWD: %s\n"
                          % re.escape(HELPER_PATHS[0]))


# Every helper serving a Mac holds a shared flock on its installed copy for
# its whole life. Uninstall asks for it exclusively: refused means another
# helper, so another Mac, holds it. That is the helper's own evidence,
# where the process table depends on how ps spells python on each system.
_WATCH_LOCK = None


def hold_watch_lock():
    """Takes the shared lock when this process runs the installed copy, and
    never waits for it: a helper must start whatever else is happening.
    Best effort, so a copy run from anywhere else holds none."""
    global _WATCH_LOCK
    path = globals().get("__file__")
    if not path or _WATCH_LOCK is not None:
        return
    try:
        if os.path.realpath(path) != os.path.realpath(helper_destination()):
            return
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return
    _WATCH_LOCK = fd


def lock_held_elsewhere(fd):
    """Whether another open of the file holds a lock that keeps `fd` from
    taking it exclusively. Either way `fd` is left holding it shared again,
    since a failed conversion can drop the lock it had."""
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        held = False
    except OSError:
        held = True
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except OSError:
        pass
    return held


def other_watchers():
    """How many other SwarmBar helpers are running on this host, each one a
    Mac watching it, by the watch lock and by the process table, whichever
    sees more. None when the process table cannot be read, which is never
    taken to mean none. A helper in the table is python running an
    installed copy; sudo's own process, the probe and the pasted setup
    command are not."""
    locked = 1 if _WATCH_LOCK is not None and lock_held_elsewhere(_WATCH_LOCK) else 0
    listed = processes_running_a_helper()
    if listed is None:
        return None
    return max(locked, listed)


# The name of the root helper's file, in the 15 bytes Linux keeps of one.
HELPER_COMM = os.path.basename(HELPER_PATHS[0])[:15]


def may_be_python(name):
    """Whether a program of this name may be python running a helper. macOS
    shows a framework build as ".../Python.app/Contents/MacOS/Python". A
    file whose first line names python itself, as the root helper's did
    until 0.1.19, is on Linux called after the file instead."""
    return name.lower().startswith("python") or name == HELPER_COMM


def processes_running_a_helper():
    """The process table half of other_watchers. Only the arguments of what
    may be python are read. None also when a user who may run a helper,
    root or anyone with a home here, has processes that could not be looked
    at."""
    try:
        table = process_table()
    except TableUnread:
        return None
    matter = {0, os.geteuid()} | set(home_owner(home)[1] for home in home_dirs())
    named = pids_named(table, may_be_python, TABLE_SECONDS)
    if named is None or table.crowded & matter:
        return None
    count, deadline = 0, time.monotonic() + ARGS_BUDGET_SECONDS
    for uid, listed in sorted(table.rows.items(), key=lambda item: (item[0] not in matter, len(item[1]))):
        pythons = [each.pid for each in listed if each.pid in named and each.pid != os.getpid()]
        for start in range(0, len(pythons), ARGS_BATCH):
            found = arguments(uid, pythons[start:start + ARGS_BATCH],
                              min(ARGS_SECONDS_PER_USER, deadline - time.monotonic()))
            if found is None:
                if uid in matter:
                    return None
                break
            count += sum(1 for args in found.values() if runs_a_helper(args.split()))
    return count


def runs_a_helper(args):
    """Whether these arguments are python serving from an installed copy."""
    if not args or not os.path.basename(args[0]).lower().startswith("python"):
        return False
    for index, arg in enumerate(args):
        if arg == HELPER_PATHS[0] or arg.endswith("/" + USER_HELPER):
            return not set(args[index + 1:index + 2]) & {"probe", "apply"}
    return False


def remove_own_helper():
    """Deletes the installed copy at helper_destination(), when it is a plain
    file this user owns and, as root, sits in a directory only root can
    write. Returns (removed path or None, reason kept or None). This process
    keeps running from the open file."""
    path = helper_destination()
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        return None, None
    except OSError as error:
        return None, error_text(error)
    if not stat_module.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
        return None, "not SwarmBar's own file"
    directory = os.path.dirname(path)
    if os.geteuid() == 0:
        try:
            parent = os.stat(directory)
        except OSError as error:
            return None, error_text(error)
        if parent.st_uid != 0 or not only_owner_can_write(parent):
            return None, "%s is writable by another user" % directory
    try:
        os.unlink(path)
    except OSError as error:
        return None, error_text(error)
    fsync_directory(directory)
    return path, None


def remove_sudoers_rule():
    """Deletes /etc/sudoers.d/swarmbar when it is exactly a rule SwarmBar
    writes, for the user this run came through sudo as. Returns (removed path or None, reason kept or None). Removing a
    file from sudoers.d cannot make the rest fail to parse, so there is no
    visudo step to undo."""
    if os.geteuid() != 0:
        return None, None
    try:
        fd = os.open(SUDOERS_PATH, os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return None, None
    except OSError as error:
        return None, error_text(error)
    try:
        info = os.fstat(fd)
        data = os.read(fd, 4096)
    except OSError as error:
        return None, error_text(error)
    finally:
        os.close(fd)
    text = data.decode("utf-8", "replace")
    if not stat_module.S_ISREG(info.st_mode) or info.st_uid != 0 or not SUDOERS_RULE.fullmatch(text):
        return None, "not the rule SwarmBar writes"
    # Only the rule for the user removing the host. Another user's Mac may
    # be asleep, and unlike the helper it cannot put its rule back itself.
    user = text.split(" ", 1)[0]
    if user != os.environ.get("SUDO_USER", ""):
        return None, "it lets %s run the helper" % user
    try:
        os.unlink(SUDOERS_PATH)
    except OSError as error:
        return None, error_text(error)
    fsync_directory(os.path.dirname(SUDOERS_PATH))
    return SUDOERS_PATH, None


def uninstall(relay):
    """{}: SwarmBar's own files off this host, for a Mac removing it. Each
    watched home's relay files, and its ~/.swarmbar once that is empty; the
    sudo rule, if it is exactly SwarmBar's; and this helper's installed
    copy. Agent configs, bridge scripts and .backup-swarmbar files are not
    touched: the first two are Undo's, and the backups are the user's
    originals.

    Nothing at all happens while another helper is running: that is another
    Mac watching, and it uses every one of these files. The relay is closed
    first and stays closed, so no later snapshot binds a socket again. The
    helper itself keeps serving until its Mac hangs up, so that Mac never
    sees an early exit to reconnect and reinstall over.

    The Mac stops watching the host whatever the answer, so one home's
    owner holding up a step costs only that home its cleanup."""
    others = other_watchers()
    if others is None:
        return {"ok": False, "error": "cannot tell whether another Mac is watching"}
    if others:
        return {"ok": True, "shared": True, "removed": [], "kept": []}
    relay.close()
    # A refresh may be in the middle of setting one home up. The relay being
    # closed, it goes on to no other, and takes down what it made there; so
    # behind the cleanup it could put back only that home's files.
    unsettled = None if settle_refresh(relay, SETTLE_SECONDS) else getattr(relay, "setting_up", None)
    removed, kept = [], []
    # First, so a login user's ~/.swarmbar, which holds it, can empty.
    path, reason = remove_own_helper()
    if path:
        removed.append(path)
    elif reason:
        kept.append({"path": helper_destination(), "reason": reason})
    # Root clears every home it served. It is not narrowed to the sudo
    # user's own: narrow_rule_run() cannot tell the narrow rule from full
    # passwordless sudo, which also arrives as a login user through sudo,
    # and narrowing on it left root's ~/.swarmbar behind on a real host.
    # A user could at most clear SwarmBar's own relay files while no Mac is
    # connected, which the next connection makes again.
    only = None if os.geteuid() == 0 else os.geteuid()
    for home in home_dirs():
        directory = os.path.join(home, HOOK_DIR)
        # A stat, as hook_homes makes; nothing inside the home is opened.
        if not os.path.lexists(directory):
            continue
        owner = home_owner(home)
        if only is not None and owner[1] != only:
            continue
        if home == unsettled:
            kept.append({"path": directory, "reason": "its hook sockets are still being set up"})
            continue
        try:
            run_as_user(owner, "clear", directory)
        except Exception as error:
            # One home is never a reason to leave the rest. In-process (not
            # root) a filesystem error arrives as itself, not as the step
            # child's message.
            kept.append({"path": directory, "reason": error_text(error)})
            continue
        removed.append(directory)
    path, reason = remove_sudoers_rule()
    if path:
        removed.append(path)
    elif reason:
        kept.append({"path": SUDOERS_PATH, "reason": reason})
    return {"ok": True, "shared": False, "removed": removed, "kept": kept}


def apply_operation(operation, source):
    kind = operation.get("op")
    if kind == "write_file":
        return write_file(operation)
    if kind == "remove_file":
        return remove_file(operation)
    if kind == "install_helper":
        return install_helper(operation, source)
    if kind == "sudoers":
        return install_sudoers(operation)
    return {"ok": False, "error": "unknown operation"}


def describe_operation(operation, result):
    """One line for a person reading the terminal: what ran, on what, and
    how it went. Every word in it is shown inert, and only if it is text. A
    home's owner has a say in most of them: in what the step run as them
    answers, and in the path, since they name their own profiles."""
    def words(value):
        return inert(value) if isinstance(value, str) else ""
    subject = operation.get("path") or operation.get("dest") or operation.get("user")
    label = ("%s %s" % (words(operation.get("op")), words(subject))).strip()
    if result.get("ok"):
        if words(result.get("backup")):
            return "ok: %s (backup at %s)" % (label, words(result["backup"]))
        if result.get("removed") is False:
            return "ok: %s (already gone)" % label
        return "ok: %s" % label
    return "failed: %s: %s" % (label, words(result.get("error")) or "unknown error")


def decode_operations(blob):
    """The operations in a blob, or None. zlib as python writes it, or the
    raw deflate that Foundation's .zlib produces."""
    try:
        packed = base64.b64decode("".join(blob.split()), validate=True)
    except (ValueError, TypeError):
        return None
    data = None
    for wbits in (zlib.MAX_WBITS, -zlib.MAX_WBITS):
        unpacker = zlib.decompressobj(wbits)
        try:
            data = unpacker.decompress(packed, MAX_OPERATIONS_BYTES)
        except zlib.error:
            continue
        # Output left unread means past the bound, and a stream with no end
        # was cut short. Neither is a blob to act on.
        if unpacker.unconsumed_tail or not unpacker.eof:
            return None
        break
    if data is None:
        return None
    try:
        operations = json.loads(data.decode("utf-8"))
    except ValueError:
        return None
    if not isinstance(operations, list) or not all(isinstance(o, dict) for o in operations):
        return None
    return operations


# The most `apply -` reads from stdin. The Mac refuses a blob past 100 KB.
MAX_BLOB_BYTES = 4 * 1024 * 1024


def read_blob(stream):
    """The blob from `stream`, or None past MAX_BLOB_BYTES or unreadable."""
    try:
        data = stream.read(MAX_BLOB_BYTES + 1)
    except (OSError, ValueError):
        return None
    if isinstance(data, bytes):
        try:
            data = data.decode("ascii")
        except UnicodeDecodeError:
            return None
    if len(data) > MAX_BLOB_BYTES:
        return None
    return data


def apply_main(args, stdin=None):
    """Runs every operation in order, printing a line for each, and stops at
    the first failure. Returns the exit status.

    `apply -` reads the blob from stdin, which is how the setup command
    sends it: the blob carries whole config files, and an argument would
    sit in the process list, where on Linux every local account can read
    it, for as long as sudo waits for a password and apply runs. `apply
    <blob>` still works for a command an older SwarmBar printed."""
    if hasattr(sys.stdout, "reconfigure"):
        # A character this terminal's encoding lacks is escaped like any
        # other that cannot be shown, not an error halfway through.
        sys.stdout.reconfigure(errors="backslashreplace")
    if narrow_rule_run():
        sys.stdout.write("failed: %s\n" % NARROW_RULE_REFUSAL["error"])
        sys.stdout.flush()
        return 2
    blob = None
    if args == ["-"]:
        blob = read_blob(stdin if stdin is not None else sys.stdin)
    elif len(args) == 1:
        blob = args[0]
    operations = decode_operations(blob) if blob is not None else None
    if not operations:
        sys.stdout.write("failed: cannot read the setup operations\n")
        sys.stdout.flush()
        return 2
    try:
        # Read once, now, so every install in the list is the same bytes.
        source = own_bytes()
    except OSError:
        source = None
    for index, operation in enumerate(operations):
        try:
            result = apply_operation(operation, source)
        except Exception as error:
            result = {"ok": False, "error": "internal error: %s" % error}
        sys.stdout.write(describe_operation(operation, result) + "\n")
        if not result.get("ok"):
            left = len(operations) - index - 1
            if left:
                # Otherwise a person reading the output cannot tell that
                # the rest was skipped rather than never planned.
                sys.stdout.write("stopped: %d more %s not run\n"
                                 % (left, "change" if left == 1 else "changes"))
            sys.stdout.flush()
            return 1
        sys.stdout.flush()
    return 0


# How long a thread that is computing keeps another waiting for its turn, in
# seconds. python's own 5 ms is paid after every file looked at and every word
# with a process, dozens of times to decide on one request, so while one home's
# lines were parsed another's decision came too late and was refused.
THREAD_TURN_SECONDS = 0.0005


def main(stdin=None, stdout=None):
    global _OUT
    sys.setswitchinterval(THREAD_TURN_SECONDS)
    stdin = stdin if stdin is not None else sys.stdin
    _OUT = stdout if stdout is not None else sys.stdout
    hold_watch_lock()
    relay = HookRelay()
    # Started, not waited for: the Mac's first request must not depend on
    # how long any one home's owner makes setting up their sockets take.
    # The first snapshot waits for it as every later one does, and reports
    # what went wrong.
    refresh_hooks(relay, 0)
    try:
        serve_requests(stdin, relay)
    finally:
        # stdin EOF: the Mac is gone. Held requests drop with no answer and
        # the sockets and lock go with them, so the agent falls back to its
        # own prompt and the next helper can take over.
        relay.close()
        settle_refresh(relay, REAP_SECONDS)


# How long a snapshot waits for hook sockets to be set up. Every home's take
# a moment between them. A home whose owner holds its steps up costs the
# whole wait on every snapshot, so it is short: what is not done by then is
# done behind it, and the next snapshot says how it went.
REFRESH_SECONDS = 3
# How long removing a host waits for it: more than a step that is never
# answered takes, and well inside the 30 seconds the Mac gives the whole.
SETTLE_SECONDS = 10


def refresh_hooks(relay, seconds=None):
    """relay.refresh() on a thread of its own, waited for at most `seconds`
    (REFRESH_SECONDS unless given), and its warnings. One still running then
    carries on, and the next call waits for that one before it starts
    another, so whatever a home does to its own set-up, requests go on
    being answered and no two refreshes ever run at once.

    What one that outlasted its call had to say is said by the next call
    that finds it done, and meanwhile the home it is waiting for is named.
    One owner can make every refresh outlast its call, and would otherwise
    hide what is wrong in every other home, and that it is theirs."""
    deadline = time.monotonic() + (REFRESH_SECONDS if seconds is None else seconds)
    if not settle_refresh(relay, deadline - time.monotonic()):
        return [still_refreshing(relay)]
    warnings, said = getattr(relay, "unsaid", []), []
    relay.unsaid = said

    def refresh():
        try:
            said.extend(relay.refresh())
        except Exception as error:
            said.append("hook relay: %s" % error)
    thread = threading.Thread(target=refresh, name="swarmbar-refresh")
    thread.daemon = True
    try:
        thread.start()
    except RuntimeError as error:
        return warnings + ["hook relay: %s" % error]
    relay.refreshing = thread
    if not settle_refresh(relay, deadline - time.monotonic()):
        return warnings + [still_refreshing(relay)]
    relay.unsaid = []
    return warnings + [each for each in said if each not in warnings]


def still_refreshing(relay):
    home = getattr(relay, "setting_up", None)
    return "hook sockets are still being set up" + (", waiting for %s" % home if home else "")


def settle_refresh(relay, seconds):
    """Waits at most `seconds` for a refresh of `relay` that is running.
    True when none is any longer."""
    running = getattr(relay, "refreshing", None)
    if running is None:
        return True
    running.join(max(seconds, 0))
    return not running.is_alive()


def serve_requests(stdin, relay):
    for line in stdin:
        line = line.strip()
        if not line:
            continue
        # Any line at all, even a malformed one, is the Mac awake and
        # writing, which is all a hold needs to know.
        relay.heard()
        try:
            request = json.loads(line)
        except ValueError:
            write_line({"ok": False, "error": "malformed request"})
            continue
        if not isinstance(request, dict):
            write_line({"ok": False, "error": "malformed request"})
            continue
        command = request.get("cmd")
        try:
            if command == "snapshot":
                hook_warnings = refresh_hooks(relay)
                response = snapshot(request.get("since") is True)
                response["warnings"] = response["warnings"] + hook_warnings
            elif command == "hook_reply":
                response = relay.handle_reply(request)
            elif command == "ping":
                response = ping()
            elif command in ("capture", "keys", "paste"):
                response = handle_tmux(request)
            elif command == "write_file":
                response = write_file(request)
            elif command == "remove_file":
                response = remove_file(request)
            elif command == "codex_answer":
                response = codex_answer(request)
            elif command == "codex_waiting":
                response = codex_waiting(request)
            elif command == "kimi_events":
                response = kimi_events(request)
            elif command == "uninstall":
                response = uninstall(relay)
            elif command == "echo":
                # Hands back whatever the request carried, under the
                # request's own id. It proves on the Mac that concurrent
                # requests each get their own answer, not merely an answer.
                response = {"ok": True, "value": request.get("value")}
            else:
                response = {"ok": False, "error": "unknown command: %s" % command}
        except Exception as error:
            # Every filesystem and process call above is individually
            # defensive, but this is the backstop: no exception may skip
            # a response line, or the one-JSON-object-per-line contract
            # breaks for the rest of the stdin stream. Keep the message
            # short; no traceback in the JSON.
            response = {"ok": False, "error": "internal error: %s" % error}
        if "id" in request:
            response["id"] = request["id"]
        write_line(response)


if __name__ == "__main__":
    # First, before any program is started: as root, PATH came from the
    # caller.
    pin_root_path()
    # The probe runs before anything is installed and must leave no trace,
    # so it never reaches main(), which sets up hook homes and a writer
    # thread. Its program came from stdin, so stdin is not a request stream.
    if len(sys.argv) > 1 and sys.argv[1] == "probe":
        probe_main()
    elif len(sys.argv) > 1 and sys.argv[1] == "apply":
        # The pasted setup command. Like the probe it is one shot: no hook
        # homes, no writer thread, and stdin is not a request stream.
        sys.exit(apply_main(sys.argv[2:]))
    else:
        main()
