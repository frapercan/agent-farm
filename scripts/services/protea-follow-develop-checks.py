#!/usr/bin/env python3
"""The decisions the develop follower reads out of files, kept out of bash.

``protea-follow-develop.sh`` moves the laptop's public instance along
``develop``. Every question it answers from the content of a file (a
lockfile, a migration, a GitHub response, a health document, the declaration)
is answered here, where it can be parsed instead of grepped and tested without
a machine. The shell script owns the order of the steps and every side effect;
this module owns none: it reads its arguments and standard input and prints
tab separated lines.

Subcommands (each prints TSV lines; see its function for the exact columns):

  lock-diff OLD_LOCK NEW_LOCK        which git siblings move, which other packages move
  installed SITE_PACKAGES            the commit of every package installed from git
  left-the-lock SITE_PACKAGES LOCK   the packages installed from git that LOCK does not name
  pip-check BEFORE AFTER             which problems two pip check outputs share, gain or lose
  migrations ...                     what ``alembic upgrade head`` would run, and its risks
  required-checks BRANCH_JSON        the checks a protected branch requires
  check-runs REQUIRED RUNS_JSON      whether one commit's check runs satisfy them
  pull-request PULLS_JSON SHA BRANCH the merged pull request that brought SHA
  health EXPECTED_SHA                whether a /health document names EXPECTED_SHA
  declare DECLARATION HAVE [TARGET]  check the declaration, or move it to TARGET
  json-field KEY                     one top level field of a JSON document
  json-rows KEY...                   chosen fields of each object of a JSON array

Exit status: 0 when the question was answered (whatever the answer), 1 when
the answer is a plain "no" a caller tests for, 2 when the input cannot be read.
A caller must treat 2 as a refusal, never as an empty answer.

Runs on the system interpreter with the standard library only (Python 3.11 or
newer, for tomllib), started with ``python3 -I`` so nothing on the path or in
the working directory is imported.
"""

from __future__ import annotations

import argparse
import ast
import json
import re
import sys
import tomllib
import unicodedata
from collections.abc import Iterable, Iterator
from dataclasses import dataclass, field
from pathlib import Path

#: The conclusions GitHub's branch protection accepts for a required check.
#: A skipped job reports success to a required check, and neutral passes too.
PASSING_CONCLUSIONS = frozenset({"success", "neutral", "skipped"})

#: A statement that writes rows rather than shapes the schema. Matched by its
#: SQL shape (``UPDATE x SET``, ``DELETE FROM``) and not by a bare verb, so a
#: sentence such as "Update the identity" in a message is not read as SQL.
DATA_STATEMENT = re.compile(
    r"""\b(
        INSERT\s+INTO
      | UPDATE\s+(?:ONLY\s+)?"?[A-Za-z_][\w$."]*\s+(?:AS\s+\w+\s+)?SET
      | DELETE\s+FROM
      | MERGE\s+INTO
      | TRUNCATE\s+(?:TABLE\s+)?(?:ONLY\s+)?"?[A-Za-z_]
      | COPY\s+"?[A-Za-z_][\w$."]*\s*(?:\([^)]*\)\s*)?FROM
    )""",
    re.IGNORECASE | re.VERBOSE,
)

#: The table a piece of SQL names, for the statements a migration uses to
#: change the schema or the rows of an existing table.
SQL_TABLE_REFERENCES = re.compile(
    r"""
    \b(?:
        ALTER\s+TABLE(?:\s+IF\s+EXISTS)?(?:\s+ONLY)?
      | UPDATE(?:\s+ONLY)?
      | INSERT\s+INTO
      | DELETE\s+FROM(?:\s+ONLY)?
      | TRUNCATE(?:\s+TABLE)?(?:\s+ONLY)?
      | DROP\s+TABLE(?:\s+IF\s+EXISTS)?
      | LOCK(?:\s+TABLE)?(?:\s+ONLY)?
      | COMMENT\s+ON\s+TABLE
      | REINDEX\s+TABLE(?:\s+CONCURRENTLY)?
      | CLUSTER
      | VACUUM(?:\s+FULL)?
      | REFERENCES
      | COPY
      | CREATE\s+(?:UNIQUE\s+)?INDEX(?:\s+CONCURRENTLY)?(?:\s+IF\s+NOT\s+EXISTS)?(?:\s+\S+)?\s+ON(?:\s+ONLY)?
    )\s+("?[A-Za-z_][\w$]*"?(?:\."?[A-Za-z_][\w$]*"?)?)
    """,
    re.IGNORECASE | re.VERBOSE,
)

#: ``op.<name>`` calls and the positions of the tables they touch, as
#: (positional indexes, keyword names). Alembic's signatures, 1.13 to 1.16.
OP_TABLE_ARGUMENTS: dict[str, tuple[tuple[int, ...], tuple[str, ...]]] = {
    "add_column": ((0,), ("table_name",)),
    "alter_column": ((0,), ("table_name",)),
    "drop_column": ((0,), ("table_name",)),
    "create_index": ((1,), ("table_name",)),
    "drop_index": ((1,), ("table_name",)),
    "create_unique_constraint": ((1,), ("table_name",)),
    "create_check_constraint": ((1,), ("table_name",)),
    "create_primary_key": ((1,), ("table_name",)),
    "create_exclude_constraint": ((1,), ("table_name",)),
    "drop_constraint": ((1,), ("table_name",)),
    "create_foreign_key": ((1, 2), ("source_table", "referent_table")),
    "drop_table": ((0,), ("table_name",)),
    "rename_table": ((0, 1), ("old_table_name", "new_table_name")),
    "batch_alter_table": ((0,), ("table_name",)),
    "create_table_comment": ((0,), ("table_name",)),
    "drop_table_comment": ((0,), ("table_name",)),
}

#: ``op.<name>`` calls that touch no existing table: the naming helper and the
#: sequences. ``create_table`` is read on its own, for its foreign keys.
OP_WITHOUT_TABLE = frozenset({"f", "create_sequence", "drop_sequence"})


class AuditError(Exception):
    """An input cannot be read, so nothing about it can be promised."""


#: Typographic punctuation GitHub titles may carry, and the ASCII the
#: declaration file is written in.
ASCII_PUNCTUATION = str.maketrans({
    "\u2010": "-", "\u2011": "-", "\u2012": "-", "\u2013": "-", "\u2014": "-", "\u2015": "-",
    "\u2018": "'", "\u2019": "'", "\u201c": '"', "\u201d": '"', "\u2026": "...", "\u00a0": " ",
})


def ascii_text(text: str) -> str:
    """TEXT in plain ASCII: dashes and quotes made plain, accents dropped."""
    folded = unicodedata.normalize("NFKD", text.translate(ASCII_PUNCTUATION))
    return folded.encode("ascii", "ignore").decode("ascii")


def normalise_name(name: str) -> str:
    """A distribution name as PEP 503 compares it."""
    return re.sub(r"[-_.]+", "-", name).lower()


def bare_table(name: str) -> str:
    """``public.x`` and ``"x"`` both name the table x."""
    name = name.replace('"', "")
    return name.split(".", 1)[1] if name.lower().startswith("public.") else name


# --------------------------------------------------------------------------
# lock-diff
# --------------------------------------------------------------------------


@dataclass(frozen=True)
class LockedPackage:
    name: str
    version: str
    kind: str
    url: str
    commit: str
    files: tuple[str, ...]


def read_lock(path: Path) -> dict[str, LockedPackage]:
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    packages: dict[str, LockedPackage] = {}
    for raw in data.get("package", []):
        source = raw.get("source") or {}
        packages[normalise_name(raw["name"])] = LockedPackage(
            name=raw["name"],
            version=str(raw.get("version", "")),
            kind=source.get("type") or "pypi",
            url=source.get("url", ""),
            commit=source.get("resolved_reference") or source.get("reference") or "",
            files=tuple(sorted(f.get("hash", "") for f in raw.get("files", []))),
        )
    return packages


#: What a stop about a package that does not come from git adds to its reason.
NOT_FROM_GIT = "in poetry.lock, and it does not come from git"


def lock_diff(old_path: Path, new_path: Path) -> list[str]:
    """``sibling NAME OLD NEW URL`` for every git package of the new lock, and
    ``stop NAME WHY`` for every other package that moved.

    A sibling is what the follower may install by itself, with ``--no-deps``,
    because it is pinned by commit and its version string proves nothing. Any
    other package moving means a resolver run, which can replace the hand
    pinned CUDA build of torch: that is the author's call, not a poll's.

    WHY is the whole reason, written after the package's name. Only this
    function knows where the package comes from, so only it says so: a reason
    the follower completed itself once told the author that a git package
    leaving the lock "does not come from git".
    """
    old, new = read_lock(old_path), read_lock(new_path)
    lines: list[str] = []
    for key in sorted(set(old) | set(new)):
        before, after = old.get(key), new.get(key)
        if after is not None and after.kind == "git":
            if before is not None and before.kind != "git":
                lines.append(f"stop\t{after.name}\tchanges from {before.kind} to git in poetry.lock")
            if not re.fullmatch(r"[0-9a-f]{40}", after.commit):
                lines.append(f"stop\t{after.name}\thas no 40 character commit in poetry.lock")
                continue
            was = before.commit if before is not None and before.kind == "git" else "-"
            lines.append(f"sibling\t{after.name}\t{was}\t{after.commit}\t{after.url}")
            continue
        if before is not None and before.kind == "git" and after is None:
            lines.append(f"stop\t{before.name}\tleaves poetry.lock; it came from git, so the deploy uninstalls it")
            continue
        if before == after:
            continue
        if before is None:
            assert after is not None
            lines.append(f"stop\t{after.name}\tenters the lock at {after.version} {NOT_FROM_GIT}")
        elif after is None:
            lines.append(f"stop\t{before.name}\tleaves the lock (was {before.version}) {NOT_FROM_GIT}")
        elif before.version != after.version:
            lines.append(f"stop\t{after.name}\tmoves {before.version} -> {after.version} {NOT_FROM_GIT}")
        elif (before.kind, before.url) != (after.kind, after.url):
            source = f"{after.kind} {after.url}".rstrip()
            lines.append(f"stop\t{after.name}\tchanges source to {source} {NOT_FROM_GIT}")
        else:
            lines.append(f"stop\t{after.name}\tkeeps {after.version} but its files changed {NOT_FROM_GIT}")
    return lines


# --------------------------------------------------------------------------
# installed
# --------------------------------------------------------------------------


@dataclass(frozen=True)
class GitInstall:
    """A distribution installed from git: its normalised name, the commit it
    was built from, and the repository, which together reinstall it exactly."""

    name: str
    commit: str
    url: str


def git_installs(site_packages: Path) -> list[GitInstall]:
    """Every distribution whose direct_url.json names a commit.

    The version string cannot be trusted for these: protea-method stayed at
    0.3.1 across two different commits. direct_url.json is the only witness.
    """
    installs: list[GitInstall] = []
    for info in sorted(site_packages.glob("*.dist-info")):
        direct = info / "direct_url.json"
        if not direct.is_file():
            continue
        try:
            document = json.loads(direct.read_text(encoding="utf-8"))
            commit, url = document["vcs_info"]["commit_id"], str(document.get("url") or "")
        except (ValueError, KeyError, TypeError):
            continue
        name = info.name.rsplit("-", 1)[0]
        metadata = info / "METADATA"
        if metadata.is_file():
            for line in metadata.read_text(encoding="utf-8", errors="replace").splitlines():
                if line.startswith("Name:"):
                    name = line.split(":", 1)[1].strip()
                    break
                if not line.strip():
                    break
        installs.append(GitInstall(normalise_name(name), commit, url))
    return installs


def installed_from_git(site_packages: Path) -> list[str]:
    """``NAME COMMIT`` for every distribution installed from git."""
    return [f"{install.name}\t{install.commit}" for install in git_installs(site_packages)]


def left_the_lock(site_packages: Path, lock_path: Path) -> list[str]:
    """``NAME COMMIT URL`` for every distribution installed from git that the
    lock names nowhere, under any source.

    These are what a deploy uninstalls once the siblings match the lock, so the
    environment holds what the lock holds: a package the hop takes out of the
    lock, and one an earlier hop left behind before the follower uninstalled
    anything. Left installed, such a package keeps requirements nobody checks
    any more: protea-runners and protea-reranker-lab still pin protea-contracts
    at the 1.8.0 commit that 2.0.0 replaced. COMMIT and URL are what a rollback
    reinstalls, so a record without a URL is never listed. Nor is a
    distribution not installed from git: the follower does not run a resolver,
    so it does not remove what one installed.
    """
    named = set(read_lock(lock_path))
    return [
        f"{install.name}\t{install.commit}\t{install.url}"
        for install in git_installs(site_packages)
        if install.url and install.name not in named
    ]


# --------------------------------------------------------------------------
# pip check
# --------------------------------------------------------------------------

#: What pip check prints when it finds nothing broken; every other line names a problem.
PIP_CHECK_CLEAN = "No broken requirements found."


def pip_check_problems(text: str) -> list[str]:
    """The problems a ``pip check`` output names, one per line, in order."""
    lines = (line.strip() for line in text.splitlines())
    return list(dict.fromkeys(line for line in lines if line and line != PIP_CHECK_CLEAN))


def compare_pip_checks(before: str, after: str) -> list[str]:
    """``new PROBLEM`` for what pip check finds after a change and did not find
    before it, ``kept PROBLEM`` for what it found both times, and ``gone
    PROBLEM`` for what the change mended.

    A deploy fails on a new problem only. An environment can fail pip check
    before the follower touches it: on 2026-12-11 the compute node's Python 3.14
    environment did, because esm 3.2.1.post1 requires a torchtext nobody
    installed. Mending that takes a resolver run, which is the author's call,
    so a problem that was already there is reported and does not undo a hop.
    """
    old, new = pip_check_problems(before), pip_check_problems(after)
    lines = [f"new\t{problem}" for problem in new if problem not in old]
    lines += [f"kept\t{problem}" for problem in new if problem in old]
    lines += [f"gone\t{problem}" for problem in old if problem not in new]
    return lines


# --------------------------------------------------------------------------
# migrations
# --------------------------------------------------------------------------


@dataclass
class Migration:
    revision: str
    down: tuple[str, ...]
    path: Path
    tree: ast.Module
    constants: dict[str, str]


@dataclass
class Findings:
    tables: set[str] = field(default_factory=set)
    data: list[str] = field(default_factory=list)
    unreadable: list[str] = field(default_factory=list)
    created_tables: set[str] = field(default_factory=set)
    added_columns: set[tuple[str, str]] = field(default_factory=set)
    dropped: list[str] = field(default_factory=list)


def _literal_revisions(node: ast.expr | None) -> tuple[str, ...] | None:
    if isinstance(node, ast.Constant) and (node.value is None or isinstance(node.value, str)):
        return () if node.value is None else (node.value,)
    if isinstance(node, (ast.Tuple, ast.List)) and all(
        isinstance(e, ast.Constant) and isinstance(e.value, str) for e in node.elts
    ):
        return tuple(e.value for e in node.elts)  # type: ignore[attr-defined]
    return None


def read_migration(path: Path) -> Migration:
    try:
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    except SyntaxError as exc:
        raise AuditError(f"{path.name} does not parse: {exc.msg} at line {exc.lineno}") from exc
    found: dict[str, tuple[str, ...] | None] = {}
    constants: dict[str, str] = {}
    for node in tree.body:
        targets: list[ast.expr] = []
        value: ast.expr | None = None
        if isinstance(node, ast.Assign):
            targets, value = node.targets, node.value
        elif isinstance(node, ast.AnnAssign):
            targets, value = [node.target], node.value
        for target in targets:
            if not isinstance(target, ast.Name):
                continue
            if target.id in ("revision", "down_revision"):
                found[target.id] = _literal_revisions(value)
            elif isinstance(value, ast.Constant) and isinstance(value.value, str):
                constants[target.id] = value.value
    revision = found.get("revision")
    if not revision or len(revision) != 1:
        raise AuditError(f"{path.name} names no literal revision")
    down = found.get("down_revision")
    if down is None:
        raise AuditError(f"{path.name} names no literal down_revision")
    return Migration(revision[0], down, path, tree, constants)


def _call_name(node: ast.Call) -> tuple[str | None, str | None]:
    """(receiver, attribute) of ``receiver.attribute(...)``; (None, name) of ``name(...)``."""
    func = node.func
    if isinstance(func, ast.Attribute):
        return (func.value.id if isinstance(func.value, ast.Name) else ""), func.attr
    if isinstance(func, ast.Name):
        return None, func.id
    return None, None


def _argument(node: ast.Call, index: int, keyword: str) -> ast.expr | None:
    for kw in node.keywords:
        if kw.arg == keyword:
            return kw.value
    return node.args[index] if index < len(node.args) else None


def _string(node: ast.expr | None, constants: dict[str, str] | None = None) -> str | None:
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return node.value
    if constants is not None and isinstance(node, ast.Name):
        return constants.get(node.id)
    return None


def _sql_text(node: ast.expr | None, constants: dict[str, str]) -> str | None:
    """The literal SQL of ``"..."``, a module constant, or ``sa.text(...)`` of either."""
    literal = _string(node, constants)
    if literal is not None:
        return literal
    if isinstance(node, ast.Call) and _call_name(node)[1] == "text" and node.args:
        return _string(node.args[0], constants)
    return None


def _foreign_key_tables(node: ast.AST) -> set[str]:
    """The tables a ``ForeignKey`` or ``ForeignKeyConstraint`` points at.

    Adding a foreign key locks the table it references, so a new table whose
    key points at a very large one still touches it.
    """
    tables: set[str] = set()
    for inner in ast.walk(node):
        if not isinstance(inner, ast.Call):
            continue
        name = _call_name(inner)[1]
        targets: list[ast.expr] = []
        if name == "ForeignKey" and inner.args:
            targets = [inner.args[0]]
        elif name == "ForeignKeyConstraint" and len(inner.args) > 1:
            second = inner.args[1]
            targets = list(second.elts) if isinstance(second, (ast.List, ast.Tuple)) else []
        for target in targets:
            text = _string(target)
            if text and "." in text:
                tables.add(bare_table(text.rsplit(".", 1)[0]))
    return tables


def _column_name(node: ast.expr | None) -> str | None:
    if isinstance(node, ast.Call) and _call_name(node)[1] == "Column" and node.args:
        return _string(node.args[0])
    return None


def _docstring_nodes(tree: ast.AST) -> set[int]:
    """Docstrings are prose, never SQL, so they are not read for statements."""
    ids: set[int] = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            body = node.body
            if body and isinstance(body[0], ast.Expr) and isinstance(body[0].value, ast.Constant):
                ids.add(id(body[0].value))
    return ids


def _read_sql(sql: str, findings: Findings, where: str) -> None:
    for statement in (s for s in sql.split(";") if s.strip()):
        match = DATA_STATEMENT.search(statement)
        if match:
            findings.data.append(f"{where}: {match.group(1).split()[0].upper()}")
        for reference in SQL_TABLE_REFERENCES.finditer(statement):
            findings.tables.add(bare_table(reference.group(1)))


def _executed_strings(nodes: Iterable[ast.AST]) -> set[int]:
    """The string arguments of ``execute`` and ``text``, which ``_read_sql`` reads.

    Every other string is still scanned for a data statement, because a helper
    may build SQL that reaches ``execute`` through a variable; these are left
    out of that scan only so one statement is not reported twice.
    """
    ids: set[int] = set()
    for root in nodes:
        for node in ast.walk(root):
            if isinstance(node, ast.Call) and _call_name(node)[1] in ("execute", "text") and node.args:
                ids.add(id(node.args[0]))
    return ids


def audit_nodes(nodes: Iterable[ast.AST], constants: dict[str, str], docstrings: set[int]) -> Findings:
    """What a block of migration code does to the database, read without running it."""
    findings = Findings()
    nodes = list(nodes)
    skip = docstrings | _executed_strings(nodes)
    for root in nodes:
        for node in ast.walk(root):
            if isinstance(node, ast.Constant) and isinstance(node.value, str) and id(node) not in skip:
                match = DATA_STATEMENT.search(node.value)
                if match:
                    findings.data.append(f"line {node.lineno}: {match.group(1).split()[0].upper()}")
            if not isinstance(node, ast.Call):
                continue
            receiver, name = _call_name(node)
            where = f"line {node.lineno}"
            if receiver == "op":
                _audit_op_call(node, name or "", findings, where, constants)
            elif name == "execute":
                sql = _sql_text(node.args[0], constants) if node.args else None
                if sql is None:
                    findings.unreadable.append(f"{where}: {receiver or 'a connection'}.execute runs SQL the audit cannot read")
                else:
                    _read_sql(sql, findings, where)
            elif name in ("bulk_insert", "bulk_save_objects", "add_all"):
                findings.data.append(f"{where}: {name} writes rows")
            elif name in ("Session", "sessionmaker"):
                findings.data.append(f"{where}: an ORM session, which writes rows through objects")
    return findings


def _audit_op_call(node: ast.Call, name: str, findings: Findings, where: str, constants: dict[str, str]) -> None:
    if name == "execute":
        sql = _sql_text(node.args[0], constants) if node.args else None
        if sql is None:
            findings.unreadable.append(f"{where}: op.execute runs SQL the audit cannot read")
        else:
            _read_sql(sql, findings, where)
        return
    if name in ("bulk_insert", "inline_literal"):
        findings.data.append(f"{where}: op.{name} writes rows")
        return
    if name == "get_bind":
        # The connection by itself writes nothing: every ``.execute`` it feeds
        # is read on its own, and one whose SQL cannot be read is a stop.
        return
    if name == "get_context":
        findings.unreadable.append(
            f"{where}: op.get_context can leave the single transaction (autocommit_block), "
            "and then a failure would no longer roll everything back"
        )
        return
    if name == "create_table":
        table = _string(_argument(node, 0, "table_name"))
        if table is None:
            findings.unreadable.append(f"{where}: op.create_table names a table the audit cannot read")
        else:
            findings.created_tables.add(bare_table(table))
        findings.tables |= _foreign_key_tables(node)
        return
    if name in OP_WITHOUT_TABLE:
        return
    if name not in OP_TABLE_ARGUMENTS:
        findings.unreadable.append(f"{where}: op.{name} is an operation the audit does not know")
        return
    indexes, keywords = OP_TABLE_ARGUMENTS[name]
    for index, keyword in zip(indexes, keywords, strict=True):
        argument = _argument(node, index, keyword)
        table = _string(argument)
        if table is None:
            if name == "drop_index" and argument is None:
                continue  # alembic finds the table of an index by itself
            findings.unreadable.append(f"{where}: op.{name} names a table the audit cannot read")
            continue
        findings.tables.add(bare_table(table))
    if name == "add_column":
        table = _string(_argument(node, 0, "table_name"))
        column = _column_name(_argument(node, 1, "column"))
        if table and column:
            findings.added_columns.add((bare_table(table), column))
        findings.tables |= _foreign_key_tables(node)
    elif name == "drop_table":
        findings.dropped.append(f"table {bare_table(_string(_argument(node, 0, 'table_name')) or '?')}")
    elif name == "drop_column":
        table = bare_table(_string(_argument(node, 0, "table_name")) or "?")
        column = _string(_argument(node, 1, "column_name")) or "?"
        findings.dropped.append(f"column {table}.{column}")


def _functions(tree: ast.Module) -> dict[str, ast.FunctionDef]:
    return {n.name: n for n in tree.body if isinstance(n, ast.FunctionDef)}


def _reachable(function: ast.FunctionDef, helpers: dict[str, ast.FunctionDef]) -> list[ast.AST]:
    """The function and every module level helper it calls, followed transitively."""
    seen: dict[str, ast.AST] = {function.name: function}
    pending: list[ast.AST] = [function]
    while pending:
        for node in ast.walk(pending.pop()):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
                helper = helpers.get(node.func.id)
                if helper is not None and helper.name not in seen:
                    seen[helper.name] = helper
                    pending.append(helper)
    return list(seen.values())


def upgrade_side(migration: Migration) -> list[ast.AST]:
    """Everything that may run on upgrade: the module without ``downgrade``.

    Module level code runs at import, and a helper is read whether or not the
    audit can prove ``upgrade`` calls it: a false alarm costs the author a
    look, a missed DELETE costs rows.
    """
    return [n for n in migration.tree.body if not (isinstance(n, ast.FunctionDef) and n.name == "downgrade")]


def downgrade_verdict(migration: Migration, upgrade: Findings, docstrings: set[int]) -> tuple[bool, str]:
    """Whether ``alembic downgrade`` may undo this revision unattended.

    Safe means: a downgrade exists and does something, writes no rows, runs
    only SQL the audit can read, and drops only what this revision's own
    upgrade created. Dropping those loses at most what the minutes of the
    deploy wrote into them. A downgrade that raises is not unsafe: PROTEA's
    raise when the new structures already hold rows, and a raise inside the
    migration's transaction rolls the whole downgrade back, so the database
    is either downgraded or untouched.
    """
    functions = _functions(migration.tree)
    downgrade = functions.get("downgrade")
    if downgrade is None:
        return False, "no downgrade function"
    body = [s for s in downgrade.body if not (isinstance(s, ast.Expr) and isinstance(s.value, ast.Constant))]
    if not body or all(isinstance(s, ast.Pass) for s in body):
        return False, "the downgrade does nothing"
    helpers = {k: v for k, v in functions.items() if k not in ("upgrade", "downgrade")}
    findings = audit_nodes(_reachable(downgrade, helpers), migration.constants, docstrings)
    if findings.data:
        return False, "the downgrade writes rows: " + "; ".join(findings.data[:3])
    if findings.unreadable:
        return False, "; ".join(findings.unreadable[:3])
    for dropped in findings.dropped:
        kind, _, what = dropped.partition(" ")
        if kind == "table" and what in upgrade.created_tables:
            continue
        if kind == "column" and tuple(what.split(".", 1)) in upgrade.added_columns:
            continue
        return False, f"the downgrade drops {dropped}, which the upgrade did not create"
    return True, "undoes only what the upgrade added"


def _ancestors(revision: str, graph: dict[str, Migration]) -> set[str]:
    seen: set[str] = set()
    pending = [revision]
    while pending:
        current = pending.pop()
        if current not in seen:
            seen.add(current)
            pending.extend(graph[current].down)
    return seen


def audit_migrations(
    versions: Path,
    current: list[str],
    sizes: dict[str, int],
    limit: int,
    changed: list[str],
) -> list[str]:
    """What ``alembic upgrade head`` would run from CURRENT, and what each step risks.

    Columns: ``head REV``; ``current REV``; ``pending REV FILE`` in upgrade
    order; ``touch REV TABLE BYTES``; ``stop REV WHY``; ``info REV WHY``;
    ``downgrade REV safe|unsafe WHY``.
    """
    graph: dict[str, Migration] = {}
    for path in sorted(versions.glob("*.py")):
        if path.name == "__init__.py":
            continue
        migration = read_migration(path)
        if migration.revision in graph:
            raise AuditError(f"revision {migration.revision} is defined twice")
        graph[migration.revision] = migration
    for migration in graph.values():
        for down in migration.down:
            if down not in graph:
                raise AuditError(f"{migration.path.name} revises {down}, which no file defines")
    children = {d for m in graph.values() for d in m.down}
    heads = sorted(r for r in graph if r not in children)
    if len(heads) != 1:
        raise AuditError(f"the migrations have {len(heads)} heads ({', '.join(heads)}); upgrade head would refuse")
    head = heads[0]
    for revision in current:
        if revision not in graph:
            raise AuditError(f"the database is at {revision}, which this revision's migrations do not contain")
    applied: set[str] = set()
    for revision in current:
        applied |= _ancestors(revision, graph)
    pending = _ancestors(head, graph) - applied

    order: list[str] = []
    placed = set(applied)
    while len(order) < len(pending):
        ready = sorted(r for r in pending - set(order) if all(d in placed for d in graph[r].down))
        if not ready:
            raise AuditError("the pending migrations do not form a chain the audit can order")
        order.extend(ready)
        placed.update(ready)

    lines = [f"head\t{head}"] + [f"current\t{r}" for r in current]
    by_file = {m.path.name: m for m in graph.values()}
    for name in changed:
        migration = by_file.get(Path(name).name)
        if migration is not None and migration.revision not in pending:
            lines.append(
                f"info\t{migration.revision}\t{Path(name).name} changed although the database "
                "already holds it, so alembic will not run it again"
            )
    for revision in order:
        migration = graph[revision]
        docstrings = _docstring_nodes(migration.tree)
        lines.append(f"pending\t{revision}\t{migration.path.name}")
        findings = audit_nodes(upgrade_side(migration), migration.constants, docstrings)
        for table in sorted(findings.tables - findings.created_tables):
            size = sizes.get(table, 0)
            lines.append(f"touch\t{revision}\t{table}\t{size}")
            if size > limit:
                lines.append(
                    f"stop\t{revision}\ttouches {table}, {size / 2**30:.1f} GiB, "
                    f"over the {limit / 2**30:.1f} GiB limit"
                )
        for statement in dict.fromkeys(findings.data):
            lines.append(f"stop\t{revision}\tcarries a data statement ({statement})")
        for problem in dict.fromkeys(findings.unreadable):
            lines.append(f"stop\t{revision}\t{problem}")
        safe, why = downgrade_verdict(migration, findings, docstrings)
        lines.append(f"downgrade\t{revision}\t{'safe' if safe else 'unsafe'}\t{why}")
    return lines


def read_sizes(path: Path) -> dict[str, int]:
    sizes: dict[str, int] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        name, _, size = line.partition("\t")
        if not size.strip().isdigit():
            raise AuditError(f"the table sizes carry a line that is not 'name<TAB>bytes': {line!r}")
        sizes[bare_table(name.strip())] = int(size)
    return sizes


# --------------------------------------------------------------------------
# GitHub: required checks, check runs, pull requests
# --------------------------------------------------------------------------


def json_documents(text: str) -> Iterator[object]:
    """Every JSON document in a stream, as ``gh api --paginate`` prints pages."""
    decoder = json.JSONDecoder()
    index = 0
    while True:
        while index < len(text) and text[index].isspace():
            index += 1
        if index >= len(text):
            return
        document, index = decoder.raw_decode(text, index)
        yield document


def required_checks(branch: dict) -> list[str]:
    """``required NAME APP`` for each check the branch protection requires."""
    protection = (branch.get("protection") or {}).get("required_status_checks") or {}
    checks = protection.get("checks") or [{"context": c, "app_id": None} for c in protection.get("contexts", [])]
    return [f"required\t{c['context']}\t{c.get('app_id') or '-'}" for c in checks if c.get("context")]


def evaluate_check_runs(required: list[tuple[str, str]], documents: Iterable[object], missing: str) -> list[str]:
    """Whether a commit's check runs satisfy the required checks.

    The newest run of a name wins, so a check re-run green after a red one
    counts as green. A required check that names an app is satisfied only by
    a run from that app, which is what branch protection itself enforces.
    """
    runs: list[dict] = []
    for document in documents:
        if isinstance(document, dict):
            runs.extend(r for r in document.get("check_runs", []) if isinstance(r, dict))
    lines: list[str] = []
    verdicts: set[str] = set()
    for name, app in required:
        matching = [
            r for r in runs
            if r.get("name") == name and (app == "-" or str((r.get("app") or {}).get("id")) == app)
        ]
        if not matching:
            lines.append(f"{missing}\t{name}\tno run")
            verdicts.add(missing)
            continue
        latest = max(matching, key=lambda r: int(r.get("id") or 0))
        if latest.get("status") != "completed":
            lines.append(f"pending\t{name}\t{latest.get('status')}")
            verdicts.add("pending")
        elif latest.get("conclusion") in PASSING_CONCLUSIONS:
            lines.append(f"pass\t{name}\t{latest.get('conclusion')}")
        else:
            lines.append(f"red\t{name}\t{latest.get('conclusion')}")
            verdicts.add("red")
    verdict = "red" if "red" in verdicts else "pending" if "pending" in verdicts else "green"
    lines.append(f"verdict\t{verdict}")
    return lines


def merged_pull_request(pulls: list, commit: str, branch: str) -> str | None:
    """``NUMBER HEAD_SHA TITLE`` of the pull request merged into BRANCH as COMMIT."""
    candidates = [
        p for p in pulls
        if isinstance(p, dict) and (p.get("base") or {}).get("ref") == branch and p.get("merged_at")
    ]
    candidates.sort(key=lambda p: p.get("merge_commit_sha") != commit)
    if not candidates:
        return None
    chosen = candidates[0]
    title = " ".join(ascii_text(str(chosen.get("title", ""))).split())
    return f"{chosen['number']}\t{(chosen.get('head') or {}).get('sha', '')}\t{title}"


# --------------------------------------------------------------------------
# health
# --------------------------------------------------------------------------


def health_problems(document: dict, expected: str, declared: bool, docs: bool) -> list[str]:
    """What a /health document says that differs from EXPECTED.

    ``None`` in a flag means the API could not answer the question, which is
    never agreement.
    """
    problems: list[str] = []
    if document.get("status") != "ok":
        problems.append(f"status is {document.get('status')!r}")
    if document.get("code_revision") != expected:
        problems.append(f"code_revision is {document.get('code_revision')}")
    if declared:
        if document.get("declared_revision") != expected:
            problems.append(f"declared_revision is {document.get('declared_revision')}")
        if document.get("revision_matches_declaration") is not True:
            problems.append(f"revision_matches_declaration is {document.get('revision_matches_declaration')}")
    if docs:
        if document.get("docs_revision") != expected:
            problems.append(f"docs_revision is {document.get('docs_revision')}")
        if document.get("docs_match_code") is not True:
            problems.append(f"docs_match_code is {document.get('docs_match_code')}")
    return problems


# --------------------------------------------------------------------------
# declare
# --------------------------------------------------------------------------

DECLARATION_KEYS = ("coordinator", "schema-applied")
SEPARATOR = re.compile(r"^#\s*-{10,}\s*$")


def move_declaration(text: str, have: str, target: str | None, note: list[str]) -> str:
    """The declaration with both lines moved to TARGET and NOTE added above them.

    Refuses a file that carries any line besides comments and the two keys:
    an override line pins a sibling ahead of the lock, and the follower, which
    installs exactly what the lock says, cannot honour it. Refuses a file whose
    coordinator is not HAVE: then the tree and the declaration disagree about
    what the workers run, and moving either would be a guess.
    """
    lines = text.splitlines()
    seen: dict[str, int] = {}
    for number, line in enumerate(lines):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        key, _, value = stripped.partition(" ")
        if key not in DECLARATION_KEYS or not re.fullmatch(r"[0-9a-f]{40}", value.strip()):
            raise AuditError(f"the declaration carries a line the follower does not know: {stripped!r}")
        if key in seen:
            raise AuditError(f"the declaration names {key} twice")
        seen[key] = number
    if "coordinator" not in seen:
        raise AuditError("the declaration carries no coordinator line")
    declared = lines[seen["coordinator"]].split()[1]
    if declared != have:
        raise AuditError(f"the declaration names {declared[:12]} but the tree is at {have[:12]}")
    if target is None:
        return text
    for key, number in seen.items():
        lines[number] = f"{key} {target}"
    if "schema-applied" not in seen:
        lines.insert(seen["coordinator"] + 1, f"schema-applied {target}")
    first = min(seen.values())
    anchor = first - 1 if first > 0 and SEPARATOR.match(lines[first - 1]) else first
    block = [f"# {line}".rstrip() for line in note] + ["#"]
    if anchor == 0 or lines[anchor - 1].strip() != "#":
        block.insert(0, "#")
    lines[anchor:anchor] = block
    return "\n".join(lines) + "\n"


# --------------------------------------------------------------------------
# command line
# --------------------------------------------------------------------------


def _print(lines: Iterable[str]) -> None:
    for line in lines:
        print(line)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("lock-diff")
    p.add_argument("old", type=Path)
    p.add_argument("new", type=Path)

    p = sub.add_parser("installed")
    p.add_argument("site_packages", type=Path)

    p = sub.add_parser("left-the-lock")
    p.add_argument("site_packages", type=Path)
    p.add_argument("lock", type=Path)

    p = sub.add_parser("pip-check")
    p.add_argument("before", type=Path)
    p.add_argument("after", type=Path)

    p = sub.add_parser("migrations")
    p.add_argument("--versions", type=Path, required=True)
    p.add_argument("--current", default="", help="comma separated revisions from alembic_version")
    p.add_argument("--sizes", type=Path, required=True)
    p.add_argument("--limit", type=int, required=True)
    p.add_argument("--changed", default="", help="comma separated migration files the hop changes")

    p = sub.add_parser("required-checks")
    p.add_argument("branch_json", type=Path)

    p = sub.add_parser("check-runs")
    p.add_argument("required", type=Path)
    p.add_argument("runs", type=Path)
    p.add_argument("--missing", choices=("red", "pending"), default="red")

    p = sub.add_parser("pull-request")
    p.add_argument("pulls_json", type=Path)
    p.add_argument("commit")
    p.add_argument("branch")

    p = sub.add_parser("health")
    p.add_argument("expected")
    p.add_argument("--declared", action="store_true")
    p.add_argument("--docs", action="store_true")

    p = sub.add_parser("declare")
    p.add_argument("declaration", type=Path)
    p.add_argument("have")
    p.add_argument("target", nargs="?")
    p.add_argument("--note", type=Path)

    p = sub.add_parser("json-field")
    p.add_argument("key")

    p = sub.add_parser("json-rows")
    p.add_argument("keys", nargs="+")

    args = parser.parse_args(argv)
    try:
        if args.command == "lock-diff":
            _print(lock_diff(args.old, args.new))
        elif args.command in ("installed", "left-the-lock"):
            if not args.site_packages.is_dir():
                raise AuditError(f"{args.site_packages} is not a directory")
            if args.command == "installed":
                _print(installed_from_git(args.site_packages))
            else:
                _print(left_the_lock(args.site_packages, args.lock))
        elif args.command == "pip-check":
            before, after = (path.read_text(encoding="utf-8", errors="replace") for path in (args.before, args.after))
            _print(compare_pip_checks(before, after))
        elif args.command == "migrations":
            current = [r for r in args.current.split(",") if r]
            changed = [c for c in args.changed.split(",") if c]
            _print(audit_migrations(args.versions, current, read_sizes(args.sizes), args.limit, changed))
        elif args.command == "required-checks":
            lines = required_checks(json.loads(args.branch_json.read_text(encoding="utf-8")))
            if not lines:
                raise AuditError("the branch protection requires no check, so there is nothing to read green from")
            _print(lines)
        elif args.command == "check-runs":
            required = []
            for line in args.required.read_text(encoding="utf-8").splitlines():
                parts = line.split("\t")
                if len(parts) == 3 and parts[0] == "required":
                    required.append((parts[1], parts[2]))
            if not required:
                raise AuditError(f"{args.required} lists no required check")
            documents = json_documents(args.runs.read_text(encoding="utf-8"))
            _print(evaluate_check_runs(required, documents, args.missing))
        elif args.command == "pull-request":
            documents = list(json_documents(args.pulls_json.read_text(encoding="utf-8")))
            pulls = [p for d in documents for p in (d if isinstance(d, list) else [d])]
            found = merged_pull_request(pulls, args.commit, args.branch)
            if found is None:
                return 1
            print(found)
        elif args.command == "health":
            problems = health_problems(json.loads(sys.stdin.read()), args.expected, args.declared, args.docs)
            _print(problems)
            return 1 if problems else 0
        elif args.command == "declare":
            note = args.note.read_text(encoding="utf-8").splitlines() if args.note else []
            text = move_declaration(args.declaration.read_text(encoding="utf-8"), args.have, args.target, note)
            if args.target is not None:
                sys.stdout.write(text)
        elif args.command == "json-field":
            document = json.loads(sys.stdin.read())
            value = document.get(args.key) if isinstance(document, dict) else None
            print("" if value is None else value)
        elif args.command == "json-rows":
            rows = [r for d in json_documents(sys.stdin.read()) for r in (d if isinstance(d, list) else [d])]
            for row in rows:
                if not isinstance(row, dict):
                    raise AuditError(f"a row that is not an object: {row!r}")
                print("\t".join("" if row.get(k) is None else str(row.get(k)) for k in args.keys))
    except (AuditError, OSError, ValueError, KeyError, tomllib.TOMLDecodeError) as exc:
        print(f"error\t{exc}")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
