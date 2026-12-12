# =============================================================================
# sim/Makefile -- Verilator (>= 5.0, --timing) simulation + coverage flow
#
#   make            lint + both testbenches + merged coverage report
#   make lint       verilator --lint-only -Wall on the RTL
#   make slave      build & run tb/axi4_lite_slave_tb.sv
#   make dma        build & run tb/axi4_master_dma_tb.sv (system-level)
#   make cov        merge coverage, annotate RTL, write logs/coverage_summary.txt
#   make wave       short DMA showcase run -> logs/wave_dma.vcd + SVG waveforms in docs/img
#   make clean
#
#   SEED=<n>        random seed (default 1); logs record the seed used
#
# On Windows run it inside WSL:
#   wsl make -C /mnt/h/axi4-lite-slave-dma/sim
# =============================================================================
VERILATOR          ?= verilator
VERILATOR_COVERAGE ?= verilator_coverage
SEED               ?= 1

RTL_DIR := ../rtl
TB_DIR  := ../tb
LOG_DIR := logs

RTL_SLAVE := $(RTL_DIR)/axi4_lite_slave.sv
RTL_DMA   := $(RTL_DIR)/axi4_master_dma.sv
RTL_TOP   := $(RTL_DIR)/axi_dma_top.sv
RTL_ALL   := $(RTL_SLAVE) $(RTL_DMA) $(RTL_TOP)

VFLAGS := --cc --exe --build --timing --assert -j 0 \
          --coverage-line --coverage-toggle \
          --timescale 1ns/1ps \
          -Wno-fatal -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNUSEDSIGNAL -Wno-INITIALDLY

.PHONY: all lint slave dma cov wave clean

all: lint slave dma cov

$(LOG_DIR):
	mkdir -p $(LOG_DIR)

lint: | $(LOG_DIR)
	$(VERILATOR) --lint-only -Wall --top-module axi_dma_top $(RTL_ALL) 2>&1 | tee $(LOG_DIR)/lint.log
	@if grep -q "%Warning\|%Error" $(LOG_DIR)/lint.log; then echo "LINT: issues found"; exit 1; \
	 else echo "LINT: clean (verilator --lint-only -Wall)" | tee -a $(LOG_DIR)/lint.log; fi

obj_slave/Vaxi4_lite_slave_tb: $(RTL_SLAVE) $(TB_DIR)/axi4_lite_slave_tb.sv sim_main.cpp
	$(VERILATOR) $(VFLAGS) --top-module axi4_lite_slave_tb -Mdir obj_slave \
	  -CFLAGS '-DTOP_HDR=\"Vaxi4_lite_slave_tb.h\" -DTOP_CLS=Vaxi4_lite_slave_tb' \
	  $(RTL_SLAVE) $(TB_DIR)/axi4_lite_slave_tb.sv sim_main.cpp

obj_dma/Vaxi4_master_dma_tb: $(RTL_ALL) $(TB_DIR)/axi4_master_dma_tb.sv sim_main.cpp
	$(VERILATOR) $(VFLAGS) --top-module axi4_master_dma_tb -Mdir obj_dma \
	  -CFLAGS '-DTOP_HDR=\"Vaxi4_master_dma_tb.h\" -DTOP_CLS=Vaxi4_master_dma_tb' \
	  $(RTL_ALL) $(TB_DIR)/axi4_master_dma_tb.sv sim_main.cpp

slave: obj_slave/Vaxi4_lite_slave_tb | $(LOG_DIR)
	rm -f coverage.dat
	./obj_slave/Vaxi4_lite_slave_tb +verilator+seed+$(SEED) 2>&1 | tee $(LOG_DIR)/slave_tb.log
	mv coverage.dat $(LOG_DIR)/cov_slave.dat
	@echo "seed=$(SEED)" >> $(LOG_DIR)/slave_tb.log
	@grep -q "TEST PASSED" $(LOG_DIR)/slave_tb.log

dma: obj_dma/Vaxi4_master_dma_tb | $(LOG_DIR)
	rm -f coverage.dat
	./obj_dma/Vaxi4_master_dma_tb +verilator+seed+$(SEED) 2>&1 | tee $(LOG_DIR)/dma_tb.log
	mv coverage.dat $(LOG_DIR)/cov_dma.dat
	@echo "seed=$(SEED)" >> $(LOG_DIR)/dma_tb.log
	@grep -q "TEST PASSED" $(LOG_DIR)/dma_tb.log

# Code coverage: line + toggle, RTL only (the testbenches are wrapped in
# "verilator coverage_off"). Both runs are merged because the register file
# is exercised by both testbenches.
cov: | $(LOG_DIR)
	$(VERILATOR_COVERAGE) --write $(LOG_DIR)/cov_merged.dat $(LOG_DIR)/cov_slave.dat $(LOG_DIR)/cov_dma.dat
	rm -rf $(LOG_DIR)/annotated
	$(VERILATOR_COVERAGE) --annotate $(LOG_DIR)/annotated --annotate-min 1 \
	  $(LOG_DIR)/cov_merged.dat 2>&1 | tee $(LOG_DIR)/coverage_summary.txt
	python3 cov_report.py $(LOG_DIR)/cov_merged.dat | tee -a $(LOG_DIR)/coverage_summary.txt

# Waveforms: separate --trace build (no coverage) so the regression is unchanged.
# Open logs/wave_dma.vcd in GTKWave with wave_dma.gtkw for the same signal list.
obj_dma_wave/Vaxi4_master_dma_tb: $(RTL_ALL) $(TB_DIR)/axi4_master_dma_tb.sv sim_main.cpp
	$(VERILATOR) --cc --exe --build --timing --assert -j 0 --trace --timescale 1ns/1ps \
	  -Wno-fatal -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNUSEDSIGNAL -Wno-INITIALDLY \
	  --top-module axi4_master_dma_tb -Mdir obj_dma_wave \
	  -CFLAGS '-DTOP_HDR=\"Vaxi4_master_dma_tb.h\" -DTOP_CLS=Vaxi4_master_dma_tb' \
	  $(RTL_ALL) $(TB_DIR)/axi4_master_dma_tb.sv sim_main.cpp

wave: obj_dma_wave/Vaxi4_master_dma_tb | $(LOG_DIR)
	./obj_dma_wave/Vaxi4_master_dma_tb +wave +verilator+seed+$(SEED) 2>&1 | tee $(LOG_DIR)/wave_dma.log
	@echo "seed=$(SEED)" >> $(LOG_DIR)/wave_dma.log
	@grep -q "WAVE RUN PASSED" $(LOG_DIR)/wave_dma.log
	python3 wave_svg.py $(LOG_DIR)/wave_dma.vcd ../docs/img | tee -a $(LOG_DIR)/wave_dma.log

clean:
	rm -rf obj_slave obj_dma obj_dma_wave $(LOG_DIR) coverage.dat
