import Foundation

/// The server's answer to a document upload.
public enum UploadResponse {
  /// The id of the task that consumes the file, or `nil` from a server that
  /// does not name it.
  /// - Throws: the ``RequestError`` of an answer other than success.
  public static func taskUUID(
    data: Data, response: URLResponse?, sentVersion: UInt? = nil
  ) throws -> UUID? {
    guard let response = response as? HTTPURLResponse, let status = response.status else {
      throw RequestError.invalidResponse
    }
    switch status {
    case .ok:
      // The body is the task id as a JSON string; servers before the task
      // API answered "OK".
      return (try? JSONDecoder().decode(String.self, from: data)).flatMap(UUID.init(uuidString:))
    case .forbidden:
      throw RequestError.forbidden(body: data)
    case .unauthorized:
      throw RequestError.unauthorized(body: data)
    case .notAcceptable:
      throw RequestError.unsupportedVersion(sentVersion: sentVersion)
    default:
      throw RequestError.unexpectedStatusCode(code: status, body: data)
    }
  }
}
