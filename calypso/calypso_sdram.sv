// Adapted from rtl/mem/sdram_2w_cl2.sv (MiST).
// Copyright (c) 2013 Till Harbaum <till@harbaum.org>
// Copyright (c) 2019-2022 Gyorgy Szombathelyi
// SPDX-License-Identifier: GPL-3.0-or-later

module calypso_sdram (
    input             clk, clk_capture, reset, blank,
    output reg        ready,
    output reg [11:0] SDRAM_A,
    output reg  [1:0] SDRAM_BA,
    inout      [15:0] SDRAM_DQ,
    output            SDRAM_nCS, SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE,
    output            SDRAM_DQMH, SDRAM_DQML, SDRAM_CKE,

    input             boot_req,
    output reg        boot_ack,
    input      [21:0] boot_addr,
    input      [15:0] boot_data,

    input             cpu_cs,
    input      [21:0] cpu_addr,
    input       [1:0] cpu_ds, // write byte enables, zero for reads
    input      [15:0] cpu_d,
    output reg [15:0] cpu_q,
    output reg        cpu_valid,

    input             z80_cs, z80_we,
    input      [15:0] z80_addr,
    input       [7:0] z80_d,
    output reg [15:0] z80_q,
    output reg        z80_valid,

    input             fix_cs,
    input      [16:0] fix_addr,
    output reg [15:0] fix_q,

    input             lo_req,
    output reg        lo_ack,
    input      [14:0] lo_addr,
    output reg [15:0] lo_q,

    input             vram_req, vram_cpu, vram_we,
    input      [14:0] vram_addr,
    input      [15:0] vram_d,
    output reg        vram_ack,
    output reg [15:0] vram_cpu_q,
    output reg [31:0] vram_sprite_q,

    input             pcm_req,
    input      [19:2] pcm_addr,
    output reg        pcm_ack,
    output reg [31:0] pcm_q,

    input             sprite_req,
    input      [21:2] sprite_addr,
    output reg [31:0] sprite_q,

    input             sprite_cs, sprite_we,
    input      [21:1] sprite_tr_addr,
    input       [1:0] sprite_ds,
    input      [15:0] sprite_d,
    output reg [15:0] sprite_tr_q,
    output reg        sprite_valid
);

localparam [3:0] CMD_NOP       = 4'b0111,
                 CMD_ACT       = 4'b0011,
                 CMD_READ      = 4'b0101,
                 CMD_WRITE     = 4'b0100,
                 CMD_PRECHARGE = 4'b0010,
                 CMD_REFRESH   = 4'b0001,
                 CMD_MODE      = 4'b0000;

// 4 banks x 4096 rows x 256 columns x 16 bits.
// A word address is laid out as {bank[1:0], row[11:0], column[7:0]}.
// Slot A uses banks 2/3 and slot B uses banks 0/1, so a bank has at
// least eight clocks (83 ns) between ACT commands.
localparam [3:0] A_NONE = 0, A_BOOT = 1, A_CPU = 2, A_Z80 = 3,
                 A_FIX = 4, A_LO = 5, A_VRAM_CPU = 6, A_VRAM_SPRITE = 7, A_PCM = 8;
localparam [1:0] B_NONE = 0, B_TRANSFER = 1, B_SPRITE = 2;

reg [3:0] a_next, a_port;
reg [1:0] b_port;
reg [21:0] a_addr, a_next_addr;
reg [20:0] b_addr;
reg [15:0] a_d, a_next_d, b_d;
reg [1:0] a_ds, a_next_ds, b_ds;
reg a_write, a_next_write, b_write;
reg fix_valid, sprite_seen;

always @* begin
    a_next = A_NONE;
    a_next_addr = 0;
    a_next_ds = 2'b11;
    a_next_d = 0;
    a_next_write = 0;
    if (boot_req != boot_ack) begin
        a_next = A_BOOT;
        a_next_addr = boot_addr;
        a_next_d = boot_data;
        a_next_write = 1;
    end else if (vram_req != vram_ack) begin
        a_next = vram_cpu ? A_VRAM_CPU : A_VRAM_SPRITE;
        a_next_addr = {7'b1111011, vram_addr[14:1], vram_addr[0] & vram_cpu};
        a_next_d = vram_d;
        a_next_write = vram_we;
    end else if (lo_req != lo_ack) begin
        a_next = A_LO;
        a_next_addr = {7'b1111100, lo_addr};
    end else if (fix_cs && !fix_valid) begin
        a_next = A_FIX;
        a_next_addr = {5'b11110, fix_addr};
    end else if (pcm_req != pcm_ack) begin
        a_next = A_PCM;
        a_next_addr = {3'b110, pcm_addr, 1'b0};
    end else if (cpu_cs && !cpu_valid) begin
        a_next = A_CPU;
        a_next_addr = cpu_addr;
        a_next_ds = |cpu_ds ? cpu_ds : 2'b11;
        a_next_d = cpu_d;
        a_next_write = |cpu_ds;
    end else if (z80_cs && !z80_valid) begin
        a_next = A_Z80;
        a_next_addr = {7'b1111010, z80_addr[15:1]};
        a_next_ds = z80_we ? {z80_addr[0], !z80_addr[0]} : 2'b11;
        a_next_d = {z80_d, z80_d};
        a_next_write = z80_we;
    end
end

reg [3:0] cmd;
reg [1:0] dqm;
reg [15:0] dq_sample, dq_in, dq_out;
// The PLL delays the sampling edge relative to the command clock so
// the SDRAM data can settle at the pins. Retiming keeps the read muxes
// in the controller's clock domain.
always @(posedge clk_capture) dq_sample <= SDRAM_DQ;
reg dq_drive;
assign {SDRAM_nCS, SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} = cmd;
assign {SDRAM_DQMH, SDRAM_DQML} = dqm;
assign SDRAM_DQ = dq_drive ? dq_out : 16'hzzzz;
assign SDRAM_CKE = 1'b1;

reg [2:0] phase;
reg [14:0] init_count;
// 200 us power-up wait at 96 MHz, then PRECHARGE ALL, eight AUTO
// REFRESH commands at 83 ns intervals and LOAD MODE (BL2, CL2, single write).
localparam [14:0] INIT_PRECHARGE = 19200, INIT_MODE = 19272, INIT_READY = 19280;

// 4096 refreshes per 64 ms. Accumulate elapsed clocks so deferring a
// refresh to blanking does not lower the average refresh rate. Only
// force a refresh during active video if blanking is absent for a line.
localparam [12:0] REFRESH_INTERVAL = 720, REFRESH_LIMIT = 6144;
reg [12:0] refresh_count;
reg refresh_frame;
wire refresh_due = (refresh_count >= REFRESH_INTERVAL && blank)
                 || refresh_count >= REFRESH_LIMIT;

always @(posedge clk) begin
    cmd <= CMD_NOP;
    dqm <= 2'b11;
    dq_drive <= !reset && ready &&
                ((phase == 2 && a_port != A_NONE && a_write) ||
                 (phase == 7 && b_port != B_NONE && b_write));
    dq_in <= dq_sample;

    if (reset) begin
        ready <= 0;
        init_count <= 0;
        phase <= 0;
        SDRAM_A <= 0;
        SDRAM_BA <= 0;
        a_port <= A_NONE;
        b_port <= B_NONE;
        refresh_count <= 0;
        refresh_frame <= 0;
        boot_ack <= 0;
        vram_ack <= 0;
        lo_ack <= 0;
        pcm_ack <= 0;
        sprite_seen <= 0;
        cpu_valid <= 0;
        z80_valid <= 0;
        sprite_valid <= 0;
        fix_valid <= 0;
    end else if (!ready) begin
        init_count <= init_count + 1'd1;
        if (init_count == INIT_PRECHARGE) begin
            cmd <= CMD_PRECHARGE;
            SDRAM_A[10] <= 1;
        end
        if (init_count >= INIT_PRECHARGE + 8 && init_count < INIT_MODE && init_count[2:0] == 0)
            cmd <= CMD_REFRESH;
        if (init_count == INIT_MODE) begin
            cmd <= CMD_MODE;
            SDRAM_A <= 12'h221;
        end
        if (init_count == INIT_READY) ready <= 1;
    end else begin
        phase <= phase + 1'd1;
        refresh_count <= refresh_count + 1'd1;
        if (!cpu_cs) cpu_valid <= 0;
        if (!z80_cs) z80_valid <= 0;
        if (!fix_cs) fix_valid <= 0;
        if (!sprite_cs) sprite_valid <= 0;

        if (phase == 0) begin
            a_port <= A_NONE;
            refresh_frame <= refresh_due;
            if (!refresh_due && !refresh_frame && a_next != A_NONE) begin
                a_port <= a_next;
                a_addr <= a_next_addr;
                a_d <= a_next_d;
                a_ds <= a_next_ds;
                a_write <= a_next_write;
                cmd <= CMD_ACT;
                SDRAM_BA <= a_next_addr[21:20];
                SDRAM_A <= a_next_addr[19:8];
            end
        end

        if (phase == 2 && a_port != A_NONE) begin
            cmd <= a_write ? CMD_WRITE : CMD_READ;
            SDRAM_BA <= a_addr[21:20];
            SDRAM_A <= {4'b0100, a_addr[7:0]}; // auto-precharge
            dqm <= ~a_ds;
            if (a_write) begin
                dq_out <= a_d;
                case (a_port)
                    A_BOOT: boot_ack <= boot_req;
                    A_CPU:  cpu_valid <= cpu_cs;
                    A_Z80:  z80_valid <= z80_cs;
                    A_VRAM_CPU: begin
                        vram_ack <= vram_req;
                        vram_cpu_q <= a_d;
                    end
                    default: ;
                endcase
            end
        end

        if (phase == 3) begin
            if (a_port != A_NONE && !a_write) dqm <= 0; // second read word
            b_port <= B_NONE;
            if (refresh_frame) begin
                // Previous slot B has finished auto-precharge. Leave five
                // more clocks idle and suppress slot A in the next frame.
                cmd <= CMD_REFRESH;
                refresh_count <= refresh_count + 1'd1 - REFRESH_INTERVAL;
            end else if (sprite_cs && !sprite_valid) begin
                b_port <= B_TRANSFER;
                b_addr <= sprite_tr_addr;
                b_write <= sprite_we;
                b_ds <= sprite_we ? sprite_ds : 2'b11;
                b_d <= sprite_d;
                cmd <= CMD_ACT;
                SDRAM_BA <= {1'b0, sprite_tr_addr[21]};
                SDRAM_A <= sprite_tr_addr[20:9];
            end else if (sprite_req != sprite_seen) begin
                b_port <= B_SPRITE;
                b_addr <= {sprite_addr, 1'b0};
                b_write <= 0;
                b_ds <= 2'b11;
                sprite_seen <= sprite_req;
                cmd <= CMD_ACT;
                SDRAM_BA <= {1'b0, sprite_addr[21]};
                SDRAM_A <= sprite_addr[20:9];
            end
        end

        // Delay the slot B write until phase 7 so the previous read
        // burst can finish driving the bus.
        if (b_port != B_NONE && ((!b_write && phase == 5) || (b_write && phase == 7))) begin
            cmd <= b_write ? CMD_WRITE : CMD_READ;
            SDRAM_BA <= {1'b0, b_addr[20]};
            SDRAM_A <= {4'b0100, b_addr[7:0]};
            dqm <= ~b_ds;
            if (b_write) begin
                dq_out <= b_d;
                sprite_valid <= sprite_cs;
            end
        end

        if (phase == 6 && b_port != B_NONE && !b_write) dqm <= 0;

        if (phase == 6 && a_port != A_NONE && !a_write) begin
            case (a_port)
                A_CPU: begin cpu_q <= dq_in; cpu_valid <= cpu_cs; end
                A_Z80: begin z80_q <= dq_in; z80_valid <= z80_cs; end
                A_FIX: begin fix_q <= dq_in; fix_valid <= fix_cs; end
                A_LO: begin lo_q <= dq_in; lo_ack <= lo_req; end
                A_VRAM_CPU: begin vram_cpu_q <= dq_in; vram_ack <= vram_req; end
                A_VRAM_SPRITE: vram_sprite_q[15:0] <= dq_in;
                A_PCM: pcm_q[15:0] <= dq_in;
                default: ;
            endcase
        end

        if (phase == 7 && !a_write) begin
            if (a_port == A_VRAM_SPRITE) begin
                vram_sprite_q[31:16] <= dq_in;
                vram_ack <= vram_req;
            end
            if (a_port == A_PCM) begin
                pcm_q[31:16] <= dq_in;
                pcm_ack <= pcm_req;
            end
        end

        if (!b_write && phase == 1) begin
            if (b_port == B_TRANSFER) begin
                sprite_tr_q <= dq_in;
                sprite_valid <= sprite_cs;
            end
            if (b_port == B_SPRITE) sprite_q[15:0] <= dq_in;
        end
        if (!b_write && phase == 2 && b_port == B_SPRITE)
            sprite_q[31:16] <= dq_in;
    end
end

endmodule
