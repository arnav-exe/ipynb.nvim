"""Compare what IPython runs before and after a language server edited cells. Used by test_magics.lua.

Reads [{"kind", "before", "after", "old", "new"}] from stdin, and prints one line per difference.
"""
import ast
import json
import re
import sys

from IPython.core.inputtransformer2 import TransformerManager


def parse(source):
    """The cell as Python code: magics have become calls of get_ipython()."""
    first = re.match(r"\s*(%%(?:time|timeit|capture)\b.*)(?:\n|$)", source)
    if first:
        # To the transformer, the rest is only text, but these run it as Python code
        body = parse(source[first.end():])
        return body if isinstance(body, str) else ast.parse(f"get_ipython()({first[1]!r})").body + body
    try:
        return ast.parse(TransformerManager().transform_cell(source)).body
    except SyntaxError as error:
        return f"{type(error).__name__}: {error.msg}"


def import_blocks(body):
    """The statements in order, with neighbouring imports as one set. Sorting may only change the order in a set."""
    result = []
    for statement in body:
        if isinstance(statement, (ast.Import, ast.ImportFrom)):
            if not result or not isinstance(result[-1], set):
                result.append(set())
            module = getattr(statement, "module", None)
            result[-1] |= {(module, name.name, name.asname) for name in statement.names}
        else:
            blocks = [import_blocks(statement.__dict__.pop(field, [])) for field in ("body", "orelse")]
            result.append((ast.dump(statement), blocks))
    return result


def is_magic(node):
    return isinstance(node, ast.Call) and "get_ipython" in ast.dump(node.func)


def fixed(body):
    """The magics in order, and the names in each part of the code between two of them."""
    result = [set()]

    def visit(node):
        if is_magic(node):
            result.extend([ast.dump(node), set()])
            return
        for field in ("id", "name", "attr", "arg", "module"):
            if isinstance(getattr(node, field, None), str):
                result[-1].add(getattr(node, field))
        for child in ast.iter_child_nodes(node):
            visit(child)

    for statement in body:
        visit(statement)
    return result


def difference(case):
    before, after = parse(case["before"]), parse(case["after"])
    if isinstance(before, str):
        # Neither ran before nor has to now, but it may not be touched for that
        return None
    if isinstance(after, str):
        return after
    kind = case["kind"]
    if kind == "imports":
        same = import_blocks(before) == import_blocks(after)
    elif kind == "fix":
        old, new = fixed(before), fixed(after)
        same = len(old) == len(new) and all(n <= o if isinstance(o, set) else n == o for o, n in zip(old, new))
    else:
        old, new = (" ".join(map(ast.dump, body)) for body in (before, after))
        if kind == "rename":
            # The text of a magic can keep the old name, because servers do not see it
            old, new = (re.sub(rf"\b{case['old']}\b", case["new"], text) for text in (old, new))
        same = old == new
    return None if same else "runs differently"


for case in json.load(sys.stdin):
    problem = difference(case)
    if problem:
        print(f"{case['kind']}: {problem}\n--- before\n{case['before']}\n--- after\n{case['after']}\n")
