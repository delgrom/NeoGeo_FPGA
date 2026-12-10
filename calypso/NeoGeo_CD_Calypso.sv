// Board integration derived from mist/NeoGeo_MiST.sv.
module NeoGeo_CD_Calypso (
    input         CLK12M,
    output reg    LED,
    output  [3:0] VGA_R, VGA_G, VGA_B,
    output        VGA_HS, VGA_VS,
    output        I2S_BCK, I2S_LRCK, I2S_DATA,
    input         SPI_SCK, SPI_DI, SPI_SS2, SPI_SS3, SPI_SS4, CONF_DATA0,
    inout         SPI_DO,

    output [11:0] SDRAM_A,
    inout  [15:0] SDRAM_DQ,
    output        SDRAM_DQML, SDRAM_DQMH,
    output        SDRAM_nWE, SDRAM_nCAS, SDRAM_nRAS, SDRAM_nCS,
    output  [1:0] SDRAM_BA,
    output        SDRAM_CLK, SDRAM_CKE
);

`include "build_id.v"

localparam CONF_STR = {
    "NEOGEO;;",
    "F3,ROM,Load CD BIOS;",
    "S0U,SAV,Load Memory Card;",
    "TG,Save Memory Card;",
    "SC,CUE,Mount CD;",
    "OKL,CD Speed,1x,2x,3x,4x;",
    "OHI,CD Region,US,EU,JP,AS;",
    "OJ,CD Lid,Closed,Opened;",
    "O3,Video Mode,NTSC,PAL;",
    "O45,Scanlines,Off,25%,50%,75%;",
    "O6,Swap Joystick,Off,On;",
    "O7,Blending,Off,On;",
    "T0,Reset;",
    "V,v1.0.", `BUILD_DATE
};

wire CLK_96M, CLK_48M, clk_capture, pll_locked;
calypso_pll pll (
    .clk12(CLK12M),
    .clk96(CLK_96M),
    .clk48(CLK_48M),
    .clk_sdram(SDRAM_CLK),
    .clk_capture(clk_capture),
    .locked(pll_locked)
);

// Assert immediately on loss of lock and release on a memory clock edge.
reg [1:0] pll_sync = 0;
always @(posedge CLK_96M or negedge pll_locked)
    if (!pll_locked) pll_sync <= 0;
    else             pll_sync <= {pll_sync[0], 1'b1};
wire mem_reset = !pll_sync[1];

wire [63:0] status;
wire  [1:0] buttons;
wire [15:0] joystick_0;
wire [15:0] joystick_1;
wire [63:0] rtc;
wire        scandoublerD;
wire        ypbpr;
wire        no_csync;
wire        key_pressed;
wire  [7:0] key_code;
wire        key_strobe;
reg  [31:0] sd_lba;
reg         sd_rd = 0;
reg         sd_wr = 0;
wire        sd_ack;
wire  [8:0] sd_buff_addr;
wire  [7:0] sd_buff_dout;
wire  [7:0] sd_buff_din;
wire        sd_buff_wr;
wire  [1:0] img_mounted;
wire [31:0] img_size;

wire [1:0] scanlines = status[5:4];
wire       joyswap   = status[6];
wire       blend     = status[7];
wire [1:0] cd_speed  = status[21:20];
wire [1:0] cd_region = status[18:17];
wire       cd_lid    = ~status[19];
wire       bk_save   = status[16];

user_io #(
    .STRLEN($bits(CONF_STR) / 8),
    .ROM_DIRECT_UPLOAD(1'b0),
    .FEATURES(32'h8) // Neo Geo CD
) user_io (
	.clk_sys        (CLK_48M        ),
	.conf_str       (CONF_STR       ),
	.SPI_CLK        (SPI_SCK        ),
	.SPI_SS_IO      (CONF_DATA0     ),
	.SPI_MISO       (SPI_DO         ),
	.SPI_MOSI       (SPI_DI         ),
	.buttons        (buttons        ),
	.scandoubler_disable (scandoublerD	  ),
	.ypbpr          (ypbpr          ),
	.no_csync       (no_csync       ),
	.key_strobe     (key_strobe     ),
	.key_pressed    (key_pressed    ),
	.key_code       (key_code       ),
	.joystick_0     (joystick_0     ),
	.joystick_1     (joystick_1     ),
	.status         (status         ),
	.clk_sd         (CLK_48M        ),
	.sd_conf        (1'b0           ),
	.sd_sdhc        (1'b1           ),
	.sd_lba         (sd_lba         ),
	.sd_rd          (sd_rd          ),
	.sd_wr          (sd_wr          ),
	.sd_ack         (sd_ack         ),
	.sd_buff_addr   (sd_buff_addr   ),
	.sd_dout        (sd_buff_dout   ),
	.sd_din         (sd_buff_din    ),
	.sd_dout_strobe (sd_buff_wr     ),
	.img_mounted    (img_mounted    ),
	.img_size       (img_size       )
	);

wire        ioctl_downl;
wire  [7:0] ioctl_index;
wire        ioctl_wr;
wire [26:0] ioctl_addr;
wire [15:0] ioctl_data;

// Calypso's RP2040 sends files over SS2. SS4 is wired on the board but
// direct SD upload is disabled in both MiST interfaces.
data_io #(.DOUT_16(1'b1)) file_io (
    .clk_sys(CLK_96M),
    .SPI_SCK(SPI_SCK),
    .SPI_SS2(SPI_SS2),
    .SPI_SS4(SPI_SS4),
    .SPI_DI(SPI_DI),
    .clkref_n(1'b0),
    .ioctl_download(ioctl_downl),
    .ioctl_index(ioctl_index),
    .ioctl_wr(ioctl_wr),
    .ioctl_addr(ioctl_addr),
    .ioctl_dout(ioctl_data)
);

wire        bios_download = ioctl_downl && (ioctl_index == 0 || ioctl_index == 3);
wire        sdram_ready;
wire        boot_ack;
reg         boot_req = 0;
reg  [21:0] boot_addr;
reg  [15:0] boot_data;
reg         bios_loaded = 0;
reg         boot_started = 0;

always @(posedge CLK_48M) LED <= ~bios_download;

// MiST CD ROM image: 512 KiB BIOS followed by 64 KiB of LO ROM.
// A 16-bit word arrives every 16 SPI clocks, leaving time for a
// full SDRAM arbitration and refresh cycle before the next word.
always @(posedge CLK_96M) begin
    if (mem_reset) begin
        boot_req <= 0;
        bios_loaded <= 0;
        boot_started <= 0;
    end else if (!bios_download) begin
        boot_started <= 0;
    end else if (ioctl_wr && ioctl_addr < 27'h090000) begin
        if (!ioctl_addr) bios_loaded <= 0;
        if (sdram_ready && boot_req == boot_ack) begin
            boot_req  <= ~boot_req;
            boot_addr <= ioctl_addr < 27'h080000
                       ? {4'b1110, ioctl_addr[18:1]}
                       : {7'b1111100, ioctl_addr[15:1]};
            boot_data <= ioctl_data;
            if (!ioctl_addr) boot_started <= 1;
            if (ioctl_addr == 27'h08fffe) bios_loaded <= boot_started;
        end else begin
            boot_started <= 0;
        end
    end
end

reg reset = 1;
always @(posedge CLK_48M) begin
    reg [15:0] reset_count = 16'hffff;
    if (mem_reset || !sdram_ready || !bios_loaded || bios_download ||
        boot_req != boot_ack || status[0] || buttons[1])
        reset_count <= 16'hffff;
    else if (reset_count != 0)
        reset_count <= reset_count - 1'd1;

    reset <= reset_count != 0;
end

wire        CD_DATA_DOWNLOAD;
wire        CD_DATA_WR;
wire        CD_DATA_WR_READY;
wire        CDDA_WR;
wire        CDDA_WR_READY;
wire [15:0] CD_DATA_DIN;
wire [11:1] CD_DATA_ADDR;
wire [39:0] CDD_STATUS_IN;
wire        CDD_STATUS_LATCH;
wire [39:0] CDD_COMMAND_DATA;
wire        CDD_COMMAND_SEND;
wire [15:0] CD_AUDIO_L;
wire [15:0] CD_AUDIO_R;
data_io_neogeo data_io_neogeo(
	.clk_sys       ( CLK_48M      ),
	.SPI_SCK       ( SPI_SCK      ),
	.SPI_SS2       ( SPI_SS2      ),
	.SPI_DI        ( SPI_DI       ),
	.SPI_DO        ( SPI_DO       ),
	.reset         ( reset        ),

	.CD_SPEED         ( cd_speed ),
	.CDD_STATUS_IN    ( CDD_STATUS_IN ),
	.CDD_STATUS_LATCH ( CDD_STATUS_LATCH ),
	.CDD_COMMAND_DATA ( CDD_COMMAND_DATA ),
	.CDD_COMMAND_SEND ( CDD_COMMAND_SEND ),
	.CD_DATA_DOWNLOAD ( CD_DATA_DOWNLOAD ),
	.CD_DATA_WR       ( CD_DATA_WR ),
	.CD_DATA_DIN      ( CD_DATA_DIN ),
	.CD_DATA_ADDR     ( CD_DATA_ADDR ),
	.CD_DATA_WR_READY ( CD_DATA_WR_READY ),
	.CDDA_WR          ( CDDA_WR ),
	.CDDA_WR_READY    ( CDDA_WR_READY )
);
wire [23:0] P2ROM_ADDR;
wire [15:0] PROM_DATA;
wire [15:0] PROM_DOUT;
wire  [1:0] PROM_DS;
wire        PROM_DATA_READY;
wire        ROM_RD;
wire        PORT_RD;
wire        SROM_RD;
wire        CD_EXT_RD;
wire        CD_EXT_WR;
wire        CD_FIX_RD;
wire        CD_FIX_WR;
wire        CD_SPR_RD;
wire        CD_SPR_WR;
wire        CD_PCM_RD;
wire        CD_PCM_WR;
wire [14:0] SLOW_VRAM_ADDR;
wire [15:0] SLOW_VRAM_DATA_IN;
wire [31:0] SPRMAP_DATA;
wire [15:0] SLOW_VRAM_DATA_OUT;
wire        SLOW_VRAM_RD;
wire        SLOW_VRAM_WE;

wire [14:0] SPRMAP_ADDR;
wire        SPRMAP_RD;
wire [17:0] SFIX_ADDR;
wire [15:0] SFIX_DATA;
wire        SFIX_RD;
wire        LO_ROM_RD;
wire [15:0] LO_ROM_ADDR;
wire [15:0] LO_ROM_DATA;
wire [26:0] CROM_ADDR;
wire        CROM_RD;
wire [31:0] CROM_DATA;
wire [18:0] Z80_ROM_ADDR;
wire        Z80_ROM_RD;
wire        Z80_ROM_WR;
wire [15:0] Z80_ROM_DATA;
wire  [7:0] Z80_ROM_DOUT;
wire        Z80_ROM_READY;
wire [19:0] ADPCMA_ADDR;
wire        ADPCMA_RD;
wire  [7:0] ADPCMA_DATA;

wire [15:0] cpu_q, sprite_transfer_q;
wire        cpu_ready, sprite_transfer_ready;

wire [21:0] cpu_addr = SROM_RD ? {4'b1110, P2ROM_ADDR[18:1]} :
                       (CD_FIX_RD | CD_FIX_WR) ? {5'b11110, P2ROM_ADDR[17:1]} :
                       (CD_PCM_RD | CD_PCM_WR) ? {3'b110, P2ROM_ADDR[19:1]} :
                       {2'b10, P2ROM_ADDR[20:1]};

wire sprite_transfer = CD_SPR_RD | CD_SPR_WR;
// The shared chipset still decodes the cartridge port. Complete
// reads in that window with open-bus data in CD mode.
assign PROM_DATA = PORT_RD ? 16'hffff : sprite_transfer ? sprite_transfer_q : cpu_q;
wire cpu_access = ROM_RD | SROM_RD | CD_EXT_RD | CD_EXT_WR |
                  CD_FIX_RD | CD_FIX_WR | CD_PCM_RD | CD_PCM_WR;
assign PROM_DATA_READY = PORT_RD ||
                         (sprite_transfer ? sprite_transfer_ready : cpu_access && cpu_ready);

// Capture the decoded bus at 48 MHz. Both CPUs and the CD DMA
// hold their transactions until the SDRAM controller responds.
reg cpu_cs_mem, z80_cs_mem, z80_we_mem, sprite_cs_mem, sprite_we_mem;
reg [21:0] cpu_addr_mem;
reg [20:0] sprite_addr_mem;
reg [15:0] cpu_d_mem;
reg [1:0] cpu_ds_mem, sprite_ds_mem;
reg [15:0] z80_addr_mem;
reg [7:0] z80_d_mem;

always @(posedge CLK_48M) begin
    cpu_cs_mem <= !reset && cpu_access;
    cpu_addr_mem <= cpu_addr;
    cpu_ds_mem <= {2{CD_EXT_WR | CD_FIX_WR | CD_PCM_WR}} & PROM_DS;
    cpu_d_mem <= PROM_DOUT;
    z80_cs_mem <= !reset && (Z80_ROM_RD | Z80_ROM_WR);
    z80_we_mem <= Z80_ROM_WR;
    z80_addr_mem <= Z80_ROM_ADDR[15:0];
    z80_d_mem <= Z80_ROM_DOUT;
    sprite_cs_mem <= !reset && sprite_transfer;
    sprite_we_mem <= CD_SPR_WR;
    sprite_addr_mem <= P2ROM_ADDR[21:1];
    sprite_ds_mem <= PROM_DS;
end

reg        vram_req = 0;
wire       vram_ack;
reg [14:0] vram_addr;
reg        vram_cpu, vram_we;
reg [15:0] vram_d;
reg        lo_req = 0;
wire       lo_ack;
reg [14:0] lo_addr;
reg        sprite_req = 0;
reg        crom_rd_old;
reg        pcm_req = 0;
wire       pcm_ack;
wire [31:0] pcm_q;
reg [19:0] pcm_addr;
reg        pcm_cached;

always @(posedge CLK_48M) begin
    reg slow_we_old, slow_rd_old;
    reg [14:0] slow_addr_old, sprmap_addr_old;
    reg slow_valid, sprmap_valid;
    reg lo_valid, pcm_rd_old;

    slow_we_old <= SLOW_VRAM_WE;
    slow_rd_old <= SLOW_VRAM_RD;
    crom_rd_old <= CROM_RD;
    pcm_rd_old <= ADPCMA_RD;

    if (mem_reset || bios_download) begin
        slow_valid <= 0;
        sprmap_valid <= 0;
        lo_valid <= 0;
        pcm_cached <= 0;
    end else begin
        if (vram_req == vram_ack) begin
            if ((!slow_we_old && SLOW_VRAM_WE) ||
                (!slow_rd_old && SLOW_VRAM_RD &&
                 (!slow_valid || slow_addr_old != SLOW_VRAM_ADDR))) begin
                vram_req <= ~vram_req;
                vram_addr <= SLOW_VRAM_ADDR;
                vram_cpu <= 1;
                vram_we <= SLOW_VRAM_WE;
                vram_d <= SLOW_VRAM_DATA_OUT;
                slow_addr_old <= SLOW_VRAM_ADDR;
                slow_valid <= 1;
                if (SLOW_VRAM_WE) sprmap_valid <= 0;
            end else if (SPRMAP_RD &&
                         (!sprmap_valid || sprmap_addr_old[14:1] != SPRMAP_ADDR[14:1])) begin
                vram_req <= ~vram_req;
                vram_addr <= SPRMAP_ADDR;
                vram_cpu <= 0;
                vram_we <= 0;
                sprmap_addr_old <= SPRMAP_ADDR;
                sprmap_valid <= 1;
            end
        end

        if (LO_ROM_RD && lo_req == lo_ack &&
            (!lo_valid || lo_addr != LO_ROM_ADDR[15:1])) begin
            lo_req <= ~lo_req;
            lo_addr <= LO_ROM_ADDR[15:1];
            lo_valid <= 1;
        end

        if (crom_rd_old && !CROM_RD && !reset)
            sprite_req <= ~sprite_req;

        if (!pcm_rd_old && ADPCMA_RD) begin
            if (!pcm_cached || pcm_addr[19:2] != ADPCMA_ADDR[19:2])
                pcm_req <= ~pcm_req;
            pcm_addr <= ADPCMA_ADDR;
            pcm_cached <= 1;
        end
        if (CD_PCM_WR) pcm_cached <= 0;
    end

    if (mem_reset) begin
        vram_req <= 0;
        lo_req <= 0;
        sprite_req <= 0;
        pcm_req <= 0;
    end
end

assign ADPCMA_DATA = pcm_q[pcm_addr[1:0]*8 +: 8];

calypso_sdram sdram (
    .clk(CLK_96M), .clk_capture(clk_capture), .reset(mem_reset), .ready(sdram_ready),
    .SDRAM_A(SDRAM_A), .SDRAM_BA(SDRAM_BA), .SDRAM_DQ(SDRAM_DQ),
    .SDRAM_nCS(SDRAM_nCS), .SDRAM_nRAS(SDRAM_nRAS),
    .SDRAM_nCAS(SDRAM_nCAS), .SDRAM_nWE(SDRAM_nWE), .SDRAM_CKE(SDRAM_CKE),
    .SDRAM_DQMH(SDRAM_DQMH), .SDRAM_DQML(SDRAM_DQML),
    .blank(HBlank | VBlank | reset),

    .boot_req(boot_req), .boot_ack(boot_ack), .boot_addr(boot_addr), .boot_data(boot_data),
    .cpu_cs(cpu_cs_mem && !bios_download),
    .cpu_addr(cpu_addr_mem), .cpu_ds(cpu_ds_mem),
    .cpu_d(cpu_d_mem), .cpu_q(cpu_q), .cpu_valid(cpu_ready),
    .z80_cs(z80_cs_mem && !bios_download), .z80_we(z80_we_mem),
    .z80_addr(z80_addr_mem), .z80_d(z80_d_mem),
    .z80_q(Z80_ROM_DATA), .z80_valid(Z80_ROM_READY),
    .fix_cs(!SFIX_RD && !reset && !bios_download), .fix_addr(SFIX_ADDR[16:0]), .fix_q(SFIX_DATA),
    .lo_req(lo_req), .lo_ack(lo_ack), .lo_addr(lo_addr), .lo_q(LO_ROM_DATA),
    .vram_req(vram_req), .vram_ack(vram_ack), .vram_addr(vram_addr),
    .vram_cpu(vram_cpu), .vram_we(vram_we), .vram_d(vram_d),
    .vram_cpu_q(SLOW_VRAM_DATA_IN), .vram_sprite_q(SPRMAP_DATA),
    .pcm_req(pcm_req), .pcm_ack(pcm_ack), .pcm_addr(pcm_addr[19:2]), .pcm_q(pcm_q),

    .sprite_req(sprite_req), .sprite_addr(CROM_ADDR[21:2]), .sprite_q(CROM_DATA),
    .sprite_cs(sprite_cs_mem && !bios_download), .sprite_we(sprite_we_mem),
    .sprite_tr_addr(sprite_addr_mem), .sprite_ds(sprite_ds_mem),
    .sprite_d(cpu_d_mem), .sprite_tr_q(sprite_transfer_q), .sprite_valid(sprite_transfer_ready)
);

wire [15:0] ch_left, ch_right;
wire  [7:0] R, G, B;
wire        HBlank, VBlank, HSync, VSync;
wire [11:0] MEMCARD_ADDR;
wire [15:0] MEMCARD_DIN, MEMCARD_DOUT;
wire MEMCARD_WR;
wire [19:0] player1, player2;
// Neo Geo uses {right, left, down, up}, the reverse of MiST's
// direction nibble. Select and Start go in the status register.
wire [9:0] P1_IN = {player1[6], player1[7], player1[9:8], player1[5:4],
                    player1[0], player1[1], player1[2], player1[3]};
wire [9:0] P2_IN = {player2[6], player2[7], player2[9:8], player2[5:4],
                    player2[0], player2[1], player2[2], player2[3]};
reg bk_ena = 0;

neogeo_top neogeo_top (
	.CLK_48M       ( CLK_48M ),
	.RESET         ( reset   ),

	.VIDEO_MODE    ( status[3] ),
	.SYSTEM_TYPE   ( 2'b10 ),
	.MEMCARD_EN    ( bk_ena ),
	.COIN1         ( 1'b0 ),
	.COIN2         ( 1'b0 ),
	.P1_IN         ( P1_IN ),
	.P2_IN         ( P2_IN ),
	.DIPSW         ( 3'b000 ),
	.OPMENU        ( 1'b0 ),
	.MS_XY         ( ),
	.DBG_FIX_EN    ( 1'b1 ),
	.DBG_SPR_EN    ( 1'b1 ),
	.RTC           ( 64'd0 ),

	.CD_REGION_SEL    ( cd_region ),
	.CD_LID           ( cd_lid ),
	.CD_SPEED         ( cd_speed ),
	.CDD_STATUS_IN    ( CDD_STATUS_IN ),
	.CDD_STATUS_LATCH ( CDD_STATUS_LATCH ),
	.CDD_COMMAND_DATA ( CDD_COMMAND_DATA ),
	.CDD_COMMAND_SEND ( CDD_COMMAND_SEND ),
	.CD_DATA_DOWNLOAD ( CD_DATA_DOWNLOAD ),
	.CD_DATA_WR       ( CD_DATA_WR ),
	.CD_DATA_DIN      ( CD_DATA_DIN ),
	.CD_DATA_ADDR     ( CD_DATA_ADDR ),
	.CD_DATA_WR_READY ( CD_DATA_WR_READY ),
	.CDDA_WR          ( CDDA_WR ),
	.CDDA_WR_READY    ( CDDA_WR_READY ),
	.CD_AUDIO_L       ( CD_AUDIO_L ),
	.CD_AUDIO_R       ( CD_AUDIO_R ),

	.RED           ( R ),
	.GREEN         ( G ),
	.BLUE          ( B ),
	.HSYNC         ( HSync ),
	.VSYNC         ( VSync ),
	.HBLANK        ( HBlank ),
	.VBLANK        ( VBlank ),

	.LSOUND        ( ch_left ),
	.RSOUND        ( ch_right ),


	.CART_PCHIP    ( 3'b000 ),
	.CART_CHIP     ( 2'b00 ),
	.CMC_CHIP      ( 2'b00 ),
	.ROM_WAIT      ( 1'b0 ),
	.P_WAIT        ( 2'b00 ),
	.XRAM          ( 1'b0 ),

	.CLK_MEMCARD   ( CLK_48M      ),
	.MEMCARD_ADDR  ( MEMCARD_ADDR ),
	.MEMCARD_WR    ( MEMCARD_WR   ),
	.MEMCARD_DIN   ( MEMCARD_DIN  ),
	.MEMCARD_DOUT  ( MEMCARD_DOUT ),

	.P2ROM_ADDR          ( P2ROM_ADDR ),
	.PROM_DATA           ( PROM_DATA  ),
	.PROM_DOUT           ( PROM_DOUT  ),
	.PROM_DS             ( PROM_DS ),
	.PROM_DATA_READY     ( PROM_DATA_READY ),
	.ROM_RD              ( ROM_RD ),
	.PORT_RD             ( PORT_RD ),
	.SROM_RD             ( SROM_RD ),
	.CD_EXT_RD           ( CD_EXT_RD ),
	.CD_EXT_WR           ( CD_EXT_WR ),
	.CD_FIX_RD           ( CD_FIX_RD ),
	.CD_FIX_WR           ( CD_FIX_WR ),
	.CD_SPR_RD           ( CD_SPR_RD ),
	.CD_SPR_WR           ( CD_SPR_WR ),
	.CD_PCM_RD           ( CD_PCM_RD ),
	.CD_PCM_WR           ( CD_PCM_WR ),

	.SFIX_ADDR           ( SFIX_ADDR ),
	.SFIX_DATA           ( SFIX_DATA ),
	.SFIX_RD             ( SFIX_RD   ),

	.LO_ROM_ADDR         ( LO_ROM_ADDR ),
	.LO_ROM_RD           ( LO_ROM_RD ),
	.LO_ROM_DATA         ( LO_ROM_ADDR[0] ? LO_ROM_DATA[15:8] : LO_ROM_DATA[7:0] ),

	.CROM_ADDR           ( CROM_ADDR ),
	.CROM_DATA           ( CROM_DATA ),
	.CROM_RD             ( CROM_RD   ),

	.Z80_ROM_ADDR        ( Z80_ROM_ADDR ),
	.Z80_ROM_RD          ( Z80_ROM_RD   ),
	.Z80_ROM_WR          ( Z80_ROM_WR   ),
	.Z80_ROM_DATA        ( Z80_ROM_ADDR[0] ? Z80_ROM_DATA[15:8] : Z80_ROM_DATA[7:0] ),
	.Z80_ROM_DOUT        ( Z80_ROM_DOUT ),
	.Z80_ROM_READY       ( Z80_ROM_READY ),

	.SLOW_SCB1_VRAM_ADDR      ( SLOW_VRAM_ADDR ),
	.SLOW_SCB1_VRAM_DATA_IN   ( SLOW_VRAM_DATA_IN ),
	.SLOW_SCB1_VRAM_DATA_OUT  ( SLOW_VRAM_DATA_OUT ),
	.SLOW_SCB1_VRAM_RD        ( SLOW_VRAM_RD ),
	.SLOW_SCB1_VRAM_WE        ( SLOW_VRAM_WE ),

	.SPRMAP_ADDR         ( SPRMAP_ADDR ),
	.SPRMAP_RD           ( SPRMAP_RD ),
	.SPRMAP_DATA         ( SPRMAP_DATA ),

	.ADPCMA_ADDR         ( ADPCMA_ADDR ),
	.ADPCMA_RD           ( ADPCMA_RD   ),
	.ADPCMA_DATA         ( ADPCMA_DATA ),
	.ADPCMA_DATA_READY   ( pcm_req == pcm_ack ),
	.ADPCMB_DATA         ( 8'h08 ),
	.ADPCMB_DATA_READY   ( 1'b1 )
);
mist_video #(.COLOR_DEPTH(8), .SD_HCNT_WIDTH(9), .USE_BLANKS(1'b1), .OUT_COLOR_DEPTH(4)) mist_video(
	.clk_sys        ( CLK_48M          ),
	.SPI_SCK        ( SPI_SCK          ),
	.SPI_SS3        ( SPI_SS3          ),
	.SPI_DI         ( SPI_DI           ),
	.R              ( R                ),
	.G              ( G                ),
	.B              ( B                ),
	.HBlank         ( HBlank           ),
	.VBlank         ( VBlank           ),
	.HSync          ( HSync            ),
	.VSync          ( VSync            ),
	.VGA_R          ( VGA_R            ),
	.VGA_G          ( VGA_G            ),
	.VGA_B          ( VGA_B            ),
	.VGA_VS         ( VGA_VS           ),
	.VGA_HS         ( VGA_HS           ),
	.rotate         ( 2'b00 ),
	.ce_divider     ( 3'd7             ),
	.scandoubler_disable( scandoublerD ),
	.scanlines      ( scanlines        ),
	.blend          ( blend            ),
	.ypbpr          ( ypbpr            ),
	.no_csync       ( no_csync         )
	);

wire signed [16:0] au_left  = $signed(ch_left ) + $signed(CD_AUDIO_L);
wire signed [16:0] au_right = $signed(ch_right) + $signed(CD_AUDIO_R);
i2s i2s (
	.reset(reset),
	.clk(CLK_48M),
	.clk_rate(32'd48_000_000),

	.sclk(I2S_BCK),
	.lrclk(I2S_LRCK),
	.sdata(I2S_DATA),

	.left_chan(au_left[16:1]),
	.right_chan(au_right[16:1])
);

arcade_inputs inputs (
    .clk(CLK_48M),
    .key_strobe(key_strobe), .key_pressed(key_pressed), .key_code(key_code),
    .joystick_0(joystick_0), .joystick_1(joystick_1),
    .rotate(1'b0), .orientation(2'b00), .joyswap(joyswap), .oneplayer(1'b0),
    .player1(player1), .player2(player2)
);

// Backup RAM handler
reg    [7:0] sd_buff_dout_odd;
assign MEMCARD_ADDR = {sd_lba[3:0], sd_buff_addr[8:1]};
assign MEMCARD_WR = bk_load & sd_buff_wr & sd_buff_addr[0];
assign MEMCARD_DIN = {sd_buff_dout, sd_buff_dout_odd};
assign       sd_buff_din = sd_buff_addr[0] ? MEMCARD_DOUT[15:8] : MEMCARD_DOUT[7:0];

always @(posedge CLK_48M) if (sd_buff_wr & !sd_buff_addr[0]) sd_buff_dout_odd <= sd_buff_dout;

reg  bk_load    = 0;
reg [31:9] bk_size;

always @(posedge CLK_48M) begin
	reg  old_load = 0, old_save = 0, old_ack, old_mounted = 0;
	reg  bk_state = 0;


	old_mounted <= img_mounted[0];
	if(~old_mounted && img_mounted[0]) begin
		if (|img_size) begin
			bk_ena <= 1;
			bk_load <= 1;
			bk_size <= img_size[31:9];
		end else
			bk_ena <= 0;
	end

	old_load <= bk_load;
	old_save <= bk_save;
	old_ack  <= sd_ack;

	if(~old_ack & sd_ack) {sd_rd, sd_wr} <= 0;

	if(!bk_state) begin
		if(bk_ena & ((~old_load & bk_load) | (~old_save & bk_save))) begin
			bk_state <= 1;
			sd_lba <= 0;
			sd_rd <=  bk_load;
			sd_wr <= ~bk_load;
		end
	end else begin
		if(old_ack & ~sd_ack) begin
			if(&sd_lba[3:0] || sd_lba + 1 == bk_size) begin
				bk_load <= 0;
				bk_state <= 0;
			end else begin
				sd_lba <= sd_lba + 1'd1;
				sd_rd  <=  bk_load;
				sd_wr  <= ~bk_load;
			end
		end
	end
end
endmodule
