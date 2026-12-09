`timescale 1ns/1ps

module sdram_tb;
    reg clk = 0;
    always #5.208 clk = ~clk;
    // Include propagation of the forwarded clock to the SDRAM pin.
    reg sdram_clk = 0;
    always @(clk) sdram_clk <= #7.057 clk;
    reg clk_capture = 0;
    always @(clk) clk_capture <= #5.859 clk;

    reg reset = 1, blank = 0;
    wire ready;
    wire [11:0] SDRAM_A;
    wire [1:0] SDRAM_BA;
    wire [15:0] SDRAM_DQ;
    wire SDRAM_nCS, SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE, SDRAM_DQMH, SDRAM_DQML, SDRAM_CKE;

    reg boot_req = 0;
    wire boot_ack;
    reg [21:0] boot_addr;
    reg [15:0] boot_data;
    reg cpu_cs = 0;
    reg [21:0] cpu_addr;
    reg [1:0] cpu_ds;
    reg [15:0] cpu_d;
    wire [15:0] cpu_q;
    wire cpu_valid;
    reg z80_cs = 0, z80_we;
    reg [15:0] z80_addr;
    reg [7:0] z80_d;
    wire [15:0] z80_q;
    wire z80_valid;
    reg fix_cs = 0;
    reg [16:0] fix_addr;
    wire [15:0] fix_q;
    reg lo_req = 0;
    wire lo_ack;
    reg [14:0] lo_addr;
    wire [15:0] lo_q;
    reg vram_req = 0, vram_cpu, vram_we;
    reg [14:0] vram_addr;
    reg [15:0] vram_d;
    wire vram_ack;
    wire [15:0] vram_cpu_q;
    wire [31:0] vram_sprite_q;
    reg pcm_req = 0;
    reg [19:2] pcm_addr;
    wire pcm_ack;
    wire [31:0] pcm_q;
    reg sprite_req = 0;
    reg [21:2] sprite_addr;
    wire [31:0] sprite_q;
    reg sprite_cs = 0, sprite_we;
    reg [21:1] sprite_tr_addr;
    reg [1:0] sprite_ds;
    reg [15:0] sprite_d;
    wire [15:0] sprite_tr_q;
    wire sprite_valid;

    calypso_sdram dut (.*);
    mt48lc16m16a2 #(.tAC(6.4), .tHZ(6.4), .tRCD(20), .tRRD(15), .tRP(20)) dram (
        SDRAM_DQ, SDRAM_A, SDRAM_BA, sdram_clk, SDRAM_CKE,
        SDRAM_nCS, SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE, {SDRAM_DQMH, SDRAM_DQML}
    );

    integer refreshes = 0;
    realtime last_refresh;
    always @(posedge sdram_clk) begin
        if ({SDRAM_nCS, SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} == 4'b0001) begin
            if (refreshes == 0 && $realtime < 200_000)
                $fatal(1, "SDRAM initialization wait was too short");
            if (refreshes >= 8 && $realtime - last_refresh > 65_000)
                $fatal(1, "SDRAM refresh interval exceeded 65 us");
            refreshes = refreshes + 1;
            last_refresh = $realtime;
        end
        if (!SDRAM_nCS && !SDRAM_nCAS && !SDRAM_nWE && dram.dq_drive)
            $fatal(1, "SDRAM write overlaps read data on DQ");
    end

    task automatic boot_write(input [21:0] word_addr, input [15:0] value);
        @(negedge clk);
        boot_addr = word_addr;
        boot_data = value;
        boot_req = !boot_req;
        wait (boot_ack == boot_req);
    endtask

    task automatic cpu_access(input [21:0] word_addr, input [1:0] mask, input [15:0] value);
        @(negedge clk);
        cpu_addr = word_addr;
        cpu_ds = mask;
        cpu_d = value;
        cpu_cs = 1;
        wait (cpu_valid);
        if (!mask && cpu_q !== value)
            $fatal(1, "CPU word %h: expected %h, got %h", word_addr, value, cpu_q);
        @(negedge clk);
        cpu_cs = 0;
    endtask

    task automatic sprite_access(input [21:1] word_addr, input [1:0] mask, input [15:0] value);
        @(negedge clk);
        sprite_tr_addr = word_addr;
        sprite_ds = mask;
        sprite_d = value;
        sprite_we = |mask;
        sprite_cs = 1;
        wait (sprite_valid);
        if (!mask && sprite_tr_q !== value)
            $fatal(1, "Sprite word %h: expected %h, got %h", word_addr, value, sprite_tr_q);
        @(negedge clk);
        sprite_cs = 0;
    endtask

    task automatic vram_access(input use_cpu, input write_en, input [14:0] word_addr, input [15:0] value);
        @(negedge clk);
        vram_cpu = use_cpu;
        vram_we = write_en;
        vram_addr = word_addr;
        vram_d = value;
        vram_req = !vram_req;
        wait (vram_ack == vram_req);
    endtask

    initial begin
        repeat (4) @(negedge clk);
        reset = 0;
        wait (ready);
        if (refreshes != 8) $fatal(1, "Expected eight startup refreshes");

        // Distinct values at the ends of each bank and across the bank
        // boundary catch common geometry errors and address aliasing.
        fork
            begin
                boot_write(22'h380000, 16'hb105);
                boot_write(22'h3bffff, 16'h5168);
                boot_write(22'h3e0000, 16'h1001);
                boot_write(22'h3e7fff, 16'h1002);
                cpu_access(22'h200000, 3, 16'h2233);
                cpu_access(22'h2fffff, 3, 16'h4455);
                cpu_access(22'h200000, 1, 16'h0099);
                cpu_access(22'h200000, 0, 16'h2299);
                cpu_access(22'h2fffff, 0, 16'h4455);
            end
            begin
                sprite_access(21'h000000, 3, 16'ha001);
                sprite_access(21'h0fffff, 3, 16'ha002);
                sprite_access(21'h100000, 3, 16'hb001);
                sprite_access(21'h100001, 3, 16'hb002);
                sprite_access(21'h1fffff, 3, 16'hb003);
                sprite_access(21'h000000, 0, 16'ha001);
                sprite_access(21'h0fffff, 0, 16'ha002);
                sprite_access(21'h1fffff, 0, 16'hb003);
                @(negedge clk);
                sprite_addr = 20'h80000;
                sprite_req = !sprite_req;
                wait (sprite_q === 32'hb002_b001);
            end
        join

        // Exercise both bus turnarounds while the two slots overlap.
        fork
            cpu_access(22'h380000, 0, 16'hb105);
            sprite_access(21'h000000, 2, 16'h5500);
        join
        fork
            cpu_access(22'h200000, 2, 16'h2200);
            sprite_access(21'h000000, 0, 16'h5501);
        join
        cpu_access(22'h3bffff, 0, 16'h5168);
        @(negedge clk);
        lo_addr = 15'h7fff;
        lo_req = !lo_req;
        wait (lo_ack == lo_req);
        if (lo_q !== 16'h1002) $fatal(1, "Wrong LO ROM address");

        cpu_access(22'h37fffe, 3, 16'h1234);
        cpu_access(22'h37ffff, 3, 16'h5678);
        @(negedge clk);
        pcm_addr = '1;
        pcm_req = !pcm_req;
        wait (pcm_ack == pcm_req);
        if (pcm_q !== 32'h5678_1234) $fatal(1, "Wrong PCM burst");

        cpu_access(22'h3cffff, 3, 16'hf1f2);
        @(negedge clk);
        fix_addr = 17'h0ffff;
        fix_cs = 1;
        wait (fix_q === 16'hf1f2);
        @(negedge clk);
        fix_cs = 0;

        cpu_access(22'h3d7fff, 3, 16'h789a);
        @(negedge clk);
        z80_addr = 16'hffff;
        z80_we = 1;
        z80_d = 8'hbc;
        z80_cs = 1;
        wait (z80_valid);
        @(negedge clk);
        z80_cs = 0;
        cpu_access(22'h3d7fff, 0, 16'hbc9a);

        vram_access(1, 1, 15'h6ffe, 16'h1122);
        vram_access(1, 1, 15'h6fff, 16'h3344);
        vram_access(0, 0, 15'h6fff, 0);
        if (vram_sprite_q !== 32'h3344_1122) $fatal(1, "Wrong sprite map burst");
        vram_access(1, 0, 15'h6fff, 0);
        if (vram_cpu_q !== 16'h3344) $fatal(1, "Wrong CPU VRAM word");

        repeat (6600) @(negedge clk);
        if (refreshes <= 8) $fatal(1, "Refresh stopped during active video");
        blank = 1;
        repeat (1800) @(negedge clk);
        cpu_access(22'h200000, 0, 16'h2299);
        sprite_access(21'h1fffff, 0, 16'hb003);

        $display("PASS: Calypso 8 MiB SDRAM");
        $finish;
    end

    initial begin
        #350_000;
        $fatal(1, "SDRAM test timed out");
    end
endmodule
