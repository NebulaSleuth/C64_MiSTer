--
-- tb_sdram_vicx.vhd - testbench for rtl/sdram_vicx.vhd
--
-- Models the core's side: clk64 and clk_sys = clk64 / 2, a C64 cycle of 32
-- states in 8 slots (EXT0 io, DMA REU, EXT4 refresh, VIC, CPU0/4/8 turbo,
-- CPUC), with random traffic from each owner, and a VIC-X client issuing
-- random 8-byte reads and 1-2 byte writes in VRAM.  Checks:
--
--   * the SDRAM model's timing checks (sim/sdram_model.vhd)
--   * every owner read and every VIC-X read against a reference memory
--   * owner reads of VRAM bytes VIC-X wrote (the packed byte lanes)
--   * command timing: an owner access issues ACTIVE at e1 and READ/WRITE
--     with auto precharge at e3 and nothing else, as sdram.v did; a VIC-X
--     read issues ACTIVE, four READs, PRECHARGE at e1, e3-e6, e7
--   * conflict stays low; then an owner request forced into the middle of a
--     VIC-X access must set it
--
-- Generic TDLY_NS delays the chip's read data (board and pin delay), to show
-- the read capture works across a range.
--

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity tb_sdram_vicx is
	generic (
		TDLY_NS : natural := 0;      -- read data delay in ns
		CYCLES : natural := 12000;   -- C64 cycles of random traffic
		SEED   : positive := 1;
		DEBUG_A : integer := -1          -- report every access to this VRAM byte
	);
end entity;

architecture tb of tb_sdram_vicx is

	constant T64 : time := 15.858 ns;     -- 63.056 MHz

	signal clk64, clk_sys : std_logic := '0';
	signal running : boolean := true;

	-- SDRAM pins
	signal sd_addr : std_logic_vector(12 downto 0);
	signal sd_data : std_logic_vector(15 downto 0);
	signal sd_ba   : std_logic_vector(1 downto 0);
	signal sd_cs, sd_we, sd_ras, sd_cas, sd_clk : std_logic;
	signal sd_dqm  : std_logic_vector(1 downto 0);
	signal model_errors, n_act, n_ref : natural;

	-- core port
	signal init    : std_logic := '1';
	signal addr    : std_logic_vector(24 downto 0) := (others => '0');
	signal din     : std_logic_vector(7 downto 0) := (others => '0');
	signal dout    : std_logic_vector(7 downto 0);
	signal refresh, ce, we : std_logic := '0';
	signal slot_start, slot_ok : std_logic := '0';

	-- VIC-X port
	signal vx_req, vx_we : std_logic := '0';
	signal vx_addr  : std_logic_vector(24 downto 0) := (others => '0');
	signal vx_din   : std_logic_vector(15 downto 0) := (others => '0');
	signal vx_be    : std_logic_vector(1 downto 0) := "00";
	signal vx_ack, vx_rvalid, conflict : std_logic;
	signal vx_rdata : std_logic_vector(63 downto 0);

	-- slot bookkeeping shared with the command monitor
	type slot_kind is (S_IDLE, S_OWNER_RD, S_OWNER_WR, S_REFRESH);
	signal cur_kind  : slot_kind := S_IDLE;
	signal state     : natural range 0 to 31 := 0;
	signal ready     : boolean := false;     -- init sequence over
	signal force_mid : boolean := false;     -- negative test

	signal err_core, err_vx, err_vram, err_tim, err_stop : natural := 0;
	signal vx_slots, vx_reads, vx_writes, owner_reads : natural := 0;
	signal vx_pipelined : natural := 0;

	-- reference memories (byte value, -1 = unknown)
	type ref_t is array (natural range <>) of integer;

	function hex(v : std_logic_vector) return string is
		constant digits : string(1 to 16) := "0123456789ABCDEF";
		variable vv : std_logic_vector(((v'length + 3) / 4) * 4 - 1 downto 0) := (others => '0');
		variable s : string(1 to vv'length / 4);
	begin
		vv(v'length - 1 downto 0) := v;
		for i in s'range loop
			if is_x(vv(vv'left - (i - 1) * 4 downto vv'left - (i - 1) * 4 - 3)) then
				s(i) := 'X';
			else
				s(i) := digits(to_integer(unsigned(vv(vv'left - (i - 1) * 4 downto vv'left - (i - 1) * 4 - 3))) + 1);
			end if;
		end loop;
		return s;
	end function;

begin

	clk64 <= not clk64 after T64 / 2 when running else '0';

	process(clk64)
	begin
		if rising_edge(clk64) then
			clk_sys <= not clk_sys;
		end if;
	end process;

	dut: entity work.sdram_vicx
		generic map (SIM => true)
		port map (
			sd_addr => sd_addr, sd_data => sd_data, sd_ba => sd_ba,
			sd_cs => sd_cs, sd_we => sd_we, sd_ras => sd_ras, sd_cas => sd_cas,
			sd_clk => sd_clk, sd_dqm => sd_dqm,
			init => init, clk => clk64, addr => addr, din => din, dout => dout,
			refresh => refresh, ce => ce, we => we,
			slot_start => slot_start, slot_ok => slot_ok,
			vx_req => vx_req, vx_we => vx_we, vx_addr => vx_addr,
			vx_din => vx_din, vx_be => vx_be, vx_ack => vx_ack,
			vx_rdata => vx_rdata, vx_rvalid => vx_rvalid, conflict => conflict);

	chip: entity work.sdram_model
		generic map (tDLY => TDLY_NS * 1 ns, PAGES => 320)
		port map (
			clk => sd_clk, cs_n => sd_cs, ras_n => sd_ras, cas_n => sd_cas,
			we_n => sd_we, ba => sd_ba, a => sd_addr, dqm => sd_dqm,
			dq => sd_data, errors => model_errors, n_act => n_act, n_ref => n_ref);

	-- bus keeper: the board's data lines keep their last value when nobody
	-- drives them (the core's own reads depend on it, as with sdram.v)
	keeper: process(sd_data)
		variable kept : std_logic_vector(15 downto 0) := (others => 'L');
	begin
		for i in 0 to 15 loop
			if sd_data(i) = '0' then kept(i) := 'L';
			elsif sd_data(i) = '1' then kept(i) := 'H';
			end if;
		end loop;
		sd_data <= kept;
	end process;

	-- the core: owners' traffic in their slots, plus checks of owner reads
	core: process
		variable s1, s2 : positive := SEED;
		variable rnd : real;
		variable c64ram : ref_t(0 to 65535) := (others => -1);
		variable reu    : ref_t(0 to 65535) := (others => -1);
		variable tape   : ref_t(0 to 4095) := (others => -1);
		variable cyc : natural := 0;
		variable pend_rd : boolean := false;
		variable pend_exp : integer := -1;
		variable pend_what : string(1 to 6);
		variable pend_addr : std_logic_vector(24 downto 0);
		variable a : natural;
		variable d : natural;
		variable kind : slot_kind;
		variable hold_ce : boolean := false;
		variable vram_a : natural;

		impure function chance(p : real) return boolean is
		begin
			uniform(s1, s2, rnd);
			return rnd < p;
		end function;
		impure function rint(n : natural) return natural is
		begin
			uniform(s1, s2, rnd);
			return integer(trunc(rnd * real(n)));
		end function;

		procedure fail(msg : string) is
		begin
			report "core: " & msg & " at " & time'image(now) severity error;
			err_core <= err_core + 1;
		end procedure;
	begin
		-- 100 us of init (the controller's own reset sequence takes 32 x 8 clocks)
		init <= '1';
		for i in 1 to 64 loop
			wait until rising_edge(clk_sys);
		end loop;
		init <= '0';
		for i in 1 to 600 loop
			wait until rising_edge(clk_sys);
		end loop;
		-- align to state 31 so the next edge starts a C64 cycle
		ready <= true;

		loop
			for st in 0 to 31 loop
				wait until rising_edge(clk_sys);

				-- the previous slot ended: check its read
				if st mod 4 = 0 and pend_rd then
					if pend_exp >= 0 and to_integer(unsigned(dout)) /= pend_exp then
						fail(pend_what & " read " & hex(pend_addr) & " got " & hex(dout)
						     & " expected " & integer'image(pend_exp));
					end if;
					pend_rd := false;
					owner_reads <= owner_reads + 1;
				end if;

				state <= st;
				slot_start <= '1' when st mod 4 = 0 else '0';
				slot_ok <= '1' when st = 4 or st = 16 or st = 20 or st = 24 else '0';
				refresh <= '0';

				if st mod 4 = 0 then
					ce <= '0';
					we <= '0';
					kind := S_IDLE;
					hold_ce := false;
					if cyc >= CYCLES then
						null;                               -- quiet tail
					else
						case st is
							when 0 =>       -- EXT0: io (tape writes, VRAM reads)
								if chance(0.15) then
									a := rint(4096);
									addr <= std_logic_vector(to_unsigned(16#400000# + a, 25));
									d := rint(256);
									din <= std_logic_vector(to_unsigned(d, 8));
									tape(a) := d;
									we <= '1';
									kind := S_OWNER_WR;
								elsif chance(0.15) then
									a := rint(4096);
									addr <= std_logic_vector(to_unsigned(16#400000# + a, 25));
									pend_exp := tape(a);
									pend_what := "tape  ";
									kind := S_OWNER_RD;
								elsif chance(0.3) then
									vram_a := rint(131072);
									addr <= std_logic_vector(to_unsigned(16#100000# + vram_a, 25));
									pend_exp := -2;               -- filled in below
									pend_what := "vram  ";
									kind := S_OWNER_RD;
								end if;
								hold_ce := true;                 -- io ce up for two states
							when 4 =>       -- DMA: REU
								if chance(0.2) then
									a := rint(65536);
									addr <= std_logic_vector(to_unsigned(16#1000000# + a, 25));
									if chance(0.5) then
										d := rint(256);
										din <= std_logic_vector(to_unsigned(d, 8));
										reu(a) := d;
										we <= '1';
										kind := S_OWNER_WR;
									else
										pend_exp := reu(a);
										pend_what := "reu   ";
										kind := S_OWNER_RD;
									end if;
								end if;
							when 8 =>       -- EXT4: refresh 1 in 4
								if cyc mod 4 = 0 then
									refresh <= '1';
									kind := S_REFRESH;
								end if;
							when 12 | 16 | 20 | 24 | 28 =>   -- VIC, turbo CPU, CPU
								if st = 12 or st = 28 or chance(0.25) then
									a := rint(65536);
									addr <= std_logic_vector(to_unsigned(a, 25));
									if st /= 12 and chance(0.4) then
										d := rint(256);
										din <= std_logic_vector(to_unsigned(d, 8));
										c64ram(a) := d;
										we <= '1';
										kind := S_OWNER_WR;
									else
										pend_exp := c64ram(a);
										pend_what := "c64   ";
										kind := S_OWNER_RD;
									end if;
								end if;
							when others => null;
						end case;
					end if;
					if kind = S_OWNER_RD or kind = S_OWNER_WR then
						ce <= '1';
					end if;
					if kind = S_OWNER_RD then
						pend_rd := true;
						pend_addr := addr;
					end if;
					cur_kind <= kind;
				elsif not hold_ce or st mod 4 = 2 then
					ce <= '0';
				end if;

				-- negative test: an owner request mid-way into a VIC-X slot
				if force_mid and st = 17 then
					addr <= (others => '0');
					we <= '0';
					ce <= '1';
				end if;
			end loop;
			cyc := cyc + 1;
		end loop;
		wait;
	end process;

	-- VRAM reference shared by the VIC-X client and the core's VRAM reads
	vx_and_vram: block
		type vref_t is array (0 to 131071) of integer;
		shared variable vref : vref_t := (others => -1);
	begin
		client: process
			variable s1, s2 : positive := SEED + 77;
			variable rnd : real;
			variable a : natural;
			variable d0, d1 : natural;
			variable rd : boolean;
			variable exp : integer;
			variable got : natural;
			variable a2, ac, n_got : natural;
			variable acked : boolean;

			impure function rint(n : natural) return natural is
			begin
				uniform(s1, s2, rnd);
				return integer(trunc(rnd * real(n)));
			end function;
			procedure fail(msg : string) is
			begin
				report "vicx: " & msg & " at " & time'image(now) severity error;
				err_vx <= err_vx + 1;
			end procedure;
		begin
			wait until ready;
			-- seed some VRAM so reads have something to check
			for i in 1 to integer'high loop
				exit when now > 2 ms + real(CYCLES) * 1.0 us;
				uniform(s1, s2, rnd);
				rd := rnd < 0.6 and i > 400;
				-- mostly near a few hot spots, so reads find written data
				a := (rint(8) * 4096 + rint(4096)) mod 131072;
				if rnd > 0.97 then
					a := rint(131072);
				end if;
				vx_we <= '0' when rd else '1';
				vx_addr <= std_logic_vector(to_unsigned(16#100000# + a, 25));
				d0 := rint(256);
				d1 := rint(256);
				vx_din <= std_logic_vector(to_unsigned(d1, 8)) & std_logic_vector(to_unsigned(d0, 8));
				vx_be <= std_logic_vector(to_unsigned(1 + rint(3), 2));
				vx_req <= '1';
				wait until rising_edge(clk_sys) and vx_ack = '1';
				vx_req <= '0';
				vx_slots <= vx_slots + 1;
				if rd and rint(2) = 0 then
					-- a second read at once, so it can take the next slot while the
					-- first one's data is still coming; both blocks are checked
					a2 := (rint(8) * 4096 + rint(4096)) mod 131072;
					vx_addr <= std_logic_vector(to_unsigned(16#100000# + a2, 25));
					vx_we <= '0';
					vx_req <= '1';
					n_got := 0;
					acked := false;
					while n_got < 2 loop
						wait until rising_edge(clk_sys);
						if vx_ack = '1' and not acked then
							vx_req <= '0';
							acked := true;
							vx_slots <= vx_slots + 1;
							if n_got = 0 then
								vx_pipelined <= vx_pipelined + 1;   -- before the first one's data
							end if;
						end if;
						if vx_rvalid = '1' then
							if n_got = 0 then ac := a; else ac := a2; end if;
							n_got := n_got + 1;
							vx_reads <= vx_reads + 1;
							for n in 0 to 7 loop
								exp := vref((ac / 8) * 8 + n);
								got := to_integer(unsigned(vx_rdata(8 * n + 7 downto 8 * n)));
								if is_x(vx_rdata(8 * n + 7 downto 8 * n)) then
									fail("read " & integer'image(ac) & " byte " & integer'image(n) & " is X");
								elsif exp >= 0 and got /= exp then
									fail("pipelined read block " & integer'image((ac / 8) * 8) & " byte "
									     & integer'image(n) & " got " & integer'image(got)
									     & " expected " & integer'image(exp));
								end if;
							end loop;
						end if;
					end loop;
				elsif rd then
					wait until rising_edge(clk_sys) and vx_rvalid = '1';
					vx_reads <= vx_reads + 1;
					for n in 0 to 7 loop
						exp := vref((a / 8) * 8 + n);
						got := to_integer(unsigned(vx_rdata(8 * n + 7 downto 8 * n)));
						if is_x(vx_rdata(8 * n + 7 downto 8 * n)) then
							fail("read " & integer'image(a) & " byte " & integer'image(n) & " is X");
						elsif exp >= 0 and got /= exp then
							fail("read block " & integer'image((a / 8) * 8) & " byte "
							     & integer'image(n) & " got " & integer'image(got)
							     & " expected " & integer'image(exp));
						end if;
					end loop;
				else
					if DEBUG_A >= 0 and (a / 2) * 2 = (DEBUG_A / 2) * 2 then
						report "debug: VIC-X write a=" & integer'image(a) & " be=" & hex(vx_be)
						       & " d0=" & integer'image(d0) & " d1=" & integer'image(d1);
					end if;
					vx_writes <= vx_writes + 1;
					if vx_be(0) = '1' then
						vref((a / 2) * 2) := d0;
					end if;
					if vx_be(1) = '1' then
						vref((a / 2) * 2 + 1) := d1;
					end if;
				end if;
				-- sometimes a gap between requests
				if rint(4) = 0 then
					for k in 1 to rint(40) loop
						wait until rising_edge(clk_sys);
					end loop;
				end if;
			end loop;
			wait;
		end process;

		-- the core's reads of VRAM: check against the VIC-X reference
		vram_check: process
			variable a : natural;
			variable exp : integer;
		begin
			wait until rising_edge(clk_sys);
			if ready and state = 0 and cur_kind = S_OWNER_RD and unsigned(addr) >= 16#100000#
			   and unsigned(addr) < 16#120000# then
				a := to_integer(unsigned(addr)) - 16#100000#;
				exp := vref(a);
				if a = DEBUG_A then
					report "debug: core read of VRAM " & integer'image(a) & " expects " & integer'image(exp);
				end if;
				-- this process sees state 0 one clk_sys edge late (state 1); the
				-- result is checked at the slot end, 3 edges on, as the core
				-- does (the next owner access switches the byte lane at e9)
				for k in 1 to 3 loop
					wait until rising_edge(clk_sys);
				end loop;
				if exp >= 0 and to_integer(unsigned(dout)) /= exp then
					report "vram: core read of VRAM " & integer'image(a) & " got "
					       & hex(dout) & " expected " & integer'image(exp) severity error;
					err_vram <= err_vram + 1;
				end if;
			end if;
		end process;
	end block;

	-- command monitor: the clock of each command within its slot
	monitor: process(clk64)
		variable k : integer := -1;        -- rising edges since the slot began
		variable cmd : std_logic_vector(2 downto 0);
		variable kind : slot_kind;
		variable vx : boolean;
		variable vx_rd : boolean;
		variable seen_act : boolean;
		procedure fail(msg : string) is
		begin
			report "timing: " & msg & " at " & time'image(now) severity error;
			err_tim <= err_tim + 1;
		end procedure;
	begin
		if rising_edge(clk64) then
			if slot_start = '1' and clk_sys = '1' and k /= 0 then
				-- first rising clk64 edge of a slot after the clk_sys edge
				null;
			end if;
		end if;
		if falling_edge(clk64) then
			-- k: count rising edges since the slot's clk_sys edge (e0)
			if ready then
				if slot_start = '1' and clk_sys = '1' and (k < 0 or k >= 7) then
					k := 0;          -- falling edge after e0
					kind := cur_kind;
				else
					k := k + 1;
				end if;
				cmd := sd_ras & sd_cas & sd_we;
				if k = 1 then
					vx := false;
					vx_rd := false;
					if cmd = "011" and kind = S_IDLE then
						vx := true;
						vx_rd := vx_we = '0';
					end if;
				end if;
				if not force_mid then
					case kind is
						when S_OWNER_RD | S_OWNER_WR =>
							if k = 1 and cmd /= "011" then fail("owner: no ACTIVE at e1"); end if;
							if k = 3 then
								if (kind = S_OWNER_RD and cmd /= "101") or (kind = S_OWNER_WR and cmd /= "100") then
									fail("owner: no READ/WRITE at e3");
								elsif sd_addr(10) /= '1' then
									fail("owner: no auto precharge");
								end if;
							end if;
							if k /= 1 and k /= 3 and cmd /= "111" then
								fail("owner: extra command " & hex(cmd) & " at e" & integer'image(k));
							end if;
						when S_REFRESH =>
							if k = 1 and cmd /= "001" then fail("no AUTO REFRESH at e1"); end if;
							if k /= 1 and cmd /= "111" then fail("refresh slot: extra command"); end if;
						when S_IDLE =>
							if vx and vx_rd then
								if (k >= 3 and k <= 6 and (cmd /= "101" or sd_addr(10) /= '0'))
								   or (k = 7 and cmd /= "010") or (k = 2 and cmd /= "111") then
									fail("VIC-X read: command " & hex(cmd) & " at e" & integer'image(k));
								end if;
							elsif vx then
								if (k = 3 and cmd /= "100") or (k /= 1 and k /= 3 and cmd /= "111") then
									fail("VIC-X write: command " & hex(cmd) & " at e" & integer'image(k));
								end if;
							elsif cmd /= "111" then
								fail("idle slot: command " & hex(cmd) & " at e" & integer'image(k));
							end if;
					end case;
				end if;
			end if;
		end if;
	end process;

	stop: process
		variable errors, chip_errors : natural;
	begin
		wait until ready;
		wait for real(CYCLES + 6) * 32.0 * 2.0 * T64;
		assert conflict = '0' report "conflict set by normal traffic" severity error;
		if conflict /= '0' then
			err_stop <= err_stop + 1;
		end if;
		-- negative test: owner ce in the middle of a VIC-X slot (errors from
		-- here on are expected and not counted)
		errors := err_core + err_vx + err_vram + err_tim + err_stop;
		chip_errors := model_errors;
		report "errors: core " & integer'image(err_core) & ", vicx " & integer'image(err_vx)
		       & ", vram " & integer'image(err_vram) & ", timing " & integer'image(err_tim)
		       & ", chip " & integer'image(chip_errors);
		force_mid <= true;
		wait for 200 us;
		assert conflict = '1' report "conflict not detected" severity error;
		wait for 1 us;
		report "TDLY " & integer'image(TDLY_NS) & " ns" & ": " & integer'image(owner_reads) & " owner reads, "
		       & integer'image(vx_reads) & " VIC-X reads (" & integer'image(vx_pipelined) & " back to back), " & integer'image(vx_writes)
		       & " VIC-X writes, " & integer'image(n_ref) & " refreshes";
		if errors = 0 and chip_errors = 0 and conflict = '1' then
			report "PASS tb_sdram_vicx TDLY=" & integer'image(TDLY_NS) & " ns";
		else
			report "FAIL tb_sdram_vicx: " & integer'image(errors) & " errors, "
			       & integer'image(chip_errors) & " chip timing errors" severity error;
		end if;
		running <= false;
		wait;
	end process;

end architecture;
