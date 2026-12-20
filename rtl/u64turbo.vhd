--
-- u64turbo.vhd
--
-- The Ultimate's turbo for the C64X core: the OSD's Turbo mode, CPU speed and
-- badline timing, and the registers a program uses, as on a C64 Ultimate
-- (TRX64-Ultimate docs/specs/T29-turbo.md section 3; the VICE fork's
-- vice/src/c64/u64turbo.c is the model this follows):
--
--   $D031  speed index in bits 3-0 (the Ultimate's table: 1, 2, 3, 4, 6, 8,
--          10, 12, 14, 16, 20, 24, 32, 40, 48, 64 MHz), bit 7 = 1 no badline
--          stalls.  Read/write in the modes "U64 registers" and "C128 /
--          TurboEnable", else the VIC-II's $FF.
--   $D030  bit 0 TurboEnable: 1 the menu's speed, 0 1 MHz.  Reads $FE or $FF.
--          Only in "C128 / TurboEnable" (the core's old C128 mode, the same
--          register: it now also sets $D031 as the Ultimate does).
--   $D07A, $D07B (and $D0FA, $D0FB), writes: the SuperCPU's normal and turbo
--          speed, in both register modes.
--
--   All of them in every mirror of the VIC-II's page ($D000-$D3FF, every
--   $40), except where VIC-X is unlocked and owns the register (vicx_claim).
--
-- Mode (OSD "Turbo mode"):
--   0 Off            1 MHz, no registers
--   1 C128 / TurboEnable  $D030 bit 0 switches the menu's speed on; $D031 too
--   2 Smart / Manual  the menu's speed always (except during disk access)
--   3 U64 registers   $D031 sets the speed; starts at the menu's speed
--
-- After a reset the registers clear and the CPU runs at 1 MHz for 2^22 PHI2
-- cycles whatever is set (the Ultimate's hold; the games expect it).  After a
-- change of ATN, CLK or DATA out in $DD00 or $DD02 the CPU runs at 1 MHz for
-- 100 PHI2 cycles, so the KERNAL's serial code works at every speed.
--
-- Speed out: n = CPU cycles a PHI2 cycle (the VICE model's numbers: 47 and
-- 63 for 48 and 64 MHz), capped at MAX_N, which is what the core can make
-- (32: fpga64_sid_iec.vhd);
-- $D031 reads back what was written.  The outputs change only at a PHI2
-- edge (phi2 = 1 for one clock at the end of each C64 cycle).
--
-- This source file is free software: you can redistribute it and/or modify
-- it under the terms of the GNU General Public License as published by the
-- Free Software Foundation, either version 3 of the License, or (at your
-- option) any later version.
--

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity u64turbo is
	generic (
		MAX_N : natural := 16
	);
	port (
		clk       : in  std_logic;
		reset     : in  std_logic;
		phi2      : in  std_logic;                      -- one clock a C64 cycle

		mode      : in  std_logic_vector(1 downto 0);
		menu_idx  : in  unsigned(3 downto 0);           -- the OSD's speed, an index of the table
		menu_bl   : in  std_logic;                      -- 1: badline timing on (stalls)
		disk      : in  std_logic;                      -- disk access: Smart runs at 1 MHz

		-- the CPU's bus cycle at $D000-$D3FF (cs) and $DD00/$DD02 (cia2)
		cs        : in  std_logic;
		cia2      : in  std_logic;
		addr      : in  unsigned(7 downto 0);
		we        : in  std_logic;
		wr        : in  std_logic;                      -- the write strobe of the bus cycle
		din       : in  unsigned(7 downto 0);
		vicx_owns : in  std_logic;                      -- VIC-X claims the access
		claim     : out std_logic;                      -- a read: dout is the answer
		dout      : out unsigned(7 downto 0);

		n         : out natural range 1 to MAX_N;       -- CPU cycles a PHI2 cycle
		bl_on     : out std_logic;                      -- 1: BA holds the CPU's fast reads
		engine    : out std_logic                       -- 1: the fast CPU runs
	);
end entity;

architecture rtl of u64turbo is

	type n_table is array(0 to 15) of natural range 1 to 63;
	constant SPEED_N : n_table := (1, 2, 3, 4, 6, 8, 10, 12, 14, 16, 20, 24, 32, 40, 47, 63);

	signal d031      : unsigned(7 downto 0) := x"00";
	signal d030_b0   : std_logic := '0';
	signal hold      : unsigned(21 downto 0) := (others => '1');
	signal iec_win   : unsigned(6 downto 0) := (others => '0');
	signal cia2_last : std_logic_vector(5 downto 0) := (others => '0');
	signal menu_d    : std_logic_vector(6 downto 0) := (others => '0');

	signal regs_d031 : std_logic;
	signal regs_d030 : std_logic;
	signal ofs       : unsigned(5 downto 0);
	signal hit       : std_logic;
	signal menu_val  : unsigned(7 downto 0);

begin

	regs_d031 <= '1' when mode = "01" or mode = "11" else '0';
	regs_d030 <= '1' when mode = "01" else '0';
	ofs <= addr(5 downto 0);
	-- $D031 the value $D030 and $D07B give: the menu's speed, bit 7 = no stalls
	menu_val <= (not menu_bl) & "000" & menu_idx;

	hit <= '1' when cs = '1' and vicx_owns = '0' and (
	           (ofs = "110000" and regs_d030 = '1') or
	           (ofs = "110001" and regs_d031 = '1') or
	           ((ofs = "111010" or ofs = "111011") and addr(6) = '1' and we = '1' and regs_d031 = '1'))
	       else '0';
	claim <= hit and not we;
	dout  <= "1111111" & d030_b0 when ofs = "110000" else d031;

	process(clk)
		variable idx : natural range 0 to 15;
		variable bl  : std_logic;
		variable nn  : natural range 1 to 63;
	begin
		if rising_edge(clk) then
			-- the menu changed: $D031 takes its value, TurboEnable on
			menu_d <= mode & menu_bl & std_logic_vector(menu_idx);
			if menu_d /= mode & menu_bl & std_logic_vector(menu_idx) then
				d031 <= menu_val;
				d030_b0 <= '1';
			end if;

			if wr = '1' and hit = '1' then
				case ofs is
					when "110000" =>
						if din(0) = '1' then
							if d030_b0 = '0' then
								d030_b0 <= '1';
								d031 <= menu_val;
							end if;
						else
							d030_b0 <= '0';
							d031 <= x"00";
						end if;
					when "110001" =>
						d031 <= din;
					when "111010" =>
						d031 <= x"00";
					when others =>          -- "111011"
						d031 <= menu_val;
				end case;
			end if;

			-- a change of the serial lines' outputs: 1 MHz for a while
			if wr = '1' and cia2 = '1' and addr(3 downto 0) = x"0" then
				if std_logic_vector(din(5 downto 3)) /= cia2_last(2 downto 0) then
					iec_win <= to_unsigned(100, iec_win'length);
				end if;
				cia2_last(2 downto 0) <= std_logic_vector(din(5 downto 3));
			end if;
			if wr = '1' and cia2 = '1' and addr(3 downto 0) = x"2" then
				if std_logic_vector(din(5 downto 3)) /= cia2_last(5 downto 3) then
					iec_win <= to_unsigned(100, iec_win'length);
				end if;
				cia2_last(5 downto 3) <= std_logic_vector(din(5 downto 3));
			end if;

			if phi2 = '1' then
				if hold /= 0 then
					hold <= hold - 1;
				end if;
				if iec_win /= 0 then
					iec_win <= iec_win - 1;
				end if;

				if hold /= 0 then
					idx := 0; bl := '1';
				elsif mode = "00" then
					idx := 0; bl := '1';
				elsif mode = "10" then
					idx := to_integer(menu_idx); bl := menu_bl;
					if disk = '1' then
						idx := 0;
					end if;
				elsif mode = "01" and d030_b0 = '0' then
					idx := 0; bl := '1';
				else
					idx := to_integer(d031(3 downto 0)); bl := not d031(7);
				end if;
				nn := SPEED_N(idx);
				if iec_win /= 0 then
					nn := 1;
				end if;
				if nn > MAX_N then
					nn := MAX_N;
				end if;
				n <= nn;
				bl_on <= bl;
				-- $80 is 1 MHz without the stalls: the fast CPU runs for it
				if nn > 1 or bl = '0' then
					engine <= '1';
				else
					engine <= '0';
				end if;
			end if;

			if reset = '1' then
				d031 <= x"00";
				d030_b0 <= '0';
				hold <= (others => '1');
				iec_win <= (others => '0');
				cia2_last <= (others => '0');
				n <= 1;
				bl_on <= '1';
				engine <= '0';
			end if;
		end if;
	end process;

end architecture;
