-- PCA9665 master-mode register interface and I2C controller.
-- Register definitions and state codes: NXP PCA9665/PCA9665A data sheet,
-- Rev. 4, 29 September 2011, sections 7 and 8.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- pca9665_core has the I2C lines split into inputs and "pull low" outputs, for
-- use behind other logic in an FPGA. pca9665_master (at the end of this file)
-- is the same with open-drain pins.
entity pca9665_core is
  port (
    clk      : in std_logic;
    phi2     : in std_logic;
    nres     : in std_logic;
    sel      : in std_logic;
    rwb      : in std_logic;
    addr     : in std_logic_vector(1 downto 0);
    data_in  : in std_logic_vector(7 downto 0);
    data_out : out std_logic_vector(7 downto 0);
    irq      : out std_logic;
    scl_i    : in std_logic;   -- state of the I2C lines
    sda_i    : in std_logic;
    scl_pull : out std_logic;  -- '1' = pull the line low
    sda_pull : out std_logic;
    swrst    : out std_logic   -- one clk cycle: software reset (A5/5A) executed
  );
end entity;

architecture rtl of pca9665_core is
  type buffer_t is array (0 to 67) of std_logic_vector(7 downto 0);
  type state_t is (idle, start_low, start_wait, start_high, start_hold,
                   held, buffer_fetch, buffer_load, bit_low, bit_wait, bit_high,
                   ack_low, ack_wait, ack_high,
                   stop_low, stop_wait, stop_high, stop_release,
                   recover_low, recover_wait, recover_high, fault);
  signal state : state_t;
  signal buffer_mem : buffer_t;
  signal buffer_read_addr : integer range 0 to 67;
  signal buffer_read_data : std_logic_vector(7 downto 0);
  signal buffer_write_addr : integer range 0 to 67;
  signal buffer_write_data : std_logic_vector(7 downto 0);
  signal buffer_write : std_logic;
  signal pointer : integer range 0 to 67;
  signal index : integer range 0 to 68;
  signal total : integer range 0 to 68;
  signal count_reg, own_reg : std_logic_vector(7 downto 0);
  signal low_reg : std_logic_vector(7 downto 0) := x"9D";
  signal high_reg : std_logic_vector(7 downto 0) := x"86";
  signal timeout_reg : std_logic_vector(7 downto 0) := x"FF";
  signal mode_reg : std_logic_vector(7 downto 0) := x"00";
  signal control, status, data_reg : std_logic_vector(7 downto 0);
  signal indirect : std_logic_vector(2 downto 0);
  signal soft_first, soft_reset : std_logic;
  signal cap_rwb, bus_toggle, bus_meta, bus_sync, bus_seen : std_logic;
  signal cap_addr : std_logic_vector(1 downto 0);
  signal cap_data : std_logic_vector(7 downto 0);
  signal scl_meta, scl_in, sda_meta, sda_in : std_logic;
  signal scl_low, sda_low : std_logic;
  signal scl_prev, sda_prev, bus_busy, master_active : std_logic;
  signal timer : integer range 0 to 255;
  signal low_ticks, high_ticks, bit_high_ticks : integer range 0 to 255;
  signal timeout_limit : integer range 0 to 337408;
  signal startup : integer range 0 to 10138;
  signal timeout_counter : integer range 0 to 337408;
  signal idle_counter : integer range 0 to 337408;
  signal free_timer : integer range 0 to 127;
  signal recovery_count : integer range 0 to 9;
  signal recovering : std_logic;
  -- 4.9 us at 18.432 MHz; the I2C specification allows a rise time of 1 us
  constant release_ticks : integer := 90;
  signal bit_index : integer range 0 to 7 := 0;
  signal shift : std_logic_vector(7 downto 0);
  signal address_byte, receiving, read_direction, ack_sent : std_logic;
  signal sampled_sda : std_logic;
  signal resume_status : std_logic_vector(7 downto 0);

  attribute ASYNC_REG : string;
  attribute ASYNC_REG of bus_meta, bus_sync, scl_meta, scl_in, sda_meta, sda_in : signal is "TRUE";

  function is_high(s : std_logic) return boolean is
  begin
    return s = '1' or s = 'H';
  end function;

  -- PCA9665 clock-rate registers and mode-specific minimum counts (section
  -- 7.3.2.3). Convert nominal 28.5 MHz counts to the 18.432 MHz board clock.
  function min_count(m : std_logic_vector(1 downto 0);
                     low_phase : boolean) return integer is
  begin
    case m is
      when "00" => if low_phase then return 157; else return 134; end if;
      when "01" => if low_phase then return 44; else return 20; end if;
      when "10" => if low_phase then return 17; else return 9; end if;
      when others => if low_phase then return 14; else return 5; end if;
    end case;
  end function;

  function ticks(v : std_logic_vector(7 downto 0);
                 m : std_logic_vector(1 downto 0);
                 low_phase : boolean) return integer is
    variable n : unsigned(19 downto 0);
    variable product : unsigned(19 downto 0);
  begin
    if to_integer(unsigned(v)) < min_count(m, low_phase) then
      n := to_unsigned(min_count(m, low_phase), n'length);
    else
      n := resize(unsigned(v), n'length);
    end if;
    -- ceil(n*2649/4096) equals ceil(n*18432/28500) for every 8-bit n.
    -- Shift/add avoids a general multiplier or divider in the FPGA fabric.
    product := shift_left(n, 11) + shift_left(n, 9) + shift_left(n, 6) +
               shift_left(n, 4) + shift_left(n, 3) + n + to_unsigned(4095, 20);
    return to_integer(product(19 downto 12));
  end function;

  function bus_free_ticks(m : std_logic_vector(1 downto 0)) return integer is
  begin
    case m is
      when "00" => return 87;
      when "01" => return 24;
      when others => return 10;
    end case;
  end function;

  function timeout_ticks(v : std_logic_vector(6 downto 0)) return integer is
    variable n, result : unsigned(18 downto 0);
  begin
    n := resize(unsigned(v), n'length) + 1;
    result := shift_left(n, 11) + shift_left(n, 9) + shift_left(n, 6) +
              shift_left(n, 3) + shift_left(n, 2);
    return to_integer(result);
  end function;
begin
  low_ticks <= ticks(low_reg, mode_reg(1 downto 0), true);
  high_ticks <= ticks(high_reg, mode_reg(1 downto 0), false);
  -- SCL is already high during the input synchronizer's three cycles.
  bit_high_ticks <= high_ticks - 3 when high_ticks > 3 else 1;
  timeout_limit <= timeout_ticks(timeout_reg(6 downto 0));

  scl_pull <= scl_low;
  sda_pull <= sda_low;
  swrst <= soft_reset;
  irq <= control(6) and control(3);

  -- The CPU bus is sampled at its own falling edge. The captured bundle
  -- stays stable until the next selected CPU cycle, while the toggle crosses
  -- into the faster serial clock domain.
  process(phi2, nres)
  begin
    if nres = '0' then
      bus_toggle <= '0'; cap_rwb <= '1'; cap_addr <= "00"; cap_data <= x"00";
    elsif falling_edge(phi2) then
      if sel = '1' then
        cap_rwb <= rwb; cap_addr <= addr; cap_data <= data_in;
        bus_toggle <= not bus_toggle;
      end if;
    end if;
  end process;

  -- Synchronous read and write ports let XST infer block RAM. CPU
  -- accesses use pointer; during a transfer the next transmit byte is
  -- prefetched while the current byte is shifted. The two fetch states
  -- provide the first byte after the CPU clears SI.
  buffer_read_addr <= 0 when state = buffer_fetch or state = buffer_load else
                      index + 1 when (state = bit_low or state = bit_wait or
                                      state = bit_high or state = ack_low or
                                      state = ack_wait or state = ack_high) and index < 67 else
                      pointer when state = held or state = idle else 67;
  -- The CPU may fill the buffer only between transfers (while SI is set);
  -- otherwise the serial receiver supplies the write port after each ACK.
  buffer_write <= '1' when nres = '1' and soft_reset = '0' and
                   ((bus_sync /= bus_seen and cap_rwb = '0' and cap_addr = "01" and control(0) = '1') or
                    (control(6) = '1' and startup = 0 and state = ack_high and
                     (not is_high(scl_in) or timer = 0) and receiving = '1' and
                     not (ack_sent = '0' and
                          ((is_high(scl_in) and not is_high(sda_in)) or
                           (not is_high(scl_in) and not is_high(sampled_sda)))) and
                     control(0) = '1' and index < 68)) else '0';
  buffer_write_addr <= pointer when bus_sync /= bus_seen and cap_rwb = '0' and
                                    cap_addr = "01" and control(0) = '1'
                       else index when index < 68 else 67;
  buffer_write_data <= cap_data when bus_sync /= bus_seen and cap_rwb = '0' and
                                   cap_addr = "01" and control(0) = '1'
                       else shift;

  process(clk)
  begin
    if rising_edge(clk) then
      if buffer_write = '1' then
        buffer_mem(buffer_write_addr) <= buffer_write_data;
      end if;
      buffer_read_data <= buffer_mem(buffer_read_addr);
    end if;
  end process;

  -- Direct and indirect CPU register reads; buffered data comes from the
  -- synchronous RAM read port (datasheet sections 7.3 and 8.6).
  process(addr, indirect, status, data_reg, control, count_reg, own_reg,
          low_reg, high_reg, timeout_reg, mode_reg, buffer_read_data)
  begin
    case addr is
      when "00" => data_out <= status;
      when "01" =>
        if control(0) = '1' then data_out <= buffer_read_data;
        else data_out <= data_reg; end if;
      when "10" =>
        case indirect is
          when "000" => data_out <= count_reg;
          when "001" => data_out <= own_reg;
          when "010" => data_out <= low_reg;
          when "011" => data_out <= high_reg;
          when "100" => data_out <= timeout_reg;
          when "110" => data_out <= mode_reg;
          when others => data_out <= (others => '0');
        end case;
      when others => data_out <= control;
    end case;
  end process;

  -- Reset and serial-clock domain: synchronize CPU events, update the
  -- register file, and run the transfer and bus-recovery state machines.
  process(clk, nres)
    variable bus_write, bus_read : boolean;
    variable next_count : integer;
    variable active_status : std_logic_vector(7 downto 0);
    variable sampled_high : boolean;
  begin
    if nres = '0' then
      state <= idle;
      pointer <= 0; index <= 0; total <= 0;
      count_reg <= x"01"; own_reg <= x"E0";
      low_reg <= x"9D"; high_reg <= x"86";
      timeout_reg <= x"FF"; mode_reg <= x"00";
      control <= x"00"; status <= x"F8"; data_reg <= x"00";
      indirect <= "000"; soft_first <= '0'; soft_reset <= '0';
      bus_meta <= '0'; bus_sync <= '0'; bus_seen <= '0';
      scl_meta <= '1'; scl_in <= '1'; sda_meta <= '1'; sda_in <= '1';
      scl_prev <= '1'; sda_prev <= '1'; bus_busy <= '0';
      scl_low <= '0'; sda_low <= '0'; master_active <= '0';
      timer <= 0; startup <= 0; timeout_counter <= 0;
      idle_counter <= 0; free_timer <= 0; recovery_count <= 0; recovering <= '0';
      bit_index <= 0; shift <= x"00";
      address_byte <= '0'; receiving <= '0'; read_direction <= '0'; ack_sent <= '0';
      sampled_sda <= '1';
      resume_status <= x"F8";
    elsif rising_edge(clk) then
      bus_meta <= bus_toggle;
      bus_sync <= bus_meta;
      if soft_reset = '1' then
        bus_seen <= bus_sync;
        state <= idle;
        pointer <= 0; index <= 0; total <= 0;
        count_reg <= x"01"; own_reg <= x"E0";
        low_reg <= x"9D"; high_reg <= x"86";
        timeout_reg <= x"FF"; mode_reg <= x"00";
        control <= x"00"; status <= x"F8"; data_reg <= x"00";
        indirect <= "000"; soft_first <= '0'; soft_reset <= '0';
        scl_low <= '0'; sda_low <= '0'; master_active <= '0';
        timer <= 0; startup <= 0; timeout_counter <= 0;
        idle_counter <= 0; free_timer <= 0; recovery_count <= 0; recovering <= '0';
        bus_busy <= '0'; resume_status <= x"F8";
      else
        bus_write := bus_sync /= bus_seen and cap_rwb = '0';
        bus_read := bus_sync /= bus_seen and cap_rwb = '1';
        if bus_sync /= bus_seen then bus_seen <= bus_sync; end if;

        -- Synchronize the open-drain bus and observe START/STOP conditions
        -- from other masters; enforce the selected bus-free interval.
        scl_meta <= scl_i; scl_in <= scl_meta;
        sda_meta <= sda_i; sda_in <= sda_meta;
        scl_prev <= scl_in; sda_prev <= sda_in;
        if free_timer > 0 then free_timer <= free_timer - 1; end if;
        if is_high(scl_in) and is_high(scl_prev) then
          if is_high(sda_prev) and not is_high(sda_in) then bus_busy <= '1'; end if;
          if not is_high(sda_prev) and is_high(sda_in) then
            bus_busy <= '0'; free_timer <= bus_free_ticks(mode_reg(1 downto 0));
          end if;
        end if;

        if startup > 0 then startup <= startup - 1; end if;

        -- CPU register writes, buffered pointer advancement, and the A5/5A
        -- software reset sequence (sections 7.3 and 8.6).
        if bus_read and cap_addr = "01" and control(0) = '1' then
          if pointer < 67 then pointer <= pointer + 1; end if;
        end if;
        if bus_write then
          if not (cap_addr = "10" and indirect = "101") then soft_first <= '0'; end if;
          case cap_addr is
            when "00" => indirect <= cap_data(2 downto 0);
            when "01" =>
              if control(0) = '1' then
                if pointer < 67 then pointer <= pointer + 1; end if;
              else
                data_reg <= cap_data;
              end if;
            when "10" =>
              case indirect is
                when "000" => count_reg <= cap_data; pointer <= 0;
                when "001" => own_reg <= cap_data;
                when "010" =>
                  if to_integer(unsigned(cap_data)) < min_count(mode_reg(1 downto 0), true) then
                    low_reg <= std_logic_vector(to_unsigned(min_count(mode_reg(1 downto 0), true), 8));
                  else low_reg <= cap_data; end if;
                when "011" =>
                  if to_integer(unsigned(cap_data)) < min_count(mode_reg(1 downto 0), false) then
                    high_reg <= std_logic_vector(to_unsigned(min_count(mode_reg(1 downto 0), false), 8));
                  else high_reg <= cap_data; end if;
                when "100" => timeout_reg <= cap_data;
                when "101" =>
                  if soft_first = '1' and cap_data = x"5A" then soft_reset <= '1'; end if;
                  if cap_data = x"A5" then soft_first <= '1'; else soft_first <= '0'; end if;
                when "110" => mode_reg <= "000000" & cap_data(1 downto 0);
                when others => null;
              end case;
            when others =>
              control <= cap_data(7 downto 4) & "000" & cap_data(0);
              if control(6) = '0' and cap_data(6) = '1' then startup <= 10138; end if;
          end case;
        end if;

        -- ENSIO disables the serial engine and releases both I2C lines.
        if control(6) = '0' then
          if state /= fault then state <= idle; end if;
          scl_low <= '0'; sda_low <= '0';
          master_active <= '0'; timeout_counter <= 0; idle_counter <= 0;
        end if;

        if control(6) = '1' and startup = 0 then
          -- Master transfer state machine (datasheet sections 8.3 and 8.4).
          case state is
            -- START, repeated START, and SI interrupt at the byte boundary.
            when idle =>
              scl_low <= '0'; sda_low <= '0';
              if control(5) = '1' and control(3) = '0' and
                 bus_busy = '0' and free_timer = 0 and
                 is_high(scl_in) and is_high(sda_in) then
                state <= start_high;
                timer <= high_ticks;
              end if;
            when start_low =>
              scl_low <= '1'; sda_low <= '0';
              if timer = 0 then scl_low <= '0'; state <= start_wait;
              else timer <= timer - 1; end if;
            when start_wait =>
              if is_high(scl_in) then
                if is_high(sda_in) then
                  timer <= high_ticks;
                  state <= start_high;
                else
                  recovery_count <= 0; recovering <= '1'; scl_low <= '1';
                  timer <= low_ticks;
                  state <= recover_low;
                end if;
              end if;
            when start_high =>
              if not is_high(scl_in) then state <= start_wait;
              elsif not is_high(sda_in) and is_high(sda_prev) then
                sda_low <= '1'; timer <= high_ticks;
                state <= start_hold;
              elsif timer = 0 then
                sda_low <= '1'; timer <= high_ticks;
                state <= start_hold;
              else timer <= timer - 1; end if;
            when start_hold =>
              if timer = 0 then
                scl_low <= '1'; state <= held; control(3) <= '1';
                if master_active = '1' then status <= x"10"; else status <= x"08"; end if;
                master_active <= '1';
              else timer <= timer - 1; end if;
            -- SI holds SCL low until a control write selects STOP, START,
            -- or a byte/buffer transfer. FC reports an invalid buffer count.
            when held =>
              scl_low <= '1';
              if bus_write and cap_addr = "11" and cap_data(6) = '1' then
                if cap_data(4) = '1' then
                  sda_low <= '1'; timer <= low_ticks;
                  state <= stop_low;
                elsif cap_data(5) = '1' then
                  sda_low <= '0'; timer <= low_ticks;
                  state <= start_low;
                elsif status = x"38" or status = x"78" then
                  state <= idle; scl_low <= '0'; sda_low <= '0';
                else
                  active_status := status;
                  if status = x"FC" then active_status := resume_status; end if;
                  next_count := to_integer(unsigned(count_reg(6 downto 0)));
                  if cap_data(0) = '1' and (next_count = 0 or next_count > 68) then
                    status <= x"FC"; resume_status <= active_status; control(3) <= '1';
                  else
                    index <= 0;
                    if cap_data(0) = '1' then total <= next_count; else total <= 1; end if;
                    if active_status = x"08" or active_status = x"10" then
                      address_byte <= '1'; receiving <= '0';
                      if cap_data(0) = '0' then
                        shift <= data_reg; read_direction <= data_reg(0);
                      end if;
                    elsif read_direction = '1' and (active_status = x"40" or active_status = x"50") then
                      address_byte <= '0'; receiving <= '1'; shift <= x"00";
                    else
                      address_byte <= '0'; receiving <= '0';
                      if cap_data(0) = '0' then shift <= data_reg; end if;
                    end if;
                    bit_index <= 7; sda_low <= '0';
                    timer <= low_ticks;
                    if cap_data(0) = '1' and not
                       (read_direction = '1' and (active_status = x"40" or active_status = x"50")) then
                      state <= buffer_fetch;
                    else state <= bit_low; end if;
                  end if;
                end if;
              end if;
            when buffer_fetch =>
              state <= buffer_load;
            when buffer_load =>
              shift <= buffer_read_data;
              if address_byte = '1' then read_direction <= buffer_read_data(0); end if;
              state <= bit_low;
            -- Shift data while honoring clock stretching and multi-master
            -- clock synchronization; detect arbitration loss on sent ones.
            when bit_low =>
              if receiving = '1' or shift(bit_index) = '1' then sda_low <= '0';
              else sda_low <= '1'; end if;
              if timer = 0 then scl_low <= '0'; state <= bit_wait;
              else timer <= timer - 1; end if;
            when bit_wait =>
              if is_high(scl_in) then
                sampled_sda <= sda_in;
                timer <= bit_high_ticks;
                state <= bit_high;
              end if;
            when bit_high =>
              if is_high(scl_in) then sampled_sda <= sda_in; end if;
              if not is_high(scl_in) or timer = 0 then
                if is_high(scl_in) then sampled_high := is_high(sda_in);
                else sampled_high := is_high(sampled_sda); end if;
                if receiving = '0' and shift(bit_index) = '1' and not sampled_high then
                  scl_low <= '0'; sda_low <= '0'; master_active <= '0';
                  status <= x"38"; control(3) <= '1'; state <= idle;
                  if control(0) = '1' then count_reg(6 downto 0) <= std_logic_vector(to_unsigned(index, 7)); end if;
                else
                  if receiving = '1' then
                    if sampled_high then shift(bit_index) <= '1';
                    else shift(bit_index) <= '0'; end if;
                  end if;
                  scl_low <= '1'; timer <= low_ticks;
                  if bit_index = 0 then state <= ack_low;
                  else bit_index <= bit_index - 1; state <= bit_low; end if;
                end if;
              else timer <= timer - 1; end if;
            -- ACK/NACK, status codes, and buffered byte/count progression.
            when ack_low =>
              if receiving = '1' then
                if (control(0) = '0' and control(7) = '1') or
                   (control(0) = '1' and (index + 1 < total or count_reg(7) = '0')) then
                  sda_low <= '1'; ack_sent <= '1';
                else sda_low <= '0'; ack_sent <= '0'; end if;
              else sda_low <= '0'; end if;
              if timer = 0 then scl_low <= '0'; state <= ack_wait;
              else timer <= timer - 1; end if;
            when ack_wait =>
              if is_high(scl_in) then
                sampled_sda <= sda_in;
                timer <= bit_high_ticks; state <= ack_high;
              end if;
            when ack_high =>
              if is_high(scl_in) then sampled_sda <= sda_in; end if;
              if not is_high(scl_in) or timer = 0 then
                if is_high(scl_in) then sampled_high := is_high(sda_in);
                else sampled_high := is_high(sampled_sda); end if;
                scl_low <= '1'; sda_low <= '0';
                timer <= low_ticks;
                if receiving = '1' and ack_sent = '0' and not sampled_high then
                  scl_low <= '0'; master_active <= '0';
                  status <= x"38"; control(3) <= '1'; state <= idle;
                elsif receiving = '1' then
                  data_reg <= shift;
                  if control(0) = '1' then
                    count_reg(6 downto 0) <= std_logic_vector(to_unsigned(index + 1, 7));
                  end if;
                  if control(0) = '1' and index + 1 < total then
                    index <= index + 1; shift <= x"00"; bit_index <= 7; state <= bit_low;
                  else
                    pointer <= 0; state <= held; control(3) <= '1';
                    if ack_sent = '1' then status <= x"50"; else status <= x"58"; end if;
                  end if;
                else
                  if control(0) = '1' then
                    count_reg(6 downto 0) <= std_logic_vector(to_unsigned(index + 1, 7));
                  end if;
                  if address_byte = '1' and read_direction = '1' and not sampled_high then
                    if control(0) = '1' then
                      receiving <= '1'; address_byte <= '0'; index <= 0;
                      shift <= x"00"; bit_index <= 7; state <= bit_low;
                    else status <= x"40"; control(3) <= '1'; state <= held; end if;
                  elsif sampled_high then
                    if address_byte = '1' then
                      if read_direction = '1' then status <= x"48"; else status <= x"20"; end if;
                    else status <= x"30"; end if;
                    pointer <= 0; control(3) <= '1'; state <= held;
                  elsif control(0) = '1' and index + 1 < total then
                    index <= index + 1; shift <= buffer_read_data;
                    address_byte <= '0'; bit_index <= 7; state <= bit_low;
                  else
                    if address_byte = '1' then status <= x"18"; else status <= x"28"; end if;
                    pointer <= 0; control(3) <= '1'; state <= held;
                  end if;
                end if;
              else timer <= timer - 1; end if;
            -- STOP and the nine-clock SDA obstruction recovery sequence.
            -- STOP clears STO and returns to F8. Recovery emits nine clocks
            -- before STOP and reports 70 if SDA remains stuck. SDA gets up to
            -- release_ticks to rise after the STOP of a recovery.
            when stop_low =>
              if timer = 0 then scl_low <= '0'; state <= stop_wait;
              else timer <= timer - 1; end if;
            when stop_wait =>
              if is_high(scl_in) then
                timer <= high_ticks; state <= stop_high;
              end if;
            when stop_high =>
              if not is_high(scl_in) then state <= stop_wait;
              elsif timer = 0 then
                sda_low <= '0'; state <= stop_release;
                if recovering = '1' then timer <= release_ticks; else timer <= 4; end if;
              else timer <= timer - 1; end if;
            when stop_release =>
              if timer > 0 and (recovering = '0' or not is_high(sda_in)) then
                timer <= timer - 1;
              elsif is_high(sda_in) then
                master_active <= '0'; control(4) <= '0'; status <= x"F8"; state <= idle;
                bus_busy <= '0'; recovering <= '0';
              elsif recovering = '1' then
                status <= x"70"; control(3) <= '1'; state <= fault;
                scl_low <= '0'; sda_low <= '0'; master_active <= '0'; recovering <= '0';
              end if;
            when recover_low =>
              scl_low <= '1'; sda_low <= '0';
              if timer = 0 then scl_low <= '0'; state <= recover_wait;
              else timer <= timer - 1; end if;
            when recover_wait =>
              if is_high(scl_in) then
                timer <= high_ticks;
                state <= recover_high;
              end if;
            when recover_high =>
              if not is_high(scl_in) then state <= recover_wait;
              elsif timer = 0 then
                scl_low <= '1'; timer <= low_ticks;
                if recovery_count = 8 then
                  sda_low <= '1'; state <= stop_low;
                else recovery_count <= recovery_count + 1; state <= recover_low; end if;
              else timer <= timer - 1; end if;
            when fault => null;
          end case;
        end if;

        -- SCL-low timeout, forced bus access, and illegal START/STOP
        -- detection (datasheet sections 8.8 and 8.9).
        if control(6) = '1' and startup = 0 and state /= fault and
           timeout_reg(7) = '1' and (master_active = '1' or control(5) = '1') and
           not is_high(scl_in) then
          if timeout_counter >= timeout_limit then
            state <= fault; scl_low <= '0'; sda_low <= '0'; master_active <= '0';
            status <= x"78"; control(3) <= '1'; timeout_counter <= 0;
          else timeout_counter <= timeout_counter + 1; end if;
        else timeout_counter <= 0; end if;

        if control(6) = '1' and startup = 0 and state = idle and
           control(5) = '1' and control(3) = '0' and timeout_reg(7) = '1' and
           scl_prev = scl_in and sda_prev = sda_in then
          if idle_counter >= timeout_limit then
            idle_counter <= 0;
            if is_high(scl_in) and is_high(sda_in) then
              bus_busy <= '0';
            elsif is_high(scl_in) then
              recovery_count <= 0; recovering <= '1'; scl_low <= '1';
              timer <= low_ticks; state <= recover_low;
            end if;
          else idle_counter <= idle_counter + 1; end if;
        else idle_counter <= 0; end if;

        if master_active = '1' and
           (state = bit_high or state = ack_high) and
           is_high(scl_in) and is_high(scl_prev) and
           is_high(sda_prev) /= is_high(sda_in) then
          state <= fault; scl_low <= '0'; sda_low <= '0'; master_active <= '0';
          status <= x"00"; control(3) <= '1';
        end if;
      end if;
    end if;
  end process;
end architecture;

-- PCA9665 master with open-drain SCL and SDA pins.
library ieee;
use ieee.std_logic_1164.all;

entity pca9665_master is
  port (
    clk      : in std_logic;
    phi2     : in std_logic;
    nres     : in std_logic;
    sel      : in std_logic;
    rwb      : in std_logic;
    addr     : in std_logic_vector(1 downto 0);
    data_in  : in std_logic_vector(7 downto 0);
    data_out : out std_logic_vector(7 downto 0);
    irq      : out std_logic;
    scl      : inout std_logic;
    sda      : inout std_logic
  );
end entity;

architecture rtl of pca9665_master is
  signal scl_pull, sda_pull : std_logic;
begin
  core: entity work.pca9665_core
    port map (
      clk => clk, phi2 => phi2, nres => nres,
      sel => sel, rwb => rwb, addr => addr,
      data_in => data_in, data_out => data_out, irq => irq,
      scl_i => scl, sda_i => sda,
      scl_pull => scl_pull, sda_pull => sda_pull, swrst => open
    );

  scl <= '0' when scl_pull = '1' else 'Z';
  sda <= '0' when sda_pull = '1' else 'Z';
end architecture;
