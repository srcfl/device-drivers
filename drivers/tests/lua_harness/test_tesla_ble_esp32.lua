local epoch = 1800000000000
local now, url, requests, metric
local dummy = string.rep("X", 17)
local cfg = {ip="gateway.invalid", vin=dummy}
local function fixture(i)
  local samples = {
  {version="1.6.16",paired=true,identity_state="ok",link="asleep",vcsec_sleep="ASLEEP",
   last={soc=58,usable_soc=57,status="NoPower"},charge_age_s=5151,charge_seq=1380,
   sys={uptime_s=289008,runtime_state="ready",safe_mode=false}},
  {version="1.6.16",paired=true,identity_state="ok",link="asleep",vcsec_sleep="ASLEEP",
   last={soc=58,usable_soc=57,status="NoPower"},charge_age_s=5201,charge_seq=1380,
   sys={uptime_s=289058,runtime_state="ready",safe_mode=false}},
  {version="1.6.16",paired=true,identity_state="ok",link="awake",vcsec_sleep="AWAKE",
   last={soc=58,usable_soc=57,status="NoPower"},charge_age_s=7,charge_seq=1382,
   vehicle={soc=58,usable_soc=57,status="NoPower",charge_limit=80,power=0,amps=16,actual_amps=0,volts=2},
   sys={uptime_s=289158,runtime_state="ready",safe_mode=false}},
}
  return samples[i or 3]
end
local function start()
  now, requests, url = epoch, {}, "http://gateway.invalid:80/status?redact=1"
  host = dofile("drivers/tests/lua_harness/host_mock.lua")
  host.unix_ms=function() return now end
  local send_metric = host.emit_metric
  host.emit_metric=function(key,value,unit)
    assert(key=="vehicle_soc_age_s" and unit=="s")
    metric=value
    if send_metric then send_metric(key,value,unit) end
  end
  local get = host.http_get
  host.http_get=function(u)
    requests[#requests+1]=u
    return get(u)
  end
  function host.http_post() requests[#requests+1]="POST"; error("write") end
  dofile("drivers/lua/tesla_ble_esp32.lua")
  driver_init(cfg)
end
local function count() return #(host._emitted.vehicle or {}) end
local function poll(d,seconds)
  now = now + (seconds or 0)*1000
  local n,r = count(),#requests
  host._http_responses[url] = type(d)=="table" and host.json_encode(d) or d
  local ms = driver_poll()
  assert(#requests==r+1 and requests[r+1]==url, "expected exactly one cache GET")
  assert(count()<=n+1)
  if count()==n then return nil,ms end
  return host._emitted.vehicle[n+1],ms
end
local total=0
local function test(label,fn)
  start()
  fn()
  for _,s in ipairs(host._logs) do
    assert(not s:find(dummy,1,true) and not s:find("gateway.invalid",1,true))
  end
  total=total+1
  print("ok "..total.." - "..label)
end
test("read-only metadata and local identity",function()
  assert(DRIVER.read_only and not DRIVER.telemetry_wake and not driver_command)
  assert(host._sn==dummy and host._make=="Tesla" and #requests==0)
end)
test("sleep, repeated cache, manual wake at unchanged SoC",function()
  local a,ia=poll(fixture(1))
  local b,ib=poll(fixture(2),50)
  local c,ic=poll(fixture(3),100)
  assert(ia==30000 and ib==30000 and ic==15000)
  assert(a.soc==58 and b.soc==58 and c.soc==58)
  assert(a.stale and b.stale and not a.soc_fresh and not b.soc_fresh)
  assert(a.soc_observed_at_ms==epoch-5151000 and a.soc_observed_at_ms==b.soc_observed_at_ms)
  assert(b.charge_limit_pct==nil and b.plugged==nil and b.at_site==nil)
  assert(c.soc_observed_at_ms==epoch+143000 and c.soc_fresh and not c.stale)
  assert(c.charge_limit_pct==80 and c.charging_state=="NoPower" and c.plugged and c.at_site)
  assert(c.charge_amps==16 and c.charger_actual_current==0 and c.plugged_since_ms==nil)
end)
test("seconds rounding never refreshes the same sequence",function()
  local d=fixture()
  local a=poll(d)
  d.charge_age_s=21
  local b=poll(d,15)
  assert(not b.soc_fresh and a.soc_observed_at_ms==b.soc_observed_at_ms)
end)
test("frozen HTTP response expires on host clock",function()
  local d=fixture()
  local a=poll(d)
  local b=poll(d,301)
  assert(not b.soc_fresh and b.stale and b.soc_observed_at_ms==a.soc_observed_at_ms)
  assert(b.charging_state==nil and b.charge_limit_pct==nil and b.plugged==nil)
end)
test("cache age limit",function()
  local d=fixture(1)
  d.charge_age_s=300
  local a=poll(d)
  assert(not a.soc_fresh and not a.stale)
  d.charge_age_s=301
  assert(poll(d,1).stale)
end)
test("awake to sleep clears dynamic fields",function()
  local d=fixture()
  poll(d)
  d.link="asleep"
  local b=poll(d,2)
  assert(not b.soc_fresh and b.charge_limit_pct==nil and b.charger_actual_current==nil and b.at_site==nil)
end)
test("simulated charging, zero to nonzero actual current",function()
  local d=fixture()
  poll(d)
  d.charge_seq,d.charge_age_s=1383,1
  d.vehicle.status,d.vehicle.actual_amps="Charging",14
  d.vehicle.soc,d.last.soc=59,59
  local b=poll(d,15)
  assert(b.soc_fresh and b.soc==59 and b.plugged and b.charger_actual_current==14 and b.charge_amps==16)
end)
test("disconnected means false",function()
  local d=fixture()
  d.vehicle.status="Disconnected"
  assert(poll(d).plugged==false)
end)
test("unknown cable stays unknown",function()
  local d=fixture()
  d.vehicle.status="Unknown"
  local a=poll(d)
  assert(a.plugged==nil and a.charging_state==nil)
end)
test("unreachable then same sequence",function()
  local d=fixture()
  poll(d)
  d.link="unreachable"
  local a,ms=poll(d,10)
  assert(ms==30000 and a.stale and not a.soc_fresh and a.soc==58)
  assert(a.soc_observed_at_ms==epoch-7000 and not a.at_site and a.plugged==nil)
  assert(a.charging_state==nil and a.charge_limit_pct==nil and a.charge_amps==nil)
  d.link="awake"
  assert(not poll(d,5).soc_fresh)
end)
test("unreachable for 72 hours then new live sample",function()
  local d=fixture(1)
  d.link="unreachable"
  for i=0,8639 do
    d.sys.uptime_s,d.charge_age_s=289008+i*30,5151+i*30
    local a,ms=poll(d,i==0 and 0 or 30)
    assert(ms==30000 and a.stale and not a.soc_fresh and a.at_site==nil)
    assert(a.soc_observed_at_ms==epoch-5151000 and a.soc==58)
  end
  local live=fixture()
  live.sys.uptime_s=289008+72*3600
  live.vehicle.soc,live.last.soc=47,47
  local a=poll(live,30)
  assert(a.soc==47 and a.soc_fresh and a.at_site and not a.stale)
end)
test("unreachable cannot hide gateway faults",function()
  local d=fixture(1)
  d.link="unreachable"
  assert(poll(d))
  assert(poll(nil,30)==nil)
  d.paired=false
  assert(poll(d,30)==nil)
  d.paired,d.sys.safe_mode=true,true
  assert(poll(d,30)==nil)
  d.sys.safe_mode,d.sys.runtime_state=false,"starting"
  assert(poll(d,30)==nil)
end)
test("unreachable requires valid cached sample",function()
  local d=fixture()
  d.link,d.last="unreachable",nil
  assert(poll(d)==nil)
  d.last,d.charge_seq={soc=58},nil
  assert(poll(d,30)==nil)
end)
test("gateway restart with reused sequence",function()
  local d=fixture()
  poll(d)
  d.sys.uptime_s,d.charge_age_s=5,1
  assert(poll(d,20).soc_fresh)
end)
test("out of order sequence rejected",function()
  local d=fixture()
  poll(d)
  d.charge_seq=1381
  assert(poll(d,1)==nil)
end)
test("disagreeing SoC rejected",function()
  local d=fixture()
  d.last.soc=59
  assert(poll(d)==nil)
end)
test("same sequence cannot change SoC",function()
  local d=fixture()
  poll(d)
  d.last.soc,d.vehicle.soc=59,59
  assert(poll(d,3)==nil)
end)
test("invalid optional values omitted",function()
  local d=fixture()
  d.vehicle.charge_limit,d.vehicle.amps,d.vehicle.actual_amps=101,-1,"16"
  local a=poll(d)
  assert(not a.charge_limit_pct and not a.charge_amps and not a.charger_actual_current)
end)
for _,n in ipairs({0,1,100,-1,101,0.5,"58"}) do
  test("SoC boundary "..type(n).." "..tostring(n),function()
    local d=fixture()
    d.last.soc,d.vehicle.soc=n,n
    local a=poll(d)
    if n==0 or n==1 or n==100 then assert(a.soc==(n==1 and 0.01 or n))
    else assert(a==nil) end
  end)
end
for _,k in ipairs({"charge_age_s","charge_seq","sys","identity_state","paired","link"}) do
  test("missing "..k,function()
    local d=fixture()
    d[k]=nil
    assert(poll(d)==nil)
  end)
end
test("no cached level",function()
  local d=fixture(1)
  d.last=nil
  assert(poll(d)==nil)
end)
test("unknown link, negative age, pre-boot age, safe mode",function()
  local d=fixture()
  d.link="unknown"
  assert(poll(d)==nil)
  d.link,d.charge_age_s="awake",-1
  assert(poll(d)==nil)
  d.charge_age_s=d.sys.uptime_s+1
  assert(poll(d)==nil)
  d.charge_age_s,d.sys.safe_mode=1,true
  assert(poll(d)==nil)
end)
test("bad JSON, empty response and recovery",function()
  assert(poll("{bad")==nil)
  assert(poll("")==nil)
  assert(poll(fixture()).soc_fresh)
end)
test("HTTP error and exception cannot refresh a cached sample",function()
  local d=fixture()
  poll(d)
  local get=host.http_get
  host.http_get=function() return nil, "HTTP 503 "..dummy end
  assert(driver_poll()==60000 and count()==1)
  host.http_get=function() error(dummy) end
  assert(driver_poll()==60000 and count()==1)
  host.http_get=get
  assert(not poll(d,120).soc_fresh)
end)
test("no wall time, no invented observation",function()
  now=0
  driver_poll()
  host.unix_ms=nil
  driver_init(cfg)
  driver_poll()
  assert(#requests==0 and count()==0)
end)
test("invalid configuration makes no requests",function()
  for _,v in ipairs({"","host/path","user@host","http://host","host:0","host:65536","host?cmd=x"}) do
    driver_init({ip=v,vin=dummy})
    driver_poll()
  end
  driver_init({ip=cfg.ip,vin="invalid"})
  driver_poll()
  assert(#requests==0)
end)
test("explicit port and cleanup",function()
  driver_init({ip="gateway.invalid:8080",vin=dummy})
  url="http://gateway.invalid:8080/status?redact=1"
  assert(poll(fixture()).soc==58)
  driver_default_mode()
  driver_cleanup()
  driver_poll()
  assert(#requests==1)
end)
test("delayed response cannot reset sequence via apparent reboot",function()
  local d=fixture()
  poll(d)
  d.sys.uptime_s,d.charge_seq=289128,1381
  assert(poll(d,15)==nil)
end)
test("latency included in cached observation age",function()
  local get=host.http_get
  host.http_get=function(u) now=now+350; return get(u) end
  local a=poll(fixture(1))
  assert(metric==5151.35 and a.soc_observed_at_ms==epoch-5151000)
end)
test("simulated 72 h asleep, 8640 polls, then a new sample",function()
  local d=fixture(1)
  for i=0,8639 do
    d.sys.uptime_s=289008+i*30
    d.charge_age_s=5151+i*30
    local a,ms=poll(d,i==0 and 0 or 30)
    assert(ms==30000 and a.soc_observed_at_ms==epoch-5151000)
    assert(metric==d.charge_age_s and not a.soc_fresh and a.stale and a.soc==58)
    assert(a.plugged==nil and a.at_site==nil and a.charge_limit_pct==nil)
  end
  local live=fixture()
  live.sys.uptime_s=289008+72*3600
  local b=poll(live,30)
  assert(#requests==8641 and b.soc_fresh and not b.stale and metric==7)
end)
print("PASS "..total.." tests")
