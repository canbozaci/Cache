#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Can Bozaci
#
# One-transaction induction for L1D/L2/memory coherence; see
# formal/coherence_formal.v. RTL_DIR points it at another RTL tree, which is
# how the negative controls in docs/GAP_ANALYSIS.md are run.
#
# Usage: run_formal.sh                          every command under both masters
#        run_formal.sh -chparam NAME VALUE ...  one case
# JOBS sets how many cases run at once. NO_L2=1 checks the cache with L2_ENABLE = 0;
# without arguments both configurations run.

set -euo pipefail
cd "$(dirname "$0")/.."

RTL_DIR="${RTL_DIR:-rtl}"
DEPTH="${DEPTH:-150}"
OUT="${OUT:-sim/build/formal}"
mkdir -p "$OUT"

if [[ $# -eq 0 ]]; then
  export RTL_DIR DEPTH OUT
  # read+fetch needs more cycles, and at most one maintenance command.
  # xargs returns non-zero if any case fails.
  for no_l2 in 0 1; do for cmd in 1 2 4 5; do for style in 0 1; do echo "$cmd $style $no_l2"; done; done; done |
    xargs -P"${JOBS:-2}" -L1 bash -c '
      n=; [[ $3 == 1 ]] && n=1; o=$OUT/cmd$1_style$2${n:+_no_l2}; mkdir -p "$o"; x=()
      [[ $1 == 5 ]] && { x=(-chparam ONE_MAINT 1 -chparam T_MAX 150); DEPTH=160; }
      if NO_L2=$n OUT=$o "$0" -chparam CMD "$1" -chparam STYLE "$2" "${x[@]}" > "$o/run.log" 2>&1
      then r=PASS; else r=FAIL; fi
      echo "$r cmd=$1 style=$2 ${n:+no L2 }($o/run.log)"; [[ $r == PASS ]]' ./scripts/run_formal.sh
  exit
fi

for o in bad reached; do
  [[ $o == reached ]] && vacuity=1 || vacuity=0
  yosys -q -l "$OUT/yosys_$o.log" -p "
    read_verilog -sv ${NO_L2:+-DNO_L2} $RTL_DIR/*.sv formal/coherence_formal.v
    hierarchy -check -top coherence_formal -chparam VACUITY $vacuity $*
    proc; opt_clean; memory_collect; memory_map; flatten; check -assert
    opt -full; async2sync; techmap; opt -fast; dffunmap; opt_clean
    abc -g AND -fast; opt_clean; stat
    write_rtlil $OUT/$o.il
    write_aiger -zinit -map $OUT/$o.map $OUT/$o.aig"
done

run_abc() { yosys-abc -c "read_aiger $OUT/$1.aig; &get; &put; print_stats; bmc3 -v -F $DEPTH -T ${TIMEOUT:-3000}; write_cex -a $OUT/$1.aiw" | tee "$OUT/$1.log"; }

# The property must be reachable-but-unviolated: a run whose assumptions
# contradict each other would pass vacuously.
run_abc reached
grep -q "was asserted in frame" "$OUT/reached.log" || { echo "FORMAL FAIL: vacuous"; exit 1; }
run_abc bad
grep -q "No output asserted in $DEPTH frames" "$OUT/bad.log" || { echo "FORMAL FAIL"; exit 1; }
echo "FORMAL PASS: coherence invariant holds for every single command, $DEPTH frames"
