# A charger through Home Assistant

`home_assistant_charger` lets FTW read and steer any charger that Home
Assistant already reads and steers through its own integration. Two Home
Assistant automations do the mapping. FTW holds no Home Assistant token and
calls no Home Assistant API: it only reads one MQTT topic and publishes to
another.

1. **State.** Home Assistant publishes one JSON message to the state topic
   every 10 seconds and whenever a charger entity changes.
2. **Command.** FTW publishes one JSON message to the command topic when it
   wants the charger to do something else. The automation turns it into the
   integration's own service calls.

The driver header in `drivers/lua/home_assistant_charger.lua` defines both
messages and the control rules. This page gives the automations.

## FTW

```yaml
drivers:
  - name: zappi
    lua: drivers/home_assistant_charger.lua
    capabilities:
      mqtt:
        host: 192.168.1.10   # the broker Home Assistant uses
        port: 1883
    config:
      state_topic: ftw/charger/zappi/state
      command_topic: ftw/charger/zappi/command
      max_a: 32        # the most the charger gives per phase
      phases: 1        # 1 for a one-phase installation (default 3)
      on_off: true     # only for a charger that just starts and stops
      make: myenergi
      model: zappi
```

`max_a` is required. It must not be more than the charger itself is set to
give: FTW never orders more than `max_a`, and an on/off charger always gives
all of it.

A charger with `on_off: true` gets either `max_a` or nothing. Give its
loadpoint that one step at 240 V, so FTW plans for the most the charger can
draw:

```yaml
loadpoints:
  - id: garage
    driver_name: zappi
    min_charge_w: 7680        # 32 A x 240 V x 1 phase
    max_charge_w: 7680
    allowed_steps_w: [0, 7680]
```

FTW starts the charger only when its order is at least `max_a` x 230 V on
every phase and the fuse caps allow `max_a`. Otherwise it stops the charger.
The driver compares the order at 230 V, not at the measured voltage, so the
7680 W step still starts the charger when the supply runs at 250 V.

### A start/stop charger that balances its own load

Some chargers have their own current clamp on the main supply and lower
their current when the house uses more. A zappi does, with its grid CT and
its grid limit. Such a charger does not need room for its full current to
start. Add one line to its config:

```yaml
      on_off: true
      own_load_balancing: true
```

FTW then starts the charger when 6 A per phase fits (`min_a`, if you set it),
and the charger sets its own current from there up to `max_a`. Keep the full
step in the loadpoint: FTW plans with it, and waits for that much spare solar
when the charger is set to solar only. FTW Core 0.191 or later is needed;
an earlier Core still waits for the full step.

Set it only when both of these are true:

- The charger's own clamp is fitted on the main supply. Without it the
  charger cannot see what the house uses.
- The charger's own grid limit is at least 1 A below FTW's main fuse setting.
  With a higher limit the charger goes over the fuse FTW guards, and FTW stops
  it again and again.

FTW still reads the site meter and stops the charger when a phase is over the
fuse for longer than the fuse stands. While a peak import limit is set in FTW,
the full step must fit first, as without the setting: the charger does not
know that limit.

Send `observed_at` in the state message. FTW keeps the home battery from
covering the car until the charger has reported its new power, and needs to
know which readings are new.

## myenergi zappi

The [myenergi integration](https://github.com/CJNE/ha-myenergi) reads the
zappi from myenergi's cloud. It sets only the charge mode, not a current, so
FTW uses Fast for on and Stopped for off. The integration polls every 60
seconds by default; set its scan interval lower in its options, or FTW will
see each start and stop up to a minute late.

Entity ids start with `myenergi_` and the device's name. Replace `my_zappi`
below with the name Home Assistant shows for yours.

### State automation

```yaml
- id: ftw_zappi_state
  alias: "FTW: zappi state"
  triggers:
    - trigger: state
      entity_id:
        - sensor.myenergi_my_zappi_power_internal_load
        - sensor.myenergi_my_zappi_plug_status
        - sensor.myenergi_my_zappi_status
        - select.myenergi_my_zappi_charge_mode
    - trigger: time_pattern
      seconds: "/10"
    - trigger: homeassistant
      event: start
  actions:
    - action: mqtt.publish
      data:
        topic: ftw/charger/zappi/state
        qos: 0
        retain: false
        payload: >-
          {% set power = states.sensor.myenergi_my_zappi_power_internal_load %}
          {% set plug = states('sensor.myenergi_my_zappi_plug_status') %}
          {% set status = states('sensor.myenergi_my_zappi_status') %}
          {% set mode = states('select.myenergi_my_zappi_charge_mode') %}
          {% set added = states('sensor.myenergi_my_zappi_charge_added_session') | float(-1) %}
          {% set known = power is not none and power.state | is_number
             and plug not in ['unknown', 'unavailable', ''] %}
          {{ {
            'available': known,
            'power_w': power.state | float(0) if known else none,
            'connected': plug != 'EV Disconnected' if known else none,
            'charging': status in ['Charging', 'Boosting'] if known else none,
            'offered_a': 32 if mode == 'Fast' else (0 if mode == 'Stopped' else none),
            'session_wh': added * 1000 if added >= 0 else none,
            'observed_at': as_timestamp(power.last_reported) if known else none
          } | to_json }}
  mode: restart
```

`offered_a` is 32 in Fast and 0 in Stopped: change 32 to your `max_a`. In Eco
and Eco+ the zappi follows its own clamp, so the message says nothing there.

### Command automation

```yaml
- id: ftw_zappi_command
  alias: "FTW: zappi command"
  triggers:
    - trigger: mqtt
      topic: ftw/charger/zappi/command
  actions:
    - choose:
        - conditions: "{{ trigger.payload_json.command == 'set' and trigger.payload_json.amps | int(0) > 0 }}"
          sequence:
            - action: select.select_option
              target:
                entity_id: select.myenergi_my_zappi_charge_mode
              data:
                option: Fast
        - conditions: "{{ trigger.payload_json.command == 'set' }}"
          sequence:
            - action: select.select_option
              target:
                entity_id: select.myenergi_my_zappi_charge_mode
              data:
                option: Stopped
        - conditions: "{{ trigger.payload_json.command == 'release' }}"
          sequence:
            - action: select.select_option
              target:
                entity_id: select.myenergi_my_zappi_charge_mode
              data:
                option: Eco+
  mode: queued
```

`release` comes when the owner removes the driver from FTW, and only if FTW
ordered the charger since it last started. Put your own everyday mode in
place of Eco+.

## A charger that takes a current

Many integrations have a number entity for the charging current and a switch
for charging on or off. The names below are examples; use your
integration's own.

State message, the current it reads back:

```jinja
'offered_a': (states('number.my_charger_charging_current') | float(0))
             if is_state('switch.my_charger_charging', 'on') else 0,
```

Command automation:

```yaml
- id: ftw_charger_command
  alias: "FTW: charger command"
  triggers:
    - trigger: mqtt
      topic: ftw/charger/garage/command
  actions:
    - choose:
        - conditions: "{{ trigger.payload_json.command == 'set' and trigger.payload_json.amps | int(0) > 0 }}"
          sequence:
            - action: number.set_value
              target:
                entity_id: number.my_charger_charging_current
              data:
                value: "{{ trigger.payload_json.amps | int }}"
            - action: switch.turn_on
              target:
                entity_id: switch.my_charger_charging
        - conditions: "{{ trigger.payload_json.command == 'set' }}"
          sequence:
            - action: switch.turn_off
              target:
                entity_id: switch.my_charger_charging
        - conditions: "{{ trigger.payload_json.command == 'release' }}"
          sequence:
            # Your own setting for when FTW no longer steers. This example
            # gives 16 A and leaves charging on; change both to what you use.
            - action: number.set_value
              target:
                entity_id: number.my_charger_charging_current
              data:
                value: 16
            - action: switch.turn_on
              target:
                entity_id: switch.my_charger_charging
  mode: queued
```

Leave `on_off` out for such a charger. FTW then sends any whole current from
`min_a` (6 A unless set) up to `max_a`.

## What FTW does when Home Assistant does not answer

- No usable state message for 90 seconds: FTW stops reporting the charger, so
  its controller sees the gap instead of an old reading.
- While FTW's controller keeps ordering, an order the charger has not taken
  after 30 seconds is sent again, three times at most, and after 90 seconds
  FTW reports it as stalled. The count starts again each time the charger
  takes the order. After a stand-down FTW sends nothing again.
- A state message whose `observed_at` is more than 180 seconds old does not
  count as live.
- When FTW stands down, it orders a stop and sends it again once a minute
  until the charger reads back 0 A.
- When a car leaves while FTW's order has the charger on, FTW stops it, so
  the next car waits for FTW.
