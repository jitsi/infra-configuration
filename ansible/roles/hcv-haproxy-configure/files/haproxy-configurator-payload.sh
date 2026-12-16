#!/bin/bash

# payload of the haproxy-configurator, assumed to be an operation protected by a consul lock

echo -n "jitsi.config.haproxy.reconfig_locked:1|c" | nc -4u -w1 localhost 8125

if [ -n "$1" ]; then
    TEMPLATE_LOGFILE=$1
else
    echo "hap-cfg-payload: missing TEMPLATE_LOGFILE, exiting"
    exit 1
fi

function timestamp() {
  echo $(date --utc +%Y-%m-%d_%H:%M:%S.Z)
}

function log_msg() {
  echo "$(timestamp) [$$] hap-cfg-payload: $1" | tee -a $TEMPLATE_LOGFILE
}

log_msg "entered haproxy-configurator-payload.sh"

function worker_pid() {
  echo "show info" | socat -t 5 /var/run/haproxy/admin.sock stdio 2>/dev/null | awk '/^Pid:/ {print $2}'
}

# kill -USR2 exits 0 even when haproxy rejects the new config at load time and keeps the old
# worker, so a new worker pid is the only sign that the new config is live
function wait_for_new_worker() {
  local new_pid
  for _ in {1..30}; do
    new_pid=$(worker_pid)
    if [ -n "$new_pid" ] && [ "$new_pid" != "$1" ]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

[ -z "$DRAFT_CONFIG" ] && DRAFT_CONFIG="/tmp/haproxy.cfg.test"

if [ -n "$2" ]; then
    DRAFT_CONFIG_VALIDATED=$2
else
    log_msg "missing DRAFT_CONFIG_VALIDATED, exiting"
    FINAL_EXIT=1
fi

diff $DRAFT_CONFIG_VALIDATED /etc/haproxy/haproxy.cfg
if [ $? -eq 0 ]; then
    log_msg "the validated draft config is identical to the installed config; skipping"
    exit 0
fi

# keep the live config, to restore it if haproxy does not load the new one
if ! cp /etc/haproxy/haproxy.cfg /etc/haproxy/haproxy.cfg.last-good; then
    log_msg "could not save /etc/haproxy/haproxy.cfg as last-good; not reloading"
    echo -n "jitsi.config.haproxy.reconfig_failed:1|c" | nc -4u -w1 localhost 8125
    exit 1
fi

log_msg "draining from load balancer"
/usr/local/bin/oci-lb-backend-drain.sh $TEMPLATE_LOGFILE
if [ $? -gt 0 ]; then
    log_msg "haproxy failed to drain from the load balancer"
    FINAL_EXIT=1
fi

if [[ "$FINAL_EXIT" -eq 0 ]]; then
    log_msg "reloading haproxy"

    # without the old pid, any pid would count as new and a failed load would look live
    OLD_WORKER_PID=$(worker_pid)
    if [ -z "$OLD_WORKER_PID" ]; then
        log_msg "could not read the haproxy worker pid from the admin socket, so a reload cannot be checked; not reloading. Check systemctl status haproxy"
        echo -n "jitsi.config.haproxy.reconfig:0|c" | nc -4u -w1 localhost 8125
        FINAL_EXIT=1
    else
        if ! cp $DRAFT_CONFIG_VALIDATED /etc/haproxy/haproxy.cfg; then
            log_msg "could not copy the validated draft into /etc/haproxy; restoring the previous config"
            FINAL_EXIT=1
        elif ! service haproxy reload; then
            log_msg "haproxy failed to reload; restoring the previous config"
            FINAL_EXIT=1
        elif ! wait_for_new_worker "$OLD_WORKER_PID"; then
            log_msg "haproxy did not load the new config, see journalctl -u haproxy; restoring the previous config"
            FINAL_EXIT=1
        else
            NEW_CONFIG_LIVE=1
            echo -n "jitsi.config.haproxy.reconfig:1|c" | nc -4u -w1 localhost 8125
        fi

        if [ -z "$NEW_CONFIG_LIVE" ]; then
            # restored, the files differ again, so the same draft offered again retries instead of skipping
            if ! cp /etc/haproxy/haproxy.cfg.last-good /etc/haproxy/haproxy.cfg; then
                log_msg "could not restore the previous config: /etc/haproxy/haproxy.cfg holds a config haproxy did not load"
            fi
            echo -n "jitsi.config.haproxy.reconfig:0|c" | nc -4u -w1 localhost 8125
        fi
    fi
fi

# undrain the haproxy from the load balancer
log_msg "undraining from load balancer"
DRAIN_STATE="false" /usr/local/bin/oci-lb-backend-drain.sh $TEMPLATE_LOGFILE
if [[ $? -gt 0 ]] && [[ "$FINAL_EXIT" -eq 0 ]]; then
    log_msg "failed to undrain the load balancer"
    FINAL_EXIT=1
fi

# if the new config is not live, /etc and the draft differ, and a consul-template reload would
# retry about every 60 s, draining the load balancer each time
if [ -n "$NEW_CONFIG_LIVE" ]; then
    # log that a reconfigure happened
    log_msg "reloaded haproxy with new config"

    # copy the live config over test config and kick off consul-template to make sure there are not any new changes
    diff /etc/haproxy/haproxy.cfg $DRAFT_CONFIG
    if [ $? -ne 0 ]; then
        log_msg "live config is different than test config; reloading consul-template"
        cp /etc/haproxy/haproxy.cfg $DRAFT_CONFIG
        service consul-template reload
        if [[ $? -gt 0 ]]; then
            log_msg "consul-template failed to reload"
            FINAL_EXIT=1
        fi
    fi
fi

if [[ $FINAL_EXIT -gt 0 ]]; then
    echo -n "jitsi.config.haproxy.reconfig_failed:1|c" | nc -4u -w1 localhost 8125
    exit 1
else
    echo -n "jitsi.config.haproxy.reconfig_failed:0|c" | nc -4u -w1 localhost 8125
fi

exit $FINAL_EXIT