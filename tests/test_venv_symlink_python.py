"""Regression coverage for venv interpreter paths used by the installer."""

import os
import sys
from pathlib import Path

import pytest

from dcc_mcp_sketchup import install
from dcc_mcp_sketchup.install import _venv_safe_python_path


def _python_name() -> str:
    return "python.exe" if os.name == "nt" else "python"


def _venv_bin(root: Path, name: str) -> Path:
    return root / name / ("Scripts" if os.name == "nt" else "bin")


def _directory_symlink(link: Path, target: Path) -> None:
    try:
        os.symlink(target, link, target_is_directory=True)
    except (OSError, NotImplementedError) as exc:
        pytest.skip(f"symlinks are unavailable: {exc}")


def test_venv_python_symlink_is_not_followed(tmp_path):
    venv_bin = _venv_bin(tmp_path, "venv")
    venv_bin.mkdir(parents=True)
    link = venv_bin / _python_name()
    try:
        os.symlink(sys.executable, link)
    except (OSError, NotImplementedError) as exc:
        pytest.skip(f"symlinks are unavailable: {exc}")

    result = _venv_safe_python_path(link)

    assert result == link
    assert result != Path(link).resolve()


def test_symlinked_venv_parent_is_resolved_but_interpreter_link_is_kept(tmp_path):
    """Resolve the parent symlink but keep the final venv interpreter link."""
    real_bin = _venv_bin(tmp_path, "venv")
    real_bin.mkdir(parents=True)
    base = tmp_path / "base-python"
    base.write_bytes(b"")
    interpreter = real_bin / _python_name()
    try:
        os.symlink(base, interpreter)
    except (OSError, NotImplementedError) as exc:
        pytest.skip(f"symlinks are unavailable: {exc}")
    link = tmp_path / "venv-link"
    _directory_symlink(link, real_bin)

    result = _venv_safe_python_path(link / _python_name())

    assert result == interpreter  # parent symlink resolved to the real venv
    assert result != base  # the interpreter's own symlink was not followed
    assert result != link / _python_name()  # not the symlinked path either


def test_dotdot_under_symlinked_parent_uses_filesystem_symantics(tmp_path):
    """`..` on POSIX must follow the symlinked parent, not collapse lexically."""
    real_bin = _venv_bin(tmp_path, "venv")
    real_bin.mkdir(parents=True)
    nested = real_bin / "nested"
    nested.mkdir()
    interpreter = real_bin / _python_name()
    interpreter.write_bytes(b"")
    # Symlink `link` -> <venv>/bin/nested. Filesystem-wise, `link/..` is
    # <venv>/bin, so `link/../python` selects this venv's interpreter.
    link = tmp_path / "venv-link"
    _directory_symlink(link, nested)
    # Decoy at the location a purely lexical `..` collapse would reach.
    decoy = tmp_path / _python_name()
    decoy.write_bytes(b"")

    candidate = link / ".." / _python_name()

    # POSIX resolves `..` after following the symlink; some platforms collapse
    # `..` lexically instead, in which case this case does not apply.
    if (link / "..").resolve() != real_bin:
        pytest.skip("this platform collapses '..' before symlink resolution")

    result = _venv_safe_python_path(candidate)

    assert result == interpreter
    assert result != decoy


def test_plan_selects_python_environment_via_flag_with_symlinked_parent(tmp_path, monkeypatch):
    """`--python` through a symlinked venv selects that venv's interpreter."""
    real_bin = _venv_bin(tmp_path, "venv")
    real_bin.mkdir(parents=True)
    interpreter = real_bin / _python_name()
    interpreter.write_bytes(b"")
    link = tmp_path / "venv-link"
    _directory_symlink(link, real_bin)
    # A second venv whose interpreter must not be selected by mistake.
    other_bin = _venv_bin(tmp_path, "other")
    other_bin.mkdir(parents=True)
    decoy = other_bin / _python_name()
    decoy.write_bytes(b"")

    plugins_dir = tmp_path / "Plugins"
    selected = []

    def fake_environment(python):
        selected.append(Path(python))
        return {
            "core_version": install.MIN_CORE_VERSION,
            "adapter_version": install.__version__,
            "distribution_identity": "test",
            "python": str(python),
        }

    monkeypatch.setattr(
        install, "_resolve_host_and_plugins", lambda *_a, **_kw: (plugins_dir, None)
    )
    monkeypatch.setattr(install, "_target_environment", fake_environment)
    monkeypatch.setattr(install, "_target_server_executable", lambda env: tmp_path / "server")
    monkeypatch.setattr(install, "_sidecar_manifest", lambda path: {})
    monkeypatch.setattr(install, "_source_digest", lambda: "digest")
    monkeypatch.setattr(install, "_installation_state", lambda *args, **kwargs: "fresh")

    report, code, as_json = install.run(
        [
            "install",
            "--plugins-dir",
            str(plugins_dir),
            "--python",
            str(link / _python_name()),
            "--dry-run",
            "--json",
        ]
    )

    assert code == install.EXIT_OK
    assert as_json is True
    assert report["python"] == str(interpreter)
    assert report["python"] != str(decoy)
    assert selected == [interpreter]
