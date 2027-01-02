# Changelog

## [Unreleased]

### tesla_ble_esp32 0.1.1: local Tesla charge data

Read battery level and charge limit from a fixed, paired tesla-key-esp32
gateway. The driver preserves the observation time while the car sleeps.
It never wakes the car or sends commands.

### nibe_local 1.2.4: the pump no longer drops offline between readings

The driver reads the pump once a minute, and FTW counts that minute from the
end of the reading before. The readings therefore came just over 60 s apart,
which is where FTW's watchdog calls a driver offline and stops the reading
under way. The driver now asks for a watchdog of three times its own interval,
180 s by default. Seen against a stand-in pump that answers in 1.2 s; not run
on hardware.

### p1_meter 2.0.4, p1_hdlc, p1_dsmr and p1_encrypted 2.0.3: report only what the meter sent

Many HAN meters send a short list with import power only every few seconds,
and longer lists with export power and the energy counters less often. The P1
drivers filled every field a frame lacked with 0. A house exporting 5 kW read
0 W on the next short list, and the lifetime counters fell to 0 and came back
with the next full list.

The drivers now send only the fields a frame carries. They skip a HAN frame
without both import and export power, since it does not give net power. A
meter whose short list holds import power only is therefore read when its next
longer list comes, often every 10 s instead of every 2 s. A DSMR telegram
without export power (import-only meters) still reads as 0 W export.

On HAN frames a tariff counter (1.8.1 and up) no longer replaces the total.

HDLC does not escape its 0x7E flag, so a data byte of 0x7E ends a frame early.
The value it cut off was read with zeros for the missing bytes: a house
exporting 4734 W (0x127E) read 0 W. Such a value is now left out, and without
both powers the frame is skipped.

`p1_meter` settled on DSMR when binary HDLC data held the bytes '/', '!' and a
newline in that order, and then never read HDLC again until a restart. It now
leaves a buffer with an HDLC flag to the HDLC parser, and settles on a protocol
only once a frame yields a field.

`p1_meter` and `p1_encrypted` built the additional data for AES-GCM from the
length byte of the system title, where the standard has the security control
byte. No frame with both encryption and authentication could be read. Both now
use the security control byte. Frames that are encrypted but not authenticated
carry no tag; the host cannot open those, so they still give no reading. When
a frame does not open, both drivers log one warning that names the keys to
check, instead of one per frame (`p1_meter`) or none (`p1_encrypted`).

`p1_meter` also loses three checksum functions that nothing called. The four
drivers keep their shared code as identical text, and a test fails when one
copy differs.

Covered by the Lua harness with frames built from the DLMS layout and an
AES-GCM vector from python-cryptography; not run on hardware.

### Eight energy meters read the right registers

acrel, carlo_gavazzi, chint, circutor, janitza, schneider_meter, siemens_pac
and socomec go to 1.1.0. FTW guards the main fuse with the home's meter, and
each of these read some of it from the wrong registers or at the wrong scale.
Every address, type, scale and sign now comes from the maker's own document,
listed in the driver's manifest.

- **acrel** (DTSD1352): total power was the current on phase 3 and an unused
  register, read as one number. Power per phase is now measured, not worked out
  from voltage and current, and the transformer ratios set on the meter count.
- **carlo_gavazzi**: whole numbers were read as floats, and current and
  frequency from other registers. The driver now asks the meter which model it
  is, because the EM24 with RS-485 keeps frequency and energy elsewhere. It
  sends nothing from a model it does not know.
- **chint**: the DTSU666 was read with the DDSU666 map, kilowatts went out as
  watts, and current was reactive power. The driver now tells the two apart and
  counts the transformer ratios set on a DTSU666.
- **circutor** (CVM-C10): all values came from another map. The driver now also
  checks the sign of power against the meter's own flag for bought and sold,
  and sends nothing when they disagree.
- **janitza**: current was the voltage between phases, bought energy was bought
  minus sold, and sold energy was what phase 1 bought.
- **schneider_meter**: kilowatts went out as watts, a thousand times too low.
  Only the upper half of each energy counter was read, which is 0.
- **siemens_pac**: energy is a 64-bit float and was read as a 32-bit one. Both
  tariffs now count.
- **socomec**: total power was apparent power, and voltage, power and energy
  had the wrong scale.

Taken out of the lists, because their maps are other ones or could not be
confirmed: Circutor CEM M-ETH and CEM-C21, Janitza UMG 806, Schneider PM710,
PM5100, PM5110, PM5300, PM5310, PM5330 and PM5340, Siemens PAC1020, and Socomec
Diris A-20, Diris A-40 and Countis P44. The Socomec list now names the models
its tables cover: Diris A-10 and A14, Countis E23, E24, E34, E44 and E47.

A home that sells power must have a Carlo Gavazzi in its bidirectional mode and
a CVM-C10 set to four quadrants. Otherwise the meter itself counts sold power
as bought, or not at all, and no driver can see it.

FTW starts learning the home over once, because the old readings meant
something else. Covered by tests with registers worked out from the documents;
none of the eight has run on a meter.

### ferroamp_dc2_v2x 2.1.2, ambibox_v2x 1.1.2: a car that has left

The Ferroamp DC2 driver took a charger in the state "Disconnected" as one with a
car connected, because the word holds "connected". The Ambibox driver now tells
FTW when its 0 W could not be sent, so that FTW tries again instead of taking
the charger as stood down.

### sofar 2.3.0: one register map per inverter

Sofar has two register maps: one for HYD-3PH and HYD-EP, one for HYD-ES and
ME3000SP. The driver took solar and battery from the first and the grid from
the second, so no inverter gave it all three. It now finds out which map the
inverter has and reads everything there.

It also takes the grid power the right way round (Sofar counts export as
positive), adds the second solar string and a second battery pack, reads the
lifetime counters instead of the daily ones, and sends power per phase on the
newer models. FTW starts learning over once. From two public sources, not yet
tried on an inverter.

### victron 2.4.0, victron_mqtt 1.3.0: solar wired in on the grid side

A GX keeps AC solar in three places: on the output of the MultiPlus or Quattro,
on the grid side and on the genset side. Both drivers read only the first, so
for example a Fronius wired in on the grid side showed as 0 W. They now add all
three. The registers (811 to 816) and topics are Victron's own list. A home with
such an inverter gets a new solar reading, so FTW starts learning over once.

### shelly 1.1.5, tibber 1.1.5: found again without a restart

After a power cut FTW can be up before the Shelly is. The driver looked for the
device once, at start, and then sent nothing until FTW restarted. It now looks
on every poll until the device answers.

Tibber's stream can stay open at our end and be dead at the other, for example
after the router restarted. The driver reconnected only when the stream closed.
It now opens a new one after 90 s without a reading, and waits longer between
tries. A message without power is no longer sent as 0 W.

The Tibber driver now states what it measures, so FTW starts its learning of the home
over with this update and keeps it through later ones.

### easee_cloud 1.5.5: a stand-down that failed says so

When FTW can no longer steer the charger, the driver pauses it and sets 0 A. If
the Easee cloud did not answer, it still reported that as done. FTW stopped
trying, and the car went on at the last current FTW had set. The driver now
reports the failure, so FTW keeps its control blocked and tries again; the
cloud is asked at most once a minute. The pause or the 0 A alone is enough, as
either holds the car (#138).

### deye 2.3.0: the inverter comes back as it was

To steer the battery, FTW changes 15 settings in a Deye, and the inverter keeps
them. When FTW stood down, the driver set five of them to fixed values and left
the rest. After a hold at 0 W the battery's charge current stayed at 0 A, so it
could not charge from the sun until somebody changed it on the inverter.

- The driver now reads the owner's settings before its first order and puts them
  all back when it lets go. A refused write is reported, so Core tries again.
- It leaves an inverter FTW does not hold alone. Before, every start wrote five
  settings.
- It stays within the owner's own charge and discharge current. Before, it set
  discharge to 31 A, about 1.6 kW on a 48 V battery, whatever the order was.
- A single-phase hybrid (SG0xLP1) keeps its values at other registers. The
  driver read and wrote the three-phase ones there. It now does neither and says
  so, and those models are out of the catalogue until their map is in place.

Tested against a simulated inverter, not on a Deye.

The driver now states what it measures, so FTW starts its learning of the home
over with this update and keeps it through later ones.

### solis 2.3.1: letting go of the battery lets go

Forced charge and discharge sit in a register of their own (43135). When FTW
stood down, the driver changed only the operating mode (43110), so a battery
told to discharge could go on after FTW had stopped. It now switches the forced
order off first, and reports a refused write so that Core tries again.

The driver also wrote self-consumption at every start, over a backup or
off-grid mode the owner had chosen. It now leaves an inverter FTW does not hold
alone, and puts the owner's own mode back afterwards.

On an S6-EH3P, which signs its battery power, discharge showed as charging. The
direction now always comes from 33135. Not yet run on a Solis.

### ctek 0.3.7, ctek_v2 0.3.7, ctek_hybrid 0.3.6: a pause can end

A CTEK does not say over Modbus whether a cable is in. The drivers guessed from
the charging limit: below 6 A meant no car. FTW pauses a charge by writing 0 A,
so its own pause read as an unplugged car. Core sends no orders to an
unplugged car, so the car stayed paused and a "Charge now" was dropped after a
while. The drivers now never report the cable as out from Modbus alone.
`ctek_hybrid` still reports the real state while the charger sends it over MQTT.

FTW's last limit also stayed in the charger when the owner removed the driver,
until the charger restarted. Removing it now sets the limit to the owner's
`max_a`. Tested against a simulated charger, not on a CTEK.

### fronius_smart_meter 2.2.0: every value one register earlier

The driver used the register numbers in Fronius's table as Modbus addresses.
The table counts from 1 and addresses count from 0, so each number was made
from half of one value and half of the next: with 5,000 W of import FTW saw a
few watts. All addresses are now one lower, as in the SunSpec meter model and
in evcc.

The default Unit ID was 1, which is the inverter. It is now 200, as on a GEN24;
an older inverter with a Datamanager uses 240. If the Unit ID is the inverter's,
or the inverter sends whole numbers instead of float, the driver sends nothing
and the log says what to change. FTW starts learning the home over once. Not
yet confirmed on a Smart Meter.

### varta 1.2.0: import and export the right way round

VARTA counts export as positive and the driver passed that on, so FTW took
import for export. The sign now turns, as in evcc. The voltage and current of
phase L1 are gone: no source describes 1080 and 1081 as that, and a pulse neo
answered values that would mean 1,187 A. FTW starts learning the home over
once. Not yet run on a VARTA.

### growatt 2.3.0: export shows, and the phases are the grid's

The driver took phase L1's import (1015) for the whole house's grid power.
Import on the other phases was missing and export never showed: a home sending
out 4,000 W looked like one in balance. It also read two powers (1021, 1029)
as the import and export counters.

It now takes grid power as import minus export (1021 and 1029, with the phases
from the same read) and the counters from 1046 and 1050, as Growatt's protocol
V1.39 and evcc have them (#271). The phase currents are gone: 39, 43 and 47 are
the inverter's own output current, and FTW guards the main fuse with the
grid's. FTW starts learning the home over once. Not yet run on a Growatt.

### solax 1.3.0: solar and grid power from the right registers

The driver read the inverter's AC output as solar power, so a battery
discharging at night showed as sun. It read the grid meter and every energy
counter with the two words of a 32-bit value the wrong way round, and took
export for import: 1,200 W of export became 78,643,200 W of import.

It now reads solar power from 10 and 11, the strings from 3 to 6, the grid
meter from 70 with its sign turned, and lifetime production from 148. evcc and
homeassistant-solax-modbus read the same map. FTW starts learning the home over
once, because the old readings meant something else. Not yet run on a SolaX.

### goodwe_string 0.1.0: GoodWe inverters without a battery

`goodwe` reads GoodWe's hybrids only. The new driver reads the solar
production of the grid-tied ones (DT, SDT, SMT, MT, MS, DNS, NS and XS) over
Modbus TCP, port 502 and Unit ID 127, and FTW recognises them when it looks for
devices. The inverter needs GoodWe's WiFi/LAN Kit 2.0 or LAN module. The older
Wi-Fi module answers only on UDP 8899, which FTW does not speak.

The map follows the open goodwe library, and the driver decodes its recordings
of nine models as that library does, one of them taken over Modbus TCP. It has
not yet run on a FTW site. Read-only.

### ctek 0.3.6, ctek_v2 0.3.6, ctek_hybrid 0.3.5: a resume stays within the fuse

After a pause or a 0 W order, `ev_resume` and `ev_start` wrote the driver's
`max_a`, for example 32 A, whatever room FTW Core had found on the phases. Core
sends a resume with no level, 3 s after a pause to wake a car that will not
start, so the car could take more than the fuse had room for until the next
order came.

A resume now writes back an order at most 30 s old, also after a pause in
between. Otherwise it writes only `min_a`, and only when the last per-phase
limit Core named has room for it; with less room it returns false. With no
order and no limit known, after a restart for example, it writes nothing, says
so once in the log, and Core's next order sets the level. The current read back
from the charger is no longer used for a resume.

An order now also stays within the limits Core names with it
(`max_amps_per_phase` and `cap_amps_per_phase`), to 0.1 A. The register takes
whole amps and the driver rounds to the nearest, so 15.6 A went out as 16 A
under a limit of 15.6 A; it now goes out as 15 A. `max_charge_w: 11000` on three
phases is 15.94 A and still charges at 16 A. Covered by the Lua harness; not run
on hardware.

### sonnen 2.1.1: a refused hand-back is reported, and a missing SoC is not 0 %

When the unit refused to leave manual mode, the stand-down answered false
three times and then true, while the unit still held FTW's setpoint. FTW Core
reads true as "stood down" and stopped retrying. While this run holds the
unit, a refused hand-back now stays false until it goes through, and the
driver writes it again at most once a minute. A setpoint this run never took
still reports held.

When `/latestdata` carried neither USOC nor RSOC, the driver sent 0 %, which
the planner takes for an empty battery. The SoC is now left out. Covered by
the Lua harness; not run on hardware.

### saj 1.4.2: a solar input the inverter does not have is left out

SAJ inverters answer 0xFFFF in an unsigned register for a value the unit does
not have. The community register map now says so; it was seen on PV3 and PV4 of
inverters with fewer solar inputs. The driver sent it as a reading: 6553.5 V,
655.35 A and 65535 W on each missing input. Total solar power was not affected.

Such an input is now left out, and so are a grid phase without a voltage and a
missing frequency. In a signed register the same bits are a real -1 and are
still sent. Covered by the Lua harness; not run on hardware.

The map's other changes since September need nothing here. It now has the
inverter's own battery voltage and current, which the driver already reads with
the same scale, a second external meter, and a new scale for power settings FTW
does not write.

### SVK drivers: a refused safe revert is tried again

50-125k-svk 0.3.2, 50-125k-svk-slew 0.2.2, 50-125k-svk-ac-slew 0.3.2,
deye-svk 0.2.6 and konja-261-svk 0.5.2.

After three refused safe reverts the drivers stopped writing and answered
false at once. FTW Core blocks every command after a refused stand-down until
a later one holds, so three refusals, which fit in under a second of bus
trouble, kept the battery out of reach until FTW restarted.

The counter is gone. A refused revert is now written again at most once a
minute until it holds, and a command re-arms it at once. A revert lost on the
link goes out again on the next call, so it lands as soon as the device
answers.

deye-svk stopped its safe revert at the first refusal, so a refused setpoint
left remote mode and grid charging as they were. It now tries every write of
the revert and answers false if any is refused. Covered by the Lua harness;
not run on hardware.

### teslamate_vehicle 0.2.4: an empty topic means unknown

From 4.4.0 TeslaMate publishes a topic empty when the car reports no value for
it. Before, the last value stayed. The driver skipped the empty message for
the cable, the position, the charge level, the limit, the charging state and
the requested current, and kept the old value. An old level went out as fresh
with every healthy message.

An empty topic now clears the value. After an empty charge level the last level
keeps its own age, is no longer sent as fresh, and stops after 15 minutes. The
other charge fields still update until then. A cable state that comes after an
unknown one has no known time. Covered by the Lua harness; not run against a
car.

TeslaMate also publishes the VIN from 4.5.0. The driver still takes it from
`config.vin`; its error message no longer says that TeslaMate has none.

The weekly watcher now reads the topic list from TeslaMate's source file. The
web page changes with every rebuild of the docs site.

### solaredge 2.2.2, solaredge_legacy 0.3.6, solaredge_pv 1.3.2: a refused release is reported

When the stand-down could not lift a curtailment, the drivers logged it and
returned nothing. FTW Core reads nothing as "stood down" and stops retrying,
so the inverter kept the cap until a new command came. The stand-down now
returns false until the release holds. A release the inverter refuses is tried
again at most once a minute; one lost on the link goes out again on the next
call. A curtailment that failed counts too: the write may still have reached
the inverter.

The release still runs at every start, so a cap left by an FTW that stopped
mid-curtail is lifted. An inverter that refuses the APC registers, with
nothing curtailed in this run, reports held and gets one try a minute instead
of one on every call. Covered by the Lua harness; not run on hardware.

### easee_cloud: watch Easee's documents as Markdown

The weekly watcher compares bytes, and Easee's web pages carry a new request
id on every fetch, so they were reported as changed every week. The manifest
now names the Markdown version of the same four pages, which changes only when
Easee edits the page. What the driver reads from them has not changed. No
version change: `upstream_docs` is not part of the published driver.

### sma_pv 1.2.2: a refused release of a curtailment is reported

When the stand-down could not lift a curtailment, the driver logged it and
returned nothing. FTW Core reads nothing as "stood down" and stops retrying,
so the inverter kept the cap until a new command came. The stand-down now
returns false until the release holds. A release the inverter refuses is tried
again at most once a minute; one lost on the link goes out again on the next
call. A curtailment that failed counts too: the write may still have reached
the inverter. Covered by the Lua harness; not run on hardware.

### solinteg 1.2.2: a refused write is reported

The driver returned true from every command, whether or not the inverter took
the write, and returned nothing from the stand-down. FTW Core reads nothing as
"stood down", so after a refused return to General Mode it stopped retrying
while the inverter stayed in EMS battery control.

Each command now checks every write, stops at the first refusal and returns
false. Once FTW has commanded the inverter in this run, a refused stand-down
returns false and is tried again at most once a minute. An inverter FTW never
commanded that refuses it reports held, and its stand-down is no longer
rewritten on every call. A stand-down lost on the link is false and goes out
again on the next call. Covered by the Lua harness; not run on hardware.

### sigenergy 1.2.2: a refused write is reported

The driver returned true from every command, whether or not the inverter took
the write, and returned nothing from the stand-down. FTW Core reads nothing as
"stood down", so after a refused release of Remote EMS it stopped retrying
while the inverter still followed the last forced mode.

Each command now checks every write, stops at the first refusal and returns
false. Once FTW has commanded the inverter in this run, a refused stand-down
returns false and is tried again at most once a minute. An inverter FTW never
commanded that refuses it reports held, and its stand-down is no longer
rewritten on every call. A stand-down lost on the link is false and goes out
again on the next call. Covered by the Lua harness; not run on hardware.

### atmoce 1.1.3: a refused write is reported

The driver returned true from every command, whether or not the gateway took
the write, and returned nothing from the stand-down. FTW Core reads nothing as
"stood down", so after a refused stand-down it stopped retrying while the
battery was still forced.

Each command now checks every write, stops at the first refusal and returns
false. The stand-down tries both its writes, so a refused exit from forced mode
does not leave remote control on. Once FTW has commanded the gateway in this
run, a refused stand-down returns false and is tried again at most once a
minute. A gateway FTW never commanded that refuses it reports held, and its
stand-down is no longer rewritten on every call. A stand-down lost on the link
is false and goes out again on the next call. Covered by the Lua harness; not
run on hardware.

### tesla_vehicle 0.4.1: a refused charge start is reported as refused

The proxy answers a refused command with HTTP 200 and `result: false` in the
body. `charge_start` ignored the body and told Core the start was accepted. It
now returns false and logs the reason, except `is_charging`, which means the
car already charges. Covered by the Lua harness; not run against a car.

### tibber 1.1.4: daily totals are not lifetime counters

The driver sent `accumulatedConsumption` and `accumulatedProduction` as the
meter's lifetime `import_wh` and `export_wh`. As we know Tibber's API, both are
totals since midnight, so the counters fell to 0 once a day; we have not
checked this against Tibber's reference. Core books the fall as a counter
reset, but the cloud payload and the Home Assistant bridge passed on a value
that is not a lifetime count. The driver no longer asks for these fields and
sends no energy counters; power, voltage and current are unchanged. Core's test
of the bundled driver still expects the two counters, so the FTW pull request
that moves the pin must change it. Not run against a Pulse.

### shelly 1.1.4: a field the reply does not carry is left out

The driver sent 0 for any voltage, current, frequency or energy counter missing
from the reply. A Pro 3EM or 3EM Gen3 that answers `EM.GetStatus` without
`a_aenergy` and the other counter fields went out as 0 Wh import and export on
every poll, and Core took those for real counters. Such fields are now left
out; a sum of channel counters goes out only when every channel carries one.

The counters may live in another call on these meters (`EMData.GetStatus`).
This repo cites no Shelly API source that names those fields, so the driver
does not read them yet. The EM1, PM1 and Switch paths now share one loop. Not
run on hardware.

### abb_meter 1.0.8: energy counters read all four registers

The import and export counters at 0x5000 and 0x5004 are U64 in 0.01 kWh. The
driver decoded only the first two registers, the high half, which stays 0 below
42.9 GWh, so every counter went out as 0 Wh. It now decodes all four, high word
first, as ABB's B23/B24 manual has them.

The manual also says that a quantity the meter does not have reads FFFF in
every register, or 7FFFFFFF if it is signed. The driver sent those as numbers:
an import-only meter exported 4.3e10 Wh, and a phase that is not wired carried
43 million ampere, a current FTW guards the fuse by. They are now left out.
Covered by the Lua harness; not run on a meter.

### sungrow 1.7.4: no battery power without its direction

Sungrow reports battery power without a sign; the power-flow status at input
register 13000 says whether the pack charges or discharges. When that one read
failed on a poll, the driver sent the power as a charge, so a 4 kW discharge
read as a 4 kW charge for that poll. A hybrid whose firmware refuses 13000
read every discharge as a charge.

The driver now sends no battery reading on such a poll, as solis does, and the
next poll that reads 13000 sends the signed power again. A hybrid that refuses
13000 now sends no battery reading at all.

With `pv_curtail_method = "feed_in"` the driver subtracts what the house and the
battery take from the PV allowance. When the last poll lacks the battery's
direction, or grid, PV or battery power, it now refuses the limit. Before, it
used the figure from the poll before or counted the missing power as 0 W, and
could let out more than the allowance. Letting go of a limit needs no reading
and still works. Covered by the Lua harness; not run on hardware.

### etrel 1.1.4: the largest float is not a reading

The same fault as in ferroamp_modbus 2.2.5. Charging power or session energy
that held float32's largest value went out as 3.4e41 W or Wh in FTW, and a phase
current or the charger's limit as 3.4e38 A. The driver now leaves out every raw
float from 2^40 up. Covered by the Lua harness with both number types; not run
on hardware.

### sdm630 2.0.3: a float without a value is left out, not sent as 0

A register that held NaN or infinity went out as 0, and a 0 W meter looks like
a home in balance. float32's largest value went out as 3.4e38 W, or as 3.4e41 Wh
in FTW. Such a field is now left out, and without total power there is no meter
reading. The decoder also works on the 16-bit halves: where Lua integers are 32
bits, every value came out negative. FTW was not affected by that last fault.
Covered by the Lua harness with both number types; not run on hardware.

### carlo_gavazzi, chint, circutor 1.0.7: the largest float is not a reading

The same fault as in ferroamp_modbus 2.2.5. A power register that held
float32's largest value went out as 3.4e38 W, and an energy counter as
3.4e41 Wh in FTW. The drivers now leave out every raw float from 2^40 up.
Covered by the Lua harness with both number types; not run on hardware.

### ferroamp_modbus 2.2.5: the largest float is not a reading

A register that holds float32's largest value, 3.4e38, has no value. The driver
looked for infinity after it had multiplied by 1000, which finds it only where
Lua numbers are 32-bit floats, as in the test build. FTW's numbers are 64-bit,
so there the meter read 3.4e41 W. Voltage, current, frequency and state of
charge, which the driver does not multiply by 1000, went out wrong on both. The
driver now refuses every raw float from 2^40 up, before it scales. A test found
this, not a report from a site. Not run on hardware.

### acuvim 0.4.6: reads the meter in FTW

The driver called `host.decode_f32_be`, which FTW does not have, so every poll
there ended in an error and no reading went out. The test host has the function
and hid this. The driver now decodes its own floats. A float that holds no
value (NaN, infinity or anything from 2^40 up) is left out, and without total
power there is no meter reading. Covered by the Lua harness with the functions
FTW lacks taken away; not run on hardware.

### Twelve drivers: FTW shows the whole description

The signed channel cut a driver's description at the first apostrophe, so an
owner read "Reads a Tesla" where the driver says "Reads a Tesla's charge
level, limit, ...". The channel now reads the `DRIVER` table as Lua does.

Only the text in the signed header changes, not what the drivers do. A changed
file needs a higher version: ctc_ecozenith 0.2.1, etrel 1.1.3,
home_assistant_vehicle 0.1.2, myenergi_zappi 0.2.1, nibe_local 1.2.3,
openevse 1.1.1, remne_p1ib 0.1.2, schrack_ev 1.1.2, tesla_cloud 0.2.2,
tesla_fleet 0.1.1, teslamate_vehicle 0.2.3 and wallbox 1.1.2.

### ferroamp_modbus 2.2.4: the phase current is the whole current

The driver sent the grid's active current as each phase's current. That leaves
out the reactive part, so FTW's fuse protection read less than the fuse
carried. The gap is largest at low load. The phase current is now the RMS
current (input 3136, 3140 and 3144), as the MQTT driver already sends. Phase
power still comes from the active current, and its sign gives the direction.
If the RMS registers do not answer, the phase currents are left out. Registers
from Ferroamp's Modbus specification, Revision D. Covered by the Lua harness;
not run on hardware.

### New DRIVER field: `unit_ids`

When FTW looks for devices it asked a Modbus driver on one Unit ID, the one
the driver is set up with. A driver may now name the Unit IDs its device may
answer on, as `unit_ids = { 1, 3 },` in its `DRIVER` table. FTW asks the
driver on each and sets the device up on the one where it answered. A driver
that names none is asked on `connection_defaults.unit_id`, or 1.

`make check` holds the field to what FTW Core can read, as it holds `ports`:
one table of whole numbers on a line of its own at the top of the `DRIVER`
table, each Unit ID once, 1 to 255, at most 8, and the Unit ID in
`connection_defaults` among them. The signed channel copies the list into the
header Core reads. That header carries no `connection_defaults`, so the list
is also how a signed driver says its Unit ID to a look. A driver that names
no Unit IDs keeps its published bytes. FTW Core ignores the field until it
learns to read it. See `spec/manifest-v2.md`.

### sma 2.3.1, sma_pv 1.2.1: Unit IDs 1 and 3

An SMA answers on Unit ID 3 from the factory. Where an installer has set it
to 1, a look for devices now finds it there. Both drivers are still set up on
3 when a device is added by hand. Covered by the Lua harness and the channel
tests; not tested on hardware.

### victron 2.3.1: names its Unit ID, 100

A GX device's system service is Unit ID 100, which the driver gave in
`connection_defaults` alone. It now names it in `unit_ids` too, so a signed
copy of the driver is asked on 100 by a look, as the bundled copy is.

### New DRIVER field: `ports`

When FTW looks for devices it finds an open Modbus port and asks drivers what
is behind it. A driver may now name the TCP ports its device answers on, as
`ports = { 502, 6607 },` in its `DRIVER` table, and FTW asks it about those
ports only. A driver that names none is asked about the port it is set up
with, `connection_defaults.port`, or 502.

`make check` holds the field to what FTW Core can read: one table of whole
numbers on a line of its own at the top of the `DRIVER` table, each port
once, at most 8, and the port in `connection_defaults` among them. The signed
channel copies the list into the header Core reads, as it does `setup_hint`.
A driver that names no ports keeps its published bytes. FTW Core ignores the
field until it learns to read it (srcfl/ftw#2516). See `spec/manifest-v2.md`.

### huawei 2.3.1, solaredge 2.2.1, solaredge_pv 1.3.1: the ports they answer on

- huawei: 502 and 6607.
- solaredge, solaredge_pv: 502 and 1502, SolarEdge's default Modbus TCP port.

### solaredge 2.2.1, solaredge_pv 1.3.1: discovery follows the SunSpec model chain

Which of the two SolarEdge drivers discovery offers depends on the grid meter.
Both looked for the meter's common block at one register, 40121. They now
follow the SunSpec model chain from the common block at 40002, each model's
id and length giving the place of the next, to the meter's model (201-204).

- A meter whose model is at 40188, where `solaredge` reads it: `solaredge`.
- No meter in the chain, a meter's place with no meter in it, or a meter in
  another place, as after the MPPT model: `solaredge_pv`. `solaredge` reads
  the meter at fixed registers and does not claim a device whose meter is
  elsewhere.
- A chain that cannot be read: as before.

The hooks only read. The common block is one read, then two registers for
each model after it up to the meter's: four reads with a meter, as before,
and three without. Covered by the Lua harness; not tested on hardware.

### mitsubishi_ln35 0.1.0: read-only

Mitsubishi MSZ-LN35 air-to-air heat pump through the M5Stack Atom CN105
Modbus TCP bridge (`frahlg/mitsubishi-ln35-modbus`), port 502, unit ID 1.
Reads input registers 0-11 (CN105 link, room temperature, operating state,
compressor frequency, on/off, mode, setpoint, fan and vanes). Stale or
disconnected CN105 samples are not emitted as fresh. The bridge reports
on/off, not watts; `hp_power_w` is emitted only when the owner sets
`rated_w`. The driver is read-only: FTW reads telemetry, and heating and
comfort control stay with Home Assistant on the ESP32 bridge. Covered by
the Lua harness; not tested on hardware.

### A driver can state what it measures: `measurement_version`

A meter, PV or battery driver can state `measurement_version = 1` in its
`DRIVER` table. FTW then keeps a home's learned load and PV forecasts across
changes to the driver's script and starts them over only when the number is
raised. Raise it whenever the scale, sign or meaning of a reading changes.
`make check` rejects a form FTW cannot read. No driver states it yet.

### sma 2.3.0, sma_pv 1.2.0, fronius 2.4.0, solaredge_pv 1.3.0, solaredge 2.2.0, victron 2.3.0: discovery recognises them

When FTW looks for devices it now recognises SMA, Fronius and Victron
devices, and picks the right one of the two SolarEdge drivers. The new
`driver_fingerprint` hooks only read.

- SMA: the device class at 30051 decides. 8009 (hybrid) and 8007 (battery
  inverter) are `sma`'s, 8001 (PV inverter) is `sma_pv`'s.
- Fronius: the SunSpec common block names the maker, and the inverter block is
  the float form the driver reads. An inverter set to "int + SF" stays unknown.
- SolarEdge: with a grid meter connected, `solaredge` is the surer one, as it
  reads the meter. Without one, or on an older inverter that refuses input
  registers, it is `solaredge_pv`.
- Victron: the GX device's serial number at 800 on Unit ID 100.

`sma` is now set up on Unit ID 3 and `victron` on 100 when a device is added,
the ones these devices answer on. A device already set up keeps its own.

The register shapes are those of real devices: the device class was read from
eleven SMA inverters (two hybrids, nine PV) and the serial from a GX device.
FTW's own search, with these drivers, recognised five real devices: an SMA
STP10.0-3SE-40 and an STP50-41, a Fronius Symo GEN24 8.0 and a Primo 10.0-1,
and a Victron GX. The SolarEdge hooks and SMA class 8007 are covered by the
Lua harness only.

### solis 2.3.0, huawei 2.3.0: discovery recognises them

When FTW looked for devices, a Solis hybrid or a Huawei SUN2000 answered on
its Modbus port and was still listed as something FTW does not know yet, so
the owner had to add it by hand. Neither driver had a `driver_fingerprint`.
Both now have one that only reads. Solis is claimed when 33004 holds a serial
and the battery block (33133, 33139) looks like a pack; a hybrid with no
battery fitted, or a string inverter, stays unknown. Huawei is claimed when
holding 30000-30014 names a SUN2000. Covered by the Lua harness; not tested
on hardware.

### heishamon 0.9.0: read-only

FTW controls energy, not comfort. The Zone 1 heat curve offset is comfort, so
the driver no longer offers it. `DRIVER.controls` is empty, `driver_command`
refuses every action, and default mode and cleanup write nothing: the driver
never publishes `Z1_Heat_Request_Temp` or anything else under `set/`. The
offset belongs to Home Assistant or the pump's own controller. All readings
stay, the offset among them (`hp_z1_heat_offset`).

A config that still sets `control`, `min_offset`, `max_offset` or
`safe_offset` loads and the keys are ignored. Covered by the Lua harness; not
tested on hardware.

### sma 2.2.3, sma_pv 1.1.4: the grid meter on newer inverters

The Sunny Tripower Smart Energy and the Sunny Boy "-41" leave register 30885
empty (0xFFFFFFFF) although they have a meter, and give what the home buys and
sells in 30865 and 30867. `sma` read the empty register as -1 W, so a home
that bought 1.1 kW was shown at -1 W. `sma_pv` reported no meter. Both now
read the second pair when the first is empty, and report no meter when both
are.

Read on ten inverters on 16 December 2026: STP8.0-3SE-40, STP10.0-3SE-40,
SB5.0-1AV-41 and an older Sunny Boy with a meter, and STP50-40, STP50-41,
SB3.6-1AV-41 and an older Sunny Boy without one.

### ferroamp 2.3.0: one command at a time

The EnergyHub carries out one command at a time. It acknowledges a request,
reports the result when it is done, and refuses every request in between with
"Other transaction in progress" (External API specification, revision E,
chapter 5). The driver published on every control tick and never read
`extapi/control/result`, so at FTW's default interval of 2 s the hub refused
most commands.

The driver now waits for the result before it sends the next command, and keeps
only the latest order meanwhile. A request without an answer is given up after
3 s, one without a result after 12 s. The scale for ESOs that deliver less than
asked is worked out when the command goes out, once per command. At a 2 s
control interval that scale hardly ever moved before: each tick restarted its
3 s settling time.

A stop (0 W, or a pack at its SoC limit) still goes out at once and on every
tick until the hub accepts it. The return to `auto` also goes out at once, and
again when the hub is free if it was refused; before, a refused one was lost.
The release of a PV limit, which Core sends once, is repeated the same way. PV
limits take turns with battery commands, and an accepted limit is repeated once
a minute.

Not changed: at shutdown the driver sends `auto` without waiting, so a busy hub
can still refuse that one.

Refusals are logged once per reason and hour with a count, not one line each.
`extapi_nak_count` still counts every one. The new `extapi_timeout_count` counts
requests that never got an answer or a result.

Covered by the Lua harness against a model of the hub; not run on hardware.

### ferroamp 2.2.1: a battery under 1 % is not nearly full

Ferroamp sends state of charge in percent (External API specification,
revision E), for the system and for each ESO. The driver took a value of 1 or
less for a fraction, so a pack at 0.92 % read as 92 %. FTW would then order a
discharge from an empty battery and plan on energy that was not there. The
driver now always reads percent.

Seen in FTW's simulator with the discharge floor at 0, which srcfl/ftw is
about to let an owner choose. Until now Core stopped at 5 %, so FTW itself
did not take a pack that low. Covered by the Lua harness; not run on hardware.

### tesla_vehicle 0.4.0: the car says it is at the site, and reads at a plug-in

With two cars on one charger FTW asked which car was plugged in at every
plug-in. The driver sends no cable time, so FTW could only name a car whose
cable change it saw between two reads less than a minute apart.

The driver now sends `at_site: true` with each reading. The proxy reads the
car over Bluetooth, so the car was within radio range of the proxy at the
reading's own time; the proxy must be at the site. It never sends `false`: a
car asleep and a car away fail the same way. A replayed reading keeps its old
time, so it says nothing about a later plug-in.

It also takes a new `plug_in` command, which FTW sends at a plug-in it cannot
name. The driver then reads at once and again every 10 s, four times at most,
until a reading is newer than the command: the proxy serves a cached read for
30 s. It sends no wake for this. A car a cable just went into is awake, and a
busy or failed answer ends the reads with the usual three-minute backoff. The
polls between plug-ins are as before.

Needs a Core with the matching rule (srcfl/ftw#2264); an earlier Core ignores
`at_site` here and never sends the command. Covered by the Lua harness; not
yet run on a car.

### home_assistant_charger 0.2.0, myenergi_zappi 0.2.0: a charger that balances its own load

A charger that only starts and stops waited until its full current fitted under
the main fuse. A zappi with its own grid clamp does not need that: it starts at
6 A and sets its current after what the house uses. On a three-phase, 16 A
zappi that meant no charging as soon as the house left less than 16 A.

With `own_load_balancing: true` the driver starts the charger when Core's order
and caps leave 6 A per phase (`min_a` for the Home Assistant driver), and stops
it below that. The message to Home Assistant is still `max_a` or 0, so the two
automations stay as they are. The owner sets it only when the charger has its
own clamp on the main supply and a grid limit at least 1 A below FTW's main
fuse. Without the setting both drivers work as before. Needs a Core that knows
the setting (srcfl/ftw, the release after 0.190); an earlier Core still waits
for the full step. Covered by the Lua harness; not yet run against a zappi.

### deye-svk 0.2.5: starts from FTW's own copy

Every `host.log` call now gives a level. FTW reads a level and a message and
raises on a call with one argument, so `driver_init` stopped at the serial
number in 0.2.4 and earlier. The signed channel hid this: the prefix it puts
before each driver accepts one argument. FTW's bundled copy and a local copy
run without that prefix. 0.2.5 starts, polls and takes commands in FTW's Lua
host against a simulated inverter. It has not run on a real inverter in FTW.

### Twelve drivers: every log call gives a level

50-125k-svk 0.3.1, 50-125k-svk-ac-slew 0.3.1, 50-125k-svk-slew 0.2.1, acuvim
0.4.5, alphaess 1.3.2, hello 1.1.3, konja-261-svk 0.5.1, kstar 1.3.2, p1_meter
2.0.3, shelly 1.1.3, solax 1.2.2 and varta 1.1.4 had the same fault. As local
copies in FTW, acuvim, hello, shelly and the four SvK drivers failed in
`driver_init`, and p1_meter failed on a telegram it could not decrypt.
alphaess, kstar, solax and varta made the call only when they refuse a command,
and FTW sends none to a read-only driver. Only the log calls change. acuvim
still fails in `driver_poll` in FTW, which has no `host.decode_f32_be`.

`spec/host-api.md` now says `host.log(level, message)`, the test host refuses a
call without both, and `make check` names the line of any driver that makes one.

### easee_cloud 1.5.4: a charger FTW steers stands down at start again

Since 1.5.2 the stand-down at driver start did nothing until Core had sent an
order in the run. On a site where FTW steers the charger that left two gaps:

- FTW starts after a crash while the car charges. The car kept the last
  current FTW offered until Core's first order, which waits for a poll that
  reads the charger. If Easee's reads fail, no order comes and the car keeps
  charging.
- FTW starts after a clean stop, which pauses the charger. The new run did not
  know about the pause, so Core's order set the current but sent no resume.

Core now sets `config._loadpoint` at start when a loadpoint uses the driver
(srcfl/ftw#2253). With it the driver pauses the charger and sets 0 A at
start, as 1.5.1 did, and Core's first order resumes the car. A charger with no
loadpoint is still left alone. A Core that does not send the key gets the
1.5.3 behaviour. Covered by harness tests and a simulated Easee; not yet
verified on hardware.

### heishamon 0.8.3

The driver no longer empties `DRIVER.controls` when `control: false` is set.
FTW Core reads that table from the file, so the change never reached it, and
Core's driver lab refuses any draft that changes `DRIVER`. An assistant could
therefore not try a fix to this driver on a box. With `control: false` the
driver still refuses every offset command and never publishes
`Z1_Heat_Request_Temp`. Covered by harness tests only.

### tesla_vehicle 0.3.0: the car says whether its cable is in

The BLE proxy driver now sends `plugged`, read from the same charge_state as
before: `conn_charge_cable` (`<invalid>` means no cable), else
`charging_state`. When neither is known it sends nothing. tesla_cloud and
tesla_fleet already report it this way, and FTW reads it to name the car on a
charger (docs/cars.md, rule 2) and to rule out a car whose cable is out. No
`plugged_since_ms`: the driver reads a minute or more apart. The
`charging_state` reading has run as a local copy of 0.2.6 on two Model Ys
through TeslaBleHttpProxy since 11 November 2026.

### easee_cloud 1.5.3: a phase flip resumes only after the charger stops

A mid-session 1Φ↔3Φ flip no longer resumes the charger in the command that
paused it. Easee applies a new `phaseMode` only when the session restarts,
and the cloud queues commands, so the resume reached the charger before its
contactor opened and the session kept its phase count. On an Easee Home with
a Tesla, `phaseMode=3` was written mid-session and the car drew 15 A on one
phase for hours until the owner paused and resumed in the Easee app.
erikarenhill found this and wrote the fix in #159; this ports it to the
SignalR and REST data path.

After a flip pause, a later `ev_set_current` resumes once a poll the driver
accepts shows the charger not charging, with an op_mode that arrived after
the pause and that Easee recorded after every op_mode and power reading the
driver held at the pause. A charger that was not charging at the pause needs
only one such reading after it. op_mode 0, a failed or rejected poll, a stale
REST reply and a late stream message do not count. Without that proof the
wait ends after 90 s: the driver resumes as before and warns that the new
phase count may not take effect. `ev_start`, `ev_pause`, `ev_resume` and the
stand-down end the wait, and a second flip restarts it. While the resume
waits, a 6 A start boost waits too, and a streaming driver reads REST on the
next poll. Without a phase flip the auto-resume is unchanged. Covered by
harness tests only; not yet verified on hardware.

### tesla_fleet 0.1.0

The new Tesla Fleet driver reads the car's charge level, limit and plug
state. Set `command_url` to a local Tesla command signer to enable charging
commands and wake requests. With a missing or invalid address, FTW keeps
reading and refuses all commands. Control remains experimental pending
a test on a car.

### easee_cloud 1.5.2: a charger FTW only reads is left alone

Core runs `driver_default_mode` at every driver start. The Easee driver then
paused the charger and set 0 A, and since 1.4.3 it re-sent 0 A each time the
limit rose. On a site with no loadpoint nothing lifts that order again, so
the owner's smart charging or the Easee app could not charge the car.

The stand-down now acts only after Core has ordered the charger in this run,
as in `zaptec_cloud` and `myenergi_zappi`. After an order it is unchanged.

### saj 1.4.1: the serial number and battery after a late start

FTW Core keys a device on its serial number, and its saved forecast receipt
holds it. The driver asked the identity block first in every poll and the
BMS block on every poll, both with three tries for the life of the process.
An inverter asleep at start-up, or held by another Modbus client, used up
those tries while answering nothing: the serial never reached Core, so its
forecast identity check stayed pending, and the battery was never reported.

Both blocks are now asked only in a poll whose live power block answered,
and the identity block last. After three misses on an inverter that does
answer, a register is asked again every five minutes instead of never. The
live power block is still asked on every poll.

### wallbox 1.1.1: the charger after a silent start

Every read went through a guard that left a register alone until restart
after three misses. A charger off or restarting when FTW started, or held
by another Modbus client, used up every try on its power register while
answering nothing, and the driver then sent nothing until FTW restarted it.

A miss now counts only in a poll where another read answered, and a
register that misses three times on a charger that does answer is asked
again every five minutes instead of never. The EV stream still goes out
only when power answered, and session energy and maximum current are left
out when they do not answer.

### sigenergy 1.2.1: the plant after a silent start, no zeros for missing values

Every read went through a guard that left a register alone until restart
after three misses. A plant that was off, restarting or held by another
Modbus client at start-up used up every try while answering nothing, and the
driver then sent PV and grid as 0 W until FTW restarted it. It never asked
the ESS again, so the battery stayed missing too. A PV or grid register that
did not answer was sent as zero.

A miss now counts only in a poll where another read answered, and a
register that misses three times on a plant that does answer is asked again
every five minutes instead of never. A field whose register did not answer
is left out. PV, battery and meter go out only when their power answered;
the battery limits and cell temperature are read once the ESS power
answers. Control is unchanged.

### solax 1.2.1: the inverter after a silent start, no invented zeros

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. A register that did not answer
was sent as zero, so a silent inverter looked like a site with no PV, an
idle battery at 0 % and no grid flow.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. A field whose register did not
answer is left out. PV goes out only when both strings (0 and 3) answered,
the battery only when 22 answered, the meter only when 70 answered. A
string the inverter refuses three times while other reads answer adds
nothing to the PV total, as before.

### sofar 2.2.1: the inverter after a silent start, no invented zeros

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. A register that did not answer
was sent as zero, so a silent inverter looked like a site with no PV, an
idle battery at 0 % and no grid flow.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. A field whose register did not
answer is left out. PV goes out only when 1414 answered, the battery only
when 1542 answered, the meter only when 530 answered.

### varta 1.1.3: the storage after a silent start, no zeros for missing values

Every read went through a guard that left a register alone until restart
after three misses. A unit that was off, restarting or held by another
Modbus client at start-up used up every try while answering nothing, and the
driver then sent only zeros until FTW restarted it. A register that did not
answer was sent as zero.

A miss now counts only in a poll where another read answered, and a
register that misses three times on a unit that does answer is asked again
every five minutes instead of never. A field whose register did not answer
is left out. The battery goes out only when its power answered, the meter
only when grid power answered.

### Nine template meters: the meter after a silent start, no zeros

abb_meter 1.0.7, acrel 1.0.5, carlo_gavazzi 1.0.6, chint 1.0.6, circutor
1.0.6, janitza 1.0.6, schneider_meter 1.0.6, siemens_pac 1.0.6 and socomec
1.0.5 share one template. Every read went through a guard that left a
register alone until restart after three misses. A meter that was off,
restarting or held by another Modbus client at start-up used up every try
while answering nothing, and the driver then sent nothing until FTW
restarted it. A register that did not answer went out as 0, and the float
meters sent NaN as 0 too.

A miss now counts only in a poll where another read answered, and a
register that misses three times on a meter that does answer is asked again
every five minutes instead of never. A field whose register did not answer,
or that holds NaN, is left out, and the meter goes out only when its total
power answered. chint no longer sends L2 and L3 power as 0, since it never
reads them. All nine leave the invented-number baseline.

### solis 2.2.2: the inverter after a silent start, no zeros for missing values

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent only zeros until FTW restarted it. A register that did not answer
was sent as zero.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. A field whose register did not
answer is left out. PV goes out only when its power answered, the battery
only when its power and direction answered, the meter only when its phase
powers answered. The serial is read last, once the inverter has answered in
that poll.

### deye 2.2.1: the inverter after a silent start, no made-up zeros

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. Register 0, which says whether
the battery side is HV or LV, was read at init only, so the same start left
an HV unit scaled as LV: PV power, battery power and battery voltage ten
times too low, and power writes ten times too large.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. Register 0 is read on each poll
until it answers. PV, battery and control wait for it; a unit that never
answers it is taken as LV after three misses, as before. Rated power read
after such a start now reaches control. A field whose register did not
answer is left out instead of sent as zero, and PV, battery and meter go
out only when their power register answered. Battery mode and the serial
are read only in a poll where the inverter has answered, the serial last.

### fronius_smart_meter 2.1.4: the meter after a silent start, no NaN as 0

Every read went through a guard that left a register alone until restart
after three misses. A Smart Meter that was off, restarting or held by
another Modbus client at start-up used up every try while answering
nothing, and the driver then sent nothing until FTW restarted it. A float
that held NaN or infinity, the SunSpec "not implemented" value, went out as
0, so a meter that did not implement total power reported a site in
balance. The float decoder also built the 32-bit word, which decodes every
float wrong where Lua integers are 32 bits; FTW was not affected.

A miss now counts only in a poll where another read answered, and a
register that misses three times on a meter that does answer is asked
again every five minutes instead of never. A field that holds NaN or
infinity is left out, and the meter goes out only when its total power
answered with a number. The decoder works on the 16-bit halves.

### growatt 2.2.3: the inverter and its battery after a silent start

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. The battery registers were among
them, so a hybrid inverter's battery would have looked absent, as on a
PV-only inverter.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. Whether a battery is there is
still decided on each poll from the values that answered, so a battery
that answers later is picked up.

### ferroamp_modbus 2.2.3: the EnergyHub after a silent start

Every read went through a guard that left a register alone until restart
after three misses. An EnergyHub that was off, restarting or held by another
Modbus client at start-up used up every try while answering nothing, and the
driver then sent nothing until FTW restarted it.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an EnergyHub that does answer is asked
again every five minutes instead of never. A reply counts only when every
word asked for came back. The meter and PV still go out only when their
power answered, and fields that did not answer are still left out.

### goodwe 2.3.2: the inverter and its grid meter after a silent start

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. The ARM firmware version at
35019, which says whether meter power sits at 36019 and up, was one of
those reads: once it had used up its tries no meter went out for the
session.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. The firmware version is asked
only after PV, battery or temperature has answered in the same poll, and a
version read that keeps failing is asked again every five minutes until
the meter can be read.

### kstar 1.3.1: the inverter and its grid meter after a silent start

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. The model code at 3045, which says
how many meter phases to read, was one of those reads: once it had used up
its tries the grid meter was never read for the session.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. The model is asked only after PV
or the battery block has answered in the same poll, so a silent poll uses
up nothing, and a model read that keeps failing is asked again every five
minutes until the meter can be read.

### alphaess 1.3.1: the inverter and its map after a silent start

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. The map check took the same three
misses on 0x074E as proof of firmware older than protocol V1.20, so it also
dropped the grid meter and PV strings 4 to 6 for the session.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. 0x074E is asked only after the
battery block or PV has answered in the same poll, so a silent poll decides
nothing, and the old map needs three misses from polls where the inverter
answered. On the old map 0x074E is still asked every five minutes, so an
inverter that refused it while booting moves to the current map once it
answers. PV goes out once the map is known, since on the current map
strings 1 to 3 alone leave out strings 4 to 6.

### solinteg 1.2.1: the inverter after a silent start, no zeros for missing values

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent only zeros until FTW restarted it. A register that did not answer
was sent as zero.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. A field whose register did not
answer is left out. PV goes out only when its power answered, the battery
only when its power block answered, the meter only when its power block
answered. Control is unchanged.

### schrack_ev 1.1.1: the charger and its model after a silent start

Every read went through a guard that left a register alone until restart
after three misses, and the model block was read first in each poll. A
charger, or its Modbus TCP to RTU gateway, that was off, restarting or held
by another client at start-up used up every try while answering nothing.
The driver then sent nothing and never set the model until FTW restarted it.

A miss now counts only in a poll where another read answered, and a
register that misses three times on a charger that does answer is asked
again every five minutes instead of never. The model is read last, once the
charger has answered in that poll. The ev stream still goes out only when
the order or the car state answered, and control is unchanged.

### victron 2.2.3: the GX after a silent start

Every read went through a guard that left a register alone until restart
after three misses. A GX booting or restarting when FTW started, or held by
another Modbus client, used up every try while answering nothing, and the
driver then sent nothing until FTW restarted it.

A miss now counts only in a poll where another read answered, and a
register that misses three times on a GX that does answer is asked again
every five minutes instead of never. A GX without DC-coupled MPPT or a
battery service still costs one refused read in sixty polls, not one in
every poll. PV, meter and battery go out as before.

### saj-emanager 0.1.3: device count, serial, phases and energy after a silent start

The summary block was asked on every poll, so power came back once the
controller answered. The device count, the serial slots, the phase block and
the energy counters went through a guard that left a block alone until
restart after three misses. A controller that was off, restarting or held by
another Modbus client at start-up used up every try, and the driver then
sent no serial, no phase values and no energy counters until FTW restarted
it. With no device count it also stopped dividing a summed phase voltage or
frequency, so a three-inverter plant could report 150 Hz.

A miss now counts only in a poll where another read answered, and a block
that misses three times on a controller that does answer is asked again
every five minutes instead of never. The device count is read once the
summary has answered, before the phase block it scales, and the serial
slots are read last.

### atmoce 1.1.2: the gateway after a silent start, no zeros for missing values

Every read went through a guard that left a register alone until restart
after three misses. A gateway that was off, restarting or held by another
Modbus client at start-up used up every try while answering nothing, and the
driver then sent only zeros until FTW restarted it. A register that did not
answer was sent as zero, and a battery status that did not answer read as
idle, so the battery went out as 0 W.

A miss now counts only in a poll where another read answered, and a
register that misses three times on a gateway that does answer is asked
again every five minutes instead of never. A field whose register did not
answer is left out. PV goes out only when its power answered, the battery
only when its power and status answered, the meter only when grid power
answered. Control is unchanged.

### solaredge 2.1.2: the inverter after a silent start, no unscaled values

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. A scale factor that did not
answer read as 0 and was accepted after five polls, so after such a start
every value went out unscaled. A register that did not answer was sent as
zero.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. A scale factor stays unknown
until it answers and is asked on each poll until then; a value without its
factor is left out. PV and meter go out only when their power answered. The
serial is read last, once the inverter has answered in that poll.

### sma 2.2.2: the inverter after a silent start, no made-up zeros

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. A register that did not answer
was sent as zero.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. A field whose register did not
answer is left out. PV and meter go out only when their power answered,
and the battery only when both its voltage and current did. SMA's NaN
still reads as 0, as before. The serial is read last, once the inverter
has answered in that poll.

### sma_pv 1.1.3: the inverter after a silent start, no made-up zeros

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. It also settled on the first poll
whether a meter is paired and which lifetime register to read, so the same
start left it without a meter, and on the fallback lifetime register, for
the whole run. A register that did not answer was sent as zero.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. The meter is decided on every
poll from register 30885, and the lifetime counter falls back to 30529 only
while 30513 answers NaN or has been given up. The release ceiling is
sampled in the first poll where PV power answered. A field whose register
did not answer is left out, and so is a heatsink temperature that answers
NaN. The serial is read last, once the inverter has answered in that poll.

### kostal 2.2.2: the inverter after a silent start, no made-up zeros

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. A register that did not answer
was sent as zero, and a scale factor that did not answer as 10^0, so its
value went out unscaled.

A miss now counts only in a poll where another read answered, and a
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. A value needs both its register
and its scale factor, and a factor of -32768 (not implemented) gives no
value. PV, battery and meter go out only when their power answered. The
serial is read last, once the inverter has answered in that poll.

### fronius 2.3.2: the inverter after a silent start

Every read went through a guard that left a register alone until restart
after three misses. An inverter asleep at start-up, or held by another
Modbus client, used up every try while answering nothing, and the driver
then sent nothing until FTW restarted it. The same start marked model 160
absent, so on a GEN24 with a battery the driver never found the battery and
took PV from model 113's DC power.

A miss now counts only in a poll where another read answered, so a silent
inverter uses up no tries and is read again on the first poll it answers. A
register that misses three times on an inverter that does answer is asked
again every five minutes instead of never. The serial is read last, once
the inverter has answered in that poll.

### keba 1.1.2: the charger after a silent start

Every register went through a guard that left it alone until restart after
three misses; only the phase currents were tried again, once a minute. A
charger that was off at start-up, or held by another Modbus client, used up
every try while answering nothing. Core reloads a driver with nothing left
to read only if an earlier read had succeeded, so the driver then sent
nothing until FTW restarted it.

A miss now counts only in a poll where another read answered, so a silent
charger uses up no tries and is read again on the first poll it answers. A
register that misses three times on a charger that does answer is asked
again every five minutes instead of never; the phase currents keep their
one-minute retry. The product code and serial are read only once the state
or cable register has answered in that poll.

### etrel 1.1.2: the charger after a silent start

The measurement block, the identity block and the device limit all went
through a guard that left a register alone until restart after three misses.
A charger that was off at start-up, or held by another Modbus client, used up
every try while answering nothing. Core reloads a driver with nothing left to
read only if an earlier read had succeeded, so the driver then sent nothing
until FTW restarted it, and never read the serial number Core keys the device
on.

The measurement block is now asked on every poll and never given up. The
device limit and the identity block are asked only in a poll where it
answered, the identity last. A register that misses three times on a charger
that does answer is asked again every five minutes instead of never.

### huawei 2.2.2: the inverter after a silent start, and no zeros

The driver read every register but the meter power (37113) through a guard
that left it alone until restart after three misses, and read the meter
last. An inverter asleep at start-up, or held by another Modbus client, used
up every try while answering nothing. The driver then sent PV 0 W and an
empty battery (0 W, SoC 0) next to a live meter until FTW restarted it, and
never read the serial number FTW Core keys the device on.

The meter power is now read first, on every poll; when it does not answer
the driver sends nothing and asks nothing else, as before. Every other
register is asked only once it has answered, the serial last. A register
that misses three times on an inverter that does answer is asked again every
five minutes instead of never. A field whose register did not answer is left
out rather than sent as 0: PV is sent only when its input power answered,
and the battery only when its power answered.

### ctek 0.3.5, ctek_v2 0.3.5, ctek_hybrid 0.3.4: the charger after a silent start

All three drivers sent every poll read, the telemetry block included, through
one guard that gave a register three tries and then left it alone until
restart. A charger that was off at start-up, or held by another Modbus
client, used up every try while answering nothing. The driver then sent
0 W, 0 A and 0 V for the rest of the process, and never read the serial
number FTW Core keys the device on.

The telemetry block is now asked on every poll and never given up; while it
is silent the driver sends nothing rather than zeros. The control block and
the serial are asked only in a poll where the charger answered (for
ctek_hybrid, over MQTT `em` or Modbus), the serial last. A register that
misses three times on a charger that does answer is asked again every five
minutes instead of never. All three leave `invented-number-baseline.json`.

### solaredge_pv 1.2.4: no MPPT reading from a register that did not answer

MPPT current and voltage live in SolarEdge's own block past Model 103 (scale
factors at 40123, strings at 40140 and 40160), and many inverters do not have
it. The driver sent 0 V and 0 A for a string whose register, or whose scale
factor, did not answer, which reads as a string producing nothing. After
three misses those registers were also never asked again until restart.

A value is now sent only when its register and its scale factor both
answered; otherwise the field and its metric are left out. Every register
that misses three times is asked again every five minutes, not only the
serial number, and a short reply counts as a miss.

### sungrow 1.7.2: the serial number and device type after a late start

FTW Core keys a device on its serial number, and its saved forecast receipt
holds it. The driver read the serial first in each poll and gave it three
tries for the life of the process. An inverter asleep at start-up, or held by
another Modbus client, used up those tries while answering nothing, so the
device stayed known only by its address and Core's forecast identity check
stayed pending. Device-type detection gave up the same way and stayed on
"unknown", so a hybrid's external meter was no longer named as one.

The serial is now read last in a poll, and only in one where another read
answered. After three misses on an inverter that does answer, it is asked
again every five minutes instead of never, and a reconnect starts its count
over like every other register's. Detection that gave up during an outage
gets one more try once the inverter answers again; it settles on "unknown"
in that same poll if register 4999 still gives nothing.

### garo_glb 0.1.0

New read-only driver for the GARO GLB and GLB+ wallbox over its local REST
API (`/servlet/rest/chargebox/status`, no credentials), contributed by
frekes (#355). It reports charging power, plug and charging state, session
energy and the configured current limit, plus charge current, charger
temperature and the lifetime energy counter as diagnostics. Power and
current are read only while the charger is CHARGING, since the GLB keeps
its last values after the car stops; `nrOfPhases` is not reported because a
GLB+ reads 1 while charging on three phases. Charge-current control is not
implemented. Tested by the contributor on a GLB+ (firmware 8.4) with FTW.

### solis_string 1.1.4

1.1.3 gave up on its power block (3004-3009) after three misses, like an
optional block, then sent 0 W until the driver restarted. An inverter that
went quiet for three polls, at night or while the link was down, would read
0 W from then on. An owner on an S5-GC20K found it in the code after two
outages, both right after an FTW restart.

The power block is now asked on every poll. While it is silent the driver
sends nothing, so FTW sees no reading rather than a false 0 W. The detail
blocks (3021, 3033, 3040) keep the three-try rule, are not asked while the
power block is silent, and get three fresh tries when it answers again. A
field whose register did not answer is left out, never sent as 0, so the
driver leaves `invented-number-baseline.json`. Field names, scales and
registers are unchanged.

### saj 1.4.0: the pack when the BMS block reads zero, and HS3

Some H2-family firmware leaves the whole BMS block at zero (BatNum =
BatOnline = Bat1SOC = 0) while a pack is fitted and running, so the driver
reported no battery at all. When the BMS block says "no pack" or does not
answer, the driver now asks the inverter's own DC side: a battery voltage at
0x4069 of at least 40 V counts as a pack (48 V is the lowest nominal pack on
this family; PV-only and AS2 read 0 V). Battery power still comes from
0x40A6, SoC from BatEnergyPercent (0x406F, 0.01 %), current from 0x406A and
temperature from 0x406E. The BMS current limits live in the block that reads
zero, so this path reports no available charge or discharge. A new metric
`saj_battery_from_inverter` says which path found the pack. With a working
BMS block nothing changes and 0x4069 is never read.

HS3 joins `tested_models`: it speaks the same map. Reading was checked on a
live HS3 on 2026-12-05 with this Lua under another host (EnergyWizard), not
on an FTW site: BMS block 0xA000..0xA00C all zero, inverter side 449.0 V,
0.02 A, BatEnergyPercent 77.80 % against 77.83 % in Home Assistant; PV and
battery power matched too. The H2 values in the driver comment (451.7 V,
-1.29 A, 10.2 %, -528 W) are from a second live site. Read-only; no control
changes.

### deye-svk 0.2.4

A Modbus read that fails returns `(nil, err)` without raising, so `pcall`
reports success with a nil table. `detect_hv`, `read_rated_w` and the serial
number read in `driver_init` indexed that table. `read_rated_w` also runs from
`driver_poll` while the rated power is unknown, so a site whose registers 20-21
did not answer raised a Lua error in every poll and never reported its
battery. All three reads now treat a nil table as a failed read: the model
stays LV, a missing serial number makes `driver_init` return false as
intended, and the rated power stays 0 and is asked for again with a growing
gap (1, 2, 4 ... polls, at most 720) rather than on every poll, so the failed
read does not count against each poll. Registers and
fields are unchanged.

Seen on one installation running this driver outside FTW (48 errors in 48
hours, every poll); fixed there by the same change and running since
2026-11-12. Covered by a harness test that fails on 0.2.3.

### heishamon 0.8.2

Add an optional `control: false` to the driver config. The driver then stays
read-only: the metrics still arrive, `DRIVER.controls` is empty, and
`driver_command` never publishes `Z1_Heat_Request_Temp`, so Home Assistant or
the pump's own controller keeps the heat curve offset. Without the option
nothing changes. `control` also accepts `0`, `"false"`, `"no"` and `"off"` for
configs that arrive as strings. Registers and fields are unchanged. Covered by
a harness test only; not yet checked on hardware.

### wiser_room 0.1.0

New read-only driver for one room of a Schneider Electric / Drayton Wiser
heating hub over its local HTTPS API, one instance per room, so FTW's
thermal twin gets each room's own heat input rather than one shared
figure. It reports air and floor temperature (both declared as
space-heat sensors), setpoint, demand, relay state, whether the
thermostat regulates on the floor, and, with the owner's `power_w`, an
estimated heat input that is 0 while the floor limit holds the output
off. The hub-wide view stays in `wiser_heat`.

### ctc_ecozenith 0.2.0

Optional estimates from the owner's own figures, all off without them. With
`compressor_input_w` at `compressor_rps` the driver reports `hp_power_w`
(compressor scaled by speed plus the immersion heaters it reads),
`hp_cop_estimate` from FTW's planner model, and `space_heat_w` and
`dhw_heat_w` split by the controller's status, with nothing emitted in a
state whose heat it cannot place. With `house_heat_w_per_k` and
`house_ref_c` it reports `house_heat_w` from the heating system's flow
temperature, the steadier signal for a house whose tank sits between the
compressor and the loops. Still read-only.

### lk_arc 0.1.1

A paired thermostat the gateway has not heard from since it started reads
temperature 0 with battery 255 and signal 127. The driver emitted that as
0.0 °C and a signal of 127 dBm; it now emits no temperature, humidity or
signal for it, and a real 0.0 °C with a battery and signal is still a
reading. Seen after gateway restarts on firmware 0.53.0 and 0.54.0.

### myuplink 1.2.5

Omit unavailable NIBE temperatures, including the raw `-32768` marker and
the converted `-3276.8` value. Skip missing or invalid readings without
substituting zero. Keep measured zero and valid negative readings.

### home_assistant_charger 0.1.0

New driver for any charger Home Assistant already reads and steers through
its own integration, such as a myenergi zappi, Easee, go-e or Wallbox. One
Home Assistant automation publishes the charger's power, cable, charging
state, session energy and the current it is set to give; a second one turns
FTW's order into the integration's own service calls. FTW holds no Home
Assistant token. docs/home-assistant-charger.md has both automations, for a
zappi and for a charger that takes a current.

An order becomes whole amps per phase, rounded down, never above the
charger's configured maximum or Core's caps, and a stop below 6 A. A charger
that only starts and stops, such as a zappi in Fast and Stopped, runs with
`on_off` and gets its full current only when the order is at least `max_a`
x 230 V per phase and the fuse caps allow `max_a`. While Core keeps ordering,
an order the charger has not taken is sent again after 30 s, three times at
most, then reported as stalled. A resume repeats an order at most 30 s old,
and otherwise starts at the least current the last cap allows. Stand-down
stops the charger and returns true once it reads back 0 A; release hands it
back only when FTW ordered it in this run. A reading Home Assistant took
more than 180 s ago is dropped. Control is on and `experimental`: it is
tested with the Lua harness and has not run against a charger.

### myenergi_zappi 0.1.0

New driver for the myenergi zappi through myenergi's cloud API, with the hub
serial and an API key from myaccount.myenergi.com. A zappi has no local API.
It reads power, cable, charging state, session energy and voltage every 15
seconds. The paths and fields come from the MIT-licensed pymyenergi, which
the Home Assistant integration uses.

myenergi's API sets a charge mode, not a current. FTW therefore starts the
zappi in Fast at its full current, `max_a`, only when Core's order is at
least `max_a` x 230 V per phase and the fuse caps allow `max_a`, and sets
Stopped otherwise. Give the loadpoint the steps 0 and `max_a` x 240 V x
phases. A resume repeats an order at most 30 s old, and otherwise starts
Fast only when the last cap allows it. Stand-down sets Stopped. Release acts
only when FTW ordered the zappi in this run, and hands back Eco or Eco+ when
the zappi was in one at the start, or `release_mode`.

The host has no MD5, so the driver carries one for the Digest sign-in. Its
arithmetic is checked against Python's hashlib on 32-bit Lua and on
gopher-lua v1.1.2, and against RFC 2617 for the Digest response. The driver
emits once the zappi's last report to myenergi has moved, and stops when it
stays the same for five minutes; that rests on the zappi reporting every few
minutes, which a field run must confirm. Control is on and `experimental`:
it has not run against a zappi.

### lk_arc 0.1.0

New read-only driver for the LK Systems LK Arc underfloor heating gateway
over Modbus TCP, from LK's published register list. Per zone it reports
room temperature, humidity, setpoint, override state, thermostat battery
and signal strength, and how many of the zone's actuators are open. Zones
are found from their thermostat address and re-checked every half hour;
the addresses themselves are never emitted.

A register that fails three polls in a row waits for that half-hourly scan.
A poll in which nothing answered, as when another client holds the
gateway's one connection, brings the scan forward to five polls, so the
readings come back within about five minutes.

It ran on one LK Arc gateway (software 0.53.0) with three zones: as a
configured FTW driver for ten minutes on 10 November 2026, and, the owner
reports, feeding zone 1 to FTW's heat shadow run for 11 days from 21
November (srcfl/ftw#2041). The status stays `experimental`. It is read-only
because FTW does not control underfloor zones yet.

### wiser_heat 0.1.0

New read-only driver for the Schneider Electric / Drayton Wiser heating hub
over its local HTTPS API. It reports each room's temperature, setpoint,
demand and output state, each floor thermostat's floor sensor temperature
and floor limits, each smoke alarm's temperature, and each heating channel's
demand and relay state, from one GET of `/data/domain/` per minute. The hub's secret is a
masked config value, and its self-signed certificate is pinned with
`tls_pin_sha256`. A floor thermostat's floor temperature is kept while its floor limit
holds the output off (`Output_Thermal_Limit`), and
`heating_actuator_<id>_floor_limit_active` says so.

A room with nothing assigned reports -32768 and a setpoint of -20.0 °C, and
neither is emitted. A device the hub shows as offline has its temperature
left out, since the hub would keep serving the last value.

A floor thermostat in a floor-control preset makes the room's temperature the
floor's, so `room_<id>_temp_is_floor` says whether a room temperature is floor
or air. Checked on a Renova CFMT 16 A in presets P8 and P6. The hub reports
the configured floor sensor type but cannot see the probe: a 15 kOhm probe
set as 10 kOhm read about 9 °C low. The driver logs the type when it changes.

A floor thermostat measures no power, so the owner can state its load per
actuator, as `rated_w` or as `area_m2` times `w_per_m2` (default 110 W/m²).
The driver then emits `heating_actuator_<id>_power_est_w`, the load times the
room's demand: the average draw over the relay's cycle. It is a metric, not a
power stream, so it never enters a measured site balance.

It ran in FTW on one Wiser Hub R gen 2 (firmware 4.50.4) with three Renova
CFMT floor thermostats, through `POST /api/drivers/test` on 10 and 11
November 2026, and the owner reports FTW's heat shadow run reading those
floors from 21 November (srcfl/ftw#2041). Radiator valves and room stats
were not seen, so the status stays `experimental`. Schneider publishes no
document for the local API. The setup text says what to do when the hub's
certificate changes and the pin refuses it. It is read-only because FTW does
not control Wiser rooms yet.

### ctc_ecozenith 0.1.0

New read-only driver for the CTC EcoZenith i250/i255 controller over Modbus
TCP (CTC's BMS register list). It reports outdoor, flow, flow setpoint, return, radiator,
heat-pump in/out and hot-water temperatures, compressor speed and status,
immersion heater power, and the heat curve's room setting, inclination and
adjustment. A room temperature is reported only when a room sensor is fitted.
The controller has no register for the compressor's electrical input, so the
driver reports no `hp_power_w`.

The controller does not answer an address it lacks; the request just times
out. The driver therefore reads only registers CTC lists for the i250. One
that stops answering for three polls is retried less and less often, at most
every 10 minutes, and never given up for good: the controller also refuses
reads while another client holds its connection.

It ran in FTW on one EcoZenith i255 (display software 2024-07-19) on 10 and
11 November 2026. The back-off is tested in the harness only, and nothing has
run on an i250, so the status stays `experimental`. It is read-only because
FTW does not control this pump yet.

### sonnen 2.1.0

The driver can set sonnenBatterie charge and discharge power. It needs FTW's
`host.http_put`: sonnen changes its operating mode only through
`PUT /api/v2/configurations`, and answers PATCH and POST there with 404.
Without that function, or without `capabilities.http.allow_write`, the
driver refuses commands and keeps reporting telemetry. On an FTW without
`host.http_put` it says so at start and writes nothing on any path.

- A battery command puts the unit in manual mode (`EM_OperatingMode` 1) and
  posts `/setpoint/charge/<W>` or `/discharge/<W>`, limited to the unit's
  `IC_InverterMaxPower_w` and an optional `max_power_w` set by the owner. If the
  unit has left manual mode, the driver enters it again once and retries.
- A manual setpoint holds until it is replaced. Without a battery command for
  60 s, the driver clears the setpoint and returns the unit to the automatic
  mode it ran before. That mode is self-consumption (2) or time-of-use (10).
  Default mode and `deinit` do the same and read the mode back. At start, the
  driver clears a manual setpoint other than 0 that a stopped FTW left
  behind. It leaves a manual mode with setpoint 0 alone, because that may be
  the owner's idle and moves no power. After three handovers the unit
  refuses, the unprompted paths stop writing; an unreachable unit does not
  count toward the three. A setpoint the unit takes afterwards re-arms them.
- Every control session starts with a confirmed `PUT`. `host.http_post` is
  not gated by `allow_write`, so without write access the driver posts
  nothing, even when the unit already reports manual mode.
- `{"error": ...}` replies, such as a wrong token's `Unauthorized`, are failed
  reads, not `w = 0`.
- Emits `control_power_w` and `control_power_observed_at` from
  `/latestdata` for control feedback. It emits `setpoint_w` only after the
  driver's own setpoint `POST` was confirmed in this session and a fresh read
  confirms manual mode. In the automatic modes `SetPoint_W` is the unit's
  own load-following target (1255 W was seen in self-consumption), not a
  command. In a manual mode the driver has not yet written, it is what the
  unit held before; the first poll after start reported -1622 and -942 W. A
  `/configurations` reply without `EM_OperatingMode` is a failed read, so no
  decision rests on a mode from an earlier read.

None of these safeguards runs when FTW itself is gone. The HIL gate for host
loss while the unit holds a manual setpoint is still open.

### ferroamp 2.2.0: the EnergyHub limit, measured delivery, power per ESO

The EnergyHub refuses a setpoint above its limit ("Max allowed power level is
18000.0 W.") and keeps its old one. On a three-ESO site an up-scaled 24 kW
charge was refused 972 times in a week and held the pack near 8.9 kW for half
an hour. The driver now learns the limit from the refusal, or takes it from
config `ehub_max_w`, and never sends more.

The same site showed that N_eso / N_active is a guess. With one ESO at its
limit (faultcode 520) the other two gave half the on-wire setpoint, not two
thirds, so the pack reached about 75% of target; a tapering unit still counted
as active left it at 82%. Core anchors its slew on measured battery power, so
the shortfall became a fixed gap. The driver now measures delivery: three
seconds after a command it moves the scale halfway towards on-wire /
delivered, and straight down on over-delivery. It starts from the
N_eso / N_active estimate, stays within [1, min(2.0, estimate x 1.5)], starts
only on a shortfall above 5% and forgets on a refused command, a direction
flip, idle or stale data. Multi-ESO sites also report `eso_<id>_w`,
`eso_<id>_soc` and `eso_<id>_faultcode`. The pplim commands are unchanged.

### solaredge_pv 1.2.3, solaredge_legacy 0.3.4: the serial number after a late start

FTW Core keys a device on its serial number, and its saved forecast receipt
holds it. Both drivers read the serial before the Model 103 block and, after
three misses, never again until restart. An inverter asleep at start-up, or
held by another Modbus client, used up those three chances while answering
nothing, so the device stayed known only by its address and Core's forecast
identity check stayed pending. In the field this held back a site's load
forecast for 12 hours and its load model for a week.

The serial is now read last in a poll, and only in one whose Model 103 block
answered, so a sleeping inverter costs it nothing. After three misses on a
device that does answer, the serial is asked again every five minutes rather
than never: one failed read in sixty polls while it keeps refusing. The first
answer reports it and clears the count. Reading it last means a timeout there
cannot make the host skip the poll's other reads during its reconnect
backoff. No other register's read changed.

### deye-svk 0.2.3

A poll where the SoC read fails left `bat_soc` nil, and the energy headroom
calculation then raised a Lua error when a battery capacity was set. The
headroom is now skipped for that poll, with the same guard the 50-125k-svk
drivers already use. Seen in the field in EnergyWizard, which runs this driver
(murre87/energywizard#215); not reproduced on hardware here.

### vag_vehicle 0.3.1

- Choose the newest measured telemetry point by timestamp, both when indexing
  duplicate keys/names and when selecting between candidate fields. An older
  row later in a portal dataset no longer hides a newer SoC reading.
- Log a VIN-masked dataset summary and bounded SoC candidate details, including
  discarded rows, selected row, fetch time and selection reason.
- Prefer valid timestamps over missing or invalid ones. Equal or unavailable
  timestamps retain the existing dataset-order fallback.

### easee_cloud 1.5.1

A charger with no car reports 0 W as a known reading again (#289). Since
1.4.2 a disconnect cleared TotalPower, and Easee's cloud records TotalPower
only when it changes, which needs a car. After every driver start with no
car, power stayed unknown until a car was plugged in, and FTW Core lost Home
use for those hours. Now, when a read the driver vouches for shows op_mode 1,
the `ev` sample carries 0 W with `control_power_available` and
`control_power_confirmed` set and op_mode's source time as
`control_power_observed_at`. Any TotalPower the cloud still holds from before
the disconnect is ignored, as before. Once a car is connected, TotalPower and
1.4.2's ordering checks apply as before.

### foxess_h3_smart 0.11.0, konja-261-svk 0.5.0: grid state

A hybrid inverter with a backup switch keeps the house on its battery when
the grid goes, and FTW had no way to know (srcfl/ftw#2125). Both drivers now
report `grid_state`, `"on_grid"` or `"off_grid"`, on the `inverter` stream,
from a vendor status they read in the same poll. No register read, write or
control path changed. FTW Core does not act on the field yet.

- foxess_h3_smart decodes bit 0 of Status 3, a 32-bit field at 39065..39066
  with the high word first (FoxESS Modbus definition V1.05.04.00), so the bit
  is in 39066. nathanmarlor/foxess_modbus#1314 measured that bit through two
  real outages and 27 short relay trips on a P3-5.0-SH, and reads it for the
  1K5 as well. It is not yet confirmed through a grid cut on a 1K5-HI, so both
  words also go to history as `foxess_status3_hi` and `foxess_status3_lo`.
  The status block is already read, so this adds no Modbus read. The driver
  emits the `inverter` stream for the first time, carrying only this field.
- konja-261-svk maps PCS 8063 from protocol V1.16: 4, grid-connected
  operation, is `on_grid`, and 3 is `off_grid`. Its other states leave the
  field out.

### New DRIVER field: `setup_hint`

A new owner adds an inverter, FTW cannot reach it, and nothing says that
Modbus TCP is off in the inverter. A driver may now say
what to switch on, in one sentence of the device's own menu words, as
`setup_hint` in its `DRIVER` table. FTW can show it on the device card and
when a connection test fails.

`make check` holds the field to what FTW Core can read: one double-quoted
string on one line, no double quote or backslash inside, one sentence ending
with a full stop, at most 140 characters. The signed channel copies it into
the header Core reads, as it does `ws_hosts`. A driver without a hint keeps
its published bytes. FTW Core ignores the field until it learns to read it.
See `spec/manifest-v2.md`.

### sungrow 1.7.1, huawei 2.2.1, fronius 2.3.1, sma 2.2.1, sma_pv 1.1.2, kostal 2.2.1, goodwe 2.3.1, solis 2.2.1, victron 2.2.2

Each inverter driver now carries a `setup_hint`, taken from the vendor's own
document:

- sungrow: the WiNet-S manual says port 502 for Modbus TCP is closed by
  default.
- huawei: Huawei's dongle guide sets Modbus TCP on the SDongle to "Enable
  (unrestricted)" in FusionSolar, with an installer account.
- fronius: Communication > Modbus, TCP server, port 502 or 1502 (Fronius
  GEN24 Modbus TCP & RTU manual).
- sma, sma_pv: Modbus TCP is off by default. An Installer turns it on under
  Device Parameters > External Communication > Modbus > TCP Server (SMA
  Modbus technical information).
- kostal: Settings > Modbus/SunSpec (TCP) > Activate Modbus, port 1502.
- goodwe: Modbus TCP needs a LAN module or a WiFi/LAN Kit-20 on a cable.
- solis: Modbus TCP needs an S2-WL-ST Wi-Fi/LAN logger, on port 502.
- victron: Settings > Integrations > Modbus TCP Server, or Settings >
  Services on older Venus OS.

No register or reading changed.

### goe 1.1.1, goe_http 1.1.1, keba 1.1.1, alfen 1.1.2, abb_terra 1.1.2, mennekes 1.1.2, etrel 1.1.1, ctek 0.3.4, ctek_v2 0.3.4, ctek_hybrid 0.3.3

Each charger driver now carries a `setup_hint`: Modbus or HTTP API v2 in
the go-e app, DIP switch DSW1.3 on the KEBA, Active Load Balancing in Alfen's
ACE Service Installer, Load Balance in ABB's TerraConfig app, Modbus TCP
Server on a Mennekes ECU, Modbus in the Etrel web interface, and
Automation > ModbusTCPEnable on a CTEK Chargestorm. The go-e, KEBA, Alfen,
ABB and Mennekes words come from the vendors' documents; the Etrel and CTEK
words come from the drivers' own notes. No register or command changed.

### nibe_local 1.2.2

`setup_hint`: menu 7.5.15 Local REST API on the heat pump, from NIBE's
installer manual. Nothing else changed.

### zap 3.2.1, remne_p1ib 0.1.1, esphome_dsmr 1.0.8

`setup_hint`: ask the grid company to open the meter's HAN/P1 port if it is
closed. Ellevio in Sweden and Fluvius in Belgium keep the port closed until
the customer asks. Nothing else changed.

### sonnen 2.0.4

Battery power has the site sign. sonnen reports `Pac_total_W` positive while
discharging and negative while charging; the driver passed it through, so
FTW showed every charge as a discharge and the reverse. It now negates the
value: charging is positive. On a sonnenBatterie with software 1.40.5 on
2026-11-13, in manual mode, a 500 W charge setpoint read back over six reads
as `Pac_total_W` -495 to -504 W, `SetPoint_W` -500 and `BatteryCharging`
true. `battery_pac_w` keeps the vendor's own sign. The driver stays
read-only. Verified on one unit and one firmware (1.40.5); other firmware
versions are unverified.

### tibber 1.1.3

A box set up from the UI could not open Tibber's live stream. After the
owner entered an API key, the driver logged `Tibber WS dial failed: ws:
capability not granted` and never read the meter (27 November 2026). Since
srcfl/ftw#1822, Core grants a driver's WebSocket only from `ws_hosts` in its
`DRIVER` table, for a config that grants HTTP, or from a
`capabilities.websocket` entry in the config. The UI writes no such entry,
and the driver declared no `ws_hosts`. It now declares
`ws_hosts = { "websocket-api.tibber.com" }`, so the HTTP grant the UI already
writes is enough, and the signed channel's copy carries it in its header. A
Core older than srcfl/ftw#1822 still needs the `capabilities.websocket`
entry. A new test fails any driver that opens a WebSocket to a host its
`ws_hosts` leaves out. Checked by the driver and channel tests; not yet run
against Tibber's servers.

### pixii 2.2.0

A Pixii can stop charging below 100 %. On one site its SoC held at 90 while
Core kept planning and ordering charge to 95 %, and the Pixii app showed
100 % (#175). The driver now reads the upper SoC limits Pixii documents on the
same scale as its SoC, SoCMax (40128) and SoCRsvMax (40130), and reports the
lower as `max_soc_fract`. A limit below 50 % is taken as a misread and left
out. Core plans and dispatches to it (srcfl/ftw#2083). The SoC is still
reported as read: Pixii does not document how its app maps it to 100 %. The
lower limits and the gross SoC with its safety limits (39915-39917, on a scale
Pixii does not relate to the SoC) go to history only, so a field check can
show which limit holds. An unimplemented SunSpec scale factor (0x8000) now
reads as no scaling instead of scaling every value to zero.

### pixii 2.1.10

Recognize battery calibration from Pixii's running-service register when
the SunSpec charge status is unsupported. Keep measurements live and
suspend FTW dispatch until calibration ends.

### teslamate_vehicle 0.2.2

TeslaMate's MQTT page now marks the `latitude` and `longitude` topics
deprecated in favour of `location`, a JSON object with `latitude` and
`longitude` (#278). Without a geofence, the driver uses the car's position
to work out how far it is from the site. It now reads `location` with
`host.json_decode` and still reads the old topics, so older TeslaMate
versions keep working. The newest message sets the position. A `location`
that is not JSON, lacks a key, or holds a value that is not a finite
number in range leaves the last position as it was, so a bad message never
moves the car or puts it at 0,0. The position still does not make the
charge level fresh, and the coordinates still stay in the driver.

### zaptec_cloud 0.3.0

First field test (Zaptec Go, 20 A main fuse, two one-phase cars) found
three faults that kept the car from charging:

- A one-phase order on an idle three-phase charger was divided over three
  phases, so anything up to 18 A came out below 6 A and was written as 0 A.
  When Core asks for one phase, the charger draws on none and its state is
  fresh, the driver now offers the charger's minimum, as a resume does. Once
  the car draws on one phase it gets its full one-phase current. A car seen
  on three phases never gets this start.
- The driver wrote 0 A on every stop and left it on the charger. The owner
  found "Max Current lower than Min Current" in the Zaptec portal, and
  neither the Zaptec app nor another load balancer could start the charger.
  The new `driver_release` puts back the maximum found before FTW's first
  write, or 32 A when that is unknown, and resumes a charger FTW paused.
  Core calls it when the owner removes or disables the driver
  (srcfl/ftw, paired PR); a restart still stands down at 0 A.
- Zaptec Cloud calls took longer than the host's 5 s. The driver asks for
  20 s per call with `host.set_command_timeout_s` and retries a request once
  after a server error or a lost connection.

The driver also reads the charger's own minimum (observation 511) and never
writes a positive current below it.

### easee_cloud 1.5.0

Expose the actual pilot current and its source/change timestamp separately
from the dynamic current setting. Record a fresh confirmation only when
that observation is accepted from REST or SignalR; a poll of other values
does not refresh the pilot. Reject unusable, future or expired pilot and
allocation evidence before it can explain a charging shortfall. Unchanged
pilot values may retain an old source timestamp when freshly confirmed.
Paired Core feedback changes distinguish a proven load-balancing limit
from an otherwise unexplained pilot limit (srcfl/ftw#1874).

### easee_cloud 1.4.5

Report when Easee's load balancing holds a start. While the car draws nothing
and the charger holds an order a car can start on, the driver reports
`current_limit_a` as the allocated current and `current_limited_by =
"load_balancer"` when that current is below 6 A. Evidence is the circuit
allocation on all three phases, or else a ReasonForNoCurrent that names the
Equalizer (10 or 28) in the charger's current state. Reason 78 is not
evidence: FTW writes that setting too. Easee support says the Equalizer
raises the current again up to 15 minutes after household use falls
(srcfl/ftw#1948); FTW Core waits that long before it reports a failed start.
A reason or charger state without a readable source time is not evidence.

### easee_cloud 1.4.4

Report the current Easee signals below FTW's order (observation 114, the
pilot), and attribute the limit to load balancing when the circuit
allocation (observations 70-72) supports it. Require a usable allocation on
all three phases when the active phase of a one-phase car is unknown.
ReasonForNoCurrent labels now follow Easee's enumeration table
(developer.easee.com/docs/enumerations). Power ordering is the one from
1.4.2 (#183).

### easee_cloud 1.4.3

The driver re-sends its current limit as a charger command. Easee puts the
limit back at its maximum when charging resumes (32 A reported, #225). The
settings write reaches the charger only when the cloud's stored value
changes, so re-sending the same order never undid that. On a 16 A fuse a
7 A order drew 16 A for about 10 s.

- 3 s after a resume or start, and after a phaseMode write, the order goes
  out as `set_dynamic_charger_current` with `minutes: 0`.
- When the charger reports a higher limit than ordered, or draws more than
  2 A over the order, the order is re-sent as a command, at most every 10 s.
- `minutes: 0` holds the limit until the next one, as Easee documents. A 0 A
  order goes out as a 0 A command too, the limit a pause sets.
- A failed re-send is retried every 10 s, not on every poll.
- When a lower order's settings write fails, re-sends use that lower order,
  not the earlier, higher one.

### easee_cloud 1.4.2

REST and SignalR compare TotalPower source times on the same UTC timeline.
Older readings and conflicting values at one instant cannot replace newer
power. A disconnect clears the power watermark. If the source clock moves
back, advancing readings on the lower timeline can restore telemetry after
30 seconds.

### victron_mqtt 1.2.1

The manifest declares `R/+/keepalive` in `mqtt_read_request_topics`, so the
keep-alive 1.2.0 sends can reach a GX from the signed channel. Before, the
channel's guard and FTW refused every publish from this read-only driver,
and the GX went quiet 60 s after the last keep-alive from anyone.

The channel's guard now lets the driver publish to that topic alone, with at
most 1 KiB of payload, and an FTW Core with srcfl/ftw#2071 allows six such
requests a minute. Every other publish is still refused. A read request is
not a write, so the driver still holds only `mqtt.subscribe`. The Lua source
is unchanged.

A Core without srcfl/ftw#2071 runs this version as it runs 1.2.0: it refuses
the keep-alive, the driver logs one warning and keeps reading, and the GX
publishes only while another client keeps it awake. Not yet checked on a
real GX.

### alphaess 1.3.0, kstar 1.3.0

Both drivers read the registers their vendor's own Modbus map gives
(srcfl/device-drivers#257). Earlier releases read addresses no source
supports, so their PV, battery and meter values were probably wrong. Each
stream now goes out only when its read answered, never as zeros. Written
from the sources in each manifest's `upstream_docs`. Not yet checked on
hardware.

- **alphaess 1.3.0** follows AlphaESS's parameter address table. Grid meter:
  total power at 0x0021 (S32, positive when drawing from the grid), phase A
  current at 0x0017, frequency at 0x001A. Battery: power at 0x0126, which
  AlphaESS counts positive when discharging, so the driver negates it;
  voltage at 0x0100 and SoC at 0x0102 (0.1 %). PV: the sum of the six string
  powers at 0x041F-0x0433, with string 1 voltage and current. Earlier
  releases read meter energy counters and voltages at 0x0010-0x0028 as PV,
  battery and meter values. The grid phase voltage is no longer sent: the
  sources disagree on its scale. 0x0111/0x0112 are still not used as live
  BMS limits. The meter and PV strings 4 to 6 are read only once 0x074E
  (Protocol Version, in the System info block V1.20 added) answers; firmware
  on the 2020 map (V1.17, meter at 0x0000-0x0019) gets PV strings 1 to 3
  and no meter.
- **kstar 1.3.0** reads KSTAR's input registers (function 04H) from 3000, as
  KSTAR's Hybrid Inverter Modbus V2.9.1 gives them for the KSE, BluE-S and
  E-series three-phase models: PV at 3000-3025, battery voltage, power and
  SoC at 3063-3066 (beside the temperatures it already read) and the grid
  meter at 3097-3108. KSTAR gives no signs; following ha-solarman, the
  meter power (positive when exporting) and the battery power (positive
  when discharging) are negated. The model at 3045 says whether the S and
  T phases exist; a code KSTAR's model table does not name sends no meter.
  Earlier releases read holding registers 10-54, which no source has.

In both drivers, battery voltage and SoC both 0 means no pack is connected,
so the battery stream is left out rather than sent as an empty pack.
Neither vendor map has a flag that says a grid meter is fitted, so with no
meter both drivers send whatever the meter registers hold: 0 W there cannot
be told from a balanced site.

### fronius 2.3.0

Battery power, voltage and SoC now come from the registers Fronius's GEN24
and Verto storage maps give them (register map bundle 1.2.7-2, float maps).
Not yet checked on hardware (srcfl/device-drivers#260).

- **Where the battery is.** Earlier releases read model 124 at fixed
  addresses that assume a model 160 with two inputs. With storage, Fronius's
  model 160 has two more, for the battery, so those reads landed inside
  model 160's battery blocks. The driver now reads model 160's header,
  learns its length, and finds model 124 directly after it.
- **Battery power** is the charge input's DC power minus the discharge
  input's (the last two blocks of model 160, "StCha" and "StDisCha"),
  positive when charging. Earlier releases took it from OutWRte and InWRte
  times WChaMax, which are rate setpoints and a rating, not a measurement.
- **Voltage** is the larger of the two inputs' DC voltage (before firmware
  1.31 only the active input carries it), and is left out when both read 0.
  **SoC** is model 124's ChaState with its scale factor.
- **No storage, no battery.** Model 124 exists only with storage. Without it
  the driver sends no battery, where earlier releases sent 0 W, 0 V and 0 %.
- **Floats.** The float decoder works on the 16-bit halves. It joined the
  words into one 32-bit number first, so on 32-bit Lua every float came out
  negative (FTW and Blixt L1 use 64-bit integers and were not affected). NaN
  and infinity are now left out instead of sent as 0.
- **Failed reads are left out.** PV is sent only when DC power answered, and
  each other PV field and metric only when its own read did. The MPPT values
  come from one read of model 160, with the scale factors that go with them.
  `fronius` leaves `invented-number-baseline.json` (10 to 0).
- **PV power with storage** is the sum of the MPPT blocks before the
  battery blocks, as evcc's GEN24 template reads it. Fronius's map does not
  say whether model 113's DC power includes the battery input, so a 3 kW
  discharge could have shown as 3 kW of sun. Model 113's DC power is used
  only where there is no battery input.
- **A battery fitted later is found.** While no storage model is known the
  driver looks for it again every five minutes, and at once when model
  160's length changes.
- **Not changed.** In the int+SF setting model 160 starts at 40254; the
  driver reads only the float maps, so it now sends no DC input or battery
  values there rather than wrong ones.

### ferroamp_modbus 2.2.2

A float that answers NaN or infinity is now left out instead of sent as 0
(docs/WRITING-A-DRIVER.md, "Never fabricate" and "Numbers"). The EnergyHub
uses them for "not present", and the decoder turned them into 0, so a NaN
grid power went out as a 0 W meter and a NaN SoC as an empty pack. The
same rule now covers a reply that is missing a word, also on the battery
reads, and a value that only becomes infinite after scaling, as float32's
largest value times 1000 does where Lua numbers are 32-bit floats. The
meter and PV readings still go out only with their power, and each
per-phase watt figure only with that phase's voltage and current. A real
0.0 is still a reading. Not yet checked on hardware.

### growatt 2.2.2

A failed read no longer becomes 0 (docs/WRITING-A-DRIVER.md, "Never
fabricate"). Up to 2.2.1 every PV, battery and meter value started at 0, so a
read that did not answer sent 0 W, 0 V or 0 % SoC. A 0 W meter looks like a
site in balance, a 0 % SoC like an empty pack.

- Each field comes only from a read that answered with every register asked
  for; metrics likewise.
- PV goes out only when its power (1-2) answers, and the meter only when its
  power (1015-1016) answers. So a failed power read also drops that
  stream's energy counter and its MPPT or phase values for that poll; the
  phase values still reach history as metrics.
- The battery follows "A hybrid inverter may have no battery": each field
  only from a read that answered, and the stream when what answered shows a
  battery. Its power needs both 1009 and 1011, since either alone is not the
  net.

This is the never-fabricate half of srcfl/device-drivers#263. Which
registers the meter should read is srcfl/device-drivers#271 and is not
changed here. growatt leaves `drivers/tests/invented-number-baseline.json`.
Not yet checked on hardware.

### victron 2.2.1, ferroamp_modbus 2.2.1

A failed read no longer sends 0 on the meter and PV streams
(docs/WRITING-A-DRIVER.md, "Never fabricate"). A 0 W meter reading looks
like a site in balance. Each field now comes only from a register that
answered, and each stream only from its power read. 2.2.0 did the same for
the battery.

- **victron 2.2.1** sends the meter reading only when the grid power read
  (820-822) answers. PV is the sum of the AC-coupled (808-810) and
  DC-coupled (850) parts that answered; with neither, there is no PV
  reading. So a one-off failure of the AC-coupled read (808) while 850
  answers sends a PV figure without the AC-coupled part until the next
  poll. That is the cost of serving a GX that has only one of the two.
- **ferroamp_modbus 2.2.1** sends the meter reading only when the grid
  power (3100) answers, and the PV reading only when the solar power (5100)
  answers. Frequency, voltages, currents and energy counters are left out
  when their read fails; per-phase watts need both voltage and current. A
  reply with fewer registers than asked for counts as failed, since the
  missing word decoded as 0. Fields that did answer still go to history as
  metrics.

Both drivers leave `drivers/tests/invented-number-baseline.json`. Not yet
checked on hardware.

### victron_mqtt 1.2.0

Venus OS publishes MQTT values only while some client sends a keep-alive to
`R/<portal ID>/keepalive` (victronenergy/dbus-flashmq README). The driver
sent none, so on a GX with no other MQTT client its values stopped after
60 s. It now sends one itself.

- The driver learns the portal ID from the topics it receives.
  dbus-flashmq publishes `N/<portal ID>/system/0/Serial` retained, so it
  arrives as soon as the driver subscribes. When that topic names another
  portal ID, the driver follows the new GX, forgets the old one's values and
  asks the new one for all of them.
- A keep-alive goes out every 30 s, the interval in Victron's example, also
  on polls that bring no messages. Victron suggests the
  `suppress-republish` option on the timer; the driver uses it, and sends an
  empty payload, which asks for a full republish, at first, when the GX
  speaks again after 60 s of silence, and every 120 s.
- A full republish resends every value the GX has and ends with
  `N/<portal ID>/full_publish_completed`. The system's SoC, voltage,
  current and battery temperature are now left out once a full republish
  has not resent them, so a value whose device left while the driver was
  not listening no longer stays forever. A value counts as resent when it
  arrived within two polls or 5 s before the completion, so a republish
  that straddles a poll on a host polling every 5 s or slower is not
  misread. Without a completed full republish they behave as before.
- FTW refuses `host.mqtt_publish` from a driver it runs read-only, which is
  how it runs a `control: false` driver installed from the signed channel.
  The driver then logs one warning, keeps reading, and tries again every
  30 s; the GX publishes only while another client keeps it awake, as
  before.

Not yet checked on a real GX.

### victron_mqtt 1.1.1

Battery power had the wrong sign: a charging battery showed as discharging
and the reverse. Victron's D-Bus documentation gives battery power as
"positive when charged, negative when discharged", and dbus-systemcalc-py
copies that value into `system/0/Dc/Battery/Power`, the topic this driver
reads. That is already the site convention, but the driver negated it. It
now passes it through, as `victron` does with the same value at Modbus
register 842. Battery current was already passed through unchanged. The
driver is read-only, so no command went the wrong way.

Not yet measured on a real GX. An owner can check it: while the battery
charges and its SoC rises, the battery `W` in FTW should be positive; while
it discharges, negative.

### growatt 2.2.1

`battery.w` had the wrong sign: a charging battery showed as discharging and
the reverse. Growatt's Modbus RTU Protocol II V1.39 puts discharge power
(Pdischarge1) at 1009-1010 and charge power (Pcharge1) at 1011-1012, and
Growatt-Local-Modbus maps them the same way. The driver read them the other
way round. It now reads them as the protocol says, so charge is positive.
The driver is read-only, so no command went the wrong way. Not yet checked
on hardware: on a Growatt, `battery.w` should be positive while the SoC
rises.

### goodwe 2.3.0

The driver now reads PV, battery and meter values from the registers in
GoodWe's own map, "Modbus Protocol Hybrid for Energy Storage Inverters"
(2 February 2024). evcc's goodwe-hybrid template and the goodwe library read
the same registers and give the signs (srcfl/device-drivers#264). Not yet
checked on hardware.

- **Battery.** Power is the S32 at 35182-35183, voltage 35180, current
  35181, SoC 37007 from the BMS block. GoodWe counts discharge as positive,
  so the driver turns power and current round. Earlier releases read power
  from 35180 (the battery voltage), voltage and current from 35178/35179
  (the BUS and NBUS voltages) and SoC from 35182. SoC is sent only while
  the BMS talks to the inverter (37011), like the other BMS figures. When
  35184 says there is no battery, no battery stream goes out.
- **PV.** Power is the sum of the four MPPT powers (U32 W at 35105, 35109,
  35113, 35117). Earlier releases read PV1 power alone and scaled it by 0.1.
  PV2 voltage and current are 35107/35108, not 35109/35110. Grid frequency
  is 35123, not 35113 (PV3 power).
- **Meter.** The meter comes from the meter block: total power 36025, power
  per phase 36019/36021/36023 (S32), frequency 36014, energy sold and bought
  36015/36017 (float32 Wh), and voltage and current per phase 36052-36057.
  GoodWe counts export as positive; the driver turns it round. Earlier
  releases read the inverter's own phase registers at 35121-35141 and the
  energy counters at 35195/35199, which are inverter counters at best and,
  for 35199, a daily value. No meter is sent while 36004 says the inverter
  does not hear its meter.
- **Never fabricate.** A read that fails is left out, never sent as 0. The
  driver is clean in `invented-number-baseline.json` (was 23 fields).
- **Old firmware.** GoodWe's map puts meter power at 36019-36041 only
  above ARM firmware version 9 (35019, read once), and at 36005-36008
  before that. No source gives the sign of the old registers, so on ARM 9
  or older, or while the version is unknown, no meter is sent rather than
  a 0 W one.
- **No-value sentinels.** A PV power or PV energy of 0xFFFFFFFF (as evcc
  reads them) is left out, and an MPPT without a value adds nothing to PV
  power. A SoC above 100 % (0xFFFF) is left out.
- **Tests.** `test_goodwe_map.py` encodes the map. The four Lua files under
  `drivers/tests/lua_harness/` for the `community-v1` and `gw8kn-et-hk3000`
  profiles are removed: no test ran them, and the driver lost those
  profiles in #27. So is the `THIRD_PARTY_NOTICES.md` entry for the
  `gw8kn-et-hk3000` profile, since no file derives from it any more.

### goodwe 2.2.0, solis 2.2.0, sofar 2.2.0, solax 1.2.0, saj 1.3.0, growatt 2.2.0, solinteg 1.2.0

These drivers report what the battery can do now, where the device says so
(docs/WRITING-A-DRIVER.md, "What a battery can do now"). A limit in amps
becomes `available_charge_W` or `available_discharge_W` only with a battery
voltage from the same poll. A temperature outside -40 to 100 °C or a power
outside 0 to 100 kW is dropped. A read that fails is left out, never sent as
0. Temperatures and limits also go to history as metrics. Written from the
sources in each manifest's `upstream_docs`. Not yet checked on hardware.

- **goodwe 2.2.0** reads GoodWe's BMS block (37000-37023) while 35184 says a
  battery is connected, and uses it only while 37011 names a BMS protocol
  (not 0 or 0x11F, "no direct communication"): pack temperature (37003), the
  BMS's charge and discharge current limits (37004, 37005) and the cell
  temperature extremes.
  The limits are multiplied by the battery 1 voltage at 35180. The heat sink
  temperature (35176) goes to `inverter_temp_c`. Earlier releases sent
  register 35183 as the battery temperature, and 0 °C when it failed; in
  GoodWe's map 35183 is the low word of battery power. GoodWe's map also
  disagrees with the driver's other battery, PV and meter reads (35178 is the
  BUS voltage, for example; srcfl/device-drivers#264). This release leaves
  those reads as they were.
- **solis 2.2.0** reports the BMS charge and discharge current limits (33143,
  33144, "From BMS" in Solis's map) times the battery voltage at 33133, only
  while the battery model (33160) names a battery maker, not "no battery",
  "User define", lead-acid or a generic battery. 33096 is Solis's lead-acid
  battery probe, not a BMS value, and reads 200.2 °C when no probe is
  fitted; that value is now dropped. The battery and inverter temperatures
  are no longer sent as 0 when their reads fail.
- **sofar 2.2.0** sends the battery temperature (0x0607) only when it
  answered and the pack reports a voltage, and the heat sink temperature
  (0x041A) as `inverter_temp_c`. Sofar's map has no live BMS limit, so the
  driver sends no `available_*` figures.
- **solax 1.2.0** reports the BMS charge and discharge max current (0x0024,
  0x0025, "real time" in SolaX's V3.28 map) times the battery voltage at
  0x0014, and the radiator temperature (0x0008) as `inverter_temp_c`. The
  battery temperature (0x0018) is whole degrees: earlier releases scaled it
  by 0.1, so 25 °C showed as 2.5 °C.
- **saj 1.3.0** reports the current limits at 0xA036 (discharge) and 0xA037
  (charge) in the BMS block, times the battery 1 voltage. The community map
  names them but does not say they are live; that is unconfirmed. The heat
  sink temperature (0x4010) goes to `inverter_temp_c`.
- **growatt 2.2.0** reports the BMS's max and min cell temperature (1114,
  1115) and the inverter temperature (93). Growatt's one BMS current figure
  (1090) covers both directions and has no documented unit, so the driver
  sends no `available_*` figures. Growatt's protocol puts discharge power at
  1009 and charge power at 1011, the other way round from this driver, so
  `battery.w` has the wrong sign. This release does not change that.
- **solinteg 1.2.0** reports the max and min cell temperature (33009, 33011)
  and sends the inverter temperature (11032) as `inverter_temp_c`. The pack
  temperature needs a pack voltage in the same poll. No source settles where
  a live charge or discharge limit is, so the driver sends no `available_*`
  figures.

### huawei 2.2.0

The battery says what it may charge and discharge at now. The driver reads
37046 and 37048, "[Energy storage] Maximum charge/discharge power" (U32, W),
and sends them as `available_charge_W` and `available_discharge_W`, with the
history metrics `battery_available_charge_w` and
`battery_available_discharge_w`. Huawei defines each as the smaller of the
inverter's and the battery's capability and keeps the rated power apart
(37007/37009). These values are not shown to be live on hardware: Huawei
does not say they follow the BMS, and no one has seen them move. If a site
shows them flat while the battery is held back, they are a rating.

The battery's temperature and limits are read only once energy storage
unit 1 reports a rated charge or discharge power above 0 (37007/37009). A
SUN2000 with no LUNA2000 may answer the battery registers with 0, and 0 W
would read as "may not charge now". Only unit 1 is read, as for power and
SoC; a second unit is not.

The battery temperature (37022) and the inverter temperature (32087) are
left out when the read fails, or when the value is outside -40 to 100 °C.
Earlier releases sent 0 °C, which looks like a cold battery. Per-pack
temperatures (38452 to 38463) are documented but not read, since Huawei does
not say what an empty pack slot answers. Not yet checked on hardware.

FTW's bundled copy does not move with this commit. Bump the pin and run
`scripts/sync-bundled-drivers.sh`.

### sma 2.2.0

The battery temperature (30849) and the inverter temperature (30953) are
left out when the read fails, when SMA answers NaN, or when the value is
outside -40 to 100 °C. Earlier releases sent 0 °C. SMA documents no live
charge or discharge limit for these devices: 40189/40191 sit with the
device's ratings, so nothing is sent as `available_*`. Not yet checked on
hardware.

FTW's bundled copy does not move with this commit. Bump the pin and run
`scripts/sync-bundled-drivers.sh`.

### fronius 2.2.0

The inverter temperature comes from TmpCab, the cabinet temperature at
address 40109. Earlier releases read 40111, which is TmpSnk; Fronius marks
it "not supported" on GEN24, Tauro and Verto, so it answered NaN and the
driver sent 0 °C. A failed read, NaN or a value outside -40 to 100 °C is now
left out of `temp_c` and `inverter_temp_c`. Fronius documents no battery
temperature and no live charge or discharge limit over Modbus, so none is
sent. Not yet checked on hardware.

FTW's bundled copy does not move with this commit. Bump the pin and run
`scripts/sync-bundled-drivers.sh`.

### kostal 2.2.0

The battery reports its temperature and what it may charge and discharge at
now, from KOSTAL's own registers: `temperature_C` from 0xD6 (214), and
`available_charge_W` / `available_discharge_W` from 0x434/0x436
(1076/1078), "Maximum charge/discharge power limit (read-out from battery)".
Each is a Float in the word order KOSTAL's byte-order register (0x05)
reports. The values are read only once that register has answered and the
battery type (0x24C) shows a battery, and each also goes to history
(`battery_temp_c`, `battery_available_charge_w`,
`battery_available_discharge_w`). The inverter temperature is left out when
its value or scale factor does not answer, instead of being sent as 0 °C.
Not yet checked on hardware.

FTW's bundled copy does not move with this commit. Bump the pin and run
`scripts/sync-bundled-drivers.sh`.

### sigenergy 1.2.0

The battery reports what the plant may charge and discharge at now, from
30047 and 30049, "[ESS] Available max charging/discharging power" (Sigenergy
Modbus Protocol V2.9), and its average cell temperature from 30286, as
`available_charge_W`, `available_discharge_W` and `temperature_C`, with the
matching history metrics. They are read only when the ESS answered that
poll, so a PV-only plant is not asked. 30286 is new in V2.9; older firmware
that does not answer it is left alone after three tries. Not yet checked on
hardware.

### 50-125k-svk 0.2.5, 50-125k-svk-slew 0.1.14

With control on, a failed battery-power read (34755) made the self-heal
check raise: `math.abs(nil)` in 50-125k-svk and `nil - committed` in the
slew driver. The whole poll failed, so one missed read cost all telemetry
for that poll. The check now skips a poll with no battery reading and
starts its count of disagreeing polls again. With a reading, the self-heal
works as before. 50-125k-svk-ac-slew already checked its AC reading and is
unchanged. Not yet checked on hardware.

### deye 2.2.0, foxess_h3_smart 0.10.0, alphaess 1.2.0, kstar 1.2.0

These drivers now report what the battery can do now, so Core can tell a
battery held back by its BMS from one that is out of control. See "What a
battery can do now" in `docs/WRITING-A-DRIVER.md` (#250). A value that fails to
read, or falls outside -40 to 100 °C or 0 to 100 kW, is left out. None of
this is checked on hardware yet.

- **deye**: on three-phase hybrids (device type 0x0005, 0x0500 or 0x0006)
  whose battery runs on its BMS (register 111 = 1), the BMS charge and
  discharge current limits (212, 213) go out as `available_charge_W` and
  `available_discharge_W`, at the battery voltage read in the same poll.
  The heatsink temperature (541) now takes off Deye's offset of 1000;
  earlier releases reported it 100 °C too high. A failed battery or
  heatsink temperature read is left out; earlier releases sent 0 °C.
- **foxess_h3_smart**: register 46018 goes out as `available_charge_W` when
  it reads above 0. A 0 is left out, since this unit reads 0 while an idle
  pack still charges when asked. No discharge limit is documented for this
  map. The cell temperature range (37617, 37618) goes to history every
  sixth poll.
- **alphaess**: the lowest and highest cell temperature (0x010D, 0x0110) go
  to history. Two open maps place the battery and grid meter elsewhere than
  the driver's other reads assume; that needs its own check.
- **kstar**: the battery temperature (input 3067) goes out as
  `temperature_C`, and the inverter radiator temperature (input 3055) to
  history. As for alphaess, KSTAR's own map does not match the driver's
  other reads.

### sungrow 1.7.0

The battery now says what it can do now, so FTW Core can tell a device
limit from lost control (docs/WRITING-A-DRIVER.md, "What a battery can do
now"). On one SH-RT with an SBR096 pack, forced discharge stayed at 21.6 to
23.1 A DC whatever the order, and 14 times in 30 days the inverter went to
standby and then startup for 2 to 9 minutes while an order stood.

- `temperature_C`: the pack temperature, documented register 13025 (host
  13024), S16 × 0.1 °C.
- `available_charge_W` and `available_discharge_W`: the BMS's max charge and
  discharge current, documented 5635 and 5636 (host 5634 and 5635), times the
  battery voltage read in the same poll. Whether 5635 and 5636 follow the
  BMS live is unconfirmed on hardware: Sungrow does not say whether they
  move with temperature and charge level.
- `device_state`: `"standby"` or `"starting"` while the running state
  (documented 13000) says so. The values come from Appendix 2 of Sungrow's
  protocol V1.1.9 and are matched whole, not as bits. The owner's box
  confirms the low codes: in all 14 episodes the state went 0x0800 (forced
  mode), 0x0008, 0x0020, 0x0800, and 0x0010 showed in 3 of them.

The same values go to `battery_temp_c`, `battery_charge_limit_a`,
`battery_discharge_limit_a`, `battery_available_charge_w` and
`battery_available_discharge_w`. Two reads join the full poll every five
seconds; fast polls carry the last values only while the battery read
succeeds. A failed read leaves its field out. A temperature outside -40 to
100 °C, a current above 1000 A and a power above 100 kW are dropped, which
also drops Sungrow's "not available" values. No `available_import_W`:
Sungrow's protocol has no register for it. No control, write or command
changed. Not yet checked on hardware.

FTW's bundled copy does not move with this commit. Bump the pin and run
`scripts/sync-bundled-drivers.sh`.

### victron_mqtt 1.1.0

The driver reports what the battery's BMS allows now, so FTW can tell a
battery at its limit from one out of control.

- `available_charge_W` and `available_discharge_W` are the BMS's charge and
  discharge current limits (CCL and DCL, `/Info/MaxChargeCurrent` and
  `/Info/MaxDischargeCurrent` on the battery service) times the voltage the
  same BMS reports. A DCL of 0 sends 0 W: the BMS allows no discharge now.
  Without that voltage the watts are left out.
- With more than one battery service, the driver uses the BMS the GX names in
  `system/0/ActiveBmsInstance`. Until the GX names one, it uses the only
  service that sent a limit, and none when two or more did.
- New metrics: `battery_temp_c`, `battery_charge_limit_a`,
  `battery_discharge_limit_a`, `battery_available_charge_w`,
  `battery_available_discharge_w`, `battery_cell_temp_min_c` and
  `battery_cell_temp_max_c`.
- SoC, voltage, current and temperature stay out until the GX sends them.
  They used to start at 0, so a GX that sent only power showed an empty pack
  at 0 °C. A `{"value": null}` or an empty payload now clears a value instead
  of keeping the last one.
- A temperature outside -40 to 100 °C and a limit outside 0 to 100 kW are
  dropped.
- Venus sends a value only when it changes, so a quiet topic is not a stale
  one. The watts need the BMS's voltage from the last 60 s. The BMS's limits
  and cell temperatures count only while that BMS has sent something in the
  last 60 s. When nothing at all arrives for 60 s, the driver forgets every
  battery value, since a null sent meanwhile is lost. A tighter bound per
  value would need a keep-alive that asks for a full republish; the driver
  sends none.

Victron says some BMS makes send fixed limits and others dynamic ones, and
does not say how often they change. Not yet checked on hardware.

### victron 2.2.0

Register 844 on the GX system service is the battery state (0 idle,
1 charging, 2 discharging), not a temperature. The driver read it as 0.1 °C
and reported a battery at 0.0 to 0.2 °C. It now reports no battery
temperature, because the system service has none. A battery read that fails
now sends no battery reading and no battery metrics, where it sent 0 V, 0 A,
0 W and 0 % SoC.

The BMS's own current limits and cell temperatures are on the battery
service, which the GX serves on another unit ID. This driver reads one unit
ID and the host cannot read a second, so it cannot report them;
`victron_mqtt` does. Not yet checked on hardware.

### ferroamp_modbus 2.2.0

A battery register that does not answer now leaves its field out instead of
sending 0. The driver sends whatever answered, and no battery reading when
nothing did. Ferroamp's
Modbus map (Revision D) has no battery temperature and no live limit, so the
driver reports nothing new.

The float decoder now works on 16-bit halves. On a host with 32-bit Lua
integers it decoded every float wrong; FTW and Blixt L1 were not affected.
Not yet checked on hardware.

### zap 3.2.0

- The battery temperature now comes only from the battery's `temperature_C`
  in Zap data model 2.7.0, which the Zap firmware defines as the cell or pack
  temperature. Older firmware sent `heatsink_C` instead. That held the
  battery's temperature on some profiles but Pixii's cabinet and Ferroamp's
  converter temperature on others, so the driver no longer reports it as the
  battery's.
- New metric `inverter_temp_c` from the inverter DER's `temperature_C`.
- A temperature outside -40 to 100 °C is dropped.
- Zap's battery `upper_limit_W` and `lower_limit_W` are not reported as
  available power: the Zap works them out from ratings, PV output and the SoC
  window.

Not yet checked on hardware.

### 50-125k-svk 0.3.0, 50-125k-svk-slew 0.2.0, 50-125k-svk-ac-slew 0.3.0

The three Solis 50-125 kW drivers stop resending old limits and send them
to history, so Core can tell a device limit from lost control.

- `available_charge_W` and `available_discharge_W` on `battery`, and
  `available_import_W` and `available_export_W` on `inverter`, keep their
  source: the parallel-system figure (25012-25019) first, then this unit's
  (25004-25011), read about every 60 s as before. A value is held until the
  next read. A read that fails now clears it; earlier versions sent the last
  values again for as long as the block stayed silent.
- A power above 1000 kW, such as the 0xFFFFFFFF not-present value, is left
  out. 0 W is kept: it means the device does not allow that direction now.
- `temperature_C` on `battery`: the middle of the lowest and highest cell
  temperature (34350/34351, 0.1 °C), read on the same poll as the limits.
  That is two small reads a minute more on the bus.
- Metrics `battery_available_charge_w`, `battery_available_discharge_w`,
  `battery_temp_c`, `battery_cell_temp_min_c`, `battery_cell_temp_max_c`
  and `inverter_temp_c` (33093) on each read.
- A temperature outside -40 to 100 °C (inverter: -40 to 150 °C) is left
  out, and so is a failed temperature read.
- A SoC that did not answer is left out instead of sent as 0 %, and so is
  the energy headroom without a SoC or a configured capacity.

This unit's own registers exist and would match `battery.W` more closely,
but switching to them is a decision for the Solis site owners. The
temperature addresses come from the full Blixt Solis driver, which cites
Solis documents we could not read. The vendor's notes do not say outright
that 25004-25019 are live limits. Control, slew and writes are unchanged.
Not yet checked on hardware.

### konja-261-svk 0.4.0

The driver reports what the battery can do now from the BMS and PCS blocks
it already reads, with no new reads.

- `temperature_C`, `available_charge_W` and `available_discharge_W` come from
  this poll's BMS block. A failed BMS read now leaves them out; earlier
  versions sent the last limits again.
- Metrics `battery_temp_c`, `battery_available_charge_w`,
  `battery_available_discharge_w` and `inverter_temp_c` (PCS IGBT, 8059),
  once every 10 s rather than at the 20 Hz poll.
- A battery temperature outside -40 to 100 °C, an IGBT temperature outside
  -40 to 150 °C or a power above 1000 kW is left out.
- Battery `W` is left out when the PCS did not answer, instead of 0 W. A SoC
  that never answered is left out instead of 0 %, and so is the energy
  headroom without a SoC or a configured capacity.

The workbook rows quoted in the driver do not say outright that the BMS
powers (2758-2761) are live. Control, slew and writes are unchanged. Not yet
checked on hardware.

### hardybarth 1.1.1

A Salia station FTW left on now stops when the car leaves, as eCB1 already
did. When a poll shows no car and FTW's last write left a limit above 0 A,
the driver sets `grid_current_limit` to 0 once, so the next car waits for
FTW. A refused stop is tried again at most once a minute. A station FTW
never set is left alone. Not yet checked on hardware.

### goe 1.1.0

The driver controls the charger and reads the registers go-e documents. It
reports as a charger (`ev`), so FTW can use it as a loadpoint.

- Earlier releases read holding registers 0 to 15. go-e's Modbus map for API
  v2 firmware has nothing there. The driver now reads the car state (input
  100), voltage, current and power (input 107 to 121), energy (input 128 and
  132) and the owner's maximum current (holding 211).
- An order becomes whole amps per phase, rounded down, and goes to
  AMPERE_VOLATILE (299) with function 16. go-e does not save that register to
  EEPROM. Start and stop go to FORCE_STATE (337), which needs firmware 55.6 or
  later.
- The current never exceeds Core's `max_amps_per_phase` or
  `cap_amps_per_phase`, the owner's maximum or 32 A. Below 6 A the driver
  stops the charger and never rounds up.
- The driver writes only registers that differ from the charger's last report.
  A setpoint it could not read back counts as unknown and is written again.
- An order divides by one phase only when the installation is one-phase
  (`phases: 1`) and the car is not measured on more, or Core asks for `1p`
  and the car is measured on exactly one. An idle charger counts as
  three-phase, so a three-phase car never gets a one-phase sum.
- A resume carries no order from Core. It uses the last order if that is at
  most 30 s old, else the minimum, and never more than Core's last cap. With
  no room for the minimum it does not start and returns false.
- FORCE_STATE=2 forces charging past the charger's RFID check and schedules.
  When a car leaves and FTW left the charger on, the driver stops it once,
  so the next car waits for FTW.
- Default mode stops the charger, but only after FTW has written to it in
  this run, since Core runs it at every start. It returns true only when the
  charger took the stop. A refused stop returns false and is tried again at
  most once a minute.
- A stop stays on the charger, as with Zaptec and Easee. The owner sets the
  charger back to neutral in the go-e app.

Written from go-e's documentation. Not yet checked on hardware.

### goe_http 1.1.0

The driver controls the charger through go-e's HTTP API v2 and reports as a
charger (`ev`).

- An order becomes whole amps per phase, rounded down. The driver writes
  `amp`, and `frc=2` only once the charger confirmed `amp`; `frc=1` stops. A
  key the charger does not confirm with `true` fails the command. go-e takes
  these writes as GET requests.
- The current never exceeds Core's caps, the owner's `ama` or the unit's
  rating (`var`). Below `mca` (at least 6 A) the driver stops the charger.
- The driver reports `acu` as `current_limit_a`, `ama` as `device_limit_a` and
  the reason from `modelStatus` when a car waits.
- An order divides by one phase only when the installation is one-phase
  (`phases: 1`) and the car is not measured on more, or Core asks for `1p`
  and the car is measured on exactly one. An idle charger counts as
  three-phase, so a three-phase car never gets a one-phase sum.
- A resume carries no order from Core. It uses the last order if that is at
  most 30 s old, else the minimum, and never more than Core's last cap. With
  no room for the minimum it does not start and returns false.
- `frc=2` forces charging past the charger's RFID check and schedules. When
  a car leaves and FTW left the charger on, the driver stops it once, so the
  next car waits for FTW.
- Default mode stops the charger, but only after FTW has written to it in
  this run, since Core runs it at every start. It returns true only when the
  charger took the stop. A refused stop returns false and is tried again at
  most once a minute.
- `frc` is a setting, so a stop stays on the charger, as with Zaptec and
  Easee. The owner sets it back to neutral in the go-e app.

Written from go-e's documentation. Not yet checked on hardware.

### openevse 1.1.0

The driver controls the charger through the WiFi firmware's claims and
reports as a charger (`ev`).

- Earlier releases read `amp` as amps. The firmware sends milliamps, so
  power read a thousand times too high. They also read `watt_seconds`, which
  the firmware does not send. Power now comes from `power` and session energy
  from `session_energy`.
- An order becomes whole amps per phase, rounded down, and goes out as a claim
  at the API priority: `POST /claims/1179910145`. Below the charger's minimum
  the claim is `disabled`, because the firmware would raise a smaller current
  to the minimum.
- The driver reads its claim back on every poll and claims again after a
  reboot drops it.
- An order divides by one phase only when the installation is one-phase
  (`phases: 1`) and the charger's `/config` says it is not three-phase. An
  unknown setup divides by three. OpenEVSE reports one current, so Core's
  `1p` alone does not divide by one.
- A resume carries no order from Core. It uses the last order if that is at
  most 30 s old, else the minimum, and never more than Core's last cap. With
  no room for the minimum it does not start and returns false.
- When a car leaves and FTW's claim left the charger on, the driver claims
  `disabled` once, so the next car waits for FTW. The claim keeps
  `auto_release` off.
- Default mode claims `disabled`, but only after FTW has written to the
  charger in this run, since Core runs it at every start. It returns true
  only when the charger accepted the claim. A refused claim returns false and
  is tried again at most once a minute.
- A stand-down stays on the charger, as with Zaptec and Easee, until FTW
  claims again, the owner uses the manual override, or the charger reboots.
- An optional `username` and `password` cover chargers with an admin password.

Written from OpenEVSE's API description. Not yet checked on hardware.

### hardybarth 1.1.0

Earlier releases read `/api/status`, which neither Hardy Barth controller
documents. The driver now finds the eCB1 controller (cPH1) or the Salia
controller (cPH2, cPu2) and uses each one's own API. It reports as a charger
(`ev`).

- eCB1: the first order that needs current sets the mode to manual, which
  stays. The driver then writes `manualmodeamp` and sends start and stop,
  form-encoded. A socket that reports itself stopped (state id 17) is
  started again by the next order that needs current. When a car leaves and
  FTW left the socket started, the driver stops it once.
- Salia: the driver writes `grid_current_limit` with `POST /api/`; 0 stops
  charging. Firmware 2.3.81 and later needs `api_key`. The limit is a ceiling:
  eco mode or the web slider can hold the car lower, and the driver says so.
  Power needs the station's meter.
- An order becomes whole amps per phase, rounded down, within Core's caps and
  the station's own limits.
- An order divides by one phase only when the installation is one-phase
  (`phases: 1`) and the car is not measured on more, or Core asks for `1p`
  and the car is measured on exactly one. An idle charger counts as
  three-phase, so a three-phase car never gets a one-phase sum.
- A resume carries no order from Core. It uses the last order if that is at
  most 30 s old, else the minimum, and never more than Core's last cap. With
  no room for the minimum it does not start and returns false.
- Default mode stops the station, but only after FTW has written to it in
  this run, since Core runs it at every start. It returns true only when the
  station took the stop. A refused stop returns false and is tried again at
  most once a minute.
- A stop stays on the station, as with Zaptec and Easee, until FTW orders
  current again or the owner changes it.

Written from the eCB1 REST API 1.3 and the eCharge Salia REST API. Not yet
checked on hardware.

### zaptec_cloud 0.2.2

A refused stand-down now returns `false`. Before, `driver_default_mode`
returned nothing, which Core reads as "stood down", so a charger that kept
charging after a failed 0 A write and a failed pause looked held, and Core
unblocked control and stopped retrying. The driver now returns `true` only
when the 0 A write or the pause held, or when FTW wrote nothing in this run,
and it retries a refused stand-down once a minute instead of every five.
When the pause held but the 0 A write did not, a later resume offers 6 A
instead of the current the charger had before.

`docs/WRITING-A-DRIVER.md` now says that "report held after giving up" is for
a device FTW never steered, not for a charger it commanded.
### alfen 1.1.1, abb_terra 1.1.1, mennekes 1.1.1

Default mode no longer reports a refused stand-down as done. Core reads
`true` as "the charger is stood down": it unblocks control and stops
recovery. After three refused writes these drivers said `true`, so Core could
believe a car had stopped while it was still charging at FTW's last current.

- `true` now means FTW wrote nothing in this process, or the charger took
  0 A.
- Once FTW has written, a refused or failed stand-down returns `false`. The
  write is tried again at most once a minute, and calls in between return
  `false` without writing, so the watchdog does not repeat it on every tick.
- The "report held after three refusals" rule is for registers a device
  does not have, where it was never under control. It does not fit a
  charger FTW has steered.

### alfen 1.1.0

The driver can now steer the charger. It emits `ev` with `DRIVER.capabilities
= { "ev" }`, so FTW can use it as a loadpoint, and it writes the socket's
Modbus server max current (1210) from Alfen's Modbus for ACE configuration
guide. Not yet confirmed on hardware; `verification_status` is experimental.

- Watts become amps per phase, rounded down to 0.1 A. The driver does not
  switch phases, and a 1p order alone proves nothing: a three-phase car
  would draw the 1p current on every phase. So it divides by one phase only
  when config says `phases: 1` and the charger shows no more, or when Core
  orders 1p and the car is measured drawing on exactly one phase. Otherwise
  it divides by three. Register 1215 is a floor. The fuse,
  `cap_amps_per_phase`, 32 A and an optional `max_a` cap the result. Below
  6 A the driver writes 0 A.
- The charger drops a setpoint when its validity time (60 s by default) runs
  out. While Core sends orders the driver rewrites the setpoint every 15 s,
  sooner when register 1208 shows less than 20 s left, and again when a
  reboot lost it.
- Pause writes 0 A and holds it for 10 s, through Core's contactor cycle.
  Resume restores Core's last order; with no order yet it returns false.
- Default mode writes 0 A once, and only after FTW wrote a setpoint in this
  process. The charger then returns to its installer's safe current when the
  validity time runs out. It stops after three refused writes.
- A refused write returns false.
- A block that does not answer is asked again once a minute, so a charger
  offline at boot comes back. The measurement block is asked every poll.

Readings are fixed. Earlier versions read 326 as voltage (it is current sum),
346 as session energy (apparent power L1) and 1201 as a number (a 5-register
Mode 3 string), and reported NaN as 0. Voltages now come from 306, lifetime
energy from 374 as `total_charge_wh`, and the state from the Mode 3 string.
A NaN stays nil.

The 2025 guide says 32-bit values come low word first; evcc and the Home
Assistant driver use high word first. In the wrong order 6.2 A reads as about
2.7e23 A, so the driver does not guess. It learns the order from a value that
is plausible in only one order (a phase voltage, the safe current, the
applied or written current). Until then it reports nothing and refuses every
current above 0 A. 0 A reads the same in both orders.

### abb_terra 1.1.0

The driver can now steer the charger. It emits `ev` with `DRIVER.capabilities
= { "ev" }` and writes the charging current limit (0x4100, mA) from ABB's TAC
Modbus Communication v1.7. Not yet confirmed on hardware.

- Earlier versions read registers 1000-1037, which are not in ABB's map. All
  readings now come from 0x4000-0x401F: state, the limit the charger chose
  (0x400E, emitted as `max_a` and `current_limit_a`), phase currents and
  voltages, power and session energy. The serial number is reported.
- Watts become amps per phase with the same phase rule as alfen 1.1.0,
  also capped at the charger's own ceiling (0x4006). Below 6 A the driver
  writes 0 A, which ABB documents as a pause.
- The charger counts reads as contact, so no refresh write is needed. The
  main block is read every poll; the serial is retried once a minute. A
  limit the charger lost is written again.
- Default mode writes 0 A once, and only after FTW wrote a limit. It stops
  after three refused writes. A refused write returns false, and so does a
  resume with no order yet.

### mennekes 1.1.0

The driver can now steer the charger, on both of Mennekes' Modbus maps. It
emits `ev` with `DRIVER.capabilities = { "ev" }`. Not yet confirmed on
hardware.

- ECU (AMTRON Professional, AMTRON Charge Control, AMEDIO Professional),
  from the ECU Modbus TCP Server Specification rev 1.07: writes
  HEMS_CURRENT_LIMIT (1000). The charger falls back to its SAFE_CURRENT when
  the master goes quiet, so the driver rewrites the limit every 15 s, or a
  third of COMM_TIMEOUT, while Core sends orders.
- HCC3 (AMTRON Xtra, AMTRON Premium), from the AMTRON Modbus description
  v1.031: writes the customer current limitation (0x0400). This charger keeps
  the last value with no timeout. When Core stops or updates, default mode
  leaves it at 0 A and the car waits for the next order, as with
  easee_cloud. After a Core crash it keeps FTW's last limit.
- The driver tells the two apart on the first polls, or takes `family:
  ecu|hcc3` from config. The default unit id is 255: the ECU answers any
  id, and 255 is the one HCC3 integrations use.
- Whole amps per phase, rounded down, with the same phase rule, caps,
  pause, resume and default-mode rules as alfen 1.1.0. The HCC3 measures no
  currents, and its phase count (0x0308) is a floor.
- Detection and absent blocks are retried once a minute, so a charger
  offline at boot comes back.
- Earlier versions read registers 100-300, which are in neither map. All
  readings now come from the vendor maps, and the ECU's 0xFFFFFFFF "no meter"
  value stays nil.

### alphaess 1.1.2, kstar 1.1.2, solax 1.1.2, varta 1.1.2

These four declare `read_only = true` and say why in their new `DRIVER`
table: no control code has been written for them. Their `driver_command`
only logs and refuses, yet the signed channel shipped them as controlling,
because it counts any `driver_command` as control. FTW then offered control
that could not work. Reading is unchanged. Their channel artifacts change:
the generated header now marks them read-only and drops their write
permissions.

### zaptec_cloud 0.2.1

The stand-down now acts only after FTW has written a current in this run.
Core runs it at every start, and `maxChargeCurrent` is stored on the
charger, so 0.2.0 would have set 0 A and paused a charger FTW never
steered, for example one added only to watch it. That charger now keeps
the owner's own setting. The same rule as heishamon 0.8.1.

### zaptec_cloud 0.2.0

FTW now controls a Zaptec Go, Go 2 or Pro. Before this, the driver read the
charger but declared itself read-only, so FTW accepted the charger and never
steered it, and an owner whose fuse was overloaded had no way to see why.

- Current goes to the charger's `maxChargeCurrent`. Zaptec asks callers not to
  change the installation's `AvailableCurrent` more than once every 15
  minutes, too slow for a fuse guard. The installation's own limit still
  applies on top.
- Amps never exceed what Core budgeted per phase. The driver assumes three
  phases unless the installation has one, or Core asks for one and the
  charger is drawing on exactly one. It rounds down, writes 0 A below 6 A,
  and keeps Core's last cap when an order carries none.
- Pause sets 0 A and sends command 506. Resume offers 6 A, never above Core's
  last cap, and sends 507. A positive order on a paused charger also resumes
  it, so a stand-down never strands the car. Code 528 counts as done unless
  the driver paused the charger itself; 520 means the command never reached
  the charger and comes back false, as does a 200 that carries an error code.
- A 401 signs in again once and retries.
- Stand-alone mode, where the charger ignores current from the API, refuses
  current orders and resumes and says so.
- The stand-down sets 0 A and pauses once, then waits for a new order. A
  failed stand-down tries again after five minutes.
- Missing readings stay empty instead of 0. Phase currents and voltages are
  reported, and every request carries an FTW User-Agent.

Written from Zaptec's API documentation. Not yet confirmed on hardware.
### Removed: local `easee` and local `zaptec`

Both read a device API that does not exist, so the catalog stops listing
them. `easee` read an invented Modbus map: Easee documents no local Modbus or
REST API. `zaptec` read `/api/charger/state` over HTTP: Zaptec documents no
local API on Go, Go 2 or Pro. On a real charger they read nothing, and
`easee` then sent 0 W as if the charger had said so. Neither was ever run on
hardware.

Use `easee_cloud` or `zaptec_cloud` instead. For local control, point the
charger's OCPP at FTW: Easee from firmware 344 and Zaptec Go, Go 2 and Pro
can connect to an OCPP 1.6J server of the owner's choice, and FTW has one
built in (FTW `docs/ocpp.md`). `driver-history.json` keeps their record,
as it did for `foxess`.

### tesla_wall_connector 0.2.0

The driver says plainly that FTW can read the charger but not control it:
Tesla offers no way for another system to set its current or start and stop
it. Tesla's own current control is Dynamic Power Management, an installer
setting fed by a Tesla energy meter; its application note is now in
`upstream_docs`. Control goes through the car (`tesla_vehicle`) or a charger
FTW can control, such as one on OCPP.

`driver_command` now refuses every control action with `false`. It used to
answer `true` to `ev_set_current`, `ev_pause`, `ev_resume` and `ev_start`
while writing nothing. FTW Core never sent those to this read-only driver,
so nothing changes there, but no host may now read a refusal as success.

### teslamate_vehicle 0.2.1, home_assistant_vehicle 0.1.1, tesla_cloud 0.2.1

Each description and manifest note now says why FTW cannot control the car
through it, and where control goes instead. TeslaMate only logs data and
takes no commands. The Home Assistant driver only listens and sends nothing
back. Tesla's Fleet API accepts a command only when it is signed with a key
paired to the car, and a Lua driver cannot sign. To start a Tesla's charge,
add `tesla_vehicle` (BLE proxy). No behaviour changes.

### etrel 1.1.0

The driver now controls the charger, so FTW can use it as a loadpoint. It
emits `ev` instead of `v2x_charger` and declares `capabilities = { "ev" }`.

- Registers come from Etrel's INCH SmartHome Modbus TCP register list. The old
  map (holding 300-312) was in no Etrel document and is gone. Readings are
  Float32 input registers 0-31; identity is 990-1019.
- An order becomes a current per phase: power over voltage and phases. It is
  one phase only when config says `phases: 1` and the car has not drawn on
  more than one phase since it was plugged in, or when Core orders `1p` and
  the car draws on exactly one. Otherwise, idle or just started too, it is
  three, so a three-phase car never gets a one-phase sum on each phase. The
  current never exceeds Core's `max_amps_per_phase` or `cap_amps_per_phase`,
  the installer's custom max current or 32 A. It rounds down to 0.1 A, and
  below 6 A it writes 0 A.
- Pause writes a 0 A setpoint. Core sends resume and start without a budget,
  so resume writes an order back only when it is under 30 s old. Otherwise it
  writes 6 A, and only when the limit named with the last positive order
  allows 6 A (a 0 W order carries no cap, so it does not replace that limit).
  With a limit below 6 A it writes nothing and returns false. With no limit
  known, after a reload for example, it writes nothing, accepts the resume and
  logs once that the charger waits for Core's next order. The pause and stop
  registers are one-way triggers with no documented undo, so they are never
  written.
- Default mode acts only after a command wrote in this run. Core runs it at
  every start, so a charger FTW never steered keeps its own setpoint and a
  charge already running goes on, as in heishamon 0.8.1. After that it writes
  0 A once, and returns true only when that lands. A refused stand-down
  returns false and is tried again at most once a minute.
- A charger that holds the charge paused against an order for 30 s reports
  `command_stalled`, and the next order writes the setpoint again, at most
  every 30 s.
- A failed read is left out, not reported as 0. Session energy of 0 is left
  out, since some firmware never moves it (evcc-io/evcc#5346).
- The second connector of an INCH Duo is not covered.

Not yet confirmed on hardware.

### keba 1.1.0

The driver now controls a KeContact P30, so FTW can use it as a loadpoint. It
emits `ev` instead of `v2x_charger` and declares `capabilities = { "ev" }`.

- Registers follow KEBA's P30 Modbus TCP Programmers Guide V1.07. The old map
  read the error code as L1 current, lifetime energy as session energy, and
  voltages from the current, serial and product registers. Each value is now
  read on its own, as the guide requires. The unit ID default is 255.
- An order writes 5004 (mA) and then enables with 5014. Phases, caps,
  rounding, resume and the default-mode rule work as in etrel 1.1.0, with the
  hardware limit from 1110. A resume of an old order writes 5004 = 6000 mA
  before the enable. Below 6 A, pause and default mode disable with
  5014 = 0, since 5004 takes nothing under 6000 mA.
- Phases count as measured only when all three phase currents answered in
  that poll; otherwise orders use three. A phase current that stops answering
  is tried again once a minute.
- A charger that offers more than the order, or charges while disabled, gets
  the order again after 30 s. One that stays suspended against an enable for
  30 s gets the enable again, at most every 30 s.
- A configured failsafe timeout is refreshed at half its length while FTW
  steers, paused or not, and while FTW holds the charger disabled after a
  stand-down, so the failsafe current cannot start a charge FTW stopped.
  After three refused refreshes it is tried once a minute. Whether the
  failsafe current overrides a disable once FTW stops is not verified.
- A charger whose product code is not a P30 is not controlled.
- The UDP interface is not used: FTW's driver host has no UDP, and KEBA
  forbids using both. A c-series below firmware 3.10.16 needs an update.

Not yet confirmed on hardware.

### schrack_ev 1.1.0

The driver now controls a CION Home or Semipublic, so FTW can use it as a
loadpoint. It emits `ev` instead of `v2x_charger` and declares
`capabilities = { "ev" }`.

- Registers follow Schrack's CION Home and Semipublic Modbus table. The old map
  read the charging authorisation as a state and power from registers Schrack
  does not list. These chargers speak Modbus RTU, so FTW needs a Modbus TCP to
  RTU gateway.
- An order writes the current to 101 (whole A) and then authorises with
  100 = 1. A void authorisation is cleared with 100 = 0 first, as the table
  says, at most every 30 s while the charger calls it void. With no car
  plugged in only the current is set.
  Below 6 A, pause and default mode write 100 = 0. Resume and default mode
  work as in etrel 1.1.0; a resume of an old order writes 101 = 6 first.
- The charger reports no power and no phase currents, so `w` stays empty and
  orders are split over the phases in config only (`phases`, default 3).
- The CION Pro is not covered: it speaks OCPP, which FTW handles itself.

Not yet confirmed on hardware.

### wallbox 1.1.0

The driver says it cannot control the charger: `read_only = true`, with the
reason in its description. We found no documented local Modbus interface for
the Pulsar Plus, Pulsar Max, Commander 2 or Copper SB, and the registers this
driver reads come from no Wallbox document, so its power and energy are
unverified. Wallbox documents OCPP 1.6J, and FTW's built-in OCPP central
system reads and controls these chargers without a driver.

The driver emits `ev` instead of `v2x_charger`, and only fields whose register
answered. It no longer reports 0 W, 0 Wh or 0 A for registers that did not
answer.

### heishamon 0.8.1

Default mode and cleanup reset `Z1_Heat_Request_Temp` to `safe_offset` only
after FTW wrote an offset. Core runs default mode at every start and on
watchdog trips, so an offset the owner set from Home Assistant was put back
to 0 each time, even on a site where FTW never commanded the pump (#233).
A failed reset keeps trying on the next default mode. After a Core crash the
driver no longer knows FTW wrote, so that offset stays; today only the
operator's control on the heating card writes it. Not yet checked on
hardware.

### easee_cloud 1.4.1

The driver says its session energy is coarse, with `session_wh_coarse`. Easee
moves that figure in steps of about 1 kWh, and FTW's energy record rejected
steps that landed moments after the last reading. On one home box that kept
10 of 24.3 kWh. FTW now uses measured power for this charger's energy, which
came within 0.1 % of Easee's own session total on three charges (6.6, 24.3 and
31.7 kWh).

### saj-emanager 0.1.2

The NovaCore device-support registry accepts this driver.

- `host.set_make` is the brand key `saj`. `SAJ` is not a key in `/brands`.
  Same correction the SAJ H2 driver took in 1.0.2.
- `host.emit_metric` is not a host function in that registry. Device count
  and the phase-scale divisor are one log line each. Inverter, load,
  generator, raw capacity, and the FeedIn/Sell counters are not published:
  the first three have no stated sign, capacity is not a known Wh unit, and
  FeedIn versus Sell is still an open direction question.

### saj-emanager 0.1.1

Emitted power uses the same signs as the other drivers. Generation is
negative. Battery power is positive when charging and negative when
discharging. Grid power is positive on import and negative on export.

The H2 wire is discharge-positive on the battery, so `0x8491` is negated
once at the boundary. The H2 grid word is already import-positive, so
`0x8496` and the phase watts are not. Inverter, load and generator words
have no stated sign and stay on `*_vendor` metrics, off the DER streams.
Still unverified on an eManager.

### saj-emanager 0.1.0

Read-only telemetry for a SAJ eManager C1 Pro in front of one or more CHS2/CH2
hybrids. Modbus TCP only, port 502. The register sheet marks RTU as not supported.

- PV, grid and battery come from the aggregate block at `0x848A`. Battery
  telemetry is emitted only when capacity, SoC or battery power says a pack
  is there. A failed or short read is left out; it is not reported as 0 W.
- Phase voltage and frequency are divided by `DeviceNum` only when the scaled
  value cannot be one phase and the quotient can. The register sheet does not
  say those registers are summed. Eniris does, and only for voltage and
  frequency. Power is never divided.
- Emitted signs match the rest of the catalog. Generation is negative.
  Battery power is positive when charging and negative when discharging
  (the H2 wire is discharge-positive, so `0x8491` is negated). Grid power is
  positive on import and negative on export (the H2 wire already is, so
  `0x8496` is not negated). Word order is high word first. The eManager
  sheet states none of this. All three are unverified.
- `0x8400`–`0x8405` are documented, including the ±11000 setpoint scaling and
  the SEC-C map that reuses the same addresses, and are not written.
- Not run on hardware. The first site to check is Castellum Örebro.

FTW's bundled copy does not move with this commit. Bump the pin and run
`scripts/sync-bundled-drivers.sh`.

### zap 3.1.3

`read_pv` and `read_battery` read again on Zap firmware 7.x. Data model v2 calls
the PV DER `solar`, puts power and energy on one side (`_ac` or `_dc`), and moves
the ratings to `/api/devices`, so 3.1.2 found no PV and no battery power there.

- PV and battery read on both the 1.x and the v2 names. A value v2 sends as
  `null` stays unknown.
- An AC-side voltage or current is not reported as the battery's own.
- The `inverter` DER is not counted as another resource, and `ev_charger_port`
  counts as a charger.

Checked through FTW's Lua host on firmware 7.0.3, against a real Zap-P1 with a
simulated Solis. Not checked against a real inverter. Without `read_pv` and
`read_battery` the driver still reads the meter and nothing else.

FTW's bundled copy does not move with this commit. Bump the pin and run
`scripts/sync-bundled-drivers.sh`.

### zap 3.1.2

The P1/HAN site meter reads again on Zap firmware serving the data model v2
local API. That firmware renames every meter field with an `_ac` suffix and
lowercases the `L1`/`L2`/`L3` phase prefix (`W` → `W_ac`, `L1_V` → `l1_V_ac`;
`Hz` is unchanged). `emit_meter` read the v1 names unconditionally, so a Zap
on v2 firmware gave FTW no meter reading at all — `driver_poll` logged
`Zap: site-meter payload unavailable` every cycle and FTW lost its site
meter, with no site meter data for the home's grid import/export.

- `emit_meter` now tries the v1 field name first, then the `_ac` suffix,
  then the lowercased-phase-prefix `_ac` variant, so it reads either
  firmware generation without checking `version` explicitly.
- Scoped to the meter DER only. `pv`/`battery` (`emit_pv`/`emit_battery`)
  have the identical `.W`-style field assumption against v2 and are not
  covered here — see #170 for that broader scope (`pv` → `solar` rename,
  `_dc`/`_ac` split, `null`-vs-`0` handling).

FTW's bundled copy does not move with this commit. Bump the pin and run
`scripts/sync-bundled-drivers.sh`.

### tesla_wall_connector 0.1.2

An idle Wall Connector no longer shows charge power. With no car on the
cable and the contactor open, the unit reads 0 V on its output legs and
about 0.5–1 A of sensor offset. The leg sum was 0, so the driver fell back to
`grid_v × vehicle_current_a`: the voltage on the grid side of the open
contactor times the offset. One field report showed 184 W, and 284 W in the
flow diagram, with no car present. That fallback is the only path in 0.1.1
that gives power with every leg at 0 V.

- Charge power and `charging` now need a closed contactor. A reply without
  `contactor_closed` falls back to `vehicle_connected` and then the EVSE
  charging states.
- The `grid_v` fallback now runs only when the reply has no leg voltage at
  all. A leg that reads 0 V carries no power.
- Split-phase installs and measured leg power through a closed contactor do
  not change.

FTW's bundled copy does not move with this commit. Bump the pin and run
`scripts/sync-bundled-drivers.sh`.

### sungrow 1.6.1

An inverter that drops off the network no longer loses registers or its
release. FTW's random site rig takes the inverter offline for 20 to 90 s.
Every read and write then fails, and the driver counted those failures as the
device refusing them.

- Reads: 12999, 13000 and the PV registers were dropped for the session after
  three failed polls. 13000 signs the battery, so FTW read a discharge as a
  charge for the rest of the run. A failed read now counts only when the
  device answers with a Modbus exception, or when another read in the same
  poll returned data. The first poll that reads data after a poll that read
  nothing starts every count over.
- Writes: three failed writes marked the EMS block absent, so the watchdog's
  release was reported as held without being written. The inverter kept its
  last forced command for up to five minutes. Only a Modbus exception now
  counts toward that, and a reconnect resets the count. Once this driver has
  put the inverter in forced mode, the release is always written, and is never
  reported as held, until the inverter takes it.

Gateway exceptions 0x0A and 0x0B and the busy exception 0x06 do not count:
they say the device could not answer, not that the register is missing.

FTW's bundled copy does not move with this commit. Bump the pin and run
`scripts/sync-bundled-drivers.sh`.

### easee_cloud 1.4.0

Read Easee's SignalR stream when the host grants a WebSocket. Easee
recommends the stream for readings and REST for commands (support reply,
24 October 2026); REST polling every 5 s costs about 720 requests an hour
per charger. The driver opens a WebSocket to
`streams.easee.com/hubs/products`, subscribes with
`SubscribeWithCurrentState` and reads `ProductUpdate` messages into the
same observations REST fills. Pushed changes reach Core on the next 2 s
poll. It skips SignalR's negotiate step: Easee's hub sits behind a load
balancer that pins a client to a server with a cookie, which the host does
not share between its HTTP and WebSocket clients. Connecting is then one
dial, which Core bounds.

While the stream is up, REST reads once a minute. The driver reports only
what a REST read in the last 90 s vouches for, since the stream cannot say
that the cloud lost the charger. When REST shows a state, power or energy
change the stream has not pushed, the stream has 10 s to deliver it;
otherwise the driver drops the stream. A stream that closes, goes silent for a minute or fails to
subscribe also drops back to REST every 5 s and reconnects with back-off
from 5 s to 5 min; a renewed access token reconnects at once. A REST reply
older than a pushed value does not replace it, and the current state the
stream replays on subscribe does not replace a newer REST read. Once
subscribed, the stream's order wins. A pushed reading without an
RFC 3339 UTC time is skipped, and so is a state, power or energy reading
that is not a number; the stream then owes the state, power or energy. The
check that hides an older ReasonForNoCurrent while the car charges now
compares times instead of their spelling.

`power_max_age_s` and the confirmation fields are unchanged; commands still
use REST. Without the stream each REST reply is the whole state, as in
1.3.8. The driver declares `ws_hosts = { "streams.easee.com" }`. A Core
that reads it (srcfl/ftw#1822) grants the WebSocket from that, because an
Easee config already grants HTTP, and gives up a dial after 5 s. An older
Core grants it only when the driver config has a `capabilities.websocket`
entry listing `streams.easee.com`, and its dial can take 15 s; without one
the driver polls REST as before. The signed channel's copy now carries
`ws_hosts` in its generated header, so an owner who picks 1.4.0 from the
beta channel on such a Core streams too; no other driver's signed bytes
change. Tested in the Lua harness with a fake WebSocket host; not yet run
against Easee's servers or on hardware.

### myuplink 1.2.4

One slow request no longer marks the heat pump offline. Core marks a driver
offline after 60 s without a reading, and a host HTTP request may take 15 s
before it times out. After a failed read the driver waited 30 s, so one
timed-out request left 75 s without a reading. On one home box from 22 to 25
October 2026 that happened 124 times; in 109 of them the next read worked.
The driver now retries a failed read or sign-in once after 2 s, which keeps
that gap near 47 s. A second failure in a row waits the full 30 s, so an
outage of a minute or more still shows as offline, and the driver stays far
below myUplink's limit of 25 requests a minute. A good read now asks for
30 s, the wait Core already used: Core holds a returned wait to 30 s at most.
A failed read still emits nothing.

A rotated `refresh_token` that the host could not store is now stored on the
next poll. Before, a failed store (SQLite busy, seen once on 25 October) left
the new token only in memory until the next rotation, about an hour later. A
reload or restart in that hour started from the old token; if myUplink no
longer accepts it, the driver cannot sign in until the owner connects again.
The store comes after the poll's reading, so a slow store does not hold the
reading back. The driver warns once, and logs when the store succeeds. It
does not store the token in `driver_cleanup`, where a reconnect may just have
stored a newer one. Tested in the Lua harness and against FTW's Go host with a read that
stalls past the 15 s timeout; not yet run on the box.

### easee_cloud 1.3.8

Two fixes to the 7 A start from 1.3.7, from its review. A reloaded driver
no longer offers 7 A before its first poll: the car may already charge at
6 A, so the driver now waits until a poll has seen the charger not charging.
A pause or the stand-down that clears a boost now also drops the boost's 7 A
from the current the driver re-writes after a phase change: a pause keeps
the 6 A order and the stand-down 0 A. Before, the next poll could write 7 A
again without the cap or the 90 s window. A pause keeps 6 A rather than
0 A because Core's contactor cycle sends a resume after a pause with no new
order between. Tested in the Lua harness; not yet on hardware.

### easee_cloud 1.3.7

Start a 6 A order at 7 A. On an Easee Home with an Audi e-tron (three
phases), a resume at 6 A gave a positive pilot only 5 min 2 s to 5 min 47 s
later in four runs on 22 October 2026, also with a single resume; 7 A and
then 6 A started at once. evcc reports the same delay at 6 A. The driver now
offers 7 A per phase when a stopped charger gets a 6 A order, and only when
7 A fits: Core's `cap_amps_per_phase` for this charger, the order's
`max_amps_per_phase` and the charger's static limit, as read from its
config, must all allow 7 A. `max_amps_per_phase` is the fuse rating, not the
room left, so a 6 A order on a phase with room for 6.4 A would otherwise draw
7 A and Core would stop the car. A Core that does not send
`cap_amps_per_phase` (srcfl/ftw#1809) gets no boost. Every order during a
boost checks this again, and one that no longer fits writes 6 A at once. The
driver writes 6 A as soon as the charger reports charging, or after 90 s,
also when observations fail. One boost per start; a running session lowered
to 6 A is not raised, orders above 6 A are unchanged, and no extra resume is
sent. `start_boost: false` turns it off. Tested in the Lua harness; not yet
on hardware with this driver.

### home_assistant_vehicle 0.1.0

A new read-only driver for a car whose level Home Assistant already reads. A
Home Assistant automation publishes one JSON message over MQTT; the driver
subscribes, emits every 5 seconds and holds no Home Assistant token. It
reads the level, charge limit and charging state, and, when the automation
maps them, the charge cable (`plugged`) and the car's place (`at_site` from
a tracker in zone home). The automation may add `plugged_since` from
`last_changed`, but only when the integration reads the cable at least
every 30 seconds: `last_changed` is when Home Assistant read the change.
The header carries the automation for the Tesla Custom Integration.
Messages from a Model Y on that integration, recorded on 15 October 2026,
are the test fixtures.

### tesla_cloud 0.2.0

Report the charge cable (`plugged`, from `conn_charge_cable`, else the
charging state). No cable time: the driver reads the car minutes apart. With
a site position from FTW and the optional `vehicle_location` scope, the same
`vehicle_data` read asks for `location_data`, and the driver emits the car's
distance from the site (`site_distance_m`), never its coordinates. A token
without the scope gets HTTP 403 for that read; the driver then reads
`charge_state` alone and asks again a day later. No request is added and no
car is woken. A level of 1 % goes as 0.01.

### teslamate_vehicle 0.2.0

Report the charge cable from TeslaMate's `plugged_in`. A change is dated
(`plugged_since_ms`, by the box's clock) only when a live update carries it:
a `healthy` message within 10 seconds. A retained value, at subscribe or
redelivered after the broker reconnects, has no known time. With `geofence`
set to this site's TeslaMate geofence, the geofence topic gives `at_site`;
otherwise `latitude` and `longitude` give the distance from the site. The
coordinates are not emitted. A level of 1 % goes as 0.01.

### vag_vehicle 0.3.0

Report the charge cable from the Data Act dataset's plug state. No cable
time: the portal writes every 15 minutes. A plug state other than connected
or disconnected is unknown, not unplugged. The datasets carry no position.
A level of 1 % goes as 0.01.

### tesla_vehicle 0.2.6

A level of 1 % goes as 0.01. FTW reads a vehicle `soc` of 1 as 100 %, so a
car at 1 % looked full.

### pixii_pv 0.3.3

Report zero PV generation when the measured phase sum is negative. Negating
that sum used to emit positive PV power, which FTW rejects, so fresh readings
could leave PV stale or missing after sunset. Sum the phases before limiting
generation to zero; keep their signed diagnostic values. Missing, invalid or
non-finite phase power emits no PV reading. Idle polls do not refresh PV.

## pixii 2.1.9

A power cut left the driver offline until someone restarted it. Each register
keeps its own failure count and stops being read after three misses. When the
Pixii boots slower than FTW, every read fails for about fifteen seconds,
three polls at five seconds, and every register is retired. The device then
answers and the driver never asks again.

Misses count on a poll where some other register answered. A poll where every
read fails leaves the counts unchanged: the device is unreachable. The next
poll that gets an answer clears the counts. Register 40288 on PowerShaper
firmware below CPU 2.0.23 still stops after three misses while the device is
answering other registers, and is tried again every five minutes.

FTW's bundled copy does not move with this commit. Bump the pin and run
`scripts/sync-bundled-drivers.sh` (srcfl/ftw#1620).

## sungrow 1.6.0

Read the live values once a second. `driver_poll` returns 1000 ms. Each poll
reads grid, PV and battery power, SoC, per-phase values and the EMS readback.
Energy counters, rated power, temperature, frequency and fault bits keep the
five-second rate. Between those reads each blob carries their last values, but
only when its own power read succeeded this poll. FTW stores each emit whole,
and its energy ledger starts over whenever a counter drops out.

A host that ignores the returned interval still polls every five seconds, and
then every poll reads everything, as before. FTW honours the return from
srcfl/ftw#1616.

A read FTW refused while it waited to reconnect no longer counts toward
treating a register as absent. At one poll per second, a two-second wait would
otherwise mark a whole block absent after one dropped packet.

## Tests: no invented numbers

- `drivers/tests/lua_harness/no_invented_numbers.lua` runs a driver twice with different registers, config and clock, then makes every read fail and every Modbus reply short. A number the driver still emits that is equal in both runs and was not read is invented: 0 W, 0 A, 0 % SoC, 50 Hz. A failed read must leave the value nil, so the host sends null. Sourceful's driver registry runs the same file on every publish.
- `drivers/tests/test_no_invented_numbers.py` ratchets against `invented-number-baseline.json`: 44 of 91 drivers carry this debt today. A count that rises fails, a driver not listed must be clean, and a count that falls fails until the file is updated. `make invented-number-report ID=<id>` prints the fields for one driver.

## tesla_vehicle 0.2.5

- Recover missing, partial and old SoC with a telemetry-only wake and read.
- Keep the BMS timestamp; cached successful responses do not renew SoC age.
- Use Core's saved wake budget across restarts: at least 90 seconds between attempts, at most three in 30 minutes. Keep 408/503 backoff.
- Hosts without the new wake budget and wall-clock functions do not run recovery. Physical Tesla BLE acceptance remains untested.

## heishamon 0.8.0

Read `hp_power_w` from `main/Heat_Power_Consumption` (TOP16), with a
`power_topic` override. This is the heat-mode input, not total electrical
input in cooling or DHW mode. The new reading remains unverified on
hardware. Invalid negative or non-finite power values clear the reading;
newer pumps can send −200 on this legacy topic. Power expires after
60 seconds without its own update, even if other topics keep arriving.

Use `hp_outdoor_temp_c` for outdoor temperature, matching the other
heat-pump drivers and FTW's Heating view. Prior history keeps its old key.

## heishamon 0.7.0

Declare the existing `set_heat_curve_offset` control: −3…+3 °C, in steps
of 1 °C. The evidence is `write_ack`: a successful MQTT publish does not
confirm the pump's setting. The command, its bounds and its default mode
keep their existing behavior. This metadata change does not depend on the
power-telemetry proposal in #60.

## vag_vehicle 0.2.1

Show only a VIN's last four characters in log lines (`****1234`). Logs get pasted into public issues, and a full VIN reached srcfl/device-drivers#143 that way. Every log call goes through one masking function, so API errors that quote a URL with the VIN are masked too. The driver still uses the full VIN for API calls and as its serial.

## tesla_vehicle 0.2.4

Show only a VIN's last four characters in log lines (`****1234`). Logs get pasted into public issues, and a full VIN reached srcfl/device-drivers#143 that way. Every log call goes through one masking function, so API errors that quote a URL with the VIN are masked too. The driver still uses the full VIN for API calls and as its serial.

## tesla_cloud 0.1.1

Show only a VIN's last four characters in log lines (`****1234`). Logs get pasted into public issues, and a full VIN reached srcfl/device-drivers#143 that way. Every log call goes through one masking function, so API errors that quote a URL with the VIN are masked too. The driver still uses the full VIN for API calls and as its serial.

## teslamate_vehicle 0.1.1

Show only a VIN's last four characters in log lines (`****1234`). Logs get pasted into public issues, and a full VIN reached srcfl/device-drivers#143 that way. Every log call goes through one masking function, so API errors that quote a URL with the VIN are masked too. The driver still uses the full VIN for API calls and as its serial.

## myuplink 1.2.3

Record NIBE F750 as hardware-tested with the existing read-only MyUplink Cloud REST API v2 driver. OAuth connection and live telemetry were verified on an F750 in FTW; observed points included BT1 average outdoor temperature, BT12 condenser temperature and more than 100 additional heat-pump telemetry points. No control or write path is added.


## vag_vehicle 0.2.0

Sign in with the account email and password instead of a pasted portal cookie, and sign in again when the portal session ends after about an hour (srcfl/device-drivers#143). The sign-in follows evcc's EU Data Act client: the identity form, the password page's `window._IDK` state, then the redirects back to the portal, skipping an optional marketing consent page. It needs an FTW Core with `host.http_request`. The host keeps the session cookies, and every redirect is a separate request checked against `allowed_hosts`. A failed sign-in waits 15 minutes before the next try, so a wrong password cannot lock the account. On an older Core, a pasted `cookie` works as before. `identity.vwgroup.io` joins `http_hosts`, `password` joins `config_secrets`, and the two sign-in form paths per brand are declared: the first in `auth_post_path`, so an older Core still accepts the driver, and the rest in `auth_post_paths`.

The driver now reports the reading's age as `vehicle_soc_age_s`. The SoC data point carries the time the car measured it, and the portal's `Date` header gives the time now, so no wall clock is needed. A reading the car measured more than 20 minutes ago is not a fresh observation, even in a new file. A fresh first file after start is no longer marked stale. Ages are reported only in sign-in mode, since cookie mode reads through `host.http_get`, which does not return headers. Tested against a scripted portal, not yet against the live portal or a car.

## esphome_dsmr 1.0.7

Declare an empty `host` in `connection_defaults`, so FTW setup passes the
entered address as `config.host`. A meter added through the setup wizard
previously failed at init with `config.host is required`. No runtime change.

## remne_p1ib 0.1.0

Read-only site meter from a Remne P1IB bridge, a Wi-Fi P1/HAN reader common in Sweden. The driver reads the bridge's `/meterData` JSON: net and per-phase active power, voltage, current and lifetime import and export energy, with reactive power and Wi-Fi signal as diagnostic metrics. It uses HTTP rather than the bridge's MQTT output because P1IB publishes MQTT only when a value moves past its hysteresis, so a steady site would look stale to Core and stop dispatch. Freshness comes from the bridge's good-telegram counter: the driver emits once per new telegram, never re-emits the rolling window, and logs once when no telegram has arrived for three telegram intervals. Identity is the bridge MAC, and the model is the meter string it reports. `connection_defaults` declares an empty `host` so FTW setup passes the entered IP as `config.host`. Run in FTW v0.138.2-beta.1 (native, Debian 13) against two P1IB units (hardware rev F, firmware 757b45d) on Landis+Gyr E360 meters, one as site meter: both healthy, readings fresh, and site power within one telegram of the same meter's reading in Home Assistant.

## sungrow 1.5.10

Report the active forced setpoint from the existing holding-register read.
Identify the separate grid meter on known hybrid models when it reads power
or phase current; a meterless install claims none. Failed PV, meter or
setpoint reads cannot supply control evidence. No extra Modbus requests.

## easee_cloud 1.3.6

Keep the source timestamp for control evidence when the cloud repeats a power
observation, and mark the unchanged value confirmed while the cloud still
hears from the charger, so a steady charge stays measured. Missing power or
source time cannot confirm a command's effect. The live-status display and
polling rate stay unchanged.

## pixii 2.1.8

Preserve the sign of measured AC power from Pixii register 40083 for command
feedback. Hardware reports this value in FTW site signs already: charging is
positive and discharging is negative. Setpoint conversion, commands, heartbeat
and safety policy are unchanged. Verified against PowerShaper site telemetry
reported in #154; regression tests cover both charge and discharge signs.

## pixii 2.1.7

Read the setpoint on every poll, including outside troubleshooting mode. Emit
its site-signed value and measured AC power for command feedback; AC power
leaves SunSpec's generator frame like the setpoint, so a charge is positive.
Missing reads remain unknown. No change to commands, heartbeat or safety
policy. Not yet verified on hardware.

## easee_cloud 1.3.5

Report the charger’s configured current ceiling separately from its dynamic
current offer. Refresh it once a minute and preserve its age when a read
fails, so Core can explain an 8 A ceiling even while the car charges.

## pixii 2.1.6

Record the SunSpec status specifications in the manifest so the upstream
document watcher can detect changes. No runtime change from 2.1.5.

## pixii 2.1.5

Treat unsupported SunSpec status values as unknown. An unknown or missing
charge status no longer clears a known calibration fault; a recognized
non-testing status must confirm recovery. Log changes to unknown charge
status while keeping battery and meter telemetry available. Unknown status
at startup does not by itself mark the battery as calibrating.

## vag_vehicle 0.1.1

A dataset of more than a few kB failed on a box with "registry overflow". FTW runs gopher-lua, whose `table.concat` puts every item of the range on a value stack of about 5,000 slots, and the unzip joined its whole output in one call. It now joins at most 256 items per call. The test harness refuses longer `table.concat` ranges too, since the C Lua the tests run has no such limit. The dataset cap drops from 4 MiB to 2 MiB: in FTW's host, 1 MB of JSON took 0.6 s to unzip and read on an Apple M-series core, a poll has 10 seconds, and a Raspberry Pi is several times slower.

## vag_vehicle 0.1.0

Read-only VW, Audi, Škoda, SEAT and Cupra telemetry from the VW Group EU Data Act portal, the one owner door left now that We Connect's third-party APIs are closed. The owner orders a continuous 15-minute All Data delivery on the portal and pastes the Cookie header of a logged-in portal session: the Lua host has no cookie jar and cannot complete the portal's OIDC login, so the driver stops when that session ends. Every 5 minutes it lists the delivered files, downloads the newest one with content, unzips it in Lua (streamed zip entries included, 4 MiB cap) and emits `DerVehicle`: SoC, charge limit, charging state and time to full. Data keys follow VW's data dictionary V5.0. The newest file at start has an unknown age, so it is reported stale until a newer file arrives. Portal data are about 15 minutes old, so Core will mostly show this SoC rather than steer by it. Cloud access is not a charging prerequisite. Porsche, wake and charge start are out of scope. Not yet run against the portal or a car.

## tesla_cloud 0.1.0

Read-only Tesla vehicle telemetry from the official Fleet API: SoC, charge limit, charging state and time to full. Identity is Tesla plus the VIN, and the model comes from the VIN. The driver checks the car's state on the free vehicle endpoint every 5 minutes and calls the billed `vehicle_data` only for a car that is already awake: every 4 minutes while it charges, every 20 minutes otherwise, and not on the first check after it wakes. It never wakes the car or sends a command. The refresh token and client secret go only to Tesla's auth host, and a rejected token waits 15 minutes before the next try. Between reads the driver replays the last reading with `soc_fresh=false`, and it stops after 25 minutes. Optional next to `tesla_vehicle` (TeslaBLEProxy). Cloud access is not a charging prerequisite. Not yet run against a car.

## teslamate_vehicle 0.1.0

Read-only Tesla vehicle telemetry from TeslaMate over MQTT: SoC, charge limit, charging state and time to full. Identity is Tesla plus the VIN from YAML, since TeslaMate does not publish the VIN. A reading is fresh only when TeslaMate reports the car awake and has just read it: a changed charge field, or the `healthy` message it sends with every update. In between, the driver replays the last reading with `soc_fresh=false`, and it stops after 15 minutes. It never publishes, wakes the car or starts a charge, and it talks only to the owner's MQTT broker, not to Tesla's cloud or Home Assistant. Optional next to `tesla_vehicle` (TeslaBLEProxy). Not yet run against a car.

## esphome_dsmr 1.0.6

The catalog entry `esphome-dsmr` is folded into this one: it was the same driver for the same device under a second id. `esphome_dsmr` declares `replaces = { "esphome-dsmr" }` in its `DRIVER` table, so a host can move a device that runs the old entry to this driver. Every published `esphome-dsmr` artifact stays in the signed channel's history, so an installed copy keeps running until then.

## esphome_dsmr 1.0.5

Each field of the `DRIVER` table is on its own line, `host_api_min` and `host_api_max` included. FTW reads these fields line by line, so with both on the `DRIVER = {` line its bundled copy could not state its host API. No behaviour change.

## ctek 0.3.3

The `DRIVER` table's id is now `ctek`, the catalog id, instead of `ctek-chargestorm`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## ctek_hybrid 0.3.2

The `DRIVER` table's id is now `ctek_hybrid`, the catalog id, instead of `ctek-chargestorm-hybrid`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## ctek_v2 0.3.3

The `DRIVER` table's id is now `ctek_v2`, the catalog id, instead of `ctek-chargestorm-v2`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## easee_cloud 1.3.4

The `DRIVER` table's id is now `easee_cloud`, the catalog id, instead of `easee-cloud`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## ferroamp_modbus 2.1.3

The `DRIVER` table's id is now `ferroamp_modbus`, the catalog id, instead of `ferroamp-modbus`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## fronius_smart_meter 2.1.3

The `DRIVER` table's id is now `fronius_smart_meter`, the catalog id, instead of `fronius-smart-meter`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## huawei 2.1.3

The `DRIVER` table's id is now `huawei`, the catalog id, instead of `huawei-sun2000`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## nibe_local 1.2.1

The `DRIVER` table's id is now `nibe_local`, the catalog id, instead of `nibe-local`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## pixii_pv 0.3.2

The `DRIVER` table's id is now `pixii_pv`, the catalog id, instead of `pixii-pv`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## solaredge_legacy 0.3.3

The `DRIVER` table's id is now `solaredge_legacy`, the catalog id, instead of `solaredge-legacy`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## solaredge_pv 1.2.2

The `DRIVER` table's id is now `solaredge_pv`, the catalog id, instead of `solaredge-pv`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## solis_string 1.1.3

The `DRIVER` table's id is now `solis_string`, the catalog id, instead of `solis-string`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## sungrow 1.5.9

The `DRIVER` table's id is now `sungrow`, the catalog id, instead of `sungrow-shx`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## tesla_vehicle 0.2.3

The `DRIVER` table's id is now `tesla_vehicle`, the catalog id, instead of `tesla-vehicle`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## tesla_wall_connector 0.1.1

The `DRIVER` table's id is now `tesla_wall_connector`, the catalog id, instead of `tesla-wall-connector`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## zap 3.1.1

The `DRIVER` table's id is now `zap`, the catalog id, instead of `sourceful-zap`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## zaptec_cloud 0.1.1

The `DRIVER` table's id is now `zaptec_cloud`, the catalog id, instead of `zaptec-cloud`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## zuidwijk_p1 1.1.2

The `DRIVER` table's id is now `zuidwijk_p1`, the catalog id, instead of `zuidwijk-p1`. FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## heishamon 0.5.1

The `DRIVER` table's version now matches the catalog. It said 0.4.0 while the manifest said 0.5.0, because the file was kept byte-identical to the copy promoted from FTW. No behaviour change.

## sdm630 2.0.2

The `DRIVER` table's version now matches the catalog; it said 1.1.1 while the manifest said 2.0.1. Drop the Blixt L1 `DRIVER_MANIFEST` table. FTW never read it, and this repository no longer builds packages for other products. No behaviour change.

## esphome_dsmr 1.0.4

The source is now the ESPHome DSMR driver itself. `drivers/lua/esphome_dsmr.lua` held a generated channel artifact committed as source, so the channel wrapped its header twice and the published file reported id `esphome-dsmr` 1.0.2. The tested hardware now matches the `esphome-dsmr` entry, and the manifest says `control: false`, since the driver is read-only. The separate catalog entry `esphome-dsmr` stays for installs that use it.

## ambibox_v2x 1.1.1

The `DRIVER` table's id is now `ambibox_v2x` instead of `ambibox-v2x`, and its version matches the catalog (it said 1.0.0 while the manifest said 1.1.0). FTW compares the id of its bundled copy with the signed channel's to decide which file runs; the old spelling kept them from matching. No behaviour change.

## ferroamp_dc2_v2x 2.1.1

The `DRIVER` table's id is now `ferroamp_dc2_v2x` instead of `ferroamp-dc2-v2x`, and its version matches the catalog (it said 1.1.0 while the manifest said 2.1.0). JSON payloads are decoded through `pcall`, like every other MQTT driver; a bad payload is still logged and ignored. Control logic is unchanged. Hardware-in-the-loop testing is still pending before stable.

## 50-125k-svk 0.2.4

Drop the Blixt L1 `DRIVER_MANIFEST` table. FTW never read it, and this repository no longer builds packages for other products. No behaviour change.

## 50-125k-svk-ac-slew 0.2.5

Drop the Blixt L1 `DRIVER_MANIFEST` table. FTW never read it, and this repository no longer builds packages for other products. No behaviour change.

## 50-125k-svk-slew 0.1.13

Drop the Blixt L1 `DRIVER_MANIFEST` table. FTW never read it, and this repository no longer builds packages for other products. No behaviour change.

## acuvim 0.4.3

Drop the Blixt L1 `DRIVER_MANIFEST` table. FTW never read it, and this repository no longer builds packages for other products. No behaviour change.

## deye-svk 0.2.2

Drop the Blixt L1 `DRIVER_MANIFEST` table. FTW never read it, and this repository no longer builds packages for other products. No behaviour change.

## foxess_h3_smart 0.9.6

Drop the Blixt L1 `DRIVER_MANIFEST` table. FTW never read it, and this repository no longer builds packages for other products. No behaviour change.

## konja-261-svk 0.3.2

Drop the Blixt L1 `DRIVER_MANIFEST` table. FTW never read it, and this repository no longer builds packages for other products. No behaviour change.

## easee_cloud 1.3.3

Omit `power_observed_at` when the power is unchanged since the last poll, so the host stamps the reading on arrival. Easee records TotalPower only when it changes, so a steady charge kept an old timestamp; FTW took it as a stale charger after three minutes and stopped the car every few minutes all night ([srcfl/ftw#1417](https://github.com/srcfl/ftw/pull/1417)). A new value still carries Easee's source time, and an offline charger (op_mode 0) still emits no sample.

## easee_cloud 1.3.2

Restore the current session after restart even when Easee fills sessionEnd during a pause. Keep the ID when the car stops drawing; revoke it on a real unplug. Retain each measurement's source time and omit an old no-current reason while fresh charging power flows. Cloud offline state no longer reports a cable unplug.

Recheck session identity after offline or unreadable observations. Spread failed session lookups across the hour, with an earlier attempt when charging starts or the session changes.

All notable changes to drivers in this repository are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Driver versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Removed

- **The Device Support package pilot and its format.** This is FTW's driver repository, and the pilot gave each packaged driver a third version line beside the catalog `DRIVER` version and the manifest version, under a package id that could not contain `_` where the catalog id does. Nothing published or consumed it: the release workflow never called the packager, CI built unsigned candidates only, and no release carries a package or index asset. Removed: `packages/v1/` (recipes for esphome-dsmr, foxess_h3_smart, pixii, sdm630 and sungrow, and the separate `pixii` and `sungrow` target files), `tools/driver_package.py`, `tools/build_candidate.py`, `tools/derive_sungrow_ftw_observe.py`, `make package-driver`, the `packages` CI job, the package-v1 specs and every `sourceful.driver-*` JSON schema, the driver inventory and Blixt reference specs, `package_id`, `candidate_package_version`, `stable_package_version` and `control_enabled` from `support-status.json`, and the four `support-status-overrides.json` entries (pixii, goodwe, sdm630, sungrow) that described the pilot's own package targets and candidate versions. The catalog page loses its always-empty "Stable package" column and those notes. `spec/control-runtime-v2.md` keeps only FTW Core's v2 command interface, and `spec/signing.md` only the FTW channel. Tests that ran a rule against both a catalog driver and its package target now run it against the catalog driver only. No driver source or version changed. A package can be rebuilt from the catalog driver the day one is needed; git history keeps the pilot at 489c937

### Added
- **nibe_local** 1.2.0 — the driver's first write path, and deliberately its only one: the pump's native **Solar PV surplus feed** ([srcfl/ftw#537](https://github.com/srcfl/ftw/issues/537)). The S-series was built to take a live "available solar power" number from NIBE's Modbus accessory (registers 2107/2109) and soak the surplus into heating and hot water using owner-tuned offsets; FTW now acts as that accessory. Control-by-hint: the pump's firmware decides what to do with the number, so a wrong value degrades to wasted comfort, never to unsafe operation. Off by default and triple-gated — host `capabilities.http.allow_write`, driver `write.solar_pv: true` with a mandatory `write.max_w` clamp ceiling, and the owner-side enable on the pump itself. The pump's timeout for a silently stopped feed is undocumented, so the driver does not lean on it: a dead-man's switch clears the feed when commands stop, `driver_default_mode` clears it on watchdog/stale-meter/stop, and a startup sweep clears a feed a crashed run left behind — and the sweep stays armed even when a config mistake (missing `max_w`) refuses new writes. All of that runs only while FTW runs, so the driver header documents the decommission step (turn 2107 off, or set the API read-only in menu 7.5.15) for the day it does not. The write API's most dangerous habit is covered too: the Local REST API rejects writes *inside an HTTP 200* ("error: read only value"), which the driver surfaces as an actionable error naming the installer menu (7.5.15) instead of reporting success. Requires `host.http_patch` from the FTW core; on older cores the driver states so and stays read-only. The `DRIVER` block declares the path as `write_capabilities = { "solar_pv" }`, which is what lets a host offer a switch for it: FTW's Settings screen renders the feed's controls only for a driver that states it has a write path, so the alternative was an owner hand-editing two keys in `config.yaml` to use the feature at all

### Fixed

- **`fronius_smart_meter` 2.1.2** — `read_f32` returns nil on a failed / given-up register instead of fabricating 0; when total AC power (40098) is missing the poll emits neither meter nor meter metrics. Optional phase/energy fields omit nil rather than coercing to 0. Declares `read_only = true`.
- **`tesla_vehicle` 0.2.2** — `emit_last` sets `soc_fresh = false` so a cached SoC replay is not treated as a fresh observation by the FTW host.
- **`zuidwijk_p1` 1.1.1** — emit `p1_crc_errors` only after a valid frame (silence no longer keeps driver health alive on a CRC metric alone); skip the meter emit when both import and export power OBIS (`1.7.0` / `2.7.0`) are missing. Declares `read_only = true`; manifest `control` corrected to false.
- **`pixii` 2.1.4** — serial probe in `driver_poll` no longer gates on an unset `ok` local (the branch was permanently false, so `host.set_sn` never ran).
- **`easee_cloud` 1.3.1** — declares `config_secrets = { "password" }`; `driver_default_mode` now pauses charging and writes `dynamicChargerCurrent = 0` so FTW loss of steer stands the charger down.
- **`ferroamp` 2.1.2** — when `config.serial` is a non-empty string, call `host.set_sn`; MQTT telemetry still carries no hub serial, so identity otherwise falls back to the endpoint.

### Changed

- **`foxess_h3_smart`** — `manifests/foxess_h3_smart.yaml`'s `upstream_docs` now points at the two `nathanmarlor/foxess_modbus` source files that actually carry the register map (`entity_descriptions.py`, `remote_control_description.py`) instead of the repo's root page. The root page's raw bytes include star/fork counts and relative commit timestamps that churn on their own, which had produced six false-positive `upstream-doc-changed` issues in a row with no real register change underneath (#87, #101, #104, #109, #119, #125). Closes #129. `upstream_docs` is descriptive metadata only — not copied into `index.yaml` and never part of the signed artifact — so no driver version bump applies (per `spec/manifest-v2.md`).
- **Read-only hybrids / meters declare `read_only = true`:** `sonnen` 2.0.3 (plus no-op `driver_command` / `driver_default_mode`), `goodwe` 2.1.2, `growatt` 2.1.2, `sofar` 2.1.2, `kostal` 2.1.2, `sma` 2.1.2, `victron` 2.1.2, `fronius` 2.1.2, `pixii_pv` 0.3.1, `solis_string` 1.1.2, `tibber` 1.1.2 (also `http_hosts = { "api.tibber.com" }`).

### Added

- **`zaptec_cloud` 0.1.0** — Zaptec Go / Go 2 / Pro via Zaptec Cloud REST API, promoted from FTW testdata. `read_only = true` (EV commands accepted as no-op success so the planner does not mark failed): review before merge found the control path's `ev_set_current` computed the requested current from the phase count *before* applying a same-call phase change, and no live charger has exercised pause/resume/current end-to-end. Re-add control once that ordering is fixed and hardware-verified per `AGENTS.md`.
- **`tesla_wall_connector` 0.1.0** — Tesla Wall Connector Gen 3 local HTTP observation driver, promoted from FTW testdata. `read_only = true` (EV commands accepted as no-op success so the planner does not mark failed).

### Fixed

- **The channel build now carries `config_secrets` into the generated header, so a box no longer masks nothing.** `tools/ftw_repository.py` prepends a generated `DRIVER = { … }` block ahead of the source's own, and FTW core parses only the first block it finds (`extractDriverBlock`). The generated block never copied `config_secrets`, so any driver declaring it — `myuplink`, `nibe_local`, `sonnen`, `tibber` — published a catalog entry with nothing to mask: `GET /api/config` on a box running the channel build returned `myuplink`'s `client_secret` and `refresh_token` in clear text, confirmed on a live installation. The source block further down still declared the field correctly, which is exactly why nothing caught this in a source-level review. `test_config_secrets_reach_the_generated_header` holds the generated header to it. Fixes #106.
- **myuplink** 1.2.2, **nibe_local** 1.1.4, **sonnen** 2.0.2, **tibber** 1.1.1 — patch bump only. The `config_secrets` fix above changes these four drivers' published artifact bytes (the signed channel now emits their `config_secrets` list in the generated header), so the signed channel's own version rule requires a new version to publish it under. No Lua source changed.

### Changed

- **`saj` 1.2.0** — replace the untested input-0x10xx stub with the SAJ H2-Protocol holding map used by evcc `saj-h2` and the community Home Assistant integration. Identity from `0x8F00`, live PV/battery/grid power from `0x40A5`/`0x40A6`/`0x40AD`, per-phase meter from `0x4031`, and battery SoC/voltage/current only when the `0xA000` BMS block reports a pack (`BatNum` and `BatOnline` both non-zero). A missed live-power read emits nothing rather than a fabricated zero-watt site; an AS2 string inverter or a PV-only H2 no longer appears as an empty battery the planner can dispatch into. Battery power is negated at the boundary (vendor discharge-positive). Control stays off until a named H2/HS2 proves held zero — the protocol's AppMode/passive registers are documented in the driver and not written.

- **`easee_cloud` 1.3.0** — verify an active energy session before core can retain a confirmed battery level across restart. Keep that identity through pauses in the same driver process, but clear it on completion until a new active session proves its identity. An offline car may need its battery level confirmed after completion or restart; do not reuse another car's level. Match equivalent UTC timestamp formats from both session APIs. Failed or empty observations emit no telemetry. Invalid session payloads omit the identity while keeping fresh charger readings.

- **easee_cloud** 1.2.0 — emit `request_active`: false only when the vehicle
  side has explicitly stopped requesting current (Easee `reasonForNoCurrent`
  50, or `op_mode` 4 "completed"); every box-ordered pause (52/53/100, pending
  authorization, schedules, fuse limits) stays true. Lets the FTW host tell
  "the car declined" from "we paused it": the session-completion latch stops
  the planner allocating energy to a full car, a manual Start hold
  auto-releases instead of offering power all night, and the
  charging-interrupted notification stops firing on the car's own
  renegotiation bursts. Field-observed 2026-08-29: a car at its own charge
  limit held reason 50 overnight while the box kept offering 11 kW and paged
  the operator twice.

- **zap** 3.1.0 — P1/HAN remains the default. `read_pv` and `read_battery` are opt-in, read-only ingest of devices Zap already talks to (closed inverter Modbus, or an RS-485 bus Zap owns). Off by default so a native FTW driver is not doubled. The driver still never writes. Chargers stay out: add those in FTW.
- **`nibe_local` 1.1.3** — heat-pump diagnostic metrics convert vendor kW/kWh to W/Wh at emit (case and surrounding spaces folded, so `kW ` still converts). Headline names `hp_energy_consumed_kwh` and `hp_energy_produced_kwh` stay so existing series keys do not move; the unit field is Wh. `DRIVER.read_only = true` so the signed artifact matches the observe-only command path. HTTP GET and JSON decode wrap in `pcall`.
- **`myuplink` 1.2.1** — bulk kW/kWh points and the `hp_power_w` headline convert to W/Wh at emit. There are no `hp_energy_*_kwh` headlines; energy, if the pump reports it, is a sanitized bulk name with unit Wh.
- **acuvim** 0.4.2, **50-125k-svk** 0.2.3, **50-125k-svk-slew** 0.1.12,
  **50-125k-svk-ac-slew** 0.2.4, **deye-svk** 0.2.1, **konja-261-svk** 0.3.1 —
  comments and metadata only: remove references to internal services and
  test-site names from `verification_notes`, manifest notes and source
  comments. No behaviour change.

### Added
- **acuvim** 0.4.1 — Accuenergy Acuvim II three-phase revenue-grade meter,
  migrated from the Blixt L1 driver source (POI meter on Blixt
  SvK sites). One bundled FC03 float32 block + a bounded probe of the
  0x4048 energy block; emits canonical `meter.W`.
- **konja-261-svk** 0.3.0 — Konja Power MG-series 261 kWh / 125 kW C&I BESS (MG500 EMS + Enjoy Power PCS) via Modbus TCP :1502 — SvK FCR/FFR test driver, 20 Hz poll. Migrated from the Blixt L1 driver source; catalog header, canonical emit keys, bounded poll-read retry, no telemetry on bus loss, portable write check and bounded unprompted default mode added — control path unchanged. Community tier, `control_enabled: false`.
- **deye-svk** 0.2.0 — Deye three-phase hybrid via Modbus RTU — lean single-read SvK fast-poll variant with the deye@2.4.4 Remote Mode control path verbatim. Migrated from the Blixt L1 driver source; catalog header, canonical emit keys, bounded poll-read retry, no telemetry on bus loss, portable write check and bounded unprompted default mode added — control path unchanged. Community tier, `control_enabled: false`.
- **50-125k-svk-ac-slew** 0.2.3 — Solis S6 50-125 kW C&I hybrid — AC-stage variant of the slew driver (writes 44284/85; PV shares the AC stage). Migrated from the Blixt L1 driver source; catalog header, canonical emit keys, bounded poll-read retry, no telemetry on bus loss, portable write check and bounded unprompted default mode added — control path unchanged. Community tier, `control_enabled: false`.
- **50-125k-svk-slew** 0.1.11 — Solis S6 50-125 kW C&I hybrid via Modbus RTU — SvK battery control with configurable deactivation slew (activation immediate: FFR C-tier 0.70 s). FFR + FCR-D validated on a Blixt L1 test site. Migrated from the Blixt L1 driver source; catalog header, canonical emit keys, bounded poll-read retry, no telemetry on bus loss, portable write check and bounded unprompted default mode added — control path unchanged. Community tier, `control_enabled: false`.
- **50-125k-svk** 0.2.2 — Solis S6 50-125 kW C&I hybrid via Modbus RTU — SvK fast-frequency battery control (no slew); the base driver the slew variants derive from. FFR §4.2.2 latency runs on a Blixt L1 test site. Migrated from the Blixt L1 driver source: catalog header added above the existing `DRIVER_MANIFEST`,
  canonical `W` emit keys, bounded per-block retry on poll reads, no
  telemetry emitted on bus loss, portable write-result check, and a
  bounded unprompted `driver_default_mode` (explicit `deinit` always
  attempts the safe revert). Control path unchanged. Community tier,
  `control_enabled: false` until the control-v2 gates are met.

### Spec

- `spec/host-api-profile.json`: add the Blixt L1 control-headroom emit keys
  `battery.available_charge_W` / `available_discharge_W` and
  `inverter.available_import_W` / `available_export_W` (read verbatim by the
  L1 arbitrator clamp — no lowercase fallback), and document that `inverter`
  is a reporting stream of a battery/hybrid driver rather than a DER type.
  Emit-type tests now accept the `inverter` stream without requiring it in
  `ders`.
- `spec/host-api.md` / `spec/host-api-profile.json`: add `host.write_fc06`
  (Blixt L1) and document that `host.write` is FC16(count=1) on Blixt L1 but
  FC06 on FTW, and that the two hosts report a failed write differently (FTW
  returns an error string, Blixt raises) — with the portable check a driver
  targeting both must use.

### Fixed
- **`foxess_h3_smart` 0.9.5 — the pending-charge wait is now universal, because the BMS limit follows activity, not capability.** 0.9.4 fixed the night refusal loop but kept the instant refusal in daylight — and the same loop promptly reappeared with the sun up: a battery idle at the SoC floor under weak PV dozes off and reports no charge headroom even in daylight (two incidents on the 1K5, 2026-08-19/20, SoC 11–14%, battery 0 W, limit below the floor, sun up; the host re-commanded every 5 minutes and the fault flapped indefinitely). A floor-level limit now always accepts the charge as pending — and the pending state PROBES with a gentle 200 W charge (night: AC = −200; daylight: AC = pv − 200) rather than holding at zero, because live metric data showed the limit register follows power FLOW, not capability: 12+ minutes of flat-0 limit across politely-held sessions, while the unguarded v0.2.0 had charged 4.5 kW from the same idle state just by asking. And because the same metric showed the register staying flat 0 even while the pack demonstrably charged at the probe level, capability is read from **measured uptake** when the register is dead: the request ramps 500 W per poll while the battery follows (decaying a step on stalls, never exceeding the commanded target), the register path takes over the moment `Pwr_limit_Bat_up` actually rises, and the patience window only counts time without uptake — a pack that is charging is success in progress, while a genuinely full or cold pack sees at most 3 minutes of a 200 W request it is free to ignore. Also corrects the incident dates the 0.9.4 notes carried (August, not September)

- **`foxess_h3_smart` 0.9.4 — grid charging at night finally works.** It never had: the BMS-ceiling guard read `Pwr_limit_Bat_up` milliseconds after writing the session enable, but the inverter sleeps in standby at night and its master samples the RC block slowly (the same fact behind the 60 s timeout floor), so the register still reported the sleeping value, the guard refused, the host reverted the driver, and the release put the inverter straight back to sleep — every retry slot, all night (observed 2026-08-18/19: five hours of refusals at 10% SoC with a 20 °C pack; the unguarded v0.2.0 had night-imported happily, and the reference implementation drives the session continuously rather than gate on a first read). A night charge that meets a floor-level limit is now **accepted as pending**: the driver holds AC = 0 — no import, no discharge, session keeping the inverter awake — re-reads the limit every poll, applies the true setpoint the moment the BMS wakes, and gives up only after a 3-minute patience window (a genuine cold/fault hold). Daylight behaviour unchanged: an awake inverter reporting a floor-level limit is a real refusal. The v2 entrypoint returns `accepted` / `charge_pending_bms_wake` for the pending state — the contract's word for "heard you, not done yet". New metric `foxess_bms_charge_limit_w` every poll, so the next BMS mood swing is a time series instead of a mystery

### Changed
- **`huawei` 2.1.2 and `ferroamp_modbus` 2.1.2 are now telemetry-only.** Both drivers exposed battery control without a hardware-verified way to hold 0 W: Huawei's stop command returned the inverter to self-consumption, and Ferroamp Modbus selected auto mode. FTW uses 0 W as an enforced battery hold, so either path could let native charging continue during an idle plan slot. The Lua boundary now refuses every command and performs no writes during command, default or cleanup. Huawei control can return after a SUN2000/LUNA2000 test proves held charge, discharge and zero plus a safe release. Ferroamp control remains available through the hardware-verified MQTT driver; its Modbus path needs the same proof before it can write again.
- **zap** 3.0.0 — **Zap is the P1/HAN site meter for FTW, nothing else.** The previous driver ingested every PV, battery and V2X DER attached to the gateway. That let people add an inverter to Zap and then pull it into FTW through Zap as a proxy, which is unnecessary and not recommended. The driver now reads the P1/HAN meter only. If Zap also lists an inverter, battery or charger, it logs that and tells the operator to add those devices in FTW with their own drivers. `disable_pv` / `disable_battery` / `disable_v2x` go away because those DERs are no longer read. Sites that used Zap as the only path for an inverter or battery will lose that telemetry until they add the native FTW driver.

### Removed
- **`foxess` (H1/H3 11000-range map) — removed untested.** Every tested_devices entry said "Community driver, untested", and no hardware has ever validated the map. This is not a clean supersession: `foxess_h3_smart` covers the 1K5-HI and H3-Smart families, not the H1 / H3 / H3-PRO / AIO-H3 families the old driver claimed — those lose their only, unvalidated, listing. The removal is still right on this vendor's hardware behaviour: a Fox ESS inverter answers unknown registers with silence, so a wrong-map driver produces no error, only timeouts — a real 1K5 answered none of the 11000-range map, and the catalog offering it anyway cost that operator a full "device not supported" detour. A catalog that reports what is known must not list a map nobody has seen answer. H1-range coverage can return the way H3-Smart did: a driver written against hardware someone actually has.

### Changed
- **`myuplink` 1.2.0** — wraps cloud HTTP and JSON calls in `pcall`, so a failed request or malformed response returns the driver's retry path. The HTTP catalog rules now use `connectivity`: local drivers keep the config host, port and `http://` scheme, while cloud drivers use their vendor endpoint. The driver contract also accepts `host.emit_metric` for metrics-only drivers.
- **`foxess_h3_smart` 0.9.3** — records the verifier and the last hardware-test date beside its existing production claim, so FTW can include it in the offline recovery bundle without rejecting incomplete verification metadata. The evidence is unchanged: four days on one 1K5-HI-10-V1; H3-Smart hardware remains untested
- **The channel now repeats a reviewed verification claim instead of stamping every artifact "untested".** `tools/ftw_repository.py` hardcoded `verification_status: experimental` into every published artifact — a sound default when 80 unverified community ports were imported wholesale, and wrong the moment a driver earned a hardware-validated `production` status the review accepted. The builder now carries the DRIVER block's status (and its notes) into the artifact when the declared status is `production` or `beta` — a checkable claim a reviewer gated — and keeps the conservative default for everything else, which also keeps every already-published untested driver's bytes unchanged. A published version names a set of bytes, so the nine drivers whose artifacts change get patch bumps: `ctek` 0.3.2, `ctek_v2` 0.3.2, `easee_cloud` 1.1.1, `ferroamp` 2.1.1, `foxess_h3_smart` 0.9.2, `nibe_local` 1.1.2, `sungrow` 1.5.8, `tesla_vehicle` 0.2.1, `zap` 2.0.2
- **`foxess_h3_smart` 0.9.1** — `verification_status` moves `experimental` → `production` ("verified on hardware" in the FTW UI), with `verification_notes` recording exactly what was verified and on what: telemetry, battery dispatch in all three regimes, and PV curtailment on a 1K5-HI-10-V1 over multi-day operation — and that the H3-Smart family shares the map but remains untested on H3-Smart hardware. Header and description drop the "local control build" framing that stopped being true when the channel shipped it

### Added
- **`foxess_h3_smart` 0.9.0** — battery control through the vendor remote-control block, hardware-validated in charge, discharge and hold on a 1K5-HI-10-V1. The setpoint at 46003/46004 is the inverter's AC active power, export-positive — not battery power and not a grid target — so the driver translates `vendor = pv × PV_AC_EFF − battery_target` and guards the charge path: BMS ceiling (46018/46019) minus a 200 W margin, a daylight split on PV string voltage, a one-cycle 0 W pause on import/export sign crossings, and charge refusal at SoC ≥ 99% (the inverter ignores its own Max SoC under remote control). Zero is a held setpoint, not a release — releasing let native self-use surge charging back against the host's ceiling in a ~90 s limit cycle. Two dead-man's switches: the vendor timeout at 46002 (≥ 60 s — the master samples that block slowly and a shorter session expires unseen) and a 60 s driver-side command lease; `driver_default_mode` releases remote control explicitly and SELF_USE is the only fallback work mode. `PV_AC_EFF = 0.977` is calibrated from two held-zero hardware points (−70 W residual at 2455 W PV, +71 W at 4025 W) — the efficiency curve rises with load, so one constant lands within ±25 W across the daytime range, erring toward a few watts of charge rather than a steady drain. 0.8.0 adds `pv-curtail` (`curtail` / `curtail_disable`), gated on the operator's `supports_pv_curtail` opt-in: the cap is a ceiling on the same AC setpoint — on a hybrid, PV beyond the cap charges the battery first (up to the live BMS limit) and genuine curtailment begins past that, which is the ordering the negative-export guard wants; a curtail-only session holds battery-at-zero under the ceiling in daylight and stands down at night so it cannot block self-use discharge. 0.9.0 implements the **control v2 contract** (srcfl/ftw#738/#741) — `driver_command_v2` / `driver_default_mode_v2` return structured results whose "applied"/"defaulted" claims the host verifies against its own write-scope evidence (write ack + setpoint readback), and default mode always writes the release and reads it back; the v1 entrypoints remain for local operator builds, whose default mode keeps the skip-if-not-ours courtesy toward FoxESS-app schedule periods. The migration also surfaced that the host's write bindings return error strings rather than raising, so a bare `pcall` around a write reports failure as success — every write now checks both layers. `drivers/tests/test_foxess_h3_smart_control.py` holds the v2 results to the contract: statuses, codes, device_state, evidence lists, and the registers actually written. Also since 0.1.0: per-phase grid CT (voltage, power, amps per phase), lifetime energy counters, inverter temperature and state metrics, and a fault-code latch on 39067..39069
- **A driver-authoring rule for the hybrid inverter that has no battery** — *A hybrid inverter may have no battery* in `docs/WRITING-A-DRIVER.md`, and rule 8 in `drivers/lua/GUIDELINES.md`. The existing rules cover a read that **failed**; this is the case where nothing failed — the device is healthy, every register answered, and the battery still is not there. Nearly every hybrid inverter is sold both with storage and without it under one model number and one register map, so a PV-only site is not an edge case, it is half the product line. The SG12RT already cited at the top of that document is this same fact arriving as an outage rather than as a wrong number. The rule: fill each battery field only from a register that answered, emit the DER only when at least one did, and **detect** it rather than reading it off the model number or asking the operator to declare it — the site nobody told the driver about is exactly the one that reports wrong. Records how the absence actually arrives, which is vendor-specific and cannot be assumed from one example: registers that go silent (Sigenergy), that answer a plain zero, that answer `0xFFFF`/`0x7FFFFFFF`/NaN (`sma` and `solis` already carry sentinel helpers), or that fault
- The rule is stated with the catalog measured rather than asserted: **24 drivers emit both `pv` and `battery`, and 20 of them emit the battery DER with no guard on whether any battery register answered.** Two of the 20 (`ferroamp`, `zap`) gate it on configuration or on API discovery instead — better than nothing, and still not detection, which is why the rule names the difference. `sigenergy` 1.1.3 below is the worked example of the fix. The other 19 are not touched here: each is its own driver, its own register map and its own version, and a sweep that changes nineteen drivers at once is not reviewable
- **`ders` deliberately stays as it is** in all of them. It describes what a driver can produce, not what one site has, and it reaches the signed artifact — so removing `battery` from a hybrid's manifest would cost a version and describe the driver less accurately than before
- **`foxess_h3_smart` 0.1.0** — Fox ESS inverters on the H3-Smart register map: the 1K5-HI three-phase hybrid series (model strings like `1K5-HI-10-V1`) and the H3-Smart family that shares the map. The existing `foxess` driver speaks the H1/H3 11000-range map, and a 1K5 answers none of it — this hardware replies to an unknown register with silence rather than a Modbus exception, so the wrong map does not even fail loudly. Registers follow nathanmarlor/foxess_modbus (`Inv.H3_SMART`, recorded in `upstream_docs`); telemetry was validated against 1K5-HI-10-V1 hardware — PV string power agrees with V×A within 0.5%, and pv + battery + load balances the grid CT within inverter losses. Read-only. The BMS block (37609..37620) only answers single-register reads and is read that way; every block gives up after three consecutive failures rather than paying a failed read on every poll. `drivers/tests/test_foxess_h3_smart.py` replays the hardware capture and holds the emitted signs and scales to the site convention. The Lua harness gained `host.set_model` and `host.decode_string` — both in the host profile, neither in the mock until a driver finally called them
- **Every manifest now states where its driver talks, and what a manufacturer demands before it will talk at all** — `connectivity: local | cloud` plus an optional `setup:` list. `protocol` answered neither question: `nibe_local` and `myuplink` are both `protocol: http` and both read a NIBE heat pump, and they are opposites — one reads the pump over the LAN, the other reads NIBE's cloud. Backfilled across all 80 drivers from what the sources do: **77 local, 3 cloud** (`myuplink`, `easee_cloud`, `tibber`, the only drivers that hardcode a vendor endpoint — every other HTTP driver builds its base URL from config, and all 51 Modbus, 8 MQTT and 4 serial drivers name a vendor only as `homepage`)
- `setup` is the second axis and the more interesting one, because a driver can be `local` and still locked until somebody unlocks the interface. `device_screen` (nibe_local, enabled in the pump's own installer menu — no app, no account, confirmed on an S735), `device_ui` (sonnen's JSON API and token, CTEK's `ModbusTCPEnable`), `installer` (sma_pv's "one-time installer step in the WebUI / Sunny Portal"), `vendor_portal` (the three cloud drivers), `bridge` (heishamon, opendtu ×2, esphome_dsmr ×2, tesla_vehicle's TeslaBleHttpProxy, zuidwijk_p1, and goodwe's required dongle). 17 drivers carry a recorded gate; 63 do not
- **An absent `setup` means unrecorded, and the page says exactly that.** It renders "Not recorded", never "Nothing to set up", and a driver with none drops out of the setup filter rather than passing as though it needed nothing. Only `setup: [none]` is a claim, and nothing claims it yet. The same reason `verification_status` is never flattened into a "verified" tick: the catalog reports what is known, not what would look complete
- `tests/test_connectivity.py` keeps `connectivity` checkable rather than decorative. A cloud endpoint has to be hardcoded — there is nowhere else for it to come from — while a LAN address arrives from config, so the test reads that asymmetry: a driver claiming `local` must build no request against a public hostname, and one claiming `cloud` must name the service it needs. On the current catalog it separates exactly the three cloud drivers from the other 77. It also requires a cloud driver to record what its vendor demands, so nobody meets the account requirement only after installing
- The catalog page gains a **Reach** column and two filter groups, putting "works without the internet" and "needs a bridge device" one click away. Neither field reaches the signed artifact — `_load_channel` copies an explicit allowlist and these are not in it — so unlike `ders`, correcting one costs no driver version
- **`upstream_docs`** — an optional manifest field (`url`, `title`, `kind`, `url_stability`) naming the vendor documents a driver was built against — a register map, a parameter changelog — at a semi-persistent URL. A driver decodes a device by following that document; when it moves upstream, the driver can fall behind and nobody notices for months. Recording the URL lets a watcher poll it and flag the driver for review. `url_stability` (`committed`/`stable`/`volatile`/`unknown`) records whether the manufacturer keeps the URL put, so a broken `stable` link reads as a real signal and a broken `volatile` one as routine. `nibe_local` and `myuplink` are the first to declare it, both pointing at NIBE's myUplink register changelog. `tools/validate_manifest.py` holds each entry to an `http(s)` URL and known `kind`/`url_stability` values; the field is descriptive metadata only and never reaches `index.yaml` or how a driver installs. Specified in `spec/manifest-v2.md` (V2.3), and `docs/WRITING-A-DRIVER.md` and `AGENTS.md` now tell a driver author to record it beside the older instruction to write down what they learned about the registers — where the knowledge came from is the half that was never asked for, and a field nobody is told to populate stays at two manifests out of 80. Both say what it cannot do: a document behind a login is not fetchable and belongs in a driver comment instead. Tested in `tests/test_upstream_docs.py`
- **`watch-upstream-docs`** — the automation half of `upstream_docs`. `tools/check_upstream_docs.py` fetches every watched URL, hashes it, and diffs it against a committed baseline (`upstream-docs-state.json`); the weekly `.github/workflows/watch-upstream-docs.yml` opens a tracking issue when a document changes (registers to review) or goes missing (link rotted), weighted by `url_stability`. It notifies **once** per event — a change updates the baseline so it can't re-fire, an outage alerts only on crossing a three-run failure threshold, and the workflow skips a title that already has an open issue. Detection is a raw-byte hash, so a flagged change is a prompt to look, not proof the registers moved — the issue says so. Tested in `tests/test_upstream_docs_watch.py`
- **The catalog page shows the vendor documents a driver was decoded from.** `upstream_docs` reached the manifests and the weekly watcher but never the page, so the one artefact most readers actually open still named 80 drivers without saying where any of them came from — and the field's whole purpose is to make that source findable again. Each declared document is now a link in the driver's card, under its title, with the kind (`Changelog`, `Register map`, …) and what `url_stability` claims. The stability wording is spelled out rather than printed as the bare enum: "stable" beside a link reads as a promise that the *registers* are settled, which is the opposite of why the field exists, so the page says "URL stable in practice". A short note explains that a flagged change is a prompt to review, not evidence the driver is wrong. Document titles join the search index, so the changelog a driver follows is findable by name. The generator re-checks the `http(s)` scheme it renders — `validate_manifest.py` holds the same line, but it is a different tool run at a different time, and this is the one place where the value becomes an `href` somebody clicks. `test_the_card_renders_the_documents_it_collects` guards the rendering rather than the payload, because collecting the documents and silently dropping them from the card is exactly the state that made this necessary
- **The release's version rule now runs on every pull request, where it can still be acted on.** The signed channel refuses to republish changed artifact bytes under a version it has already published — the rule that makes a version name a set of bytes an operator can pin. Asking it needed the published channel, so it only ever ran from the release job on `main`, *after* the merge: #53 merged with five green checks and took the release down, and the repair (#55) had to be a second pull request against a `main` that was already broken. Nothing about the question needs the signing key, though — the published manifest is a release asset and its signature verifies with the public key — so `ftw_repository.py check-versions` builds the artifacts in memory, signs nothing, and answers exactly what the release would. The new `signed channel accepts this tree` job runs it on every pull request, including from forks, which need no secret to read a public asset. It reports **every** colliding driver rather than the first, each with the `make bump-driver` command that fixes it. `_version_collisions` is the single statement of the rule that both the release and this check read, and `test_check_versions_answers_what_the_release_would_answer` holds them to the same verdict on the same tree — a rule stated twice is a rule that drifts, and a check that drifts from the release is worse than no check. `test_check_versions_catches_a_manifest_only_edit` is #53 in the shape it arrived in: a manifest field corrected, no Lua touched, and the bytes moved anyway

### Fixed
- **`sigenergy` 1.1.3 — a plant with no storage reported a battery sitting at 0%.** The two ESS registers (30014 SOC, 30037 power) are the only ones this driver reads that a Sigenergy plant can lack: every hybrid model in the range is sold without storage as well as with it, and on such a plant neither register answers. `probe_read` already handled that correctly, returning `nil` after three tries and then leaving the register alone — but the emit below it ignored the result, defaulted both fields to zero and published them anyway. Zero is not "no battery": it is an empty pack that can absorb charge, and it is indistinguishable from a real one that has just run flat, so nothing downstream could tell the two apart. The fields are now filled only from registers that answered, and the DER is emitted only when at least one did — the shape `ambibox` uses for its own conditional battery, with the per-field guards `pixii` and `ferroamp_modbus` use. A plant with storage is unaffected
- **Found on a Sigen PV 50M1-HYA commissioned PV-only.** Table 2-1 of the Sigenergy Modbus Protocol (V2.9) files that model under **`Hybrid Inv.`**, not `PV Inv.` — plain `Sigen PV 50M1` without the `-HYA` suffix is the `PV Inv.` entry — so every register this driver touches is one the model implements, and the PV, grid-sensor and PV-curtailment paths all work on it. Only the ESS half is silent, which is what made the phantom visible: the driver was otherwise entirely healthy on that hardware. `ders` is deliberately unchanged — the driver does produce a battery on a plant that has one, and the manifest describes the driver rather than any one site
- **The control path is left for a separate change.** `driver_command("battery", …)` still writes 40031/40032/40034 on a plant with no ESS, where 40032 and 40034 are not implemented. That is the same root cause, but control changes carry their own review and hardware bar here, and this fix is what stops the planner being told there is a battery to dispatch in the first place
- **Five drivers were badged **Control** on the catalog page while being incapable of it.** `myuplink`, `nibe_local`, `pixii_pv`, `solis_string` and `tibber` all declared `control: true`, and all five have a `driver_command` that refuses unconditionally — four of them saying so in a comment on the line above the `return false`: *"Read-only: no actuation"*, *"Tibber Pulse is a read-only meter; no control surface"*. The page's **Control** badge is the first thing an owner reads when deciding whether a driver can run their heat pump or their battery, and for these five it promised something the code refuses. All five are now `control: false`, which is what their sources have said all along. No Lua changed and no artifact bytes moved — `control` is not among the fields the channel copies into the signed artifact — so no driver version had to move either
- `tests/test_control_claims.py` compares the claim against the code, which nothing did before. A `driver_command` that calls nothing cannot reach a write however it is invoked, so a manifest declaring control over one is making a claim its own entrypoint refuses. Reverting any of the five to `control: true` fails it by name, with the two ways out stated. It also asserts that at least 20 drivers still read as controlling, because a guard that quietly stops recognising anything passes exactly as loudly as one that works — a bug the guard's own unit test caught while it was being written, when the regex counted `function driver_command(` as a call and so found every driver busy
- **`nibe_local` was filed as a meter.** Its manifest declared `ders: [meter]`; it reads a NIBE S-series heat pump. The driver emits nothing but metrics — `hp_power_w`, `hp_used_power_w`, the temperatures and the lifetime energy counters, all through `host.emit_metric` and never through `host.emit("meter", …)` — which its header states is deliberate, so that a pump's electrical draw cannot double-count against the site's real grid meter. The catalog was advertising a DER the driver does not provide, and the published page (#51) badges and filters on exactly that field: the pump sat under **Meter** and was absent from **Heat pump**, where an owner looking for it would start. Now `ders: [heatpump]`, matching `heishamon` — the other metric-only heat pump, which has been filed that way since it landed. The Lua source and its `sha256` are untouched, so the driver a host runs is byte-for-byte the one it ran before
- **`nibe_local`** 1.1.0 → 1.1.1 — **the version has to move anyway, because the signed artifact carries this metadata.** `ders` is not catalog-only decoration: `_load_channel` copies it into the artifact's `capabilities` and the channel publishes source and metadata as one signed file, so correcting the field changed the published bytes. The channel then refused the release — `error: nibe_local: changed artifact needs a higher version than 1.1.0` — and it was right to, since that immutability is what lets an operator name the bytes a site is running. A patch rather than a minor: no register, field or emitted metric changed, only the DER the catalog states. The `DRIVER` table is deliberately left alone, keeping the driver byte-identical to its FTW baseline the way #29 established
- **`myuplink` was filed under no device type at all.** Its manifest declared `ders: []`, so the one MyUplink cloud heat-pump driver was absent from **Heat pump** and from every other filter on the catalog page — unreachable by device type, which is how an owner looks for their pump. It is now `ders: [heatpump]`, matching the other two heat pumps. This revisits a deliberate choice: when #27 widened the DER vocabulary it set `myuplink` to none, reading `ders` as the emit stream a driver produces rather than the device it covers. #53 then settled the question the other way for `nibe_local`, citing `heishamon` — and the three drivers are the same case. All three report a pump through `host.emit_metric` and never call `host.emit`, `myuplink` and `heishamon` emit the same `hp_*` metric names, and two of the three already declared `heatpump`. `myuplink` was the one left behind, not the one holding the line
- **`myuplink`** 1.1.0 → 1.1.1 — the version has to move, for the reason `nibe_local` 1.1.1 did: `ders` is copied into the signed artifact's `capabilities`, so this edit changes the published bytes even though no Lua moved. Unlike #53 the channel never got the chance to refuse it — the `signed channel accepts this tree` check answered on the pull request, and putting the version back to 1.1.0 there reproduces `myuplink: changed artifact needs a higher version than 1.1.0 (published)`. A patch: no register, parameter or emitted metric changed, only the device type the catalog files it under. The `DRIVER` table is left alone, keeping the driver byte-identical to its FTW baseline the way #29 established
- **`spec/manifest-v2.md` documented four DER types where the validator accepts seven.** `ev`, `heatpump` and `vehicle` have been valid since #27 and are used by seven manifests, but the field table a driver author reads never listed them — so the spec silently disagreed with `tools/validate_manifest.py`, and the vocabulary that was missing is exactly the one `myuplink` needed. The table is now complete and says what the field means for a metrics-only driver, which is the ambiguity that produced three different answers for three drivers doing the same thing. It also records that `ders` reaches the signed artifact, so changing it costs a version

### Added
- **A published driver catalog at [srcfl.github.io/device-drivers](https://srcfl.github.io/device-drivers/)** — all 80 drivers, searchable by manufacturer or model number and filterable by device type, protocol, tier and control. `tools/generate_site.py` builds it from the manifests and the Lua sources on every push to `main`, so no copy of this data is checked in and the page cannot fall behind what a host installs. It reports hardware evidence the way the repository does rather than the way a catalog usually does: 5 drivers state they have been confirmed against physical hardware and 28 state that they have not, and `tests/test_site.py` fails the build if a driver's `verification_status` is ever rendered as a stronger claim than the driver makes

### Added
- **The flap sungrow 1.5.7 fixed is measured across the catalog, and it is not one driver — it is eleven.** `drivers/tests/refused_write_probe.lua` refuses every write a device is asked to take, then calls `driver_default_mode` eight times and counts what the driver does about it. That path runs on a timer — lease expiry, the telemetry watchdog, the stale-meter standdown, shutdown — and nothing reaching it can say no, so a driver that writes whatever the device answers keeps writing for the life of the session. **atmoce, deye, ferroamp_modbus, huawei, pixii, sigenergy, solaredge, solaredge_legacy, solaredge_pv, solinteg and solis** all reissue the same refused write on every call and never stop. sungrow is the only one that settles, and only because a customer's SG12RT forced it
- `drivers/tests/test_refused_write_settles.py` ratchets against `refused-write-baseline.json`, the way #36 did for reads: a count that rises fails, a driver not listed must be clean, and a count that falls fails until the file is updated, so the debt cannot be quietly re-borrowed. `make refused-write-report ID=<id>` prints it for one driver
- This is the write-side twin of `test_absent_register_settles.py`, and the two failures are not equally severe. A failed read fails the whole poll and takes the site offline; a refused write costs bus traffic and a log line per tick. That is why this measures the flap rather than treating every occurrence as an outage — but the log line is the one an operator reads to find the real fault, and on the SG12RT it drowned it

### Fixed
- **`host_mock.lua` was missing `host.sleep`, so two drivers could not be measured at all.** It is in `spec/host-api.md` and the real host provides it; solis and deye call it to space out writes. Lua turns a missing field into `attempt to call a nil value`, so any test reaching their write-retry path died there instead of measuring it — and both looked like they crashed in `driver_default_mode` when they do nothing of the kind. The mock now advances its clock instead of sleeping. Second time the mock has been caught lying, after #42
- `docs/WRITING-A-DRIVER.md` carries the write rule beside the read one, with the helper and the command that checks a driver before the pull request. It also says why the guard counts refusals rather than reading a model label: the device can be holding a state the driver did not set, and a label tells you nothing about that

### Fixed
- **sungrow** 1.5.7 — **The driver kept writing a register block the inverter had already refused.** An SG12RT in the field logged `self-consumption reset write failed: modbus exception function=0x06` once per watchdog tick, indefinitely. `driver_init`'s startup reset, the watchdog, `driver_cleanup` and the `deinit` action all write 13049-13051, and nothing counted how often the device said no. The EMS block now follows the rule the register reads have followed since #36: absence has to be proved, three refusals prove it, and the paths that write unprompted stop. Measured on the reported device — writes per watchdog tick went `3,3,3,3,3,3,3,3` to `3,3,0,0,0,0,0,0`, and the warn lines over eight ticks from 9 to 3
- **Deliberately not gated on `model_family`, which is the obvious fix, the one the field thread proposed, and the wrong one.** The startup reset exists because the inverter can be holding a forced state this driver did not set: a container that died mid-force, an older driver version, iSolarCloud or another EMS on the same bus. None of those care what `classify_device_type` decided, and a hybrid shipped under a device-type code the driver has not been taught is classified `string`. Skipping the release on the label leaves exactly that inverter forced with nothing left to write mode 0 back. What separates the cases is not the label but whether the device took the write: one that refuses it cannot be holding a forced state, one that accepts it keeps its release
- It also stops the question being re-argued. Whether a zero-watt command reaches the EMS block has now been settled in both directions inside one day — 1.5.4 opened it, 1.5.6 closed it again. This rule does not depend on that answer, and did not change when it flipped
- A command always attempts, however many refusals came before, and its outcome still feeds the count, so one write that lands puts the release back at once. The count lives in the process, so a restart always attempts the startup reset — the case that reset exists for — exactly as a restart re-probes a read
- While the driver is still attempting, a refused write is reported as the failure it is; reporting success over a write that did not land is the silent-failure shape #164 is about. What stops is the failure repeating forever, so the watchdog settles instead of escalating against an inverter that was never under control
- `drivers/tests/test_sungrow_model_family.py` carries the reported device as a fixture — device type 9268, no meter wired, no hybrid block, every EMS write refused. The tests separate the three candidate designs: with no bound three fail, with a `model_family` gate five fail including the stranded-inverter case, and only the refusal count passes all of them
- **The other half of that field report needs no driver change.** The same device shows `driver_poll: 2 of 9 modbus reads failed` on every poll and never comes online, which is what puts it offline. #36 already bounded those reads: reproduced against 1.4.0 they fail `2/9` on every poll forever, and against `main` they settle to `0/7` by the fourth. The site runs 1.4.0 and its update panel reads "up to date", so what it needs is FTW's pin moved, not a patch

### Fixed
- **sungrow** 1.5.6 — **the zero-power refusal is restored. 1.5.4 was wrong, on a premise that did not survive reading the driver.** The case for waving zero through was that it hands the device back to itself, so refusing it could strand an inverter in a forced state. Neither half holds. `set_battery_idle` writes EMS mode **2** — forced — with command `0xCC` and setpoint 0: it pins the battery at zero under the host's control rather than releasing it. The release is `driver_default_mode`, which FTW reaches through `SendDefault` on shutdown, lease expiry and the watchdog, never through `driver_command`, and which no guard touches. So refusing withholds nothing that is not reachable by a route that cannot refuse — while accepting put mode 2 and a setpoint back on an SG inverter that implements neither, and reported success, because the read-back that would catch it fails on that device too. That is the SG12RT bug through the one action nobody guarded
- The two sungrow copies disagree about what zero writes — the catalog driver forces idle at mode 2, the FTW v2 target hands the inverter back at mode 0 and clears the lease — and they use different register maps throughout. That belongs to the register-map review `packages/v1/sungrow/PILOT.md` already requires before the v2 target ships; its `verification_status` is `experimental` and the signed package builds from `targets/ftw-observe.lua`, so nothing there reaches hardware today. Recorded because untested drift between these two files is how Pixii's 40288 came back
- **FTW v2 target** 1.3.4 → 1.3.5 — `driver_command_v2`'s matching zero exemption is removed in the same commit. Raised so a package build cannot claim bytes under a version number that was never assigned to them

### Fixed
- **sungrow** 1.5.5 — **Startup asked a family with no battery about its battery limits.** `configure_power_limits` reads 33046, 33047 and 13057 — charge power, discharge power, and the SoC ceiling and floor — and raises the first two when the unit shipped capped. A model that named itself a string inverter answers none of them, so an SG12RT paid three failed reads on every restart to learn nothing. It now skips them. These run once rather than on every poll, so this is not the SG12RT outage returning; the reason to gate them is that they are free to gate. Each write is already conditional on its read having answered, and none of them clears a forced state
- **The wider version of this change was wrong, and the test that says so ships with it.** The first draft gated `set_self_consumption` on the same family test, covering `driver_init`'s startup reset, the watchdog, `driver_cleanup` and `deinit` — three writes at startup and three on every watchdog tick, aimed at a block the family has no use for. But since 1.5.4 a zero-watt command is accepted whatever the family, and it writes EMS mode 2. So "the device named itself a string inverter" is not proof there is nothing to release: Sungrow shipping a hybrid under a device-type code `classify_device_type` has not been taught lands in exactly that branch, takes the forced write, and is then left with no path that writes mode 0 back. Measured: mode 2 survived the watchdog and cleanup both. `test_the_release_is_still_reachable_on_a_string_inverter` fails if the gate is put back
- The two failed reads left at startup are both at 13049 and both deliberate — `set_self_consumption`'s readback, which must run on every family, and the EMS-state log, which is the one place a device misclassified as `string` while holding mode 2 would show itself
- Neither package target changes. `packages/v1/sungrow/targets/ftw.lua` maps `curtail` onto 13050 and 13049 rather than the Active Power Limitation pair, so its `driver_default_mode_v2` is the release for a curtail it accepts on a string inverter — the same reasoning again, and that register map belongs to the review `packages/v1/sungrow/PILOT.md` already requires. `packages/v1/sungrow/targets/ftw-observe.lua` is read-only by construction
- The **SG-RT** and **SG-CX** manifest notes named 1.2.1, which stopped the reads, and said nothing about the writes. They now name 1.5.3, which refuses a battery dispatch on those families, and the deliberate exception 1.5.4 made for zero

### Fixed
- **sungrow** 1.5.4 and its **FTW v2 target** 1.3.4 — **a zero-power battery command is never refused.** 1.5.3 required the model to have named itself a hybrid or a battery register to have answered, which was right for a dispatch and wrong for zero. Zero is not a dispatch: it is the host handing the device back to itself, forced mode off and setpoint nought. It arrives from the lifecycle rather than the planner, so it lands before the first poll — exactly when nothing has been confirmed. Refusing to write *stop* is a different risk from refusing to write *charge*, because a device left in a forced state stays there. On a genuine string inverter the write fails at the Modbus layer and costs nothing; the outage it prevents is a battery with no way to be told to stop. Non-zero setpoints still need evidence, so #40's hole stays shut
- **The Lua mock raised where the host returns.** `host_mock.lua` answered a failing `modbus_read` with `error()`, but FTW's binding pushes `nil` plus a message and returns — it never raises. Every driver wraps the call in `pcall` and works either way, which is why nobody noticed. Code written correctly for the real host did not: the v2 target's `v2_read_register` checks the returned error, and under the mock it threw instead, taking the whole command down rather than reporting a structured failure. The mock now returns what the host returns. Nothing broke — 3108 tests pass — which is the point: it had been lying for free

### Fixed
- **pixii** 2.1.3 — **State of charge stopped being reported, silently.** Routing every read through one helper in 2.1.2 rewrote guards of the form `if ok_x and x_regs then`, but three sites in pixii carried a third term — `if ok_soc and soc_regs and soc_regs[1] ~= nil then` — and were left alone. `ok_soc` stopped existing. In Lua an undeclared name is a global, an unassigned global is `nil`, and `nil` in a condition is false, so the branch never ran again. SoC, apparent power and reactive power vanished from the emit while the battery record kept being sent, so nothing that counted records noticed. Caught by FTW's Go suite, `TestPixiiTroubleshootingStatusAndSetpoint`, and nothing in this repository
- `drivers/tests/test_no_undefined_locals.py` holds every driver and package target to the rule the toolchain cannot: a name read but never declared. `luac -p` compiles it, the sandbox allows it, and the driver goes on emitting with one field missing. It found the three pixii sites and no others, and it is proven to fail when the bug is put back

### Fixed
- **sungrow** 1.5.3 — **Naming itself a string inverter is not the only way to have no battery.** The 1.5.1 guard tested for `model_family == "string"`, but when register 4999 never answers, detection settles on `unknown` and nothing ever says `string`, so the guard fell straight through — an SG inverter with an unreadable device-type register still got the EMS writes and still reported success. The rule is now evidence rather than labels: take a battery command when the device named itself a hybrid **or** its battery registers have answered, refuse otherwise. Found by Codex review on #39
- Deliberately **not** "refuse unless positively identified as a hybrid", which is the tightening the review suggested. An SH inverter whose 4999 is unreadable settles on `unknown` too, but its battery block answers, so the driver reads that battery and reports its SoC every five seconds. Denying control to a battery the driver is actively reading is its own outage, and `DETECT_ATTEMPTS` exists because detection giving up is common. The read path may probe its way out of `unknown` because a failed read is bounded and self-correcting; a write to a register the model does not implement is neither
- **sungrow FTW v2 target** — the identical gap, the identical fix. `driver_command_v2` also tested for `string` alone
- The v2 target had **no pytest at all** — only the Lua harness, which CI does not run. That is how Pixii's 40288 came back. One parametrised test in `drivers/tests/test_sungrow_model_family.py` now holds both files to the rule, the way #34 learned to. It pins the refusal on a named string inverter and on an unidentified one that answers no battery register, and pins both ways refusing could go too far: a hybrid must still take a battery command, named or merely observed, and a string inverter must still take a curtail

### Fixed
- **The absent-register debt is paid: 497 of 497 addresses, all 49 drivers.** `drivers/tests/absent-register-baseline.json` is empty, so `test_absent_register_settles.py` now holds every driver to the rule with no exceptions — an entry appearing there again is a regression, not a budget. Every driver reads through a bounded probe that remembers what the device did not answer and stops after three attempts. Three rather than one absorbs a transient blip without disabling a register that is really there; a restart re-probes
- **Nine reads are deliberately left unbounded, and each is correct as it stands.** Two shapes. Where a failed read already silences the driver — solaredge_legacy's SunSpec probe at 40000 and its Model 103 block at 40069, solaredge_pv's Model 103 block — the failing read *is* the honest report that the device is unreadable; bounding it would turn three slow polls into silence until someone restarts the daemon. Where a read runs only on a command — deye's `read_battery_voltage`, sungrow's curtail and battery reads, solaredge's `driver_fingerprint` — it costs the poll nothing, and bounding it would let poll-time failures veto a later command without trying. Huawei's meter register 37113 is the first shape; ctek and ctek_v2 read their API version once at startup and never again
- Three test suites carried their own copy of a contract and had drifted from it. `_extract_decode_calls` counted a nested call's comma as an argument separator. Two tests hardcoded the four-type DER vocabulary after `ev`, `heatpump` and `vehicle` were added for the promoted drivers. Each was found the same way: editing a driver for an unrelated reason cost it the `baselines/ftw` exemption, and a rule that had already been changed to allow what it does failed anyway
- The PV field vocabulary learned Solis string inverters carry four trackers rather than two, and report DC input power beside AC output — the difference is the conversion loss, which is what separates a healthy inverter from a failing one

### Fixed
- **First round against the absent-register debt: 209 of 497 addresses, 9 of 49 drivers.** **kostal** 2.1.1, **fronius** 2.1.1, **pixii** 2.1.2 (and its package target 1.2.5), **foxess** 1.1.1, **growatt** 2.1.1, **sma** 2.1.1, **deye** 2.1.1, **solis** 2.1.1, **huawei** 2.1.1, **goodwe** 2.1.1. Each now reads every register through `probe_read`, which remembers what the device did not answer and stops after three attempts. Three rather than one absorbs a transient blip without disabling a register that is really there; a restart re-probes. Measured to zero on every one, and each emits exactly what it emitted before against a device that answers everything
- **pixii** 2.1.2 — #33 covered the fourteen scale-factor reads and left twenty-three value reads behind: AC power, frequency, temperature, SoC, battery voltage and current, the meter block, the energy counters. Each still retried forever while the driver went on emitting. The package target carried seventeen of its own, so both move together — fixing one and not the other is what let the original bug come back
- Two reads are deliberately left alone, and both are correct as they stand. Huawei's meter register 37113 already emits nothing when it fails, which is the honest-failure path rather than the outage; bounding it would silence the driver permanently after three blips instead of letting it recover. Deye's `read_battery_voltage` runs only on a battery command and never during a poll, so it costs no failed poll, and bounding it would let poll-time failures veto a later charge command
- Editing ten drivers cost each its byte-identity with `baselines/ftw`, so the full catalog suite began applying to them — **473 checks that had been skipped**. All pass without further change

### Changed
- `docs/WRITING-A-DRIVER.md` carries the `probe_read` helper next to the rule it follows, and the command that checks a driver before the pull request: `make absent-register-report ID=<id>`. The rule was already written down; the code that satisfies it was not
- `test_absent_optional_registers.py` asserted an absent register is read **at most once**, which pinned the one-shot policy rather than the property. It polls six times and holds the total within the attempt budget, which proves the driver stopped rather than merely started slowly

### Fixed
- **kostal** 2.1.1 and **fronius** 2.1.1 — first payment on the absent-register debt, **54 of 497 addresses**. Both read every register through `probe_read`, which remembers what the device did not answer and stops asking after three attempts. Three rather than one absorbs a transient blip without disabling a register that is really there; a restart re-probes, so firmware that gains the register is picked up. This is the pattern sungrow already used, now written once per driver instead of at each of 27 call sites. Measured with the probe: kostal 27 → 0, fronius 27 → 0, and both emit exactly what they emitted before against a device that answers everything
- Editing the two cost them byte-identity with `baselines/ftw`, so the full catalog suite began applying to them — 96 checks that had been skipped. Both pass without further change
- **sungrow** 1.5.1 — **The string-inverter guard, returning, on the write path this time.** `driver_command` accepted a `battery` setpoint on a model the driver had already classified as a string inverter. That is not a no-op: it wrote forced mode to 13049, a force command to 13050 and a setpoint to 13051 — a register block an SG model does not implement — and then answered **success**, because the read-back that would have caught it fails on such a device and a failed read-back is assumed transient. So the host recorded an applied setpoint, renewed the lease on it, and the planner went on dispatching a battery that is not there. It now refuses with `no_battery`, the same code `packages/v1/sungrow/targets/ftw.lua` already returns, and writes nothing. Curtail is untouched: an SG inverter has no battery, but it does have PV
- This guard shipped once already, in #17 as part of 1.2.1 — `if model_family == "string" then return false end`, with the comment explaining why. Promoting FTW's drivers in #27 replaced the catalog file wholesale and took it out. #29 restored the **read** half at 1.4.0 and stopped there. The guard survived in the FTW v2 target, whose own test was green throughout. Third time this shape of regression reaches the catalog driver, after Pixii's 40288 and SolarEdge legacy's 40123, and the third time a package target's green test hid it
- `drivers/tests/lua_harness/` caught this and gated nothing, because CI runs pytest and not the Lua harness. The guard now lives in `drivers/tests/test_sungrow_model_family.py`, which runs. It pins the refusal, the code and the reason in the log, and pins the two ways refusing could go too far: a hybrid must still take a battery command, and a string inverter must still take a curtail
- **sigenergy** 1.1.1 — Removed the ESS State of Health read at register 30087 (`input`, U16, gain 10). The result was thrown away; nothing in `spec/host-api.md`, the canonical battery keys or `test_emit_fields.py` has anywhere to put SoH, and the read cost a failed Modbus round trip every poll once the register went unanswered. `drivers/tests/absent-register-baseline.json` sigenergy count drops from 6 to 5.

### Added
- **The flap that took Pixii and SolarEdge legacy offline is now measured across the whole catalog, and it is not two drivers.** `drivers/tests/test_absent_register_settles.py` takes every register a driver reads, makes that register stop answering, and watches ten polls. The rule: a driver that keeps reporting telemetry must not keep failing reads. Emitting nothing while failing is fine — a device that cannot answer its identity block really is unreadable. Doing both is the outage, because the host counts every failed `modbus_read` against the poll and the watchdog marks the driver offline
- The first run found **49 of 50 Modbus drivers violating the rule on at least one register — 497 of 543 probed addresses.** Pixii and SolarEdge legacy were not unlucky; they were the two that met firmware omitting a register they happened to read. `drivers/tests/absent-register-baseline.json` records that debt and the test ratchets against it: a count that rises fails, a driver not listed must be clean, and a count that falls fails until the file is updated, so the debt cannot be quietly re-borrowed. Shrink it, never grow it. `make absent-register-report ID=<id>` prints the registers for one driver
- `tests/test_blueprint.py` had held the blueprint to this property since it was written. It applied to an imaginary driver and to none of the ones that ship

### Fixed
- **The FTW exemption was hiding the outage it caused.** `drivers/tests/conftest.py` skips catalog-convention checks for every driver promoted from FTW, which is right for conventions this repository grew and FTW never spoke — spelling, key names, structure. It was applied to all parametrised checks without distinction, so a rule about what a driver does on hardware was skipped for exactly the 34 drivers the outage happened in. A check marked `holds_for_ftw_drivers` now applies to every driver. Without it the new suite silently measured 46 drivers and reported success

### Fixed
- **pixii package** 1.2.4 — The package target carried the narrow fix from #16, which guarded register 40288 alone. Every other scale factor it reads — 40084, 40086, 40106, 40177, 40180, 40182, 40184, 40240, 40249, 40251, 40256 — would flap the poll counter the same way if that firmware omitted it. It now uses the same per-address probe as the catalog driver: measured 3 reads of an absent 40256 over 3 polls before, 1 after. Both files are held to the rule by one parametrised test, because the package target having its own green test is what hid the catalog regression

### Changed
- `AGENTS.md` says where a driver change has to land. There are three places a driver can exist — the catalog driver, an optional package target that is **not** generated from it, and FTW's bundled snapshot — and no check catches a fix that lands in one and not the others. It also records that a promoted driver drops its `baselines/ftw` exemption the moment it is edited, so `make check` starting to fail on rules that driver never met is the system working
- FTW's `drivers/` is generated from this repository at the commit pinned in FTW's `drivers/BUNDLED_SOURCE.json`. Merging here does not move that pin, so a gateway booting offline keeps running the old driver until someone does. Neither repository's docs said so; `AGENTS.md` and `SOURCE_IMPORT.md` do now
- `README.md` claimed the 37 promoted drivers are kept byte-identical to `baselines/ftw/drivers/`. Three no longer are, which is what fixing a driver means. The baseline is a record of what was imported, not a mirror of what ships
- `SOURCE_IMPORT.md` still weighed whether the bundled drivers could replace their catalog namesakes, one at a time. #27 answered that months of customer runtime ago, by promoting all 37 at once
- `CLAUDE.md` was missing. It points at `AGENTS.md` rather than copying it

### Fixed
- **pixii** 2.1.1 — **The 40288 flap, returning.** PowerShaper firmware below CPU 2.0.23 answers Modbus exception 2 on register 40288 (`meter_energy_sf`). The driver caught that in `pcall` and fell back to sf=0, which is the right value — but the host counts the failed read against the poll whether or not Lua handled it, so the driver sat at "1 of 37 reads failed" every five seconds, went offline on the stale-telemetry watchdog, and stopped feeding the planner. It now probes each scale factor once, remembers the absent ones and stops asking. A restart re-probes, so a firmware update that adds the register is picked up. This was fixed once already, in #16 for issue #15; the fix lived only in `packages/v1/pixii/targets/ftw.lua`, so promoting FTW's driver in #27 reverted the catalog copy and the flap reached customer hardware again. The test added here runs the catalog driver, which is what the signed channel publishes
- **solaredge_legacy** 0.3.1 — Same failure, different register. K-series inverters (SE7K/10K/17K/25K, the display era) do not populate the proprietary MPPT block at 40123, so every poll spent a failed read on it and the driver flapped offline with PV data never reaching the planner. It now probes once and emits Model 103 metrics alone when the block is absent
- `_extract_decode_calls` in the Modbus test suite counted a nested call's comma as an argument separator, so `host.decode_i16(reg(regs, 40084))` read as two arguments and failed a driver that was correct. It now matches parentheses and splits only at depth zero. The bug stayed hidden because the drivers that write decode calls this way were byte-identical to `baselines/ftw` and therefore exempt from the suite

### Changed
- The 19 drivers whose implementation was replaced by FTW's move to a **major version**. The signed channel refuses to publish changed bytes under a version it already published — that immutability is what makes rollback mean anything — so the release failed until they moved. A major bump is also the honest signal: these are different implementations, not patches, and an operator pinning a version needs to know that
- **nibe_local** manifest `author` is now `HuggeK with the help of Claude Code`, matching the driver's own `DRIVER.authors` and its real provenance rather than the `Sourceful Labs AB` default the V1→V2 migration stamped on every core manifest

### Fixed
- **sungrow** 1.4.0 — **The SG12RT outage.** Sungrow ships two families behind one driver: SH hybrids answer the 13xxx block, SG string inverters have no battery and answer none of it. The driver read that block regardless, and because the host fails a whole poll when any single read fails, a string inverter did not report less telemetry — it reported none. A customer's SG12RT lost everything, 12 of 19 reads failing on every poll. It now asks the device which family it is, using the classification `driver_fingerprint` already had, and reads the hybrid block only when there is reason to. Measured: **zero failed reads from the first poll**, where it was eight
- Detection and the serial read both give up after three tries. A register retried on every poll forever costs a failed read on every poll forever, which is the same outage arriving more slowly. Where detection never succeeds the driver probes once and settles, rather than guessing
- The battery stream was emitted unconditionally, with zeros when its registers had not answered — a fabricated reading on a hybrid, and an entirely invented battery on a string inverter. It is now emitted only when the defining read answered, and each energy counter only when that counter answered: a lifetime counter reporting zero looks like a meter that was reset
- The fault channel cleared only on a non-zero running state, but `0x0000` and `0x0040` are both documented as Running. An inverter that recovered into `0x0000` stayed reported as faulted. It now clears on any running state that was actually read, and a string inverter — which never reads it — neither raises nor clears
- `optional_read` checks every register it asked for, not just the first. A short Modbus reply left the rest nil, and arithmetic on nil ended the whole poll

### Changed
- **FTW's 37 field-proven drivers are now the source.** They had run on customer sites for months while this repository treated its own 62 drivers of unknown provenance as the truth. Every serious defect found here was in the catalog, never in FTW's drivers — a sign bug flipping every float in 12 of them, 35 calling host functions that do not exist, 60 of 62 manifest hashes lying, a Sungrow control path that charges when told to discharge. The wrong set was being repaired. All 37 are promoted verbatim and kept byte-identical to `baselines/ftw`, which is what makes provenance checkable and any later edit visible
- The DER vocabulary knew only `pv`, `battery`, `meter` and `v2x_charger`. FTW also emits `ev`, `heatpump` and `vehicle`, so eight shipped drivers had no honest way to describe themselves. `myuplink` emits only metrics and now declares none rather than claiming telemetry it never sends
- `spec/host-api-profile.json` called `modbus_write` and `millis` "spellings this catalog grew on its own". They are FTW's real API names. It also omitted the entire transport layer — `ws_open`, `tcp_open`, `mqtt_pub`, `persist_secret`. The function list now comes from FTW's Go binding rather than from assumption

### Added
- **`blueprint/BLUEPRINT.lua`** — a complete, working driver for an imaginary inverter, written for people and agents alike. Every rule this repository enforces appears beside the code that follows it: bounded probing, never fabricating a zero, decoding on 16-bit halves, negating at the sign boundary. `tests/test_blueprint.py` holds it to every rule a shipped driver must meet and runs it against the harness, including the test that matters most — that failed reads per poll settle to zero, because a driver that never gives up takes the site offline
- **`docs/WRITING-A-DRIVER.md`** — the reasoning behind each rule, with the blueprint as the specification

### Removed
- `tools/canonical_debt.py` measured distance from an ideal that never existed. In its place `tools/host_api_check.py` asks the only question that predicts a crash: does a driver call a function no host provides? That is what 35 drivers were doing while passing every test here
- Tests pinning the behaviour of catalog drivers that have been replaced. They tested code that no longer exists; FTW tests the promoted drivers in Go
- The **goodwe** package recipe. It promised `read_only: true` and copied `drivers/lua/goodwe.lua` straight through, which was true of the catalog's goodwe and is not true of FTW's — that one has a control path and declares no such thing. Publishing it unchanged would have shipped a control-capable driver under a package that promised it could not write. Rebuilding it needs a write-inert target derived deliberately, the way `packages/v1/sungrow/targets/ftw-observe.lua` was, which is a decision about hardware rather than a build fix

### Added
- `spec/host-api-profile.json` defines what a canonical driver may call on a linux-edge host, enforced by `make check`. Blixt L1 is the naming reference: endianness belongs in the name (`decode_u32_be`, not `decode_u32`), identification has its own setters (`set_model`, `set_rated_w`, `set_warmup_s`), and `decode_string` replaces the register loop every driver writes by hand

### Changed
- This repository targets linux-edge hosts only: FTW and Blixt L1. `zap-firmware` is no longer a package target and `zap` is no longer a host product; Zap is built on a separate track that compiles from this source
- `drivers/lua/GUIDELINES.md` no longer sets a bytecode ceiling. It described Zap's 48 KB shared Lua pool, which does not apply to a linux-edge host
- `spec/host-api.md` documents `set_sn`, `set_poll_interval`, `set_device_fault` and `emit_metric`. All four were already called by shipped drivers without appearing in the spec

### Added
- **sungrow** 1.3.0 — Takes three things from FTW's bundled `sungrow-shx` that the catalog driver never had: the running-state fault channel, so a faulted inverter is reported as faulted instead of reading as a healthy 0 W; an MPPT fallback for firmware that leaves register 5016 at zero while the strings clearly generate; and diagnostic metrics that make both PV readings visible when they disagree. This is the first of the 20 drivers that exist in both repositories to be reconciled
- The Lua test mock gained `emit_metric` and the canonical host aliases `write`, `write_registers` and `now_ms`. It lacked all four, so a driver using them failed in the harness while working on hardware — `hello` was already calling `now_ms`

### Changed
- Every driver now emits the canonical `@srcful/data-models` keys — `W`, `Hz`, `SoC_nom_fract`, `L1_V`, `total_import_Wh` and the rest — and calls the canonical host functions `write`, `write_registers` and `now_ms`. FTW accepts both spellings from v1.11.4-beta.7, so no site loses telemetry.
- `v2x_charger` keeps the short keys. `@srcful/data-models` has no agreed shape for it and Blixt has no v2x driver to take the naming from; `spec/host-api-profile.json` records that as undecided rather than guessing
- Three tests hand-maintained lists of valid decode functions, emit fields and package versions. Each now reads `spec/host-api-profile.json` or the manifest, so a name added to the contract cannot fail a test that was never updated

### Fixed
- **ferroamp_modbus** 1.0.4 — The setpoint encoder had no domain. Infinity spun its normalising loop forever, so a single malformed command hung the driver; a value past float32's range came back with the sign bit set, turning a large charge into a small discharge; NaN produced `nan` register words; and anything below the smallest normal yielded a negative word, which is not a 16-bit number. Setpoints arrive from the control plane, so a unit slip or a NaN from a division upstream reached all of this directly. It now refuses what float32 cannot hold and the command fails instead of writing something arbitrary to a battery. The working range is unchanged, byte for byte
- **ferroamp_modbus** also emitted `inf`. `decode_f32_be` refuses infinity, but the driver then scales kW to W, and an inverter answering with float32's largest value — which some firmware does for a register it cannot serve — decoded to 3.4e38 and overflowed straight back into `inf` on the multiply. All eleven scaled readings are now checked before they reach a site total
- **sdm630** and 11 other drivers decoded every positive float as negative on a 32-bit integer Lua build. The float helper combined both registers into one 32-bit word and tested the sign with `combined >= 0x80000000`, which is always true where that literal is itself negative. `ferroamp_modbus` had the same fault in its encode path, so a battery setpoint could be written with a flipped sign. Both now work on the 16-bit halves, verified by an encode/decode round trip
- Decode helpers that no host provides — `decode_f32_be`, `decode_u64`, `scale` — now live in the driver's own Lua rather than being called on `host`. They are arithmetic, not I/O, so 16 drivers stop depending on a host function that has to be added first
- `make bump-driver` now moves `DRIVER_MANIFEST` and the package recipe alongside the manifest. sdm630 carries all three, and leaving one behind failed the package build
- 35 drivers called `host.decode_u32`, `host.decode_i32` or `host.decode_f32`, which FTW does not implement — it registers `decode_u32_be` and `decode_i32_be`, and no float helper at all. Those drivers would have failed on the host they were built for. All are converted to the canonical `_be` spellings, which fixes 37 call sites outright and leaves the 11 float ones waiting only on FTW gaining `decode_f32_be`
- The Lua test mock implemented decode helpers no host provides, so the suite passed while the drivers could not have run. `test_modbus_drivers` now reads the allowed decode set from `spec/host-api-profile.json` instead of a hand-maintained list

### Fixed
- **sungrow** 1.2.1 and FTW target 1.3.3 — Read the device type code and skip the SH hybrid block on string inverters. SG models such as the SG12RT have no battery and no 13xxx block, so the unconditional hybrid reads failed the whole poll and took the device offline instead of reporting the PV it does have. The battery and meter streams are emitted only when their registers answered, so a string inverter no longer reports a battery at 0% that does not exist. Battery commands are refused on a string model. Registers are written off as absent only after three failed reads in a row, so a timeout cannot silence a healthy inverter.
- Manifest `sha256` and `size_bytes` now describe the Lua file each manifest names. They were maintained by hand and had drifted on 60 of 62 drivers; `validate_manifest.py` only checked that the size was a non-negative number. `make check` regenerates them and fails on any difference

### Added
- `make bump-driver ID=<id> LEVEL=patch` raises a driver version in the manifest and the `DRIVER` table together, then refreshes the generated catalog
- `make sync-manifests` derives manifest `sha256` and `size_bytes` from the source
- `driver-history.json` and `make history` record every published driver version with its source hash, size, first commit and date, so an operator can recover the exact bytes of an older driver. The record is append-only and `make check` fails if a published version is rewritten or dropped

### Changed
- **pixii** 1.2.1 — First public-source package version; control remains disabled
- **sdm630** 1.1.2 — First public-source package version for FTW and Blixt
- **sungrow** 1.3.1 — First public-source package version; control remains disabled pending FTW process isolation and physical HIL
- Repository provenance now binds public source commits instead of the former private source repository

### Added
- **pixii** 1.2.0 — Staged FTW control v2 package that keeps battery and site-meter telemetry live while calibration marks the battery unavailable for dispatch; control stays disabled pending runtime isolation and physical HIL
- **sungrow** 1.3.0 — Staged FTW control v2 adapter with checked Modbus writes, exact readback, structured results and vendor-auto default mode; the FTW target stays disabled pending runtime isolation and physical HIL
- Canonical `sourceful.driver-package/v1` JSON schemas, deterministic signed packager and SDM630/Sungrow metadata pilots
- Fail-closed target/host/runtime compatibility with explicit control leases, default mode, identity, provenance and rollback metadata
- Blixt L1 target profile and canonical SDM630 read-only pilot based on David's batched Blixt implementation
- Build-time Lua lifecycle and target-manifest checks for FTW and Blixt artifacts
- Signed `sourceful.driver-index/v1` discovery layer for FTW, Blixt, Nova and app consumers without making Hugin a registry
- **p1_dsmr** 2.0.0 — Dedicated DSMR ASCII telegram parser (split from p1_meter)
- **p1_hdlc** 2.0.0 — Dedicated HDLC/DLMS binary frame parser (split from p1_meter)
- **p1_encrypted** 2.0.0 — AES-GCM encrypted meter driver for Belgian/Austrian meters (split from p1_meter)
- **shelly** 1.0.0 — Shelly Gen2/Gen3 HTTP driver (meter) covering Pro 3EM, Pro EM-50, EM Gen3, Plus 1PM/2PM, Pro 4PM, Plus Plug S
- HTTP protocol support (`host.http_get()`) added to driver contract and host API spec
- `"http"` added to valid protocols in manifest validation and type mapping
- Device model hierarchy in manifests (`model_family`, `variants`, `regions`, `firmware_versions`, `notes`)
- Generated device catalog (`devices.yaml`) with manufacturer-centric hierarchy
- Device catalog spec (`spec/device-catalog.md`)
- Shared manifest parser module (`tools/manifest_parser.py`)
- Device catalog generator (`tools/generate_devices.py`)
- CI validation for device catalog consistency and changelog updates
- Versioning policy in manifest spec
- This changelog

### Earlier changes
- All manifests: `tested_devices.model` renamed to `tested_devices.model_family`
- All manifests: version bumped from 1.0.0 to 1.1.0
- Manifest spec (`spec/manifest-v2.md`) updated with new tested_devices fields
- `validate_manifest.py` now validates tested_devices entries
- `validate_manifest.py` and `generate_index.py` use shared parser module

## [1.0.0] - 2026-03-16

### Added
- **ambibox** 1.0.0 — Ambibox V2X Charger MQTT driver (battery, meter, v2x_charger)
- **deye** 1.0.0 — Deye SUN Series Modbus driver (battery, meter, pv)
- **ferroamp** 1.0.0 — Ferroamp EnergyHub MQTT driver (battery, meter, pv)
- **fronius** 1.0.0 — Fronius Symo GEN24 Modbus driver (battery, meter, pv)
- **fronius_smart_meter** 1.0.0 — Fronius Smart Meter TS Modbus driver (meter)
- **hello** 1.0.0 — Hello world example driver (meter)
- **huawei** 1.0.0 — Huawei SUN2000 Modbus driver (battery, meter, pv)
- **p1_meter** 1.0.0 — P1/DSMR Smart Meter serial driver (meter)
- **pixii** 1.0.0 — Pixii PowerShaper Modbus driver (battery, meter)
- **sdm630** 1.0.0 — Eastron SDM630 Modbus driver (meter)
- **sma** 1.0.0 — SMA Sunny Tripower X Modbus driver (battery, meter, pv)
- **solaredge** 1.0.0 — SolarEdge SE Series Modbus driver (meter, pv)
- **solis** 1.0.0 — Solis S6-EH3P Modbus driver (battery, meter, pv)
- **sungrow** 1.0.0 — Sungrow SH-RT Modbus driver (battery, meter, pv)
