-- Wall seconds include the local offset at each sample. Use uptime for
-- elapsed coverage, including the short/long day at a DST transition.
local M={}
local groups={'CI','Nix','Builds'}
local fields={'denied','periods','throttled','high','max','oom','kills'}
local function sample(d,s)
	d.samples=d.samples+1
	local function peak(key,value)
		if value then d[key]=math.max(value,d[key] or value) end
	end
	local cpu=s.cpu or {}
	peak('cpu',cpu.used_percent); peak('load',cpu.load_per_cpu)
	if cpu.load_per_cpu then
		d.readings=(d.readings or 0)+1
		if cpu.load_per_cpu>1 then d.busy=(d.busy or 0)+1 end
	end
	if s.training~=nil then d.training=(d.training or 0)+(s.training and 1 or 0) end
	for _,gpu in ipairs(s.gpus or {}) do peak('gpu',gpu.used_percent) end
	local free=s.memory and s.memory.available_percent
	if free and free>=0 and free<=100 then d.free=math.min(d.free or free,free) end
	for _,k in ipairs({'memory_full','io_full'}) do peak(k,(s.pressure or {})[k]) end
	for _,name in ipairs({'ci','builds'}) do
		local queue=(s.queues or {})[name]
		if queue and queue.waiting then
			peak(name,#queue.waiting)
			for _,w in ipairs(queue.waiting) do peak(name..'Age',w.waiting_seconds or w.age_seconds) end
		end
	end
end

local function interval(d,a,b)
	local elapsed=a.uptime_seconds and b.uptime_seconds and b.uptime_seconds-a.uptime_seconds
	if not elapsed or elapsed<=0 or not a.boot_id or a.boot_id=='' or a.boot_id~=b.boot_id then
		d.gap=true; return
	end
	local function delta(row,key,x,y)
		if not x or not y or y<x then d.gap=true; return end
		row[key]=(row[key] or 0)+(y-x)
		row[key..'Time']=(row[key..'Time'] or 0)+elapsed
	end
	for _,k in ipairs({'memory_full_us','io_full_us'}) do
		delta(d,k,(a.pressure or {})[k],(b.pressure or {})[k])
	end
	for _,name in ipairs(groups) do
		local x,y=(a.counters or {})[name],(b.counters or {})[name]
		if x and y and x.identity and x.identity==y.identity then
			local row=d[name] or {}; d[name]=row
			for _,k in ipairs(fields) do delta(row,k,x[k],y[k]) end
		else d.gap=true end
	end
end

function M.record(state,s,wall)
	local day=math.floor(wall/86400)
	local history=state and state.daily
	if not history or history.day~=day then
		local yesterday=history and (history.day==day-1 and history.current or {samples=0})
		history={day=day,current={samples=0},previous=yesterday}
	end
	local current=history.current
	if current.samples>0 then
		interval(current,state.snapshot,s)
	elseif history.previous and history.previous.samples>0 then
		-- Only a near-midnight sample may close yesterday's final interval.
		if wall%86400<900 then interval(history.previous,state.snapshot,s)
		else history.previous.gap=true end
	end
	sample(current,s)
	return history
end

local function text(n,fmt)
	return n and string.format(fmt or '%d',n) or 'unknown'
end
local function duration(n) return text(n and n/1000000,'%.2fs') end
local function coverage(row,keys)
	local low,high
	for _,key in ipairs(keys) do
		local t=row[key..'Time']
		if t then low=math.min(low or t,t); high=math.max(high or t,t) end
	end
	if not low then return 'unknown' end
	return (low~=high and text(low/3600,'%.1f-') or '')..text(high/3600,'%.1fh')
end
local STALE_NIXPKGS_DAYS=21
local function nixpkgs_notice(snapshot,today)
	local pin=snapshot and snapshot.nixpkgs
	if not pin then return end
	if pin.status~='ok' or not pin.day then
		return 'System nixpkgs: unknown (unrecognized nixos-version format).'
	end
	local age=today-pin.day
	if age<STALE_NIXPKGS_DAYS then return end
	return string.format('System nixpkgs: %s (%s, %dd old; >= %dd review threshold, consider a standalone nixpkgs update window).',
		pin.date,pin.rev,age,STALE_NIXPKGS_DAYS)
end
local function render(day,d,snapshot,today)
	local pin_line=nixpkgs_notice(snapshot,today)
	if d.samples==0 then
		local empty=day..' local: no stored samples. Host load, queue waits and limit hits are unknown.'
		return pin_line and (empty..'\n'..pin_line) or empty
	end
	local function queue(name)
		if not d[name] then return 'unknown' end
		if d[name]==0 then return 'none seen' end
		return text(d[name])..' waiting, oldest '..text(d[name..'Age'],'%ds')
	end
	local lines={
		day..' local: '..d.samples..' sample(s), not durations. OCR samples: '..text(d.training)..'.',
		'Peaks: CPU '..text(d.cpu,'%d%%')..', GPU '..text(d.gpu,'%d%%')..', 5-min load/CPU '..text(d.load,'%.2f')
			..(d.readings and ' (above 1: '..(d.busy or 0)..'/'..d.readings..')' or '')..'. Minimum available RAM '..text(d.free,'%d%%')..'.',
		'Queue peaks: CI '..queue('ci')..'; direct '..queue('builds')..' (wrapper age).',
		'Full stalls (5-min peak / measured total): memory '..text(d.memory_full,'%.2f%%')..' / '..duration(d.memory_full_us)
			..', I/O '..text(d.io_full,'%.2f%%')..' / '..duration(d.io_full_us)
			..' (coverage '..coverage(d,{'memory_full_us','io_full_us'})..').',
		'Counter deltas between samples (approximate day boundaries; coverage by metric):'
	}
	for _,name in ipairs(groups) do
		local row=d[name] or {}
		local span=coverage(row,fields)
		lines[#lines+1]=name..(span=='unknown' and ': unknown' or ' ('..span..'): task denials '..text(row.denied)
			..', throttled periods '..text(row.periods)..' ('..duration(row.throttled)..' aggregate), memory high '..text(row.high)
			..', max '..text(row.max)..', OOM events '..text(row.oom)..', OOM kills '..text(row.kills)..'.')
	end
	lines[#lines+1]='High means reclaim pressure; max means allocation pressure, not necessarily a kill.'
	if d.gap then lines[#lines+1]='Partial data: missing or reset counters excluded.' end
	if pin_line then lines[#lines+1]=pin_line end
	return table.concat(lines,'\n')
end

function M.send(p,state)
	local history=state.daily
	if not history or not history.previous or history.report or state.slot%8<3 then return false end
	local wall=p.now+(p.utc_offset or 0)
	if math.floor(wall/86400)~=history.day or wall%86400<32400 then return false end
	local day=os.date('!%Y-%m-%d',(history.day-1)*86400)
	local body=render(day,history.previous,state.snapshot,history.day)
	-- One attempt even if the mail command times out after accepting the message.
	history.report={day=day,status='unconfirmed',at=p.now}
	p.save(state)
	history.report.status=p.report(day,body) and 'sent' or 'failed'
	p.save(state)
	return true
end
return M
