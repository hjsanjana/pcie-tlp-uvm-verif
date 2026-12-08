# -----------------------------------------------------------------------------
# PCIe transaction-layer endpoint + UVM verification
#
#   make sim                         build the testbench (Verilator 5.x + UVM)
#   make run TEST=pcie_ordering_test SEED=3
#   make regress                     every test x SEEDS seeds, merged coverage
#   make bugs                        mutation testing (injected RTL bugs)
#   make lint
# -----------------------------------------------------------------------------
SHELL     := /bin/bash
SRC       ?= $(PWD)
ROOT      := $(SRC)
BUILD     ?= build
VERILATOR ?= verilator
JOBS      ?= 2
UVM_HOME  ?= $(ROOT)/third_party/uvm
TEST      ?= pcie_random_test
SEED      ?= 1
SEEDS     ?= 3

RTL_SRCS = $(SRC)/rtl/pcie_pkg.sv $(SRC)/rtl/pcie_tl_ep.sv
DV_SRCS  = $(SRC)/dv/tb/pcie_if.sv $(SRC)/dv/tb/tb_top.sv
SIM      = $(BUILD)/obj/Vtb_top

VFLAGS := --binary --timing -j $(JOBS) --top-module tb_top -Mdir $(BUILD)/obj \
          --assert --coverage-user -O2 --timescale 1ns/1ps \
          -Wno-fatal -Wno-lint -Wno-style -Wno-SYMRSVDWORD -Wno-CONSTRAINTIGN \
          +define+UVM_NO_DPI +define+UVM_REPORT_DISABLE_FILE_LINE \
          +incdir+$(UVM_HOME)/src +incdir+$(SRC)/dv/env +incdir+$(SRC)/dv/tests

.PHONY: all sim run regress lint bugs uvm clean
all: sim

uvm:
	@./scripts/fetch_uvm.sh $(UVM_HOME)

sim: $(SIM)

$(SIM): $(RTL_SRCS) $(DV_SRCS) $(wildcard $(SRC)/dv/env/*.svh $(SRC)/dv/tests/*.svh) | uvm
	@mkdir -p $(BUILD)
	$(VERILATOR) $(VFLAGS) $(UVM_HOME)/src/uvm_pkg.sv $(RTL_SRCS) $(DV_SRCS) -o Vtb_top \
	  > $(BUILD)/build.log 2>&1 || (grep -m 30 -E "%Error|error:" $(BUILD)/build.log; exit 1)
	@echo "built $(SIM)"

run: sim
	@mkdir -p $(BUILD)/runs
	$(SIM) +UVM_TESTNAME=$(TEST) +verilator+seed+$(SEED) \
	  +verilator+coverage+file+$(BUILD)/runs/$(TEST)_$(SEED).dat | tee $(BUILD)/runs/$(TEST)_$(SEED).log
	@grep -q "TEST PASSED" $(BUILD)/runs/$(TEST)_$(SEED).log

regress: sim
	@JOBS=$(JOBS) ./scripts/regress.sh $(SIM) $(BUILD)/regress $(SEEDS)

lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
	  -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-SYNCASYNCNET --top-module pcie_tl_ep $(RTL_SRCS)

bugs:
	python3 scripts/mutation_test.py

clean:
	rm -rf $(BUILD)
