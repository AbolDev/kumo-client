// A relay for the calls the Kumo app makes to Mozilla (the Firefox account and its OAuth host, the VPN service and the list of
// servers), for a network that blocks Mozilla's addresses but not a Cloudflare one. It carries those hosts and nothing else.
//
// The app sends  https://<this worker>/<host><path>  and the worker sends  https://<host><path>  on, with the same headers
// (the signature of an account call is made over the address Mozilla sees, so nothing is changed on the way).
//
// It does not carry the traffic of the VPN itself: that goes to the servers of the list, which is another matter (a proxy
// chain of the app can be used for it).

const HOSTS = new Set([
  'api.accounts.firefox.com',
  'oauth.accounts.firefox.com',
  'accounts.firefox.com',
  'vpn.mozilla.org',
  'firefox.settings.services.mozilla.com',
]);

// Headers that tell who is behind the relay or that belong to the hop between the app and the worker.
const DROP = [
  'host',
  'cf-connecting-ip',
  'cf-ipcountry',
  'cf-ray',
  'cf-visitor',
  'cf-worker',
  'x-forwarded-for',
  'x-forwarded-proto',
  'x-real-ip',
];

export default {
  async fetch(request) {
    const url = new URL(request.url);
    const match = url.pathname.match(/^\/([^/]+)(\/.*)?$/);
    if (!match || !HOSTS.has(match[1])) {
      return new Response('not found', { status: 404 });
    }
    const target = new URL(`https://${match[1]}${match[2] || '/'}${url.search}`);
    const headers = new Headers(request.headers);
    for (const name of DROP) headers.delete(name);
    const hasBody = request.method !== 'GET' && request.method !== 'HEAD';
    const answer = await fetch(target, {
      method: request.method,
      headers,
      body: hasBody ? request.body : undefined,
      redirect: 'manual',
    });
    return new Response(answer.body, { status: answer.status, headers: answer.headers });
  },
};
