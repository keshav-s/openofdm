`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: Chiral Systems
// Engineer: Keshav
//
// Testbench: dot11_tb
// Description:
//   Complete 802.11a/g/n receiver testbench with selectable operation modes.
//   By default runs full top-level receiver (dot11).
//   If TB_PD_SS_ONLY is defined, tests only the packet detection path
//   consisting of power_trigger → sync_short → phase.
//
// Modes:
//   Default          - Full top-level receiver (dot11)
//   TB_PD_SS_ONLY=1  - Packet detection only (power_trigger + sync_short)
//
// Output:
//   Dumps simulation waveforms to dot11_tb.vcd
//   Writes textual debug log to sim_output.txt
//////////////////////////////////////////////////////////////////////////////////

// -----------------------------------------------------------------------------
// Configuration Macros
// -----------------------------------------------------------------------------
// Uncomment to simulate only packet detection chain
`define TB_PD_SS_ONLY
`include "common_defs.v"
`define SAMPLE_FILE "/home/keshav/sources/owifi/openofdm/testing_inputs/simulated/ht_mcs7_gi0_aggr0_len14_pre100_post200_openwifi.txt"

module dot11_tb;
    `include "common_params.v"

  // ---------------------------------------------------------------------------
  // Clocks, reset, enables
  // ---------------------------------------------------------------------------
  reg clock  = 0;
  reg reset  = 1;
  reg enable = 0;

  // 100 MHz
  always #5 clock = ~clock;

  // ---------------------------------------------------------------------------
  // Sample feeder (I/Q text file -> {I,Q} packed into sample_in)
  // ---------------------------------------------------------------------------
  reg  [31:0] sample_in;
  reg         sample_in_strobe = 0;
  reg  [15:0] rssi_half_db = 0;

  integer file_i, file_q, file_rssi_half_db, iq_sample_file;
  integer clk_count = 0;
  integer addr      = 0;

  // ---------------------------------------------------------------------------
  // Output logging / VCD
  // ---------------------------------------------------------------------------
  integer outfile;

  initial begin
    $display("---- dot11_tb: start ----");
    $dumpfile("dot11_tb.vcd");
    $dumpvars(0, dot11_tb);

    outfile         = $fopen("sim_output.txt", "w");
    iq_sample_file  = $fopen(`SAMPLE_FILE, "r");

    // bring system out of reset
    #100 reset = 0;
    enable = 1;

    // stop after a while (adjust as needed)
    #1000000;
    $fclose(outfile);
    $display("---- dot11_tb: end ----");
    $finish;
  end

  // 20 Msps feeder (one sample pair every 5 clocks at 100 MHz)
  always @(posedge clock) begin
    if (reset) begin
      clk_count         <= 0;
      sample_in_strobe  <= 0;
      addr              <= 0;
    end else if (enable) begin
      if (clk_count == 4) begin
        sample_in_strobe <= 1'b1;

        // Try "I Q RSSI" first; fall back to "I Q"
        if ($fscanf(iq_sample_file, "%d %d %d",
                    file_i, file_q, file_rssi_half_db) != 3)
          rssi_half_db <= 16'd0;
        else
          rssi_half_db <= file_rssi_half_db[15:0];

        // Pack Q in [15:0], I in [31:16] (matches OpenOFDM convention)
        sample_in[15:0]  <= file_q[15:0];
        sample_in[31:16] <= file_i[15:0];

        addr      <= addr + 1;
        clk_count <= 0;
      end else begin
        sample_in_strobe <= 1'b0;
        clk_count        <= clk_count + 1;
      end
    end
  end

// ============================================================================
// MODE A: Packet-detection slice only
// ============================================================================
`ifdef TB_PD_SS_ONLY

  // -----------------------------
  // Setting-bus shim (writes SRs)
  // -----------------------------
  // OpenOFDM uses set_* bus for config (thresholds, plateau, etc.)
  // You can adjust these addresses/values per docs.
  // SR_POWER_THRES (ex: 3), SR_POWER_WINDOW (4), SR_SKIP_SAMPLE (5), SR_MIN_PLATEAU (6)
  // Docs: openofdm readthedocs "Detection" & "Settings".
  reg        set_stb   = 0;
  reg [7:0]  set_addr  = 0;
  reg [31:0] set_data  = 0;

  task automatic write_sr(input [7:0] a, input [31:0] d);
  begin
    @(posedge clock);
    set_addr <= a;
    set_data <= d;
    set_stb  <= 1'b1;
    @(posedge clock);
    set_stb  <= 1'b0;
  end
  endtask

  initial begin
    // wait until out of reset
    @(negedge reset);
    // Configure typical PD knobs (tune to taste)
    write_sr(8'd3,  32'd100);    // SR_POWER_THRES
    write_sr(8'd4,  32'd80);     // SR_POWER_WINDOW
    write_sr(8'd5,  32'd0);      // SR_SKIP_SAMPLE
    write_sr(8'd6,  32'd100);     // SR_MIN_PLATEAU for sync_short
  end

  // -----------------------------
  // power_trigger
  // -----------------------------
  wire power_trigger_wire;

  power_trigger power_trigger_inst (
    .clock             (clock),
    .enable            (enable),
    .reset             (reset),

    .set_stb           (set_stb),
    .set_addr          (set_addr),
    .set_data          (set_data),

    .sample_in         (sample_in),
    .sample_in_strobe  (sample_in_strobe),

    .trigger           (power_trigger_wire)
  );

  // Detect rising edge of trigger for logging
  reg power_trigger_d = 0;
  always @(posedge clock) begin
    power_trigger_d <= power_trigger_wire;
    if (enable && ~power_trigger_d && power_trigger_wire)
      $fwrite(outfile, "[%0t] power_trigger: RISE\n", $time);
  end
  // -----------------------------
  // sync_short
  // -----------------------------
  reg  [31:0] min_plateau_tb   = 32'd24; // You can tweak live in sim
  reg         threshold_scale  = 1'b0;   // Set per your RTL meaning (0/1)
  reg         demod_is_ongoing = 1'b0;   // PD-only: hold low

  wire short_preamble_detected;

  sync_short sync_short_inst (
    .clock                  (clock),
    .reset                  (reset),
    .enable                 (enable & power_trigger_wire),

    .min_plateau            (min_plateau_tb),
    .threshold_scale        (threshold_scale),

    .sample_in              (sample_in),
    .sample_in_strobe       (sample_in_strobe),

    .demod_is_ongoing       (demod_is_ongoing),
    .short_preamble_detected(short_preamble_detected)
  );

  // Log short preamble detections
  always @(posedge clock) begin
    if (short_preamble_detected)
      $fwrite(outfile, "[%0t] sync_short: SHORT_PREAMBLE_DETECTED\n", $time);
  end

// ============================================================================
// MODE B: Full receiver (default)
// ============================================================================
`else

  // Minimal set of top-level I/Os from dot11.v for simulation
  wire [31:0] sample_out;
  wire        sample_out_strobe;
  wire [7:0]  byte_out;
  wire        byte_out_strobe;
  wire [31:0] frame_info;
  wire        frame_info_valid;
  wire [15:0] length_out;
  wire        length_valid;

  // Setting bus (reuse the same writes used above)
  reg        set_stb   = 0;
  reg [7:0]  set_addr  = 0;
  reg [31:0] set_data  = 0;

  initial begin
    @(negedge reset);
    // Same baseline settings
    write_sr(8'd3,  32'd4000);  // SR_POWER_THRES
    write_sr(8'd4,  32'd80);    // SR_POWER_WINDOW
    write_sr(8'd5,  32'd0);     // SR_SKIP_SAMPLE
    write_sr(8'd6,  32'd24);    // SR_MIN_PLATEAU
  end

  // dot11 top-level (OpenOFDM)
  dot11 dut (
    .clock               (clock),
    .enable              (enable),
    .reset               (reset),

    .set_stb             (set_stb),
    .set_addr            (set_addr),
    .set_data            (set_data),

    .sample_in           (sample_in),
    .sample_in_strobe    (sample_in_strobe),

    .sample_out          (sample_out),
    .sample_out_strobe   (sample_out_strobe),

    .byte_out            (byte_out),
    .byte_out_strobe     (byte_out_strobe),

    .frame_info          (frame_info),
    .frame_info_valid    (frame_info_valid),

    .length_out          (length_out),
    .length_valid        (length_valid),

    .rssi_half_db        (rssi_half_db)
  );

  // Log a few useful observables from the full chain
  always @(posedge clock) begin
    if (byte_out_strobe)
      $fwrite(outfile, "[%0t] BYTE_OUT: %02x\n", $time, byte_out);
    if (frame_info_valid)
      $fwrite(outfile, "[%0t] FRAME_INFO: %08x\n", $time, frame_info);
    if (length_valid)
      $fwrite(outfile, "[%0t] LENGTH_OUT: %0d\n", $time, length_out);
  end

`endif

endmodule
