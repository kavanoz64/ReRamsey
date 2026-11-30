# SPDX-License-Identifier: BSD-2-Clause
#
# ramsey for AmigaOS, built with m68k-amigaos-gcc (AmigaPorts / bebbo toolchain)
#
#   make            builds ramsey
#   make clean
#
# ramsey.c is the program. probe.S is the part that has to run from chip RAM
# without a stack (68030 code). resident.S is the module that "ramsey
# RESIDENT=..." writes; it is assembled here and built into the program.

CC     = m68k-amigaos-gcc
CFLAGS = -noixemul -m68020 -O2 -Wall

all: ramsey

resident.bin: resident.S
	$(CC) -m68020 -nostdlib -nostartfiles -s -o $@ resident.S

resident_bin.h: resident.bin
	xxd -i resident.bin > $@

probe.o: probe.S
	$(CC) -m68030 -c -o $@ probe.S

ramsey: ramsey.c probe.o resident_bin.h
	$(CC) $(CFLAGS) -o $@ ramsey.c probe.o

clean:
	rm -f ramsey probe.o resident.bin resident_bin.h

.PHONY: all clean
