"""Run hooks/secret-shape-guard.py's main() once per case, in one Python process.

Usage: secret-shape-guard-batch.py <guard script> <blocked|allowed>
Stdin: one JSON hook payload per line.
Stdout: one line per payload, in order: "ok", or "bad <what happened>".

tests/secret_shape_guard.bats used to spawn the guard once per command, about
200 interpreter starts for the table tests. Each case here still goes through
the guard's own main(): payload on stdin, exit status returned, message on
stderr. "blocked" means status 2 with a message that names the guard;
"allowed" means status 0 with nothing on stderr.
"""

import contextlib
import importlib.util
import io
import json
import sys

guard_path, expect = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("secret_shape_guard", guard_path)
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)

for line in sys.stdin:
    stderr = io.StringIO()
    sys.stdin = io.StringIO(line)
    with contextlib.redirect_stderr(stderr):
        status = guard.main()
    message = stderr.getvalue()
    if expect == "blocked":
        good = status == 2 and "secret-shape-guard" in message
    else:
        good = status == 0 and message == ""
    print("ok" if good else f"bad status={status} stderr={message.strip()!r}")
