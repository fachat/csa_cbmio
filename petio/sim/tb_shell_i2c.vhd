library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

entity tb_shell_i2c is end entity;

architecture tb of tb_shell_i2c is
  signal phi2, clk : std_logic := '0';
  signal nres, rwb, niosel : std_logic := '0';
  signal a : std_logic_vector(11 downto 0) := x"80C";
  signal d : std_logic_vector(7 downto 0);
  signal cpu_d : std_logic_vector(7 downto 0) := (others => 'Z');
  signal scl, sda : std_logic := 'H';
  signal irq, nbe : std_logic;
  signal up : std_logic_vector(14 downto 0) := (others => 'Z');
  signal dio : std_logic_vector(7 downto 0) := (others => 'H');
  signal c1sw, cwr, ren, ifc, ndac, nrfd, dav, eoi, atn, psrq : std_logic := 'H';
begin
  phi2 <= not phi2 after 500 ns;
  clk <= not clk after 27 ns;
  d <= cpu_d;
  scl <= 'H';
  sda <= 'H';

  dut: entity work.Shell
    port map (
      phi2 => phi2, rwb => rwb, niosel => niosel, nres => nres, A => a, D => d,
      irq => irq, nbe => nbe,
      spiiosel => open, spimosi => open, spimiso => '1', spiclk => open,
      sda => sda, scl => scl, ser_clk => clk,
      lcts => '1', lrts => open, lrx => '1', ltx => open,
      ldsr => '1', ldtr => open, ldcd => '1', lri => '1',
      rcts => '1', rrts => open, rrx => '1', rtx => open, rdsr => '1', rdtr => open,
      c1sw => c1sw, cwr => cwr, c1rd => '1', c1mtr => open, up => up,
      datain => '1', clkin => '1', satnin => '1', srqin => '1',
      dataout => open, clkout => open, satnout => open, srqout => open,
      ksel => open, kin_clk => open, kin_latch => open, kin_q7 => '1',
      dio => dio, ren => ren, ifc => ifc, ndac => ndac, nrfd => nrfd,
      dav => dav, eoi => eoi, atn => atn, psrq => psrq,
      te => open, dc => open, atna_out => open
    );

  process
  begin
    wait for 2 us; nres <= '1'; rwb <= '1';
    wait for 1 us;
    for i in 12 to 15 loop
      a <= std_logic_vector(to_unsigned(16#800# + i, 12));
      wait for 100 ns;
      assert nbe = '0' report "I2C register not decoded" severity failure;
    end loop;
    a <= x"80B"; wait for 100 ns;
    assert nbe = '1' and d = x"E8" report "neighboring address decoded" severity failure;
    a <= x"90C"; wait for 100 ns;
    assert nbe = '1' report "wrong I/O page decoded" severity failure;
    a <= x"80C"; niosel <= '1'; wait for 100 ns;
    assert nbe = '1' report "I/O selected without niosel" severity failure;
    niosel <= '0'; wait for 100 ns;
    assert nbe = '0' and d = x"F8" report "status not on CPU bus" severity failure;

    wait until falling_edge(phi2);
    a <= x"80F"; rwb <= '0'; cpu_d <= x"60";
    wait until falling_edge(phi2);
    wait for 200 ns; cpu_d <= (others => 'Z'); rwb <= '1';
    wait until falling_edge(sda);
    assert to_x01(scl) = '1' report "START not on Shell pins" severity failure;
    wait until irq = '1';
    a <= x"80C"; wait for 100 ns;
    assert d = x"08" report "START status not on Shell bus" severity failure;
    assert nbe = '0' report "Shell did not select I2C" severity failure;
    report "Shell I2C integration tests passed" severity note;
    finish;
  end process;

  process
  begin
    wait for 2 ms;
    assert false report "Shell I2C test timed out" severity failure;
  end process;
end architecture;
