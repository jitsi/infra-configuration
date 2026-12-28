# haproxy and the jitsi ingress

## haproxy for jitsi shards

HAProxy is globally deployed on Jitsi edge nodes to ensure that signaling
traffic for a conference reaches the appropriate shard. There is a global mesh
of haproxies per envrionment with usually two deployed in an instance pool per
region.

HAProxy stick tables are used to map conference names to shards. These are
synchronized across the global mesh. Baron finds split brains and alerts on
them. The `monitor haproxy` job is deprecated: it does not run, and nothing
replaces its patch step.

HAProxies rely on consul service discovery to find shards and identify them as
backends.

### deploying haproxy

For an entirely new region, consul needs to know the current live (GA) release.
Do this by going to a consul server in the region/environment and create an
entry in the kv store, e.g.,
`consul kv put releases/stage-8x8/live release-3629`

Now use the `haproxy-create-release` jenkins job to build new CloudFormation or
Terraform stacks:

This job is also used to build new images ahead of the `haproxy-recyle` job,
which is used to replace existing HAProxy instances with fresh instances on the
latest release created for the region/environment.

The recycle job adds instances to the AWS ASG or OCI Instance Pool that run the
new release, allows them to mesh with the old instances, then tears down the
old instances. Running this job will break existing websocket connections to
signal nodes, but the Jitsi clients are generally resilient to this.

Given that this job will potentially disrupt all traffic for an environment, it
can be run by hand from the jenkins machine using the `SCALE_UP_ONLY` and
`SCALE_DOWN_ONLY` flags. By scaling up only, one can look more closely at
whether or not the mesh is behaving properly before scaling down the old
instances.

### configuring haproxy

The HAProxy configuration files are built using ansible. Since this includes a
list of shards in an environment, this means that they must be rebuilt every
time shards are added or deleted from the environment. The `haproxy-reload` job
is used to refresh HAProxy configurations across the mesh:
* https://jenkins.jitsi.net/job/haproxy-reload

When a HAProxy is provisioned it is tagged with a release branch. This branch
will always be used to generate the configuration.

Most HAProxy configuration is in the `hcv-haproxy-configure` role.

Before each reload and each stop, systemd saves the server states to `haproxy_state_file`.
HAProxy loads that file when it starts again, so agent drains and agent weights survive a reload.
If a save fails or is incomplete, the file is deleted, and the next start or reload has no saved states.
After a crash, a kill, or a failed start, systemd deletes the file, so HAProxy starts with no saved states.
The file is under `/run`, which a reboot clears, so HAProxy starts with no saved states.
A manual `drain` or `maint` survives a reload on a server with no agent check, such as a shard backend.
On a server with an agent check, the next agent reply overrides the saved state.
A stopped agent check (`disable agent`) is also saved, so no agent reply overrides the state until `enable agent`.
If a server keeps its name across a reload but its port or agent port changes, HAProxy keeps the saved ports.
The address follows the new config.
VM shards use fixed ports, so this does not affect them.
Shards from the `jitsi_meet_backend` Nomad pack use dynamic ports, so they can keep a stale port.

### haproxy upgrade checklist

* Is the haproxy version what you expect?
    * `haproxy -v`
* Do the ASGs or Instance Pool dashboards show the proper number of instances?
* Does Baron report any split brains? The `monitor haproxy` job is deprecated.
* Do all of the haproxies show each other as peers and have the stick table?
    * `ssh-jitsi [haproxy]`
    * `echo "show peers" | sudo -u haproxy socat stdio /var/run/haproxy/admin.sock | grep addr | grep haproxy`
    * `echo "show table nodes" | sudo -u haproxy socat stdio /var/run/haproxy/admin.sock`
* Is the tenant pin service working properly on the haproxies?
    * `sudo service tenant-pin status`
* Are haproxies behaving as expected in the Jitsi HAProxy dashboard?
    * https://eightxeight.grafana.net/d/jitsi-haproxy-prod/jitsi-haproxy

### live release

By default, HAProxy forwards traffic to the live (aka GA) release. It reads the
value in the map at `/etc/haproxy/maps/live.map` and that release backend is the
default backend that HAProxy traffic is sent to.

### tenant pinning

HAProxy enforces tenant pins to releases at the network ingress based on the
contents of `/etc/haproxy/maps/tenant.map`.

This map is maintained by the `tenant-pin` service, which uses the
`haproxy_tenant_sync.py` script to scrape tenant pins from the consul key-value
store. If there is a problem with this service, tenant pinning may get out of
date.

### region failover tiers

Each release R has up to 3 tier backends: `release-R-t1`, `release-R-t2` and
`release-R-t3`. Tier 1 is the home region of the HAProxy. Tier 2 is the next
`haproxy_tier_2_region_count` regions, 3 by default. Tier 3 is every other
region. HAProxy writes no tier 3 when no region is left for it.

The region order comes from `haproxy_regions_by_region` for the HAProxy region.
The template keeps only the regions in `consul_wan_regions_oracle`. So the
regions of 1 tier name are different on HAProxies in different regions.

In tier k, the shards of release R in the tier-k regions have weight 256 and an
agent check. Every other passing shard has weight 0 and tracks its agent-checked
line. A weight-0 shard takes no new rooms, but a stick match still reaches it.
So an existing meeting stays on its shard, also across regions and releases.

When the switch is on, a new room uses the first tier of its release with a
usable shard. The release is the tenant pin if `release-<pin>` has a usable
server, else the live release. If no tier of a pinned release has a usable
shard, the room uses the tiers of the live release. If no tier has a usable
shard, the room uses the pin rule and the live rule, as before.

The Consul key `haproxy/<env>/tiers` is the switch. Each region has its own
Consul KV, so each region has its own switch. Only the exact value `on` turns
the tiers on. A missing key or any other value gives `tiers off`.

* Turn the tiers on in 1 region:
    * `consul kv put -datacenter=<env>-<region> haproxy/<env>/tiers on`
* Turn the tiers off in 1 region:
    * `consul kv put -datacenter=<env>-<region> haproxy/<env>/tiers off`
* To change every region, run the command once for each region.
* Test 1 HAProxy without Consul. The value lasts until the next reload or the next render of the map:
    * `echo "set map /etc/haproxy/maps/tiers.map tiers on" | sudo -u haproxy socat stdio /var/run/haproxy/admin.sock`

consul-template writes `/etc/haproxy/maps/tiers.map`, and `update-haproxy-map.sh`
loads it with no reload.

Sessions per tier backend show where new rooms go:
`sum by (host, proxy) (rate(haproxy_backend_sessions_total{proxy=~"release-[0-9]+-t[123]"}[5m]))`.
Sessions in a `-t2` or `-t3` backend mean that the region failed over.

When the switch is on, normal traffic goes through `release-R-t1`. The
`release-N` backends then carry only fallback traffic. A query on 1 exact
`release-N` backend goes quiet. A query on `proxy=~"release-.*"` already
includes the tier backends.

### tenant connection rate limit

HAProxy caps the rate at which a single tenant can open XMPP connections.
It counts websocket upgrades on `/xmpp-websocket`, `/<tenant>/xmpp-websocket`
and `/v1/_ws/.../xmpp-websocket`, and new BOSH sessions on `http-bind` (a POST
whose body has no `sid`). Attempts are counted per tenant in the
`tenant_connect_rates` stick table over a sliding 10 s window. Each haproxy
counts on its own, so the cap applies per haproxy. The table is not in the
peers section, because a peer update overwrites the local counters instead of
adding to them. A reload starts the count again. Untenanted traffic is not
counted.

Anything over `haproxy_tenant_connect_rate_10s` (default 100) is a hit. With
`haproxy_tenant_connect_rate_limit_enforce: true` a hit gets a 429 from the
`tenant_rate_limited` backend. The client retries with its own backoff, so a
burst of joins from one customer is spread over minutes instead of landing on
one shard in one minute, which saturates prosody and wedges jicofo. Reconnects
count as well. With enforce false (the default) hits are only counted and
logged, so a new environment can size the cap before it bites.

A stream resume is a websocket upgrade with `previd=` in the URL. It does not
count against `haproxy_tenant_connect_rate_10s`. Resumes are counted in the
`tenant_resume_rates` table against `haproxy_tenant_resume_rate_10s` (default
5000). A resume costs no MUC join, and the client reloads the page after 2
failed resumes. A haproxy recycle resumes every websocket of a tenant within
about 3 s, so this cap must stay well above the new-connect cap. It still
stops a storm of resumes, real or with a fake `previd`.

Observability:

- every hit logs one line at `notice`, with `tenant=`, `rl_hit=`, `ws_rate=`,
  `resume_rate=` and `enforce=`, even where http logging is off. The line has the path but no
  query string, because the query string carries the JWT. `option logasap`
  writes the line when the request is forwarded, not when the websocket closes.
- `echo "show table tenant_connect_rates" | socat stdio /run/haproxy/admin.sock`
  (or `tenant_resume_rates`) shows per tenant the live rate, `gpc0` (hits since the last reload) and
  `gpc0_rate` (hits per minute)
- when enforcing, `haproxy_backend_requests_denied_total{proxy="tenant_rate_limited"}`
  counts the 429s

Disable the whole thing with `haproxy_tenant_connect_rate_limit_enabled: false`.
`jitsi_meet_enable_shard_ws_proxy` defaults to true in the `jitsi-meet` role.
When it is on, config.js sends websockets to `/v1/_ws/<shard>/xmpp-websocket`,
and the load balancer sends that path to the nginx proxy on port 8089. Those
websockets bypass this limit. Check the site vars before you rely on the cap.

## haproxy and jigasi

*TBD*
