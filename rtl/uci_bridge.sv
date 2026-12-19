//
// uci_bridge.sv
//
// The C64 Ultimate's command interface (UCI) for the C64X core, with the
// MiSTer's Linux side as the Ultimate's firmware.
//
// C64 side: the registers at $DF1C-$DF1F, as the Ultimate's gateware has them
// (1541ultimate, fpga/io/command_interface/vhdl_source/command_protocol.vhd):
//
//   $DF1C  read: status        bit 7 response data available
//                              bit 6 status data available
//                              bits 5-4 state: 00 idle, 01 busy,
//                                       10 last data, 11 more data
//                              bit 3 error (a push while not idle)
//                              bit 2 abort asked, bit 1 data accepted,
//                              bit 0 new command (both cleared by Linux)
//          write: control      bit 0 push the command, bit 1 data
//                              accepted, bit 2 abort, bit 3 clear error
//   $DF1D  write: command byte; read: $C9 (the interface's ID)
//   $DF1E  read: response byte ($00 when none)
//   $DF1F  read: status byte ($00 when none)
//
// A 2 KB buffer holds the command (0-895), the response (896-1791) and the
// status (1792-2047), as on the Ultimate.  A read's value is taken at the
// start of the access (iof's rising edge); what an access does (a write,
// a read's step to the next byte) is done when the CPU takes the bus cycle
// (cpu_done), so a bus cycle that runs again, the CPU held, counts once.
//
// Linux side, through DDR3 at byte address 0x30800000 (BASE; the drives use
// 0x30000000-0x303FFFFF), 64-bit little-endian words:
//
//   BASE+0x000  core -> Linux header, one word:
//                 [7:0]   the status register ($DF1C)
//                 [15:8]  command number: +1 for every pushed command
//                 [26:16] the command's length
//                 [31:27] accesses that started again before the CPU took
//                         them (a count that stops at 31)
//                 [47:32] the last Linux instruction done (its number)
//                 [55:48] C64 resets seen
//                 [63:56] $C9
//               written after the command bytes, and again whenever any
//               of it changes
//   BASE+0x040  Linux -> core instruction, five words (the core reads them
//               every 8 us):
//                 word 0 [15:0] number, [31:16] its complement (the core
//                        takes the instruction when they match and the
//                        number is new; Linux writes word 0 last)
//                 word 1 [7:0] what: 1 handshake (and reply), 2 REU copy
//                        [15:8] handshake bits, the firmware's
//                        CMD_IF_HANDSHAKE_OUT: bit 0 command taken (the
//                        command buffer is free again), 1 next data taken,
//                        2 abort taken, 4 reply ready (5: more to come),
//                        7 back to idle
//                        [26:16] response length, [39:32] status length
//                 word 2 [23:0] REU copy: the REU address
//                 word 3 [24:0] REU copy: the length
//                 word 4 [31:0] heartbeat: Linux changes it every 100 ms;
//                        the registers are there only while it changes
//   BASE+0x100  the command, as the C64 wrote it
//   BASE+0x800  the response (Linux writes it)
//   BASE+0xC00  the status (Linux writes it)
//   BASE+0x10000  REU copy data: the copy takes it from here into the REU
//               at one byte a loader slot (about 1.7 MB a second)
//
// This source file is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by the
// Free Software Foundation, either version 3 of the License, or (at your
// option) any later version.
//

module uci_bridge
(
	input             clk,
	input             reset,          // the C64's reset
	input             enable,         // OSD: Command interface On

	// the CPU's I/O 2 accesses
	input             iof,            // $DFxx, in the CPU's bus cycle
	input             cpu_done,       // the CPU's bus cycle ends, taken
	input       [7:0] addr,           // the CPU's address, bits 7-0
	input             we,
	input       [7:0] din,
	output            oe,             // $DF1C-$DF1F is here: dout
	output reg  [7:0] dout,

	// DDR3 (the MiSTer's DDRAM port, through an arbiter)
	input             ddr_busy,
	output reg  [7:0] ddr_burstcnt,
	output reg [28:0] ddr_addr,
	input      [63:0] ddr_dout,
	input             ddr_dout_ready,
	output reg        ddr_rd,
	output reg        ddr_we,
	output reg [63:0] ddr_din,
	output reg  [7:0] ddr_be,

	// REU writes, in the loader's SDRAM slot
	output reg        reu_req,
	output reg [23:0] reu_addr,
	output reg  [7:0] reu_data,
	input             reu_ack,        // the byte is written: the next one

	output            active          // an REU copy runs
);

localparam [28:0] BASE_W  = 29'h06100000;    // byte 0x30800000
localparam [28:0] C2L_W   = BASE_W + 29'd0;
localparam [28:0] L2C_W   = BASE_W + 29'd8;
localparam [28:0] CMD_W   = BASE_W + 29'd32;
localparam [28:0] RESP_W  = BASE_W + 29'd256;
localparam [28:0] STAT_W  = BASE_W + 29'd384;
localparam [28:0] STAGE_W = BASE_W + 29'd8192;

localparam [10:0] CMD_BASE  = 11'd0;
localparam [10:0] CMD_END   = 11'd895;
localparam [10:0] RESP_BASE = 11'd896;
localparam [10:0] RESP_END  = 11'd1791;
localparam [10:0] STAT_BASE = 11'd1792;
localparam [10:0] STAT_END  = 11'd2047;

// ---- the buffer ---------------------------------------------------------------

(* ramstyle = "no_rw_check, M10K" *) reg [7:0] buffer[2048];

reg  [10:0] a_addr;
reg         a_we;
reg   [7:0] a_q;
reg  [10:0] b_addr;
reg         b_we;
reg   [7:0] b_din;
reg   [7:0] b_q;

always @(posedge clk) begin
	if (a_we) buffer[a_addr] <= p_din;
	a_q <= buffer[a_addr];
end

always @(posedge clk) begin
	if (b_we) buffer[b_addr] <= b_din;
	b_q <= buffer[b_addr];
end

// ---- the registers ------------------------------------------------------------

reg  [10:0] cmd_ptr   = CMD_BASE;
reg  [10:0] resp_ptr  = RESP_BASE;
reg  [10:0] stat_ptr  = STAT_BASE;
reg  [10:0] resp_len  = 0;
reg   [7:0] stat_len  = 0;
reg   [1:0] state     = 0;
reg         err       = 0;
reg   [2:0] hs_in     = 0;
reg         resp_valid = 0;
reg         stat_valid = 0;

wire  [7:0] slot_status = {resp_valid, stat_valid, state, err, hs_in};

reg         alive = 0;
wire        sel   = enable & alive & (addr[7:2] == 6'b000111);
assign      oe    = iof & sel;

reg         old_acc = 0;
wire        acc     = oe & ~old_acc;      // an access starts

// the access under way, done when the CPU takes it
reg         p_on = 0;
reg   [1:0] p_reg;
reg         p_we;
reg   [7:0] p_din;
reg   [4:0] repeats = 0;
wire        done    = cpu_done & p_on;
wire        cmd_wr  = done & p_we & (p_reg == 2'd1);

// the next response and status bytes, read ahead through port A
reg   [7:0] resp_q, stat_q;
reg         pf = 0, pf_d = 0, a_rd_d = 0;

always @(*) begin
	a_we   = cmd_wr;
	a_addr = cmd_wr ? cmd_ptr : pf ? stat_ptr : resp_ptr;
end

// the engine's handshake (in E_APPLY, in a clock where no access starts)
wire        apply;
wire  [7:0] apply_hs;
wire [10:0] apply_rlen;
wire  [7:0] apply_slen;

reg   [7:0] cmd_seq   = 0;
reg  [10:0] cmd_len   = 0;
reg         cmd_new   = 0;               // pushed, its bytes not yet in DDR
reg         cmd_taken = 0;               // the engine has started copying it
reg   [7:0] reset_cnt = 0;
reg         old_reset = 0;

always @(posedge clk) begin
	old_acc <= oe;

	// read ahead: alternately the response and the status byte
	pf     <= ~pf;
	pf_d   <= pf;
	a_rd_d <= ~cmd_wr;
	if (a_rd_d) begin
		if (pf_d) stat_q <= a_q;
		else      resp_q <= a_q;
	end

	resp_valid <= (resp_ptr - RESP_BASE) < resp_len && state[1] && !hs_in[2];
	stat_valid <= (stat_ptr - STAT_BASE) < {3'b000, stat_len} && state[1] && !hs_in[2];

	if (cmd_taken) cmd_new <= 0;

	// an access starts: a read's value now
	if (acc) begin
		if (p_on && repeats != 5'd31) repeats <= repeats + 1'd1;
		p_on  <= 1;
		p_reg <= addr[1:0];
		p_we  <= we;
		p_din <= din;
		if (~we) begin
			case (addr[1:0])
				2'd0: dout <= slot_status;
				2'd1: dout <= 8'hC9;
				2'd2: dout <= resp_valid ? resp_q : 8'h00;
				2'd3: dout <= stat_valid ? stat_q : 8'h00;
			endcase
		end
	end

	// ... and is done
	if (done) begin
		p_on <= 0;
		if (p_we) begin
			case (p_reg)
				2'd1: if (cmd_ptr != CMD_END) cmd_ptr <= cmd_ptr + 1'd1;
				2'd0: begin
					if (p_din[3]) err <= 0;
					if (p_din[0]) begin
						if (state == 2'd0) begin
							state    <= 2'd1;
							hs_in[0] <= 1;
							cmd_seq  <= cmd_seq + 1'd1;
							cmd_len  <= cmd_ptr - CMD_BASE;
							cmd_new  <= 1;
						end
						else err <= 1;
					end
					if (p_din[1] && state[1]) begin
						hs_in[1] <= state[0];
						state[1] <= 0;
					end
					// abort: when idle, done here and now (the Ultimate's
					// firmware does it in microseconds, before the C64 can
					// write the next command's first byte; Linux would be
					// too late); else Linux ends the command (hs_in[2])
					if (p_din[2]) begin
						if (state == 2'd0 && !p_din[0]) cmd_ptr <= CMD_BASE;
						else hs_in[2] <= 1;
					end
				end
				default: ;
			endcase
		end
		else begin
			case (p_reg)
				2'd2: if (resp_ptr != RESP_END) resp_ptr <= resp_ptr + 1'd1;
				2'd3: if (stat_ptr != STAT_END) stat_ptr <= stat_ptr + 1'd1;
				default: ;
			endcase
		end
	end

	// the firmware's handshake writes, in its order
	if (apply) begin
		resp_len <= apply_rlen;
		stat_len <= apply_slen;
		if (apply_hs[0]) begin
			hs_in[0] <= 0;
			cmd_ptr  <= CMD_BASE;
		end
		if (apply_hs[1]) hs_in[1] <= 0;
		if (apply_hs[2]) hs_in[2] <= 0;
		if (apply_hs[4]) begin
			state    <= {1'b1, apply_hs[5]};
			resp_ptr <= RESP_BASE;
			stat_ptr <= STAT_BASE;
		end
		if (apply_hs[7]) begin
			state    <= 2'd0;
			resp_ptr <= RESP_BASE;
			stat_ptr <= STAT_BASE;
		end
	end

	old_reset <= reset;
	if (reset) begin
		cmd_ptr  <= CMD_BASE;
		resp_ptr <= RESP_BASE;
		stat_ptr <= STAT_BASE;
		resp_len <= 0;
		stat_len <= 0;
		state    <= 0;
		err      <= 0;
		hs_in    <= 0;
		cmd_new  <= 0;
		p_on     <= 0;
		if (~old_reset) reset_cnt <= reset_cnt + 1'd1;
	end
end

// ---- the engine: the buffer and the registers to and from DDR -----------------

localparam E_IDLE     = 4'd0;
localparam E_CMD_RD   = 4'd1;     // eight command bytes from the buffer
localparam E_CMD_WR   = 4'd2;     // ... as a word to DDR
localparam E_HDR      = 4'd3;     // the header to DDR
localparam E_POLL     = 4'd4;     // Linux's instruction from DDR
localparam E_POLL_W   = 4'd5;
localparam E_RPL_RD   = 4'd6;     // a response or status word from DDR
localparam E_RPL_W    = 4'd7;
localparam E_RPL_BUF  = 4'd8;     // ... into the buffer, a byte a clock
localparam E_APPLY    = 4'd9;
localparam E_CPY_RD   = 4'd10;    // an REU copy word from DDR
localparam E_CPY_W    = 4'd11;
localparam E_CPY_OUT  = 4'd12;    // ... to the REU, a byte a slot

reg   [3:0] e_state = E_IDLE;
reg  [63:0] l2c[5];
reg   [7:0] poll_t  = 0;
reg  [63:0] hdr_done = 0;          // the header as last written
reg  [15:0] ack_seq  = 0;
reg  [63:0] word;
reg   [3:0] k;                     // byte in the word
reg   [6:0] w;                     // word number
reg   [6:0] n_w;                   // words to do
reg   [2:0] l_i;                   // instruction word being read
reg  [31:0] hb_last  = 0;
reg  [26:0] alive_t  = 0;
reg         rpl_stat;              // copying the status (else the response)
reg  [24:0] cpy_pos, cpy_len;
reg  [23:0] cpy_base;

wire [63:0] hdr_now = {8'hC9, reset_cnt, ack_seq, repeats, cmd_len, cmd_seq, slot_status};

assign active = (e_state >= E_CPY_RD);

wire [15:0] l_seq   = l2c[0][15:0];
wire [15:0] l_nseq  = l2c[0][31:16];
wire  [7:0] l_op    = l2c[1][7:0];
wire  [7:0] l_hs    = l2c[1][15:8];
wire [10:0] l_rlen  = l2c[1][26:16];
wire  [7:0] l_slen  = l2c[1][39:32];

assign apply      = (e_state == E_APPLY) && ~done && (l_op == 8'd1);
assign apply_hs   = l_hs;
assign apply_rlen = l_hs[4] ? l_rlen : resp_len;
assign apply_slen = l_hs[4] ? l_slen : stat_len;

always @(posedge clk) begin
	b_we      <= 0;
	cmd_taken <= 0;

	if (ddr_rd & ~ddr_busy) ddr_rd <= 0;
	if (ddr_we & ~ddr_busy) ddr_we <= 0;

	if (alive_t != 0) alive_t <= alive_t - 1'd1;
	alive <= (alive_t != 0);

	if (reu_ack) reu_req <= 0;

	case (e_state)
		E_IDLE: if (~ddr_rd & ~ddr_we) begin
			poll_t <= poll_t + 1'd1;
			if (cmd_new & ~cmd_taken) begin
				cmd_taken <= 1;
				w   <= 0;
				n_w <= 7'((cmd_len + 11'd7) >> 3);
				k   <= 0;
				b_addr  <= CMD_BASE;
				e_state <= (cmd_len == 0) ? E_HDR : E_CMD_RD;
			end
			else if (hdr_now != hdr_done) begin
				e_state <= E_HDR;
			end
			else if (&poll_t) begin
				ddr_addr     <= L2C_W;
				ddr_burstcnt <= 8'd5;
				ddr_rd       <= 1;
				l_i          <= 0;
				e_state      <= E_POLL_W;
			end
		end

		// eight bytes: address k at clock k, its byte at clock k + 1
		E_CMD_RD: begin
			k <= k + 1'd1;
			b_addr <= CMD_BASE + {w, 3'b000} + 11'(k) + 1'd1;
			if (k != 0) word[{k[2:0] - 3'd1, 3'b000} +: 8] <= b_q;
			if (k == 4'd8) begin
				word[63:56] <= b_q;
				e_state <= E_CMD_WR;
			end
		end

		E_CMD_WR: if (~ddr_we) begin
			ddr_addr     <= CMD_W + w;
			ddr_burstcnt <= 8'd1;
			ddr_din      <= word;
			ddr_be       <= 8'hFF;
			ddr_we       <= 1;
			w <= w + 1'd1;
			k <= 0;
			b_addr <= CMD_BASE + {w + 1'd1, 3'b000};
			e_state <= (w + 1'd1 == n_w) ? E_HDR : E_CMD_RD;
		end

		E_HDR: if (~ddr_we) begin
			ddr_addr     <= C2L_W;
			ddr_burstcnt <= 8'd1;
			ddr_din      <= hdr_now;
			ddr_be       <= 8'hFF;
			ddr_we       <= 1;
			hdr_done     <= hdr_now;
			e_state      <= E_IDLE;
		end

		E_POLL_W: if (ddr_dout_ready) begin
			l2c[l_i] <= ddr_dout;
			l_i <= l_i + 1'd1;
			if (l_i == 3'd4) e_state <= E_POLL;
		end

		E_POLL: begin
			e_state <= E_IDLE;
			hb_last <= l2c[4][31:0];
			if (l2c[4][31:0] != hb_last) alive_t <= '1;
			// (only from a live Linux side: DDR can hold an old session's
			// instruction when the core starts)
			if (alive && l_seq == ~l_nseq && l_seq != ack_seq) begin
				if (l_op == 8'd1) begin
					rpl_stat <= 0;
					w   <= 0;
					n_w <= 7'((l_rlen + 11'd7) >> 3);
					if (l_hs[4] && l_rlen != 0) e_state <= E_RPL_RD;
					else if (l_hs[4] && l_slen != 0) begin
						rpl_stat <= 1;
						n_w <= 7'(({3'b000, l_slen} + 11'd7) >> 3);
						e_state <= E_RPL_RD;
					end
					else e_state <= E_APPLY;
				end
				else if (l_op == 8'd2) begin
					cpy_base <= l2c[2][23:0];
					cpy_len  <= l2c[3][24:0];
					cpy_pos  <= 0;
					e_state  <= (l2c[3][24:0] == 0) ? E_APPLY : E_CPY_RD;
				end
				else ack_seq <= l_seq;
			end
		end

		E_RPL_RD: if (~ddr_rd) begin
			ddr_addr     <= (rpl_stat ? STAT_W : RESP_W) + w;
			ddr_burstcnt <= 8'd1;
			ddr_rd       <= 1;
			e_state      <= E_RPL_W;
		end

		E_RPL_W: if (ddr_dout_ready) begin
			word <= ddr_dout;
			k <= 0;
			e_state <= E_RPL_BUF;
		end

		E_RPL_BUF: begin
			b_we   <= 1;
			b_addr <= (rpl_stat ? STAT_BASE : RESP_BASE) + {w, 3'b000} + 11'(k);
			b_din  <= word[{k[2:0], 3'b000} +: 8];
			k <= k + 1'd1;
			if (k == 4'd7) begin
				w <= w + 1'd1;
				if (w + 1'd1 != n_w) e_state <= E_RPL_RD;
				else if (~rpl_stat && l_slen != 0) begin
					rpl_stat <= 1;
					w   <= 0;
					n_w <= 7'(({3'b000, l_slen} + 11'd7) >> 3);
					e_state <= E_RPL_RD;
				end
				else e_state <= E_APPLY;
			end
		end

		// the handshake: not in a clock where a C64 access is done
		E_APPLY: if (~done) begin              // (apply: the registers, this clock)
			ack_seq <= l_seq;
			e_state <= E_IDLE;
		end

		E_CPY_RD: if (~ddr_rd) begin
			ddr_addr     <= STAGE_W + 29'(cpy_pos[24:3]);
			ddr_burstcnt <= 8'd1;
			ddr_rd       <= 1;
			e_state      <= E_CPY_W;
		end

		E_CPY_W: if (ddr_dout_ready) begin
			word <= ddr_dout;
			e_state <= E_CPY_OUT;
		end

		E_CPY_OUT: if (~reu_req & ~reu_ack) begin
			if (cpy_pos == cpy_len) e_state <= E_APPLY;
			else begin
				reu_req  <= 1;
				reu_addr <= cpy_base + cpy_pos[23:0];
				reu_data <= word[{cpy_pos[2:0], 3'b000} +: 8];
				cpy_pos  <= cpy_pos + 1'd1;
				if (cpy_pos[2:0] == 3'd7) e_state <= E_CPY_RD;
			end
		end

		default: e_state <= E_IDLE;
	endcase
end

endmodule
