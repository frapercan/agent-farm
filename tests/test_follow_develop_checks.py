"""Tests for scripts/services/protea-follow-develop-checks.py.

The helper answers the develop follower's questions about files: which
packages a lockfile moves, what a set of migrations would do to the database,
whether a pull request is green, what /health says and how the declaration
moves. Each answer decides whether the public instance deploys alone, waits
for the author, or refuses, so each is pinned here on small fixtures.
"""

from __future__ import annotations

import importlib.util
import io
import json
import sys
import textwrap
from contextlib import redirect_stdout
from pathlib import Path

import pytest

HELPER = Path(__file__).resolve().parents[1] / "scripts" / "services" / "protea-follow-develop-checks.py"
_spec = importlib.util.spec_from_file_location("follow_develop_checks", HELPER)
checks = importlib.util.module_from_spec(_spec)
sys.modules["follow_develop_checks"] = checks
_spec.loader.exec_module(checks)

SHA_A = "a" * 40
SHA_B = "b" * 40
GIB = 2**30


# --------------------------------------------------------------------------
# lock-diff
# --------------------------------------------------------------------------

def lock(packages: list[dict]) -> str:
    out = []
    for p in packages:
        out.append(f'[[package]]\nname = "{p["name"]}"\nversion = "{p.get("version", "1.0")}"\n')
        out.append(f'files = [{{file = "f", hash = "{p.get("hash", "sha256:1")}"}}]\n')
        if "commit" in p:
            out.append(f'[package.source]\ntype = "git"\nurl = "https://x/{p["name"]}.git"\n')
            out.append(f'reference = "{p["commit"]}"\nresolved_reference = "{p["commit"]}"\n')
        out.append("\n")
    return "".join(out)


def diff(tmp_path: Path, old: list[dict], new: list[dict]) -> list[str]:
    (tmp_path / "old.lock").write_text(lock(old))
    (tmp_path / "new.lock").write_text(lock(new))
    return checks.lock_diff(tmp_path / "old.lock", tmp_path / "new.lock")


def test_every_git_sibling_is_listed_moved_or_not(tmp_path):
    lines = diff(
        tmp_path,
        [{"name": "protea-method", "commit": SHA_A}, {"name": "protea-contracts", "commit": SHA_A}],
        [{"name": "protea-method", "commit": SHA_B}, {"name": "protea-contracts", "commit": SHA_A}],
    )
    assert f"sibling\tprotea-method\t{SHA_A}\t{SHA_B}\thttps://x/protea-method.git" in lines
    assert f"sibling\tprotea-contracts\t{SHA_A}\t{SHA_A}\thttps://x/protea-contracts.git" in lines
    assert not [line for line in lines if line.startswith("stop")]


NOT_FROM_GIT = "in poetry.lock, and it does not come from git"


def test_a_package_from_pypi_moving_stops(tmp_path):
    lines = diff(tmp_path, [{"name": "torch", "version": "2.11.0"}], [{"name": "torch", "version": "2.12.0"}])
    assert lines == [f"stop\ttorch\tmoves 2.11.0 -> 2.12.0 {NOT_FROM_GIT}"]


def test_a_package_entering_leaving_or_changing_files_stops(tmp_path):
    lines = diff(
        tmp_path,
        [{"name": "numpy"}, {"name": "scipy", "hash": "sha256:1"}],
        [{"name": "pandas"}, {"name": "scipy", "hash": "sha256:2"}],
    )
    assert f"stop\tnumpy\tleaves the lock (was 1.0) {NOT_FROM_GIT}" in lines
    assert f"stop\tpandas\tenters the lock at 1.0 {NOT_FROM_GIT}" in lines
    assert f"stop\tscipy\tkeeps 1.0 but its files changed {NOT_FROM_GIT}" in lines


def test_a_sibling_pinned_to_a_branch_stops(tmp_path):
    lines = diff(tmp_path, [{"name": "protea-method", "commit": SHA_A}], [{"name": "protea-method", "commit": "main"}])
    assert lines == ["stop\tprotea-method\thas no 40 character commit in poetry.lock"]


def test_a_git_package_leaving_the_lock_stops_and_says_it_came_from_git(tmp_path):
    lines = diff(
        tmp_path,
        [{"name": "protea-runners", "commit": SHA_A}, {"name": "protea-method", "commit": SHA_A}],
        [{"name": "protea-method", "commit": SHA_A}],
    )
    assert "stop\tprotea-runners\tleaves poetry.lock; it came from git, so the deploy uninstalls it" in lines
    staying = f"sibling\tprotea-method\t{SHA_A}\t{SHA_A}\thttps://x/protea-method.git"
    assert staying in lines, "the sibling staying is listed"
    assert not [line for line in lines if "does not come from git" in line]


def test_only_a_package_that_is_not_from_git_is_said_not_to_come_from_it(tmp_path):
    lines = diff(
        tmp_path,
        [{"name": "protea-sources", "version": "0.2.0"}, {"name": "protea-backends", "commit": SHA_A}],
        [{"name": "protea-sources", "commit": SHA_B}, {"name": "protea-backends", "version": "0.1.0"}],
    )
    assert "stop\tprotea-sources\tchanges from pypi to git in poetry.lock" in lines
    assert f"stop\tprotea-backends\tmoves 1.0 -> 0.1.0 {NOT_FROM_GIT}" in lines


def test_the_installed_commit_is_read_from_direct_url(tmp_path):
    info = tmp_path / "protea_method-0.3.1.dist-info"
    info.mkdir()
    (info / "METADATA").write_text("Metadata-Version: 2.1\nName: protea_method\nVersion: 0.3.1\n\nbody\n")
    (info / "direct_url.json").write_text(json.dumps({"url": "u", "vcs_info": {"commit_id": SHA_A, "vcs": "git"}}))
    other = tmp_path / "numpy-2.0.0.dist-info"
    other.mkdir()
    (other / "direct_url.json").write_text(json.dumps({"url": "file:///x", "dir_info": {}}))
    assert checks.installed_from_git(tmp_path) == [f"protea-method\t{SHA_A}"]


def dist_info(site: Path, name: str, commit: str | None = None, url: str | None = "https://x/repo.git") -> None:
    """A distribution in SITE, installed from git at COMMIT, or from an index when COMMIT is None."""
    info = site / f"{name.replace('-', '_')}-1.0.dist-info"
    info.mkdir(parents=True)
    (info / "METADATA").write_text(f"Metadata-Version: 2.1\nName: {name}\nVersion: 1.0\n\n")
    if commit is not None:
        direct = {"vcs_info": {"vcs": "git", "commit_id": commit}} | ({"url": url} if url else {})
        (info / "direct_url.json").write_text(json.dumps(direct))


def test_left_the_lock_lists_what_git_installed_and_the_lock_names_nowhere(tmp_path):
    site = tmp_path / "site-packages"
    dist_info(site, "protea-runners", SHA_A, "https://x/protea-runners.git")
    dist_info(site, "protea-method", SHA_B)
    dist_info(site, "protea_contracts", SHA_A)
    dist_info(site, "protea-sources", SHA_B, url=None)
    dist_info(site, "esm")
    editable = site / "protea-0.1.0.dist-info"
    editable.mkdir()
    (editable / "direct_url.json").write_text(json.dumps({"url": "file:///tree", "dir_info": {"editable": True}}))
    (tmp_path / "poetry.lock").write_text(lock([
        {"name": "protea-method", "commit": SHA_A},
        {"name": "protea-contracts", "version": "1.8.0"},
        {"name": "numpy"},
    ]))
    lines = checks.left_the_lock(site, tmp_path / "poetry.lock")
    assert lines == [f"protea-runners\t{SHA_A}\thttps://x/protea-runners.git"], (
        "a sibling staying at another commit, a name the lock spells differently or names from an index, "
        "a record no rollback could reinstall, a package from an index and the project's own editable "
        "install all stay"
    )
    assert f"protea-sources\t{SHA_B}" in checks.installed_from_git(site), "installed still reads a record without a URL"


def test_left_the_lock_answers_on_the_command_line(tmp_path, capsys):
    site = tmp_path / "site-packages"
    dist_info(site, "protea-runners", SHA_A, "https://x/protea-runners.git")
    (tmp_path / "poetry.lock").write_text(lock([{"name": "numpy"}]))
    assert checks.main(["left-the-lock", str(site), str(tmp_path / "poetry.lock")]) == 0
    assert capsys.readouterr().out == f"protea-runners\t{SHA_A}\thttps://x/protea-runners.git\n"
    assert checks.main(["left-the-lock", str(tmp_path / "absent"), str(tmp_path / "poetry.lock")]) == 2
    assert capsys.readouterr().out.startswith("error\t")


ESM = "esm 3.2.1.post1 requires torchtext, which is not installed."
RUNNERS = "protea-runners 0.0.1 requires wandb, which is not installed."
METHOD = "protea-method 0.4.0 has requirement protea-contracts>=2, but you have protea-contracts 1.8.0."


def test_pip_check_separates_what_a_change_broke_from_what_was_broken_before():
    before = f"{ESM}\n{RUNNERS}\n"
    after = f"{METHOD}\n{ESM}\n"
    assert checks.compare_pip_checks(before, after) == [f"new\t{METHOD}", f"kept\t{ESM}", f"gone\t{RUNNERS}"]


def test_pip_check_with_nothing_broken_names_no_problem(tmp_path, capsys):
    assert checks.compare_pip_checks("No broken requirements found.\n", "No broken requirements found.\n") == []
    assert checks.compare_pip_checks("", f"{ESM}\n") == [f"new\t{ESM}"]
    (tmp_path / "before").write_text(f"{ESM}\n")
    (tmp_path / "after").write_text("No broken requirements found.\n")
    assert checks.main(["pip-check", str(tmp_path / "before"), str(tmp_path / "after")]) == 0
    assert capsys.readouterr().out == f"gone\t{ESM}\n"


# --------------------------------------------------------------------------
# migrations
# --------------------------------------------------------------------------

def migration(directory: Path, number: int, revision: str, down: str | None, upgrade: str, downgrade: str = "pass",
              preamble: str = "") -> None:
    down_literal = "None" if down is None else repr(down)
    source = (
        '"""A fixture migration. Update the identity; DELETE FROM is only prose here."""\n'
        "import sqlalchemy as sa\nfrom alembic import op\n\n"
        f"revision = {revision!r}\ndown_revision: str | None = {down_literal}\n\n"
        f"{textwrap.dedent(preamble)}\n\n"
        "def upgrade() -> None:\n" + textwrap.indent(textwrap.dedent(upgrade), "    ") + "\n\n"
        "def downgrade() -> None:\n" + textwrap.indent(textwrap.dedent(downgrade), "    ") + "\n"
    )
    (directory / f"{number:04d}_{revision}.py").write_text(source)


@pytest.fixture
def versions(tmp_path: Path) -> Path:
    directory = tmp_path / "versions"
    directory.mkdir()
    migration(directory, 1, "r1", None, 'op.create_table("job", sa.Column("id", sa.Integer))', 'op.drop_table("job")')
    return directory


def audit(versions: Path, current: str = "r1", sizes: dict[str, int] | None = None, changed: list[str] | None = None):
    lines = checks.audit_migrations(versions, [current] if current else [], sizes or {}, GIB, changed or [])
    return lines, [line for line in lines if line.startswith("stop")]


def test_a_small_schema_change_deploys_alone_and_can_be_undone(versions):
    migration(versions, 2, "r2", "r1",
              'op.add_column("query_set", sa.Column("photo", sa.Integer, sa.ForeignKey("cut_photo.id")))',
              'op.drop_column("query_set", "photo")')
    lines, stops = audit(versions, sizes={"query_set": 4096})
    assert "head\tr2" in lines
    assert "pending\tr2\t0002_r2.py" in lines
    assert "touch\tr2\tquery_set\t4096" in lines
    assert "touch\tr2\tcut_photo\t0" in lines
    assert "downgrade\tr2\tsafe\tundoes only what the upgrade added" in lines
    assert stops == []


def test_nothing_is_pending_when_the_database_is_at_head(versions):
    lines, stops = audit(versions, current="r1")
    assert [line for line in lines if line.startswith("pending")] == []
    assert stops == []


def test_a_data_statement_stops(versions):
    migration(versions, 2, "r2", "r1", 'op.execute("UPDATE job SET id = id + 1")')
    _, stops = audit(versions)
    assert stops == ["stop\tr2\tcarries a data statement (line 11: UPDATE)"]


def test_rows_written_through_the_connection_stop(versions):
    migration(versions, 2, "r2", "r1", """
        bind = op.get_bind()
        present = bind.execute(sa.text("SELECT 1 FROM job WHERE id = :id"), {"id": 1}).first()
        bind.execute(sa.text("DELETE FROM job WHERE id = :id"), {"id": 1})
    """)
    _, stops = audit(versions)
    assert any("DELETE" in stop for stop in stops)
    assert not any("SELECT" in stop for stop in stops), "a read through the connection is not a data statement"


def test_sql_built_at_run_time_cannot_be_read_and_stops(versions):
    migration(versions, 2, "r2", "r1", """
        for table in ("job",):
            op.execute(f"ALTER TABLE {table} ADD COLUMN x int")
    """)
    _, stops = audit(versions)
    assert len(stops) == 1 and stops[0].endswith(": op.execute runs SQL the audit cannot read")


def test_a_data_statement_in_a_helper_is_found(versions):
    migration(versions, 2, "r2", "r1", "_seed(op.get_bind())",
              preamble='''
              def _seed(bind):
                  bind.execute(sa.text("INSERT INTO job (id) VALUES (1)"))
              ''')
    _, stops = audit(versions)
    assert any("INSERT" in stop for stop in stops)


def test_a_table_over_the_limit_stops_even_behind_a_foreign_key(versions):
    migration(versions, 2, "r2", "r1",
              'op.create_table("new", sa.Column("p", sa.Integer, sa.ForeignKey("protein_go_annotation.id")))',
              'op.drop_table("new")')
    lines, stops = audit(versions, sizes={"protein_go_annotation": 52 * GIB})
    assert "touch\tr2\tprotein_go_annotation\t" + str(52 * GIB) in lines
    assert stops == ["stop\tr2\ttouches protein_go_annotation, 52.0 GiB, over the 1.0 GiB limit"]
    assert "downgrade\tr2\tsafe\tundoes only what the upgrade added" in lines


def test_leaving_the_transaction_stops(versions):
    migration(versions, 2, "r2", "r1", """
        with op.get_context().autocommit_block():
            op.create_index("ix", "job", ["id"], postgresql_concurrently=True)
    """)
    _, stops = audit(versions)
    assert any("autocommit_block" in stop for stop in stops)


def test_an_operation_the_audit_does_not_know_stops(versions):
    migration(versions, 2, "r2", "r1", 'op.run_something_new("job")')
    _, stops = audit(versions)
    assert stops == ["stop\tr2\tline 11: op.run_something_new is an operation the audit does not know"]


def test_an_edited_migration_the_database_holds_is_only_noted(versions):
    lines, stops = audit(versions, current="r1", changed=["alembic/versions/0001_r1.py"])
    assert any(line.startswith("info\tr1\t0001_r1.py changed although the database already holds it") for line in lines)
    assert stops == []


def test_a_downgrade_that_writes_rows_or_drops_what_it_did_not_add_is_unsafe(versions):
    migration(versions, 2, "r2", "r1", 'op.add_column("job", sa.Column("x", sa.Integer))',
              'op.execute("DELETE FROM job")')
    migration(versions, 3, "r3", "r2", 'op.add_column("job", sa.Column("y", sa.Integer))',
              'op.drop_column("job", "x")')
    lines, _ = audit(versions)
    assert any(line.startswith("downgrade\tr2\tunsafe\tthe downgrade writes rows") for line in lines)
    assert "downgrade\tr3\tunsafe\tthe downgrade drops column job.x, which the upgrade did not create" in lines


def test_a_downgrade_that_refuses_inside_its_transaction_is_still_safe(versions):
    migration(versions, 2, "r2", "r1", 'op.create_table("t", sa.Column("id", sa.Integer))', """
        rows = op.get_bind().execute(sa.text("select count(*) from t")).scalar_one()
        if rows:
            raise RuntimeError("t holds rows; delete them first")
        op.drop_table("t")
    """)
    lines, _ = audit(versions)
    assert "downgrade\tr2\tsafe\tundoes only what the upgrade added" in lines


def test_two_heads_cannot_be_upgraded(versions):
    migration(versions, 2, "r2", "r1", "pass")
    migration(versions, 3, "r3", "r1", "pass")
    with pytest.raises(checks.AuditError, match="2 heads"):
        audit(versions)


def test_a_database_on_a_revision_the_files_lack_is_refused(versions):
    with pytest.raises(checks.AuditError, match="the database is at zz, which this revision's migrations do not contain"):
        audit(versions, current="zz")


def test_pending_migrations_come_in_upgrade_order(versions):
    migration(versions, 3, "r3", "r2", "pass")
    migration(versions, 2, "r2", "r1", "pass")
    lines, _ = audit(versions)
    assert [line.split("\t")[1] for line in lines if line.startswith("pending")] == ["r2", "r3"]


# --------------------------------------------------------------------------
# GitHub
# --------------------------------------------------------------------------

def run(name: str, status: str = "completed", conclusion: str | None = "success", number: int = 1, app: int = 15368):
    return {"id": number, "name": name, "status": status, "conclusion": conclusion, "app": {"id": app}}


REQUIRED = [("lint", "15368"), ("test", "15368")]


def verdict(runs: list[dict], missing: str = "red") -> str:
    lines = checks.evaluate_check_runs(REQUIRED, [{"check_runs": runs}], missing)
    return lines[-1].split("\t")[1]


def test_required_checks_are_read_from_the_branch():
    branch = {"protection": {"required_status_checks": {"checks": [{"context": "lint", "app_id": 15368}]}}}
    assert checks.required_checks(branch) == ["required\tlint\t15368"]
    assert checks.required_checks({"protection": {}}) == []


def test_green_pending_and_red():
    assert verdict([run("lint"), run("test", conclusion="skipped", number=2)]) == "green"
    assert verdict([run("lint"), run("test", status="in_progress", conclusion=None, number=2)]) == "pending"
    assert verdict([run("lint"), run("test", conclusion="failure", number=2)]) == "red"


def test_the_newest_run_of_a_check_wins():
    assert verdict([run("lint"), run("test", conclusion="failure", number=2), run("test", number=3)]) == "green"


def test_a_run_from_another_app_does_not_count():
    assert verdict([run("lint"), run("test", app=999, number=2)]) == "red"
    assert verdict([run("lint")], missing="pending") == "pending"


def test_the_merged_pull_request_of_a_commit():
    pulls = [
        {"number": 7, "title": "unmerged", "base": {"ref": "develop"}, "merged_at": None, "head": {"sha": "x"}},
        {"number": 8, "title": "fix \u2014 the \u201cpanel\u201d", "base": {"ref": "develop"},
         "merged_at": "2026-11-30T00:00:00Z", "merge_commit_sha": SHA_A, "head": {"sha": SHA_B}},
    ]
    assert checks.merged_pull_request(pulls, SHA_A, "develop") == f'8\t{SHA_B}\tfix - the "panel"'
    assert checks.merged_pull_request(pulls, SHA_A, "main") is None


def test_pages_of_a_paginated_answer_are_all_read():
    text = json.dumps({"check_runs": [run("lint")]}) + "\n" + json.dumps({"check_runs": [run("test", number=2)]})
    assert checks.evaluate_check_runs(REQUIRED, checks.json_documents(text), "red")[-1] == "verdict\tgreen"


# --------------------------------------------------------------------------
# health and the declaration
# --------------------------------------------------------------------------

def test_health_names_every_revision_or_says_what_differs():
    good = {"status": "ok", "code_revision": SHA_A, "declared_revision": SHA_A, "revision_matches_declaration": True,
            "docs_revision": SHA_A, "docs_match_code": True}
    assert checks.health_problems(good, SHA_A, declared=True, docs=True) == []
    unknown = dict(good, revision_matches_declaration=None, docs_revision=None, docs_match_code=None)
    assert checks.health_problems(unknown, SHA_A, declared=True, docs=True) == [
        "revision_matches_declaration is None", "docs_revision is None", "docs_match_code is None",
    ]
    assert checks.health_problems(good, SHA_B, declared=False, docs=False) == [f"code_revision is {SHA_A}"]


DECLARATION = f"""# What the laptop's workers are RUNNING.
#
# ---------------------------------------------------------------------------
coordinator {SHA_A}
schema-applied {SHA_A}
"""


def test_the_declaration_moves_both_lines_and_takes_the_note_above_the_separator():
    moved = checks.move_declaration(DECLARATION, SHA_A, SHA_B, ["moved a -> b.", "Pull requests: #1."])
    assert moved.endswith(
        "#\n# moved a -> b.\n# Pull requests: #1.\n#\n"
        f"# ---------------------------------------------------------------------------\n"
        f"coordinator {SHA_B}\nschema-applied {SHA_B}\n"
    )
    assert moved.startswith("# What the laptop's workers are RUNNING.\n")
    assert moved.count("#\n#\n") == 0, "no doubled blank comment line"


def test_the_declaration_is_refused_when_it_disagrees_or_carries_an_override():
    with pytest.raises(checks.AuditError, match="names aaaaaaaaaaaa but the tree is at bbbbbbbbbbbb"):
        checks.move_declaration(DECLARATION, SHA_B, None, [])
    with pytest.raises(checks.AuditError, match="does not know: 'protea-method"):
        checks.move_declaration(DECLARATION + f"protea-method {SHA_B}\n", SHA_A, SHA_B, [])
    assert checks.move_declaration(DECLARATION, SHA_A, None, []) == DECLARATION


def test_a_declaration_without_schema_applied_gains_it():
    moved = checks.move_declaration(f"coordinator {SHA_A}\n", SHA_A, SHA_B, [])
    assert f"coordinator {SHA_B}\nschema-applied {SHA_B}\n" in moved


def test_json_rows_reads_rabbitmqctl_json(monkeypatch):
    monkeypatch.setattr(sys, "stdin", io.StringIO('[{"name":"protea.jobs","messages_unacknowledged":2}]'))
    out = io.StringIO()
    with redirect_stdout(out):
        assert checks.main(["json-rows", "name", "messages_unacknowledged"]) == 0
    assert out.getvalue() == "protea.jobs\t2\n"


def test_an_unreadable_input_exits_2_with_its_reason(tmp_path):
    (tmp_path / "bad.lock").write_text("not = [toml")
    out = io.StringIO()
    with redirect_stdout(out):
        assert checks.main(["lock-diff", str(tmp_path / "bad.lock"), str(tmp_path / "bad.lock")]) == 2
    assert out.getvalue().startswith("error\t")
