# OpenSTA power for one mapped netlist.
# env: LIB NET TOP SDC [SAIF] [SAIF_SCOPE] [OVERRIDES] [OUT] [PROBE]
#   OVERRIDES: file of "<pin | net:<net>> <transitions per clock cycle> <duty>" lines,
#              applied after the SAIF (used for gated-clock nets).
proc env_or {k d} { if {[info exists ::env($k)]} { return $::env($k) } ; return $d }
read_liberty $::env(LIB)
set_cmd_units -time ns -capacitance fF -voltage V -current mA -resistance kOhm -power mW -distance um
read_verilog $::env(NET)
link_design $::env(TOP)
read_sdc $::env(SDC)
# Pre-CTS clocks are ideal. The port clock gets ideal (zero) slew, but a gated
# clock net is driven by an ICG AND cell with thousands of flop loads and no
# buffer tree, so OpenSTA computes a ~20 ns slew on it and then caps every pin
# activity on it at 1/slew (5e7/s, far below the SAIF value). Give every
# cell-driven clock net the same ideal slew as the port clock, before activities
# are computed.
# CLK_DRIVERS: file with one gated-clock driver pin per line (find_gated_domains.py).
set ck_drvrs {}
if {[env_or CLK_DRIVERS ""] ne ""} {
  set fh [open $::env(CLK_DRIVERS) r]
  while {[gets $fh line] >= 0} { if {[string trim $line] ne ""} { lappend ck_drvrs [get_pins [string trim $line]] } }
  close $fh
  set_assigned_transition -rise -fall 0.0 $ck_drvrs
}
puts "IDEAL_CLOCK_DRIVERS [llength $ck_drvrs]"
set saif [env_or SAIF ""]
if {$saif ne ""} {
  set scope [env_or SAIF_SCOPE ""]
  if {$scope ne ""} { read_saif -scope $scope $saif } else { read_saif $saif }
}
set ov [env_or OVERRIDES ""]
set n_ov 0
if {$ov ne ""} {
  set fh [open $ov r]
  while {[gets $fh line] >= 0} {
    if {[string trim $line] eq "" || [string index $line 0] eq "#"} continue
    lassign $line pin act duty
    if {[string match "net:*" $pin]} {
      # every pin on the net (driver and loads), e.g. a gated clock net
      set p [get_pins -quiet -of_objects [get_nets [string range $pin 4 end]]]
    } else {
      set p [get_pins -quiet $pin]
    }
    if {$p eq ""} { puts "WARNING: override pin not found: $pin"; continue }
    set_power_activity -pins $p -activity $act -duty $duty
    incr n_ov
  }
  close $fh
}
puts "OVERRIDES_APPLIED $n_ov"
set out [env_or OUT ""]
if {$out ne ""} { report_power -digits 6 > $out } else { report_power -digits 6 }
# The clock net driven by the input port has no driver cell, so report_power
# leaves out its switching power; dump its capacitance for compare.py (1/2 C V^2 f).
if {$out ne ""} { report_net -digits 3 clk > $out.clknet }
foreach p [env_or PROBE ""] { puts "PROBE $p [get_property [get_pins $p] activity]" }
# Optional per-domain breakdown: DOMAINS file of "<label> <gated clock net>" lines.
# Writes the power of the flops whose CLK is on that net (plus the ICG cells) to
# <OUT>.<label>.rpt for compare.py.
set dom [env_or DOMAINS ""]
if {$dom ne "" && $out ne ""} {
  set fh [open $dom r]
  while {[gets $fh line] >= 0} {
    if {[string trim $line] eq ""} continue
    lassign $line label netname
    set insts {}
    foreach p [get_pins -of_objects [get_nets $netname]] {
      set inst [get_cells -of_objects $p]
      if {[get_property $p direction] eq "input"} { lappend insts $inst }
    }
    report_power -instances $insts -digits 6 > $out.$label.rpt
    puts "DOMAIN $label [llength $insts] cells"
  }
  close $fh
}