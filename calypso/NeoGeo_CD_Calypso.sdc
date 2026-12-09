create_clock -name clk12 -period 83.333 [get_ports CLK12M]
create_clock -name spi_clk -period 41.666 [get_ports SPI_SCK]
derive_pll_clocks

set pll {pll|altpll_component|auto_generated|pll1}
set clk_sdram [get_clocks [format {%s|clk[1]} $pll]]
set clk_game [get_clocks [format {%s|clk[2]} $pll]]
set clk_capture [get_clocks [format {%s|clk[3]} $pll]]
set_clock_groups -asynchronous -group [get_clocks spi_clk] \
    -group [get_clocks {clk12 *|pll1|clk[*]}]
derive_clock_uncertainty

# The SDRAM clock is forwarded by the PLL and phase shifted relative
# to the controller's clock. Include the CYC1000 interface delays.
set sdram_outputs [get_ports {SDRAM_DQ[*] SDRAM_A[*] SDRAM_DQM* SDRAM_n* SDRAM_BA[*] SDRAM_CKE}]
set sdram_inputs [get_ports {SDRAM_DQ[*]}]
set_input_delay -clock $clk_sdram -reference_pin [get_ports SDRAM_CLK] -max 6.4 $sdram_inputs
set_input_delay -clock $clk_sdram -reference_pin [get_ports SDRAM_CLK] -min 3.2 $sdram_inputs

# The 1.302 ns edge separation is the hold window for the next word.
# Setup uses the SDRAM edge one period earlier (11.718 ns separation).
set_multicycle_path -end -setup 2 -from $sdram_inputs -to $clk_capture
set_output_delay -clock $clk_sdram -reference_pin [get_ports SDRAM_CLK] -max 1.5 $sdram_outputs
set_output_delay -clock $clk_sdram -reference_pin [get_ports SDRAM_CLK] -min -0.8 $sdram_outputs

set_input_delay -clock spi_clk -clock_fall 1.0 [get_ports {CONF_DATA0 SPI_DI SPI_SS*}]
set_output_delay -clock spi_clk 1.0 [get_ports SPI_DO]
set_output_delay -clock $clk_game 1.0 [get_ports {LED VGA_* I2S_*}]
