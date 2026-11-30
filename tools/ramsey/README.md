# ramsey

A Shell command for the Amiga 3000 and 4000 that shows, tests and changes the
settings of the RAMSEY DRAM controller. It works with the Commodore chips
(rev D, "Ramsey-04", and rev G, "Ramsey-07") and with ReRamsey.

```
ramsey                      show the settings
ramsey PROBE                try which settings work on this machine
ramsey SKIP                 switch skip mode on (NOSKIP: off)
ramsey PAGE BURST WRAP      page mode, burst mode, burst wrap (NOPAGE, ...)
ramsey REFRESH=238          refresh every 154, 238 or 380 clocks
ramsey PAGE FASTMISS        fast page miss, ReRamsey only
ramsey SKIP RESIDENT=DEVS:ramsey.resident   also write a module for LoadModule
```

Template:
`PAGE=STATIC/S,NOPAGE=NOSTATIC/S,BURST/S,NOBURST/S,WRAP/S,NOWRAP/S,SKIP/S,NOSKIP/S,FASTMISS/S,NOFASTMISS/S,REFRESH/K,PROBE/S,RERAMSEY/S,FORCE/S,RESIDENT/K,QUIET/S`

## The settings

| Option | Bit | What it does | What it needs |
|--------|-----|--------------|---------------|
| `PAGE` | 0 | RAS stays low after an access; the next access to the same DRAM row takes 3 clocks | Commodore chip: static column DRAMs. ReRamsey: any DRAMs |
| `BURST` | 1 | RAMSEY answers the burst requests of the 68030: 2 clocks for each further long word | as `PAGE`, and the CPU has to ask for bursts (`CPU BURST`, `CPU DATABURST`) |
| `WRAP` | 2 | a burst that does not start on the first long word of its four wraps around to the long words before it. Without it, RAMSEY ends the burst at the last of the four | `BURST` |
| `SKIP` | 4 | 4 clocks for an access instead of 5 at 25 MHz | rev G; 60 ns DRAMs |
| `REFRESH=` | 6:5 | refresh every 154, 238 or 380 clocks, or `OFF` | `OFF` needs `FORCE`: the DRAMs lose their contents |
| `FASTMISS` | 7 | a page miss takes one clock less | ReRamsey with page mode; 60 ns DRAMs at 25 MHz |

`FASTMISS` is bit 7 of the control register. In a Commodore RAMSEY that bit
is TEST, so the program only sets it on a ReRamsey.

## Which RAMSEY is it?

The version register tells rev D (`$0D`, Ramsey-04) from rev G (`$0F`,
Ramsey-07). A ReRamsey reports `$0F` as well. The program tells the two
apart by how they take a change of the control register:

- A Commodore RAMSEY takes a changed bit over at its next refresh. Read right
  after the write, the register still shows the old value most of the time.
- ReRamsey loads the register during the write. The first read always shows
  the new value.

The program changes the wrap bit 32 times and looks at the first read after
each change. If the old value shows up even once, it is a Commodore chip.
Both values of the wrap bit are right for any RAM, and the register ends as
it was. With refresh switched off it cannot tell.

`RERAMSEY` overrides the result: with it, the program treats the chip as a
ReRamsey whatever it found.

RAMSEY keeps the register over a keyboard reset. Switching the Amiga off
sets it back. To get a setting at every start, put the command into
`S:User-Startup`, or use `RESIDENT`.

## Settings are tried before they are set

Page mode and burst mode with the wrong DRAMs, or skip mode with slow ones,
make the fast RAM return wrong data, and the Amiga crashes. So before `PAGE`,
`BURST`, `SKIP` or `FASTMISS` is switched on, the program tries the new
register value on a few long words in every bank of the motherboard RAM:
reads and writes in one DRAM row, in turns between two rows, and burst reads
through the data cache. If any of it comes back wrong, it says what, changes
nothing and returns 5.

The code for this runs from chip RAM, with interrupts off, the MMU off and
without a stack, so that it does not depend on the memory it is testing. The
memory is put back as it was.

`PROBE` tries every setting by itself and then all good ones together, and
prints the command that switches them on.

- The trial needs a 68030. With another CPU the settings can only be set
  with `FORCE`, untested.
- It is a short test, not a memory test. Skip mode with DRAMs that are just
  too slow can pass it. Run a memory test (ZIPTest, for example) with the
  setting on before you trust it.
- Do it with no disk activity. Other tasks are stopped for the trial and the
  program waits a moment first, but a SCSI transfer into the fast RAM during
  the trial of a setting that does not work would be corrupted.
- `FORCE` sets a value without a trial.

The earlier tools tested for static column DRAMs by writing in page mode and
reading back. With the data cache on, the cache answers that read, and the
test passes with any DRAMs.

## RESIDENT

`RESIDENT=<file>` writes a small resident module that makes the settings
named on the same command line (and only those bits). Loaded with
`LoadModule <file>`, it runs at every reset, before the system boots, until
the Amiga is switched off. It only acts on the RAMSEY revision it was written
for. The module can also be started from the Shell.

The settings are tried first, as always. A module that sets something the
RAM cannot do stops the Amiga from booting until it is switched off.

## Return codes

| Code | Meaning |
|------|---------|
| 0 | done |
| 5 | a setting failed its trial, or could not be tried; nothing was changed |
| 10 | wrong arguments, or the setting does not exist on this RAMSEY |
| 20 | no RAMSEY, or an unknown revision |

## Building

```
make
```

needs `m68k-amigaos-gcc` (AmigaPorts / bebbo toolchain) and `xxd`.
`ramsey.c` is the program. Two parts are in assembly because they have to
be: `probe.S`, the trial that runs from chip RAM, and `resident.S`, the
resident module.

## Where it comes from

It combines what four earlier programs did, with new code:

- `ramsey` 1.02 by Jukka Marin (Supervisor Software), 1991: page, burst, wrap
- `SetRamsey` 1.50 by Nic Wilson, 1991: the same, and the refresh rate
- `SpeedRamsey` 1.2a by Holger Lubitz, 1993: skip mode (toggle only)
- `SpeedRamsey` 1.0 by Christian Sauer, 2004: skip mode as a resident module

## Tested

On an Amiga 3000 (68030, 25 MHz) with a Commodore RAMSEY rev G and 16 MB of
60 ns fast page mode SIMMs: the display, the chip is recognised as a
Commodore one (the old value showed after 9 of 10 changes, for up to 8
reads), skip mode on and off, `PROBE` (skip mode passes; page mode and burst
mode fail, as they must with these DRAMs), the refusal of `PAGE` and of
`FASTMISS`, and the resident module started from the Shell.

Not tested yet: a ReRamsey (that it is recognised follows from its firmware,
not from a measurement), static column DRAMs, a RAMSEY rev D, an Amiga 4000,
`FASTMISS`, and the module loaded with LoadModule.

## License

[BSD-2-Clause](https://opensource.org/license/bsd-2-clause)
