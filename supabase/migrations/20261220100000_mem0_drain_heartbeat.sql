-- Heartbeat for the Mem0 erase drain. After 20261220000000.
--
-- The sweep (every 5 minutes) wakes the drain only while a row is open, so
-- with an empty queue the drain never ran and a broken wake-up (pg_net, the
-- URL or the secret) went unnoticed: the stuck/overdue alarms treat missing
-- data as fine. This job wakes it every 15 minutes regardless; every
-- authenticated run reports DrainHeartbeat (and the counts, zeros included),
-- and the Mem0DrainHeartbeatAlarm fires when none arrives for 30 minutes.

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'mem0-erase-heartbeat';
  perform cron.schedule('mem0-erase-heartbeat', '*/15 * * * *', 'select public._mem0_wake()');
end $$;
