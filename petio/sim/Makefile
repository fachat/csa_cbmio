GHDL ?= ghdl
GHDLFLAGS := --std=08 -fsynopsys
SCRIPT ?=
ROM ?= rom.bin
VIEWER ?= gtkwave

all: via pia uart

pca9665:
	$(GHDL) -a $(GHDLFLAGS) ../pca9665_master.vhd tb_pca9665_master.vhd
	$(GHDL) -e $(GHDLFLAGS) tb_pca9665_master
	$(GHDL) -r $(GHDLFLAGS) tb_pca9665_master

shell_i2c:
	$(GHDL) -a $(GHDLFLAGS) ../select.vhd ../pia6520.vhd \
		../via6522_tmr_a.vhd ../via6522_tmr_b.vhd ../via6522_ser.vhd \
		../via6522.vhd ../ieeedir.vhd ../key_deser.vhd ../pca9665_master.vhd ../uart16550.vhd \
		../Shell.vhd tb_shell_i2c.vhd
	$(GHDL) -e $(GHDLFLAGS) tb_shell_i2c
	$(GHDL) -r $(GHDLFLAGS) tb_shell_i2c --ieee-asserts=disable

via:
	$(GHDL) -a $(GHDLFLAGS) ../via6522_tmr_a.vhd ../via6522_tmr_b.vhd ../via6522_ser.vhd ../via6522.vhd reg_script_pkg.vhd tb_via6522.vhd
	$(GHDL) -e $(GHDLFLAGS) tb_via6522
	$(GHDL) -r $(GHDLFLAGS) tb_via6522 -gscript_file=$(if $(SCRIPT),$(SCRIPT),scripts/via_script.txt) --vcd=via.vcd
	$(VIEWER) via.vcd via.gtkw

pia:
	$(GHDL) -a $(GHDLFLAGS) ../pia6520.vhd reg_script_pkg.vhd tb_pia6520.vhd
	$(GHDL) -e $(GHDLFLAGS) tb_pia6520
	$(GHDL) -r $(GHDLFLAGS) tb_pia6520 -gscript_file=$(if $(SCRIPT),$(SCRIPT),scripts/pia_script.txt) --vcd=pia.vcd

uart:
	$(GHDL) -a $(GHDLFLAGS) ../select.vhd ../pia6520.vhd \
		../via6522_tmr_a.vhd ../via6522_tmr_b.vhd ../via6522_ser.vhd \
		../via6522.vhd ../ieeedir.vhd ../key_deser.vhd ../pca9665_master.vhd \
		../uart16550.vhd ../Shell.vhd tb_shell_uart.vhd
	$(GHDL) -e $(GHDLFLAGS) tb_shell_uart
	$(GHDL) -r $(GHDLFLAGS) tb_shell_uart --ieee-asserts=disable

clean:
	rm -f work-obj08.cf

shell_cpu:
	$(GHDL) -a $(GHDLFLAGS) \
		../select.vhd \
		../pia6520.vhd \
		../via6522_tmr_a.vhd \
		../via6522_tmr_b.vhd \
		../via6522_ser.vhd \
		../via6522.vhd \
		../ieeedir.vhd \
		../key_deser.vhd \
		../pca9665_master.vhd \
		../uart16550.vhd \
		../Shell.vhd \
		cpu6502.vhd \
		tb_shell_cpu.vhd
	$(GHDL) -e $(GHDLFLAGS) tb_shell_cpu
	$(GHDL) -r $(GHDLFLAGS) tb_shell_cpu \
		-grom_file=$(ROM) \
		--vcd=shell_cpu.vcd
	$(VIEWER) shell_cpu.vcd romtb.gtkw
