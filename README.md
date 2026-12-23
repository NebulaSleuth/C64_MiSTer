# C64X: the MiSTer C64 core with VIC-X

This branch (`vicx`) adds VIC-X, a graphics and memory extension, to the
MiSTer Commodore 64 core, renamed C64X, with drives 8 and 9.
VIC-X's VHDL lives in its own repository, which the Quartus
project expects checked out next to this one:

    git clone https://github.com/NebulaSleuth/VIC-X.git
    git clone -b vicx https://github.com/NebulaSleuth/C64_MiSTer.git

Then build `C64.qpf` in Quartus 17.0 as usual. VIC-X's own VHDL is in
`../VIC-X/hdl` (listed in `files.qip`); the VIC-X port of the SDRAM
controller is `rtl/sdram_vicx.vhd`. The C64's RAM is block RAM here
(`rtl/c64_ram.sv`), which gives the CPU a turbo up to 32 MHz with the
C64 Ultimate's turbo registers (`rtl/u64turbo.vhd`; see "Turbo modes"
below). The specification is at
<https://extrastrength.com/vic-x-docs.html>.

The block is built as VIC-X v2.0 (`rtl/fpga64_sid_iec.vhd`): v1 with the
maths unit and the no-badlines bit, CAP_FEAT2 `$A0`, VERSION `$02`, 128
sprites and 32 on a line. The no-badlines bit reaches the VIC-II
(`rtl/video_vicII_656x.vhd`, `nobadl` and `hidegfx`): on a line with it
set there is no badline, and the VIC-II's character and bitmap pixels are
drawn as the `$D021` background. Like the rest of the core,
the VIC-X changes are under the GNU General Public License, version 2 or
later. This is not an official MiSTer release.

---

# C64 for [MiSTer](https://github.com/MiSTer-devel/Main_MiSTer/wiki)

Based on FPGA64 by Peter Wendrich with heavy later modifications by different people.

## Features
- C64 and C64GS modes
- C1541 read/write/format support in raw GCR mode (*.D64, *.G64)
- C1581 read/write support (*.D81)
- Parallel C1541 port for faster (~20x) loading time using DolphinDOS
- External IEC through USER_IO port
- Almost all cartridge formats (*.CRT)
- Direct file injection (*.PRG)
- Dual SID with several degrees of mixing 6581/8580 from stereo to mono
- Similar to 6581 and 8580 SID filters
- REU 16MB and GeoRAM 4MB memory expanders
- OPL2 sound expander
- Pause option when OSD is opened
- 4 joysticks mode
- Snac DB9 joysticks support (via UserIO) 
- RS232 with VIC-1011 and UP9600 modes either internal or through USER_IO
- Loadable Kernal/C1541 ROMs
- Special reduced border mode for 16:9 display
- Turbo up to 32 MHz: C128, Smart and the C64 Ultimate's turbo registers
- The C64 Ultimate's command interface (files on the SD card, REU loads, TCP/UDP sockets), with the MiSTer's Linux side as its firmware
- Real-time clock
- Drive OSD showing mount status, read/write activity and current track
- Complete C1530 Datasette implementation with on screen Counter and shortcuts keys

## Installation
Copy the *.rbf to the root of the SD card. Copy disks/carts to C64 folder.

## Usage

### Keyboard
Note: F2, F4, F6, F8, Left/Up keys automatically activate Shift key.

| Key                   | Function                                     |
|:---------------------:|----------------------------------------------|
| F9                    | Arrow-up key                                 |
| F10                   | = key                                        |
| F11                   | Restore key. Also special key in AR/FC carts |
| Alt, Tab              | C= key                                       |
| WIN + Cursor Up       | Tape Play / Stop                             |
| WIN + Cursor Down     | Tape Stop                                    |
| WIN + Cursor Left     | Tape Rewind                                  |
| WIN + Cursor Right    | Tape Fast Forward                            |
| WIN + Canc (or Del)   | Tape Counter Reset                           |
<br>

![keyboard-mapping](https://github.com/mister-devel/C64_MiSTer/blob/master/keymap.gif)

### Using without keyboard
If your controller has more than four buttons then you can map a couple of buttons to **Mod1** and **Mod2** to add twelve frequently used keys; for example, to skip the intros and start the game.

|                       | →           | ↓           | ←           | ↑           | Fire1    | Fire2   | Fire3   | Paddle                      |
|:---------------------:|:-----------:|:-----------:|:-----------:|:-----------:|:--------:|:-------:|:-------:|:---------------------------:|
| **Mod1**              | Cursor<br>→ | Cursor<br>↓ | Cursor<br>← | Cursor<br>↑ | Enter    | Space   | Esc     | Alt+ESC (LOAD"*" then RUN)  |
| **Mod2**              | 1           | 2           | 3           | 4           | 5        | 0       | Y       | N                           |
| **Mod1 + Mod2**       | F1          | F2          | F3          | F4          | F5       | F6      | F7      | F8                          |

With maps above and using Dolphin DOS you can issue **F7** to list the files on disk, then move cursor to required file, then issue **Alt+ESC** to load it and run.

### Loadable ROM
Alternative ROM can be loaded from OSD: Hardware->Load System ROM.
Format is simple concatenation of BASIC + Kernal.rom + C1541.rom

To create the ROM in DOS or Windows, gather your files in one place and use the following command from the DOS prompt. 
The easiest place to acquire the ROM files is from the VICE distribution. BASIC and KERNAL are in the C64 directory,
and dos1541 is in the Drives directory.

`COPY BASIC + KERNAL + dos1541 MYOWN.ROM /B`

To use JiffyDOS or another alternative kernel, replace the filenames with the name of your ROM or BIN file. (Note, you must use the 1541-II ROM. The ROM for the original 1541 only covers half the drive ROM and does not work with emulators.)

`COPY /B BASIC.bin +JiffyDOS_C64.bin +JiffyDOS_1541-II.bin MYOWN.ROM`

To confirm you have the correct image, the BOOT.ROM created must be exactly 32768 or 49152 (in case of 32KB C1541 ROM) bytes long. 

Two loadable ROM sets are provided: **DolphinDOS v2.0** and **SpeedDOS v2.7**. Both ROMs support the parallel Disk Port (more info below). DolphinDOS is the faster of the two.

For **C1581** you can use separate ROM with size up to 32768 bytes.

### Autoload the cartridge
In OSD->Hardware page you can choose Boot Cartridge, so every time a core is loaded, this cartridge will be loaded too.

### C1530 and tape support
In OSD->Load *.TAP and choose a TAP file. When a TAP is mounted, on OSD all the commands for managing the C1530 will appear and the keyboard shortcuts will also be enabled. For show counter on display (HDMI and CRT), enable Tape Counter on OSD and save settings. 

### Parallel Cable

A parallel disk cable allows much faster loading with DolphinDOS or SpeedDOS. The cable, RS232 modems, and extra joystick adapters share the C64 User Port, so they generally cannot use it at the same time. The core has a smart auto mode, which allows limited sharing: select **OSD->Drives->Parallel Cable** to control how the disk cable shares the C64 User Port with RS232 and extra joysticks:

* **Auto** (default): enables automatic sharing when a loaded **32 KB 1541 drive ROM** is selected, such as the supplied DolphinDOS or SpeedDOS ROM. Serial or parallel disk activity connects the cable. Otherwise, about half a second without disk activity returns the port to the selected expansion device. This allows using additional user port joysticks while still using fast loading.
* **On**: keeps the cable connected continuously, regardless of drive ROM size or whether the standard drive ROM is selected. RS232 and extra User Port joysticks are unavailable while On is selected.
* **Off**: disconnects the cable and leaves the User Port available to the selected expansion device. Serial IEC disk access remains available.

Select **On** to use a parallel cable with the standard KERNAL or other KERNALs without a 32 KB drive ROM, or for software using unusual 1541/C64 handshakes (e.g. FCOPY).

For DolphinDOS fast loading, set **OSD->Hardware->System ROM: Loadable**, load the provided [DolphinDOS_2.0.rom](releases/DolphinDOS_2.0.rom) through **System ROM: C64+C1541**, and select **Auto** or **On**. JiffyDOS uses fast serial transfers and does not require the parallel cable.

### Turbo modes

In C64X the C64's 64 KB of RAM is block RAM (`rtl/c64_ram.sv`) instead of
SDRAM. Every access that used to go to C64 RAM in the SDRAM (the VIC-II,
the CPU's bus cycles, the REU, the loader, VIC-X's DMA) goes there now, and
the CPU has a port of its own. In turbo the CPU makes its accesses to RAM
and to the BASIC and KERNAL ROMs as fast cycles, one every clock: up to
32 a C64 cycle, about 32 MHz. (The RAM's CPU port and the ROMs are read on
the 64 MHz clock, so a read is done in the middle of the CPU's clock.) Every other access (I/O, colour RAM,
cartridge ROM and I/O, the char ROM, VIC-X's registers and XRAM windows)
is a bus cycle: it waits for the next PHI2 cycle, and for BA. PHI2, the
VIC-II, the CIAs, the SID and the drives keep their rates. The old 2x-4x
turbo is gone, and VIC-X now always gets the three SDRAM slots it used.

**Turbo mode** (OSD, main page):

- **Off.**
- **C128/TurboEnable:** `$D030` bit 0 switches the turbo on, as on a C128
  in C64 mode and in the C64 Ultimate's "TurboEnable Bit" mode; `$D031`
  is there too (below).
- **Smart:** the turbo is always on, except for a short time after any disk
  access, so loading works.
- **U64 Registers:** the C64 Ultimate's "U64 Turbo Registers" mode:
  `$D031` sets the speed, so programs written for the Ultimate's turbo
  (Dume, X-Racer, OpenTyrian) switch it on themselves.

**Turbo speed:** 2 to 32 MHz, for C128/TurboEnable and Smart, and the
value `$D031` takes when `$D030` or the SuperCPU register `$D07B` switches
the turbo on. **Badline timing:** On (the default), the CPU's fast reads
wait while BA is low, as the 6510 waits; Off, they go on.

The registers (`rtl/u64turbo.vhd`, after the C64 Ultimate; in every mirror
of `$D000-$D3FF` that VIC-X does not use):

| Register | |
|---|---|
| `$D031` | bits 3-0 the speed, an index of the Ultimate's table (1, 2, 3, 4, 6, 8, 10, 12, 14, 16, 20, 24, 32, 40, 48, 64 MHz), bit 7 = 1 no badline stalls. Speeds over 32 MHz run at 32 MHz and read back as written. In the modes C128/TurboEnable and U64 Registers. |
| `$D030` | bit 0: 1 the menu's speed, 0 1 MHz. Reads `$FE` or `$FF`. In C128/TurboEnable. |
| `$D07A`, `$D07B` (writes) | the SuperCPU's normal and turbo speed. |

After a reset the registers clear and the CPU runs at 1 MHz for 2^22 PHI2
cycles (4.3 s PAL) whatever is set, as on the Ultimate. After a change of
the serial bus lines in `$DD00` or `$DD02` it runs at 1 MHz for 100 PHI2
cycles, so the KERNAL's serial code works at every speed.

Measured on a DE10-Nano (`tests/hw/turbo_speed.s` in the VIC-X repository):
a loop in RAM runs 31.6 times as fast at `$D031 = $0F` (32 MHz) as at
`$00`, and 33.8 times as fast at `$8F` (no badline stalls).

### RS232

Primary function of RS232 is emulated dial-up connection to old-fashioned BBS. **CCGMS Ultimate** is recommended (Don't use CCGMS 2021 - it's buggy version). It supports both standard 2400 VIC-1011 and more advanced UP9600 modes.

**Note:** DolphinDOS and SpeedDOS kernals have no RS232 routines so most RS232 software doesn't work with these kernals!

### GeoRAM
Supported up to 4MB of memory. GeoRAM is connected if no other cart is loaded. It's automatically disabled when cart is loaded, then enabled when cart unloaded.

### REU
Supported standard 512KB, expanded 2MB with wrapping inside 512KB blocks (for compatibility) and linear 16MB size with full 16MB counter wrap.
Support for REU files.

GeoRAM and REU don't conflict each other and can be both enabled.

### Command interface

The C64 Ultimate's command interface (UCI) at `$DF1C-$DF1F`, so programs
written for it work here: they open, read and write files, load files
straight into the REU, and use TCP and UDP sockets. Dume loads its next
level this way, OpenTyrian saves its game, and the Relay games (Arena,
X-Racer) reach their server.

The core (`rtl/uci_bridge.sv`) has the interface's registers and its 2 KB
buffer, as the Ultimate's gateware has them. The Ultimate's firmware part,
which runs the commands, is `tools/uci_bridge.py`, a Python program on the
MiSTer's Linux side; the two meet in DDR3 at `0x30800000`. It has the DOS
targets (1 and 2) and the network target (3):

- **Files:** paths as on an Ultimate: `/SD/...` is the SD card
  (`/media/fat`), `/Usb0/...` the first USB drive. A program starts in the
  folder of the file last loaded into the first file slot (as an Ultimate
  starts where its file browser is); home (`COPY_HOME_PATH`) is
  `/SD/games/C64X/` (`--home` changes it). Names match without regard to
  case, as on FAT.
- **REU loads:** `LOAD_REU` copies the open file into the REU at about
  1.7 MB a second (16 MB in about 10 s; an Ultimate takes 2-3 s). `SAVE_REU`
  is not there.
- **Network:** `OPEN_TCP`, `OPEN_UDP`, `OPEN_UDP_LOCAL`, `READ_SOCKET`,
  `WRITE_SOCKET`, `CLOSE_SOCKET`, `GET_IPADDR`, through Linux's own sockets.
  A read with nothing queued answers at once (`02,NO DATA`).
- Not there: disk mounting, the control target, `SAVE_REU`, `COPY_UI_PATH`.

To use it:

1. Copy `tools/uci_bridge.py` to `/media/fat/linux/` and add this line to
   `/media/fat/linux/user-startup.sh`, so it starts with the MiSTer:

   ```
   [[ -e /media/fat/linux/uci_bridge.py ]] && (setsid python3 /media/fat/linux/uci_bridge.py > /tmp/uci_bridge.log 2>&1 < /dev/null &)
   ```

2. Set **OSD->Hardware->Command interface: On**.

The registers are there only while the program runs (the core watches a
heartbeat); without it the core looks like a C64 without the interface, so
programs fall back as they do elsewhere. The program does nothing while
another core runs. It takes `$DF1C-$DF1F` from a cartridge or the REU
there, as on an Ultimate: leave it off with a cartridge that uses I/O 2.

### USER_IO pins

| USER_IO | USB 3.0 name | Signal name |
|:-------:|:-------------|:------------|
|   0     |    D+        | RS232 RX    |
|   1     |    D-        | RS232 TX    |
|   2     |    TX-       | IEC /CLK    |
|   3     |    GND_d     | IEC /RESET  |
|   4     |    RX+       | IEC /DATA   |
|   5     |    RX-       | IEC /ATN    |

All signals are 3.3V LVTTL and must be properly converted to required levels!
With a level converter this allows connecting the MisterFPGA for example to a real 1541 or printer!

### Real-time clock

RTC is PCF8583 connected to tape port.
To get real time in GEOS, copy CP-CLOCK64-1.3 from supplied [disk](https://github.com/mister-devel/C64_MiSTer/blob/master/releases/CP-ClockF83_1.3.D64) to GEOS system disk.

### 1541 Drive

The C64 core supports both C1541 and C1581 drives with D64, T64, G64 and D81 disk images. Up to two drives #8 and #9 can be enabled and used simultaneously. A simulated C1541 drive is auto-enabled for D64, T64 and G64 images, while the C1581 is enabled for D81 images.

Advanced C1541 features:
* Accurate low-level read logic based on original schematics
* Physical disk rotation simulation
* AGC flux events (weak bits)
* Drive Overlay: an optional OSD showing current track and read/write activity

Images mounted from inside zip files are strictly read only. For regular files, you can force write protection via the menu or by changing the file's read-only attribute. Caution: Changing the write-protect option for a drive only takes effect the next time you mount an image.
Use the supplied empty disks for saving or copying to. Saving to a mounted (and writeable) image is done seamlessly in the background, there is no need to open the F12 Menu to force a save.
You can monitor drive activity directly on-screen for both disk drives. The available modes are configurable via the drives menu: **Activity Only** (pops up only on activity), **If Mounted** (always visible if a disk is inserted),  and **Off**. The overlay shows the current track number and uses color coding to indicate reads (yellow), writes (red) and no activity (green).

The G64 format can accurately represent over 90% of original copy-protected software. However, getting protected software to load can sometimes be tricky. Always mount write protected, as some devious protections try to format your disk if they detect a copy and others even require being write protected to load. If a game fails to load, try the following steps:
* Use the standard C64 kernal (disable fast loaders).
* Toggle between PAL and NTSC modes via menu.
* Try alternate dumps of the disk (alts).
* Be patient! Some titles take a very long time to load.
* Try multiple times (some protections are unreliable even on original hardware).
* If all else fails, experiment with the drive speed and drive wobble settings.

Note: In some cases protected disk will not work yet, or fall outside the scope of what the G64 format can accurately capture.
