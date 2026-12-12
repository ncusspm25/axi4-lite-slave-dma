# synth/Makefile -- Yosys synthesis (tested with Yosys 0.33)
#   make        both flows
#   make xc7    Xilinx 7-series mapping (LUT/FF/CARRY4/RAM counts)
#   make generic technology-independent gate count
YOSYS ?= yosys
.PHONY: all xc7 generic clean
all: xc7 generic
logs:
	mkdir -p logs
xc7: | logs
	$(YOSYS) -q -l logs/synth_xc7.log -s synth_xc7.ys
	@cat logs/stat_xc7_flat.txt | sed -n '/Number of cells/,$$p'
generic: | logs
	$(YOSYS) -q -l logs/synth_generic.log -s synth_generic.ys
clean:
	rm -rf logs
