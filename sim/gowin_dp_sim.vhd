-- Behavioural simulation models of the Gowin DPB IP cores used through
-- rtl/pce/dpram_ip*.vhd (READ_MODE bypass, WRITE_MODE normal: a written
-- port keeps its previous output). Both ports are assumed on one clock.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity Gowin_DP is
	port (
		douta, doutb : out std_logic_vector(15 downto 0);
		clka, ocea, cea, reseta, wrea : in std_logic;
		clkb, oceb, ceb, resetb, wreb : in std_logic;
		ada  : in std_logic_vector(7 downto 0);
		dina : in std_logic_vector(15 downto 0);
		adb  : in std_logic_vector(7 downto 0);
		dinb : in std_logic_vector(15 downto 0)
	);
end entity;

architecture sim of Gowin_DP is
	type mem_t is array (0 to 255) of std_logic_vector(15 downto 0);
begin
	process (clka)
		variable mem : mem_t := (others => (others => '0'));
	begin
		if rising_edge(clka) then
			if cea = '1' then
				if wrea = '1' then mem(to_integer(unsigned(ada))) := dina;
				else douta <= mem(to_integer(unsigned(ada))); end if;
			end if;
			if ceb = '1' then
				if wreb = '1' then mem(to_integer(unsigned(adb))) := dinb;
				else doutb <= mem(to_integer(unsigned(adb))); end if;
			end if;
		end if;
	end process;
end architecture;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity Gowin_DP_line is
	port (
		douta, doutb : out std_logic_vector(9 downto 0);
		clka, ocea, cea, reseta, wrea : in std_logic;
		clkb, oceb, ceb, resetb, wreb : in std_logic;
		ada  : in std_logic_vector(8 downto 0);
		dina : in std_logic_vector(9 downto 0);
		adb  : in std_logic_vector(8 downto 0);
		dinb : in std_logic_vector(9 downto 0)
	);
end entity;

architecture sim of Gowin_DP_line is
	type mem_t is array (0 to 511) of std_logic_vector(9 downto 0);
begin
	process (clka)
		variable mem : mem_t := (others => (others => '0'));
	begin
		if rising_edge(clka) then
			if cea = '1' then
				if wrea = '1' then mem(to_integer(unsigned(ada))) := dina;
				else douta <= mem(to_integer(unsigned(ada))); end if;
			end if;
			if ceb = '1' then
				if wreb = '1' then mem(to_integer(unsigned(adb))) := dinb;
				else doutb <= mem(to_integer(unsigned(adb))); end if;
			end if;
		end if;
	end process;
end architecture;
