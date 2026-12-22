#!/bin/sh
# One script in a throwaway engine container, with this checkout's code mounted read-only.
# Never touches the live operator-server container. Prints the card memory the run took.
# usage: run.sh <main|branch> <cap_gb> <script.py> [args...]
#   OPV_CPUS (default 6,14: two threads, as the live server has), OPV_ENV (extra docker -e flags),
#   OPV_CACHE (compile cache folder name; default cache-<src>), OPV_AUDIO (recordings folder; default <root>/audio)
src=$1; shift; cap=$1; shift; script=$1; shift
free=$(nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits | head -1)
need=$(( (cap + 2) * 1024 ))
if [ "$free" -lt "$need" ]; then echo "refusing: free VRAM ${free} MiB < ${need} MiB"; exit 3; fi
root=${OPV_ROOT:-/var/tmp/op-server-verify}
audio=${OPV_AUDIO:-$root/audio}  # the real recordings (WAV), readable by their owner only
cache=$root/${OPV_CACHE:-cache-$src}
mkdir -p $cache $root/private $root/out
chmod 700 $root/private $root/out  # the recordings' text and results: their owner only
name=opverify-$src-$(basename "$script" .py)-$$
base=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits | head -1)
log=$root/out/vram-$name.log
( while true; do nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits | head -1; sleep 1; done ) > $log 2>/dev/null &
sampler=$!
docker run --rm --name "$name" --gpus all --cpuset-cpus ${OPV_CPUS:-6,14} -e HF_HUB_OFFLINE=1 -e TRITON_CACHE_DIR=/cache/triton \
  -e OPERATOR_SERVER_COMPILE_CACHE=/cache/inductor -e OP_CAP_GB="$cap" -e OPV_SRC="$src" \
  -e OPERATOR_SERVER_DECISION_MODELS=${OPV_DECIDERS:-gemma4-e2b} -e PYTHONUNBUFFERED=1 -e PYTHONPATH=/repo/server/engine:/probe -e PYTHONDONTWRITEBYTECODE=1 ${OPV_ENV} \
  -v operator-server-models:/models:ro -v $root/$src/repo:/repo:ro -v $root/probe:/probe:ro -v $cache:/cache \
  -v $root/private:/private -v $root/out:/out -v $audio:/audio:ro \
  -w /repo/server/engine --entrypoint python operator-server:local "/probe/$script" "$@"
status=$?
kill $sampler 2>/dev/null
# The last samples fall after the container's end: the run's own end is the last one well above the baseline.
awk -v b="$base" 'BEGIN{max=0; last=0} {v=$1-b; if(v>max)max=v; if(v>300)last=v} END{printf "[card] this run took at most %d MiB, %d MiB at its end (the card had %d MiB in use before it)\n", max, last, b}' $log
rm -f $log
exit $status
