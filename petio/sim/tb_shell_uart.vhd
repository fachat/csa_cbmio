-- Integration coverage for both PC16550D-style UART register banks and pins.
-- Register/feature names correspond to the data sheet linked in uart16550.vhd.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

entity tb_shell_uart is
end entity;

architecture tb of tb_shell_uart is
  constant serial_period : time := 54.253472 ns;
  constant external_bit_period : time := 8681 ns;
  signal phi2, clk, clk_enable : std_logic := '0';
  signal nres, rwb, niosel : std_logic := '0';
  signal a : std_logic_vector(11 downto 0) := x"818";
  signal d, cpu_d : std_logic_vector(7 downto 0) := (others => 'Z');
  signal irq, nbe, ltx, rtx, lrts, rrts, ldtr, rdtr : std_logic;
  signal external_rx : std_logic_vector(1 downto 0) := "11";
  signal use_external_rx : std_logic := '0';
  signal lrx_in, rrx_in : std_logic;
  signal lcts, ldsr, ldcd, lri, rcts, rdsr : std_logic := '1';
  signal scl, sda : std_logic := 'H';
  signal up : std_logic_vector(14 downto 0) := (others => 'Z');
  signal dio : std_logic_vector(7 downto 0) := (others => 'H');
  signal c1sw, cwr, ren, ifc, ndac, nrfd, dav, eoi, atn, psrq : std_logic := 'H';
begin
  -- The CPU runs at 1 MHz. Enable the 18.432 MHz serial clock
  -- only after proving that CPU-side register accesses do not depend on it.
  phi2 <= not phi2 after 500 ns;
  clk <= not clk after serial_period / 2 when clk_enable = '1' else '0';
  d <= cpu_d;
  -- Normally cross-connect TX to the opposite RX; the external source below
  -- can instead drive each RX pin independently of either UART transmitter.
  lrx_in <= external_rx(0) when use_external_rx = '1' else rtx;
  rrx_in <= external_rx(1) when use_external_rx = '1' else ltx;
  dut: entity work.Shell
    port map (
      phi2 => phi2,
      rwb => rwb,
      niosel => niosel,
      nres => nres,
      A => a,
      D => d,
      irq => irq,
      nbe => nbe,
      spiiosel => open,
      spimosi => open,
      spimiso => '1',
      spiclk => open,
      sda => sda,
      scl => scl,
      ser_clk => clk,
      lcts => lcts,
      lrts => lrts,
      lrx => lrx_in,
      ltx => ltx,
      ldsr => ldsr,
      ldtr => ldtr,
      ldcd => ldcd,
      lri => lri,
      rcts => rcts,
      rrts => rrts,
      rrx => rrx_in,
      rtx => rtx,
      rdsr => rdsr,
      rdtr => rdtr,
      c1sw => c1sw,
      cwr => cwr,
      c1rd => '1',
      c1mtr => open,
      up => up,
      datain => '1',
      clkin => '1',
      satnin => '1',
      srqin => '1',
      dataout => open,
      clkout => open,
      satnout => open,
      srqout => open,
      ksel => open,
      kin_clk => open,
      kin_latch => open,
      kin_q7 => '1',
      dio => dio,
      ren => ren,
      ifc => ifc,
      ndac => ndac,
      nrfd => nrfd,
      dav => dav,
      eoi => eoi,
      atn => atn,
      psrq => psrq,
      te => open,
      dc => open,
      atna_out => open
    );

  process
    constant pattern : std_logic_vector(7 downto 0) := x"A6";
    -- Drive a full selected 6502 bus cycle; writes commit at falling phi2.
    procedure write_reg(address : natural; value : std_logic_vector(7 downto 0)) is
    begin
      wait until rising_edge(phi2);
      a <= std_logic_vector(to_unsigned(address, 12));
      rwb <= '0';
      cpu_d <= value;
      niosel <= '0';
      wait until falling_edge(phi2);
      wait for 20 ns;
      cpu_d <= (others => 'Z');
      rwb <= '1';
      niosel <= '1';
    end procedure;
    -- Sample read data during phi2 high, then allow read side effects at
    -- falling phi2 before releasing the select.
    procedure read_reg(address : natural; variable value : out std_logic_vector(7 downto 0);
                       check_hold : boolean := false) is
    begin
      wait until rising_edge(phi2);
      a <= std_logic_vector(to_unsigned(address, 12));
      rwb <= '1';
      cpu_d <= (others => 'Z');
      niosel <= '0';
      wait for 200 ns;
      value := d;
      wait until falling_edge(phi2);
      wait for 20 ns;
      if check_hold then
        assert d = value report "RBR data changed immediately after the read edge" severity failure;
      end if;
      niosel <= '1';
    end procedure;
    -- Check the start-to-first-data-bit period independently of the receiver.
    procedure check_baud(divisor : natural; wait_for_frame : boolean := true) is
      variable start_time : time;
    begin
      write_reg(16#81B#, x"83");
      write_reg(16#818#, std_logic_vector(to_unsigned(divisor mod 256, 8)));
      write_reg(16#819#, std_logic_vector(to_unsigned(divisor / 256, 8)));
      write_reg(16#81B#, x"03");
      write_reg(16#818#, x"55");
      wait until falling_edge(ltx);
      start_time := now;
      wait until rising_edge(ltx);
      assert now - start_time = divisor * 16 * 10 * serial_period
        report "Incorrect TX bit period for divisor " & integer'image(divisor)
        severity failure;
      -- Wait for the complete 8N1 frame before reprogramming the divisor.
      if wait_for_frame then
        wait for divisor * 16 * 10 * serial_period * 10;
      end if;
    end procedure;
    -- Independent 115200-baud 8N1 source, not synchronized to ser_clk.
    procedure send_external(port_index : natural; value : std_logic_vector(7 downto 0)) is
    begin
      external_rx(port_index) <= '0';
      wait for external_bit_period;
      for i in 0 to 7 loop
        external_rx(port_index) <= value(i);
        wait for external_bit_period;
      end loop;
      external_rx(port_index) <= '1';
      wait for external_bit_period;
    end procedure;
    variable v : std_logic_vector(7 downto 0);
    variable start_time : time;
    variable base : natural;
    variable received : natural;
    type byte_sequence is array (natural range <>) of std_logic_vector(7 downto 0);
    constant f8_sequence : byte_sequence := (x"1B", x"5B", x"31", x"39", x"7E");
  begin
    wait for 2 us;
    nres <= '1';
    rwb <= '1';
    -- SCR and address decode are independent of the stopped serial clock.
    write_reg(16#81F#, x"5A");
    read_reg(16#81F#, v);
    assert v = x"5A" report "left scratch register" severity failure;
    write_reg(16#82F#, x"A5");
    read_reg(16#82F#, v);
    assert v = x"A5" report "right scratch register" severity failure;
    niosel <= '0';
    wait for 20 ns;
    assert nbe = '0' report "upper UART registers not decoded" severity failure;
    a <= x"830";
    wait for 100 ns;
    assert nbe = '1' report "neighboring address decoded" severity failure;
    clk_enable <= '1';

    -- Set DLAB/DLL/DLM for divisor 2, select 8N1 and clear/enable both FIFOs.
    -- Nominal baud is 57600 with the divide-by-10 prescaler and divisor 2.
    for port_index in 0 to 1 loop
      write_reg(16#81B# + port_index * 16, x"80");
      write_reg(16#818# + port_index * 16, x"02");
      write_reg(16#819# + port_index * 16, x"00");
      write_reg(16#81B# + port_index * 16, x"03");
      write_reg(16#81A# + port_index * 16, x"07");
    end loop;
    write_reg(16#81C#, x"03");
    write_reg(16#82C#, x"03");
    assert lrts = '0' and ldtr = '0' and rrts = '0' and rdtr = '0'
      report "modem output pins" severity failure;
    -- Check 8N1 bit timing, right-side RDA interrupt and transfers both ways.
    write_reg(16#829#, x"01");
    write_reg(16#818#, x"A6");
    wait until falling_edge(ltx);
    wait for 8680 ns;
    assert ltx = '0' report "TX start bit" severity failure;
    for i in 0 to 7 loop
      wait for 17361 ns;
      assert ltx = pattern(i)
        report "TX data bit" severity failure;
    end loop;
    wait for 17361 ns;
    assert ltx = '1' report "TX stop bit" severity failure;
    wait for 80 us;
    read_reg(16#82A#, v);
    assert v = x"C4" and irq = '1' report "right receive interrupt" severity failure;
    read_reg(16#828#, v);
    assert v = x"A6" report "left-to-right serial transfer" severity failure;
    wait for 4 us;
    assert irq = '0' report "receive interrupt did not clear" severity failure;
    write_reg(16#828#, x"59");
    wait for 250 us;
    read_reg(16#818#, v);
    assert v = x"59" report "right-to-left serial transfer" severity failure;

    -- Trigger level 4, then check FIFO order and timeout below threshold.
    write_reg(16#82A#, x"41");
    for i in 0 to 3 loop
      write_reg(16#818#, std_logic_vector(to_unsigned(i + 16, 8)));
    end loop;
    wait for 800 us;
    read_reg(16#82A#, v);
    assert v = x"C4" report "FIFO trigger interrupt" severity failure;
    for i in 0 to 3 loop
      read_reg(16#828#, v);
      assert v = std_logic_vector(to_unsigned(i + 16, 8)) report "FIFO order" severity failure;
    end loop;
    write_reg(16#818#, x"EE");
    wait for 1000 us;
    read_reg(16#82A#, v);
    assert v = x"CC" report "FIFO timeout interrupt" severity failure;
    read_reg(16#828#, v);
    assert v = x"EE" report "timeout data" severity failure;

    -- THRE is latched, acknowledged by IIR, and reasserts after a write drains.
    write_reg(16#819#, x"02");
    read_reg(16#81A#, v);
    assert v = x"C2" report "THRE interrupt on enable" severity failure;
    wait for 2 us;
    read_reg(16#81A#, v);
    assert v = x"C1" report "THRE acknowledgement" severity failure;
    write_reg(16#818#, x"33");
    wait for 250 us;
    read_reg(16#81A#, v);
    assert v = x"C2" report "THRE interrupt after transmission" severity failure;
    read_reg(16#828#, v);
    assert v = x"33" report "THRE test data" severity failure;
    write_reg(16#819#, x"00");

    -- LSR parity-error reporting and IIR line-status interrupt: receive an
    -- 8N1 frame with the receiver configured for 8E1, then acknowledge LSR.
    write_reg(16#82B#, x"1B");
    write_reg(16#829#, x"04");
    write_reg(16#818#, x"03");
    wait for 250 us;
    read_reg(16#82A#, v);
    assert v = x"C6" report "line status interrupt" severity failure;
    read_reg(16#82D#, v);
    assert v(2) = '1' and v(7) = '1' report "parity error status" severity failure;
    wait for 4 us;
    read_reg(16#82D#, v);
    assert v(2) = '0' and v(7) = '0' report "line status did not clear" severity failure;
    read_reg(16#828#, v);
    assert v = x"03" report "parity error data" severity failure;

    -- LSR bit 7 summarizes errors behind the FIFO head; advancing RBR must
    -- expose the matching per-byte error immediately on the next bus cycle.
    write_reg(16#82A#, x"43");
    write_reg(16#818#, x"01");
    wait for 250 us;
    write_reg(16#818#, x"03");
    wait for 250 us;
    write_reg(16#818#, x"01");
    wait for 250 us;
    -- FIFO head prefetch belongs to phi2, even if the serial clock stops.
    clk_enable <= '0';
    read_reg(16#82D#, v);
    assert v(7) = '1' and v(4 downto 2) = "000"
      report "FIFO error behind clean head" severity failure;
    read_reg(16#828#, v);
    assert v = x"01" report "clean FIFO head" severity failure;
    read_reg(16#82D#, v);
    assert v(7) = '1' and v(2) = '1'
      report "FIFO head parity error after pop" severity failure;
    read_reg(16#828#, v);
    assert v = x"03" report "errored FIFO byte" severity failure;
    read_reg(16#82D#, v);
    assert v(7) = '0' and v(4 downto 2) = "000"
      report "FIFO error summary after pop" severity failure;
    read_reg(16#828#, v);
    assert v = x"01" report "final clean FIFO byte" severity failure;
    clk_enable <= '1';

    -- Removing an unacknowledged error must not report it against the next
    -- clean head during the half-cycle before its synchronous RAM prefetch.
    write_reg(16#818#, x"03");
    wait for 250 us;
    write_reg(16#818#, x"01");
    wait for 250 us;
    assert irq = '1' report "missing parity interrupt" severity failure;
    read_reg(16#828#, v);
    assert v = x"03" and irq = '0' report "stale error after FIFO pop" severity failure;
    read_reg(16#828#, v);
    assert v = x"01" report "clean byte after errored FIFO head" severity failure;
    write_reg(16#82B#, x"03");
    write_reg(16#829#, x"01");

    -- Reset a nonempty receive FIFO, then receive again.
    write_reg(16#818#, x"AA");
    wait for 250 us;
    write_reg(16#82A#, x"43");
    write_reg(16#818#, x"BB");
    wait for 250 us;
    read_reg(16#828#, v);
    assert v = x"BB" report "receive FIFO reset/reuse" severity failure;

    -- FIFO overrun preserves the first sixteen characters and reports OE.
    write_reg(16#82A#, x"43");
    for i in 0 to 16 loop
      write_reg(16#818#, std_logic_vector(to_unsigned(i + 32, 8)));
    end loop;
    wait for 3100 us;
    read_reg(16#82D#, v);
    assert v(1 downto 0) = "11" report "FIFO overrun status" severity failure;
    wait for 5 us;
    read_reg(16#82D#, v);
    assert v(1) = '0' report "overrun did not clear" severity failure;
    for i in 0 to 15 loop
      read_reg(16#828#, v);
      assert v = std_logic_vector(to_unsigned(i + 32, 8)) report "overrun FIFO order" severity failure;
    end loop;

    -- Reuse the FIFO without clearing it so both RAM address pointers wrap.
    for batch in 0 to 1 loop
      for i in 0 to 11 loop
        write_reg(16#818#, std_logic_vector(to_unsigned(batch * 12 + i, 8)));
      end loop;
      wait for 2200 us;
      for i in 0 to 11 loop
        read_reg(16#828#, v);
        assert v = std_logic_vector(to_unsigned(batch * 12 + i, 8))
          report "FIFO wraparound data" severity failure;
      end loop;
    end loop;

    -- Clearing the TX FIFO does not abort the byte in the shift register.
    write_reg(16#81A#, x"07");
    write_reg(16#82A#, x"43");
    write_reg(16#818#, x"61");
    wait for 30 us;
    write_reg(16#818#, x"62");
    write_reg(16#818#, x"63");
    write_reg(16#81A#, x"05");
    write_reg(16#818#, x"64");
    wait for 500 us;
    read_reg(16#828#, v);
    assert v = x"61" report "TX reset aborted active byte" severity failure;
    read_reg(16#828#, v);
    assert v = x"64" report "TX reset/reuse" severity failure;
    read_reg(16#82D#, v);
    assert v(0) = '0' report "TX reset left queued bytes" severity failure;

    -- A continuous break is reported once, not as a stream of zero bytes.
    write_reg(16#81B#, x"43");
    wait for 250 us;
    read_reg(16#82D#, v);
    assert v(4 downto 3) = "11" report "break/framing status" severity failure;
    read_reg(16#828#, v);
    assert v = x"00" report "break data" severity failure;
    wait for 300 us;
    read_reg(16#82D#, v);
    assert v(0) = '0' report "break generated repeated bytes" severity failure;
    write_reg(16#81B#, x"03");
    wait for 5 us;

    -- Five data bits with 1.5 stop bits.
    write_reg(16#81B#, x"04");
    write_reg(16#82B#, x"04");
    write_reg(16#818#, x"15");
    wait for 250 us;
    read_reg(16#828#, v);
    assert v = x"15" report "5-bit serial frame" severity failure;
    write_reg(16#81B#, x"03");
    write_reg(16#82B#, x"03");

    -- MCR loopback disconnects external TX/RTS/DTR and loops modem outputs
    -- and transmit data back into the left UART's status/receiver.
    write_reg(16#81C#, x"1F");
    write_reg(16#819#, x"01");
    write_reg(16#818#, x"5A");
    wait for 250 us;
    assert ltx = '1' and lrts = '1' and ldtr = '1' report "loopback external pins" severity failure;
    read_reg(16#81E#, v);
    assert v(7 downto 4) = "1111" report "loopback modem inputs" severity failure;
    read_reg(16#818#, v);
    assert v = x"5A" report "internal loopback: " & to_hstring(v) severity failure;
    write_reg(16#819#, x"00");
    write_reg(16#81C#, x"03");

    -- Modem pins are active low; right RI/DCD are unconnected/inactive.
    lcts <= '0';
    ldsr <= '0';
    ldcd <= '0';
    lri <= '0';
    rcts <= '0';
    rdsr <= '0';
    wait for 5 us;
    read_reg(16#81E#, v);
    assert v(7 downto 4) = "1111" report "left modem inputs" severity failure;
    read_reg(16#82E#, v);
    assert v(7 downto 4) = "0011" report "right modem inputs" severity failure;
    read_reg(16#82E#, v);
    assert v(3 downto 0) = "0000" report "modem deltas did not clear" severity failure;

    -- Reset during transmission with the serial clock stopped. The output
    -- must idle immediately, and a later frame must not use stale TX data.
    write_reg(16#818#, x"F0");
    wait until falling_edge(ltx);
    clk_enable <= '0';
    nres <= '0';
    wait for 200 ns;
    assert ltx = '1' and rtx = '1' report "TX output not idle during reset" severity failure;
    nres <= '1';
    clk_enable <= '1';
    for port_index in 0 to 1 loop
      write_reg(16#81B# + port_index * 16, x"80");
      write_reg(16#818# + port_index * 16, x"02");
      write_reg(16#819# + port_index * 16, x"00");
      write_reg(16#81B# + port_index * 16, x"03");
    end loop;
    write_reg(16#818#, x"96");
    wait for 250 us;
    read_reg(16#828#, v);
    assert v = x"96" report "TX data after reset" severity failure;

    -- With the prescaled reference, standard divisors select the usual rates.
    check_baud(1);
    check_baud(12);
    check_baud(257, false);

    -- Reset during the last frame; a zero divisor must leave TX idle even
    -- when a byte is queued, until software supplies a nonzero divisor.
    nres <= '0';
    wait for 2 us;
    nres <= '1';
    write_reg(16#818#, x"55");
    wait for 100 us;
    assert ltx = '1' report "TX started with a zero divisor" severity failure;
    write_reg(16#81B#, x"83");
    write_reg(16#818#, x"01");
    wait until falling_edge(ltx);
    start_time := now;
    wait until rising_edge(ltx);
    assert now - start_time = 16 * 10 * serial_period
      report "Queued TX did not resume at the programmed baud rate" severity failure;

    -- Exercise the OS receive service sequence on both physical RX inputs:
    -- read IIR, then poll LSR.DR and consume RBR until LSR.DR clears.
    nres <= '0';
    use_external_rx <= '1';
    wait for 2 us;
    nres <= '1';
    for port_index in 0 to 1 loop
      base := 16#818# + port_index * 16;
      write_reg(base + 3, x"83");
      write_reg(base, x"01");
      write_reg(base + 1, x"00");
      write_reg(base + 3, x"03");
      write_reg(base + 4, x"0B");
      write_reg(base + 1, x"01");
      read_reg(base + 2, v);
      assert v(0) = '1' report "interrupt before receiving" severity failure;

      -- Non-FIFO mode: one externally received byte triggers IIR.RDA.
      send_external(port_index, x"A5");
      wait for 5 us;
      read_reg(base + 2, v);
      assert v(3 downto 0) = "0100" and irq = '1'
        report "external receive interrupt without FIFO" severity failure;
      read_reg(base + 5, v);
      assert v(0) = '1' and v(4 downto 1) = "0000"
        report "external receive LSR without FIFO" severity failure;
      read_reg(base + 5, v);
      assert v(0) = '1' report "second LSR read lost data-ready" severity failure;
      read_reg(base, v, true);
      assert v = x"A5" report "external receive data without FIFO" severity failure;
      read_reg(base + 5, v);
      assert v(0) = '0' report "non-FIFO LSR.DR remained set" severity failure;
      read_reg(base + 2, v);
      assert v(0) = '1' and irq = '0' report "non-FIFO interrupt did not clear" severity failure;

      -- FIFO trigger level 4: drain all four bytes using LSR.DR, even after
      -- the receive interrupt itself drops below the trigger threshold.
      write_reg(base + 2, x"47");
      wait for 10 us;
      for i in 0 to 2 loop
        send_external(port_index, std_logic_vector(to_unsigned(16#30# + i, 8)));
      end loop;
      wait for 5 us;
      read_reg(base + 2, v);
      assert v(0) = '1' and irq = '0' report "interrupt below FIFO trigger" severity failure;
      send_external(port_index, x"33");
      wait for 5 us;
      read_reg(base + 2, v);
      assert v(3 downto 0) = "0100" and irq = '1'
        report "external receive FIFO trigger interrupt" severity failure;
      received := 0;
      read_reg(base + 5, v);
      while v(0) = '1' loop
        assert received < 4 and v(4 downto 1) = "0000"
          report "unexpected FIFO data or line error" severity failure;
        read_reg(base + 5, v);
        assert v(0) = '1' report "second FIFO LSR read lost data-ready" severity failure;
        read_reg(base, v, true);
        assert v = std_logic_vector(to_unsigned(16#30# + received, 8))
          report "FIFO receive data/order" severity failure;
        received := received + 1;
        read_reg(base + 5, v);
      end loop;
      assert received = 4 report "FIFO drain ended prematurely" severity failure;
      read_reg(base + 2, v);
      assert v(0) = '1' and irq = '0' report "FIFO interrupt did not clear" severity failure;

      -- A typical F8 escape sequence, drained with two LSR reads per byte.
      for i in f8_sequence'range loop
        send_external(port_index, f8_sequence(i));
      end loop;
      wait for 5 us;
      read_reg(base + 2, v);
      assert v(3 downto 0) = "0100" report "F8 receive interrupt" severity failure;
      for i in f8_sequence'range loop
        read_reg(base + 5, v);
        assert v(0) = '1' and v(4 downto 1) = "0000"
          report "F8 LSR before read" severity failure;
        read_reg(base + 5, v);
        assert v(0) = '1' report "F8 second LSR read" severity failure;
        read_reg(base, v, true);
        assert v = f8_sequence(i) report "F8 receive data/order" severity failure;
      end loop;
      read_reg(base + 5, v);
      assert v(0) = '0' report "F8 FIFO did not empty" severity failure;

      -- A short message below the trigger is delivered by the IIR timeout.
      send_external(port_index, x"5A");
      wait for 400 us;
      read_reg(base + 2, v);
      assert v(3 downto 0) = "1100" and irq = '1'
        report "external receive FIFO timeout interrupt" severity failure;
      read_reg(base + 5, v);
      assert v(0) = '1' report "timeout missing LSR.DR" severity failure;
      read_reg(base, v);
      assert v = x"5A" report "timeout receive data" severity failure;
      read_reg(base + 5, v);
      assert v(0) = '0' report "timeout LSR.DR remained set" severity failure;
      wait for 5 us;
      read_reg(base + 2, v);
      assert v(0) = '1' and irq = '0' report "timeout interrupt did not clear" severity failure;
      write_reg(base + 1, x"00");
    end loop;
    report "Shell UART integration tests passed" severity note;
    finish;
  end process;

  -- Bound the test even if a serial edge or interrupt never arrives.
  process
  begin
    wait for 60 ms;
    assert false report "Shell UART test timed out" severity failure;
  end process;
end architecture;
