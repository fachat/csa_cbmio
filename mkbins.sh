#!/bin/bash


. /opt/Xilinx/14.7/ISE_DS/settings64.sh

# usage: mkbin <work folder> <binary>
mkbin() {
	if test $1/*.bit -nt $2 ; then 
		echo "make $2"
		promgen -spi -p bin -w -u 0 $1/*.bit -o $2
	fi;
}

# 1.2 boards
mkbin petio/work12 petio12.bin
# 1.1 boards
mkbin petio/work11 petio11.bin
# 1.0 boards
mkbin petio/work10 petio10.bin

