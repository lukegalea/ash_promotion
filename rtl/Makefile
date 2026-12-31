# W6a — the RTL in simulation.
#
#   make lint     Verilator lint + an Icarus -g2012 parse (portability)
#   make check    lint + the cocotb testbench (golden-replay and device
#                 register scenarios both run)
#   make replay   the golden-vector replay over wire_golden.jsonl alone
#   make formal   bounded SymbiYosys proofs; degrades to a notice when sby
#                 is not installed (the sby file still ships) — never a
#                 failure, never an unconstrained claim
#
# CI pins cocotb==1.9.2 and uses the distro verilator/iverilog.

COCOTB_DIR := $(shell cocotb-config --makefiles 2>/dev/null)
COCOTB_MK := $(if $(COCOTB_DIR),$(COCOTB_DIR)/Makefile.sim,)
TOPLEVEL := table_engine
MODULE := tb_table_engine
VERILOG_SOURCES := $(CURDIR)/table_engine.sv
VERILATOR_FLAGS += -Wno-fatal

.PHONY: lint check replay formal clean

lint:
	mkdir -p sim_build
	verilator --lint-only --top-module table_engine table_engine.sv
	iverilog -g2012 -o sim_build/table_engine.iv table_engine.sv

check: lint
	@test -n "$(COCOTB_MK)" || { echo "cocotb not found (pip install cocotb)"; exit 1; }
	$(MAKE) sim PYTHONPATH=$(CURDIR)/tb

replay:
	@test -n "$(COCOTB_MK)" || { echo "cocotb not found (pip install cocotb)"; exit 1; }
	$(MAKE) sim PYTHONPATH=$(CURDIR)/tb TESTCASE=test_golden_replay

formal:
	@if command -v sby >/dev/null 2>&1; then \
	  echo "== bounded formal (sby, mode bmc)"; \
	  cd formal && sby -f table_engine.sby; \
	else \
	  echo "formal: sby unavailable — bounded proofs run in the local toolchain"; \
	fi
clean::
ifneq ($(COCOTB_MK),)
include $(COCOTB_MK)
endif
