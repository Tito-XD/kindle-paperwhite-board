#!/bin/sh
set -eu
exec python3 -B "$(dirname "$0")/kpw2_cli.py" push "$@"
