open_project lichuang_fpga/lichuang_fpga.gprj
set_device -name GW2A-18C GW2A-LV18PG256C8/I7

create_ipc -name ddr3 -dir gowin_ip -force \
    -module_name DDR3_Memory_Interface_Top -file_name ddr3_memory_interface

set ddr_ip [get_ips DDR3_Memory_Interface_Top]
set_property -name CLK_Ratio -value "1:4" $ddr_ip
set_property -name Memory_Clock -value 300 $ddr_ip
set_property -name Dq_Width -value "16" $ddr_ip
set_property -name Dram_Width -value "16" $ddr_ip
set_property -name Row_Address -value "14" $ddr_ip
set_property -name Column_Address -value "10" $ddr_ip
set_property -name Bank_Address -value 3 $ddr_ip
set_property -name CAS_Latency -value "6" $ddr_ip
set_property -name CW_Latency -value "5" $ddr_ip
set_property -name Wrire_Recovery -value "6" $ddr_ip
set_property -name Rtt_Nom -value "40" $ddr_ip
set_property -name Rtt_Wr -value "OFF" $ddr_ip

generate_target $ddr_ip
exit
