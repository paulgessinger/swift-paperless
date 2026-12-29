---
title: Certificates
---
# Self-signed certificates

Swift Paperless works with self-signed certificates, as long as the certificate is in the iOS trust store. To check, open your server in Safari on the same device: if it loads without a certificate warning, the app can connect too.

This page shows how to create a certificate authority (CA) and a server certificate for Paperless-ngx with OpenSSL. It also covers [client certificates](#4-client-certificates-mutual-tls-mtls), in case your server requires mutual TLS (mTLS).

!!! note "Requirements for iOS"
    - The server certificate must be signed by a separate CA certificate.
    - Certificates can't be valid for more than 365 days, or they will be rejected.
    - The server certificate must include the `subjectAltName` (SAN) extension.
    - Client certificates must be exported to `.p12` with the `-legacy` flag.

!!! note "OpenSSL version"
    The commands need OpenSSL 3 or newer. The `openssl` that ships with macOS is LibreSSL, which doesn't support all of the options used here. You can install OpenSSL with Homebrew (`brew install openssl`), and check which one you are using with `openssl version`.

## Create a certificate authority { #1-creating-a-certificate-authority-ca }

```bash
openssl req \
  -newkey rsa:4096 \
  -x509 \
  -keyout ca.key \
  -out ca.crt \
  -days 365 \
  -nodes \
  -subj "/CN=MyCA"
```

This creates the CA's private key, `ca.key`, and its public certificate, `ca.crt`. You will use both to sign the other certificates.

!!! question "Why a separate CA?"
    iOS appears to reject connections if the server itself responds with a CA certificate. A separate CA also lets you issue several server and client certificates while only having to trust one.

## Create a server certificate { #2-creating-a-self-signed-server-certificate }

First, create a private key and a certificate signing request:

```bash
openssl req \
  -newkey rsa:4096 \
  -keyout server.key \
  -out server.csr \
  -nodes \
  -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1"
```

`subjectAltName` lists the hostnames and IP addresses the certificate is valid for. Browsers and operating systems check this list, and most no longer accept a certificate that only sets the common name (`CN`).

Then sign the request with your CA:

```bash
openssl x509 \
  -req \
  -in server.csr \
  -out server.crt \
  -CA ca.crt \
  -CAkey ca.key \
  -CAcreateserial \
  -days 365 \
  -copy_extensions copyall
```

Your Paperless-ngx server needs `server.key` (the private key) and `server.crt` (the signed certificate).

To check when the certificate expires, run:

```bash
openssl x509 -enddate -noout -in server.crt
```

### Trust the CA on your device

1. Send `ca.crt` to your iPhone or iPad, for example with AirDrop, and open it there. Only send the certificate, not `ca.key`.
2. In the iOS Settings app, go to **General → VPN & Device Management**, select the downloaded profile and install it.
3. Go to **General → About → Certificate Trust Settings** and turn on full trust for your CA.

The last step is easy to miss: without it, iOS still rejects your server's certificate. Once it's done, your server should open in Safari without a warning.

## Client certificates (mTLS) { #4-client-certificates-mutual-tls-mtls }

With regular TLS, only the server proves its identity. With mutual TLS, the client has to present a certificate as well, so only devices that have one can connect to your server. Cloudflare has a [longer explanation of mTLS](https://www.cloudflare.com/learning/access-management/what-is-mutual-tls/).

### Create a client certificate { #generating-a-client-certificate }

Create a private key and a certificate signing request:

```bash
openssl req \
  -newkey rsa:4096 \
  -keyout client.key \
  -out client.csr \
  -nodes \
  -subj "/CN=client"
```

Then sign the request with your CA:

```bash
openssl x509 \
  -req \
  -in client.csr \
  -out client.crt \
  -CA ca.crt \
  -CAkey ca.key \
  -CAcreateserial \
  -days 365
```

This gives you the client's private key, `client.key`, and its signed certificate, `client.crt`.

### Export it for iOS { #5-converting-the-client-certificate-for-apple-platforms }

iOS needs the key and certificate combined in a single `.p12` file:

```bash
openssl pkcs12 \
  -export \
  -out client.p12 \
  -inkey client.key \
  -in client.crt \
  -legacy
```

OpenSSL asks you to set a password, which you will need again when you import the file. Without `-legacy`, iOS and macOS may reject the file.

### Use it in the app

Save `client.p12` to the Files app on your device. Don't install it in the iOS Settings app: apps can't use certificates installed there.

1. On the login screen, tap the **⋯** button and choose **Identities**. If you're already logged in to a server, you can also find this under **Settings → Identities**.
2. Tap **+**, then **Select Certificate**, and pick the `.p12` file.
3. Enter the password you set during the export, and tap **Save**.
4. Back on the login screen, select the certificate under **Identity**, then continue logging in.

The **Identity** option only appears once you have imported a certificate. After logging in, Settings shows the certificate in use as **Active Identity**.

### Test the connection { #6-testing-mtls-with-curl }

If the app can't connect, check from your computer that the server accepts the client certificate. `--cacert` makes curl trust your CA:

```bash
curl -L https://localhost:8443 --cacert ca.crt --cert client.crt --key client.key
```
