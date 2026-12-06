"""The page switch on the web server, run against a temporary directory."""
import importlib.util
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


def load(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / "website" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


switch = load("company_pages_switch").switch


def site(tmp_path, old="old page"):
    target, staging = tmp_path / "voicetype", tmp_path / ".voicetype-new"
    if old is not None:
        target.mkdir()
        (target / "index.html").write_text(old)
    staging.mkdir()
    (staging / "index.html").write_text("new page")
    config = tmp_path / "Caddyfile"
    config.write_text("old config")
    return target, staging, tmp_path / ".voicetype-before", config


def test_pages_that_fail_verification_are_taken_back_out_with_the_configuration(tmp_path):
    target, staging, held, config = site(tmp_path)
    reloaded = []

    def verify():
        # The new pages and configuration are live while they are checked.
        assert (target / "index.html").read_text() == "new page"
        assert config.read_text() == "new config"
        raise AssertionError("page did not match")

    with pytest.raises(AssertionError, match="page did not match"):
        switch(target, staging, held, config, "old config", "new config",
               lambda: reloaded.append(config.read_text()), verify)

    assert (target / "index.html").read_text() == "old page"
    assert config.read_text() == "old config"
    assert reloaded == ["new config", "old config"]
    assert not held.exists() and not staging.exists()


def test_a_failed_reload_restores_the_old_pages(tmp_path):
    target, staging, held, config = site(tmp_path)
    calls = []

    def reload():
        calls.append(config.read_text())
        if len(calls) == 1:
            raise RuntimeError("reload failed")

    with pytest.raises(RuntimeError, match="reload failed"):
        switch(target, staging, held, config, "old config", "new config", reload, lambda: None)

    assert (target / "index.html").read_text() == "old page"
    assert config.read_text() == "old config"
    assert calls == ["new config", "old config"]


def test_the_old_pages_come_back_when_the_new_ones_cannot_be_moved_in(tmp_path):
    target, staging, held, config = site(tmp_path)
    (staging / "index.html").unlink()
    staging.rmdir()

    with pytest.raises(FileNotFoundError):
        switch(target, staging, held, config, "old config", "new config", lambda: None, lambda: None)

    assert (target / "index.html").read_text() == "old page"
    assert config.read_text() == "old config"


def test_a_first_publication_that_fails_leaves_no_pages(tmp_path):
    target, staging, held, config = site(tmp_path, old=None)

    def verify():
        raise AssertionError("page did not match")

    with pytest.raises(AssertionError):
        switch(target, staging, held, config, "old config", "new config", lambda: None, verify)

    assert not target.exists()
    assert config.read_text() == "old config"


def test_pages_that_pass_stay_and_the_old_ones_wait_for_the_backup(tmp_path):
    target, staging, held, config = site(tmp_path)

    assert switch(target, staging, held, config, "old config", "new config", lambda: None, lambda: "ok") == "ok"

    assert (target / "index.html").read_text() == "new page"
    assert (held / "index.html").read_text() == "old page"
    assert config.read_text() == "new config"


def test_the_script_sent_to_the_server_is_valid_and_uses_the_switch():
    deploy = load("deploy_company_pages")
    source = deploy.remote_source("")
    compile(source, "remote", "exec")
    assert "def switch(" in source
    assert "pages,redirects=switch(target,staging,held,config,previous,candidate,reload,verify)" in source
