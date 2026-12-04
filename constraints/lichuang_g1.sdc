// =============================================================================
// Timing Constraints for 立创·逻辑派 FPGA-G1 RISC-V Linux SoC (60 MHz CPU)
// =============================================================================
create_clock -name osc_50m -period 20.000 -waveform {0 10} [get_ports {osc_50m}]
create_generated_clock -name soc_clk -source [get_ports {osc_50m}] -multiply_by 6 -divide_by 5 [get_nets {soc_clk}]
create_generated_clock -name ddr_user_clk -source [get_ports {osc_50m}] -multiply_by 3 -divide_by 2 [get_nets {ddr_user_clk}]
create_generated_clock -name usb_clk -source [get_nets {soc_clk}] -multiply_by 4 -divide_by 5 [get_nets {usb_clk}]

// Over-constrain soc_clk setup by 2.5 ns (~70.6 MHz effective target) so Gowin PnR
// optimizes high-fanout CPU/cache routing and guarantees generous temperature/voltage margin at 60 MHz.
set_clock_uncertainty -from [get_clocks {soc_clk}] -to [get_clocks {soc_clk}] -setup 2.500

// Asynchronous CDC between 50 MHz osc, 60 MHz SoC domain, 75 MHz DDR3 user_clk, and 48 MHz USB domain
set_clock_groups -asynchronous -group [get_clocks {osc_50m}] -group [get_clocks {soc_clk}] -group [get_clocks {ddr_user_clk}] -group [get_clocks {usb_clk}]
