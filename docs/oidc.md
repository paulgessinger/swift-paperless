# OpenID Connect (OIDC) Login

!!! note "Requirement"
    OIDC login requires Paperless-ngx 3.0 or newer.

Swift Paperless can log in with the OpenID Connect (OIDC) providers configured on
your Paperless-ngx server. The provider needs a few settings for this to work.

## Provider Requirements

- It must support OIDC, including a discovery document. OAuth2 alone isn't enough.
- It must allow public clients that use PKCE **without a client secret**, because
  an app can't store a secret safely.
- The account you log in with must be linked to a Paperless-ngx user.

## Callback URL

Add this redirect URI to the client in your provider's configuration:

```
x-paperless://oidc-callback
```

## Second Factor (TOTP)

If your Paperless-ngx account has two-factor authentication turned on, the app
asks for a code after you log in with the provider. You can enter a 6-digit code
from your authenticator app or an 8-digit recovery code.
