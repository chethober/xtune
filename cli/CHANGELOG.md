# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/).

## [1.8.0] - 2026-11-29

Includes everything in 1.7.0: per-user tuning, search-based tunes, the route matrix, bridge relays, and tune memory.

### Added
- `xtune tune` shows a live leaderboard on a terminal, and `xtune tune --json` prints one progress event per line (the human log stays on stderr).
- A server with nothing deployed yet can be tuned: `--address` is its public address. The test profile stays on the server so another machine on another network can join with `xtune tune --attach` while the test is up, and deploy uses every network's report.
- Deploy can keep the exact configs a report names (`Keep` labels), instead of only a count.

### Changed
- `xtune tune` defaults to smart depth. `xtune migrate` stays deep.
- Pressing Enter at "keep N" keeps 3 configs. The same default is used when there is no prompt.
- A config family that does not answer on its first samples is not swept any further.

## [1.7.0] - 2026-11-23

Everything in 1.7.0-rc, now a regular release: `xtune self-update` offers it, also to people on 1.7.0-rc.

### Added
- Per-user tuning: `xtune users tune NAME` gives a user their own configs (`--allow`, `--deny`, by config ID, kind,
  family or `via:RELAY`), order (`--pin`, `--max`) and client settings (`--knob SEL:fp=..,frag=..,mode=..`). A
  denied config refuses the user on the server too. `--lock order,hide,knobs` keeps users from changing those
  themselves; `--self-tune on` lets them tune their own configs from the app. `xtune presets` names a policy for
  many users (`users tune NAME --preset P`). Management links get the `tune` and `setTune` operations (resellers:
  their own users), and the subscription server `GET`/`PUT <subscription>/prefs` for the user's own choices.
- Tuning searches client settings instead of a fixed grid: each config kind has a search space (fingerprint,
  fragmentation ranges such as `frag:tlshello:20-60:5-15`, XHTTP mode, ALPN). A tune measures the usual settings
  plus samples, screens every variant quickly and gives the rest of the probes only to the ones that got through
  (successive halving), then evolves a second round from the best (`--evolve N`). `--grid` keeps the old grid,
  `--seed N` repeats a search. Shared bundles carry the exact variants.
- Multi-hop routes are tuned, not reused: `xtune tune` measures every variant through every relay too, in
  parallel (`--relays all|none|NAME,..`), with each relay forwarding the test ports for the tune and measuring its
  own leg to the server. The tune prints a configs × routes matrix; each route's score joins the network's ranking,
  and subscriptions list the best route for the network first, across the server and its relays. App reports on a
  relay's configs count for that route.
- Bridge relays: `xtune relay add|sync NAME --bridge` has the relay end REALITY itself (keys of its own) and reach
  the server with a second config measured from the relay, so each leg uses the config that gets through there.
  It connects as the same user, so quotas and usage still count on the server; it holds the users' IDs (rotate to
  revoke). Users added or rotated since the last sync do not get the bridge's configs until the next one.
- Tunes remember: every tune, shared-test report, check, personal tune and app report updates per-network weights
  of every setting value (Hedge with forgetting: evidence halves every 3 days) and the fragment ranges that worked,
  in `memory.json` on the server. The next tune's search samples by them, keeping a floor for exploration. Each
  user's own results per network order their subscription first (70% theirs, 30% the network's), unless they turn
  it off. `xtune memory [show | clear]`.
- Personal tunes: users with `--self-tune on` tune their own configs' client settings from the app
  (`GET`/`POST <subscription>/tune`), with their own credentials and no test instance; the best settings become
  theirs and count for their network's ranking.

### Fixed
- A pre-release is older than its release: `xtune self-update` and the app offer 1.7.0 to people on 1.7.0-rc.

## [1.6.1] - 2026-11-19

### Changed
- Nothing changed for the CLI. This release fixes a crash in the app's connection core (see the app's notes).

## [1.6.0] - 2026-11-18

### Added
- `xtune change ID [--sni] [--port] [--path] [--json]` gives one deployed config new settings in place (a new
  REALITY target, path or gRPC service name, or port; none given: the usual one for its kind), for a config blocked on
  users' networks while the server still works. The app's Manage tab does it from a tap.
- Time-of-day rankings: each network's ranking is kept for every four hours of the day as well as all day. The app
  sends its local hour with reports and asks for its profile with `?hour=`; configs that work there at this time of
  day come first (60% this time of day, 40% all day), and one blocked at this time goes last.
- `xtune public --json` (list, add, limit, link, token) prints the pools as JSON with their connect links, for the
  app's Manage → Share, which lists a pool in the xtune community directory (`community/`).

## [1.5.0] - 2026-11-14

### Changed
- The CLI's version jumps from 1.2.0 to 1.5.0 to match the app's: from now on both share one version and one release.
  Nothing else changed for the CLI between them.
- xtune and its client app are one repository: the CLI is in `cli/` and the app in `app/`. They share a version, and
  a release has the CLI's binaries and the app's Android, Linux and Windows builds. The install commands and the
  CLI's self-update are unchanged.
- `go install github.com/chethober/xtune@latest` stops at 1.2.0, the last version with the CLI at the repository's
  root. Use the installer or a release binary, or build from `cli/`.

## [1.2.0] - 2026-11-13

### Added
- `xtune users kick NAME IP [--minutes 60]` blocks one of a user's devices (client IPs) at once, whatever their
  device limit; `xtune users unblock NAME IP` lets it back. The xtune client app shows each user's devices with a
  Kick button.
- `xtune users --json list` gives each user's blocked IPs (`blocked`) and traffic by day for the last 31 days
  (`daily`), for the app's per-user charts.
- `xtune cloudflare token` reads the token from stdin when it is piped, so the app can set it over SSH without the
  token showing in the process list.

## [1.1.0] - 2026-11-13

### Added
- Tuning from the xtune client app: `xtune tune --prepare` (run on the server, which the app does over SSH) starts
  the test matrix for the deployed protocols and any asked for (`--protocols ssh,dnstt,mtproto,awg`) without
  measuring it, and prints it as a client profile, one config per variant. The app measures them from its own
  network and `xtune deploy REPORT`, now also run on the server itself, deploys from that report alone. `xtune tune
  --discard` stops a prepared or shared test. [Server →](docs/server.md#the-client-app)
- A deploy merged from several networks keeps one config of each opt-in protocol (SSH, DNS tunnel, MTProto,
  AmneziaWG, …) that worked on some network, as a single network's deploy already did.
- Endpoints for the xtune client app next to each subscription: `…/TOKEN/client`, the user's configs as JSON with
  what an app needs to connect to each (ordered for the app's network), and `POST …/TOKEN/report`, where the app
  sends what it measured, which joins that network's ranking. [Server →](docs/server.md#the-client-app)
- The subscription page's one-tap import links include the xtune client app (`xtune://import?url=…`).
- `pkg/tunnel`: the SSH (plain, TLS, CDN WebSocket, DNS tunnel) and AmneziaWG client, which tuning and the client
  app share.
- `protocols.ClientEntryFor`: one config of a client profile, for any entry and client settings.

### Fixed
- Country flags follow where the server is, not where its IP block is registered: the server looks up its
  outbound address's country from Cloudflare's `/cdn-cgi/trace`, with Team Cymru's registry country only as a
  fallback that is retried daily. Flags detected the old way are looked up again (a Dutch server in a block
  registered in Greece showed 🇬🇷).

### Changed
- The shared packages moved from `internal/` to `pkg/` (`pkg/remote`, `pkg/state`, `pkg/protocols`, `pkg/netinfo`,
  `pkg/cloudflare`, `pkg/dnstt`), so other programs, starting with the xtune client app, can import them. Their Go
  API is not covered by the 1.x promise yet ([Compatibility](docs/compatibility.md#go-packages)).
- Configs through a relay show the relay's flag and the main server's (`🇮🇷→🇳🇱 bob-teh1-r-tcp`; `{country}` is
  `IR→NL`), and `xtune relay` lists each relay's flag. The relay's country is looked up from the relay on
  `xtune relay add` and `sync`.

## [1.0.0] - 2026-11-01

The first stable release: from here on, `state.json`, backups, commands and flags, `--json` output and users'
links stay compatible across 1.x (see [docs/compatibility.md](docs/compatibility.md)).

### Added
- Country flags: config names in apps start with the flag of the country the server is in (looked up from its
  IP with Team Cymru's DNS service, again after `xtune migrate`; or chosen with `xtune names --country de`).
  Followers keep their own flags in the primary's subscriptions.
- `xtune names` (and *Names* in the server TUI): a server label and templates for config names
  (`{flag} {country} {server} {user} {id} {proto} {port} {via}`) and the subscription's name in apps
  (`Profile-Title` and the failover config). Without templates, names stay as before: `USER-ID` and
  `xtune - USER`, after the flag.
- Multi-hop through a relay (`xtune relay add NAME --ssh RELAY_HOST`, and *Relays* in the TUI): a server in your
  users' own country forwards ports to the main server (client → relay → server), for networks that filter
  international routes more than domestic ones. The relay runs only an Xray port forwarder (unit
  `xray-autotune-relay`): no keys and no users, so REALITY, Hysteria2, WireGuard and the SSH tunnels still end at
  the main server. Each TCP port is measured from the relay and left out when it cannot be reached. Configs through
  the relay join every subscription and the failover config as `RELAY-ID`, with the main server's flag
  (`{via}` names the relay in custom templates). `xtune relay sync` updates a relay after a redeploy or a move;
  until then its changed configs are left out of subscriptions, and `xtune doctor` says so.
- Named subscription import links: the user's page and `xtune users links` give one-tap links that add the
  subscription under its name to v2rayNG, Hiddify, Streisand and sing-box.

### Changed
- `state.json` and `usage.json` carry a schema number (`"schema": 1`). Files from every 0.x release are read and
  migrated (the only change: users' links to the Telegram bot removed in 0.7.0 are dropped); files from a newer
  xtune are refused instead of being rewritten without the fields this release does not know. Backups go through
  the same migrations. Tests read what each release from 0.1.0 to 0.10.1 wrote, with every field set.
- Internal: the server transport (SSH and local command execution, the state lock and the embedded `helper.sh`)
  moved to `internal/remote`. No change in behaviour.
- Internal: the data model and its storage (`State`, `Entry`, `User`, `Usage` and the settings they hold, with
  reading and writing `state.json` and `usage.json`) moved to `internal/state`. The format of both files is
  unchanged.
- Internal: building configs, share links, subscriptions, names and the VPN, tunnel and AmneziaWG profiles moved to
  `internal/protocols`.
- Internal: the Cloudflare API client moved to `internal/cloudflare`, and network and country lookups to
  `internal/netinfo`.
- CI runs the tests in random order, with the race detector, and checks the docs' links.

### Fixed
- Tests that failed when run more than once in a process (`-count`), because of a shared join limiter and ASN cache.

## [0.10.1] - 2026-10-28

### Fixed
- Repeated tuning now stops and resets existing test service units before starting them and collects failed
  transient units, avoiding the "already loaded or has a fragment file" startup error.
- Failed optional tunnel, AmneziaWG and OpenVPN test services are skipped so other configurations can still be tested.
- Network ASN detection falls back to public-IP trace endpoints and Team Cymru DNS when the metadata APIs are
  blocked or rate limited. If every lookup fails, the warning clarifies that configuration continues without ranking.

## [0.10.0] - 2026-10-28

### Added
- MTProto proxy (`--protocols mtproto`): Telegram's own proxy protocol, served in the tunnel server on a standard
  and a high TCP port and relayed to Telegram's data centres. Each user gets their own secret (derived from their
  UUID), so quotas, expiry, device limits and disabling apply; it opens in the Telegram app from a `t.me/proxy` link
  or QR code, with nothing to install. Tuning measures the handshake and the path to a data centre, like the VPNs.
- Dashboard: a live, full-screen overview in both the client and server TUIs — each deployed config with its state
  (active, quiet/probably blocked, idle) and traffic, and the users with quota bars and who is online. Read-only;
  `r` reloads, `q` goes back.
- `ROADMAP.md`: the plan toward v1.0 (MTProto, the TUI redesign, a stable state schema and CLI, a package split,
  a docs site) and v1.1.

## [0.9.2] - 2026-10-27

### Fixed
- `--host` of a saved server ignored its profile and logged in as root: it now takes the profile's user, port and
  key, unless `--user`, `--port` or `--key` say otherwise.

## [0.9.1] - 2026-10-27

### Fixed
- Public profiles didn't list Trojan among their protocols, so @chthvpnbot's guide left it out.

## [0.9.0] - 2026-10-27

### Added
- Clean IPs: with a CDN domain or the Worker relay, tuning scans a sample of Cloudflare's edge ranges from your
  machine (TLS for the domain, then `/cdn-cgi/trace`) and also measures the CDN and Worker configs through the best
  few (`tune`, `measure` and `migrate --clean-ips N`, default 3, 0 = off). Deployed configs keep the domain; a
  clean IP that measurably beat it goes into that network's ranking, so only users on that network get links that
  dial it (with the domain kept as SNI and Host). `xtune cfscan` lists the edge IPs that answer best from here.
- Per-network rankings: tunes, checks and measured reports look up their network's ASN and store, on the server, how
  each deployed config did from there (with the best clean IP there). The subscription server looks up each
  requester's ASN (Team Cymru's DNS service; through the CDN, `CF-Connecting-IP`) and lists that network's best
  configs first in the links, the page and the failover config. `xtune networks [list | del ASN | clear]`.
- `xtune check --every 6h`: repeated checks from a phone or computer on your users' network, each reported to the
  server for the rankings and the autopilot.
- Scheduled backups (`xtune backup schedule [--every 24h] [--telegram] [--s3 https://ENDPOINT/BUCKET[/PREFIX]]`,
  `status`, `now`, `off`): the enforce job sends a sealed backup to the alert Telegram chat and/or an S3-compatible
  bucket (Cloudflare R2, AWS S3, MinIO; SigV4), retries failures hourly and alerts once. Replaces the scheduled
  Telegram backups removed with the bot in 0.7.0.
- Autopilot: when every config at the server's address goes quiet while the CDN or Worker configs carry traffic, or a
  recent check from some network finds them all blocked while a relayed one works, an alert says the IP looks blocked
  and gives the `xtune migrate` command. `xtune autopilot digitalocean` moves a DigitalOcean droplet to a new reserved
  IP instead (at most once a day, and only when a check confirms the block: quiet traffic alone only alerts), points the direct domain at it with a Cloudflare token, and subscriptions hand out
  the new address (`State.clientIp`). `xtune autopilot status | rotate | off | reset`.
- Worker relay limits: hourly, each Worker's requests today are read from Cloudflare's analytics (the token needs
  Account Analytics:Read), with alerts at 80% and 100% of the free plan's 100,000 (`xtune cloudflare worker limit N |
  none`). `xtune cloudflare worker add` creates a Worker in another account on the same configs; subscriptions and
  failover configs list a config for each, `worker remove HOST` deletes one.
- Device limits across servers: followers report who is online, the primary counts each user's devices on every
  server (one IP on two servers is one device), keeps established devices and has followers block newcomers.
- Trojan over REALITY (`--protocols trojan`, `trojan://` links), and the CDN config over HTTP/3 (QUIC to Cloudflare)
  as a client knob. Both are skipped when the local Xray rejects them. (TUIC and ShadowTLS are not in Xray.)
- `xtune sub metrics [on | token | off]`: Prometheus metrics on the subscription server at `/PATH/metrics`, with a
  token of their own (bearer header, or in the URL).
- Russian and Chinese (Simplified) subscription pages (`xtune sub lang ru|zh`).
- `xtune doctor` reports failed scheduled backups, Workers near their daily limit, and an IP that looks blocked; the
  management link's `status` (@chthvpnbot) carries the same for the admin (`ipBlocked`, `backup`, `workers`).
- Recording a network's ranking first updates an older xtune on the server, which would drop the rankings.
- `xtune cloudflare token`, and `tune` when it asks for a token, print a link to Cloudflare's token form with
  xtune's permissions filled in (Account Analytics:Read included, for the Worker usage alerts).

### Fixed
- An expired user's subscription page showed its status as "expired %s".

## [0.8.0] - 2026-10-26

### Added
- AmneziaWG (`--protocols awg`): WireGuard with a disguised handshake, served by xtune itself (`xtune awg run`, the
  `xray-autotune-awg` unit, amneziawg-go on a TUN interface with NAT) on a standard and a high UDP port. Tuning
  measures it end to end through an in-process client on a userspace network stack, no root needed: MTU 1420 and
  1280, heavier junk packets, and an I1 packet shaped like a QUIC Initial. Users get `.conf` profiles for the
  AmneziaVPN and AmneziaWG apps; traffic, quotas, online devices and disabling count as for the other configs.
- Cloudflare Worker relay (`--protocols worker`): VLESS with VLESS Encryption over WebSocket to a Worker xtune
  creates on `workers.dev` (and on a random hostname of your zone), which relays it to a plain TCP inbound with a
  PROXY protocol line carrying the client's address. Deploys, migrates and restores re-point it;
  `xtune cloudflare worker status|sync|off` manages it, and `doctor` checks its routes.
- Cloudflare when tuning: the token comes from `XTUNE_CLOUDFLARE_TOKEN` (or the server's) and is kept on deploy; new
  domains get their DNS records and the CDN zone the SSL/TLS mode Full; `--zone` names the domains you leave out.
  The TUI's tune form asks for the zone and token.
- Public profiles list AmneziaWG and the Worker relay ("CF Worker") among their protocols, so @chthvpnbot shows
  members how to set them up.

### Fixed
- Deploying dropped the tuned WireGuard MTU and the DNS tunnel's resolver: deployed entries always had the defaults.
- Connect and management links from @chthvpnbot failed whenever a change needed an Xray restart (adding or
  enabling users with WireGuard deployed): since 0.7.0 these run in the subscription server, whose unit made /etc
  read-only, so rewriting xtune's units failed. The unit no longer does, and installing this xtune fixes existing
  units. Installing a release build of xtune on the server now also restarts the subscription server.

## [0.7.1] - 2026-10-24

### Fixed
- @chthvpnbot could not reach connect and management links ("Couldn't reach the xtune connect link"): it runs on
  tgcloud, whose fetch only allows ports 80 and 443, and the subscription server listens on a port such as 2053 or
  2096. Now, when port 443 is free, `xtune public add|link|limit|token|pause` and `xtune manage link|token|reseller`
  make the subscription server also listen on 443 (`sub.port443`), and these links point there, without a port.
  Users' subscription links keep their port. When 443 is in use, xtune says the bot cannot use the link.

## [0.7.0] - 2026-10-24

### Removed
- **Breaking:** xtune's own Telegram bot (`xtune bot`, the `xray-autotune-bot` unit), with its resellers by Telegram ID,
  user self-service and scheduled Telegram backups. The first enforce run after updating stops and removes the unit
  and drops the bot's settings and users' linked Telegram IDs; users added by resellers stay, managed by the admin.
  `xtune bot` now says where management went. Alerts (`xtune notify`) are unchanged, except that they no longer
  fall back to the bot.

### Added
- Management links (`xtune manage link|token|off`): users and plans from [@chthvpnbot](https://t.me/chthvpnbot) through
  `POST <link>` with `{"op": "status" | "users" | "user" | "add" | "limit" | "renew" | "enable" | "disable" |
  "resetUsage" | "rotate" | "resetSub" | "delete" | "plans" | "setPlan" | "delPlan", ...}` on the subscription server.
  Nothing runs on the server for it.
- Resellers as links (`xtune manage reseller add|limit|link|token|del NAME --users N --quota GB`): a reseller's link
  sees and changes only the users it added, within a user count and a total quota.
- The server TUI's *Telegram bot* screen is now *Manage from Telegram*.

### Fixed
- Re-tuning and deploying kept the users and settings but dropped the public profiles (`xtune public`).

## [0.6.0] - 2026-10-24

### Added
- Public profiles (`xtune public`): pools of users for sharing a server with a community through the open-source
  community VPN bot [@chthvpnbot](https://t.me/chthvpnbot) (open source: github.com/chethober/bots, `chthvpnbot`). `xtune public add NAME` takes per-member limits (or a
  plan) and a member cap, and prints a connect link on the subscription server. The bot joins and removes members
  through it (`POST <link>/join`, `POST <link>/leave` with `{"label": "..."}`, `GET <link>` for the pool's members,
  slots and protocols). Each member is an ordinary user `NAME-LABEL` with their own subscription link. Also
  `public list|limit|link|token|pause|resume|del`. Members expired for over a week are removed; joins are capped at
  30 a minute per pool.

## [0.5.1] - 2026-10-23

### Fixed
- `tune` with WireGuard and any other Xray protocol: the server test instance failed to start with
  `common/uuid: invalid UUID: <uuid>/mtu1280`. The MTU 1280 test peer, which exists only to get a WireGuard key of
  its own, was also added to the VLESS, Hysteria and Shadowsocks inbounds; it now goes on WireGuard inbounds only.

## [0.5.0] - 2026-10-23

### Fixed
- Android (Termux): downloads and every other lookup failed with `lookup github.com on [::1]:53: connection refused`
  (#4). Without cgo, Go reads nameservers only from `/etc/resolv.conf`, which Android does not have; xtune now asks
  `XTUNE_DNS` (comma-separated), Termux's own resolv.conf, then public resolvers, moving on when one does not answer.

### Added
- WireGuard, served by Xray: part of the default test matrix (a high port and a standard UDP port, MTU 1420 and 1280),
  with per-user keys and addresses, traffic accounting, quotas, `wireguard://` links and a `.conf` file for the
  official apps. Xray cannot add WireGuard users through its API, so user changes restart Xray when WireGuard is
  deployed.
- `tune --protocols ssh,dnstt,openvpn,ikev2` (or `vpn`, `all`) adds opt-in protocols to the test; a re-tune keeps
  testing the ones that are deployed, and deploy keeps the best working config of each besides the top N.
  - SSH tunnel: xtune's own SSH server (`xray-autotune-tunnels`), TCP forwarding only, no system accounts. Plain,
    plain with a WebSocket upgrade request first (HTTP Injector style payloads are answered), over TLS ("SSH-SSL"),
    and through the CDN domain. Plain SSH gets `ssh://` links (host key pinned); every SSH config also comes as a
    settings file for HTTP Injector style apps (server, port, SNI, payload, login).
  - DNS tunnel (dnstt, embedded): `--dns-domain t.example.com` (or `xtune domains --dns`), delegated to the server
    with an NS record (made through the Cloudflare API when a token is set). Variants per resolver: `--resolvers`,
    this network's, public UDP resolvers, DoH and DoT. It carries the SSH tunnel, the layout SlowDNS apps expect.
  - OpenVPN (UDP and TCP) and IKEv2 (strongSwan, EAP-MSCHAPv2), installed from the distribution's packages, with a
    CA of the deployment's own. Users log in with their name and password; `.ovpn`, `.sswan` (strongSwan app) and
    `.mobileconfig` (iPhone, iPad, Mac) profiles. Client ranges are NATed and kept away from private addresses.
    Tuning measures only whether and how fast their handshake answers: bringing a VPN up needs root on the client.
- Traffic, online devices, quotas, expiry and disabling apply to the SSH tunnels and VPNs too: the enforce job reads
  their counters and disconnects users who may no longer connect. Device limits are enforced at login for SSH and
  OpenVPN.
- `xtune users profiles NAME [--out DIR]` writes a user's profile files; the subscription page offers them for
  download with the SSH/VPN login, and the bot sends them with the links.
- `doctor` checks the tunnel server, VPN forwarding and NAT, and the DNS tunnel's delegation.

## [0.4.0] - 2026-10-21

### Added
- Blocked-config alerts: Xray now counts traffic per deployed config, and a config that carries nothing for 2 hours
  while others are in use is reported (once, and again when it is back). The bot's `/status` shows each config's
  last use.
- Usage history: traffic per user per day, kept 60 days: `xtune users usage NAME`, a 30-day chart on the
  subscription page, the last 7 days in the bot.
- Plans (`xtune plans`): named limits for `users add --plan` and `/add NAME PLAN`. `xtune users renew NAME`
  (and the bot's *Renew*) extends the expiry by the plan's days, from the current expiry, starts usage from zero
  and enables the user.
- Encrypted backups: `xtune backup --encrypt` (scrypt + AES-256-GCM); `restore` and `migrate --backup` ask for the
  passphrase (or read `XTUNE_BACKUP_PASSWORD`). `xtune bot backup on --every 24` sends admins one on a schedule;
  `/backup` sends one now.
- Bot: Persian (`xtune bot lang fa`); resellers who manage only their own users within a user count and total
  quota (`xtune bot resellers`); user self-service (`xtune bot self-service on`): users link their Telegram with
  their subscription link or an invite link, see their usage and links, and are warned at 80% and 100% of their
  quota and before and at expiry.
- Several servers under one subscription: `xtune peers enable` on a primary, `xtune follow PEER_URL` on others.
  Followers take the primary's users and report their traffic to it every minute; the primary's subscriptions and
  failover config include every server's configs.
- Cloudflare API (`xtune cloudflare`): `migrate` and `domains` update the DNS records, `cloudflare ssl` sets the
  SSL/TLS mode to Full, and `doctor` reads it from the API.
- Weekly REALITY target check: failing or slow targets are replaced (with subscriptions) or reported;
  `xtune sni check|refresh` runs it now.
- Server TUI: plans, renew, usage per day, several servers, Cloudflare, REALITY targets, and the bot's
  resellers, self-service, backups and language.
- Telegram management bot (`xtune bot enable`, or *Telegram bot* in the server TUI): list users, add them with
  limits, change limits, enable/disable, reset usage, rotate keys, reset subscription links and delete users, and
  get links with QR codes, from Telegram. It runs as the `xray-autotune-bot` unit, long-polls Telegram (no open
  port) and answers only its admins, who pair by messaging the bot or are set with `--admins` /
  `xtune bot admins ID,ID`. Destructive actions ask for confirmation, and commands sent while the bot was down
  for more than 10 minutes are dropped. With no alerts set up, enabling it sends alerts to the admin.
- `xtune doctor` checks the bot; deploys, restores and `self-update` keep it running.

## [0.3.0] - 2026-10-17

### Added
- `xtune backup`, `xtune restore` and `xtune migrate --to NEWHOST`: move a deployment to a new server (when its IP is
  blocked, say) with the same server keys, users, usage and subscription links. `migrate` tunes the new server from
  your network first; `--no-tune` keeps the configs as they were; `--backup FILE` works when the old server is gone.
- `xtune check`: a quick re-test of only the deployed configs from the current network, flagging blocked, flaky, slow
  and throttled ones. It measures with a hidden check user. Tunes and checks are kept in a local history
  (`xtune history`).
- Tuning for several networks: `tune --share FILE` leaves the test running for 2 hours and writes a bundle; testers on
  other ISPs run `xtune measure FILE` (no SSH access) and send back a report; `xtune deploy REPORT...` deploys configs
  chosen so every network gets one that does well there.
- Usage resets: `users add|limit --reset monthly|weekly`; the enforce job starts usage from zero each period.
- Persian subscription pages (right-to-left, Solar Hijri dates, Persian digits): picked from the browser's
  language, `?lang=`, or `xtune sub lang en|fa|auto`.
- `users list --json`, `users links NAME --json` and `users links NAME --qr` (QR codes in the terminal).
- Admin alerts by Telegram bot or webhook (`xtune notify`): quota at 80% and 100%, expiry soon and reached, and the
  deployed Xray not answering for 3 minutes.
- Hysteria2 port hopping in the test matrix (`hy2-hop`), when the server has iptables: a UDP range forwarded to one
  port, with the client's `udphop` mask. Skipped when the local Xray is too old for it.
- A split CDN variant (`split=cdn-up`): XHTTP uploads through the CDN, downloads straight from the server, into the
  same inbound.
- `xtune warp on|off`: a Cloudflare WARP outbound for chosen sites (default: AI services) or all traffic.
- `xtune self-update` (on the server it updates the server copy and restarts the subscription server), and a
  warning when the server runs a different xtune than the client.
- `xtune doctor`: services, listening ports, port-hopping rules, DNS records, the CDN's SSL/TLS mode, clock skew and
  certificate expiry.
- Client TUI: check, doctor, backup / move, update xtune. Server TUI: WARP, alerts, doctor, backup, update xtune,
  page language and usage resets.

### Changed
- The `xray-autotune` unit file is rewritten on every deploy, so it restores port-hopping rules after a reboot.

## [0.2.0] - 2026-10-17

### Added
- Server-side TUI: deploying installs xtune on the server, and `sudo xtune` there manages users, addresses, Xray and
  logs. `xtune console` (or *Server console* in the client TUI) opens it over SSH.
- Direct and CDN domains (`--domain`, `--cdn`, or the TUI). Links use the direct domain instead of the IP. A CDN domain
  adds a VLESS + XHTTP + TLS entry on a CDN-proxied port, included in the tune matrix. Both can be changed later on
  the server (`xtune domains`).
- Android (arm64, Termux) release builds and installer support.
- Live user changes through Xray's API (`adu`/`rmu`): adding, disabling, rotating or deleting a user no longer
  restarts Xray or disconnects anyone else. Older deployments migrate with one restart on their next change.
- Per-user traffic quota, expiry and device limit (`users add|limit --quota --days --devices`), enforced by the
  every-minute `xray-autotune-enforce` timer from Xray's stats: traffic totals, online IPs, over-quota and expired
  users taken off live, extra devices blocked for 10 minutes. `users list` shows status, usage and who is online;
  `users reset-usage` starts a user's traffic from zero.
- Subscription server (`xtune sub`, or *Subscription server* in the server TUI): one secret HTTPS link per user with
  a status page (usage, expiry, QR code), an app subscription with `Subscription-Userinfo` headers, and an
  automatic-failover Xray config at `/json`. Served through the CDN domain or with Let's Encrypt on the direct domain.
  `users reset-sub` issues a new link.
- Failover client config: every deployed config behind a `leastPing` balancer with health checks, ads blocked, and
  optionally a country's sites direct (`xtune country ir|cn|ru`).

### Changed
- Users are managed on the server only: `xtune users` runs there, and `tune --users` is gone. Deployments no longer
  create a default `user1`.
- Re-tuning an existing deployment keeps its server keys, certificate and users, so links change only where ports,
  SNIs or client settings change.
- The server copy of xtune lives in `/opt/xray-autotune` with a `/usr/local/bin/xtune` link; `uninstall` removes both.
- `xtune logs`, `xtune xray` and `xtune uninstall` work on the server itself when run without `--host`.

### Removed
- 3x-ui integration (panel users, quotas, expiry, panel Xray updates, panel logs).
- FreeBSD release builds.

## [0.1.0] - 2026-10-15

### Added
- `xtune tune`: temporary server test matrix (REALITY TCP/XHTTP/gRPC on several SNIs and ports, VLESS Encryption,
  Hysteria2, Shadowsocks-2022), tested from the local machine with uTLS fingerprint, fragmentation and XHTTP-mode variants;
  two-phase screening and sustained throughput benchmark; CSV results, share links and client configs.
- Deployment of the top N configs as the `xray-autotune` systemd unit, with per-user links and base64 subscriptions.
- User management for xtune deployments and for 3x-ui panels (quota, expiry, enable/disable, links).
- Xray version check and checksum-verified updates for the local binary, xtune's server copy and 3x-ui.
- Interactive TUI wizard with saved server profiles and a live log viewer.
- Safety: interrupt-safe cleanup, self-expiring server test instance, private-address blocking in deployed configs.
- One-line installers for Linux, macOS, FreeBSD and Windows.

[1.0.0]: https://github.com/chethober/xtune/compare/v0.10.1...v1.0.0
[0.10.1]: https://github.com/chethober/xtune/compare/v0.10.0...v0.10.1
[0.10.0]: https://github.com/chethober/xtune/compare/v0.9.2...v0.10.0
[0.9.2]: https://github.com/chethober/xtune/compare/v0.9.1...v0.9.2
[0.9.1]: https://github.com/chethober/xtune/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/chethober/xtune/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/chethober/xtune/compare/v0.7.1...v0.8.0
[0.7.1]: https://github.com/chethober/xtune/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/chethober/xtune/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/chethober/xtune/compare/v0.5.1...v0.6.0
[0.5.1]: https://github.com/chethober/xtune/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/chethober/xtune/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/chethober/xtune/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/chethober/xtune/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/chethober/xtune/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/chethober/xtune/releases/tag/v0.1.0
