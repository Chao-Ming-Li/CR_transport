#!/bin/bash
# HTCondor wrapper: report the GPU, then run the transferred program.
# Usage (from a submit file): arguments = <program> [args...]
set -u
echo "host: $(hostname)  date: $(date -Is)"
nvidia-smi --query-gpu=name,compute_cap,driver_version,memory.total --format=csv || true
program="$1"; shift
chmod +x "./$program"
"./$program" "$@"
status=$?
echo "exit status: $status"
exit $status
