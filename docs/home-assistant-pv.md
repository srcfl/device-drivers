# Solar through Home Assistant

`home_assistant_pv` lets FTW read the production of any solar inverter that
Home Assistant already reads through its own integration (Solarman, a Modbus
setup, SolarEdge, Fronius and others). One Home Assistant automation does the
mapping. FTW holds no Home Assistant token and calls no Home Assistant API: it
only reads one MQTT topic. The driver is read-only, so FTW cannot curtail or
command the inverter through it.

Without a solar source FTW cannot tell production from consumption: it derives
the house load as grid + battery + solar, and a site with solar but no solar
reading shows an incomplete load history (`missing: ...:pv`) and a load
forecast that learns from a partial picture.

The driver header in `drivers/lua/home_assistant_pv.lua` defines the message.
This page gives the automation.

## FTW

```yaml
drivers:
  - name: sofar-ha
    lua: drivers/home_assistant_pv.lua
    capabilities:
      mqtt:
        host: 192.168.1.10   # the broker Home Assistant publishes to
        port: 1883
    config:
      topic: ftw/pv/state      # optional, this is the default
      make: SOFAR              # optional
      model: 11KTL-X           # optional
      serial: "SN12345678"     # optional
```

## The message

One JSON object on the topic, every 10 seconds, not retained:

```json
{"pv_w": 110.0, "read_at": 1763805960, "total_kwh": 64303.0}
```

| Field | Meaning |
| --- | --- |
| `pv_w` | Watts the panels produce now, 0 or more. `null` when Home Assistant has no value and the sun is up |
| `read_at` | Unix seconds when the integration last read the inverter (the sensor's `last_reported`). `null` when the sensor has no value |
| `total_kwh` | Lifetime production in kWh. `null` when the sensor has none |

At night, when the inverter is asleep and the sensor has no value:

```json
{"pv_w": 0, "read_at": null, "total_kwh": null}
```

## The automation

Change the entity ids to yours. `pv_w` must be in watts: multiply a sensor
that reports kilowatts by 1000.

```yaml
- id: ftw_pv_state
  alias: "FTW: PV state"
  triggers:
    - trigger: time_pattern
      seconds: "/10"
  actions:
    - action: mqtt.publish
      data:
        topic: ftw/pv/state
        qos: 0
        retain: false
        payload: >-
          {% set p = states('sensor.inverter_pv_power') %}
          {% set known = p | is_number %}
          {% set night = is_state('sun.sun', 'below_horizon') %}
          {% set total = states('sensor.inverter_total_production') %}
          {% set ts = states.sensor.inverter_pv_power.last_reported
                      if states.sensor.inverter_pv_power is not none else none %}
          {{ {
            'pv_w': (([p | float(0), 0] | max) if known else (0 if night else none)),
            'read_at': (as_timestamp(ts) if known and ts is not none else none),
            'total_kwh': (total | float if total | is_number else none)
          } | to_json }}
  mode: single
```

Why the night branch: many inverters switch off after sunset and their
entities become `unavailable`. That is a real 0 W, so the automation says 0
with no `read_at` while the sun is down. In daylight an `unavailable` sensor
gives `pv_w: null`, and the driver emits nothing, because a zero there would
be a made-up zero.

## What the driver does

- It emits `w = -pv_w` (generation is negative in FTW) and `lifetime_wh`.
- A reading older than 3 minutes on the box's clock (`read_at` against the
  box's time) is not emitted. A repeat of the same `read_at` never makes it
  fresh, and a message with an older `read_at` than the last one is ignored.
- `pv_w` of 0 with `read_at: null` is taken as a real night zero for 3 minutes
  from the message; the automation's rhythm keeps it alive.
- A `pv_w` that is missing, null, negative or not a number, a `pv_w` above 0
  without `read_at`, and invalid JSON all emit nothing.
- It never publishes anything.

## Field test

Run for a week (13-19 December 2026) on a SOFAR 11KTL-X read by Home
Assistant's Solarman integration, FTW v0.200-0.201 beta. The inverter is about
11 kW; the week's peak was about 2.6 kW, so this is a winter test and summer
production has not been tried.

- No driver errors over the week. The driver restarted once with the box's own
  software update, on 18 December.
- Against Solarman's own 5-minute export, 437 paired daytime values:
  MAE 16.8 W (median 5 W), bias -0.1 W, correlation 0.95, energy ratio 0.999.
  The two clocks agree with no offset.
- Every night `pv_w` was exactly 0 W in FTW and in Solarman.
- Each morning FTW has no `pv_w` for 20 to 50 minutes after sunrise. The sun is
  up but the inverter and its logger are still asleep, so the sensor is
  `unavailable` and the automation sends `pv_w: null`. The driver emits nothing
  and the gap ends when Solarman's first reading of the day arrives. This is
  the intended no-made-up-zero behaviour. An owner who prefers a shorter gap
  can test `state_attr('sun.sun', 'elevation') < 3` in the automation instead
  of `is_state('sun.sun', 'below_horizon')`; that sends a real 0 W until the sun
  is 3 degrees up. This has not been tested.
- The site's load (grid + battery + solar) is empty during those morning
  minutes, because it needs a solar value.
