# ReRamsey

ReRamsey replaces RAMSEY, the DRAM controller of the Amiga 3000 and Amiga
4000 (Commodore part 390541, revision -07). It is a small board built around a
Xilinx XC95144XL CPLD. A PLCC-84 plug on its bottom side goes into the RAMSEY
socket on the mainboard.

**Status:** both boards run in a machine. The v2 board is in an Amiga 3000
(68030 at 25 MHz, 16 MB of 60 ns fast page mode SIMMs): it boots AmigaOS 3.2
from a cold start, and standard mode, skip mode, page mode, burst mode and
fast page miss all work there. A v1 board runs in a second machine with a
68030 and static column DRAMs, in standard mode and in page mode. Not tried
on a machine yet: an Amiga 4000, accelerator boards, 16 MHz, 256K×4 DRAMs and
80 ns DRAMs.

The firmware also passes a timing simulation of the fitted CPLD on both
boards, at 16 and 25 MHz, with 256K and 1M DRAMs and with 80 ns and 60 ns
parts. The testbench models an A3000: 68030, Gary, Super DMAC, and Super
Buster as bus master for a Zorro III card.

## Features

ReRamsey follows the Commodore RAMSEY specification (390541-07, in `Docs/`):

- standard mode: 5 clocks per access at 25 MHz, 4 clocks at 16 MHz;
- skip mode: 4 clocks per access at 25 MHz (needs 60 ns DRAMs);
- page mode: 3 clocks for a read or a write to the DRAM row that is already
  open;
- 68030 burst mode, with or without wrap;
- CAS-before-RAS refresh, rate set in the control register;
- control register at `$00DE0003`;
- version register at `$00DE0043`, reads `$0F` like RAMSEY-07;
- DMA address counter for the Super DMAC at `$00DD000C` (A3000 only; the
  A4000 has no Super DMAC and does not use it).

### Control register (`$00DE0003`)

| Bit | Function | After reset |
|-----|----------|-------------|
| 0 | page mode | 0 |
| 1 | burst mode | 0 |
| 2 | wrap | 0 |
| 3 | DRAM size: 1 = 1M×4, 0 = 256K×4 | from the RSIZE jumper |
| 4 | skip mode (4 clocks at 25 MHz) | 0 |
| 6:5 | refresh every 154 / 238 / 380 clocks / off (00 / 01 / 10 / 11) | 00 at 16 MHz, 01 at 25 MHz |
| 7 | fast page miss (not in the Commodore chip, see below) | 0 |

Software sets the other bits after reset. Turn on skip mode only if all DRAMs
are 60 ns or faster.

### Page mode

With bit 0 set, RAMSEY leaves RAS low after an access. The DRAM row stays
open, and the next access to the same page (a page hit) skips the row address.
A page is 4 KB with 1M×4 DRAMs and 2 KB with 256K×4 DRAMs, as in the
Commodore chip.

| Access | Clocks |
|--------|--------|
| read or write, page hit | 3 |
| burst read, page hit | 3, then 2 for each further long word |
| page miss | 7 at 25 MHz (6 with skip mode), 6 at 16 MHz |

A miss costs two clocks more than a standard access, because the old row has
to be closed first. Page mode therefore only pays off when most accesses hit.

- A refresh closes the page. DRAMs allow RAS to stay low for 10 µs, so use
  the refresh rate the register has after reset (154 clocks at 16 MHz, 238 at
  25 MHz) while page mode is on.
- The specification asks for static column DRAMs. ReRamsey strobes CAS for
  every access, which fast page mode DRAMs accept as well. On a write to the
  open page, CAS falls in the middle of the access, on the rising clock edge:
  that is when the write data of the 68030 is valid.
- Kickstart tests for static column DRAMs at every reset: it turns page mode
  on, reads four long words from one page and leaves burst mode on if they
  are right. With ReRamsey that test passes with fast page mode DRAMs as
  well, so burst mode is on after booting with either kind.
- The Super DMAC never uses an open page. An open page is closed before the
  first DMA cycle, and no page stays open behind one, so DMA cycles have the
  same timing as with page mode off.

One timing differs from the Commodore chip: a page miss at 16 MHz takes 6
clocks instead of 5.

#### Fast page miss

Bit 7 of the control register shortens a page miss by one clock: 6 clocks at
25 MHz (5 with skip mode) and 5 at 16 MHz. RAS then stays high for one clock
instead of two before the new row is opened.

- At 25 MHz one clock is 40 ns. That is the RAS precharge time of 60 ns DRAMs
  and too short for slower ones (80 ns DRAMs need 60 ns), so set the bit only
  with 60 ns DRAMs. At 16 MHz one clock is 60 ns, which is enough for 80 ns
  DRAMs and what the Commodore chip does there.
- The bit only has an effect together with page mode. Like the rest of the
  register it is cleared at power-up and survives a keyboard reset.
- **Do not set it on a Commodore RAMSEY.** There, bit 7 is TEST. Both chips
  report version `$0F`, so software cannot tell them apart by that register.
  `tools/ramsey` tells them apart by how they take a register change, and
  only sets the bit on a ReRamsey.

A build without page mode is possible (`PAGE_MODE=false`, see `build.sh`).
Bits 0 and 7 then always read back 0. Kickstart's static column test waits
until bit 0 reads back as set, so an A3000 does not boot with such a build.

### Measured speed

Throughput of the fast RAM on the motherboard in 10^6 byte/s, measured with
`bustest` on an Amiga 3000 with a 68030 at 25 MHz and 60 ns fast page mode
SIMMs:

| Setting | Long word reads | Long word writes |
|---------|----------------:|-----------------:|
| Standard, 5 clocks | 11.6 | 15.3 |
| Skip mode | 13.2 (+14%) | 18.6 (+22%) |
| Skip mode and page mode | 15.3 (+32%) | 22.6 (+48%) |

- A Commodore RAMSEY-07 in the same machine is as fast in standard mode
  (11.7 and 15.3) and in skip mode (13.6 and 18.3). It gets no further with
  these SIMMs, because its page mode needs static column DRAMs.
- With the data burst of the 68030 switched on (`CPU DATABURST`), long word
  reads reach 16.8. Reads with `movem` get slower, 13.1 instead of 16.0.
- Fast page miss makes no measurable difference here: the test walks through
  memory in order and misses a page only once every 4 KB.

### Read data after the access

The read data stays on the bus after the 68030 has latched it: CAS of the
last long word stays low until the bus master takes AS away. For the 68030
that is one clock more (the Commodore chip holds CAS for three quarters of a
clock), and no access takes longer for it.

Super Buster needs this. As bus master for a Zorro III card, such as an A4091
or A4092 doing DMA, it keeps AS low after the termination and passes the data
on, unlatched, until the card has latched it. RAMSEY starts no new access in
that time. A refresh that becomes due waits as well, for 64 clocks at most;
after that it ends the hold.

### Power-up

`*PWRUP` only sets the control register to its defaults, which is what the
specification says it does. On the A3000 this pin is the `_FAIL` net, which
rises slowly after switching on (3.3 kΩ and 47 µF). The Commodore chip has a
Schmitt trigger input for it and the CPLD has not, so ReRamsey samples the
pin with the clock and resets nothing else with it. The DRAM state machine
starts in its idle state when the CPLD powers up, and from any state it does
not use it returns there on the next clock.

The control register also takes its defaults when the CPLD itself starts,
whatever `*PWRUP` does. That matters after programming the CPLD in the
running machine, where `*PWRUP` stays high.

### Changing the settings

`tools/ramsey/` has a Shell command for the Amiga that shows the register,
tries on the installed RAM which settings work, and sets them, bit 7
included. See `tools/ramsey/README.md`.

## Boards

| Board | Directory | Firmware | Notes |
|-------|-----------|----------|-------|
| v2 | `KiCAD_v2/` | `Logic/RAMSEY_v2.jed` | Recommended for new builds |
| v1 | `KiCAD/` | `Logic/RAMSEY_v1.jed` | For boards that are already built |

The v2 board:
- puts CPUCLK and AS on CPLD clock pins, which gives more timing margin;
- has the plug pads on the bottom side only, so the top side has room for
  artwork;
- has longer plug pads, which are easier to solder;
- adds a pogo-pin JTAG connector.

It measures 39.2 × 41.45 mm.

**Always program the JED file that matches the board.** The two boards use
different CPLD pins.

## Building a v2 board

### PCB

Gerbers and drill files are in
`KiCAD_v2/jlcpcb/production_files/GERBER-ReRamsey.zip`. The BOM and placement
file for JLCPCB are next to it, the unpacked Gerber files in
`KiCAD_v2/jlcpcb/gerber/`.

The board is a standard 2-layer PCB:
- 1.6 mm thick;
- 0.15 mm minimum track width and spacing;
- 0.3 mm minimum drill, with 0.6 mm vias.

### Parts

| Ref | Part | Package |
|-----|------|---------|
| IC2 | Xilinx XC95144XL-10TQ100 | TQFP-100 |
| IC3 | LD1117AS33 (3.3 V regulator) | SOT-223 |
| C1, C3 | 10 µF | 0805 |
| C2 | 100 nF | 0805 |
| C4–C7 | 100 nF | 0603 |
| IC1 | PLCC-84 plug, see below | |
| J1 | not fitted, for pogo pins; a 1×6 2.54 mm header also fits | |

### The plug

The board is soldered onto a PLCC-84 plug. You can print one using
[PLCCplug](https://github.com/reinauer/PLCCplug), which also lists the four
21-pin 1.27 mm right-angle headers it needs. The plug pads are on the bottom
side of the board.

The J1 edge of the board is the pin 1 side of the plug. When you insert the
board, its chamfered corner goes over the chamfered corner of the RAMSEY
socket.

### DRAM

The DRAMs have to be 80 ns or faster. Skip mode needs 60 ns.

## Programming

J1 is a row of six pads at 2.54 mm pitch on the edge of the board, made for
pogo pins:

| Pin | 1 | 2 | 3 | 4 | 5 | 6 |
|-----|---|---|---|---|---|---|
| Signal | TMS | TDI | TDO | TCK | GND | 3V3 |

Pin 1 is the square pad, marked with a triangle on the silkscreen.

1. Plug the board into the Amiga.
2. Switch the Amiga on. This powers the CPLD.
3. Program the JED file with a JTAG cable that works at 3.3 V, for example a
   Xilinx Platform Cable with iMPACT, or xc3sprog.
4. Switch the Amiga off and on again. The pins of the CPLD are switched off
   while it is programmed, so the DRAMs were not refreshed in that time.

Pin 6 is the 3.3 V reference for the programmer. Do not feed power into it.

Boards programmed with an earlier ReRamsey firmware should be updated. That
firmware ran 4-clock accesses at 25 MHz by giving the DRAMs only 40 ns of RAS
precharge, which is out of spec for 80 ns DRAMs (they need 60 ns).

## Building the firmware

Both JED files are built from the same `Logic/RAMSEY.vhd` with Xilinx ISE 14.7.
Only the pin files differ: `RAMSEY_v1.ucf` and `RAMSEY_v2.ucf`.

```sh
cd Logic
./build.sh        # both boards
./build.sh v2     # only one board
```

`build.sh` runs the ISE projects `ReRamsey.xise` (v1) and `ReRamsey_v2.xise`
(v2). All synthesis and fitter settings are in these project files, so opening
a project in the ISE GUI and running "Implement Design" gives the same JED
file. Change settings there, not in the script.

If ISE is not installed, `build.sh` runs it in a docker image instead. Set
`ISE_IMAGE` to choose the image (default: `ise-14-7:latest`).

The firmware nearly fills the CPLD. The pin files also say which function
block each internal signal goes into, because the fitter does not find a
placement by itself. After a change to `RAMSEY.vhd` this placement may have
to be redone: `./floorplan.sh v1` or `./floorplan.sh v2` does that.

### Simulation

`Logic/sim` has a testbench with models of the 68030, the DRAMs, Gary, the
Super DMAC and Super Buster. The DRAM model checks the datasheet timing.
`run_sim.sh` also puts the DRAM state machine into each of its unused states
and checks that the RAM works afterwards.

```sh
cd Logic/sim
./run_sim.sh            # simulate the VHDL
./run_postfit.sh v2     # simulate the fitted CPLD with worst-case timing
```

Run `../build.sh` before `run_postfit.sh`. Both scripts take testbench
settings as extra arguments, for example `TCLK_NS=60 RSPEED=0` for 16 MHz, or
`PAGE=0` for a build without page mode.

## Repository layout

| Directory | Contents |
|-----------|----------|
| `KiCAD_v2/` | v2 schematic, PCB, libraries and production files |
| `KiCAD/` | v1 schematic and PCB |
| `Logic/` | firmware source, pin files, JED files, build script |
| `Logic/sim/` | testbench and simulation scripts |
| `tools/ramsey/` | `ramsey`, an AmigaOS command to show, test and change the RAMSEY settings |
| `Docs/` | RAMSEY specification and Fat Ramsey reference material |

## License

- Gateware (`Logic/`): [BSD-2-Clause](https://opensource.org/license/bsd-2-clause).
- Hardware (`KiCAD/`, `KiCAD_v2/`):
  [CERN-OHL-P-2.0](https://ohwr.org/cern_ohl_p_v2.txt).
- Software (`tools/`): [BSD-2-Clause](https://opensource.org/license/bsd-2-clause).

Exceptions:
- `KiCAD_v2/PLCCplug.3dshapes/PLCCplug-84pin.wrl` comes from
  [PLCCplug](https://github.com/reinauer/PLCCplug) and is licensed under
  [CC BY-SA 4.0](http://creativecommons.org/licenses/by-sa/4.0/).
- The documents in `Docs/` are reference material from Commodore and are not
  covered by these licenses.
