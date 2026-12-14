----------------------------------------------------------------------------------
-- Company: 
-- Engineer: 
-- 
-- Create Date:    22:47:22 03/23/2026 
-- Design Name: 
-- Module Name:    ieeedir - Behavioral 
-- Project Name: 
-- Target Devices: 
-- Tool versions: 
-- Description: 
--
-- Dependencies: 
--
-- Revision: 
-- Revision 0.01 - File Created
-- Additional Comments: 
--
----------------------------------------------------------------------------------
library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.STD_LOGIC_unsigned.ALL;
use ieee.numeric_std.all;

-- This module uses the external 8 bit par-2-ser chip to read the
-- keyboard input and deserialize the data back into into the 8bit value
entity key_deser is
    Port ( 
           phi2 : in  STD_LOGIC;
           shift_clk : in  STD_LOGIC;
           kin_q7 : in  STD_LOGIC;
           kin_latch : out  STD_LOGIC;
           kin_clk : out  STD_LOGIC;
			  kin : out STD_LOGIC_VECTOR(7 downto 0)
	 );
end key_deser;

architecture Behavioral of key_deser is

	signal phi2_d1: std_logic;
	signal phi2_d2: std_logic;
	signal phi2_start: std_logic;
	
	signal ser_active: std_logic;
	signal ser_in: std_logic_vector(7 downto 0);
	signal ser_cnt: std_logic_vector(3 downto 0);
	
begin

	p_active: process(phi2, shift_clk)
	begin
		if (rising_edge(shift_clk)) then
			phi2_d1 <= phi2;
			phi2_d2 <= phi2_d1;
		end if;
	end process;
	
	phi2_start <= phi2_d1 and not phi2_d2;
	
	-- the process runs through several states:
	-- a) inactive, latch follows input to hardware SR (during phi2 high)
	-- b) shift in 8 bits
	-- c) SR idle, present new output
	p: process(phi2, shift_clk)
	begin
		if (falling_edge(shift_clk)) then
			if (phi2_start = '1') then
				kin_latch <= '0';	-- load during phi2 high
				kin_clk <= '1';
				ser_cnt <= (others => '0');
				ser_in <= (others => '1');
				ser_active <= '1';
			else
				if (ser_active = '1') then
					kin_latch <= '1';	-- shift mode
					
					kin_clk <= ser_cnt(0);
					
					if (ser_cnt(0) = '0') then
						ser_in <= ser_in(6 downto 0) & kin_q7;
					end if;
					
					if (ser_cnt /= "1111") then
						ser_cnt <= ser_cnt + 1;
					else
						kin <= ser_in;
						ser_active <= '0';
					end if;
				end if;
			end if;
		end if;
	end process;

	--kin <= (others => '1');
		
end Behavioral;

