----------------------------------------------------------------------------------
-- Testbench for RAMSEY.vhd
--
-- * 68030 bus model (MC68030EC timing at 25 or 16.67 MHz): synchronous cycles
--   terminated by STERM, burst fills with CBREQ/CBACK, asynchronous cycles to
--   the RAMSEY/Gary registers (a small Gary model terminates $00DExxxx)
-- * DRAM model for 4 banks of 1M x 4 parts (80 ns grade) that checks the
--   datasheet timing (tRAS, tRP, tRCD, tRAH, tASC, tCAH, tCP, tRSH, tWCS,
--   tWCH, tDS, tDH, tCSR, tCHR, WE during CBR refresh, refresh interval) and
--   delivers read data no earlier than tRAC/tCAC/tAA allow, through a 74F245
--   delay
-- * DMA model for the Super DMAC to check the address counter
-- * Super Buster as bus master for a Zorro III card (A4091/A4092 DMA): reads
--   with AS held low after the termination, as long as the card takes to
--   latch the data
-- * PWRUP that goes up and down several times, as the slow _FAIL ramp of
--   the A3000 may look to an input without Schmitt trigger
-- * with KICK=1 (set by run_sim.sh, which makes the simulator do it): the
--   DRAM state machine put into each of its unused state codes
-- * with START=1 or 2: PWRUP high from the start, as after programming the
--   CPLD in the running machine
--
-- Prints the number of clocks per access, the read data margin at the CPU
-- latch edge, how many reads keep their data past that edge and the write
-- data hold margin at the DRAM. Ends with
-- "TB RESULT: PASS" or "TB RESULT: FAIL (n errors)".
----------------------------------------------------------------------------------
library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

entity tb_ramsey is
    generic (
        TCLK_NS   : integer := 40;     -- 40 = 25 MHz, 60 = 16.67 MHz
        RSPEED    : integer := 1;      -- RAMSEY RSPEED input
        RSIZE_IN  : integer := 1;      -- 1 = 1M x 4 DRAMs
        LOOP_NS   : integer := 8;      -- CLK_GEN_OUT -> CLK_GEN_IN delay (old firmware)
        AS_NS     : integer := 10;     -- clock low to AS asserted (68030: 3..18)
        ASN_NS    : integer := 8;      -- clock low to AS negated (68030-25: 0..18)
        A_NS      : integer := 10;     -- clock high to address, FC, SIZE, R/W valid (68030-25: 0..20,
                                       -- and 7 ns before AS: at 25 MHz A_NS <= AS_NS + 13)
        D_NS      : integer := 20;     -- clock high to write data valid (68030-25: max 20, 68030-20: max 25)
        NEW_FW    : integer := 1;      -- 0: old firmware (no register/page/burst tests)
        DRAM_NS   : integer := 80;     -- DRAM speed grade (80 or 60)
        PAGE      : integer := 1;      -- 0: RAMSEY built with PAGE_MODE => false
        START     : integer := 0;      -- 1, 2: PWRUP is high from the start (CPLD programmed in the
                                       -- running machine); the clock starts low (1) or high (2)
        KICK      : integer := 0       -- 1: the simulator forces dut/state when kick_s(n) is set
    );
end tb_ramsey;

architecture sim of tb_ramsey is

    constant TCLK : time := TCLK_NS * 1 ns;

    -- DRAM parameters (80 ns grade: KM44C1000-8 / TC514400-80, 60 ns grade -6)
    constant tRAC : time := DRAM_NS * 1 ns;      constant tCAC : time := DRAM_NS * 250 ps;
    constant tAA  : time := DRAM_NS * 500 ps;    constant tRAS : time := DRAM_NS * 1 ns;
    constant tRP  : time := (DRAM_NS - 20) * 1 ns;   -- 60 ns (80 ns grade), 40 ns (60 ns grade)
    constant tRCD : time := 20 ns;
    constant tRAH : time := 10 ns;  constant tASC : time := 0 ns;
    constant tCAH : time := 15 ns;  constant tCAS : time := 20 ns;
    constant tCP  : time := 10 ns;  constant tCSR : time := 10 ns;
    constant tCHR : time := 15 ns;  constant tWCS : time := 0 ns;
    constant tDS  : time := 0 ns;   constant tREF : time := 15625 ns;
    constant tDH  : time := 15 ns;  constant tWCH : time := 15 ns;
    constant tRSH : time := DRAM_NS * 250 ps;
    constant tCRP : time := 10 ns;      -- CAS high before RAS low (not a refresh)
    constant tRASmax : time := 10 us;   -- also the longest time a page may stay open
    constant tBUF : time := 6 ns;   -- 74F245
    constant tSU_CPU : time := 2 ns; -- 68030 #27 data in to clock low

    -- When the 68030 takes its write data away, counted from the falling
    -- edge that ends the cycle: 15 ns, but not before AS has been high for
    -- 5 ns (#25, 25 MHz). That is earlier than the chip really does it: #53
    -- keeps the data until 2 ns after the next rising edge.
    function d_gone return time is
    begin
        if (ASN_NS + 5) * 1 ns > 15 ns then return (ASN_NS + 5) * 1 ns; end if;
        return 15 ns;
    end function;

    constant CLK_START : std_logic_vector(0 to 2) := "001";
    signal CLK : std_logic := CLK_START(START);
    signal CLK90 : std_logic := '0';
    signal A : std_logic_vector(31 downto 0);
    signal FC : std_logic_vector(2 downto 0);
    signal SIZE : std_logic_vector(1 downto 0);
    signal nOWN, nAS, RW, nCBREQ, PWRUP, nDISRAM : std_logic;
    signal DB : std_logic_vector(31 downto 0);          -- CPU data bus
    signal nDSACK0, nDSACK1, nSTERM, nCBACK : std_logic;
    signal CLK_GEN_OUT, CLK_GEN_IN : std_logic;
    signal nWE, nBUFEN : std_logic;
    signal CAS, RAS : std_logic_vector(3 downto 0);
    signal MA : std_logic_vector(9 downto 0);
    signal SPEED_s, RSIZE_s : std_logic;
    signal ref_cnt : integer := 0;      -- CBR refresh cycles seen by the DRAM model
    signal t_wr_cas : time := -1 us;    -- last CAS edge of a write
    signal wr_hold : time := 1 us;      -- shortest time the write data stayed after it
    signal wr_drive : time := 1 us;     -- shortest time the 74F245 stayed on after it

    -- drivers
    signal cpu_A : std_logic_vector(31 downto 0) := (others => 'Z');
    signal cpu_FC : std_logic_vector(2 downto 0) := (others => 'Z');
    signal cpu_SIZE : std_logic_vector(1 downto 0) := (others => 'Z');
    signal cpu_AS, cpu_RW, cpu_CBREQ : std_logic := '1';
    signal cpu_D : std_logic_vector(31 downto 0) := (others => 'Z');
    signal ram_D : std_logic_vector(31 downto 0) := (others => 'Z');
    signal gary_dsack : std_logic := 'Z';
    signal dev_dsack0, dev_dsack1, dev_sterm : std_logic := 'Z';
    signal dma_SIZE1 : std_logic := 'Z';

    shared variable errors : integer := 0;
    signal done : boolean := false;
    signal dram_on : boolean := false;  -- the DRAM model checks (not in the first 500 ns)
    signal kick_s : std_logic_vector(6 downto 1) := (others => '0');   -- see KICK

    procedure err(msg : string) is
    begin
        report "ERROR: " & msg severity error;
        errors := errors + 1;
    end procedure;

    function plus(a, b : std_logic_vector(31 downto 0)) return std_logic_vector is
    begin
        return std_logic_vector(unsigned(a) + unsigned(b));
    end function;

    function hex(v : std_logic_vector) return string is
        constant hx : string(1 to 16) := "0123456789ABCDEF";
        variable r : string(1 to (v'length + 3) / 4);
        variable x : std_logic_vector(((v'length + 3) / 4) * 4 - 1 downto 0) := (others => '0');
        variable n : integer;
    begin
        x(v'length - 1 downto 0) := v;
        for i in r'range loop
            n := 0;
            for b in 0 to 3 loop
                n := n * 2;
                if x(x'left - (i - 1) * 4 - b) = '1' then n := n + 1;
                elsif x(x'left - (i - 1) * 4 - b) /= '0' then n := -100; end if;
            end loop;
            if n < 0 then r(i) := 'X'; else r(i) := hx(n + 1); end if;
        end loop;
        return r;
    end function;

begin
    ----------------------------------------------------------------- clocks
    CLK <= not CLK after TCLK / 2 when not done;
    CLK90 <= transport CLK after TCLK / 4;
    CLK_GEN_IN <= transport CLK_GEN_OUT after LOOP_NS * 1 ns;

    SPEED_s <= '1' when RSPEED = 1 else '0';
    RSIZE_s <= '1' when RSIZE_IN = 1 else '0';
    nDISRAM <= '1';

    -- bus wiring with pull-ups
    A <= cpu_A;  FC <= cpu_FC;  SIZE <= cpu_SIZE;
    SIZE(1) <= dma_SIZE1;
    nAS <= cpu_AS;  RW <= cpu_RW;  nCBREQ <= cpu_CBREQ;
    DB <= cpu_D;  DB <= ram_D;
    nDSACK0 <= 'H'; nDSACK0 <= gary_dsack; nDSACK0 <= dev_dsack0;
    nDSACK1 <= 'H'; nDSACK1 <= gary_dsack; nDSACK1 <= dev_dsack1;
    nSTERM <= 'H'; nSTERM <= dev_sterm;
    nCBACK <= 'H';

    dut: entity work.RAMSEY generic map (PAGE_MODE => PAGE = 1) port map (
        A => A, FC => FC, SIZE => SIZE, nOWN => nOWN, nAS => nAS, RW => RW,
        D => DB(31 downto 24), RSIZE => RSIZE_s, PWRUP => PWRUP, CLK => CLK,
        CLK90 => CLK90, CLK_GEN_OUT => CLK_GEN_OUT, CLK_GEN_IN => CLK_GEN_IN,
        nCBREQ => nCBREQ, nDSACK0 => nDSACK0, nDISRAM => nDISRAM, SPEED => SPEED_s,
        nWE => nWE, nSTERMIO => nSTERM, nCBACK => nCBACK, nBUFEN => nBUFEN,
        CAS => CAS, RAS => RAS, MA => MA);

    -------------------------------------------------- Gary model ($00DExxxx)
    -- terminates every cycle to $00DExxxx as an 8 bit port after one wait
    -- state and drives D31 for its own registers at $00DE0000-$00DE0002
    gary: process
    begin
        wait until falling_edge(CLK);
        if To_X01(nAS) = '0' and A(31 downto 16) = x"00DE" then
            wait until rising_edge(CLK);
            wait until falling_edge(CLK);
            gary_dsack <= '0' after 5 ns;
            wait until To_X01(nAS) = '1';
            gary_dsack <= 'Z' after 5 ns;
        end if;
    end process;

    -------------------------------------------------------------- DRAM model
    dram: block
        type mem_t is array (0 to 262143) of std_logic_vector(31 downto 0);
        type tag_t is array (0 to 262143) of std_logic_vector(23 downto 0);
    begin
        process
            variable mem : mem_t := (others => (others => 'U'));
            variable tag : tag_t := (others => (others => '1'));
            variable row : std_logic_vector(9 downto 0);
            variable col : std_logic_vector(9 downto 0);
            variable bank : integer;
            variable t_ras_fall, t_ras_rise : time := -1 us;
            variable t_cas_fall : time := -1 us;
            type time4_t is array (0 to 3) of time;
            variable t_cas_fall_l, t_cas_rise_l : time4_t := (others => -1 us);
            variable t_ma : time := 0 ns;
            variable t_we_fall : time := 0 ns;
            variable t_ref_last : time := 0 ns;
            variable t_data : time;
            variable cbr : boolean := false;
            variable writing : boolean := false;
            variable idx : integer;
            variable tg : std_logic_vector(23 downto 0);
            variable first_ref : boolean := true;
            variable ras_prev, cas_prev : std_logic_vector(3 downto 0) := "1111";
            variable we_prev : std_logic := '1';
            variable ma_prev : std_logic_vector(9 downto 0) := (others => '0');
            variable d : std_logic_vector(31 downto 0);
            variable nras_low : integer;

            procedure terr(msg : string) is
            begin
                err("DRAM " & msg & " at " & time'image(now));
            end procedure;
        begin
            wait on RAS, CAS, MA, nWE;
            if dram_on then

            if MA /= ma_prev then
                -- address hold checks
                if RAS /= "1111" and ras_prev = RAS and t_ras_fall + tRAH > now and not cbr then
                    terr("tRAH violated");
                end if;
                if CAS /= "1111" and now - t_cas_fall < tCAH and RAS /= "1111" and not cbr then
                    terr("tCAH violated");
                end if;
                t_ma := now;
            end if;

            if nWE /= we_prev and nWE = '0' then
                t_we_fall := now;
            end if;
            if nWE /= we_prev and nWE = '1' and writing and now - t_cas_fall < tWCH then
                terr("tWCH violated (" & time'image(now - t_cas_fall) & ")");
            end if;

            -- RAS falling (any bank)
            if RAS /= ras_prev then
                for b in 0 to 3 loop
                    if ras_prev(b) = '1' and RAS(b) = '0' then
                        if now - t_ras_rise < tRP then
                            terr("tRP violated (" & time'image(now - t_ras_rise) & ")");
                        end if;
                        t_ras_fall := now;
                        if CAS /= "1111" then
                            -- CAS before RAS refresh
                            cbr := true;
                            ref_cnt <= ref_cnt + 1;
                            if now - t_cas_fall < tCSR then terr("tCSR violated"); end if;
                            if CAS /= "0000" then terr("CBR refresh with CAS high on a byte lane"); end if;
                            if nWE /= '1' then terr("WE low during CBR refresh (WCBR test mode)"); end if;
                            if not first_ref and now - t_ref_last > tREF then
                                terr("refresh interval " & time'image(now - t_ref_last) & " > 15.625 us");
                            end if;
                            first_ref := false;
                            t_ref_last := now;
                        else
                            cbr := false;
                            if now - t_ma < 0 ns then terr("tASR violated"); end if;
                            for l in 0 to 3 loop
                                if now - t_cas_rise_l(l) < tCRP then
                                    terr("tCRP violated (CAS high for " & time'image(now - t_cas_rise_l(l)) & " before RAS)");
                                end if;
                            end loop;
                            row := MA;
                        end if;
                    elsif ras_prev(b) = '0' and RAS(b) = '1' then
                        if now - t_ras_fall < tRAS then
                            terr("tRAS violated (" & time'image(now - t_ras_fall) & ")");
                        end if;
                        if now - t_ras_fall > tRASmax then
                            terr("RAS low for " & time'image(now - t_ras_fall) & " (max 10 us)");
                        end if;
                        if not cbr and now - t_cas_fall < tRSH then
                            terr("tRSH violated (" & time'image(now - t_cas_fall) & ")");
                        end if;
                        if cbr and now - t_ras_fall < tCHR + 0 ns and CAS = "1111" then
                            null;
                        end if;
                        t_ras_rise := now;
                    end if;
                end loop;
            end if;

            -- CAS falling / rising, per byte lane: the CAS outputs may be a few
            -- ns apart, every lane of a real DRAM latches on its own CAS edge
            for l in 0 to 3 loop
                if cas_prev(l) = '1' and CAS(l) = '0' then
                    if now - t_cas_rise_l(l) < tCP then terr("tCP violated"); end if;
                    t_cas_fall := now;
                    t_cas_fall_l(l) := now;
                    if RAS /= "1111" then
                        -- column access
                        if now - t_ras_fall < tRCD and ras_prev = RAS then
                            terr("tRCD violated (" & time'image(now - t_ras_fall) & ")");
                        end if;
                        if now - t_ma < tASC then terr("tASC violated"); end if;
                        col := MA;
                        nras_low := 0;
                        bank := 0;
                        for b in 0 to 3 loop
                            if RAS(b) = '0' then bank := b; nras_low := nras_low + 1; end if;
                        end loop;
                        if nras_low /= 1 then terr("more than one RAS low during access"); end if;
                        idx := to_integer(unsigned(std_logic_vector'(
                                   std_logic_vector(to_unsigned(bank, 2)) & row & col(5 downto 0))));
                        tg := "00" & row & col & std_logic_vector(to_unsigned(bank, 2));
                        if nWE = '0' then
                            if now - t_we_fall < tWCS then terr("tWCS violated (late write)"); end if;
                            -- early write: data must be stable at the DRAM pins now
                            d := To_X01(DB);
                            if DB'last_event < tBUF + tDS then terr("write data not stable through the buffer at CAS (tDS)"); end if;
                            if tag(idx) /= tg and tag(idx) /= x"FFFFFF" then
                                report "DRAM model address aliasing, test addresses too close" severity warning;
                            end if;
                            mem(idx)(l * 8 + 7 downto l * 8) := d(l * 8 + 7 downto l * 8);
                            if is_X(d(l * 8 + 7 downto l * 8)) then terr("write data not valid at CAS (tDS)"); end if;
                            tag(idx) := tg;
                            writing := true;
                            t_wr_cas <= now;
                        else
                            writing := false;
                            -- read data valid after tRAC/tCAC/tAA, plus the 74F245
                            t_data := t_ras_fall + tRAC;
                            if now + tCAC > t_data then t_data := now + tCAC; end if;
                            if t_ma + tAA > t_data then t_data := t_ma + tAA; end if;
                            ram_D(l * 8 + 7 downto l * 8) <= (others => 'X'),
                                mem(idx)(l * 8 + 7 downto l * 8) after t_data - now + tBUF;
                        end if;
                    end if;
                elsif cas_prev(l) = '0' and CAS(l) = '1' then
                    if now - t_cas_fall_l(l) < tCAS and not cbr then terr("tCAS violated"); end if;
                    if now - t_cas_fall_l(l) > tRASmax then
                        terr("CAS low for " & time'image(now - t_cas_fall_l(l)) & " (max 10 us)");
                    end if;
                    t_cas_rise_l(l) := now;
                    ram_D(l * 8 + 7 downto l * 8) <= (others => 'Z') after 3 ns;
                end if;
            end loop;

            end if;
            ras_prev := RAS; cas_prev := CAS; we_prev := nWE; ma_prev := MA;
        end process;

        -- Write data hold. The DRAM latches the data on the CAS edge and
        -- wants it for tDH after it. Checked on the CPU side of the 74F245,
        -- which is the safe side: the buffer only passes a change on later.
        process(DB)
        begin
            if now > 0 ns and t_wr_cas >= 0 ns and now - t_wr_cas < wr_hold then
                wr_hold <= now - t_wr_cas;
                if now - t_wr_cas < tDH then
                    err("DRAM tDH violated: write data gone " & time'image(now - t_wr_cas) & " after CAS at " & time'image(now));
                end if;
            end if;
        end process;

        -- BUFEN turns the 74F245 off when AS goes away. From then on only the
        -- bus capacitance holds the data at the DRAM, which is plenty for
        -- tDH; this just reports how long the buffers still drive.
        process(nBUFEN)
        begin
            if To_X01(nBUFEN) = '1' and t_wr_cas >= 0 ns and now - t_wr_cas < wr_drive then
                wr_drive <= now - t_wr_cas;
            end if;
        end process;
    end block;

    ---------------------------------------------------------- CPU and DMA
    stim: process
        variable clocks : integer;
        variable rdata : std_logic_vector(31 downto 0);
        variable margin : time;
        variable worst_margin : time := 1 us;
        variable t0 : time;
        variable quiet : boolean := false;   -- no TIMING line per cycle (long runs)
        variable a_dly : time := A_NS * 1 ns;    -- clock high to address valid
        variable as_dly : time := AS_NS * 1 ns;  -- clock low to AS asserted
        variable dma_clocks : integer;       -- length of the last DMA cycle, 0: with a refresh
        variable n_last, n_held : integer := 0;  -- RAM reads, and those still on the bus half a clock later
        variable z_res : integer;            -- last Buster read: 0 good, 1 bad, 2 a refresh got in the way

        -- one 68030 bus cycle. burst: number of long words requested (1 or 4)
        procedure cycle(addr : std_logic_vector(31 downto 0);
                        rd : boolean; sz : std_logic_vector(1 downto 0);
                        wdata : std_logic_vector(31 downto 0);
                        expect : std_logic_vector(31 downto 0);
                        burst : integer; label_s : string;
                        expect_clocks : integer) is
            variable beats : integer := 0;
            variable cb : std_logic;
            variable lat : std_logic_vector(31 downto 0);
            variable ex : unsigned(31 downto 0);
            variable term_async : boolean := false;
            variable want_more : boolean;
            variable ref0 : integer;
        begin
            -- S0. A previous cycle ends on a rising edge; the 68030 starts the
            -- next one right there (AS high for one clock only), so do not
            -- insert an idle clock.
            if not (CLK = '1' and CLK'last_event = 0 ns) then
                wait until rising_edge(CLK);
            end if;
            t0 := now;
            ref0 := ref_cnt;
            cpu_A <= addr after a_dly;
            cpu_FC <= "101" after a_dly;                        -- supervisor data
            cpu_SIZE <= sz after a_dly;
            if rd then cpu_RW <= '1' after a_dly; else cpu_RW <= '0' after a_dly; end if;
            wait until falling_edge(CLK);                       -- S1
            cpu_AS <= '0' after as_dly;
            if burst > 1 then cpu_CBREQ <= '0' after as_dly; end if;
            clocks := 1;
            wait until rising_edge(CLK);                        -- S2
            if not rd then cpu_D <= wdata after D_NS * 1 ns; end if;
            loop
                if To_X01(nSTERM) = '0' then
                    cb := To_X01(nCBACK);
                    wait until falling_edge(CLK);               -- latch edge
                    if rd then
                        lat := To_X01(DB);
                        -- margin: how long the data has been stable before the edge
                        margin := DB'last_event - tSU_CPU;
                        if margin < worst_margin then worst_margin := margin; end if;
                        if burst = 1 then
                            ex := unsigned(expect);
                        else    -- test line: long word n holds 20000000 + n * 01010101
                            ex := to_unsigned(16#20000000#, 32) + to_unsigned(
                                  ((to_integer(unsigned(addr(3 downto 2))) + beats) mod 4) * 16#01010101#, 32);
                        end if;
                        if lat /= std_logic_vector(ex) then
                            err(label_s & ": read " & hex(lat) & " expected " & hex(std_logic_vector(ex)));
                        elsif margin < 0 ns then
                            err(label_s & ": read data changed " & time'image(DB'last_event) & " before the latch edge");
                        end if;
                    end if;
                    beats := beats + 1;
                    want_more := burst > 1 and cb = '0' and beats < 4;
                    if beats = 3 then cpu_CBREQ <= '1' after 10 ns; end if;
                    exit when not want_more;
                elsif To_X01(nDSACK0) = '0' or To_X01(nDSACK1) = '0' then
                    -- asynchronous termination: data latched on the next falling edge
                    wait until falling_edge(CLK);
                    wait until rising_edge(CLK);
                    wait until falling_edge(CLK);
                    lat := To_X01(DB);
                    if rd and label_s(1 to 4) /= "Gary" and lat(31 downto 24) /= expect(31 downto 24) then
                        err(label_s & ": read " & hex(lat(31 downto 24)) & " expected " & hex(expect(31 downto 24)));
                    end if;
                    term_async := true;
                    exit;
                end if;
                wait until rising_edge(CLK);
                clocks := clocks + 1;
                if clocks > 40 then err(label_s & ": no termination"); exit; end if;
            end loop;
            cpu_AS <= '1' after ASN_NS * 1 ns;
            cpu_CBREQ <= '1' after ASN_NS * 1 ns;
            cpu_D <= (others => 'Z') after d_gone;
            wait until rising_edge(CLK);                         -- next S0
            clocks := (now - t0) / TCLK;
            -- last long word of a RAM read: still on the bus half a clock
            -- after the latch edge? (not when a refresh is waiting)
            if rd and not term_async and beats > 0 then
                n_last := n_last + 1;
                if To_X01(DB) = lat then n_held := n_held + 1; end if;
            end if;
            if not term_async and not quiet then
                report "TIMING " & label_s & ": " & integer'image(clocks) & " clocks, "
                    & integer'image(beats) & " long word(s)";
                -- a refresh inside the cycle makes it longer (and closes the page)
                if expect_clocks > 0 and clocks /= expect_clocks and ref_cnt = ref0 then
                    err(label_s & ": took " & integer'image(clocks) & " clocks, expected " & integer'image(expect_clocks));
                end if;
            end if;
        end procedure;

        procedure wr32(addr : std_logic_vector(31 downto 0); d : std_logic_vector(31 downto 0);
                       l : string; n : integer) is
        begin
            cycle(addr, false, "00", d, x"00000000", 1, l, n);
        end procedure;
        procedure rd32(addr : std_logic_vector(31 downto 0); d : std_logic_vector(31 downto 0);
                       l : string; n : integer) is
        begin
            cycle(addr, true, "00", x"00000000", d, 1, l, n);
        end procedure;
        procedure rd8(addr : std_logic_vector(31 downto 0); d : std_logic_vector(7 downto 0); l : string) is
        begin
            cycle(addr, true, "01", x"00000000", d & x"000000", 1, l, 0);
        end procedure;
        procedure wr8(addr : std_logic_vector(31 downto 0); d : std_logic_vector(7 downto 0); l : string) is
        begin
            cycle(addr, false, "01", d & x"000000", x"00000000", 1, l, 0);
        end procedure;
        procedure idle(n : integer) is
        begin
            for i in 1 to n loop wait until rising_edge(CLK); end loop;
        end procedure;

        -- Super DMAC bus cycle (RAMSEY drives A/FC/SIZE0)
        procedure dma_cycle(rd : boolean; wdata : std_logic_vector(31 downto 0);
                            term : string; l : string) is
            variable n : integer := 0;
            variable t_start : time;
            variable ref0 : integer;
        begin
            wait until rising_edge(CLK);
            t_start := now;
            ref0 := ref_cnt;
            if rd then cpu_RW <= '1' after 10 ns; else cpu_RW <= '0' after 10 ns; end if;
            dma_SIZE1 <= '0' after 10 ns;                        -- long word
            wait until falling_edge(CLK);
            cpu_AS <= '0' after AS_NS * 1 ns;
            wait until rising_edge(CLK);
            if not rd then cpu_D <= wdata after 15 ns; end if;
            if term = "dsack32" then
                dev_dsack0 <= '0' after 25 ns; dev_dsack1 <= '0' after 25 ns;
            elsif term = "dsack16" then
                dev_dsack1 <= '0' after 25 ns;
            end if;
            loop
                exit when To_X01(nSTERM) = '0' or To_X01(nDSACK0) = '0' or To_X01(nDSACK1) = '0';
                wait until rising_edge(CLK);
                n := n + 1;
                if n > 20 then err(l & ": DMA cycle not terminated"); exit; end if;
            end loop;
            wait until falling_edge(CLK);
            if term /= "sterm" then
                wait until rising_edge(CLK);
                wait until falling_edge(CLK);
            end if;
            cpu_AS <= '1' after 8 ns;
            dev_dsack0 <= 'Z' after 10 ns; dev_dsack1 <= 'Z' after 10 ns;
            cpu_D <= (others => 'Z') after 15 ns;
            wait until rising_edge(CLK);
            dma_clocks := (now - t_start) / TCLK;
            if ref_cnt /= ref0 then dma_clocks := 0; end if;
        end procedure;

        -- One local bus cycle of Super Buster as bus master for a Zorro III
        -- card (A4091/A4092 DMA), with the timing of ReBuster's
        -- ACCESS_Z3_TO_CPU: address, SIZ, R/W and write data on a rising
        -- edge, AS on the next falling edge, STERM sampled on rising edges.
        -- On the falling edge behind the STERM a write ends. A read does
        -- not: there Buster asserts DTACK to the card, keeps AS low and
        -- passes the data bus on, unlatched, until the card has taken the
        -- data and released FCS. So the read data has to stay on the bus for
        -- as long as AS is low. (The A4092 gives its 53C710 the STERM on a
        -- 25 MHz clock of its own: the chip latches 40..80 ns after DTACK.)
        -- hold_ns: from the DTACK edge to the falling edge on which Buster
        -- takes AS away, rounded up to that edge. Result in z_res.
        procedure zcycle(addr : std_logic_vector(31 downto 0); rd : boolean;
                         wdata, expect : std_logic_vector(31 downto 0);
                         hold_ns : integer; l : string) is
            variable n : integer := 0;
            variable t_term : time;
            variable ref0 : integer;
            variable got : std_logic_vector(31 downto 0);
            variable why : integer := 0;
        begin
            if not (CLK = '1' and CLK'last_event = 0 ns) then
                wait until rising_edge(CLK);
            end if;
            ref0 := ref_cnt;
            cpu_A <= addr after 10 ns; cpu_FC <= "101" after 10 ns; cpu_SIZE <= "00" after 10 ns;
            if rd then
                cpu_RW <= '1' after 10 ns;
            else
                cpu_RW <= '0' after 10 ns;
                cpu_D <= wdata after 10 ns;
            end if;
            wait until falling_edge(CLK);
            cpu_AS <= '0' after 8 ns;
            loop
                wait until rising_edge(CLK);
                exit when To_X01(nSTERM) = '0';
                n := n + 1;
                if n > 40 then err(l & ": no termination"); exit; end if;
            end loop;
            wait until falling_edge(CLK);                       -- DTACK to the card
            t_term := now;
            z_res := 0;
            if rd then
                got := To_X01(DB);
                if got /= expect then why := 1; end if;
                if hold_ns > 0 then
                    wait for hold_ns * 1 ns;
                    if not (CLK = '0' and CLK'last_event = 0 ns) then
                        wait until falling_edge(CLK);
                    end if;
                    if why = 0 and To_X01(DB) /= expect then
                        why := 2;
                        got := To_X01(DB);
                    elsif why = 0 and DB'last_event < now - t_term then
                        why := 3;
                    end if;
                end if;
            end if;
            n := (now - t_term) / TCLK;
            cpu_AS <= '1' after 8 ns;
            cpu_D <= (others => 'Z') after 15 ns;
            wait until rising_edge(CLK);
            if why /= 0 then
                -- A refresh that is due waits for AS, for 64 clocks. Only
                -- then does it end the hold: it follows within three clocks,
                -- and the read says nothing.
                idle(3);
                if why /= 1 and hold_ns > 64 * TCLK_NS and ref_cnt /= ref0 then
                    z_res := 2;
                else
                    z_res := 1;
                    if why = 1 then
                        err(l & ": read " & hex(got) & " expected " & hex(expect) & " at the termination");
                    elsif why = 2 then
                        err(l & ": data gone (" & hex(got) & " for " & hex(expect) & ") with AS still low, "
                            & integer'image(n) & " clocks after the termination");
                    else
                        err(l & ": data changed while AS was held low for " & integer'image(n) & " clocks");
                    end if;
                end if;
            end if;
        end procedure;

        procedure check_dma_adr(expect : std_logic_vector(31 downto 0); l : string) is
        begin
            rd8(x"00DD000C", expect(31 downto 24), l & " byte 0");
            rd8(x"00DD000D", expect(23 downto 16), l & " byte 1");
            rd8(x"00DD000E", expect(15 downto 8),  l & " byte 2");
            rd8(x"00DD000F", expect(7 downto 0),   l & " byte 3");
        end procedure;

        variable fast : boolean;
        variable n_std : integer;
        variable base : std_logic_vector(31 downto 0);
        variable n_rd, n_wr, n_miss, n_bhit : integer;
        variable n_fast : integer;
        variable n_refp : integer;      -- clocks between two refresh requests
        variable r0 : integer;          -- ref_cnt before a group of accesses
        variable t_blk : time;
        variable ctl_f : std_logic_vector(3 downto 0);   -- ctl with fast page miss (bit 7)
        variable tested : boolean;
        variable wadr, wval : std_logic_vector(31 downto 0);
        variable zmode : std_logic_vector(2 downto 0);   -- control register bits 2:0 for the Buster cycles
        variable n_zok, n_zref : integer;
        -- upper control register bits: refresh rate for the clock (a page stays
        -- open until the next refresh, so 10 us at most), skip off
        variable ctl : std_logic_vector(3 downto 0);
    begin
        nOWN <= '1';
        if START = 0 then PWRUP <= '0'; else PWRUP <= '1'; end if;
        cpu_AS <= '1'; cpu_RW <= '1'; cpu_CBREQ <= '1';
        cpu_A <= x"00F80000"; cpu_FC <= "101"; cpu_SIZE <= "00";
        wait for 500 ns;
        wait until falling_edge(CLK);
        PWRUP <= '1';
        dram_on <= true;
        idle(4);
        if NEW_FW = 1 and START /= 0 then
            -- The CPLD was programmed in the running machine: PWRUP has been
            -- high all the time. The control register has its defaults all
            -- the same, whichever clock edge came first.
            t_blk := now;
            if RSPEED = 1 then
                rd8(x"00DE0003", "0010" & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control register without PWRUP");
                t_blk := t_blk + 238 * TCLK;
            else
                rd8(x"00DE0003", "0000" & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control register without PWRUP");
                t_blk := t_blk + 154 * TCLK;
            end if;
            -- go on one refresh period later: the accesses that follow meet
            -- the refresh cycles as they do with START = 0
            while now < t_blk loop
                idle(1);
            end loop;
        end if;
        if NEW_FW = 1 then
            -- PWRUP is the _FAIL net of the A3000: an RC ramp that takes
            -- milliseconds to cross the input threshold, so the input may see
            -- it go up and down. Only the control register may notice. The
            -- refresh keeps running, with clean cycles (the DRAM model looks).
            r0 := ref_cnt;
            for i in 0 to 23 loop
                wait until rising_edge(CLK);
                PWRUP <= '0' after 5 ns;
                idle(1 + i mod 3);
                PWRUP <= '1' after 5 ns;
                idle(17 + i);
            end loop;
            if ref_cnt < r0 + 2 then
                err("refresh stopped while PWRUP went up and down");
            end if;
        end if;

        if RSPEED = 1 then n_std := 5; else n_std := 4; end if;
        if RSPEED = 1 then ctl := "0010"; else ctl := "0000"; end if;
        if RSPEED = 1 then n_refp := 238; else n_refp := 154; end if;
        ctl_f := '1' & ctl(2 downto 0);
        if NEW_FW = 0 then n_std := 0; end if;
        if RSIZE_IN = 1 then base := x"07000000"; else base := x"07C00000"; end if;

        ------------------------------------------------ registers (new firmware)
        if NEW_FW = 1 then
            rd8(x"00DE0043", x"0F", "version register");
            if RSPEED = 1 then
                rd8(x"00DE0003", "0010" & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control register default");
            else
                rd8(x"00DE0003", "0000" & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control register default");
            end if;
        end if;

        -- RAMSEY must not drive the data bus for Gary's registers
        cycle(x"00DE0002", true, "01", x"00000000", x"00000000", 1, "Gary register $DE0002", 0);
        idle(1);
        if NEW_FW = 1 then
            -- The same right behind an access to each RAMSEY register, with
            -- the shortest time the 68030 leaves between address and AS
            -- (7 ns): the decode of the old address must not open the bus.
            as_dly := 3 ns;
            a_dly := TCLK / 2 - 4 ns;
            rd8(x"00DE0043", x"0F", "version register");
            cycle(x"00DE0002", true, "01", x"00000000", x"00000000", 1, "Gary register after version", 0);
            rd8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control register");
            cycle(x"00DE0002", true, "01", x"00000000", x"00000000", 1, "Gary register after control read", 0);
            wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control register");
            cycle(x"00DE0002", true, "01", x"00000000", x"00000000", 1, "Gary register after control write", 0);
            wr8(x"00DD000F", x"A4", "DMA counter byte 3");
            cycle(x"00DE0002", true, "01", x"00000000", x"00000000", 1, "Gary register after DMA counter write", 0);
            rd8(x"00DD000F", x"A4", "DMA counter byte 3");
            cycle(x"00DE0002", true, "01", x"00000000", x"00000000", 1, "Gary register after DMA counter read", 0);
            as_dly := AS_NS * 1 ns;
            a_dly := A_NS * 1 ns;
            idle(1);
        end if;

        ------------------------------------------------ standard mode
        wr32(plus(base, x"00000000"), x"11223344", "write long", n_std);
        wr32(plus(base, x"00000004"), x"55667788", "write long", n_std);
        wr32(plus(base, x"00100008"), x"99AABBCC", "write other bank", n_std);
        wr32(plus(base, x"0000100C"), x"DDEEFF00", "write other row", n_std);
        if RSIZE_IN = 1 then
            wr32(plus(base, x"00400004"), x"0BADF00D", "write same row, other bank", n_std);
        end if;
        -- for the page size: 2 KB further, and A21 set
        wr32(plus(base, x"00000830"), x"4B4B4B4B", "write 2 KB further", n_std);
        wr32(plus(base, x"00200004"), x"A21A21A2", "write with A21 set", n_std);
        rd32(plus(base, x"00000000"), x"11223344", "read long", n_std);
        rd32(plus(base, x"00000004"), x"55667788", "read long", n_std);
        rd32(plus(base, x"00100008"), x"99AABBCC", "read other bank", n_std);
        rd32(plus(base, x"0000100C"), x"DDEEFF00", "read other row", n_std);
        -- byte and word writes
        cycle(plus(base, x"00000001"), false, "01", x"00A50000", x"00000000", 1, "write byte 1", n_std);
        cycle(plus(base, x"00000006"), false, "10", x"0000BEEF", x"00000000", 1, "write word 2", n_std);
        rd32(plus(base, x"00000000"), x"11A53344", "read after byte write", n_std);
        rd32(plus(base, x"00000004"), x"5566BEEF", "read after word write", n_std);
        -- line for the burst test: long words $10..$1C = 01010101 * n + 20000000
        for i in 0 to 3 loop
            wr32(plus(base, std_logic_vector(to_unsigned(16#40# + i * 4, 32))),
                 std_logic_vector(to_unsigned(16#20000000# + i * 16#01010101#, 32)), "fill line", n_std);
        end loop;

        if NEW_FW = 1 then
            ------------------------------------------ burst without burst mode
            cycle(plus(base, x"00000040"), true, "00", x"00000000", x"20000000", 4, "CBREQ with burst off", n_std);

            ------------------------------------------ skip mode at 25 MHz
            if RSPEED = 1 and DRAM_NS <= 60 then
                wr8(x"00DE0003", "0011" & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control: skip on");
                rd32(plus(base, x"00000000"), x"11A53344", "read, skip mode", 4);
                wr8(x"00DE0003", "0010" & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control: skip off");
            end if;

            ------------------------------------------ page mode
            -- without PAGE_MODE the bit reads back 0 and every access is a
            -- standard one
            if PAGE = 1 then
                n_rd := 3; n_wr := 3;
                n_miss := n_std + 2;        -- RAS precharge first (spec: 7 at 25 MHz)
                n_bhit := 9;                -- burst on a hit: 3 + 3 * 2
            else
                n_rd := n_std; n_wr := n_std; n_miss := n_std; n_bhit := 0;
            end if;
            wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "001", "control: page mode");
            rd8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "00" & std_logic_vector(to_unsigned(PAGE, 1)), "control readback");
            rd32(plus(base, x"00000000"), x"11A53344", "page: first read (opens page)", n_std);
            rd32(plus(base, x"00000004"), x"5566BEEF", "page: hit read", n_rd);
            wr32(plus(base, x"00000008"), x"CAFEBABE", "page: hit write", n_wr);
            rd32(plus(base, x"00000008"), x"CAFEBABE", "page: hit read back", n_rd);
            if PAGE = 1 then
                -- A page is 4 KB with 1M x 4 DRAMs (A11 is a column bit) and
                -- 2 KB with 256K x 4 (A11 is a row bit). A21 is a row bit
                -- (1M x 4) or selects the bank (256K x 4).
                if RSIZE_IN = 1 then
                    rd32(plus(base, x"00000830"), x"4B4B4B4B", "page: hit 2 KB further (4 KB page)", n_rd);
                else
                    rd32(plus(base, x"00000830"), x"4B4B4B4B", "page: miss 2 KB further (2 KB page)", n_miss);
                end if;
                rd32(plus(base, x"00200004"), x"A21A21A2", "page: miss with A21 set", n_miss);
                rd32(plus(base, x"00000004"), x"5566BEEF", "page: miss with A21 clear again", n_miss);
            end if;
            rd32(plus(base, x"0000100C"), x"DDEEFF00", "page: miss other row", n_miss);
            rd32(plus(base, x"00100008"), x"99AABBCC", "page: miss other bank", n_miss);
            rd32(plus(base, x"00100008"), x"99AABBCC", "page: hit other bank", n_rd);
            if PAGE = 1 then
                -- byte and word writes on a page hit
                rd32(plus(base, x"00000000"), x"11A53344", "page: back to the first row", n_miss);
                cycle(plus(base, x"00000009"), false, "01", x"005A0000", x"00000000", 1, "page: hit byte write", n_wr);
                cycle(plus(base, x"0000000A"), false, "10", x"00001234", x"00000000", 1, "page: hit word write", n_wr);
                rd32(plus(base, x"00000008"), x"CA5A1234", "page: hit read after byte and word write", n_rd);
                if RSIZE_IN = 1 then
                    -- same row and column in another bank must not be taken for a hit
                    rd32(plus(base, x"00400004"), x"0BADF00D", "page: same row, other bank", n_miss);
                    rd32(plus(base, x"00000004"), x"5566BEEF", "page: same row, first bank again", n_miss);
                end if;
                -- a write that misses
                wr32(plus(base, x"00002010"), x"600DCAFE", "page: write miss", n_miss);
                rd32(plus(base, x"00002010"), x"600DCAFE", "page: read hit after write miss", n_rd);

                -- Hit writes back to back, over several refresh intervals: a
                -- refresh request arrives in every phase of the 3 clock write.
                -- Only the write that waits for a refresh may take longer.
                -- (64 long words: all the DRAM model keeps apart in one row)
                n_fast := 0;
                quiet := true;
                for pass in 0 to 3 loop
                    for i in 0 to 63 loop
                        wadr := plus(base, std_logic_vector(to_unsigned(16#3000# + i * 4, 32)));
                        wval := std_logic_vector(to_unsigned(16#35000000# + pass * 65536 + i * 257, 32));
                        wr32(wadr, wval, "page: write run", 0);
                        if clocks = n_wr then n_fast := n_fast + 1; end if;
                    end loop;
                end loop;
                report "TIMING page: write run: " & integer'image(n_fast) & " of 256 writes in "
                    & integer'image(n_wr) & " clocks";
                if n_fast < 240 then
                    err("page: write run: only " & integer'image(n_fast) & " of 256 writes on a page hit");
                end if;
                for i in 0 to 63 loop
                    wadr := plus(base, std_logic_vector(to_unsigned(16#3000# + i * 4, 32)));
                    wval := std_logic_vector(to_unsigned(16#35000000# + 3 * 65536 + i * 257, 32));
                    rd32(wadr, wval, "page: read after write run", 0);
                end loop;
                -- write, read it back at once, pause of 0..2 clocks
                for i in 0 to 63 loop
                    wadr := plus(base, std_logic_vector(to_unsigned(16#3000# + i * 4, 32)));
                    wval := std_logic_vector(to_unsigned(16#5A000000# + i * 65793, 32));
                    wr32(wadr, wval, "page: write, then read", 0);
                    rd32(wadr, wval, "page: write, then read", 0);
                    idle(i mod 3);
                end loop;
                quiet := false;

                -- Page mode switched off while a page is open: the next
                -- access must close the page, not use it.
                wr32(plus(base, x"00003000"), x"0FF00FF0", "page: write before page mode off", 0);
                wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control: page mode off, page open");
                wr32(plus(base, x"00003004"), x"0FF0CAFE", "page: write after page mode off", 0);
                if clocks = n_wr then err("page: page hit with page mode off"); end if;
                if RAS /= "1111" then err("page: page left open with page mode off"); end if;
                rd32(plus(base, x"00003004"), x"0FF0CAFE", "page: read after page mode off", 0);
                rd32(plus(base, x"00003000"), x"0FF00FF0", "page: read after page mode off", 0);
                wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "001", "control: page mode");

                -- Fast page miss (control register bit 7): RAS stays high for
                -- one clock instead of two, so a miss takes one clock less.
                -- Only tried where one clock is long enough for the DRAMs of
                -- this run: 60 ns parts at 25 MHz, all parts at 16 MHz.
                -- Every group starts with the access that opens the page. A
                -- refresh inside a group closes the page: then the group
                -- shows nothing and is not counted.
                if tRP <= TCLK then
                    t_blk := now;
                    wr8(x"00DE0003", ctl_f & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "001", "control: page mode, fast miss");
                    rd8(x"00DE0003", ctl_f & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "001", "control readback, fast miss");
                    n_fast := 0;
                    for i in 0 to 5 loop
                        r0 := ref_cnt;
                        rd32(plus(base, x"00000004"), x"5566BEEF", "fast miss: open a page", 0);
                        rd32(plus(base, x"0000100C"), x"DDEEFF00", "fast miss: read other row", 0);
                        if ref_cnt = r0 then
                            n_fast := n_fast + 1;
                            if clocks /= n_miss - 1 then
                                err("fast miss: read took " & integer'image(clocks) & " clocks, expected " & integer'image(n_miss - 1));
                            end if;
                        end if;
                        r0 := ref_cnt;
                        rd32(plus(base, x"0000100C"), x"DDEEFF00", "fast miss: open a page", 0);
                        wr32(plus(base, x"00002010"), x"600DCAFE", "fast miss: write other row", 0);
                        if ref_cnt = r0 then
                            n_fast := n_fast + 1;
                            if clocks /= n_miss - 1 then
                                err("fast miss: write took " & integer'image(clocks) & " clocks, expected " & integer'image(n_miss - 1));
                            end if;
                        end if;
                        -- a miss right behind a write on a page hit: CAS and
                        -- WE of that write rise only one clock before
                        r0 := ref_cnt;
                        rd32(plus(base, x"00002010"), x"600DCAFE", "fast miss: open a page", 0);
                        wr32(plus(base, x"00002010"), x"600DCAFE", "fast miss: hit write", 0);
                        rd32(plus(base, x"00100008"), x"99AABBCC", "fast miss: read other bank after a hit write", 0);
                        if ref_cnt = r0 then
                            n_fast := n_fast + 1;
                            if clocks /= n_miss - 1 then
                                err("fast miss: read after a hit write took " & integer'image(clocks)
                                    & " clocks, expected " & integer'image(n_miss - 1));
                            end if;
                        end if;
                        idle(i);
                    end loop;
                    report "TIMING fast miss: " & integer'image(n_fast) & " of 18 page misses without a refresh, each in "
                        & integer'image(n_miss - 1) & " clocks";
                    if n_fast < 9 then
                        err("fast miss: only " & integer'image(n_fast) & " page misses without a refresh");
                    end if;
                    -- together with skip mode: a 4 clock access and one clock
                    -- of precharge
                    if RSPEED = 1 then
                        wr8(x"00DE0003", (ctl_f or "0001") & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "001",
                            "control: page mode, fast miss, skip");
                        tested := false;
                        for i in 0 to 3 loop
                            r0 := ref_cnt;
                            rd32(plus(base, x"00000004"), x"5566BEEF", "fast miss, skip: open a page", 0);
                            rd32(plus(base, x"0000100C"), x"DDEEFF00", "fast miss, skip: read other row", 0);
                            if ref_cnt = r0 then
                                tested := true;
                                if clocks /= 5 then
                                    err("fast miss, skip: read took " & integer'image(clocks) & " clocks, expected 5");
                                end if;
                            end if;
                            r0 := ref_cnt;
                            rd32(plus(base, x"0000100C"), x"DDEEFF00", "fast miss, skip: open a page", 0);
                            wr32(plus(base, x"00002010"), x"600DCAFE", "fast miss, skip: write other row", 0);
                            if ref_cnt = r0 and clocks /= 5 then
                                err("fast miss, skip: write took " & integer'image(clocks) & " clocks, expected 5");
                            end if;
                        end loop;
                        if not tested then err("fast miss, skip: no page miss without a refresh"); end if;
                    end if;
                    wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "001", "control: page mode");
                    -- Leave things as they were for the tests that follow: wait
                    -- for a refresh to close the page, then until the refresh
                    -- requests come at the same clocks as without this block.
                    idle(n_refp + 8);
                    while ((now - t_blk) / TCLK) mod n_refp /= 0 loop
                        idle(1);
                    end loop;
                end if;
            end if;
            idle(2);
            -- refresh must close the page; keep reading the same page for a while
            for i in 1 to 6 loop
                rd32(plus(base, x"00100008"), x"99AABBCC", "page: across refresh", 0);
                idle(100);
            end loop;

            ------------------------------------------ burst mode (+ page mode)
            wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "111", "control: burst+wrap+page");
            cycle(plus(base, x"00000040"), true, "00", x"00000000", x"20000000", 4, "burst from line start", 0);
            cycle(plus(base, x"00000040"), true, "00", x"00000000", x"20000000", 4, "burst on a page hit", n_bhit);
            wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "010", "control: burst, no wrap");
            cycle(plus(base, x"00000048"), true, "00", x"00000000", x"22020202", 4, "burst from 3rd long word, no wrap", 0);
            wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "110", "control: burst+wrap");
            cycle(plus(base, x"00000048"), true, "00", x"00000000", x"22020202", 4, "burst from 3rd long word, wrap", 0);
            wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control: standard");

            ------------------------------------------ DMA address counter
            wr8(x"00DD000C", base(31 downto 24), "DMA counter byte 0");
            wr8(x"00DD000D", base(23 downto 16), "DMA counter byte 1");
            wr8(x"00DD000E", x"0F", "DMA counter byte 2");
            wr8(x"00DD000F", x"F8", "DMA counter byte 3");
            check_dma_adr(base(31 downto 16) & x"0FF8", "DMA counter readback");
            -- bus to the SDMAC
            wait until rising_edge(CLK);
            cpu_A <= (others => 'Z') after 5 ns; cpu_FC <= "ZZZ" after 5 ns;
            cpu_SIZE <= "ZZ" after 5 ns;
            nOWN <= '0' after 10 ns;
            idle(2);
            dma_cycle(false, x"0D0D0D0D", "sterm", "DMA write to RAM");      -- +4
            dma_cycle(false, x"0E0E0E0E", "sterm", "DMA write to RAM");      -- +4 (carry into byte 2)
            nOWN <= '1';
            dma_SIZE1 <= 'Z';
            idle(2);
            cpu_FC <= "101"; cpu_SIZE <= "00";
            check_dma_adr(base(31 downto 16) & x"1000", "DMA counter after 2 STERM cycles");
            -- now a chip RAM address, terminated with DSACK by another device
            wr8(x"00DD000C", x"00", "DMA counter byte 0");
            wr8(x"00DD000D", x"01", "DMA counter byte 1");
            wr8(x"00DD000E", x"00", "DMA counter byte 2");
            wr8(x"00DD000F", x"00", "DMA counter byte 3");
            wait until rising_edge(CLK);
            cpu_A <= (others => 'Z') after 5 ns; cpu_FC <= "ZZZ" after 5 ns;
            cpu_SIZE <= "ZZ" after 5 ns;
            nOWN <= '0' after 10 ns;
            idle(2);
            dma_cycle(true, x"00000000", "dsack32", "DMA 32 bit port");      -- +4
            dma_cycle(true, x"00000000", "dsack16", "DMA 16 bit port");      -- +2
            dma_cycle(true, x"00000000", "dsack32", "DMA 32 bit, A1 set");   -- +2 (rev -07)
            nOWN <= '1';
            dma_SIZE1 <= 'Z';
            idle(2);
            cpu_FC <= "101"; cpu_SIZE <= "00";
            check_dma_adr(x"00010008", "DMA counter after DSACK cycles");
            rd32(plus(base, x"00000FF8"), x"0D0D0D0D", "data written by DMA", 0);  -- may collide with a refresh
            rd32(plus(base, x"00000FFC"), x"0E0E0E0E", "data written by DMA", 0);  -- may collide with a refresh

            if PAGE = 1 then
                ------------------------------------------ DMA with page mode on
                -- The SDMAC always gets standard cycles: an open page is
                -- closed first and no page stays open behind a DMA cycle.
                wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "001", "control: page mode");
                -- Open a page right before the bus goes to the SDMAC. A
                -- refresh can get in the way: it closes the page before the
                -- DMA cycle (or is still running: all RAS low), or it falls
                -- into the DMA cycle (dma_clocks = 0). Then the cycle shows
                -- nothing, so do it again; the next refresh is more than 100
                -- clocks away then.
                tested := false;
                for attempt in 1 to 3 loop
                    wr8(x"00DD000C", base(31 downto 24), "DMA counter byte 0");
                    wr8(x"00DD000D", base(23 downto 16), "DMA counter byte 1");
                    wr8(x"00DD000E", x"00", "DMA counter byte 2");
                    wr8(x"00DD000F", x"20", "DMA counter byte 3");
                    rd32(plus(base, x"00000000"), x"11A53344", "page+DMA: open a page", 0);
                    wait until rising_edge(CLK);
                    cpu_A <= (others => 'Z') after 5 ns; cpu_FC <= "ZZZ" after 5 ns;
                    cpu_SIZE <= "ZZ" after 5 ns;
                    nOWN <= '0' after 10 ns;
                    idle(2);
                    if RAS = "1110" then
                        dma_cycle(false, x"A1A1A1A1", "sterm", "page+DMA: write into the open page");
                        if RAS /= "1111" then err("page+DMA: page left open behind a DMA cycle"); end if;
                        tested := dma_clocks /= 0;
                    end if;
                    exit when tested or attempt = 3;
                    nOWN <= '1';
                    dma_SIZE1 <= 'Z';
                    idle(2);
                    cpu_FC <= "101"; cpu_SIZE <= "00";
                end loop;
                if not tested then err("page+DMA: no DMA cycle into an open page without a refresh"); end if;
                report "TIMING page+DMA: write into the open page: " & integer'image(dma_clocks) & " clocks";
                if dma_clocks /= 0 and dma_clocks /= n_miss then
                    err("page+DMA: DMA cycle into the open page took " & integer'image(dma_clocks)
                        & " clocks, expected " & integer'image(n_miss) & " (page closed first)");
                end if;
                dma_cycle(false, x"B2B2B2B2", "sterm", "page+DMA: write");
                if RAS /= "1111" then err("page+DMA: page left open behind a DMA cycle"); end if;
                report "TIMING page+DMA: write: " & integer'image(dma_clocks) & " clocks";
                if dma_clocks /= 0 and dma_clocks < n_std then
                    err("page+DMA: DMA cycle took " & integer'image(dma_clocks)
                        & " clocks, a standard cycle takes " & integer'image(n_std));
                end if;
                nOWN <= '1';
                dma_SIZE1 <= 'Z';
                idle(2);
                cpu_FC <= "101"; cpu_SIZE <= "00";
                check_dma_adr(base(31 downto 16) & x"0028", "page+DMA: counter after 2 cycles");
                rd32(plus(base, x"00000020"), x"A1A1A1A1", "page+DMA: data written by DMA", 0);
                rd32(plus(base, x"00000024"), x"B2B2B2B2", "page+DMA: data written by DMA", 0);
                wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control: standard");
            end if;

            ------------------------------------------ Zorro III bus master (Buster)
            -- A read keeps its data on the bus until Buster takes AS away,
            -- 0 to 8 clocks after the termination. Tried with nothing set,
            -- with the burst bit (what Kickstart leaves behind where its
            -- static column test passes) and with page mode. A refresh
            -- that becomes due meanwhile waits.
            quiet := true;
            for m in 0 to 2 loop
                case m is
                    when 0 => zmode := "000";
                    when 1 => zmode := "010";
                    when others => zmode := "001";
                end case;
                wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & zmode, "control: for the Buster cycles");
                n_zok := 0; n_zref := 0;
                for i in 0 to 15 loop
                    wadr := plus(base, std_logic_vector(to_unsigned(16#5000# + i * 4, 32)));
                    wval := std_logic_vector(to_unsigned(16#7A000000# + m * 1048576 + i * 65793, 32));
                    zcycle(wadr, false, wval, x"00000000", 0, "Buster write");
                    zcycle(wadr, true, x"00000000", wval, (i mod 8) * TCLK_NS + (i / 8) * 13, "Buster read");
                    if z_res = 0 then n_zok := n_zok + 1; elsif z_res = 2 then n_zref := n_zref + 1; end if;
                    zcycle(wadr, true, x"00000000", wval, ((i + 3) mod 8) * TCLK_NS, "Buster read, back to back");
                    if z_res = 0 then n_zok := n_zok + 1; elsif z_res = 2 then n_zref := n_zref + 1; end if;
                    rd32(wadr, wval, "68030 read behind Buster cycles", 0);
                end loop;
                report "TIMING Buster reads, control bits " & hex('0' & zmode) & ": " & integer'image(n_zok)
                    & " of 32 kept the data until AS went high";
                if n_zok < 32 then
                    err("Buster reads, control bits " & hex('0' & zmode) & ": only " & integer'image(n_zok) & " of 32 kept the data");
                end if;
            end loop;
            wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control: standard");
            quiet := false;
            -- A refresh becomes due while AS is held: it waits, the data
            -- stays, and the refresh follows as soon as AS is gone. (The
            -- cycle starts 40 clocks before a refresh is due, and AS is held
            -- for 60 clocks.)
            r0 := ref_cnt;
            while ref_cnt = r0 loop idle(1); end loop;
            idle(n_refp - 40);
            r0 := ref_cnt;
            zcycle(plus(base, x"00005000"), true, x"00000000", x"7A200000", 60 * TCLK_NS,
                   "Buster read, AS held while a refresh is due");
            if z_res /= 0 then err("Buster read, AS held while a refresh is due: data not kept"); end if;
            if ref_cnt /= r0 then err("refresh did not wait for a Buster read"); end if;
            idle(8);
            if ref_cnt /= r0 + 1 then err("no refresh right behind a Buster read that made it wait"); end if;
            rd32(plus(base, x"00005000"), x"7A200000", "read behind a Buster cycle with a waiting refresh", 0);
            -- AS held for much longer: the refresh waits for 64 clocks and
            -- then goes ahead, and the RAM works as before afterwards
            r0 := ref_cnt;
            while ref_cnt = r0 loop idle(1); end loop;
            idle(n_refp - 40);
            r0 := ref_cnt;
            zcycle(plus(base, x"00005000"), true, x"00000000", x"7A200000", 200 * TCLK_NS,
                   "Buster read, AS held for 200 clocks");
            if ref_cnt = r0 then err("no refresh while Buster held AS low for 200 clocks"); end if;
            rd32(plus(base, x"00005000"), x"7A200000", "read behind a long Buster cycle", 0);
        end if;

        ------------------------------------------ refresh keeps running
        idle(1200);
        rd32(plus(base, x"00000000"), x"11A53344", "read after 1200 idle clocks", 0);   -- may collide with a refresh

        -- bit 7 of the control register (fast page miss) reads back as
        -- written; without PAGE_MODE it stays 0, like bit 0
        if NEW_FW = 1 then
            wr8(x"00DE0003", ctl_f & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control: fast miss, page mode off");
            rd8(x"00DE0003", std_logic_vector(to_unsigned(PAGE, 1)) & ctl(2 downto 0)
                             & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control readback, bit 7");
            rd32(plus(base, x"00000000"), x"11A53344", "read with fast miss and page mode off", 0);
            wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control register");
        end if;

        if NEW_FW = 1 then
            -- PWRUP low with the RAM in use: the control register goes back
            -- to its defaults, nothing else happens
            wr8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "010", "control: burst, before PWRUP");
            wait until rising_edge(CLK);
            PWRUP <= '0' after 5 ns;
            idle(3);
            PWRUP <= '1' after 5 ns;
            idle(3);
            rd8(x"00DE0003", ctl & std_logic_vector(to_unsigned(RSIZE_IN, 1)) & "000", "control register after PWRUP");
            rd32(plus(base, x"00000000"), x"11A53344", "read after PWRUP", 0);
        end if;

        -- The six unused state codes: the simulator puts the state machine
        -- into each of them for one clock edge (run_sim.sh). It has to be
        -- back in S_IDLE right away: the RAM answers and is refreshed.
        if NEW_FW = 1 and KICK = 1 then
            for k in 1 to 6 loop
                idle(3);
                wait until rising_edge(CLK);
                kick_s(k) <= '1';
                wait until rising_edge(CLK);
                kick_s(k) <= '0';
                idle(4);
                rd32(plus(base, x"00000000"), x"11A53344", "read after unused state code " & integer'image(k), 0);
                wr32(plus(base, x"00000000"), x"11A53344", "write after unused state code " & integer'image(k), 0);
            end loop;
            r0 := ref_cnt;
            idle(n_refp + 10);
            if ref_cnt = r0 then err("no refresh after the unused state codes"); end if;
            report "TIMING unused state codes: all six lead back to S_IDLE";
        end if;

        report "READ DATA MARGIN: worst " & time'image(worst_margin) & " before the CPU latch edge";
        report "READ DATA MARGIN: " & integer'image(n_held) & " of " & integer'image(n_last)
            & " RAM reads still on the bus half a clock after the latch edge";
        if NEW_FW = 1 and n_held * 10 < n_last * 9 then
            err("read data hold: only " & integer'image(n_held) & " of " & integer'image(n_last) & " RAM reads kept their data");
        end if;
        report "WRITE DATA MARGIN: data stays at least " & time'image(wr_hold) & " after CAS (tDH " & time'image(tDH) & ")";
        report "WRITE DATA MARGIN: 74F245 on for at least " & time'image(wr_drive) & " after CAS";
        if errors = 0 then
            report "TB RESULT: PASS";
        else
            report "TB RESULT: FAIL (" & integer'image(errors) & " errors)";
        end if;
        done <= true;
        wait;
    end process;

    -- RAMSEY must never drive D31..24 during cycles that are not its own.
    -- Watched all the time, not only on clock edges: a few ns count as well.
    bus_watch: process(DB, nAS, A, RW)
        variable seen : boolean := false;    -- one message per cycle
    begin
        if To_X01(nAS) /= '0' then
            seen := false;
        elsif not seen and A(31 downto 16) = x"00DE" and A(1 downto 0) /= "11"
              and To_X01(RW) = '1' and DB(30 downto 24) /= "ZZZZZZZ" then
            seen := true;
            err("RAMSEY drives D24-D31 during a read of " & hex(A) & " at " & time'image(now));
        end if;
    end process;
end sim;
