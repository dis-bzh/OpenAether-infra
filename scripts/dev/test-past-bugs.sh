#!/usr/bin/env bash
# This checkout against the rules drawn from past bugs, over every configuration they depend on (past-bugs.py --list).
exec "$(dirname "${BASH_SOURCE[0]}")/past-bugs.py" "$@"
