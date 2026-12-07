# Relay for the Firefox VPN calls

For a network that blocks Mozilla's addresses (the Firefox account, the VPN service, the list of servers) but lets a
Cloudflare address through. It is a Cloudflare Worker that passes the calls of the app on to the account hosts
(`api.accounts.firefox.com`, `oauth.accounts.firefox.com`, `accounts.firefox.com`), the VPN service and the list of servers, and to nothing else.

1. Install Wrangler and sign in to your own Cloudflare account: `npm i -g wrangler && wrangler login`.
2. In this folder, run `wrangler deploy`. It prints the address of the worker, like `https://kumo-mozilla-relay.<you>.workers.dev`.
3. In Kumo, open Free connections, then Firefox VPN, and paste that address in "Relay address".

What it does not do: it does not carry the traffic of the VPN itself, only the calls that sign in and ask for the pass and the
list. The servers of the list are reached the usual way; where they are blocked too, use a proxy chain (Settings, Network).

A password sign-in through the relay can be refused: Mozilla's edge answers a login that comes from a Cloudflare address with a
browser check (HTTP 406), and its script refuses to be fetched from there, so the check cannot be solved on the relay. The
refresh, the pass and the list go through it as they are; for the sign-in itself use the browser sign-in or a refresh token.

The relay sees what Mozilla sees: the sign-in proof derived from the password (not the password itself) and the tokens. So
deploy it in your own Cloudflare account and do not use a relay somebody else runs. The worker answers to anyone who knows its
address, but it only forwards to the hosts above. It keeps no log of its own.
