#!/bin/sh
# Aider's test command: the project's own visible tests in headless Godot (the same as run_tests).
timeout 60 godot --headless --import >/dev/null 2>&1
out=$(timeout 40 godot --headless --script res://tests/test.gd 2>&1)
code=$?
echo "$out" | grep -v '^Godot Engine'
exit $code
