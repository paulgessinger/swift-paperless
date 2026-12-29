# Supported versions

!!! info
    Paperless-ngx is a dynamic project with frequent updates. I'm trying to keep the app working as best as I can! If you notice any issues after upgrading, please [let me know](https://github.com/paulgessinger/swift-paperless/issues/new?template=bug_report.yml).

## Backend Versions

The app needs Paperless-ngx [v1.14.1](https://github.com/paperless-ngx/paperless-ngx/releases/tag/v1.14.1) or newer, and works with Paperless-ngx 3. Some features need a more recent version; the [release notes](../release_notes/v1.12.0.md) say which.

## API Versions

The app supports versions 3 through 10 of the [Paperless-ngx API](https://docs.paperless-ngx.com/api/).

## Version Detection

The app reads the versions from these HTTP headers in the server's responses:

- `X-Version`: Backend version
- `X-Api-Version`: API version

If you use a reverse proxy, make sure it doesn't remove them. If the server's API version is newer than the app supports, the app uses version 10.
