"""Narrow edits to Python test methods for test-step only."""
import ast
from pathlib import Path
import re
import subprocess


HUNK = re.compile(rb"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", re.MULTILINE)


def _test_lines(source):
    """Map lines to directly selectable methods without importing a test module."""
    body = ast.parse(source).body
    if any(getattr(node, "name", None) == "load_tests" for node in body):
        return {}
    classes = [node for node in body if isinstance(node, ast.ClassDef)]
    if len({cls.name for cls in classes}) != len(classes):
        return {}
    # A test defined on a base class can run in several subclasses. Only
    # select leaf classes whose unittest ancestry is visible in this file.
    bases = {cls.name: {ast.unparse(base) for base in cls.bases} for cls in classes}
    parents = set().union(*bases.values())
    cases = {"TestCase", "unittest.TestCase", "IsolatedAsyncioTestCase", "unittest.IsolatedAsyncioTestCase"}
    text = source.splitlines()
    lines = {}
    for cls in classes:
        if not bases[cls.name] & cases:
            continue
        cases.add(cls.name)
        if cls.name in parents:
            continue
        seen = set()
        for method in cls.body:
            if not isinstance(method, (ast.FunctionDef, ast.AsyncFunctionDef)) or not method.name.startswith("test"):
                continue
            if method.name in seen:
                return {}
            seen.add(method.name)
            start = method.decorator_list[0].lineno if method.decorator_list else method.lineno
            # An appended method normally starts with a blank separator.
            while start > 1 and not text[start - 2].strip():
                start -= 1
            name = f"{cls.name}.{method.name}"
            for line in range(start, method.end_lineno + 1):
                lines[line] = name
    return lines


def _selectors(ancestor, path, root):
    module = Path(path).stem
    patch = subprocess.check_output(["git", "diff", "--unified=0", "--no-renames", "--no-ext-diff",
                                     "--no-textconv", "--no-color", ancestor, "--", path], cwd=root)
    hunks = HUNK.findall(patch)
    if not hunks or b"\nnew file mode " in patch:
        return [module]  # Includes untracked and newly added modules.
    try:
        before = _test_lines(subprocess.check_output(["git", "show", f"{ancestor}:{path}"], cwd=root))
        after = _test_lines((Path(root) / path).read_bytes())
    except SyntaxError:
        return [module]

    # Use both sides of each hunk. A pure deletion has no new lines, and
    # its new line number may point at an entirely different method.
    changed = set()
    for old, removed, new, added in hunks:
        for lines, start, count in ((before, old, removed), (after, new, added)):
            for line in range(int(start), int(start) + int(count or 1)):
                changed.add(lines.get(line))
    if not changed or not changed.issubset(after.values()):
        return [module]  # Shared code (None), or a method that no longer exists.
    return [f"{module}.{name}" for name in sorted(changed)]


def changed_tests(base, paths, root):
    """Include committed, staged and unstaged edits since the branch point."""
    if not paths:
        return {}
    ancestor = subprocess.check_output(["git", "merge-base", base, "HEAD"], cwd=root, text=True).strip()
    return {path: _selectors(ancestor, path, root) for path in paths}
