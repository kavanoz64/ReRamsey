# Run an ISE project from the command line, so that the command line build and
# the ISE GUI use the same settings: those in the .xise file.
#
#   xtclsh run_ise_project.tcl <project.xise> ?-generics "A=1 B=2"?
#          ?-part xc95144xl-7-TQ100? ?-fit "-optimize density -inputs 36 -pterms 20"?
#
# The options change settings for this run only. Run it on a copy of the
# project: ISE writes them into the .xise file it has open.
#
#   -generics  VHDL generics for XST
#   -part      device, speed grade and package
#   -fit       fitter settings: -optimize speed|density, -inputs N, -pterms N;
#              anything else is passed on to cpldfit as it is

proc fail {message} {
    puts stderr $message
    catch {project close}
    exit 1
}

proc set_property {name value process} {
    if {[catch {project set $name $value -process $process} err]} {
        fail $err
    }
}

if {$argc < 1 || $argc % 2 != 1} {
    puts stderr "usage: xtclsh run_ise_project.tcl <project.xise> ?-generics g? ?-part p? ?-fit f?"
    exit 2
}
set project_file [lindex $argv 0]
array set opt {-generics "" -part "" -fit ""}
foreach {name value} [lrange $argv 1 end] {
    if {![info exists opt($name)]} {
        puts stderr "unknown option $name"
        exit 2
    }
    set opt($name) $value
}

if {![file exists $project_file]} {
    fail "Project file not found: $project_file"
}
if {[catch {project open $project_file} err]} {
    fail $err
}

set_property "Generics, Parameters" $opt(-generics) "Synthesize - XST"

if {$opt(-part) ne ""} {
    if {![regexp -nocase {^([a-z0-9]+)-([0-9]+)-([a-z0-9]+)$} $opt(-part) -> device speed package]} {
        fail "cannot read the part $opt(-part) (expected e.g. xc95144xl-10-TQ100)"
    }
    if {[catch {
        project set device [string tolower $device]
        project set package [string toupper $package]
        project set speed "-$speed"
    } err]} {
        fail $err
    }
}

set other {}
set fit $opt(-fit)
for {set i 0} {$i < [llength $fit]} {incr i} {
    set word [lindex $fit $i]
    set value [lindex $fit [expr {$i + 1}]]
    switch -- $word {
        -optimize {
            switch -- $value {
                speed   { set_property "Implementation Template" "Optimize Speed" "Fit" }
                density { set_property "Implementation Template" "Optimize Density" "Fit" }
                default { fail "-optimize $value: speed or density expected" }
            }
            incr i
        }
        -inputs {
            set_property "Collapsing Input Limit (2-54)" $value "Fit"
            incr i
        }
        -pterms {
            set_property "Collapsing Pterm Limit (1-90)" $value "Fit"
            incr i
        }
        default {
            lappend other $word
        }
    }
}
if {[llength $other] > 0} {
    set_property "Other CPLD Fitter Command Line Options" [join $other " "] "Fit"
}

set task "Implement Design"
if {[catch {process run $task -force rerun_all} result]} {
    fail $result
}
set status [process get $task status]
project close

if {(($status ne "up_to_date") && ($status ne "warnings")) || !$result} {
    fail "ISE task '$task' failed with status '$status'"
}
