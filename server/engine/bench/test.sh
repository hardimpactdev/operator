#!/bin/sh
# One test file in a throwaway engine container. usage: test.sh <main|branch> <cpu|gpu> <file.py> [args]
#   OPV_ROOT (the folder sync.sh copied to), OPV_AUDIO (recordings; default <root>/audio), OPV_CPUS, OPV_ENV (extra docker -e flags)
src=$1; shift; dev=$1; shift; file=$1; shift
root=${OPV_ROOT:-/var/tmp/op-server-verify}
audio=${OPV_AUDIO:-$root/audio}
gpu=""
if [ "$dev" = gpu ]; then
  free=$(nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits | head -1)
  if [ "$free" -lt 9000 ]; then echo "refusing: free VRAM ${free} MiB"; exit 3; fi
  gpu="--gpus all"
fi
exec docker run --rm --name "opverify-test-$src-$(basename "$file" .py)-$$" $gpu --cpuset-cpus ${OPV_CPUS:-6,14} -e HF_HUB_OFFLINE=1 -e TRITON_CACHE_DIR=/tmp/triton \
  -e PYTHONUNBUFFERED=1 -e PYTHONPATH=/repo/server/engine -e PYTHONDONTWRITEBYTECODE=1 -e OPERATOR_TEST_AUDIO=/audio ${OPV_ENV} \
  -v operator-server-models:/models:ro -v $root/$src/repo:/repo:ro -v $audio:/audio:ro \
  -w /repo/server/engine --entrypoint python operator-server:local "$file" "$@"
