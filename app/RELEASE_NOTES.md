**Home tab (preview)**
- Pick where you exit from one place: the location row on Home opens a map and the list of places with their delays. Tap a place on the map to use its best config. "All configs" still opens the Configs tab.
- The map shows the route of the config you picked even before you connect.
- Three simpler home layouts to try with `--dart-define=HOME_VARIANT=a|b|c`; the current home stays the default.

**Tuning from the phone**
- A tune now works like the CLI: it screens every config, measures speed only for the ones that answer, and skips the rest of a family once a sample of it fails. The progress line is a real count and a time estimate.
- Clean Cloudflare addresses are scanned from the phone, which is the network that matters, and the CDN and Worker are measured through the best few.
- Results are a leaderboard by family, with the same works / throttled / flaky / blocked badges as Check. Switches choose what to deploy, and the page says what that replaces, keeps and adds. Users and links stay.
- When nothing answers, the page says the IP looks blocked and offers a CDN or Worker, or moving the server.
- Another phone on the same server can measure the tune that is already open. The page lists who has measured and how long the test stays up.
- The screen stays on while a tune runs, and a notification says when it is ready to deploy. The measured report is kept if the app is closed. On Linux and Windows the VPN pauses for the tune and comes back after.
- After Check, when one or two configs are blocked here and others work, those can get new settings without a full tune.

**First connection**
- From a fresh install, add a server over SSH (xtune already installed on it), tune it from this network, and connect. The app creates a user if the server has none and imports that subscription.

**Your own configs**
- On an xtune subscription, Check shows your configs as the server gives them to you: put the ones you like first, hide the ones you do not want, and choose whether your own results on each network order them there. Your choices are kept on the server, for all your devices. Whatever your admin set is shown and cannot be changed.
- When your admin allows it, the app tries variants of your configs from where you are and the server keeps the best settings of each for you.
- Users → a user → Tuning: turn configs off for that user, pin configs first, set a config's client settings, choose a preset, let the user tune their own configs, and choose what they may change themselves.

**macOS**
- The app is built for Mac (Apple silicon and Intel) as well as Android, Linux and Windows. Proxy mode sets the system proxy. Whole-device mode is not available on macOS yet.

Updating: install over the previous version; your subscriptions, settings and servers stay.
