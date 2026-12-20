//
// ddram_arb2.sv
//
// Two masters on the MiSTer's DDRAM port: the drives (0) and the command
// interface's bridge (1).  A master that is not selected, or any master while
// a read burst is under way, sees busy.  Writes are single words.  The
// masters take turns: the arbiter moves to the other one when the selected
// one has nothing to ask.
//
// This source file is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by the
// Free Software Foundation, either version 3 of the License, or (at your
// option) any later version.
//

module ddram_arb2
(
	input             clk,

	input             ddr_busy,
	output      [7:0] ddr_burstcnt,
	output     [28:0] ddr_addr,
	input             ddr_dout_ready,
	output            ddr_rd,
	output            ddr_we,
	output     [63:0] ddr_din,
	output      [7:0] ddr_be,

	output            busy0,
	input       [7:0] burstcnt0,
	input      [28:0] addr0,
	output            ready0,
	input             rd0,
	input             we0,
	input      [63:0] din0,
	input       [7:0] be0,

	output            busy1,
	input       [7:0] burstcnt1,
	input      [28:0] addr1,
	output            ready1,
	input             rd1,
	input             we1,
	input      [63:0] din1,
	input       [7:0] be1
);

reg       sel    = 0;
reg       locked = 0;
reg [7:0] remain = 0;

wire cur_rd = sel ? rd1 : rd0;
wire cur_we = sel ? we1 : we0;

assign ddr_burstcnt = sel ? burstcnt1 : burstcnt0;
assign ddr_addr     = sel ? addr1     : addr0;
assign ddr_din      = sel ? din1      : din0;
assign ddr_be       = sel ? be1       : be0;
assign ddr_rd       = ~locked & cur_rd;
assign ddr_we       = ~locked & cur_we;

assign busy0  =  sel | locked | ddr_busy;
assign busy1  = ~sel | locked | ddr_busy;
assign ready0 = ~sel & locked & ddr_dout_ready;
assign ready1 =  sel & locked & ddr_dout_ready;

always @(posedge clk) begin
	if (~locked) begin
		if (cur_rd & ~ddr_busy) begin
			locked <= 1;
			remain <= ddr_burstcnt;
		end
		else if (~cur_rd & ~cur_we) sel <= ~sel;
	end
	else if (ddr_dout_ready) begin
		remain <= remain - 1'd1;
		if (remain <= 8'd1) locked <= 0;
	end
end

endmodule
