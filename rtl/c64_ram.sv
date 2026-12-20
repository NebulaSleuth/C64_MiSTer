//
// c64_ram.sv
//
// The C64's 64 KB of RAM in block RAM, for the fast CPU (u64turbo.vhd).
//
// Before, C64 RAM was SDRAM $0000000-$000FFFF, reached in the core's SDRAM
// slots.  A CPU there can make at most four accesses a C64 cycle (the old
// 2x-4x turbo).  Here the RAM is a true dual-port block RAM:
//
//   port A: the fast CPU's own accesses (fpga64_sid_iec.vhd, fram_*), one
//           every clk32 clock at most: port A runs on clk64, so it takes
//           the address in the middle of the CPU's clock and its byte is
//           there at the clock's end;
//   port B: everything that went to C64 RAM through the SDRAM before: the
//           SDRAM controller's main port is watched, and an access there with
//           an address under $0010000 (after the cartridge's mapping) is
//           served here: m_dout gives this block's byte, not the SDRAM's (the
//           SDRAM still does the access, its copy is never read: c64.sv).
//           That is the VIC-II's
//           reads, the CPU's bus cycles, the REU's C64 side, the loader (PRG
//           injection, erasing) and the "Clear RAM" fill.  VIC-X's DMA reaches
//           C64 RAM through its own port (vx_*, C64_BASE = 0): those requests
//           come here too.
//
// Main port: its requests start in a slot's first state with ce high (the
// SDRAM controller takes them there); this block does the access in the
// clock ce is high and keeps the byte read, so dout holds it from the next
// clock until the next access, as the SDRAM controller's dout does.  The
// core reads dout at the slot's end.
//
// VIC-X port: the same protocol as sdram_vicx.vhd (hold vx_req until
// vx_ack; a read returns its 8-byte block when vx_rvalid; a write writes the
// bytes vx_be selects of the word at vx_addr).  A read is eight reads of
// port B on clocks the main port leaves it free.  VIC-X keeps up to two
// reads in flight and takes their data in order, so a read here is taken
// only with no SDRAM read in flight, and no VIC-X request reaches the SDRAM
// while a read here runs.
//
// This source file is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by the
// Free Software Foundation, either version 3 of the License, or (at your
// option) any later version.
//

module c64_ram
(
	input             clk,

	// port A: the fast CPU, on its own clock (clk64: an access takes the
	// address half a clk32 cycle after the CPU puts it out)
	input             a_clk,
	input      [15:0] a_addr,
	input             a_we,
	input       [7:0] a_din,
	output reg  [7:0] a_q,

	// the SDRAM controller's main port, as the core drives it
	input      [24:0] m_addr,
	input             m_ce,
	input             m_we,
	input       [7:0] m_din,
	output            m_hit,        // C64 RAM: this access is served here
	input       [7:0] sd_dout,      // the SDRAM controller's dout
	output      [7:0] m_dout,       // dout for the core

	// VIC-X's port, from VIC-X
	input             vx_req,
	input             vx_we,
	input      [24:0] vx_addr,
	input      [15:0] vx_din,
	input       [1:0] vx_be,
	output            vx_ack,
	output     [63:0] vx_rdata,
	output            vx_rvalid,

	// VIC-X's port, to the SDRAM controller
	output            sd_vx_req,
	input             sd_vx_ack,
	input      [63:0] sd_vx_rdata,
	input             sd_vx_rvalid
);

(* ramstyle = "no_rw_check, M10K" *) reg [7:0] ram[65536];

// ---- port B ------------------------------------------------------------------

reg  [15:0] b_addr;
reg         b_we;
reg   [7:0] b_din;
reg   [7:0] b_q;

always @(posedge a_clk) begin
	if (a_we) ram[a_addr] <= a_din;
	a_q <= ram[a_addr];
end

always @(posedge clk) begin
	if (b_we) ram[b_addr] <= b_din;
	b_q <= ram[b_addr];
end

// ---- main port ---------------------------------------------------------------

assign m_hit = ~|m_addr[24:16];
wire   m_acc = m_ce & m_hit;

reg       m_sel = 0;     // the last access was here
reg       m_rd_d = 0;    // ... a read, its byte in b_q now
reg [7:0] m_q;

always @(posedge clk) begin
	m_rd_d <= m_acc & ~m_we;
	if (m_ce) m_sel <= m_hit;
	if (m_rd_d) m_q <= b_q;
end

assign m_dout = ~m_sel ? sd_dout : m_rd_d ? b_q : m_q;

// ---- VIC-X port --------------------------------------------------------------

wire       vx_hit = ~|vx_addr[24:16];

reg        c_busy = 0;
reg        c_we;
reg [15:0] c_addr;
reg [15:0] c_din;
reg  [1:0] c_be;
reg  [3:0] c_n;          // next byte to read, or 0/1 the byte to write
reg        c_iss = 0;    // a read of port B was made for VIC-X last clock
reg  [2:0] c_iss_n;
reg        c_ack = 0;
reg        c_rvalid = 0;
reg [63:0] c_rdata;
reg  [1:0] sd_rd = 0;    // VIC-X's SDRAM reads in flight

// VIC-X's SDRAM reads in flight (each ack and rvalid is seen by one clock)
always @(posedge clk) begin
	case ({sd_vx_ack & sd_vx_req & ~vx_we, sd_vx_rvalid})
		2'b10: sd_rd <= sd_rd + 1'd1;
		2'b01: if (sd_rd) sd_rd <= sd_rd - 1'd1;
		default:;
	endcase
end

assign sd_vx_req = vx_req & ~vx_hit & ~(c_busy & ~c_we);
assign vx_ack    = sd_vx_ack | c_ack;
assign vx_rvalid = sd_vx_rvalid | c_rvalid;
assign vx_rdata  = c_rvalid ? c_rdata : sd_vx_rdata;

// port B: the main port first, then VIC-X's access
always @(*) begin
	b_addr = m_addr[15:0];
	b_we   = m_we;
	b_din  = m_din;
	if (~m_acc) begin
		b_we = 0;
		if (c_busy & c_we) begin
			b_addr = {c_addr[15:1], c_n[0]};
			b_we   = c_n[0] ? c_be[1] : c_be[0];
			b_din  = c_n[0] ? c_din[15:8] : c_din[7:0];
		end
		else begin
			b_addr = {c_addr[15:3], c_n[2:0]};
		end
	end
end

wire c_go = c_busy & ~m_acc;

always @(posedge clk) begin
	c_ack <= 0;
	c_rvalid <= 0;

	// a byte read for VIC-X last clock
	c_iss <= 0;
	if (c_iss) begin
		c_rdata[8*c_iss_n +: 8] <= b_q;
		if (c_iss_n == 3'd7) begin
			c_rvalid <= 1;
			c_busy <= 0;
		end
	end

	if (c_go) begin
		if (c_we) begin
			c_n <= c_n + 1'd1;
			if (c_n[0]) c_busy <= 0;
		end
		else if (~c_n[3]) begin
			c_iss <= 1;
			c_iss_n <= c_n[2:0];
			c_n <= c_n + 1'd1;
		end
	end

	// a new request: a write at once, a read with no SDRAM read in flight
	if (~c_busy & ~c_ack & vx_req & vx_hit & (vx_we | ~|sd_rd)) begin
		c_busy <= 1;
		c_ack <= 1;
		c_we <= vx_we;
		c_addr <= vx_addr[15:0];
		c_din <= vx_din;
		c_be <= vx_be;
		c_n <= 0;
	end
end

endmodule
