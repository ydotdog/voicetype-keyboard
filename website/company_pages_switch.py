"""Puts newly built pages live and takes them back out if they do not check out.

deploy_company_pages.py sends this file's text to the server as part of the
script it runs there, so it uses nothing beyond the standard library and takes
everything it touches as an argument. tests/test_company_pages_deploy.py runs
it against a temporary directory.
"""
import shutil


def switch(target, staging, held, config, previous, candidate, reload, verify):
    """Replaces `target` with `staging`, applies `candidate`, and verifies.

    `held` is where the pages being replaced wait; it must be on the same disk
    as `target` so that each move is a single rename. If anything fails, from the
    first move to the last check, the old pages and the old configuration are
    both put back before the error is raised again.
    """
    moved = placed = False
    try:
        if target.exists():
            target.rename(held)
            moved = True
        staging.rename(target)
        placed = True
        config.write_text(candidate)
        reload()
        return verify()
    except BaseException:
        try:
            if placed:
                shutil.rmtree(target)
            if moved:
                held.rename(target)
        finally:
            config.write_text(previous)
            reload()
        raise
