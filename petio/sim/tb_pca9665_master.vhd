library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

entity tb_pca9665_master is
end entity;

architecture tb of tb_pca9665_master is
  signal clk : std_logic := '0';
  signal phi2 : std_logic := '0';
  signal nres : std_logic := '0';
  signal sel : std_logic := '0';
  signal rwb : std_logic := '1';
  signal addr : std_logic_vector(1 downto 0) := "00";
  signal din, dout : std_logic_vector(7 downto 0) := x"00";
  signal irq : std_logic;
  signal scl, sda : std_logic := 'H';
  signal slave_sda : std_logic := 'Z';
  signal slave_scl, other_sda, other_scl : std_logic := 'Z';
  signal recovery_sda : std_logic := 'Z';
  signal recovery_arm : std_logic := '0';
  signal short_scl, illegal_sda : std_logic := 'Z';
  signal short_arm, illegal_arm : std_logic := '0';
  signal timing_arm : std_logic := '0';
  signal sda_rise : time := 0 ns;  -- rise time of SDA when it is released
begin
  clk <= not clk after 27 ns;
  phi2 <= not phi2 after 500 ns;
  scl <= 'H';

  -- SDA pull-up: after a release, the line stays low (weak) for sda_rise
  sda_pullup: process
  begin
    sda <= 'H';
    wait until sda = '0' and sda_rise > 0 ns;
    while sda /= 'L' loop
      sda <= 'L';
      wait until sda = 'L';
      wait until sda = '0' for sda_rise;
    end loop;
  end process;

  sda <= slave_sda;
  sda <= other_sda;
  sda <= recovery_sda;
  sda <= illegal_sda;
  scl <= slave_scl;
  scl <= other_scl;
  scl <= short_scl;

  dut: entity work.pca9665_master
    port map (clk, phi2, nres, sel, rwb, addr, din, dout, irq, scl, sda);

  slave: process
    procedure start_condition is
    begin
      loop
        wait until falling_edge(sda);
        exit when to_x01(scl) = '1';
      end loop;
    end procedure;
    procedure receive_byte(expected : std_logic_vector(7 downto 0); ack : boolean;
                           stretch : boolean := false) is
      variable b : std_logic_vector(7 downto 0);
    begin
      for i in 7 downto 0 loop
        wait until rising_edge(scl);
        b(i) := to_x01(sda);
        wait until falling_edge(scl);
      end loop;
      assert b = expected report "incorrect transmitted byte" severity failure;
      if ack then slave_sda <= '0'; end if;
      if stretch then
        slave_scl <= '0';
        wait for 25 us;
        slave_scl <= 'Z';
      end if;
      wait until rising_edge(scl);
      wait until falling_edge(scl);
      slave_sda <= 'Z';
    end procedure;
    procedure send_byte(b : std_logic_vector(7 downto 0); ack : boolean) is
    begin
      for i in 7 downto 0 loop
        if b(i) = '0' then slave_sda <= '0'; else slave_sda <= 'Z'; end if;
        wait until rising_edge(scl);
        wait until falling_edge(scl);
      end loop;
      slave_sda <= 'Z';
      wait until rising_edge(scl);
      assert (to_x01(sda) = '0') = ack report "incorrect master ACK" severity failure;
      wait until falling_edge(scl);
    end procedure;
  begin
    start_condition;
    receive_byte(x"A0", true, true);
    receive_byte(x"5A", true);
    start_condition;
    receive_byte(x"A1", true);
    send_byte(x"C3", true);
    send_byte(x"69", false);
    start_condition;
    receive_byte(x"A0", true);
    receive_byte(x"12", true);
    receive_byte(x"34", true);
    start_condition;
    receive_byte(x"A1", true);
    send_byte(x"56", true);
    send_byte(x"78", false);
    start_condition;
    receive_byte(x"A0", true);
    for i in 0 to 66 loop
      receive_byte(std_logic_vector(to_unsigned(i, 8)), true);
    end loop;
    start_condition;
    receive_byte(x"A1", true);
    for i in 0 to 67 loop
      send_byte(std_logic_vector(to_unsigned(i, 8)), i /= 67);
    end loop;
    start_condition;
    receive_byte(x"A0", false);
    start_condition;
    receive_byte(x"A0", false);
    wait;
  end process;

  recovery_slave: process
  begin
    wait until recovery_arm = '1';
    recovery_sda <= '0';
    for i in 1 to 9 loop
      wait until rising_edge(scl);
      wait until falling_edge(scl);
    end loop;
    recovery_sda <= 'Z';
  end process;

  competing_master: process
  begin
    wait until short_arm = '1';
    wait until rising_edge(scl);
    wait for 1 us;
    short_scl <= '0';
    wait for 7 us;
    short_scl <= 'Z';
    wait;
  end process;

  illegal_start: process
  begin
    wait until illegal_arm = '1';
    wait until rising_edge(scl);
    wait for 1 us;
    illegal_sda <= '0';
    wait;
  end process;

  fast_plus_timing: process
    variable rising_at, falling_at : time;
  begin
    wait until timing_arm = '1';
    wait until rising_edge(scl);
    rising_at := now;
    for i in 1 to 7 loop
      wait until falling_edge(scl);
      falling_at := now;
      assert falling_at - rising_at >= 260 ns report "SCL high too short" severity failure;
      wait until rising_edge(scl);
      assert now - falling_at >= 500 ns report "SCL low too short" severity failure;
      assert now - rising_at >= 1 us and now - rising_at <= 1250 ns
        report "Fast-mode Plus SCL frequency outside 800 kHz to 1 MHz" severity failure;
      rising_at := now;
    end loop;
    wait;
  end process;

  stimulus: process
    procedure write_reg(a : natural; v : std_logic_vector(7 downto 0)) is
    begin
      wait until falling_edge(phi2);
      addr <= std_logic_vector(to_unsigned(a, 2)); din <= v; sel <= '1'; rwb <= '0';
      wait until falling_edge(phi2);
      wait for 200 ns;
      sel <= '0'; rwb <= '1';
    end procedure;
    procedure read_reg(a : natural; expected : std_logic_vector(7 downto 0)) is
    begin
      wait until falling_edge(phi2);
      addr <= std_logic_vector(to_unsigned(a, 2)); sel <= '1'; rwb <= '1';
      wait until rising_edge(phi2);
      wait for 100 ns;
      assert dout = expected report "register " & integer'image(a) & " expected " &
        to_hstring(expected) & " got " & to_hstring(dout) severity failure;
      wait until falling_edge(phi2);
      wait for 200 ns;
      sel <= '0';
    end procedure;
    procedure interrupt(expected : std_logic_vector(7 downto 0)) is
    begin
      if irq /= '1' then wait until irq = '1'; end if;
      read_reg(0, expected);
    end procedure;
    procedure indirect_write(a : natural; v : std_logic_vector(7 downto 0)) is
    begin
      write_reg(0, std_logic_vector(to_unsigned(a, 8)));
      write_reg(2, v);
    end procedure;
    procedure read_buffer_stream(length : natural) is
    begin
      wait until falling_edge(phi2);
      addr <= "01"; sel <= '1'; rwb <= '1';
      for i in 0 to length - 1 loop
        wait until rising_edge(phi2);
        wait for 100 ns;
        assert dout = std_logic_vector(to_unsigned(i, 8))
          report "incorrect consecutive buffered read at " & integer'image(i)
          severity failure;
        wait until falling_edge(phi2);
      end loop;
      wait for 200 ns;
      sel <= '0';
    end procedure;
    procedure write_buffer_stream(length : natural) is
    begin
      wait until falling_edge(phi2);
      addr <= "01"; sel <= '1'; rwb <= '0';
      for i in 0 to length - 1 loop
        din <= std_logic_vector(to_unsigned(i, 8));
        wait until falling_edge(phi2);
      end loop;
      wait for 200 ns;
      sel <= '0'; rwb <= '1';
    end procedure;
  begin
    wait for 2 us; nres <= '1';
    read_reg(0, x"F8");
    read_reg(3, x"00");
    write_reg(0, x"01");
    read_reg(2, x"E0");
    indirect_write(2, x"00");
    read_reg(2, x"9D");
    indirect_write(3, x"00");
    read_reg(2, x"86");
    indirect_write(4, x"00");
    write_reg(3, x"60");
    indirect_write(5, x"A5");
    write_reg(0, x"04");
    write_reg(0, x"05");
    write_reg(2, x"5A");
    read_reg(3, x"60");
    interrupt(x"08");
    short_arm <= '1';
    write_reg(1, x"A0");
    write_reg(3, x"40");
    interrupt(x"18");
    write_reg(1, x"5A");
    write_reg(3, x"40");
    interrupt(x"28");
    write_reg(3, x"60");
    interrupt(x"10");
    write_reg(1, x"A1");
    write_reg(3, x"40");
    interrupt(x"40");
    write_reg(3, x"C0");
    interrupt(x"50");
    read_reg(1, x"C3");
    write_reg(3, x"40");
    interrupt(x"58");
    read_reg(1, x"69");
    write_reg(3, x"50");
    wait for 30 us;
    read_reg(0, x"F8");

    write_reg(3, x"61");
    interrupt(x"08");
    indirect_write(0, x"03");
    write_reg(1, x"A0");
    write_reg(1, x"12");
    write_reg(1, x"34");
    write_reg(3, x"41");
    interrupt(x"28");
    read_reg(2, x"03");
    indirect_write(0, x"82");
    write_reg(1, x"A1");
    write_reg(3, x"61");
    interrupt(x"10");
    write_reg(3, x"41");
    interrupt(x"58");
    read_reg(2, x"82");
    read_reg(1, x"56");
    read_reg(1, x"78");
    write_reg(3, x"51");
    wait for 30 us;

    indirect_write(6, x"02");
    indirect_write(2, x"11");
    indirect_write(3, x"09");
    write_reg(3, x"61");
    interrupt(x"08");
    timing_arm <= '1';
    indirect_write(0, x"44");
    write_reg(1, x"A0");
    write_buffer_stream(67);
    write_reg(3, x"41");
    interrupt(x"28");
    read_reg(2, x"44");
    write_reg(3, x"51");
    wait for 30 us;

    write_reg(3, x"61");
    interrupt(x"08");
    indirect_write(0, x"C4");
    write_reg(1, x"A1");
    write_reg(3, x"41");
    interrupt(x"58");
    read_reg(2, x"C4");
    read_buffer_stream(68);
    write_reg(3, x"51");
    wait for 30 us;

    write_reg(3, x"60");
    interrupt(x"08");
    write_reg(1, x"A0");
    write_reg(3, x"40");
    interrupt(x"20");
    write_reg(3, x"71");
    interrupt(x"08");
    indirect_write(0, x"00");
    write_reg(1, x"A0");
    write_reg(3, x"41");
    interrupt(x"FC");
    indirect_write(0, x"45");
    write_reg(3, x"41");
    interrupt(x"FC");
    indirect_write(0, x"01");
    write_reg(1, x"A0");
    write_reg(3, x"41");
    interrupt(x"20");
    write_reg(3, x"51");
    wait for 30 us;

    indirect_write(5, x"A5");
    write_reg(2, x"5A");
    wait for 2 us;
    read_reg(3, x"00");
    read_reg(0, x"F8");

    indirect_write(4, x"00");
    write_reg(3, x"60");
    interrupt(x"08");
    other_sda <= '0';
    write_reg(1, x"A0");
    write_reg(3, x"40");
    interrupt(x"38");
    assert to_x01(scl) = '1' report "SCL not released after arbitration loss" severity failure;
    other_sda <= 'Z';
    wait for 10 us;
    indirect_write(5, x"A5");
    write_reg(2, x"5A");
    wait for 2 us;

    indirect_write(4, x"80");
    other_scl <= '0';
    write_reg(3, x"60");
    interrupt(x"78");
    other_scl <= 'Z';
    wait for 2 us;
    assert to_x01(scl) = '1' and to_x01(sda) = '1'
      report "bus not released after timeout" severity failure;
    write_reg(3, x"60");
    wait for 200 us;
    read_reg(0, x"78");

    indirect_write(5, x"A5");
    write_reg(2, x"5A");
    wait for 2 us;
    indirect_write(4, x"80");
    other_sda <= '0';
    write_reg(3, x"60");
    interrupt(x"70");
    other_sda <= 'Z';
    wait for 10 us;

    indirect_write(5, x"A5");
    write_reg(2, x"5A");
    wait for 2 us;
    -- successful recovery, with an ideal SDA edge and with the longest rise
    -- time allowed in Standard-mode
    for i in 0 to 1 loop
      sda_rise <= i * 1 us;
      indirect_write(4, x"80");
      recovery_arm <= '1';
      write_reg(3, x"60");
      interrupt(x"08");
      recovery_arm <= '0';
      write_reg(1, x"A0");
      write_reg(3, x"40");
      interrupt(x"20");
      write_reg(3, x"50");
      wait for 30 us;
      indirect_write(5, x"A5");
      write_reg(2, x"5A");
      wait for 2 us;
    end loop;
    sda_rise <= 0 ns;
    indirect_write(4, x"00");
    write_reg(3, x"60");
    interrupt(x"08");
    illegal_arm <= '1';
    write_reg(1, x"A0");
    write_reg(3, x"40");
    interrupt(x"00");
    report "PCA9665 master tests passed" severity note;
    finish;
  end process;

  watchdog: process
  begin
    wait for 30 ms;
    assert false report "PCA9665 test timed out" severity failure;
  end process;
end architecture;
