import re
from pathlib import Path

ROOT = Path(__file__).parents[1]


def test_install_runbook_covers_the_agent_contract_and_raw_url():
    runbook = (ROOT / "install.md").read_text(encoding="utf-8")
    for heading in (
        "## Requirements",
        "## Supported versions",
        "## Agent quick path",
        "## Manual path",
        "## Verify",
        "## Upgrade",
        "## Uninstall",
        "## Troubleshooting",
    ):
        assert heading in runbook
    for verb in ("install", "status", "verify", "uninstall", "upgrade"):
        assert f"dcc-mcp-sketchup {verb}" in runbook
    for flag in ("--json", "--yes", "--dry-run", "--dcc-path", "--python"):
        assert flag in runbook
    assert "Windows" in runbook
    assert "macOS" in runbook
    assert "Linux" in runbook
    assert "server_path.txt" in runbook
    assert "sketchup-bootstrap-errors.jsonl" in runbook

    raw_url = "https://raw.githubusercontent.com/dcc-mcp/dcc-mcp-sketchup/main/install.md"
    assert raw_url in (ROOT / "pyproject.toml").read_text(encoding="utf-8")
    assert "[Install and lifecycle runbook](install.md)" in (ROOT / "README.md").read_text(
        encoding="utf-8"
    )


def test_ci_runs_the_built_wheel_install_lifecycle_round_trip():
    workflow = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
    assert "Install lifecycle round trip" in workflow
    assert "dcc-mcp-sketchup install" in workflow
    assert "dcc-mcp-sketchup status" in workflow
    assert "dcc-mcp-sketchup uninstall" in workflow


def _heading_slug(heading: str) -> str:
    """GitHub's anchor algorithm: lowercase, strip punctuation, spaces to dashes."""
    slug = heading.strip().lower()
    slug = re.sub(r"[^\w\s\-]", "", slug, flags=re.UNICODE)
    return re.sub(r"\s+", "-", slug)


def test_readme_passes_the_docs_contract():
    """Mechanical subset of docs_lint.py: fences, relative links, anchors, emoji headings."""
    readme = (ROOT / "README.md").read_text(encoding="utf-8")

    # Code fences must be balanced and use a consistent marker per block.
    assert readme.count("\n```") % 2 == 0, "unbalanced code fences"

    links = re.findall(r"\[[^\]]*\]\(([^)]+)\)", readme)
    headings = re.findall(r"^#{1,6}\s+(.+)$", readme, flags=re.MULTILINE)
    slugs = {_heading_slug(heading) for heading in headings}

    for target in links:
        path = target.split("#", 1)[0]
        if not path or re.match(r"^[A-Za-z][A-Za-z0-9+.\-]*:", path) or path.startswith("#"):
            continue
        assert (ROOT / path).exists(), "broken relative link: %s" % path

    for target in links:
        if not target.startswith("#"):
            continue
        anchor = target[1:].split("#", 1)[0]
        assert anchor in slugs, "broken anchor: #%s" % anchor

    # No emoji/pictographs in headings.
    pictograph = re.compile(
        "[\U0001f300-\U0001f5ff\U0001f600-\U0001f64f\U0001f680-\U0001f6ff\U0001fa00-\U0001faff]"
    )
    for heading in headings:
        assert not pictograph.search(heading), "emoji in heading: %s" % heading


def test_readme_makes_the_cli_the_primary_install_path():
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    install_block = readme.split("## Install", 1)[1].split("\n## ", 1)[0]

    assert "dccmcp" in install_block
    assert "dccmcp install --dcc-type sketchup" in install_block
    # The first executable command in the install section must be the CLI path,
    # and a manual `pip install` must not be the recommended entry point.
    first_command = next(
        line.strip()
        for line in install_block.splitlines()
        if line.strip().startswith(("dccmcp ", "python -m pip ", "pip "))
    )
    assert first_command.startswith("dccmcp "), first_command
    assert "host-side supplement" in install_block.lower() or "fallback" in install_block.lower()


def test_declared_core_floor_meets_the_org_baseline():
    floor = "0.22.2"
    for path in (ROOT / "README.md", ROOT / "install.md", ROOT / "pyproject.toml"):
        assert f"dcc-mcp-core>={floor},<1.0.0" in path.read_text(encoding="utf-8")

    for skill_path in sorted((ROOT / "src" / "dcc_mcp_sketchup" / "skills").glob("*/SKILL.md")):
        assert f"dcc-mcp-core {floor}+" in skill_path.read_text(encoding="utf-8")
