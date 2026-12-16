"""Hypothesis tests: every file the writer makes checks clean with FileCheck, and PstReader reads back exactly what
the description says. Run with pytest from WindowsHarness's venv, after `swift build -c release`:

    ../../../WindowsHarness/.venv/bin/python -I -m pytest test_generate.py

GENERATE_EXAMPLES sets how many examples each test tries (default 100). The last file a test fails on is kept in
`failures/`, named after the test, and Hypothesis keeps the failing description in `.hypothesis/`, so the next run
tries it first.

test_mspst32 gives ANSI files to Outlook 97's MSPST32 under WindowsHarness, found as Tools/Outlook finds it. It
runs only when GENERATE_MSPST32 is set, to the number of examples to try.
"""
import os
import sys
import tempfile

import pytest

from hypothesis import HealthCheck, assume, given, settings
from hypothesis import strategies as st
from hypothesis.database import DirectoryBasedExampleDatabase

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import pstwriter as w  # noqa: E402
import readback  # noqa: E402
import strategies as gen  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
EXAMPLES = int(os.environ.get("GENERATE_EXAMPLES", "100"))
SETTINGS = settings(max_examples=EXAMPLES, deadline=None, database=DirectoryBasedExampleDatabase(os.path.join(HERE, ".hypothesis")),
                    suppress_health_check=[HealthCheck.too_slow, HealthCheck.data_too_large])


def written(store, layout):
    """Writes the file, and returns it with FileCheck's problems and the differences PstReader reads."""
    try:
        data, writer = w.written(store, layout)
    except w.LayoutError:
        assume(False)
    with tempfile.TemporaryDirectory() as directory:
        path = os.path.join(directory, "generated.pst")
        with open(path, "wb") as f:
            f.write(data)
        problems = readback.check(path)
        differences = readback.compare(writer, readback.dump(path))
    return data, problems, differences


def string(layout, value):
    """A string property value of the file's string type."""
    return (w.PT_UNICODE, value) if layout.unicode else (w.PT_STRING8, value.encode("cp1252"))


def verify(store, layout):
    data, problems, differences = written(store, layout)
    if problems or differences:
        keep(data, [f"FileCheck: {p}" for p in problems] + differences)


def keep(data, lines):
    """Keeps a file a test fails on, with what's wrong with it, and fails the test. Hypothesis replays the smallest
    failing example last, so each failure overwrites the test's file."""
    failures = os.path.join(HERE, "failures")
    os.makedirs(failures, exist_ok=True)
    path = os.path.join(failures, os.environ["PYTEST_CURRENT_TEST"].split("::")[-1].split()[0] + ".pst")
    with open(path, "wb") as f:
        f.write(data)
    with open(path[:-4] + ".txt", "w") as f:
        f.write("\n".join(lines) + "\n")
    raise AssertionError("\n".join([f"file kept at {path}"] + lines[:40]))


@SETTINGS
@given(gen.files())
def test_files(file):
    """Any description, laid out any way."""
    store, layout = file
    verify(store, layout)


@SETTINGS
@given(gen.layouts(), st.data())
def test_value_sizes(layout, data):
    """Every type, at the sizes where a value moves from a record or cell to the heap, a subnode or a data tree,
    in a message, a recipient row, an attachment and a contents table cell."""
    s = w.PT_UNICODE if layout.unicode else w.PT_STRING8
    props = {}
    for index, ptype in enumerate(w.ALL_TYPES):
        props[0x4000 + index] = (ptype, data.draw(gen.values(ptype)))
    props[0x0037] = (s, data.draw(gen.values(s)))
    props[0x0042] = (s, data.draw(gen.values(s)))
    recipient = w.Recipient({0x3001: (s, data.draw(gen.values(s))), 0x6800: (w.PT_BINARY, data.draw(gen.values(w.PT_BINARY)))})
    attachment = w.Attachment({0x3701: (w.PT_BINARY, data.draw(gen.values(w.PT_BINARY))), 0x3704: (s, data.draw(gen.values(s)))})
    store = w.Store(folders=[w.Folder("Sizes", messages=[w.Message(props, [recipient], [attachment])])])
    verify(store, layout)


@SETTINGS
@given(gen.layouts(), st.integers(0, 700), st.integers(0, 400), st.integers(0, 40))
def test_many_rows(layout, messages, recipients, attachments):
    """Tables whose row matrices span several blocks: a contents table, a recipient table and an attachment
    table."""
    def text(value):
        return string(layout, value)

    big = w.Message({0x0037: text("Many")},
                    [w.Recipient({0x3001: text(f"Recipient {i}"), 0x0C15: (w.PT_LONG, i % 3 + 1)}) for i in range(recipients)],
                    [w.Attachment({0x3701: (w.PT_BINARY, bytes([i]) * i), 0x3704: text(f"{i}.bin")}) for i in range(attachments)])
    folder = w.Folder("Many", messages=[big] + [w.Message({0x0037: text(f"Message {i}"), 0x0E07: (w.PT_LONG, i % 2)}) for i in range(messages)])
    verify(w.Store(folders=[folder]), layout)


@SETTINGS
@given(gen.layouts(), st.data())
def test_deep(layout, data):
    """Embedded messages inside embedded messages, and folders inside folders, as deep as Hypothesis likes."""
    depth = data.draw(st.integers(1, 12))
    message = w.Message({0x0037: string(layout, "Innermost")})
    for level in range(depth):
        message = w.Message({0x6000: (w.PT_LONG, level)}, attachments=[w.Attachment({}, message)])
    folder = w.Folder("Deep", messages=[message])
    for level in range(data.draw(st.integers(0, 20))):
        folder = w.Folder(f"Level {level}", subfolders=[folder])
    verify(w.Store(folders=[folder]), layout)


@SETTINGS
@given(st.sampled_from([1, 2, 13, 251]), st.data())
def test_colliding_names(buckets, data):
    """Many named properties in few hash buckets, each used by a message."""
    named = data.draw(gen.named_properties(buckets))
    named += [w.NamedProperty(w.PS_PUBLIC_STRINGS, lid=bucket + k * buckets ^ 4) for bucket in range(min(buckets, 3)) for k in range(1, 4)]
    unique = list({(n.guid, n.lid, n.name): n for n in named}.values())
    layout = data.draw(gen.layouts())
    layout.buckets = buckets
    props = {0x8000 + i: (w.PT_LONG, i) for i in range(len(unique))}
    verify(w.Store(folders=[w.Folder("Named", messages=[w.Message(props)])], named=unique), layout)


@pytest.mark.skipif(not os.environ.get("GENERATE_MSPST32"), reason="GENERATE_MSPST32 isn't set")
@settings(SETTINGS, max_examples=int(os.environ.get("GENERATE_MSPST32") or "1"))
@given(gen.files(unicode=False, mspst32=True))
def test_mspst32(file):
    """MSPST32 reads what the description says from an ANSI file, laid out in a way it reads."""
    import mspstcheck
    store, layout = file
    try:
        data, writer = w.written(store, layout)
    except w.LayoutError:
        assume(False)
    differences = mspstcheck.second_opinion(data, writer)
    if differences:
        keep(data, differences)
