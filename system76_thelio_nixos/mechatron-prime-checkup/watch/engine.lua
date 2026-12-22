-- One sample per three-hour slot. External effects have durable checkpoints.
local model=require('watch.model')
local daily=require('watch.daily')
local M={}
-- Remember each incident separately. Losing one member of a set must not
-- page again for the survivors. Only confirmed failures permit a retry.
local function alert(p,state)
	local old=state.alert
	local prior=old and old.active or {}
	if old and not old.active then
		for key in old.key:gmatch('[^,]+') do
			if key:match(':critical$') then prior[key]={at=old.at,status=old.status,attempts=old.attempts or 1} end
		end
	end
	local active,due,issues={},{},{}
	local changed=old and not old.active
	for _,issue in ipairs(state.snapshot.health.issues) do
		if issue.severity=='critical' then
			local key=issue.id..':critical'
			-- Different kernel incidents can occupy successive journal windows.
			if issue.id=='kernel' then key=key..':'..issue.detail end
			local last=prior[key] or (issue.id=='kernel' and prior['kernel:critical'])
			if not last or (last.status=='failed' and last.attempts<3 and p.now-last.at>=300) then
				active[key]={at=p.now,status='unconfirmed',attempts=last and last.attempts+1 or 1}
				due[key]=true
				issues[#issues+1]=issue
			else active[key]=last end
		end
	end
	for key in pairs(prior) do if not active[key] then changed=true end end
	if not changed and not next(due) then return false end
	state.alert=next(active) and {active=active} or nil
	p.save(state)
	if next(due) then
		local sent=p.notify(state.id,{health={status='critical',issues=issues}})
		for key in pairs(due) do active[key].status=sent and 'sent' or 'failed' end
		p.save(state)
	end
	return true
end
-- Runs one checkup pass over the port P: sample a new slot unless DELIVERY_ONLY, publish its
-- note, deliver a pending review and manage the owner alert. Returns the saved state, or a
-- compact idle result when a delivery-only pass changed nothing, so the minutely retry timer
-- does not log the whole snapshot while there is nothing to deliver.
function M.run(p,delivery_only)
	local state=p.load()
	local wall=p.now+(p.utc_offset or 0)
	local slot=math.floor(wall/10800)
	local acted=false
	if not delivery_only and (not state or slot>state.slot) then
		local s=p.collect(); s.health=model.evaluate(s,state and state.snapshot)
		local history=daily.record(state,s,wall)
		state={slot=slot,id='host-checkup-'..slot,snapshot=s,native={status='pending'},alert=state and state.alert,daily=history}
		p.save(state); acted=true
	end
	if not state then return {status='empty'} end
	-- A native delivery failure must not block owner mail. Checkpoint the
	-- automatic alert first so the reviewer can see it before following up.
	if alert(p,state) then acted=true end
	if daily.send(p,state) then acted=true end
	if not state.note then state.note=p.publish(state.id,state.snapshot); p.save(state); acted=true end
	if state.native.status=='pending' or state.native.status=='deferred' then
		-- Uncertain sends are not immediately replayed, including after a crash.
		state.native={status='unconfirmed'}; p.save(state)
		state.native=p.deliver(state.note,state.id); p.save(state); acted=true
	end
	if delivery_only and not acted then return {status='idle',id=state.id,native=state.native.status} end
	return state
end
return M
