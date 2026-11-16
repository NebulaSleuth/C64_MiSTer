#!/bin/sh
# GHDL simulation of the VIC-X SDRAM controller (rtl/sdram_vicx.vhd).
# Usage, from MSYS2 UCRT64:  sh sim/run_sim.sh [cycles]
set -e
cd "$(dirname "$0")"
mkdir -p build
cd build
CYCLES=${1:-12000}
OPTS="--std=08 -frelaxed"
ghdl -a $OPTS ../../rtl/sdram_vicx.vhd ../sdram_model.vhd ../tb_sdram_vicx.vhd
ghdl -e $OPTS tb_sdram_vicx
fail=0
for d in 0 3 6 9; do
	ghdl -r $OPTS tb_sdram_vicx -gTDLY_NS=$d -gCYCLES=$CYCLES --assert-level=failure \
		> run_$d.log 2>&1 || true
	grep -E "PASS|FAIL|error" run_$d.log | head -8
	grep -q "PASS tb_sdram_vicx" run_$d.log || fail=1
done
exit $fail
