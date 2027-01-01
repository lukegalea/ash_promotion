# The RTL in simulation — the W6a engine and the W6b DE10 top.
#
#   make lint     Verilator lint + an Icarus -g2012 parse (portability)
#   make check    lint + the cocotb testbench (golden-replay and device
#                 register scenarios both run, plus the W6b DE10 top)
#   make mister   the W6b DE10 top alone: the same golden replay and
#                 device-register scenarios through its AXI-Lite interface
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
MISTER_SOURCES := $(CURDIR)/table_engine.sv \
                  $(CURDIR)/mister/mister_axi_adapter.sv \
                  $(CURDIR)/mister/mister_table_engine_top.sv

.PHONY: lint check replay formal mister clean

lint:
	mkdir -p sim_build
	verilator --lint-only --top-module table_engine table_engine.sv
	iverilog -g2012 -o sim_build/table_engine.iv table_engine.sv
	verilator --lint-only --top-module mister_table_engine_top $(MISTER_SOURCES)
	iverilog -g2012 -o sim_build/mister_top.iv \
	  table_engine.sv mister/mister_axi_adapter.sv mister/mister_table_engine_top.sv

# cocotb 1.9.2's Icarus flow writes results.xml but exits 0 even when tests
# fail — nothing in its makefiles checks the statuses. The gate below is
# what makes a failing run fail this make (and the CI job): every sim
# target ends with it, so a red test can never read as a green step again.
check_results = python3 -c "import xml.etree.ElementTree as ET; root = ET.parse('results.xml').getroot(); tests = list(root.iter('testcase')); failed = [t for t in tests if t.find('failure') is not None or t.find('error') is not None]; print('cocotb gate:', len(tests), 'tests,', len(failed), 'failed'); raise SystemExit(1 if (failed or not tests) else 0)"

check: lint
	@test -n "$(COCOTB_MK)" || { echo "cocotb not found (pip install cocotb)"; exit 1; }
	$(MAKE) sim PYTHONPATH=$(CURDIR)/tb
	@$(check_results)
	$(MAKE) mister
	@$(check_results)

replay:
	@test -n "$(COCOTB_MK)" || { echo "cocotb not found (pip install cocotb)"; exit 1; }
	$(MAKE) sim PYTHONPATH=$(CURDIR)/tb TESTCASE=test_golden_replay
	@$(check_results)

mister:
	@test -n "$(COCOTB_MK)" || { echo "cocotb not found (pip install cocotb)"; exit 1; }
	$(MAKE) sim PYTHONPATH=$(CURDIR)/tb TOPLEVEL=mister_table_engine_top \
	  MODULE=tb_mister_top SIM_BUILD=sim_build_mister \
	  VERILOG_SOURCES="$(MISTER_SOURCES)"
	@$(check_results)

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
