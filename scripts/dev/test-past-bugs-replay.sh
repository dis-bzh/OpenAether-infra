#!/usr/bin/env bash
# Each rule of past-bugs.py on the version that had its bug: it must turn red there, for that bug, or it guards nothing.
# Apart from test-past-bugs.sh so that CI runs the two on different runners.
exec "$(dirname "${BASH_SOURCE[0]}")/past-bugs.py" --replay "$@"
