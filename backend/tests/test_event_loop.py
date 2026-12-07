"""Nothing that waits for the database may run on the event loop.

One blocked transaction there stops every request and live session of the
process. Database work in a coroutine goes through off_event_loop; this reads
the server's source and fails on any that does not.
"""
import ast
from pathlib import Path

BACKEND = Path(__file__).resolve().parents[1]
SOURCES = ["main.py", "provider_admin.py", "realtime.py", "dictation.py"]


def own_nodes(function):
    """The nodes that run when the function runs, not those of functions defined inside it."""
    pending = list(ast.iter_child_nodes(function))
    while pending:
        node = pending.pop()
        yield node
        if not isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda)):
            pending.extend(ast.iter_child_nodes(node))


def called_names(function):
    return {node.func.id for node in own_nodes(function) if isinstance(node, ast.Call) and isinstance(node.func, ast.Name)}


def database_functions(functions):
    """Plain functions that open a transaction or take a connection, directly or through another."""
    blocking = {"db", "execute"} | {
        name for name, node in functions.items()
        if not isinstance(node, ast.AsyncFunctionDef) and any(arg.arg == "conn" for arg in node.args.args)
    }
    while True:
        more = {name for name, node in functions.items()
                if not isinstance(node, ast.AsyncFunctionDef) and name not in blocking and called_names(node) & blocking}
        if not more:
            return blocking
        blocking |= more


def test_coroutines_do_not_run_database_work_themselves():
    offenders = []
    for source in SOURCES:
        tree = ast.parse((BACKEND / source).read_text())
        functions = {node.name: node for node in ast.walk(tree) if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))}
        blocking = database_functions(functions)
        for node in ast.walk(tree):
            if not isinstance(node, ast.AsyncFunctionDef):
                continue
            local = {inner.name for inner in own_nodes(node) if isinstance(inner, ast.FunctionDef)
                     and called_names(inner) & blocking}
            for call in own_nodes(node):
                if node.name == "lifespan":
                    continue
                if isinstance(call, ast.Call) and isinstance(call.func, ast.Name) and call.func.id in blocking | local:
                    offenders.append(f"{source}:{call.lineno} {node.name} calls {call.func.id}()")
    assert offenders == []
