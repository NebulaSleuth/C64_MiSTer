-- -----------------------------------------------------------------------
--
--                                 FPGA 64
--
--     A fully functional commodore 64 implementation in a single FPGA
--
-- -----------------------------------------------------------------------
-- Peter Wendrich (pwsoft@syntiac.com)
-- http://www.syntiac.com/fpga64.html
-- -----------------------------------------------------------------------
--
-- System runs on 32 Mhz
-- The VIC-II runs in 4 cycles of first 16 cycles.
-- The CPU runs in the last 16 cycles. Effective cpu speed is 1 Mhz.
-- 
-- -----------------------------------------------------------------------
-- Dar 08/03/2014 
--
-- Based on fpga64_cone
-- add external selection for 15KHz(TV)/31KHz(VGA)
-- add external selection for power on NTSC(60Hz)/PAL(50Hz)
-- add external conection in/out for IEC signal
-- add sid entity 
-- -----------------------------------------------------------------------
-- 
-- Alexey Melnikov 2021
-- 
-- add dma engine
-- implement up to 4x turbo of C128 and smart types.
-- add user port signals
-- various fixes and tweaks
-- 
-- -----------------------------------------------------------------------


library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.std_logic_unsigned.ALL;
use IEEE.numeric_std.all;
use work.vicx_pkg.all;

-- -----------------------------------------------------------------------

entity fpga64_sid_iec is
port(
	clk32       : in  std_logic;
	clk64       : in  std_logic;    -- twice clk32, in phase: the fast CPU's memories
	reset_n     : in  std_logic;
	bios        : in  std_logic_vector(1 downto 0);
	
	pause       : in  std_logic := '0';
	pause_out   : out std_logic;

	-- keyboard interface (use any ordinairy PS2 keyboard)
	ps2_key     : in  std_logic_vector(10 downto 0);
	kbd_reset   : in  std_logic := '0';
	shift_mod   : in  std_logic_vector(1 downto 0);

	-- external memory
	ramAddr     : out unsigned(15 downto 0);
	ramDin      : in  unsigned(7 downto 0);
	ramDout     : out unsigned(7 downto 0);
	ramCE       : out std_logic;
	ramWE       : out std_logic;

	io_cycle    : out std_logic;
	cpu_done    : out std_logic;    -- the CPU's bus cycle ends: the CPU takes it (no repeat)
	ext_cycle   : out std_logic;
	refresh     : out std_logic;
	sdram_slot  : out std_logic;  -- first state of each SDRAM slot
	sdram_vx_ok : out std_logic;  -- slot VIC-X may use when its owner is idle

	cia_mode    : in  std_logic;
	-- the Ultimate's turbo (u64turbo.vhd): mode Off, C128 / TurboEnable,
	-- Smart / Manual, U64 registers; the menu's speed (an index of the
	-- Ultimate's table) and badline timing (1: on)
	turbo_mode  : in  std_logic_vector(1 downto 0);
	turbo_idx   : in  unsigned(3 downto 0);
	turbo_bl    : in  std_logic;
	disk_access : in  std_logic := '0';

	-- C64 RAM's fast port (c64_ram.sv port A): the fast CPU's own accesses
	fram_addr   : out unsigned(15 downto 0);
	fram_we     : out std_logic;
	fram_din    : out unsigned(7 downto 0);
	fram_q      : in  unsigned(7 downto 0) := (others => '1');

	-- VGA/SCART interface
	vic_variant : in  std_logic_vector(1 downto 0);
	ntscMode    : in  std_logic;
	hsync       : out std_logic;
	vsync       : out std_logic;
	palette     : in  unsigned(2 downto 0);
	r           : out unsigned(7 downto 0);
	g           : out unsigned(7 downto 0);
	b           : out unsigned(7 downto 0);

	-- VIC-X
	vicx_enable : in  std_logic := '1';
	vicx_xram_mb: in  std_logic_vector(7 downto 0) := x"00";
	-- VIC-X's VRAM, through the SDRAM controller's VIC-X port
	vx_req      : out std_logic;
	vx_we       : out std_logic;
	vx_addr     : out std_logic_vector(24 downto 0);
	vx_din      : out std_logic_vector(15 downto 0);
	vx_be       : out std_logic_vector(1 downto 0);
	vx_ack      : in  std_logic := '0';
	vx_rdata    : in  std_logic_vector(63 downto 0) := (others => '0');
	vx_rvalid   : in  std_logic := '0';
	vx_miss     : out std_logic;
	vicx_win_hit  : out std_logic;                       -- an XRAM window takes the access
	vicx_win_addr : out std_logic_vector(24 downto 0);   -- ... at this SDRAM address

	-- cartridge port
	game        : in  std_logic;
	exrom       : in  std_logic;
	io_rom      : in  std_logic;
	io_ext      : in  std_logic;
	io_data     : in  unsigned(7 downto 0);
	irq_n       : in  std_logic;
	nmi_n       : in  std_logic;
	nmi_ack     : out std_logic;
	romL        : out std_logic;
	romH        : out std_logic;
	UMAXromH 	: out std_logic;
	IOE			: out std_logic;
	IOF			: out std_logic;
	freeze_key  : out std_logic;
	mod_key     : out std_logic;
	tape_play   : out std_logic;
	tape_rew    : out std_logic;
	tape_stop   : out std_logic;
	tape_ff     : out std_logic;
	tape_reset_counter : out std_logic;

	-- dma access
	dma_req     : in  std_logic := '0';
	dma_cycle   : out std_logic;
	dma_addr    : in  unsigned(15 downto 0) := (others => '0');
	dma_dout    : in  unsigned(7 downto 0) := (others => '0');
	dma_din     : out unsigned(7 downto 0);
	dma_we      : in  std_logic := '0';
	irq_ext_n   : in  std_logic := '1';

	-- joystick interface
	joyA        : in  std_logic_vector(6 downto 0);
	joyB        : in  std_logic_vector(6 downto 0);
	pot1        : in  std_logic_vector(7 downto 0);
	pot2        : in  std_logic_vector(7 downto 0);
	pot3        : in  std_logic_vector(7 downto 0);
	pot4        : in  std_logic_vector(7 downto 0);

	--SID
	audio_l     : out std_logic_vector(17 downto 0);
	audio_r     : out std_logic_vector(17 downto 0);
	sid_filter  : in  std_logic_vector(1 downto 0);
	sid_ver     : in  std_logic_vector(1 downto 0);
	sid_mode    : in  unsigned(2 downto 0);
	sid_cfg     : in  std_logic_vector(3 downto 0);
	sid_fc_off_l: in  std_logic_vector(12 downto 0);
	sid_fc_off_r: in  std_logic_vector(12 downto 0);
	sid_ld_clk  : in  std_logic;
	sid_ld_addr : in  std_logic_vector(11 downto 0);
	sid_ld_data : in  std_logic_vector(15 downto 0);
	sid_ld_wr   : in  std_logic;
	sid_digifix : in  std_logic;
	
	-- USER
	pb_i        : in  unsigned(7 downto 0);
	pb_o        : out unsigned(7 downto 0);
	pa2_i       : in  std_logic;
	pa2_o       : out std_logic;
	pc2_n_o     : out std_logic;
	flag2_n_i   : in  std_logic;
	sp2_i       : in  std_logic;
	sp2_o       : out std_logic;
	sp1_i       : in  std_logic;
	sp1_o       : out std_logic;
	cnt2_i      : in  std_logic;
	cnt2_o      : out std_logic;
	cnt1_i      : in  std_logic;
	cnt1_o      : out std_logic;

	-- IEC
	iec_data_o	: out std_logic;
	iec_data_i	: in  std_logic;
	iec_clk_o	: out std_logic;
	iec_clk_i	: in  std_logic;
	iec_atn_o	: out std_logic;
	
	c64rom_addr : in  std_logic_vector(13 downto 0);
	c64rom_data : in  std_logic_vector(7 downto 0);
	c64rom_wr   : in  std_logic;

	cass_motor  : out std_logic;
	cass_write  : out std_logic;
	cass_sense  : in  std_logic;
	cass_read   : in  std_logic
);
end fpga64_sid_iec;

-- -----------------------------------------------------------------------

architecture rtl of fpga64_sid_iec is
-- System state machine
type sysCycleDef is (
	CYCLE_EXT0, CYCLE_EXT1, CYCLE_EXT2, CYCLE_EXT3,
	CYCLE_DMA0, CYCLE_DMA1, CYCLE_DMA2, CYCLE_DMA3,
	CYCLE_EXT4, CYCLE_EXT5, CYCLE_EXT6, CYCLE_EXT7,
	CYCLE_VIC0, CYCLE_VIC1, CYCLE_VIC2, CYCLE_VIC3,
	CYCLE_CPU0, CYCLE_CPU1, CYCLE_CPU2, CYCLE_CPU3,
	CYCLE_CPU4, CYCLE_CPU5, CYCLE_CPU6, CYCLE_CPU7,
	CYCLE_CPU8, CYCLE_CPU9, CYCLE_CPUA, CYCLE_CPUB,
	CYCLE_CPUC, CYCLE_CPUD, CYCLE_CPUE, CYCLE_CPUF
);

signal sysCycle     : sysCycleDef := sysCycleDef'low;
signal preCycle     : sysCycleDef := sysCycleDef'low;
signal sysEnable    : std_logic;
signal rfsh_cycle   : unsigned(1 downto 0);

signal dma_active   : std_logic;

signal phi0_cpu     : std_logic;
signal cpuHasBus    : std_logic;

signal baLoc        : std_logic;
signal ba_dma       : std_logic;
signal aec          : std_logic;

signal enableCpu    : std_logic;
signal enableVic    : std_logic;
signal enablePixel  : std_logic;
signal enableSid    : std_logic;

signal irq_cia1     : std_logic;
signal irq_cia2     : std_logic;
signal irq_vic      : std_logic;

signal systemWe     : std_logic;
signal pulseWr_io   : std_logic;
signal systemAddr   : unsigned(15 downto 0);

signal cs_io        : std_logic;
signal cs_vic       : std_logic;
signal cs_sid       : std_logic;
signal cs_color     : std_logic;
signal cs_cia1      : std_logic;
signal cs_cia2      : std_logic;
signal cs_ram       : std_logic;
signal cpuWe        : std_logic;
signal cpuWe_pre    : std_logic;
signal cpuAddr      : unsigned(15 downto 0);
signal cpuAddr_pre  : unsigned(15 downto 0);
signal cpuDi        : unsigned(7 downto 0);
signal cpuDo        : unsigned(7 downto 0);
signal cpuDo_pre    : unsigned(7 downto 0);
signal cpuIO        : unsigned(7 downto 0);
signal io_data_i    : unsigned(7 downto 0);
signal ioe_i        : std_logic;
signal iof_i        : std_logic;

signal io_enable    : std_logic;
signal cpu_cyc      : std_logic;    -- the bus cycle's memory access (ramCE)
signal cpu_en_cyc   : std_logic;    -- ... and it ends a CPU cycle
signal cpu_cyc_s    : std_logic_vector(1 downto 0);

-- the fast CPU (the Ultimate's turbo): see "6510 CPU / DMA"
signal t_n          : natural range 1 to 32;
signal t_bl         : std_logic;
signal t_engine     : std_logic;
signal t_claim      : std_logic;
signal t_dout       : unsigned(7 downto 0);
signal t_wr         : std_logic;
signal f_on         : std_logic;    -- the fast CPU runs in this C64 cycle
signal f_ram        : std_logic;    -- the CPU's access is C64 RAM (fast)
signal f_rom        : std_logic;    -- ... BASIC or KERNAL ROM (fast)
signal f_cls        : std_logic;    -- ... fast, and the fast CPU runs
signal f_acc        : natural range 0 to 63 := 0;
signal f_tok        : std_logic := '0';
signal f_go         : std_logic;
signal f_rdy        : std_logic;
signal f_busy       : std_logic;
signal f_di         : unsigned(7 downto 0);
signal romData      : unsigned(7 downto 0);
signal cpu_di       : unsigned(7 downto 0);
signal cpu_rdy_m    : std_logic;

signal reset        : std_logic := '1';

-- CIA signals
signal enableCia_p  : std_logic;
signal enableCia_n  : std_logic;
signal cia1Do       : unsigned(7 downto 0);
signal cia2Do       : unsigned(7 downto 0);
signal cia1_pai     : unsigned(7 downto 0);
signal cia1_pao     : unsigned(7 downto 0);
signal cia1_pbi     : unsigned(7 downto 0);
signal cia1_pbo     : unsigned(7 downto 0);
signal cia2_pai     : unsigned(7 downto 0);
signal cia2_pao     : unsigned(7 downto 0);
signal cia2_pbi     : unsigned(7 downto 0);
signal cia2_pbo     : unsigned(7 downto 0);
signal cia2_pbe     : unsigned(7 downto 0);

signal todclk       : std_logic;

-- video
signal vicColorIndex: unsigned(3 downto 0);

-- VIC-X
signal vicx_reset   : std_logic;
signal vicx_cs      : std_logic;
signal vicx_wr      : std_logic;
signal vicx_rd      : std_logic;
signal vicx_claim   : std_logic;
signal vicx_dout    : std_logic_vector(7 downto 0);
signal vicx_irq     : std_logic;
signal vicx_stock   : rgb_array;
signal vicx_rgb_in  : std_logic_vector(23 downto 0);
signal vicx_rgb_out : std_logic_vector(23 downto 0);
signal vicx_line    : std_logic;
signal vicx_frame   : std_logic;
signal vicRasterY   : unsigned(8 downto 0);
signal vicRasterY_d : unsigned(8 downto 0);
signal vicColorBg   : std_logic;
signal vicColorWin  : std_logic;
signal vicColorBorder : std_logic;
signal vicx_nobadl : std_logic;          -- VIC-X v2 (X8): no badlines on this line
signal vicx_hidegfx : std_logic;         -- VIC-X v2 (X8): VIC-II graphics hidden on this line
signal vicx_pix     : std_logic;
signal vicx_halt    : std_logic;
signal vicx_halt_s  : std_logic := '0';
signal vicx_pend    : std_logic;    -- VIC-X's DMA may be about to touch C64 RAM
signal vicx_port_rdy: std_logic_vector(1 downto 0);
signal vicx_pw      : std_logic;
signal vicx_pw_hold : std_logic := '0';
signal vicx_pw_n    : unsigned(7 downto 0) := (others => '0');
signal cpu_rdy      : std_logic;
signal win_hit_i    : std_logic;
signal cpu_ba       : std_logic;    -- BA as the CPU sees it: the VIC-II's, and VIC-X DMA
signal vic_hsync    : std_logic;
signal vic_vsync    : std_logic;
signal vic_r        : unsigned(7 downto 0);
signal vic_g        : unsigned(7 downto 0);
signal vic_b        : unsigned(7 downto 0);
signal cpuDi_bus    : unsigned(7 downto 0);
signal cs_vic_ii    : std_logic;
signal vicBus       : unsigned(7 downto 0);
signal vicDi        : unsigned(7 downto 0);
signal vicDiAec     : unsigned(7 downto 0);
signal vicAddr      : unsigned(15 downto 0);
signal vicData      : unsigned(7 downto 0);
signal lastVicDi    : unsigned(7 downto 0);
signal vicAddr1514  : unsigned(1 downto 0);
signal colorData    : unsigned(3 downto 0);
signal colorDataAec : unsigned(3 downto 0);
signal t_phi2       : std_logic;
signal turbo_state  : std_logic;

-- SID signals
signal sid_do       : unsigned(7 downto 0);
signal sid_sel_l    : std_logic;
signal sid_sel_r    : std_logic;
signal pot_x1       : std_logic_vector(7 downto 0);
signal pot_y1       : std_logic_vector(7 downto 0);
signal pot_x2       : std_logic_vector(7 downto 0);
signal pot_y2       : std_logic_vector(7 downto 0);

component sid_top
	port (
		reset         : in  std_logic;
		clk           : in  std_logic;
		ce_1m         : in  std_logic;

		cs            : in  std_logic_vector(1 downto 0);
		we            : in  std_logic;
		addr          : in  unsigned(4 downto 0);
		data_in       : in  unsigned(7 downto 0);
		data_out      : out unsigned(7 downto 0);

		pot_x_l       : in  std_logic_vector(7 downto 0) := (others => '0');
		pot_y_l       : in  std_logic_vector(7 downto 0) := (others => '0');
		pot_x_r       : in  std_logic_vector(7 downto 0) := (others => '0');
		pot_y_r       : in  std_logic_vector(7 downto 0) := (others => '0');

		audio_l       : out std_logic_vector(17 downto 0);
		audio_r       : out std_logic_vector(17 downto 0);

		ext_in_l      : in  std_logic_vector(17 downto 0);
		ext_in_r      : in  std_logic_vector(17 downto 0);

		fc_offset_l   : in  std_logic_vector(12 downto 0);
		fc_offset_r   : in  std_logic_vector(12 downto 0);

		filter_en     : in  std_logic_vector(1 downto 0);
		mode          : in  std_logic_vector(1 downto 0);
		cfg           : in  std_logic_vector(3 downto 0);

		ld_clk        : in  std_logic;
		ld_addr       : in  std_logic_vector(11 downto 0);
		ld_data       : in  std_logic_vector(15 downto 0);
		ld_wr         : in  std_logic
  );
end component;

component mos6526
	PORT (
		clk           : in  std_logic;
		mode          : in  std_logic := '0'; -- 0 - 6526 "old", 1 - 8521 "new"
		phi2_p        : in  std_logic;
		phi2_n        : in  std_logic;
		res_n         : in  std_logic;
		cs_n          : in  std_logic;
		rw            : in  std_logic; -- '1' - read, '0' - write
		rs            : in  unsigned(3 downto 0);
		db_in         : in  unsigned(7 downto 0);
		db_out        : out unsigned(7 downto 0);
		pa_in         : in  unsigned(7 downto 0);
		pa_out        : out unsigned(7 downto 0);
		pa_oe         : out unsigned(7 downto 0);
		pb_in         : in  unsigned(7 downto 0);
		pb_out        : out unsigned(7 downto 0);
		pb_oe         : out unsigned(7 downto 0);
		flag_n        : in  std_logic;
		pc_n          : out std_logic;
		tod           : in  std_logic;
		sp_in         : in  std_logic;
		sp_out        : out std_logic;
		cnt_in        : in  std_logic;
		cnt_out       : out std_logic;
		irq_n         : out std_logic
	);
end component; 

begin

-- -----------------------------------------------------------------------
-- Local signal to outside world
-- -----------------------------------------------------------------------

io_cycle <= '1' when
	(sysCycle >= CYCLE_EXT0 and sysCycle <= CYCLE_EXT3) or
	(sysCycle >= CYCLE_EXT4 and sysCycle <= CYCLE_EXT7 and rfsh_cycle /= "00")  else '0';

-- -----------------------------------------------------------------------
-- System state machine, controls bus accesses
-- and triggers enables of other components
-- -----------------------------------------------------------------------

sysCycle <= preCycle when sysEnable = '1' else CYCLE_EXT4;
pause_out <= not sysEnable;

process(clk32)
begin
	if rising_edge(clk32) then
		preCycle <= sysCycleDef'succ(preCycle);
		if preCycle = sysCycleDef'high then
			preCycle <= sysCycleDef'low;
			if sysEnable = '1' then
				rfsh_cycle <= rfsh_cycle + 1;
			end if;
		end if;
		
		refresh <= '0';
		if preCycle = sysCycleDef'pred(CYCLE_EXT4) and rfsh_cycle = "00" then
			sysEnable <= not pause;
			refresh <= '1';
		end if;
	end if;
end process;

process(clk32)
begin
	if rising_edge(clk32) then
		if preCycle = sysCycleDef'high then
			reset <= not reset_n;
		end if;
	end if;
end process;

-- PHI0/2-clock emulation
process(clk32)
begin
	if rising_edge(clk32) then
		if sysCycle = sysCycleDef'pred(CYCLE_CPU0) then
			phi0_cpu <= '1';
			if f_on = '1' then
				-- the fast CPU's bus cycles wait while BA is low: it can write
				-- at any time, not only in the three cycles after BA fell
				cpuHasBus <= cpu_ba;
			elsif cpu_ba = '1' or (cpuWe = '1' and dma_active = '0') or (ba_dma = '1' and dma_active = '1') then
				cpuHasBus <= '1';
			end if;
		end if;
		if sysCycle = sysCycleDef'high then
			phi0_cpu <= '0';
			cpuHasBus <= '0';
		end if;
	end if;
end process;

process(clk32)
begin
	if rising_edge(clk32) then
		enableVic <= '0';
		enableCia_n <= '0';
		enableCia_p <= '0';
		enableSid <= '0';

		case sysCycle is
		when CYCLE_VIC2 =>
			enableVic <= '1';
		when CYCLE_CPUE =>
			enableVic <= '1';
		when CYCLE_CPUC =>
			enableCia_n <= '1';
		when CYCLE_CPUF =>
			enableCia_p <= '1';
			enableSid <= '1';
		when others =>
			null;
		end case;
	end if;
end process;

-- -----------------------------------------------------------------------
-- Color RAM
-- -----------------------------------------------------------------------
colorram: entity work.spram
generic map (
	DATA_WIDTH => 4,
	ADDR_WIDTH => 10
)
port map (
	clk => clk32,
	we => cs_color and pulseWr_io,
	addr => systemAddr(9 downto 0),
	data => cpuDo(3 downto 0),
	q => colorData
);

-- -----------------------------------------------------------------------
-- PLA and bus-switches
-- -----------------------------------------------------------------------
buslogic: entity work.fpga64_buslogic
port map (
	clk => clk32,
	romclk => clk64,
	reset => reset,
	bios => bios,

	cpuHasBus => cpuHasBus,
	aec => aec,

	bankSwitch => cpuIO(2 downto 0),

	game => game,
	exrom => exrom,
	io_rom => io_rom,
	io_ext => io_ext or sid_sel_r,
	io_data => io_data_i,

	romData_o => romData,

	ramData => ramDin,
	win_hit => win_hit_i,

	cpuWe => cpuWe,
	cpuAddr => cpuAddr,
	cpuData => cpuDo,
	vicAddr => vicAddr,
	vicData => vicData,
	sidData => sid_do,
	colorData => colorData,
	cia1Data => cia1Do,
	cia2Data => cia2Do,
	lastVicData => lastVicDi,

	systemWe => systemWe,
	systemAddr => systemAddr,
	dataToCpu => cpuDi_bus,
	dataToVic => vicDi,

	io_enable => io_enable,

	cs_vic => cs_vic,
	cs_sid => cs_sid,
	cs_color => cs_color,
	cs_cia1 => cs_cia1,
	cs_cia2 => cs_cia2,
	cs_ram => cs_ram,
	cs_ioE => ioe_i,
	cs_ioF => iof_i,
	cs_romL => romL,
	cs_romH => romH,
	cs_UMAXromH => UMAXromH,

	c64rom_addr => c64rom_addr,
	c64rom_data => c64rom_data,
	c64rom_wr => c64rom_wr
);

IOE <= ioe_i;
IOF <= iof_i;
cs_io <= cs_vic or cs_sid or cs_color or cs_cia1 or cs_cia2 or ioe_i or iof_i;

process(clk32)
begin
	if rising_edge(clk32) then
		pulseWr_io <= '0';
		if cpuWe = '1' then
			if sysCycle = CYCLE_CPUC then
				pulseWr_io <= '1';
			end if;
		end if;
	end if;
end process;

-- -----------------------------------------------------------------------
-- VIC-II video interface chip
-- -----------------------------------------------------------------------
process(clk32)
begin
	if rising_edge(clk32) then
		if phi0_cpu = '1' then
			if cpuWe = '1' and cs_vic = '1' then
				vicBus <= cpuDo;
			else
				vicBus <= x"FF";
			end if;
		end if;
	end if;
end process;

-- In the first three cycles after BA went low, the VIC reads
-- $ff as character pointers and
-- as color information the lower 4 bits of the opcode after the access to $d011.
vicDiAec <= vicBus when aec = '0' else vicDi;
colorDataAec <= cpuDi(3 downto 0) when aec = '0' else colorData;

vic: entity work.video_vicii_656x
generic map (
	registeredAddress => true,
	emulateRefresh => true,
	emulateLightpen => true,
	emulateGraphics => true
)			
port map (
	clk => clk32,
	reset => reset,
	enaPixel => enablePixel,
	enaData => enableVic,
	phi => phi0_cpu,
	
	baSync => '0',
	ba => baLoc,
	ba_dma => ba_dma,

	mode6569 => (not ntscMode),
	mode6567old => '0',
	mode6567R8 => ntscMode,
	mode6572 => '0',
	variant => vic_variant,

	-- $D030 is u64turbo's now (mode C128 / TurboEnable)
	turbo_en => '0',
	turbo_state => turbo_state,
	
	cs => cs_vic_ii,
	we => cpuWe,
	lp_n => cia1_pbi(4),

	aRegisters => cpuAddr(5 downto 0),
	diRegisters => cpuDo,
	di => vicDiAec,
	diColor => colorDataAec,
	do => vicData,

	vicAddr => vicAddr(13 downto 0),
	addrValid => aec,
	
	hsync => vic_hsync,
	vsync => vic_vsync,
	colorIndex => vicColorIndex,
	colorBg => vicColorBg,
	colorWin => vicColorWin,
	colorBorder => vicColorBorder,
	nobadl      => vicx_nobadl,
	hidegfx     => vicx_hidegfx,
	debugY => vicRasterY,

	irq_n => irq_vic
);

c64colors: entity work.fpga64_rgbcolor
port map (
	palette => palette,
	index => vicColorIndex,
	r => vic_r,
	g => vic_g,
	b => vic_b
);

-- -----------------------------------------------------------------------
-- VIC-X
-- -----------------------------------------------------------------------

-- the core's C64 palette, for palette entries 0-15
vicx_stock_colors: for i in 0 to 15 generate
	signal sr, sg, sb : unsigned(7 downto 0);
begin
	stock: entity work.fpga64_rgbcolor
	port map (
		palette => palette,
		index => to_unsigned(i, 4),
		r => sr,
		g => sg,
		b => sb
	);
	vicx_stock(i) <= std_logic_vector(sr & sg & sb);
end generate;

-- I/O accesses happen in CYCLE_CPUC; the CPU takes its data three clocks
-- later.  Only accesses that complete (the CPU or DMA owns the bus) count,
-- so a read held by BA does not step a port twice.
vicx_cs <= cs_vic and vicx_enable;
vicx_wr <= '1' when sysCycle = CYCLE_CPUC and cpuHasBus = '1' and cpuWe = '1' else '0';
vicx_rd <= '1' when sysCycle = CYCLE_CPUC and cpuHasBus = '1' and cpuWe = '0' and vicx_pw = '0' else '0';

-- A read of a data port (P0_DATA $D04F, P1_DATA $D053) waits for its byte.
-- VIC-X fetches a port's 8-byte block from the SDRAM ahead of the reads, but a
-- read right after the port's address was set, or while the blitter's writes
-- are queued before the fetch, can come first, and would get $FF.  VIC-X says
-- when the byte is there (port_rdy); until then the read is not strobed and
-- the CPU is held by RDY and repeats it in the next cycle.  A read that has
-- waited 255 cycles is made anyway.  The REU's own accesses (dma_active) are
-- not held: it does not stop for RDY.
vicx_pw <= '1' when vicx_cs = '1' and vicx_claim = '1' and cpuHasBus = '1' and cpuWe = '0' and dma_active = '0'
                    and ((cpuAddr(7 downto 0) = x"4F" and vicx_port_rdy(0) = '0')
                      or (cpuAddr(7 downto 0) = x"53" and vicx_port_rdy(1) = '0'))
                    and vicx_pw_n /= x"FF" else '0';
process(clk32)
begin
	if rising_edge(clk32) then
		if sysCycle = CYCLE_CPUC then
			vicx_pw_hold <= vicx_pw;
			if vicx_pw = '1' then
				vicx_pw_n <= vicx_pw_n + 1;
			else
				vicx_pw_n <= (others => '0');
			end if;
		end if;
		if reset = '1' then
			vicx_pw_hold <= '0';
			vicx_pw_n <= (others => '0');
		end if;
	end if;
end process;
cpu_rdy <= cpu_ba and not vicx_pw_hold;
vicx_reset <= reset or not vicx_enable;

cs_vic_ii <= cs_vic and not vicx_claim;
cpuDi <= unsigned(vicx_dout) when vicx_claim = '1' else
         t_dout when t_claim = '1' else
         cpuDi_bus;

-- line and frame strobes from the VIC-II's raster counter
process(clk32)
begin
	if rising_edge(clk32) then
		vicRasterY_d <= vicRasterY;
		vicx_pix <= enablePixel;     -- the VIC-II's pixel outputs change now
		vicx_line <= '0';
		vicx_frame <= '0';
		if vicRasterY /= vicRasterY_d then
			vicx_line <= '1';
			if vicRasterY = 0 then
				vicx_frame <= '1';
			end if;
		end if;
	end if;
end process;

vicx_rgb_in <= std_logic_vector(vic_r & vic_g & vic_b);

-- a VIC-X DMA transfer that touches C64 RAM holds the CPU like BA does (the
-- 6510 stops at its next read cycle); the transfer itself goes through
-- VIC-X's SDRAM port.  VIC-X raises and drops its halt at any clock, so it
-- is taken once a cycle, a state before cpuHasBus is decided: RDY and
-- cpuHasBus then agree for the whole cycle.  With the halt used as it came,
-- one dropped in the middle of a cycle let the CPU go on in a cycle in
-- which it did not have the bus; a read from ROM then got the RAM under it
-- (an interrupt in the KERNAL while a copy from C64 RAM ended, with turbo
-- on: tests/hw/turbo_irq.s in the VIC-X repository).
-- VIC-X raises the halt only once it has decoded a descriptor, some clocks
-- after the DMA_CMD write (more for a list entry, read from VRAM); until
-- then dma_pend is high, and it holds the CPU as well.
process(clk32)
begin
	if rising_edge(clk32) then
		if sysCycle = CYCLE_VIC2 then
			vicx_halt_s <= vicx_halt or vicx_pend;
		end if;
	end if;
end process;
cpu_ba <= baLoc and not vicx_halt_s;
vicx_win_hit <= win_hit_i and cpuHasBus;

vicx: entity work.vicx
generic map (
	VRAM_BITS   => 17,
	CAP_SPR     => 128,
	CAP_SPRLINE => 32,
	CAP_FEAT    => x"3F",          -- the v1 features, and the v2.1 frame latch (bit 5, CTRL bit 6)
	CAP_BLIT    => x"DF",          -- optional blitter operations: all five, start fractions (bit 6), DMA fault and protected lists (bit 7)
	CAP_FEAT2   => x"A0",          -- VIC-X v2.0: the maths unit (X6, bit 5) and no badlines (X8, bit 7)
	EXT_VRAM    => true
)
port map (
	clk         => clk32,
	reset       => vicx_reset,
	vic_cs      => vicx_cs,
	cpu_addr    => std_logic_vector(cpuAddr(9 downto 0)),
	cpu_din     => std_logic_vector(cpuDo),
	cpu_wr      => vicx_wr,
	cpu_rd      => vicx_rd,
	claim       => vicx_claim,
	cpu_dout    => vicx_dout,
	irq         => vicx_irq,
	xram_mb     => vicx_xram_mb,
	stock_rgb   => vicx_stock,
	frame_start => vicx_frame,
	line_start  => vicx_line,
	vic_idx     => std_logic_vector(vicColorIndex),
	vic_rgb     => vicx_rgb_in,
	pix_ce      => vicx_pix,
	raster_y    => std_logic_vector(vicRasterY),
	vic_bg      => vicColorBg,
	vic_win     => vicColorWin,
	vic_border  => vicColorBorder,
	vic_nobadl  => vicx_nobadl,
	vic_hidegfx => vicx_hidegfx,
	rgb_out     => vicx_rgb_out,
	vx_req      => vx_req,
	vx_we       => vx_we,
	vx_addr     => vx_addr,
	vx_din      => vx_din,
	vx_be       => vx_be,
	vx_ack      => vx_ack,
	vx_rdata    => vx_rdata,
	vx_rvalid   => vx_rvalid,
	vx_miss     => vx_miss,
	port_rdy    => vicx_port_rdy,
	cpu_halt    => vicx_halt,
	dma_pend    => vicx_pend,
	bus_addr    => std_logic_vector(cpuAddr),
	win_hit     => win_hit_i,
	win_addr    => vicx_win_addr
);

r <= unsigned(vicx_rgb_out(23 downto 16));
g <= unsigned(vicx_rgb_out(15 downto 8));
b <= unsigned(vicx_rgb_out(7 downto 0));

-- the mixer adds one clock: delay the syncs to match
process(clk32)
begin
	if rising_edge(clk32) then
		hsync <= vic_hsync;
		vsync <= vic_vsync;
	end if;
end process;

process(clk32)
begin
	if rising_edge(clk32) then
		if sysCycle = CYCLE_VIC3 then
			lastVicDi <= vicDi;
		end if;
	end if;
end process;

-- VIC bank to address lines
-- 
-- The glue logic on a C64C will generate a glitch during 10 <-> 01
-- generating 00 (in other words, bank 3) for one cycle.
--
-- When using the data direction register to change a single bit 0->1
-- (in other words, decreasing the video bank number by 1 or 2),
-- the bank change is delayed by one cycle. This effect is unstable.
process(clk32)
begin
	if rising_edge(clk32) then
		if phi0_cpu = '0' and enableVic = '1' then
			vicAddr1514 <= not cia2_pao(1 downto 0);
		end if;
	end if;
end process;

-- emulate only the first glitch (enough for Undead from Emulamer)
vicAddr(15 downto 14) <= "11" when ((vicAddr1514 xor not cia2_pao(1 downto 0)) = "11") and (cia2_pao(0) /= cia2_pao(1)) else not unsigned(cia2_pao(1 downto 0));

-- Pixel timing
process(clk32)
begin
	if rising_edge(clk32) then
		enablePixel <= '0';
		if sysCycle = CYCLE_VIC2
		or sysCycle = CYCLE_EXT2
		or sysCycle = CYCLE_DMA2
		or sysCycle = CYCLE_EXT6
		or sysCycle = CYCLE_CPU2
		or sysCycle = CYCLE_CPU6
		or sysCycle = CYCLE_CPUA
		or sysCycle = CYCLE_CPUE then
			enablePixel <= '1';
		end if;
	end if;
end process;

-- -----------------------------------------------------------------------
-- SID
-- -----------------------------------------------------------------------

--	Right SID Port: Same,DE00,D420,D500,DF00

sid_sel_l <= cs_sid when sid_mode(2 downto 1) /= 1 else (cs_sid and ((not sid_mode(0) and not cpuAddr(5)) or (sid_mode(0) and not cpuAddr(8))));
sid_sel_r <= sid_sel_l when sid_mode = 0 else ioe_i when sid_mode = 1 else iof_i when sid_mode = 4 else (cs_sid and not sid_sel_l);
io_data_i <= io_data when io_ext = '1' else sid_do when sid_sel_r = '1' else (others => '1');

pot_x1 <= (others => '1' ) when cia1_pao(6) = '0' else not pot1;
pot_y1 <= (others => '1' ) when cia1_pao(6) = '0' else not pot2;
pot_x2 <= (others => '1' ) when cia1_pao(7) = '0' else not pot3;
pot_y2 <= (others => '1' ) when cia1_pao(7) = '0' else not pot4;

sid : sid_top
port map (
	reset => reset,
	clk => clk32,
	ce_1m => enableSid,
	we => pulseWr_io,
	cs => sid_sel_r & sid_sel_l,
	addr => cpuAddr(4 downto 0),
	data_in => cpuDo,
	data_out => sid_do,
	pot_x_l => pot_x1 and pot_x2,
	pot_y_l => pot_y1 and pot_y2,

	audio_l => audio_l,
	audio_r => audio_r,

	ext_in_l(17) => sid_ver(0) and sid_digifix,
	ext_in_l(16 downto 0) => (others => '0'),

	ext_in_r(17) => sid_ver(1) and sid_digifix,
	ext_in_r(16 downto 0) => (others => '0'),

	filter_en => sid_filter,
	mode    => sid_ver,
	cfg     => sid_cfg,
	
	fc_offset_l => sid_fc_off_l,
	fc_offset_r => sid_fc_off_r,

	ld_clk  => sid_ld_clk,
	ld_addr => sid_ld_addr,
	ld_data => sid_ld_data,
	ld_wr   => sid_ld_wr
);

-- -----------------------------------------------------------------------
-- CIAs
-- -----------------------------------------------------------------------
cia1: mos6526
port map (
	clk => clk32,
	mode => cia_mode,
	phi2_p => enableCia_p,
	phi2_n => enableCia_n,
	res_n => not reset,
	cs_n => not cs_cia1,
	rw => not cpuWe,

	rs => cpuAddr(3 downto 0),
	db_in => cpuDo,
	db_out => cia1Do,

	pa_in => cia1_pai,
	pa_out => cia1_pao,
	pb_in => cia1_pbi,
	pb_out => cia1_pbo,

	flag_n => cass_read,
	sp_in => sp1_i,
	sp_out => sp1_o,
	cnt_in => cnt1_i,
	cnt_out => cnt1_o,

	tod => todclk,

	irq_n => irq_cia1
);

cia2: mos6526
port map (
	clk => clk32,
	mode => cia_mode,
	phi2_p => enableCia_p,
	phi2_n => enableCia_n,
	res_n => not reset,
	cs_n => not cs_cia2,
	rw => not cpuWe,

	rs => cpuAddr(3 downto 0),
	db_in => cpuDo,
	db_out => cia2Do,

	pa_in => cia2_pai and cia2_pao,
	pa_out => cia2_pao,
	pb_in => (pb_i and not cia2_pbe) or (cia2_pbo and cia2_pbe),
	pb_out => cia2_pbo,
	pb_oe => cia2_pbe,

	flag_n => flag2_n_i,
	pc_n => pc2_n_o,

	sp_in => sp2_i,
	sp_out => sp2_o,
	cnt_in => cnt2_i,
	cnt_out => cnt2_o,

	tod => todclk,

	irq_n => irq_cia2
);

serialBus: process(clk32)
begin
	if rising_edge(clk32) then
		if sysCycle = CYCLE_EXT5 then
			cia2_pai(7) <= iec_data_i and not cia2_pao(5);
			cia2_pai(6) <= iec_clk_i and not cia2_pao(4);
		end if;
	end if;
end process;

cia2_pai(5 downto 0) <= "111" & pa2_i & "11";

iec_data_o <= not cia2_pao(5);
iec_clk_o  <= not cia2_pao(4);
iec_atn_o  <= not cia2_pao(3);

pb_o  <= cia2_pbo;
pa2_o <= cia2_pao(2);

process(clk32)
variable sum: integer range 0 to 33000000;
begin
	if rising_edge(clk32) then
		if reset = '1' then
			todclk <= '0';
			sum := 0;
		elsif ntscMode = '1' then
			sum := sum + 120;
			if sum >= 32727266 then
				sum := sum - 32727266;
				todclk <= not todclk;
			end if;
		else
			sum := sum + 100;
			if sum >= 31527954 then
				sum := sum - 31527954;
				todclk <= not todclk;
			end if;
		end if;
	end if;
end process;

-- -----------------------------------------------------------------------
-- 6510 CPU / DMA
-- -----------------------------------------------------------------------
--
-- The fast CPU (the Ultimate's turbo, u64turbo.vhd).  With turbo off the CPU
-- makes one access a C64 cycle, in the bus cycle (CYCLE_CPUC), as ever.
-- With turbo on, an access to C64 RAM or to BASIC or KERNAL ROM is a fast
-- cycle: C64 RAM is block RAM (c64_ram.sv, port A, fram_*) and the ROMs are
-- block RAM read on clk64, so the CPU can make one every clock (32 a C64
-- cycle), paced to u64turbo's n by f_acc.  The T65 puts out its next address
-- at the clk32 edge that ends an enabled clock; the memories take it at the
-- clk64 edge half a clock later and their data is there at the clock's end,
-- where the T65, enabled in that clock (f_go), takes it.  Every other access (I/O, colour RAM, cartridge ROM and I/O,
-- char ROM, VIC-X's XRAM windows, Ultimax) waits for the bus cycle, and it
-- takes it only with the bus (cpuHasBus, which then follows BA alone):
-- as on the Ultimate, "the rest of the PHI2 cycle, or the next cycle".
--
-- BA: with badline timing on (u64turbo's bl_on) BA low holds the fast reads
-- as it holds the 6510 (T65 Rdy; writes go on); with it off they go on.
-- VIC-X's DMA into C64 RAM holds them in either case (vicx_halt, vicx_pend), from its start.  The
-- REU's DMA (dma_active) stops the CPU, the fast one too.

f_on <= t_engine and sysEnable and not dma_active and not reset;

-- which accesses are fast (the same decode as fpga64_buslogic's)
process(cpuAddr_pre, cpuWe_pre, cpuIO, exrom, game, win_hit_i)
	variable bank : unsigned(2 downto 0);
begin
	bank := cpuIO(2 downto 0);
	f_ram <= '0';
	f_rom <= '0';
	if win_hit_i = '0' and not (exrom = '1' and game = '0') then
		case cpuAddr_pre(15 downto 12) is
			when X"8" | X"9" =>
				if not (exrom = '0' and bank(1 downto 0) = "11") then
					f_ram <= '1';                       -- else cartridge ROML
				end if;
			when X"A" | X"B" =>
				if exrom = '0' and game = '0' and bank(1) = '1' then
					null;                               -- cartridge ROMH
				elsif cpuWe_pre = '0' and bank(1 downto 0) = "11" then
					f_rom <= '1';                       -- BASIC
				else
					f_ram <= '1';
				end if;
			when X"D" =>
				if bank(1 downto 0) = "00" then
					f_ram <= '1';
				elsif bank(2) = '1' then
					null;                               -- I/O
				elsif cpuWe_pre = '1' then
					f_ram <= '1';                       -- under the char ROM
				end if;                                 -- (char ROM reads: a bus cycle)
			when X"E" | X"F" =>
				if cpuWe_pre = '0' and bank(1) = '1' then
					f_rom <= '1';                       -- KERNAL
				else
					f_ram <= '1';
				end if;
			when others =>
				f_ram <= '1';
		end case;
	end if;
end process;

f_cls  <= f_on and (f_ram or f_rom);
-- (the fast reads look at VIC-X's halt as it is, too: a program that starts
-- a DMA into C64 RAM and reads its destination at once must not get there
-- before the DMA, though the halt is taken only once a C64 cycle)
f_rdy  <= (baLoc or not t_bl) and not (vicx_halt_s or vicx_halt or vicx_pend);
f_busy <= cpu_cyc_s(0) or cpu_cyc_s(1) or enableCpu;
f_go   <= f_cls and f_tok and not f_busy and (cpuWe_pre or f_rdy);
f_di   <= romData when f_rom = '1' else fram_q;

fram_addr <= cpuAddr_pre;
fram_din  <= cpuDo_pre;
fram_we   <= f_go and f_ram and cpuWe_pre;

process(clk32)
	variable acc : natural range 0 to 63;
begin
	if rising_edge(clk32) then
		-- n fast cycles a C64 cycle (32 clocks): a token every 32/n clocks
		acc := f_acc + t_n;
		if acc >= 32 then
			acc := acc - 32;
			f_tok <= '1';
		elsif f_go = '1' then
			f_tok <= '0';
		end if;
		f_acc <= acc;
		if f_on = '0' then
			f_acc <= 0;
			f_tok <= '0';
		end if;
	end if;
end process;

-- a fast cycle's data and RDY (f_go looked at f_rdy for a read already)
cpu_di    <= f_di when f_go = '1' else cpuDi;
cpu_rdy_m <= '1' when f_go = '1' else cpu_rdy;

cpu: entity work.cpu_6510
port map (
	clk => clk32,
	reset => reset,
	enable => (enableCpu or f_go) and not dma_active,
	nmi_n => irq_cia2 and nmi_n,
	nmi_ack => nmi_ack,
	irq_n => irq_cia1 and irq_vic and irq_n and irq_ext_n and not vicx_irq,
	rdy => cpu_rdy_m,

	di => cpu_di,
	addr => cpuAddr_pre,
	do => cpuDo_pre,
	we => cpuWe_pre,

	diIO => cpuIO(7) & cpuIO(6) & cpuIO(5) & cass_sense & cpuIO(3) & "111",
	doIO => cpuIO
);

cass_motor <= cpuIO(5);
cass_write <= cpuIO(3);

-- the Ultimate's turbo: mode, speed and registers
t_phi2 <= '1' when sysCycle = CYCLE_CPUF else '0';
t_wr <= '1' when sysCycle = CYCLE_CPUC and cpuHasBus = '1' and cpuWe = '1' and dma_active = '0' else '0';

turbo: entity work.u64turbo
generic map (
	MAX_N => 32
)
port map (
	clk       => clk32,
	reset     => reset,
	phi2      => t_phi2,
	mode      => turbo_mode,
	menu_idx  => turbo_idx,
	menu_bl   => turbo_bl,
	disk      => disk_access,
	cs        => cs_vic,
	cia2      => cs_cia2,
	addr      => cpuAddr(7 downto 0),
	we        => cpuWe,
	wr        => t_wr,
	din       => cpuDo,
	vicx_owns => vicx_claim,
	claim     => t_claim,
	dout      => t_dout,
	n         => t_n,
	bl_on     => t_bl,
	engine    => t_engine
);

ramDout <= cpuDo;
ramAddr <= systemAddr;
ramWE   <= systemWe when sysCycle >= CYCLE_CPU0 else '0';
ramCE   <= cs_ram when sysCycle = CYCLE_VIC0 or cpu_cyc = '1' else '0';
-- the bus cycle's access: the CPU's (not a fast one: that is done), the
-- VIC-II's in PHI2, or the REU's
cpu_cyc <= '1' when sysCycle = CYCLE_CPUC and (io_enable = '1' or cs_ram = '1')
                    and not (f_cls = '1' and cpuHasBus = '1') else '0';
-- ... and the CPU's cycle ends with it; with the fast CPU on only an access
-- that is not fast, and only with the bus
cpu_en_cyc <= '1' when sysCycle = CYCLE_CPUC and (io_enable = '1' or cs_ram = '1')
                       and (f_on = '0' or (cpuHasBus = '1' and f_cls = '0')) else '0';

cpu_done <= enableCpu and not dma_active;

process(clk32)
begin
	if rising_edge(clk32) then
		cpu_cyc_s <= cpu_cyc_s(0) & cpu_en_cyc;
		enableCpu <= cpu_cyc_s(1);
		io_enable <= io_enable and not enableCpu;

		if sysCycle = CYCLE_EXT0 then
			io_enable <= '1';
		end if;

		-- 2 points to register DMA request before CPU cycles.
		if sysCycle = CYCLE_EXT1 or sysCycle = CYCLE_EXT5 then
			dma_active <= dma_req;
		end if;
	end if;
end process;

cpuAddr <= cpuAddr_pre when dma_active = '0' else dma_addr;
cpuDo   <= cpuDo_pre   when dma_active = '0' else dma_dout;
cpuWe   <= cpuWe_pre   when dma_active = '0' else dma_we;

ext_cycle <= '1' when (sysCycle >= CYCLE_DMA0 and sysCycle <= CYCLE_DMA3) else '0';

-- SDRAM slots for VIC-X: a C64 cycle is 8 slots of 4 states.  VIC-X may use
-- the REU slot and the three slots the old 2x-4x turbo had, when their owner
-- has nothing to do: their requests always start in the slot's first state.
-- With C64 RAM in block RAM (c64_ram.sv) the CPU never takes CPU0/4/8 now, so
-- turbo leaves VIC-X all three.
sdram_slot <= '1' when (sysCycleDef'pos(sysCycle) mod 4) = 0 else '0';
sdram_vx_ok <= '1' when sysCycle = CYCLE_DMA0 or sysCycle = CYCLE_CPU0
                     or sysCycle = CYCLE_CPU4 or sysCycle = CYCLE_CPU8 else '0';
dma_cycle <= '1' when (sysCycle >= CYCLE_CPU0 and sysCycle <= CYCLE_CPUF) and cpuHasBus = '1' and dma_active = '1' else '0';
dma_din   <= cpuDi;

-- -----------------------------------------------------------------------
-- Keyboard
-- -----------------------------------------------------------------------
Keyboard: entity work.fpga64_keyboard
port map (
	clk => clk32,
	
	reset => kbd_reset,
	ps2_key => ps2_key,

	joyA => not unsigned(joyA(6 downto 0)),
	joyB => not unsigned(joyB(6 downto 0)),
	pai => cia1_pao,
	pbi => cia1_pbo,
	pao => cia1_pai,
	pbo => cia1_pbi,
	
	shift_mod => shift_mod,

	restore_key => freeze_key,
	tape_play => tape_play,
	tape_rew => tape_rew,
	tape_stop => tape_stop,
	tape_ff => tape_ff,
	tape_reset_counter => tape_reset_counter,
	mod_key => mod_key,
	backwardsReadingEnabled => '1'
);

end architecture;
