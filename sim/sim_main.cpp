// sim_main.cpp -- minimal Verilator (--timing) driver that also saves coverage.
// The --binary main() of Verilator 5.020 does not write coverage.dat, so this
// file replaces it. TOP_HDR / TOP_CLS are passed with -CFLAGS from the Makefile.
#include <memory>
#include "verilated.h"
#include "verilated_cov.h"
#include TOP_HDR

int main(int argc, char** argv) {
    const std::unique_ptr<VerilatedContext> contextp{new VerilatedContext};
    contextp->commandArgs(argc, argv);
#if VM_TRACE
    contextp->traceEverOn(true);   // "make wave" builds with --trace
#endif
    const std::unique_ptr<TOP_CLS> topp{new TOP_CLS{contextp.get(), "TOP"}};

    // Event-driven loop for --timing designs (clock is generated in the TB).
    while (!contextp->gotFinish()) {
        topp->eval();
        if (!topp->eventsPending()) break;
        contextp->time(topp->nextTimeSlot());
    }
    if (!contextp->gotFinish()) {
        VL_PRINTF("%%Error: simulation ended without $finish\n");
    }
    topp->final();
#if VM_COVERAGE
    contextp->coveragep()->write("coverage.dat");
#endif
    return 0;
}
