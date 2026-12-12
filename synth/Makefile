# synth/Makefile -- Yosys synthesis (tested with Yosys 0.33)
#   make        both flows
#   make xc7    Xilinx 7-series mapping (LUT/FF/CARRY4/RAM counts)
#   make generic technology-independent gate count
#   make ecp5   Lattice ECP5 synth + nextpnr place-and-route over 5 seeds -> Fmax
#               (needs nextpnr-ecp5; Ubuntu: apt install nextpnr-ecp5)
YOSYS ?= yosys
NEXTPNR ?= nextpnr-ecp5
SEEDS ?= 1 2 3 4 5
.PHONY: all xc7 generic ecp5 clean
all: xc7 generic ecp5
logs:
	mkdir -p logs
xc7: | logs
	$(YOSYS) -q -l logs/synth_xc7.log -s synth_xc7.ys
	@cat logs/stat_xc7_flat.txt | sed -n '/Number of cells/,$$p'
generic: | logs
	$(YOSYS) -q -l logs/synth_generic.log -s synth_generic.ys
ecp5: | logs
	$(YOSYS) -q -l logs/synth_ecp5.log -s synth_ecp5.ys
	@sed -n '/Number of cells/,$$p' logs/stat_ecp5.txt
	for s in $(SEEDS); do \
	  $(NEXTPNR) --25k --speed 6 --out-of-context --json logs/axi_dma_top_ecp5.json \
	    --freq 100 --seed $$s --timing-allow-fail \
	    --report logs/pnr_ecp5_seed$$s.json -l logs/pnr_ecp5_seed$$s.log > /dev/null 2>&1 || exit 1; \
	done
	python3 fmax_summary.py $(foreach s,$(SEEDS),logs/pnr_ecp5_seed$(s).log) | tee logs/fmax_ecp5.txt
clean:
	rm -rf logs
