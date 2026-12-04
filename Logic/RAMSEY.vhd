----------------------------------------------------------------------------------
-- ReRamsey: RAMSEY (Amiga 3000 DRAM controller, rev -07) in an XC95144XL
--
-- Implements the Commodore RAMSEY specification (390541-07):
--   * standard mode: 5 clocks at 25 MHz, 4 clocks at 16 MHz, 4 clocks at
--     25 MHz with the Skip bit set (needs 60 ns DRAMs)
--   * page mode: RAS stays low after an access. An access to the same row
--     of the same bank (page hit: the same 4 KB with 1M x 4 DRAMs, 2 KB
--     with 256K x 4) takes 3 clocks, read or write; a page miss takes 7
--     clocks at 25 MHz and 6 at 16 MHz. A refresh closes the page, so the
--     refresh rate limits how long RAS stays low.
--     With bit 7 of the control register set (fast page miss, not in the
--     Commodore chip, where the bit is TEST), a page miss takes one clock
--     less: RAS is high for one clock instead of two. That is 40 ns at
--     25 MHz, the precharge time of 60 ns DRAMs.
--     PAGE_MODE => false builds without page mode; bits 0 and 7 of the
--     control register then read back 0.
--   * 68030 burst mode (CBREQ/CBACK, 2 clocks per extra long word) with Wrap
--   * CAS-before-RAS refresh, interval from control register bits 6:5
--   * control register at $00DE0003, version register ($0F) at $00DE0043
--   * DMA address counter at $00DD000C for the Super DMAC
--
-- Clocking: everything runs on CPUCLK. The DRAM state machine and all DRAM
-- outputs change on the falling edge, the row/column select and the control
-- register on the rising edge. The one exception is CAS of a write on a page
-- hit, which falls on the rising edge (see cas_ar). The 68030 asserts AS
-- 3..18 ns after a falling edge, so the falling edge one clock later always
-- samples it cleanly.
-- CLK90 and the CLK_GEN loop of the first firmware are no longer needed;
-- CLK_GEN_OUT is left undriven.
--
-- Timing per access (edges are falling CPUCLK edges after AS was asserted):
--   f1  RAS low                               r2  MA switches to the column
--   f2  CAS low                               STERM low one clock before the
--   CPU latches data on the falling edge after STERM was recognised (LAT). RAS
--   rises on that edge (not with page mode). CAS of the last long word stays
--   low until the bus master has taken AS away, so the data stays on the
--   bus: one clock more for the 68030, longer for Super Buster, which as
--   master for a Zorro III card keeps AS low until the card has latched the
--   data. A refresh that is due waits for that, for 64 clocks at most. No
--   access starts while a CAS is low.
--   After RAS rises, it stays high for at least two edges (80 ns at 25 MHz)
--   before it is asserted again.
--   Page hit: STERM low on f1, with CAS (read) or WE (write). The 68030
--   drives write data only after r1, too late for a CAS on f1, and takes it
--   away after r3, too early for a CAS on f2. So CAS of a write falls on r2
--   and rises, with WE, on f3. Page miss: RAS high on f1, low again on f3
--   (on f2 with fast page miss).
--
-- Power-up: *PWRUP only loads the control register, as the specification
-- says. On the A3000 it is the _FAIL net: an RC ramp (3.3 kOhm, 47 uF) that
-- takes milliseconds to cross the input threshold, and this CPLD has no
-- Schmitt trigger. So it is sampled by one flip-flop (pw) and resets nothing
-- asynchronously. The DRAM state machine has no reset at all: its flip-flops
-- power up in S_IDLE, and from the six unused state codes it returns to
-- S_IDLE on the next clock (ill). pw starts at 0, so the first clock after
-- the CPLD starts loads the register as well: when the CPLD is programmed in
-- the running machine, PWRUP is high all the time.
--
-- Page mode differs from the Commodore chip in two points: a page miss at
-- 16 MHz takes 6 clocks (5), and the Super DMAC never uses an open page. DMA
-- cycles are always standard cycles, exactly as without page mode.
----------------------------------------------------------------------------------
library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

entity RAMSEY is
    Generic ( PAGE_MODE : boolean := true );
    Port ( A : inout  STD_LOGIC_VECTOR (31 downto 0);
           FC : inout  STD_LOGIC_VECTOR (2 downto 0);
           SIZE : inout  STD_LOGIC_VECTOR (1 downto 0);
           nOWN : in  STD_LOGIC;
           nAS : in  STD_LOGIC;
           RW : in  STD_LOGIC;
           D : inout  STD_LOGIC_VECTOR (7 downto 0);   -- D24..D31
           RSIZE : in  STD_LOGIC;
           PWRUP : in  STD_LOGIC;                      -- active low
           CLK : in  STD_LOGIC;                        -- CPUCLK
           CLK90 : in  STD_LOGIC;                      -- unused
           CLK_GEN_OUT : out  STD_LOGIC;               -- unused, not driven
           CLK_GEN_IN : in  STD_LOGIC;                 -- unused
           nCBREQ : in  STD_LOGIC;
           nDSACK0 : inout  STD_LOGIC;
           nDISRAM : in  STD_LOGIC;
           SPEED : in  STD_LOGIC;                      -- RSPEED: 1 = 25 MHz
           nWE: out  STD_LOGIC;
           nSTERMIO: inout  STD_LOGIC;
           nCBACK: out  STD_LOGIC;
           nBUFEN: out  STD_LOGIC;
           CAS : out  STD_LOGIC_VECTOR (3 downto 0);   -- 0=LL(D7..0) .. 3=UU(D31..24)
           RAS : out  STD_LOGIC_VECTOR (3 downto 0);
           MA : out  STD_LOGIC_VECTOR (9 downto 0)
           );
end RAMSEY;

architecture Behavioral of RAMSEY is

    constant VERSION : std_logic_vector(7 downto 0) := x"0F";   -- RAMSEY-07

    -- DRAM state machine, encoded by hand so that every flip-flop toggles on
    -- few product terms. S_BEAT is two states: with STERM low the CPU latches
    -- the long word on this edge (the comments call it LAT), with STERM high
    -- it is the gap between two long words of a burst (GAP).
    subtype st_t is std_logic_vector(3 downto 0);
    constant S_IDLE : st_t := "0000";   -- waiting, all RAS high
    constant S_ACC1 : st_t := "0001";   -- RAS low, next: CAS low
    constant S_ACC2 : st_t := "0011";   -- 5-clock access: next: STERM. With STERM low: page hit write
    constant S_BEAT : st_t := "0111";   -- LAT (STERM low) or GAP (STERM high)
    constant S_OPEN : st_t := "0110";   -- waiting with the page open (one RAS low), PAGE_MODE only
    constant S_PRE  : st_t := "0100";   -- RAS precharge
    constant S_REF1 : st_t := "1100";   -- CBR refresh: CAS low, next: RAS low
    constant S_REF2 : st_t := "1110";
    constant S_REF3 : st_t := "1010";
    constant S_REF4 : st_t := "1000";   -- next: RAS high, CAS one clock later
    signal state : st_t := S_IDLE;
    attribute fsm_extract : string;
    attribute fsm_extract of state : signal is "no";

    -- control register
    signal cfg : std_logic_vector(7 downto 0) := (others => '0');
    alias  cfg_page  : std_logic is cfg(0);
    alias  cfg_burst : std_logic is cfg(1);
    alias  cfg_wrap  : std_logic is cfg(2);
    alias  cfg_size  : std_logic is cfg(3);   -- 1: 1M x 4 DRAMs
    alias  cfg_skip  : std_logic is cfg(4);
    alias  cfg_rr    : std_logic_vector(1 downto 0) is cfg(6 downto 5);
    alias  cfg_fast  : std_logic is cfg(7);   -- page miss with one clock of RAS precharge

    -- decode
    signal fc_ok, ramsel, qas : std_logic;
    signal reg_page, ver_hit, cfg_hit, dma_hit, rd_en : std_logic;
    signal reg_q : std_logic;    -- register access seen at a falling edge of this cycle
    signal reg_sel, dma_sel : std_logic;  -- access to any register / DMA counter, with AS low
    signal as_set : std_logic;            -- DMA cycle with AS low

    -- DRAM side
    signal ras_r : std_logic_vector(3 downto 0) := "1111";
    signal cas_r : std_logic_vector(3 downto 0) := "1111";
    signal we_r, sterm_r, cback_r : std_logic := '1';
    signal rowsel : std_logic := '1';
    signal row0 : std_logic;                     -- lowest row address bit
    signal row_l : std_logic_vector(20 downto 11);   -- A20..A12 and row0
    signal offs : unsigned(1 downto 0) := "00";  -- burst long word offset
    signal col10 : std_logic_vector(1 downto 0);  -- A3:A2 + offs
    signal bank : std_logic_vector(1 downto 0);
    signal ras_sel, lanes : std_logic_vector(3 downto 0);
    signal miss_lo, miss_hi, stay, five, cb_ok : std_logic;
    signal n_idle, n_hit, n_miss, n_cl, term_go, beat_end : std_logic;
    signal whit : std_logic;                     -- write on a page hit, f1 to f2
    signal cas_ar : std_logic_vector(3 downto 0);  -- CAS low on the rising edge
    signal hold : std_logic;                     -- last long word latched, AS still low
    signal cas_up : std_logic;                   -- CAS high on this edge, whatever AS does
    signal ill : std_logic;                      -- unused state code: back to S_IDLE
    signal rgo : std_logic;                      -- a refresh is due and all CAS are high
    signal pw : std_logic := '0';                -- PWRUP, sampled (active low)
    signal st_tgl : st_t;

    -- refresh
    signal rcnt : unsigned(8 downto 0) := (others => '0');
    signal refreq : std_logic := '0';
    signal rcnt_end : std_logic;

    -- DMA address counter
    signal dma_adr : std_logic_vector(31 downto 1);
    signal as_d, term32, ctrdsk : std_logic;  -- as_d: DMA cycle in progress
    signal ones_a, ones_b, ones_c : std_logic;   -- carry look-ahead per byte (registered)
    signal dma_wr : std_logic_vector(3 downto 0); -- byte write enables
    signal dma_end, dma_inc2, dma_hi : std_logic;  -- end of a DMA bus cycle
    signal dma_tgl : std_logic_vector(31 downto 1);
    signal dout : std_logic_vector(7 downto 0);

    -- keep shared decode terms in their own macrocells instead of collapsing
    -- them into every equation that uses them (saves product terms)
    attribute KEEP : string;
    attribute KEEP of qas, miss_lo, miss_hi, stay, cb_ok, lanes, ras_sel, rcnt_end,
                      n_idle, n_hit, n_miss, n_cl, whit, cas_up, ill, rgo,
                      reg_page, dma_hit, dma_hi, reg_sel, dma_sel, as_set : signal is "TRUE";

begin
    ------------------------------------------------------------------ decode
    fc_ok <= FC(1) xor FC(0);                    -- data or program space

    -- RAM space: $07C00000-$07FFFFFF (256K x 4) or $07000000-$07FFFFFF (1M x 4)
    ramsel <= '1' when A(31 downto 24) = x"07"
                   and (cfg_size = '1' or A(23 downto 22) = "11")
                   and fc_ok = '1' and nDISRAM = '1' else '0';
    qas <= ramsel and not nAS;

    -- $00DE0003 control / $00DE0043 version, supervisor space only.
    -- Everything else in $00DExxxx belongs to Gary and is left alone.
    reg_page <= '1' when A(31 downto 16) = x"00DE" and A(15) = '0'
                     and A(1 downto 0) = "11" and FC(2) = '1' and fc_ok = '1'
                     and nOWN = '1' else '0';
    ver_hit <= reg_page and not A(7) and A(6);
    cfg_hit <= reg_page and not A(7) and not A(6);
    -- $00DD000C-$00DD000F DMA address counter
    dma_hit <= '1' when A(31 downto 16) = x"00DD" and A(6 downto 2) = "00011"
                    and fc_ok = '1' and nOWN = '1' else '0';

    reg_sel <= (dma_hit or (reg_page and not A(7))) and not nAS;
    dma_sel <= dma_hit and not nAS;
    as_set  <= not nOWN and not nAS;

    ------------------------------------------------------- register read path
    -- The data bus is only driven once a falling edge has seen the register
    -- address together with AS (reg_q). The 68030 may assert AS as little as
    -- 7 ns after the address: with the address decode alone, the decode of
    -- the previous cycle would still drive the bus for a few ns at the start
    -- of the next one. Data is out half a clock before the first edge that
    -- can latch it: a DSACK is recognised on f1 at the earliest, f2 latches.
    rd_en <= reg_q and not nAS and RW;
    -- AND-OR form. The control and version registers are only decoded with
    -- A1:A0 = 11, so only the last DMA byte has to be qualified.
    dout_proc: process(ver_hit, cfg_hit, dma_hit, cfg, dma_adr, A)
        variable b3, b2, b1, b0 : std_logic_vector(7 downto 0);
    begin
        b3 := (others => not A(1) and not A(0));
        b2 := (others => not A(1) and A(0));
        b1 := (others => A(1) and not A(0));
        b0 := (others => A(1) and A(0) and dma_hit);
        dout <= (VERSION and (7 downto 0 => ver_hit))
             or (cfg and (7 downto 0 => cfg_hit))
             or (dma_adr(31 downto 24) and b3)
             or (dma_adr(23 downto 16) and b2)
             or (dma_adr(15 downto 8) and b1)
             or ((dma_adr(7 downto 1) & '0') and b0);
    end process;
    D <= dout when rd_en = '1' else (others => 'Z');

    nDSACK0 <= '0' when ctrdsk = '1' and nAS = '0' else 'Z';

    ------------------------------------------------------------ DMA outputs
    A    <= (others => 'Z') when nOWN = '1' else dma_adr & '0';
    FC   <= (others => 'Z') when nOWN = '1' else "010";
    SIZE <= "ZZ" when nOWN = '1' else 'Z' & '0';   -- SIZE1 comes from the SDMAC

    ------------------------------------------------- control register (rising)
    -- PWRUP is sampled and used one clock later: a slow or noisy edge on the
    -- pin reaches the register as whole clocks. pw is clocked on the same
    -- edge as the register, so the 0 it starts with is still there at the
    -- first rising edge, whichever clock edge comes first after the CPLD has
    -- started.
    pw_proc: process(CLK)
    begin
        if rising_edge(CLK) then
            pw <= PWRUP;
        end if;
    end process;

    cfg_proc: process(CLK)
    begin
        if rising_edge(CLK) then
            if pw = '0' then
                -- refresh rate 00 at 16 MHz, 01 at 25 MHz; RAM size from RSIZE
                cfg <= "00" & SPEED & '0' & RSIZE & "000";
            -- The 68030 drives write data only after the S2 rising edge, so
            -- load on S4 and later: reg_q is set on the falling edge after AS
            -- was asserted. A reload while AS is going away writes the same
            -- (still valid) data again.
            elsif reg_q = '1' and nAS = '0' and RW = '0' and cfg_hit = '1' then
                cfg <= D;       -- bit 7 is fast page miss, not TEST as in the Commodore chip
                if not PAGE_MODE then
                    cfg(0) <= '0';
                    cfg(7) <= '0';
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------- DMA counter and DSACK0 (falling)
    -- DSACK0 for the DMA counter registers (ctrdsk), and the same for all
    -- registers (reg_q): bus drive on a read, load of the control register.
    -- Cleared asynchronously as soon as AS goes high: on back-to-back
    -- register cycles the next AS can arrive (3 ns after the falling edge)
    -- before a clocked clear would, which gave a runt DSACK0 pulse, a byte
    -- write enable with invalid data and a driven data bus.
    --
    -- reg_sel/dma_sel are kept in their own macrocells, so AS reaches these
    -- flip-flops through two logic levels, like it reaches the state machine
    -- through qas. With one level, an AS asserted 3 ns after the falling
    -- edge violates the hold time on the v1 board, where CPUCLK is a product
    -- term clock that arrives ~9 ns late.
    dsk_proc: process(CLK, nAS)
    begin
        if nAS = '1' then
            ctrdsk <= '0';
            reg_q <= '0';
        elsif falling_edge(CLK) then
            ctrdsk <= dma_sel;
            reg_q <= reg_sel;
        end if;
    end process;

    dma_proc: process(CLK)
    begin
        if falling_edge(CLK) then
            -- AS of a DMA cycle seen low at the previous edge: still set at
            -- the edge where AS is first seen high, so the counter steps
            -- there even if OWN is released right after AS. as_set has its
            -- own macrocell (two logic levels from AS, see reg_sel).
            as_d <= as_set;

            if dma_wr(3) = '1' then dma_adr(31 downto 24) <= D; end if;
            if dma_wr(2) = '1' then dma_adr(23 downto 16) <= D; end if;
            if dma_wr(1) = '1' then dma_adr(15 downto 8)  <= D; end if;
            if dma_wr(0) = '1' then dma_adr(7 downto 1)   <= D(7 downto 1); end if;
            -- end of a DMA cycle: +4 after a 32 bit cycle on a long word
            -- address, +2 otherwise (16 bit port or A1 set, rev -07).
            -- Written as toggle terms so every bit is a single T flip-flop.
            -- (writes only happen with nOWN high, increments with nOWN low)
            for i in 1 to 31 loop
                if dma_tgl(i) = '1' then
                    dma_adr(i) <= not dma_adr(i);
                end if;
            end loop;

            -- byte-wise carry look-ahead, registered to keep the counter at
            -- two logic levels (nAS pad -> dma_hi -> counter bit). They lag the
            -- counter by one clock, which is fine: two steps are always at
            -- least two clocks apart (AS must be seen low and then high), and
            -- a CPU write is followed by many clocks before the next DMA cycle.
            if dma_adr(7 downto 2) = "111111" then ones_a <= '1'; else ones_a <= '0'; end if;
            if dma_adr(15 downto 8) = x"FF"   then ones_b <= '1'; else ones_b <= '0'; end if;
            if dma_adr(23 downto 16) = x"FF"  then ones_c <= '1'; else ones_c <= '0'; end if;
        end if;
    end process;

    -- byte writes to $DD000C..F ($DD000C holds bits 31:24); CPU only.
    -- ctrdsk (AS and the address seen at the previous falling edge) keeps
    -- the first edge, where the write data may not be valid yet, out.
    dma_wr(3) <= '1' when ctrdsk = '1' and nAS = '0' and RW = '0' and A(1 downto 0) = "00" else '0';
    dma_wr(2) <= '1' when ctrdsk = '1' and nAS = '0' and RW = '0' and A(1 downto 0) = "01" else '0';
    dma_wr(1) <= '1' when ctrdsk = '1' and nAS = '0' and RW = '0' and A(1 downto 0) = "10" else '0';
    dma_wr(0) <= '1' when ctrdsk = '1' and nAS = '0' and RW = '0' and A(1 downto 0) = "11" else '0';
    dma_end  <= '1' when nAS = '1' and as_d = '1' else '0';
    dma_inc2 <= not term32 or dma_adr(1);
    dma_hi   <= dma_end and (term32 or dma_adr(1));   -- carry into bit 2

    tgl_proc: process(dma_end, dma_inc2, dma_hi, dma_adr, ones_a, ones_b, ones_c)
        variable run : std_logic;
    begin
        dma_tgl(1) <= dma_end and dma_inc2;
        run := dma_hi;
        for i in 2 to 31 loop
            if i = 8 then
                run := dma_hi and ones_a;
            elsif i = 16 then
                run := dma_hi and ones_a and ones_b;
            elsif i = 24 then
                run := dma_hi and ones_a and ones_b and ones_c;
            end if;
            dma_tgl(i) <= run;
            run := run and dma_adr(i);
        end loop;
    end process;

    -- remembers whether STERM or DSACK0 was seen during the current DMA cycle.
    -- Sampled on the rising edge, where synchronous terminations are valid.
    term_proc: process(CLK)
    begin
        if rising_edge(CLK) then
            if nAS = '0' then
                if nOWN = '0' and (nSTERMIO = '0' or nDSACK0 = '0') then
                    term32 <= '1';
                end if;
            elsif as_d = '0' then        -- the counter has stepped already
                term32 <= '0';
            end if;
        end if;
    end process;

    --------------------------------------------------------------- refresh
    -- refresh interval in CPUCLK cycles: 154, 238, 380 or off
    rcnt_end <= '1' when (cfg_rr = "00" and rcnt = 153)
                      or (cfg_rr = "01" and rcnt = 237)
                      or (cfg_rr(1) = '1' and rcnt = 379) else '0';

    -- No reset: the flip-flops power up as 0 and the counter is free running.
    ref_proc: process(CLK)
    begin
        if falling_edge(CLK) then
            if rcnt_end = '1' then
                rcnt <= (others => '0');
            else
                rcnt <= rcnt + 1;
            end if;
            if state(3) = '1' then            -- refresh in progress
                refreq <= '0';
            end if;
            if rcnt_end = '1' and cfg_rr /= "11" then
                refreq <= '1';
            end if;
        end if;
    end process;

    ----------------------------------------------------------- DRAM control
    bank <= A(23 downto 22) when cfg_size = '1' else A(21 downto 20);
    with bank select ras_sel <=
        "1110" when "00",
        "1101" when "01",
        "1011" when "10",
        "0111" when others;

    -- Page mode. row_l is the row of the open page: it is loaded when MA
    -- switches from the row to the column, half a clock after RAS went low.
    -- The address is stable then, so the flip-flops need no enable and no
    -- reset, just rowsel as their clock. (A refresh loads it too, but no
    -- page is open after a refresh.)
    page_gen: if PAGE_MODE generate
        row_proc: process(rowsel)
        begin
            if falling_edge(rowsel) then
                row_l <= A(20 downto 12) & row0;
            end if;
        end process;
    end generate;
    -- leave the page open after this access (never behind a DMA cycle)
    stay <= cfg_page and nOWN;

    -- Page comparator. Only looked at in S_OPEN, where exactly one RAS is low.
    -- A miss is: other row, other bank (the RAS of the addressed bank is
    -- high), or stay not set: a DMA cycle (the SDMAC always gets standard
    -- cycles, with the same timing as without page mode), or page mode
    -- switched off while the page was open. So a hit always leaves the page
    -- open. In two halves, so that each fits into one macrocell with the
    -- product terms of one or two neighbours.
    miss_lo <= '1' when not PAGE_MODE or A(15 downto 12) /= row_l(15 downto 12)
                        or row0 /= row_l(11) else '0';
    miss_hi <= '1' when not PAGE_MODE or A(20 downto 16) /= row_l(20 downto 16)
                        or (ras_r and not ras_sel) /= "0000" or stay = '0' else '0';

    five <= SPEED and not cfg_skip;

    -- byte lanes to write (MC68030 UM table 7-4); reads use all four
    lanes_proc: process(RW, SIZE, A)
        variable sa : std_logic_vector(3 downto 0);
    begin
        sa := SIZE & A(1 downto 0);
        if RW = '1' then
            lanes <= "0000";
        else
            case sa is
                when "0100" => lanes <= "0111";   -- byte
                when "0101" => lanes <= "1011";
                when "0110" => lanes <= "1101";
                when "0111" => lanes <= "1110";
                when "1000" => lanes <= "0011";   -- word
                when "1001" => lanes <= "1001";
                when "1010" => lanes <= "1100";
                when "1011" => lanes <= "1110";
                when "1100" => lanes <= "0001";   -- 3 bytes
                when "1101" => lanes <= "1000";
                when "1110" => lanes <= "1100";
                when "1111" => lanes <= "1110";
                when "0000" => lanes <= "0000";   -- long word
                when "0001" => lanes <= "1000";
                when "0010" => lanes <= "1100";
                when others => lanes <= "1110";
            end case;
        end if;
    end process;

    -- column bits A3:A2 advance during a burst
    col10(0) <= A(2) xor offs(0);
    col10(1) <= A(3) xor offs(1) xor (A(2) and offs(0));

    -- CBACK: one more long word can follow (at most 4, Wrap stops at A3:A2=11)
    cb_ok <= '1' when cfg_burst = '1' and RW = '1' and nCBREQ = '0'
                  and (cfg_wrap = '1' or col10 /= "11") and offs /= "11" else '0';

    -- States decoded once, from flip-flops only (and the page comparator).
    -- qas and nAS go straight to the flip-flops below, so AS still reaches
    -- them through two logic levels.
    -- No access starts while a CAS is still low: behind a read, CAS stays
    -- low until the bus master has taken AS away (see hold).
    n_idle <= '1' when state = S_IDLE and refreq = '0' and cas_r = "1111" else '0';
    n_hit  <= '1' when state = S_OPEN and refreq = '0' and miss_lo = '0' and miss_hi = '0'
                       and cas_r = "1111" else '0';
    n_miss <= '1' when state = S_OPEN and refreq = '0' and (miss_lo = '1' or miss_hi = '1')
                       and cas_r = "1111" else '0';
    -- RAS goes high: refresh closes the page, end of an access, end of a refresh
    n_cl   <= '1' when (state = S_OPEN and rgo = '1')
                    or (sterm_r = '0' and cback_r = '1' and stay = '0')
                    or state = S_REF4 or ill = '1' else '0';

    -- A refresh starts when one is due and all CAS are high. Behind an
    -- access, CAS stays low until AS is gone (hold), and the refresh waits
    -- in S_PRE, S_IDLE or S_OPEN for that: one or two clocks for the 68030,
    -- a few more for Super Buster. After 64 clocks cas_up ends the hold, so
    -- a bus master that keeps AS low cannot stop the refresh. The refresh
    -- counter runs on meanwhile: a late refresh does not delay the next.
    rgo <= '1' when refreq = '1' and cas_r = "1111" else '0';

    -- The six state codes that are not used. Nothing leads into them, but a
    -- disturbed clock at power-up might, and they have no way out by
    -- themselves: the RAM would stay dead until the Amiga is switched off.
    ill <= '1' when (state(3) = '1' and state(0) = '1')
                 or state = "0101" or state = "0010" else '0';
    -- STERM (and CBACK) go low on this edge
    term_go <= '1' when (state = S_ACC1 and five = '0') or state = S_ACC2
                     or (state = S_BEAT and sterm_r = '1' and nAS = '0')
                     or (n_hit = '1' and qas = '1') else '0';
    -- the access ends on this edge: last long word latched, or AS gone in GAP
    beat_end <= '1' when (sterm_r = '0' and cback_r = '1')
                      or (state = S_BEAT and sterm_r = '1' and nAS = '1') else '0';

    -- state transitions, as the bits that toggle:
    --   IDLE -> ACC1 (access) | PRE (refresh)
    --   OPEN -> BEAT (hit read) | ACC2 with STERM low (hit write) | PRE (miss, refresh)
    --           | IDLE (fast page miss: the access starts one clock earlier)
    --   ACC1 -> ACC2 (5 clocks) | BEAT;  ACC2 -> BEAT | OPEN (hit write)
    --   BEAT -> BEAT (burst) | OPEN (page stays open) | PRE
    --   PRE  -> REF1 (refresh) | IDLE;  REF1 -> REF2 -> REF3 -> REF4 -> PRE
    --   PRE with a refresh due that waits for CAS: stays
    --   unused code -> IDLE: every bit that is set toggles
    st_tgl(3) <= '1' when (state = S_PRE and rgo = '1') or state = S_REF4
                       or (ill = '1' and state(3) = '1') else '0';
    st_tgl(2) <= '1' when (state = S_IDLE and rgo = '1')
                       or (n_hit = '1' and qas = '1' and RW = '0')
                       or (n_miss = '1' and qas = '1' and cfg_fast = '1')
                       or (state = S_ACC1 and five = '0') or state = S_ACC2
                       or (state = S_PRE and refreq = '0')
                       or state = S_REF2 or state = S_REF4
                       or (ill = '1' and state(2) = '1') else '0';
    st_tgl(1) <= '1' when state = S_ACC1
                       or (n_miss = '1' and qas = '1')
                       or (state = S_OPEN and rgo = '1')
                       or (beat_end = '1' and stay = '0')
                       or state = S_REF1 or state = S_REF3
                       or (ill = '1' and state(1) = '1') else '0';
    st_tgl(0) <= '1' when (n_idle = '1' and qas = '1') or (n_hit = '1' and qas = '1')
                       or beat_end = '1' or (ill = '1' and state(0) = '1') else '0';

    -- No reset, see "Power-up" at the top: the flip-flops power up in S_IDLE
    -- with RAS, WE, STERM and CBACK high.
    mem_proc: process(CLK)
    begin
        if falling_edge(CLK) then
            state <= state xor st_tgl;

            ------------------------------------------------------------ RAS
            for i in 0 to 3 loop
                if ras_r(i) = '1' then
                    if (n_idle = '1' and qas = '1' and ras_sel(i) = '0') or state = S_REF1 then
                        ras_r(i) <= '0';
                    end if;
                elsif n_cl = '1' or (n_miss = '1' and qas = '1')
                      or (state = S_BEAT and sterm_r = '1' and nAS = '1' and stay = '0') then
                    ras_r(i) <= '1';
                end if;
            end loop;

            ------------------------------- STERM, CBACK: low for one clock (LAT)
            if sterm_r = '0' then
                sterm_r <= '1';
            elsif term_go = '1' then
                sterm_r <= '0';
            end if;
            if cback_r = '0' then
                cback_r <= '1';
            elsif term_go = '1' and cb_ok = '1' then
                cback_r <= '0';
            end if;

            ------------------ WE: low from the start of a write to the clock
            -- after LAT. All states of an access have state(0) set; the state
            -- after LAT (S_OPEN or S_PRE) does not. On a page hit, WE and CAS
            -- rise together; a refresh lowers RAS two clocks later at the
            -- earliest.
            if we_r = '0' then
                if state(0) = '0' then we_r <= '1'; end if;
            elsif (n_idle = '1' or n_hit = '1') and qas = '1' and RW = '0' then
                we_r <= '0';
            end if;

        end if;
    end process;

    ---------------------------------------------------------------- CAS
    -- Write on a page hit (3 clocks): WE and STERM go low on f1, the 68030
    -- sees STERM on r2 and ends the cycle on f2. Its data is valid from
    -- r1 + 20 ns (f1 at 25 MHz; a 74F245 later at the DRAM) until r3 + 3 ns,
    -- and the DRAM wants it from CAS low (tDS = 0) until 15 ns later (tDH).
    -- Neither f1 nor f2 fits, so CAS has to fall on r2: while the clock is
    -- high between r2 and f2, it pulls the CAS flip-flops low through their
    -- asynchronous input (15.3 ns from the clock pin to CAS at most). On f2
    -- they simply stay low; CAS and WE rise on f3.
    --
    -- whit comes from flip-flops that change on f1 and f2, when the clock
    -- has just gone low. It has its own macrocell, so it always arrives
    -- after the clock: no glitch on f1 and none on f2.
    whit <= '1' when PAGE_MODE and state = S_ACC2 and sterm_r = '0' else '0';

    -- CAS stays low behind the last long word of an access, so the read data
    -- stays on the bus: until the bus master has taken AS away, one clock for
    -- the 68030. The Commodore chip holds CAS for 3/4 of a clock there. Super
    -- Buster needs it: as master for a Zorro III card it keeps AS low until
    -- the card has latched the data, which it passes on unlatched.
    --
    -- hold is set on LAT and cleared by AS itself, not by a clock edge: the
    -- 68030 takes AS away up to 18 ns after LAT, and CAS has to see that on
    -- the next edge. Should it miss that edge, CAS rises one clock later and
    -- the next access waits for it (n_idle, n_hit, n_miss).
    hold_proc: process(CLK, nAS)
    begin
        if nAS = '1' then
            hold <= '0';
        elsif falling_edge(CLK) then
            if sterm_r = '0' and cback_r = '1' then
                hold <= '1';
            end if;
        end if;
    end process;

    -- CAS rises without waiting for AS:
    --   on LAT, when another long word of a burst follows
    --   while waiting (S_IDLE, S_OPEN, S_PRE) with a refresh that has been
    --     due for 64 clocks (rcnt starts at 0 when it becomes due): the
    --     refresh ends the hold
    --   at the end of a refresh, with RAS
    cas_up <= '1' when (sterm_r = '0' and state(2) = '1' and cback_r = '0')
                    or (state(3) = '0' and state(0) = '0' and refreq = '1' and rcnt(6) = '1')
                    or state = S_REF4 else '0';

    cas_gen: for i in 0 to 3 generate
        cas_ar(i) <= whit and CLK and not lanes(i);

        -- No reset: the flip-flops power up as 1, and S_IDLE sets them as
        -- well. That and the late rise after a refresh keep CAS at the six
        -- product terms it had before (v1: the CAS and RAS function block
        -- has none to spare).
        cas_proc: process(CLK, cas_ar)
        begin
            if cas_ar(i) = '1' then
                cas_r(i) <= '0';
            elsif falling_edge(CLK) then
                if cas_r(i) = '1' then
                    if ((state = S_ACC1 or state = S_ACC2) and lanes(i) = '0')
                       or (n_hit = '1' and qas = '1' and RW = '1')
                       or (state = S_BEAT and sterm_r = '1' and nAS = '0')
                       or (state = S_PRE and rgo = '1') then
                        cas_r(i) <= '0';
                    end if;
                -- high again: see cas_up, or in S_IDLE, S_OPEN and S_PRE as
                -- soon as AS is high (hold). hold goes straight to these
                -- flip-flops: through cas_up it would be too late for the
                -- edge behind LAT.
                elsif cas_up = '1' or (state(3) = '0' and state(0) = '0' and hold = '0') then
                    cas_r(i) <= '1';
                end if;
            end if;
        end process;
    end generate;

    -- burst long word counter (no reset: it is only ever non-zero inside a burst)
    offs_proc: process(CLK)
    begin
        if falling_edge(CLK) then
            if sterm_r = '0' and cback_r = '0' then
                offs <= offs + 1;
            elsif beat_end = '1' then
                offs <= "00";
            end if;
        end if;
    end process;

    -- MA shows the row while all banks are precharged, the column otherwise.
    -- Switching on the rising edge gives tRAH = 1/2 clock after RAS.
    rowsel_proc: process(CLK)
    begin
        if rising_edge(CLK) then
            if ras_r = "1111" then
                rowsel <= '1';
            else
                rowsel <= '0';
            end if;
        end if;
    end process;

    -- Address mapping of the Commodore chip. Row: A20..A12 and, as the
    -- lowest bit, A21 (1M x 4 DRAMs) or A11 (256K x 4, which have no MA9).
    -- Column: A11..A2. A page is 4 KB with 1M x 4 DRAMs and 2 KB with 256K x 4.
    row0 <= A(21) when cfg_size = '1' else A(11);
    MA <= A(20 downto 12) & row0 when rowsel = '1' else
          A(11 downto 4) & col10;

    RAS <= ras_r;
    CAS <= cas_r;
    nWE <= we_r;
    nSTERMIO <= sterm_r when qas = '1' else 'Z';
    nCBACK   <= cback_r when qas = '1' else 'Z';
    nBUFEN   <= not qas;
    CLK_GEN_OUT <= 'Z';

end Behavioral;
