----------------------------------------------------------------------------------
-- ieeedir - IEEE488 direction control for the 75160/75161
--
-- The PET does not know about TE, so the direction is derived from what it does on the bus:
--  * TE is '1' only while we really are the source of data: under ATN, or after LISTEN.
--    Reset and idle now mean "receive", so an idle PET never drives DIO/DAV/EOI.
--  * On ATN, TE only goes to '1' after the talking device released DAV and DIO.
--    "busy" is '1' in the meantime; the Shell shows this to the PET as NRFD=NDAC=low.
--  * Commands are decoded from what the PET writes (internal registers), not from the pins.
--  * All command bytes under one ATN are evaluated, not only the first one.
--  * is_out is a register, so TE is free of decoding glitches.
----------------------------------------------------------------------------------
library IEEE;
use IEEE.STD_LOGIC_1164.ALL;

entity ieeedir is
    Port (
        phi2    : in  STD_LOGIC;
        nres    : in  STD_LOGIC;
        -- PET side, from the PIA/VIA output registers
        cmd     : in  STD_LOGIC_VECTOR (7 downto 0);  -- command byte, true logic (= not dio_out)
        atn_out : in  STD_LOGIC;
        dav_out : in  STD_LOGIC;
        -- bus side, from the pins (valid while is_out = '0')
        dio_in  : in  STD_LOGIC_VECTOR (7 downto 0);  -- pin level, '1' = released
        dav_in  : in  STD_LOGIC;
        is_out  : out STD_LOGIC;   -- TE
        drive   : out STD_LOGIC;   -- FPGA may drive the terminal side (is_out, delayed)
        busy    : out STD_LOGIC    -- ATN given, but the bus is not free yet
    );
end ieeedir;

architecture Behavioral of ieeedir is
    type t_state is (S_IDLE, S_RELEASE, S_ATN, S_ATN_WAIT, S_TALK, S_LISTEN);
    signal state, target : t_state;
    signal te_r, drive_r, bus_free : std_logic;
begin

    -- sample the asynchronous bus half a cycle before it is used
    sample_p: process(phi2, nres)
    begin
        if (nres = '0') then
            bus_free <= '0';
            drive_r  <= '0';
        elsif (falling_edge(phi2)) then
            if (to_X01(dio_in) = "11111111" and to_X01(dav_in) = '1') then
                bus_free <= '1';
            else
                bus_free <= '0';
            end if;
            -- the 75160/75161 receivers need up to 30ns to get off the terminal side
            drive_r <= te_r;
        end if;
    end process;

    state_p: process(phi2, nres)
        variable nxt : t_state;
    begin
        if (nres = '0') then
            state  <= S_IDLE;
            target <= S_IDLE;
            te_r   <= '0';
        elsif (rising_edge(phi2)) then
            nxt := state;

            case state is
            when S_IDLE | S_TALK | S_RELEASE =>
                -- we are receiving; a device may still be driving the bus
                if (atn_out = '1') then
                    if (state = S_RELEASE) then
                        nxt := target;
                    end if;
                elsif (bus_free = '1') then
                    nxt := S_ATN;
                else
                    nxt := S_RELEASE;
                end if;
            when S_LISTEN =>
                -- we are driving already
                if (atn_out = '0') then
                    nxt := S_ATN;
                end if;
            when S_ATN =>
                if (atn_out = '1') then
                    nxt := target;
                elsif (dav_out = '0') then
                    if (cmd = x"3F") then                 -- UNLISTEN
                        if (target = S_LISTEN) then
                            target <= S_IDLE;
                        end if;
                    elsif (cmd = x"5F") then              -- UNTALK
                        if (target = S_TALK) then
                            target <= S_IDLE;
                        end if;
                    elsif (cmd(7 downto 5) = "001") then  -- LISTEN
                        target <= S_LISTEN;
                    elsif (cmd(7 downto 5) = "010") then  -- TALK
                        target <= S_TALK;
                    end if;
                    nxt := S_ATN_WAIT;
                end if;
            when S_ATN_WAIT =>
                if (atn_out = '1') then
                    nxt := target;
                elsif (dav_out = '1') then
                    nxt := S_ATN;                         -- ready for the next command byte
                end if;
            end case;

            state <= nxt;
            case nxt is
            when S_ATN | S_ATN_WAIT | S_LISTEN => te_r <= '1';
            when others                        => te_r <= '0';
            end case;
        end if;
    end process;

    is_out <= te_r;
    drive  <= te_r and drive_r;
    busy   <= '1' when state = S_RELEASE else '0';

end Behavioral;
