
# CBM-IO

Note: this is a part of a larger set of repositories, with [upet_family](https://github.com/fachat/upet_family) as the main repository.

This is the IO board for a re-incarnation of the Commodore PET and B-Series to be used together with the Ultra-CPU board.

It is build on a Eurocard board and has only parts that can still be obtained new in 2025. In fact it uses an FPGA to emulate all the I/O chips of the PET or the B-Series.
It uses the [CS/A bus interface](http://www.6502.org/users/andre/csa/index.html) to connect with the CPU board.

The board at this time can only be programmed as I/O board for the PET, where it includes the original PET I/O (except the 2nd Tape), 
plus the extensions added in the [Ulti-PET](https://github.com/fachat/cbm_ultipet), namely the UART RS232 interfaces and the 2nd
VIA with the IEC bus interface. The VHDL code for this is found in the petio/ folder.

In the future there will be a second option to program the FPGA on the board for the I/O of the B-series.

Note: this is a work in progress!

![The board](images/newboard.jpg)

## WARNING

There are known issues in the 1.0x and 1.1x boards - see below!

## Features

### UARTs

Two 16550-compatible UARTs are mapped at `$E818–$E81F` (left) and
`$E828–$E82F` (right). Their CPU register interface uses `phi2`; the
18.432 MHz `ser_clk` must run for serial transfers and FIFO reset
synchronization. Both UART interrupts feed the shared `irq` output.

| Offset | Read | Write |
|---|---|---|
| 0 | Receive buffer (RBR) | Transmit holding register (THR) |
| 1 | Interrupt enable (IER) | Interrupt enable |
| 2 | Interrupt identification (IIR) | FIFO control (FCR) |
| 3 | Line control (LCR) | Line control |
| 4 | Modem control (MCR) | Modem control |
| 5 | Line status (LSR) | — |
| 6 | Modem status (MSR) | — |
| 7 | Scratch register | Scratch register |

With LCR bit 7 (DLAB) set, offsets 0 and 1 instead access the low and high
baud divisor bytes. The UART internally divides `ser_clk` by 10, so the baud
rate is `1,843,200 / (16 * divisor)`; a zero
divisor stops the baud generator. The UART supports 5–8 data bits, parity,
break, 1/1.5/2 stop bits, internal loopback, and 16-byte transmit and receive
FIFOs. FIFO receive trigger levels are 1, 4, 8 and 14 bytes. FCR DMA mode
has no external DMA interface. Modem inputs and RTS/DTR outputs are active
low; the right port's unconnected RI and DCD inputs are inactive.

For example, the standard divisors 1 and 12 select 115,200 and 9,600 baud
respectively.

The TX and RX FIFOs use inferred dual-clock synchronous memories, with RX
prefetched on rising `phi2` for a read completed on the falling edge. RX error
summary bits use a separate synchronized bitmap. The write pointer is delayed
one extra `phi2` cycle before received data is reported as available so that
the summary can cross clock domains. Block-RAM versus distributed-RAM mapping
depends on the synthesis tool and its settings; no vendor primitives are used.

### IEEE488

The PET does not know about the 75160/75161 bus drivers, so `ieeedir.vhd` derives the direction (TE) from the
TALK, LISTEN, UNTALK and UNLISTEN commands the PET sends:

* The board only sends while ATN is active, or after a LISTEN. When idle, during reset, and after a TALK it receives.
* When the PET sets ATN while a device is still sending, TE is only switched after the device has released
DAV and the data lines. Until then the PET sees NRFD and NDAC low, i.e. a device that is not ready yet.
* After a reset, IFC is held low for 1024 `phi2` cycles, i.e. about 1ms at 1MHz (`IFC_CYCLES` in `Shell.vhd`).
This also resets the IEEE488 interface of the attached devices.
* REN is always low (active), as on the PET.

The FPGA pulls the IEEE488 signals low only, and uses its internal pull-ups for the high level.

### I²C controller

The PETIO 1.1A gateware maps a PCA9665-style **master** controller at
`$E80C–$E80F`. SCL and SDA are open-drain 3.3 V signals and need external
pull-ups. The controller supports byte and 68-byte buffered master
transmit/receive, clock stretching, arbitration loss, bus timeouts and
software reset. It does not implement slave addressing or slave transfers;
the own-address register is retained for software compatibility.

| Address | Read | Write |
|---|---|---|
| `$E80C` | I2CSTA status | INDPTR indirect-register selector |
| `$E80D` | I2CDAT data/buffer | I2CDAT data/buffer |
| `$E80E` | Selected indirect register | Selected indirect register |
| `$E80F` | I2CCON control | I2CCON control (clears SI) |

The indirect selectors are 0: count, 1: own address, 2: SCL low time,
3: SCL high time, 4: timeout, 5: software reset, and 6: bus mode.
Write `A5`, then `5A`, to the software-reset register to reset the
controller. In buffered mode, write the count before filling the transmit
buffer; writing the count resets the buffer pointer. Received data can be
read sequentially after SI is set. The shared `irq` output is asserted when
ENSIO and SI are both set.

The buffer has synchronous read and write ports suitable for inferred FPGA
block RAM. Its read data is available on the next `ser_clk` edge after the
buffer pointer changes, before the next 6502 bus cycle. The synthesis
ISE project selects block RAM for inferred memories; other synthesis flows
may choose distributed RAM unless configured otherwise.

The controller uses the board's 18.432 MHz `ser_clk` (X1 on the 1.1A
schematic); it needs this clock even when the CPU is idle. SCL timing
registers are converted from the PCA9665's nominal 28.5 MHz oscillator
counts and rounded up. Synchronizer and state-machine delays make the
actual frequency lower than the datasheet formula, especially at the fastest
settings; exact PCA9665 clock rates and Turbo-mode throughput are not
guaranteed. After setting ENSIO, allow approximately 550 µs for startup.

`pca9665_master` has open-drain SCL and SDA pins. For use behind other logic
inside an FPGA, such as an I2C switch, `pca9665_core` in the same file has
separate line inputs and "pull low" outputs.

The implementation was written using the
[NXP PCA9665/PCA9665A data sheet, Rev. 4, 29 September 2011](https://www.nxp.com/docs/en/data-sheet/PCA9665.pdf),
sections 7 and 8, as the register and protocol reference.

## Contributions

### VIA 6522

The VIA6522 is coming from [Rhialto's Mega65 code](https://github.com/Rhialto/MegaPET/blob/rhialto/CORE/PET2001_MiSTer/rtl/via6522.vhd),
which in turn seems to originate from Gideon Zweijtzer.

I had to adapt it to the single Phi2 clock input though.

In the meantime it has been mostly rewritten esp. in the timer and shift register parts, along the lines
of the [VIA chip dissection from the 6502.org forum](https://6502.org/forum/viewtopic.php?f=4&t=7241) and with
the help of [Dag Lem's reDIP VIA gateware](https://github.com/daglem/reDIP-CIA).

After my re-write, the VIA emulation passes

* all the tests in [PET PIA/VIA test suite](https://github.com/fachat/pet_viapia_tests)
* the VIA shift register bug test in [VIA shift register bug tests](https://github.com/fachat/via-sr-bugtest)

In the process of re-creating the VIA I accidently re-implemented the VIA Shift Register bug - and fixed it.
See the details in my [VIA Shift Register Bug analysis](https://extrapages.de/archives/20261212-VIA-SR-Bug.html)

## Known Issues

### IEEE488 driver failures

This applies to the 1.0 and 1.1 boards. The board changes below are already included in board 1.2A.

I had a number of failures of the 75160 IEEE488 bus driver (U4). The most likely cause are bus conflicts:

* R3 pulls the PE input of the 75160 (U4 pin 11) high. PE is active high, even though the schematic symbol names it `/PE`.
With PE high the 75160 actively drives a "1" on the data lines, against the open collector drivers of the disk drives.
* The gateware up to December 2026 set the drivers to "send" when idle and during reset. So a drive that was still sending
worked against the 75160 and 75161.

RN2 and RN3 were suspected earlier, but only add about 0.5mA per line and are most likely not the cause.

To fix this:

* Connect PE (U4 pin 11) to GND via 680 Ohm, and remove R3. Only removing R3 is not enough, as an open input reads as high.
* Add a 680 Ohm pull-down from TE (pin 1 of U4 and U5) to GND. The FPGA has its pull-ups active until it is configured,
which would otherwise set the drivers to "send".
* Use a gateware built after 2026-12-28 (see [IEEE488](#ieee488)).
* Populate RN3. It keeps the 75161 inputs at a defined level during reset, when the level translators are off.
The pull-ups inside the FPGA do not reach the 75161 then. RN2 is optional.

Note that the gateware change has been verified in simulation, but not yet on the real hardware.

### Board 1.2A

* The gateware for the 1.1 boards must NOT be used on the 1.2 boards, nor the other way around: LTX and LCTS of the RS232 are swapped
(LTX is on FPGA pin 39 and LCTS on pin 40 now), so an FPGA output would work against an output of the RS232 driver U15.
Use the ISE project `petio/petio12.xise` (with `Shell.vhd` and `pinout12.ucf`), which gives `petio12.bin` when running `mkbins.sh`
* The board changes against the [IEEE488 driver failures](#ieee488-driver-failures) are included. RN2 and RN3 are in the BOM and can be populated
* The IEEE488 REN line is connected via jumper JP2. It is open by default, so REN is not driven. When closed, the gateware pulls REN low

### Board 1.1A

* Use the ISE project `petio/petio11.xise` (with `Shell.vhd` and `pinout11a.ucf`), which gives `petio11.bin` when running `mkbins.sh`
* The 75160 can be overloaded and damaged by bus conflicts. See [IEEE488 driver failures](#ieee488-driver-failures) for the board changes and the gateware needed
* The BOM has 74LVC245 for the bus drivers U2, U3, and the IEC driver U11. Those are not really bus receivers as they lack the hysteresis on the input.
Do NOT replace U2 and U11 with 74HCS245 as recommended here earlier: they run at 3.3V, and the 74HCS245 inputs are then not 5V tolerant. Board 1.2A uses the 74LVC8T245 level translator instead
* The output enable of the serial IEC input buffer U11 (`/OE`, pin 19) is not connected, so the FPGA may read random values from the serial IEC lines,
even without a device attached. Connect U11 pin 19 to GND (e.g. to pin 10). Among others this could make the extended editor ROMs hang for 10-30 seconds between
"BYTES FREE" and "READY" after power-up, in combination with a bug in the ROMs that is fixed since 2026-12-29. This is fixed in board 1.2A
* When the FPGA boots, it does not do so when an RS232 connector is attached and the connection is active (e.g. serial port opened in minicom on the other end).
This may be due to interferance of the input lines with the boot select lines, potentially the INIT_B line. Some re-ordering of the connections may be in order.
* The I2C SDA and SCL lines are not connected to the keyboard connector
* On the DB9 connector, RI and DCD are swapped

### Board 1.0A/B

* The gateware for the 1.1 boards (ISE project `petio/petio11.xise`) must NOT be used on the 1.0 boards, as the pinout is different.
Use the ISE project `petio/petio10.xise` (with `Shell10.vhd` and `pinout10.ucf`) instead, which gives `petio10.bin` when running
`mkbins.sh` (while `petio11.bin` is for the 1.1 boards). It has no RS232, I2C and joystick switch.
It needs Phi2 on FPGA pin 23 and IRQ on pin 1. So on a 1.0A board these two must be swapped first. Check for continuity from U2 pin 18 (Phi2) to FPGA pin 23.
* The 75160 can be overloaded and damaged by bus conflicts. See [IEEE488 driver failures](#ieee488-driver-failures) for the board changes and the gateware needed
* The BOM has 74LVC245 for the bus drivers U2, U3, and the IEC driver U11. Those are not really bus receivers as they lack the hysteresis on the input.
Do NOT replace U2 and U11 with 74HCS245 as recommended here earlier: they run at 3.3V, and the 74HCS245 inputs are then not 5V tolerant. Board 1.2A uses the 74LVC8T245 level translator instead
* The output enable of the serial IEC input buffer U11 (`/OE`, pin 19) is not connected, so the FPGA may read random values from the serial IEC lines,
even without a device attached. Connect U11 pin 19 to GND (e.g. to pin 10). Among others this could make the extended editor ROMs hang for 10-30 seconds between
"BYTES FREE" and "READY" after power-up, in combination with a bug in the ROMs that is fixed since 2026-12-29. This is fixed in board 1.2A
* Board 1.0A has the Phi2 input not on an FPGA global clock input, which makes it difficult to route inside the FPGA and is thus not supported
This is fixed in 1.0B, by swapping it with an I/O that was at a global clock input
* Both boards have an issue with the VSYNC in pin from the CPU board. The CPU outputs a push signal, but the CBMIO board expects a pull-down signal.
Therefore, the input cannot be used. The gateware contains a fake 50Hz interrupt instead. This is fixed from 1.1 on.
* On the DB9 connector, RI and DCD are swapped

## Thanks

Many thanks go to Frank "androSID" Wolf and Dieter "ttlworks" Müller from the
[6502.org forum](https://forum.6502.org), who dissected the PIA and VIA chips (and many more).
This is an outstanding work and absolutely helpful in understanding how the chips work internally.

The relevant chip dissections are

- [VIA dissection](https://6502.org/forum/viewtopic.php?f=4&t=7241)
- [PIA dissection](https://6502.org/forum/viewtopic.php?f=4&t=7425)

For your interest, the full list of chip dissection is here [here on the forum](https://6502.org/forum/viewtopic.php?t=7427)

