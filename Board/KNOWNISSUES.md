
# Errata

## All 1.0 and 1.1 revisions

Fixed in 1.2A

- R3 pulls PE of the 75160 (U4 pin 11) high, but it must be low. Remove R3 and connect PE to GND via 680 Ohm
- TE (pin 1 of U4 and U5) needs a 680 Ohm pull-down to GND, so the drivers do not send while the FPGA is not configured
- RN3 should be populated, RN2 is optional. The "do not populate" note in the schematics is outdated
- see "IEEE488 driver failures" in the [README](../README.md)

## Rev 1.1A

- bus interface uses 74LVC245, which are not(!) noise tolerant as their LS/HCT/... siblings. Do NOT use 74HCS245 for U2 and U11 instead, those are not 5V tolerant when run at 3.3V. Fixed in 1.2A with 74LVC8T245
- /OE (pin 19) of the serial IEC input buffer U11 is not connected, so serial IEC inputs may read random values. Connect U11 pin 19 to GND. Fixed in 1.2A

## Rev 1.0B

- bus interface uses 74LVC245, which are not(!) noise tolerant as their LS/HCT/... siblings. Do NOT use 74HCS245 for U2 and U11 instead, those are not 5V tolerant when run at 3.3V. Fixed in 1.2A with 74LVC8T245
- /OE (pin 19) of the serial IEC input buffer U11 is not connected, so serial IEC inputs may read random values. Connect U11 pin 19 to GND. Fixed in 1.2A
- clock input for the RS232 is missing. Generation from the internal FPGA clockwork may or may not work.

## Rev 1.0A

- bus interface uses 74LVC245, which are not(!) noise tolerant as their LS/HCT/... siblings. Do NOT use 74HCS245 for U2 and U11 instead, those are not 5V tolerant when run at 3.3V. Fixed in 1.2A with 74LVC8T245
- /OE (pin 19) of the serial IEC input buffer U11 is not connected, so serial IEC inputs may read random values. Connect U11 pin 19 to GND. Fixed in 1.2A
- clock input for the RS232 is missing. Generation from the internal FPGA clockwork may or may not work.
- Phi2 is not on a global clock input for the FPGA


