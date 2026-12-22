#!/usr/bin/env bash
# Counts 1-, 2- and 3-grams of train.tok (disk-based sort, bounded memory).   count.sh <dir>
set -euo pipefail
cd "$1"
export LC_ALL=C
S="sort -S 6G --parallel=6 -T ."
awk '{for(i=1;i<=NF;i++) print $i}' train.tok | $S | uniq -c | awk '$1>=3' > uni.counts &
awk '{for(i=1;i<NF;i++) print $i" "$(i+1)}' train.tok | $S | uniq -c | awk '$1>=3' > bi.counts &
awk '{for(i=1;i<NF-1;i++) print $i" "$(i+1)" "$(i+2)}' train.tok | $S | uniq -c | awk '$1>=3' > tri.counts &
wait
wc -l uni.counts bi.counts tri.counts
