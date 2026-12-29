# Can't connect to the server

First, open the server address in Safari on the same device. If that doesn't work either, the problem is in the network or on the server, not in the app.

If it does work in Safari, check the address in the app:

- Don't include `/api`.
- Include the port if your server uses one, for example `192.168.1.10:8000`.
- Make sure `http` or `https` matches what your server uses.

These problems have their own pages:

- Local addresses: [Login fails for a local address](local-network-denied.md)
- Certificate errors: [Certificates](certificates.md)
- Permission errors: [Minimum permissions](permissions.md)

## VPN

If your server is only reachable over a VPN, the VPN has to be connected before the app can load anything. If you connect it on demand or with a Shortcuts automation when the app opens, the first requests can fail because the VPN isn't ready yet. From version 1.11, the app retries on its own once the VPN connects.

## Reverse proxies and Cloudflare Access

If your proxy requires certain headers, add them to the app. On the login screen, tap the **⋯** button and choose **Extra headers**. For a server you're already logged in to, they are under **Settings → Extra headers**.

For Cloudflare Access with a service token, add these two:

| Key | Value |
|---|---|
| `CF-Access-Client-Id` | The client ID of the service token |
| `CF-Access-Client-Secret` | The client secret of the service token |

Don't use the `Authorization` header, for example for Basic auth. Paperless-ngx uses it for the app's API token, so the two conflict. Set up your proxy to check a different header instead.

If the OpenID Connect option doesn't show up behind Cloudflare Access, log in with an API token instead. This is tracked in [#930](https://github.com/paulgessinger/swift-paperless/issues/930).

If your proxy requires a client certificate, see [Client certificates](certificates.md#4-client-certificates-mutual-tls-mtls).

## Servers that log you in automatically

If your server uses `PAPERLESS_AUTO_LOGIN_USERNAME`, or your proxy handles the login, set **Mode** to **No credentials** when logging in.

## Still not working?

Open an issue on [GitHub](https://github.com/paulgessinger/swift-paperless/issues/new?template=bug_report.yml) with the error message and how your server is set up. Leave out your server address, tokens and other secrets.
