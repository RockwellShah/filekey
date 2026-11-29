#!/usr/bin/env python3
"""Which user stories (STORIES.md) the tests cover, and whether those tests passed.

    python3 Tests/stories.py                      # every test a story names must exist in its suite
    python3 Tests/stories.py --interop LOG --services LOG --selftest LOG --unit LOG
                                                  # ...and, from the suites' output, how each story's tests went

A story's "Tests:" line names its tests, separated by " | ":
    interop: "<check description, its fixed text up to its first $variable>"   (Tests/interop.sh)
    services: "<...>"                                                           (Tests/services.sh)
    selftest: "<...>"                                                           (fkcli selftest, Sources/CLI/main.swift)
    unit                                                                        (Tests/Unit: checks tagged with the story's ID)
    checklist: N                                                                (the manual checks at the end of README.md)
A test matches the suite's checks whose description starts with that text. Exits 1 if a named test isn't in its
suite, if a story has no test at all, or if any test a story names failed in the output given.
"""
import argparse
import os
import re
import subprocess
import sys

MAC = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SUITES = ("interop", "services", "selftest", "unit")


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def unquote(text):
    return re.sub(r'\\(.)', r'\1', text)


# A shell word: quoted parts and plain characters, run together (so '...'"'"'...' and '...'d/%s'...' are one word).
WORD = r"""(?:'[^']*'|"(?:[^"\\]|\\.)*"|\\.|[^\s'"\\])+"""
# A check: `check <condition> "<description>"`, maybe with a line break between the two.
CHECK = r"""check """ + WORD + r"""[ \t]+(?:\\\n\s*)?"((?:[^"\\]|\\.)*)\""""


def shell_checks(path):
    """The descriptions of a test script's checks (and of results it passes or fails by hand), fixed text only.

    A helper whose check's description starts with one of its arguments ("$1 ...", or a local set to "$1") counts
    once for each call of it, with that argument in its place: `neg "wrong passkey" ...` is "wrong passkey -> ".
    """
    text = read(path)
    found = [m.group(1) for m in re.finditer(CHECK, text)]
    found += [m.group(1) for m in re.finditer(r'''(?:^|[;&|]|then|else)\s*(?:pass|fail|skip) "((?:[^"\\]|\\.)*)"''', text, re.M)]
    for name, body in functions(text):
        params = {str(n): n for n in range(1, 10)}
        for var, n in re.findall(r'(\w+)="\$(\d)"', body):
            params[var] = int(n)
        for d in re.findall(CHECK, body):
            v = re.match(r"\$\{?(\w+)\}?", d)
            if not v or v.group(1) not in params:
                continue
            n, rest = params[v.group(1)], d[v.end():]
            for call in re.finditer(r"^[ \t]*" + name + r"[ \t]+(.*)$", text, re.M):
                args = re.findall(WORD, call.group(1))
                if len(args) >= n:
                    arg = word_text(args[n - 1])
                    found.append(arg + rest if "$" not in arg else arg)
    found += loop_checks(text)
    return [unquote(d) for d in found]


def loop_checks(text):
    """Checks made once for each item of a list, with the item in their descriptions: crafted's, for each
    `name want` that Tests/zipcraft.py list gives (with the label and the want interop.sh's loop gives it), and the
    metadata rules' loop's, for each label=rule in BADMETA."""
    out = []
    descs = re.findall(CHECK, dict(functions(text)).get("crafted", ""))
    loop = re.search(r'while read -r name want; do\n(.*?)\ndone < <\(python3 -I "\$CRAFT" list\)', text, re.S)
    if descs and loop:
        listed = subprocess.run([sys.executable, "-I", os.path.join(MAC, "Tests", "zipcraft.py"), "list"],
                                capture_output=True, text=True, check=True).stdout
        labels = dict(re.findall(r'^\s*([\w-]+)\) crafted "\$name" "\$want" "\$ALICE" "\$name([^"]*)"', loop.group(1), re.M))
        other = dict(re.findall(r'\[ "\$name" = ([\w-]+) \] && \[ \$caseless = 0 \]; then want=(\w+)', loop.group(1)))
        for line in listed.splitlines():
            name, want = line.split()
            for w in sorted({want, other.get(name, want)}):
                # crafted's check for a zip that unpacks names no want; its check for one that comes back does.
                d = next(d for d in descs if ("$want" in d) == (w != "folder"))
                out.append(d.replace("$4", name + labels.get(name, "")).replace("$want", w))
    pairs = re.search(r'^BADMETA="([^"]*)"', text, re.M)
    body = re.search(r'^for p in \$BADMETA; do\n(.*?)\ndone', text, re.S | re.M)
    if pairs and body:
        for d in re.findall(CHECK, body.group(1)):
            for pair in pairs.group(1).split():
                label, rule = pair.split("=", 1)
                out.append(d.replace("$label", label).replace("$rule", rule))
    return out


def functions(text):
    """(name, body) of each shell function: a one-line one, or one whose body ends at a line that is just "}"."""
    lines, out = text.splitlines(), []
    for i, line in enumerate(lines):
        m = re.match(r"(\w+)\(\) \{(.*)$", line)
        if not m:
            continue
        if m.group(2).rstrip().endswith("}"):
            out.append((m.group(1), m.group(2)))
            continue
        body = []
        for later in lines[i + 1:]:
            if later.rstrip() == "}":
                break
            body.append(later)
        out.append((m.group(1), "\n".join(body)))
    return out


def word_text(word):
    """A shell word's text, with its quotes taken off (a variable in it is left as it is)."""
    out = ""
    for part in re.findall(r"""'[^']*'|"(?:[^"\\]|\\.)*"|\\.|[^'"\\]+""", word):
        if part[0] == "'":
            out += part[1:-1]
        elif part[0] == '"':
            out += unquote(part[1:-1])
        elif part[0] == "\\":
            out += part[1:]
        else:
            out += part
    return out


def selftest_checks(path):
    """The descriptions of fkcli selftest's checks: each check(...)'s last string."""
    text = read(path)
    start = text.index("func runSelfTest")
    body = text[start:]
    out = []
    for m in re.finditer(r'\bcheck\(', body):
        depth, i = 0, m.end() - 1
        while i < len(body):
            c = body[i]
            if c == '"':
                j = i + 1
                while j < len(body) and body[j] != '"':
                    j += 2 if body[j] == '\\' else 1
                i = j
            elif c == '(':
                depth += 1
            elif c == ')':
                depth -= 1
                if depth == 0:
                    break
            i += 1
        call = body[m.end():i]
        strings = re.findall(r'"((?:[^"\\]|\\.)*)"', call)
        if strings:
            out.append(unquote(fixed(strings[-1])))
    return out


def unit_checks(folder):
    """The unit tests' checks: (the IDs of the stories each is for, its description)."""
    out = []
    for name in sorted(os.listdir(folder)):
        if name.endswith(".swift"):
            text = read(os.path.join(folder, name))
            for m in re.finditer(r'expect\("([A-Z]+-\d+(?: [A-Z]+-\d+)*)",\s*"((?:[^"\\]|\\.)*)"', text):
                out.append((m.group(1).split(), unquote(m.group(2))))
    return out


def unit_ids(line):
    """The story IDs a unit check's output line names: "[LK-11 UL-05] what" gives LK-11 and UL-05."""
    m = re.match(r"\[([A-Z]+-\d+(?: [A-Z]+-\d+)*)\] ", line)
    return m.group(1).split() if m else []


def fixed(text):
    """A description's text up to its first variable (shell or Swift interpolation)."""
    for mark in ("$", "\\("):
        if mark in text:
            text = text[:text.index(mark)]
    return text


def parse_stories(path):
    stories, area = [], ""
    for line in read(path).splitlines():
        if line.startswith("## "):
            area = line[3:].strip()
        m = re.match(r"### ([A-Z]+-\d+) (.*)", line)
        if m:
            stories.append({"id": m.group(1), "title": m.group(2).strip(), "area": area, "tests": None})
        elif line.startswith("- Tests:") and stories:
            stories[-1]["tests"] = line[len("- Tests:"):].strip()
    return stories


def parse_tests(text):
    items = []
    if not text or text.upper() == "NONE":
        return items
    for part in text.split(" | "):
        part = part.strip().strip("`")
        m = re.match(r'(interop|services|selftest): "(.*)"$', part)
        if m:
            items.append((m.group(1), m.group(2)))
        elif part == "unit":
            items.append(("unit", None))
        elif re.match(r"checklist: \d+$", part):
            items.append(("checklist", part.split(": ")[1]))
        else:
            items.append(("bad", part))
    return items


def results(log):
    """(status, text) for each PASS, FAIL or SKIP line of a suite's output."""
    out = []
    for line in read(log).splitlines():
        m = re.match(r"(PASS|FAIL|SKIP)  (.*)", line)
        if m:
            out.append((m.group(1), m.group(2)))
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for s in SUITES:
        ap.add_argument("--" + s, metavar="LOG", help=f"the output of a {s} run")
    ap.add_argument("--stories", default=os.path.join(MAC, "STORIES.md"))
    args = ap.parse_args()

    known = {
        "interop": [fixed(d) for d in shell_checks(os.path.join(MAC, "Tests", "interop.sh"))],
        "services": [fixed(d) for d in shell_checks(os.path.join(MAC, "Tests", "services.sh"))],
        "selftest": [fixed(d) for d in selftest_checks(os.path.join(MAC, "Sources", "CLI", "main.swift"))],
    }
    units = unit_checks(os.path.join(MAC, "Tests", "Unit"))
    tagged = {sid for sids, _ in units for sid in sids}
    logs = {s: results(getattr(args, s)) for s in SUITES if getattr(args, s)}

    stories = parse_stories(args.stories)
    problems = []
    ids = [s["id"] for s in stories]
    for sid in sorted({i for i in ids if ids.count(i) > 1}):
        problems.append(f"{sid}: two stories have this ID")
    for sid in sorted(tagged - set(ids)):
        problems.append(f"{sid}: unit checks name a story that isn't in STORIES.md")

    rows = []
    for s in stories:
        items = parse_tests(s["tests"])
        auto = [i for i in items if i[0] in SUITES]
        manual = [i for i in items if i[0] == "checklist"]
        state = []
        if s["tests"] is None:
            problems.append(f"{s['id']}: no Tests line")
        for kind, what in items:
            if kind == "bad":
                problems.append(f"{s['id']}: can't read the test {what!r}")
            elif kind == "unit":
                if s["id"] not in tagged:
                    problems.append(f"{s['id']}: says unit, but no unit check names it")
            elif kind in known:
                matches = [d for d in known[kind] if d.startswith(what) or what.startswith(d) and len(d) >= 12]
                if not matches:
                    problems.append(f"{s['id']}: no {kind} check starts with {what!r}")
        if not auto and not manual:
            problems.append(f"{s['id']}: no test at all")
        # How its tests went, in the output given.
        passed = failed = unrun = 0
        for kind, what in auto:
            if kind not in logs:
                unrun += 1
                continue
            if kind == "unit":
                lines = [(st, t) for st, t in logs[kind] if s["id"] in unit_ids(t)]
            else:
                lines = [(st, t) for st, t in logs[kind] if t.startswith(what)]
            if not lines:
                unrun += 1
            elif any(st == "FAIL" for st, _ in lines):
                failed += 1
                state.append(f"FAILED {kind}: {what or s['id']}")
            elif all(st == "SKIP" for st, _ in lines):
                unrun += 1
            else:
                passed += 1
        if failed:
            verdict = "FAIL"
        elif auto and passed == len(auto):
            verdict = "pass"
        elif passed:
            verdict = "part"
        elif auto:
            verdict = "not run"
        else:
            verdict = "manual"
        rows.append((s, verdict, passed, len(auto), len(manual), state))

    if logs:
        area = None
        for s, verdict, passed, total, manual, state in rows:
            if s["area"] != area:
                area = s["area"]
                print(f"\n{area}")
            extra = f", checklist {manual}" if manual else ""
            print(f"  {verdict:8} {s['id']:7} {s['title']}  ({passed}/{total} automated{extra})")
            for line in state:
                print(f"           {line}")
        counts = {}
        for _, verdict, *_ in rows:
            counts[verdict] = counts.get(verdict, 0) + 1
        print("\n" + ", ".join(f"{n} {v}" for v, n in sorted(counts.items())) + f" ({len(rows)} stories)")
    for p in problems:
        print("PROBLEM " + p)
    bad = problems or any(v == "FAIL" for _, v, *_ in rows)
    print(f"stories: {'ALL GOOD' if not bad else 'NOT ALL GOOD'} ({len(stories)} stories, {len(units)} unit checks)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
