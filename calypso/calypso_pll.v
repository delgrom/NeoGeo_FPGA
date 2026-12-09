module calypso_pll (
    input  clk12,
    output clk96,
    output clk48,
    output clk_sdram,
    output clk_capture,
    output locked
);
wire [4:0] clocks;
assign {clk_capture, clk48, clk_sdram, clk96} = clocks[3:0];

altpll #(
    .intended_device_family("Cyclone 10 LP"),
    .operation_mode("NORMAL"),
    .compensate_clock("CLK0"),
    .inclk0_input_frequency(83333),
    .clk0_multiply_by(8), .clk0_divide_by(1),
    .clk1_multiply_by(8), .clk1_divide_by(1), .clk1_phase_shift("4557"),
    .clk2_multiply_by(4), .clk2_divide_by(1),
    .clk3_multiply_by(8), .clk3_divide_by(1), .clk3_phase_shift("5859"),
    .port_locked("PORT_USED"),
    .width_clock(5)
) altpll_component (
    .inclk({1'b0, clk12}),
    .areset(1'b0),
    .clk(clocks),
    .locked(locked),
    .clkena(6'b111111),
    .extclkena(4'b1111),
    .pllena(1'b1),
    .pfdena(1'b1),
    .fbin(1'b1),
    .clkswitch(1'b0),
    .configupdate(1'b0),
    .phasecounterselect(4'b0000),
    .phasestep(1'b0),
    .phaseupdown(1'b0),
    .scanaclr(1'b0),
    .scanclk(1'b0),
    .scanclkena(1'b1),
    .scandata(1'b0),
    .scanread(1'b0),
    .scanwrite(1'b0)
);
endmodule
