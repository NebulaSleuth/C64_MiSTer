--
-- sdram_vicx.vhd
--
-- SDRAM controller for the C64X core: the MiST controller (sdram.v,
-- Copyright (c) 2013 Till Harbaum <till@harbaum.org>) rewritten in VHDL with
-- a second port for VIC-X's VRAM.
--
-- This source file is free software: you can redistribute it and/or modify
-- it under the terms of the GNU General Public License as published
-- by the Free Software Foundation, either version 3 of the License, or
-- (at your option) any later version.
--
-- This source file is distributed in the hope that it will be useful,
-- but WITHOUT ANY WARRANTY; without even the implied warranty of
-- MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
-- GNU General Public License for more details.
--
-- What is the same as sdram.v: the core's own accesses issue the same
-- commands on the same clocks (ACTIVE, then READ or WRITE with auto
-- precharge two clocks later, burst length 1, CAS latency 2) and read data
-- is taken on the same clock.
--
-- What differs:
--
-- * Byte lanes are packed: byte address bit 0 picks the byte of a 16-bit
--   word (sdram.v used bit 24), so every word holds two consecutive bytes.
--   All users still pass byte addresses and get bytes back.
-- * A C64 cycle is 8 slots of 8 clocks.  The core marks the start of each
--   slot (slot_start) and the slots VIC-X may use (slot_ok).  When such a
--   slot starts with no request from its owner and no refresh, a pending
--   VIC-X request takes it.
-- * A VIC-X read is four single-word READs on consecutive clocks in one
--   open row, then a PRECHARGE: 8 bytes in one slot.  Its words follow each
--   other on the data bus, so each is taken on the falling edge of clk, in
--   the middle of its valid window.
-- * One register (fq) samples the data pins, on every falling edge, so it
--   sits in the pins' input registers and the capture timing is the same
--   in every build.  (With four registers taking the four words straight
--   from the pins, only one could be there; a build whose placement put
--   the others too far away read wrong VIC-X data.)  fq_d takes fq on the
--   next falling edge, so the hop from the pins into the fabric has a whole
--   clock; the rising-edge users take fq_d.  The core's own reads get the
--   sample from the falling edge after e5, inside the valid window, at e7
--   (sdram.v sampled the pins at e6, after the data hold time, relying on
--   the floating bus keeping its value); the core reads dout at the slot's
--   end, e8.
-- * conflict goes high (and stays high) if an owner request starts while a
--   VIC-X access is running: that would mean an owner whose request does
--   not start on a slot boundary, in a slot marked slot_ok.
--
-- Clocks below are rising edges of clk after the slot starts (e0); the chip
-- sees each command half a clock later (sd_clk is the inverted clk).
--   e1 ACTIVE, e3 READ/WRITE (+auto precharge), owner data in dout at e7.
--   VIC-X read: e1 ACTIVE, e3-e6 READ col+0..3, e7 PRECHARGE; words taken on
--   the falling edges after e5, e6, e7 and e8 (in rbuf a clock and a half
--   later, e7-e10); next ACTIVE at e9 at the
--   earliest (tRAS 95 ns, tRP 32 ns, tRC 127 ns at 63 MHz).
--
-- VIC-X port (clk_sys domain, clk_sys = clk / 2, edges on even e): hold
-- vx_req with vx_we/vx_addr/vx_din/vx_be until vx_ack, which one clk_sys
-- edge sees.  A read returns the 8 bytes of the 8-byte-aligned block
-- (vx_addr bits 2-0 ignored) in vx_rdata, byte n in bits 8n+7..8n, valid
-- when vx_rvalid is seen (one clk_sys edge, e12).  A write writes the bytes
-- of the word at vx_addr(24 downto 1) that vx_be selects (bit 0 = even
-- address, data bits 7-0).  vx_addr is an SDRAM byte address: VIC-X reaches
-- VRAM ($0100000), and for its DMA engine C64 RAM ($0000000) and XRAM (the
-- REU's memory, $1000000).
--

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sdram_vicx is
	generic (
		SIM     : boolean := false      -- true: sd_clk is a plain inverted clk
	);
	port (
		-- interface to the SDRAM chip
		sd_addr  : out   std_logic_vector(12 downto 0);
		sd_data  : inout std_logic_vector(15 downto 0);
		sd_ba    : out   std_logic_vector(1 downto 0);
		sd_cs    : out   std_logic;
		sd_we    : out   std_logic;
		sd_ras   : out   std_logic;
		sd_cas   : out   std_logic;
		sd_clk   : out   std_logic;
		sd_dqm   : out   std_logic_vector(1 downto 0);

		-- the core's port, as in sdram.v
		init     : in    std_logic;
		clk      : in    std_logic;
		addr     : in    std_logic_vector(24 downto 0);
		din      : in    std_logic_vector(7 downto 0);
		dout     : out   std_logic_vector(7 downto 0);
		refresh  : in    std_logic;
		ce       : in    std_logic;
		we       : in    std_logic;

		-- slot timing from the core
		slot_start : in  std_logic;
		slot_ok    : in  std_logic;

		-- VIC-X port
		vx_req    : in   std_logic;
		vx_we     : in   std_logic;
		vx_addr   : in   std_logic_vector(24 downto 0);
		vx_din    : in   std_logic_vector(15 downto 0);
		vx_be     : in   std_logic_vector(1 downto 0);
		vx_ack    : out  std_logic;
		vx_rdata  : out  std_logic_vector(63 downto 0);
		vx_rvalid : out  std_logic;

		conflict  : out  std_logic
	);
end entity;

architecture rtl of sdram_vicx is

	constant STATE_CMD_CONT : natural := 2;  -- RAS to CAS delay
	constant STATE_READ     : natural := 5;  -- CMD_CONT + CAS latency + 1

	-- single write, standard operation, CAS latency 2, sequential, burst 1
	constant MODE : std_logic_vector(12 downto 0) := "000" & '1' & "00" & "010" & '0' & "000";

	constant CMD_NOP          : std_logic_vector(2 downto 0) := "111";
	constant CMD_ACTIVE       : std_logic_vector(2 downto 0) := "011";
	constant CMD_READ         : std_logic_vector(2 downto 0) := "101";
	constant CMD_WRITE        : std_logic_vector(2 downto 0) := "100";
	constant CMD_PRECHARGE    : std_logic_vector(2 downto 0) := "010";
	constant CMD_AUTO_REFRESH : std_logic_vector(2 downto 0) := "001";
	constant CMD_LOAD_MODE    : std_logic_vector(2 downto 0) := "000";

	signal q            : unsigned(2 downto 0) := (others => '0');
	signal rst          : unsigned(4 downto 0) := (others => '1');
	signal last_ce      : std_logic := '0';
	signal last_refresh : std_logic := '0';
	signal last_slot    : std_logic := '0';

	signal sd_cmd   : std_logic_vector(2 downto 0) := CMD_NOP;
	signal addr_r   : std_logic_vector(12 downto 0) := (others => '0');
	signal dq_out   : std_logic_vector(15 downto 0) := (others => '0');
	signal dq_oe    : std_logic := '0';

	signal caddr    : std_logic_vector(8 downto 0) := (others => '0');
	signal wr       : std_logic := '0';
	signal wrdata   : std_logic_vector(15 downto 0) := (others => '0');
	signal wmask    : std_logic_vector(1 downto 0) := "00";  -- DQMH, DQML for a write
	signal cur_vx   : std_logic := '0';   -- the running access is VIC-X's

	signal bt       : std_logic := '0';   -- byte lane of the last owner access
	signal dout_r   : std_logic_vector(15 downto 0) := (others => '0');

	-- VIC-X read phases: bit n is high in the n-th clock after a read's
	-- start (e(n-1) to e(n)); one bit per read, so a read can start in the
	-- next slot while the last one's data is still coming
	signal vxp      : std_logic_vector(11 downto 1) := (others => '0');
	signal rbuf     : std_logic_vector(63 downto 0) := (others => '0');
	-- the data pins, sampled on every falling edge: the only register that
	-- reads them, so it goes into the pins' input registers and its timing
	-- does not change from one build to the next; fph says which VIC-X
	-- read word (if any) it holds
	signal fq       : std_logic_vector(15 downto 0) := (others => '0');
	signal fph      : std_logic_vector(8 downto 5) := (others => '0');
	-- fq a clock later (the next falling edge): the hop from the pins into
	-- the fabric gets a whole clock; the rising-edge users take fq_d, a half
	-- clock away but placed next to it
	signal fq_d     : std_logic_vector(15 downto 0) := (others => '0');
	signal fph_d    : std_logic_vector(8 downto 5) := (others => '0');
	signal ack_r    : std_logic := '0';
	signal rvalid_r : std_logic := '0';
	signal conflict_r : std_logic := '0';

begin

	sd_cs  <= '0';
	sd_ras <= sd_cmd(2);
	sd_cas <= sd_cmd(1);
	sd_we  <= sd_cmd(0);
	sd_addr <= addr_r;
	sd_dqm <= addr_r(12 downto 11);
	sd_data <= dq_out when dq_oe = '1' else (others => 'Z');

	dout <= dout_r(15 downto 8) when bt = '1' else dout_r(7 downto 0);

	vx_ack    <= ack_r;
	vx_rdata  <= rbuf;
	vx_rvalid <= rvalid_r;
	conflict  <= conflict_r;

	process(clk)
		variable owner_start : boolean;
		variable ref_start   : boolean;
		variable slot_edge   : boolean;
		variable vx_start    : boolean;
		variable vw          : unsigned(23 downto 0);
	begin
		if rising_edge(clk) then
			last_ce      <= ce;
			last_refresh <= refresh;
			last_slot    <= slot_start;

			owner_start := ce = '1' and last_ce = '0';
			ref_start   := refresh = '1' and last_refresh = '0';
			slot_edge   := slot_start = '1' and last_slot = '0';
			vx_start    := slot_edge and slot_ok = '1' and vx_req = '1'
			               and not owner_start and not ref_start
			               and rst = 0 and q = 0;

			-- cycle counter, as sdram.v: a start sets q to 1, a running
			-- cycle (or the reset sequence) counts on and wraps to 0
			if owner_start or vx_start then
				q <= to_unsigned(1, 3);
			end if;
			if q /= 0 or rst /= 0 then
				q <= q + 1;
			end if;

			if init = '1' then
				rst <= (others => '1');
			elsif q = 7 and rst /= 0 then
				rst <= rst - 1;
			end if;

			if owner_start and cur_vx = '1' and q /= 0 then
				conflict_r <= '1';
			end if;

			sd_cmd <= CMD_NOP;
			dq_oe  <= '0';

			-- (fq_d: the sample from the falling edge a clock and a half
			-- before, where a VIC-X read takes its first word on the same
			-- command timing; one clock later than sdram.v took the pins)
			if q = STATE_READ + 1 and cur_vx = '0' then
				dout_r <= fq_d;
			end if;
			if fph_d(5) = '1' then rbuf(15 downto 0)  <= fq_d; end if;
			if fph_d(6) = '1' then rbuf(31 downto 16) <= fq_d; end if;
			if fph_d(7) = '1' then rbuf(47 downto 32) <= fq_d; end if;
			if fph_d(8) = '1' then rbuf(63 downto 48) <= fq_d; end if;

			-- the clk_sys edge after the slot's first clock sees ack
			ack_r <= '0';
			if vx_start then
				ack_r <= '1';
			end if;

			-- VIC-X read phases; rvalid from e11 to e12
			vxp <= vxp(10 downto 1) & '0';
			rvalid_r <= vxp(10) or vxp(11);         -- the last word is in rbuf

			if rst /= 0 then
				sd_ba <= "00";
				if q = 0 then
					if rst = 13 then
						sd_cmd <= CMD_PRECHARGE;
						addr_r <= "0010000000000";
					end if;
					if rst = 2 then
						sd_cmd <= CMD_LOAD_MODE;
						addr_r <= MODE;
					end if;
				end if;
			else
				if ref_start then
					sd_cmd <= CMD_AUTO_REFRESH;
				end if;

				if owner_start then
					-- byte address -> word addr(24:1): bank, row, column
					sd_cmd <= CMD_ACTIVE;
					sd_ba  <= addr(24 downto 23);
					addr_r <= addr(22 downto 10);
					caddr  <= addr(9 downto 1);
					bt     <= addr(0);
					wr     <= we;
					wrdata <= din & din;
					wmask  <= (not addr(0)) & addr(0); -- keep the other byte
					cur_vx <= '0';
				elsif vx_start then
					vw := unsigned(vx_addr(24 downto 1));
					if vx_we = '0' then
						vw(1 downto 0) := "00";
					end if;
					sd_cmd <= CMD_ACTIVE;
					sd_ba  <= std_logic_vector(vw(23 downto 22));
					addr_r <= std_logic_vector(vw(21 downto 9));
					caddr  <= std_logic_vector(vw(8 downto 0));
					wr     <= vx_we;
					wrdata <= vx_din;
					wmask  <= not vx_be(1) & not vx_be(0);
					cur_vx <= '1';
					if vx_we = '0' then
						vxp(1) <= '1';
					end if;
				end if;

				if q = STATE_CMD_CONT then
					if wr = '1' then
						dq_out <= wrdata;
						dq_oe  <= '1';
						sd_cmd <= CMD_WRITE;
						addr_r <= wmask & "10" & caddr;
					elsif cur_vx = '1' then
						sd_cmd <= CMD_READ;                 -- word 0, no auto precharge
						addr_r <= "0000" & caddr;
					else
						sd_cmd <= CMD_READ;
						addr_r <= "00" & "10" & caddr;
					end if;
				end if;

				if cur_vx = '1' and wr = '0' and q >= 3 and q <= 6 then
					if q <= 5 then
						sd_cmd <= CMD_READ;                 -- words 1-3
						addr_r <= "0000" & caddr(8 downto 2)
						          & std_logic_vector(q(1 downto 0) - 2);
					else
						sd_cmd <= CMD_PRECHARGE;            -- this bank
						addr_r <= (others => '0');
					end if;
				end if;
			end if;
		end if;
	end process;

	-- every falling edge: the data pins, in the middle of a word's valid
	-- window, and which VIC-X word that is (moved into rbuf on the next
	-- rising edge, in time for rvalid)
	process(clk)
	begin
		if falling_edge(clk) then
			fq    <= sd_data;
			fph   <= vxp(8 downto 5);
			fq_d  <= fq;
			fph_d <= fph;
		end if;
	end process;

	-- sd_clk: the inverted clock, so the chip samples mid-way between edges
	gen_sim: if SIM generate
		sd_clk <= not clk;
	end generate;

	gen_hw: if not SIM generate
		component altddio_out
			generic (
				extend_oe_disable      : string := "OFF";
				intended_device_family : string := "Cyclone V";
				invert_output          : string := "OFF";
				lpm_hint               : string := "UNUSED";
				lpm_type               : string := "altddio_out";
				oe_reg                 : string := "UNREGISTERED";
				power_up_high          : string := "OFF";
				width                  : natural := 1
			);
			port (
				datain_h   : in  std_logic_vector(0 downto 0);
				datain_l   : in  std_logic_vector(0 downto 0);
				outclock   : in  std_logic;
				dataout    : out std_logic_vector(0 downto 0);
				aclr       : in  std_logic := '0';
				aset       : in  std_logic := '0';
				oe         : in  std_logic := '1';
				outclocken : in  std_logic := '1';
				sclr       : in  std_logic := '0';
				sset       : in  std_logic := '0'
			);
		end component;
		signal clkout : std_logic_vector(0 downto 0);
	begin
		ddr: altddio_out
			port map (
				datain_h => "0",
				datain_l => "1",
				outclock => clk,
				dataout  => clkout
			);
		sd_clk <= clkout(0);
	end generate;

end architecture;
