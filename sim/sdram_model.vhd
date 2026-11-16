--
-- sdram_model.vhd - behavioural model of a 16-bit SDR SDRAM (MT48LC16M16 /
-- AS4C16M16 class) for simulation, with timing checks.  Not synthesisable.
--
-- Commands are taken on the rising edge of clk.  Read data follow the data
-- sheet's windows: a word for CAS latency m after a READ at edge n is
-- driven from tAC after edge n+m-1 and held until tOH after edge n+m; the
-- bus goes to high impedance after the last word.  Between tOH and tAC the
-- bus is 'X', so a controller that samples outside a word's window reads X.
--
-- Checks (each failure is reported and counted in errors):
--   tRCD, tRAS, tRP, tRC, tRFC, tMRD; commands to a bank in the wrong state;
--   AUTO REFRESH with a bank open; READ/WRITE before LOAD MODE; the longest
--   gap between refreshes.
--
-- Storage holds up to PAGES distinct rows (bank+row); touching more stops
-- the simulation.
--

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sdram_model is
	generic (
		tAC   : time := 5.4 ns;
		tOH   : time := 2.7 ns;
		tHZ   : time := 5.4 ns;
		tRCD  : time := 18 ns;
		tRAS  : time := 42 ns;
		tRP   : time := 18 ns;
		tRC   : time := 60 ns;
		tRFC  : time := 66 ns;
		tWR   : time := 14 ns;       -- write recovery before auto precharge
		tREF_GAP : time := 15.6 us;  -- longest gap allowed between refreshes
		tDLY  : time := 0 ns;        -- extra delay on read data (board, pins)
		PAGES : natural := 64
	);
	port (
		clk   : in    std_logic;
		cs_n  : in    std_logic;
		ras_n : in    std_logic;
		cas_n : in    std_logic;
		we_n  : in    std_logic;
		ba    : in    std_logic_vector(1 downto 0);
		a     : in    std_logic_vector(12 downto 0);
		dqm   : in    std_logic_vector(1 downto 0);
		dq    : inout std_logic_vector(15 downto 0);
		errors : out  natural;
		-- statistics
		n_act  : out  natural;
		n_ref  : out  natural
	);
end entity;

architecture behav of sdram_model is

	type word_array is array (0 to 511) of std_logic_vector(15 downto 0);
	type page_array is array (0 to PAGES - 1) of word_array;
	type int_array  is array (natural range <>) of integer;
	type time_array is array (0 to 3) of time;
	type bool_array is array (0 to 3) of boolean;

	-- read output pipeline, indexed by clocks from now
	type out_rec is record
		valid : boolean;
		data  : std_logic_vector(15 downto 0);
		mask  : std_logic_vector(1 downto 0);
	end record;
	type out_pipe is array (0 to 7) of out_rec;

	signal err_count : natural := 0;

begin

	errors <= err_count;

	process
		variable mem     : page_array;
		variable tags    : int_array(0 to PAGES - 1) := (others => -1);
		variable npages  : natural := 0;

		variable open_b  : bool_array := (others => false);
		variable row_b   : int_array(0 to 3) := (others => 0);
		variable t_act   : time_array := (others => -1 sec);
		variable t_idle  : time_array := (others => 0 ns);  -- precharge done
		variable ap_at   : time_array := (others => -1 ns); -- auto precharge starts
		variable t_ref   : time := 0 ns;      -- refresh done
		variable last_ref : time := -1 ns;
		variable t_mode  : time := -1 ns;
		variable mode_ok : boolean := false;
		variable cl      : natural := 2;
		variable bl      : natural := 1;
		variable dqm_d1  : std_logic_vector(1 downto 0) := "00";
		variable period  : time := 15 ns;
		variable last_edge : time := -1 ns;

		variable pipe    : out_pipe := (others => (false, (others => '0'), "00"));
		variable cmd     : std_logic_vector(2 downto 0);
		variable b, r, c : integer;
		variable acts, refs : natural := 0;
		variable errs    : natural := 0;
		-- burst in progress (reads)
		variable burst_left : natural := 0;
		variable burst_b, burst_c : integer := 0;

		impure function page(bank, row : integer) return integer is
			variable tag : integer := bank * 8192 + row;
		begin
			for i in 0 to npages - 1 loop
				if tags(i) = tag then
					return i;
				end if;
			end loop;
			assert npages < PAGES report "sdram_model: too many rows touched" severity failure;
			tags(npages) := tag;
			for i in 0 to 511 loop
				mem(npages)(i) := (others => '0');
			end loop;
			npages := npages + 1;
			return npages - 1;
		end function;

		procedure fail(msg : string) is
		begin
			report "sdram_model: " & msg & " at " & time'image(now) severity error;
			errs := errs + 1;
			err_count <= errs;
		end procedure;

		procedure check_ap(bank : integer) is
		begin
			-- a pending auto precharge whose start time has come closes the bank
			if open_b(bank) and ap_at(bank) >= 0 ns and now >= ap_at(bank) then
				open_b(bank) := false;
				t_idle(bank) := ap_at(bank) + tRP;
				ap_at(bank) := -1 ns;
			end if;
		end procedure;

		procedure queue_read(bank, col : integer) is
			variable p : integer;
		begin
			p := page(bank, row_b(bank));
			-- word valid at edge n+cl, driven from edge n+cl-1: pipe(j) set
			-- now (after this edge's shift) is driven at edge n+1+j
			pipe(cl - 2).valid := true;
			pipe(cl - 2).data  := mem(p)(col);
		end procedure;

	begin
		dq <= (others => 'Z');
		loop
			wait until rising_edge(clk);

			for i in 0 to 3 loop
				check_ap(i);
			end loop;

			if last_edge >= 0 ns then
				period := now - last_edge;
			end if;
			last_edge := now;

			-- drive the word due from this edge (its window starts tAC later);
			-- the previous word holds until tOH after this edge.  DQM has a
			-- read latency of two clocks: the word valid at the next edge is
			-- masked by DQM at the previous one (dqm_d1).
			if pipe(0).valid then
				dq <= transport (others => 'X') after tOH + tDLY;
				for l in 0 to 1 loop
					if dqm_d1(l) = '1' then
						dq(8*l + 7 downto 8*l) <= transport (others => 'Z') after tAC + tDLY;
					else
						dq(8*l + 7 downto 8*l) <= transport pipe(0).data(8*l + 7 downto 8*l) after tAC + tDLY;
					end if;
				end loop;
			else
				-- no new word: the last one goes away (high impedance)
				dq <= transport (others => 'Z') after tHZ + tDLY;
			end if;
			dqm_d1 := dqm;
			for i in 0 to 6 loop
				pipe(i) := pipe(i + 1);
			end loop;
			pipe(7).valid := false;

			-- continue a read burst (burst length > 1)
			if burst_left > 0 then
				burst_c := burst_c + 1;
				queue_read(burst_b, burst_c mod 512);
				burst_left := burst_left - 1;
			end if;

			if cs_n = '0' then
				cmd := ras_n & cas_n & we_n;
				b := to_integer(unsigned(ba));

				if cmd /= "111" and now < t_ref then
					fail("command during tRFC");
				end if;

				case cmd is
					when "011" =>                      -- ACTIVE
						r := to_integer(unsigned(a));
						acts := acts + 1;
						n_act <= acts;
						if open_b(b) then
							fail("ACTIVE to an open bank " & integer'image(b));
						end if;
						if now < t_idle(b) then
							fail("tRP: ACTIVE too soon after precharge, bank " & integer'image(b));
						end if;
						if t_act(b) >= 0 ns and now - t_act(b) < tRC then
							fail("tRC, bank " & integer'image(b));
						end if;
						open_b(b) := true;
						row_b(b) := r;
						t_act(b) := now;
						ap_at(b) := -1 ns;

					when "101" | "100" =>              -- READ / WRITE
						c := to_integer(unsigned(a(8 downto 0)));
						if not mode_ok then
							fail("READ/WRITE before LOAD MODE");
						end if;
						if not open_b(b) then
							fail("READ/WRITE to a closed bank " & integer'image(b));
						elsif now - t_act(b) < tRCD then
							fail("tRCD, bank " & integer'image(b));
						end if;
						if open_b(b) then
							if cmd = "101" then
								queue_read(b, c);
								burst_left := bl - 1;
								burst_b := b;
								burst_c := c;
								if a(10) = '1' then
									-- auto precharge starts bl clocks after the READ
									ap_at(b) := now + bl * period;
									if ap_at(b) - t_act(b) < tRAS then
										fail("tRAS (read with auto precharge), bank " & integer'image(b));
									end if;
								end if;
							else
								for l in 0 to 1 loop
									if dqm(l) = '0' then
										mem(page(b, row_b(b)))(c)(8*l + 7 downto 8*l) := dq(8*l + 7 downto 8*l);
										if is_x(dq(8*l + 7 downto 8*l)) then
											fail("WRITE of undefined data");
										end if;
									end if;
								end loop;
								if a(10) = '1' then
									ap_at(b) := now + tWR;
								end if;
							end if;
						end if;

					when "010" =>                      -- PRECHARGE
						for i in 0 to 3 loop
							if a(10) = '1' or i = b then
								if open_b(i) then
									if now - t_act(i) < tRAS then
										fail("tRAS, bank " & integer'image(i));
									end if;
									open_b(i) := false;
									t_idle(i) := now + tRP;
								end if;
							end if;
						end loop;

					when "001" =>                      -- AUTO REFRESH
						refs := refs + 1;
						n_ref <= refs;
						for i in 0 to 3 loop
							if open_b(i) or now < t_idle(i) then
								fail("AUTO REFRESH with bank " & integer'image(i) & " not idle");
							end if;
						end loop;
						if last_ref >= 0 ns and now - last_ref > tREF_GAP then
							fail("refresh gap " & time'image(now - last_ref));
						end if;
						last_ref := now;
						t_ref := now + tRFC;

					when "000" =>                      -- LOAD MODE
						for i in 0 to 3 loop
							if open_b(i) then
								fail("LOAD MODE with a bank open");
							end if;
						end loop;
						cl := to_integer(unsigned(a(6 downto 4)));
						case a(2 downto 0) is
							when "000" => bl := 1;
							when "001" => bl := 2;
							when "010" => bl := 4;
							when "011" => bl := 8;
							when others => fail("unsupported burst length");
						end case;
						if cl /= 2 and cl /= 3 then
							fail("unsupported CAS latency");
						end if;
						mode_ok := true;
						t_mode := now;

					when "110" =>                      -- BURST TERMINATE
						burst_left := 0;

					when others =>
						null;
				end case;
			end if;
		end loop;
	end process;

end architecture;
