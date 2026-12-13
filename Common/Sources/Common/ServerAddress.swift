//
//  ServerAddress.swift
//  Common
//

import Foundation

/// How a server is recognised across devices: its URL in a normalised form,
/// plus the username. A changed URL or username is a different server.
public enum ServerAddress {
  /// `url` with the scheme and host lowercased, the scheme's default port
  /// dropped, no user info, and a path ending in `/`.
  public static func normalized(_ url: URL) -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return url.absoluteString
    }
    let scheme = components.scheme?.lowercased()
    components.scheme = scheme
    components.host = components.host?.lowercased()
    if let port = components.port,
      (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
    {
      components.port = nil
    }
    components.user = nil
    components.password = nil
    if !components.path.hasSuffix("/") {
      components.path += "/"
    }
    return components.url?.absoluteString ?? url.absoluteString
  }
}
