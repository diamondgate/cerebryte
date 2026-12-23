#!/usr/bin/env python3
"""Fails on the British spellings the engine once used, in everything it ships and documents.

The stems, the exceptions and the self-check cases are in scripts/spelling-rules.json, which
Tests/CerebryteCoreTests/AmericanSpellingTests.swift reads too, so the two guards cannot drift apart. This one needs
no Swift build, so CI runs it on every pull request, docs-only ones included.

Usage:
  scripts/spelling_guard.py [--root DIR]

Prints `path:line: word` for each word holding a British spelling, and exits non-zero on any, on an exception that
no longer matches anything, or on finding too few files to have read the right directory.
"""

import argparse
import json
import os
import re
import sys

RULES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "spelling-rules.json")


class Rules:
    def __init__(self, data):
        self.checked_paths = data["checked_paths"]
        self.minimum_files = data["minimum_files"]
        self.stems = [spelling["stem"] for spelling in data["spellings"]]
        self.spelling = re.compile("|".join(spelling["pattern"] for spelling in data["spellings"]), re.IGNORECASE)
        self.exceptions = [(exception["path"], re.compile(exception["pattern"])) for exception in data["exceptions"]]
        self.self_check = data["self_check"]


def load(path=RULES):
    with open(path, encoding="utf-8") as file:
        return Rules(json.load(file))


def is_word_character(character):
    return character.isalpha() or character.isdigit() or character == "_"


def british_words(rules, line, path, used=None):
    """The words of `line`, in the file at `path`, that hold a British spelling, once each exception that applies
    there is blanked out. Adds to `used` the index of each exception that blanked something."""
    lowered = line.lower()
    if not any(stem in lowered for stem in rules.stems):
        return []
    text = line
    for index, (where, pattern) in enumerate(rules.exceptions):
        if where is not None and where != path:
            continue
        text, count = pattern.subn(lambda match: " " * len(match.group(0)), text)
        if count and used is not None:
            used.add(index)
    words = []
    last = None
    for match in rules.spelling.finditer(text):
        start, end = match.start(), match.end()
        while start > 0 and is_word_character(text[start - 1]):
            start -= 1
        while end < len(text) and is_word_character(text[end]):
            end += 1
        if (start, end) != last:
            words.append(text[start:end])
            last = (start, end)
    return words


def checked_files(rules, root):
    """Every regular file under the checked paths, hidden ones and those in hidden directories left out."""
    files = []
    for name in rules.checked_paths:
        top = os.path.join(root, name)
        if not os.path.exists(top):
            raise FileNotFoundError(f"{name} is missing under {root}")
        if os.path.isfile(top):
            files.append(top)
            continue
        for directory, subdirectories, names in os.walk(top):
            subdirectories[:] = sorted(entry for entry in subdirectories if not entry.startswith("."))
            files.extend(
                os.path.join(directory, entry)
                for entry in sorted(names)
                if not entry.startswith(".") and os.path.isfile(os.path.join(directory, entry))
            )
    return files


def findings(rules, root):
    """Each problem as one line of text: hits, unreadable files, unused exceptions and too few files."""
    found = []
    used = set()
    files = checked_files(rules, root)
    for file in files:
        path = os.path.relpath(file, root).replace(os.sep, "/")
        try:
            with open(file, encoding="utf-8") as handle:
                text = handle.read()
        except UnicodeDecodeError:
            found.append(f"{path}: not UTF-8")
            continue
        for number, line in enumerate(text.split("\n"), start=1):
            found.extend(f"{path}:{number}: {word}" for word in british_words(rules, line, path, used))
    if len(files) <= rules.minimum_files:
        found.append(f"found only {len(files)} files under {root}")
    found.extend(
        f"exception {index} matches nothing any longer; remove it"
        for index in range(len(rules.exceptions))
        if index not in used
    )
    return found


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    args = parser.parse_args(argv)
    found = findings(load(), args.root)
    for line in found:
        print(line)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
