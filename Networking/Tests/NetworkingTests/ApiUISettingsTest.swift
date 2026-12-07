//
//  ApiUISettingsTest.swift
//  Networking
//

import DataModel
import Foundation
import Testing

@testable import Networking

@Suite
struct ApiUISettingsTest {
  @Test
  func testMinimumVersionDecode() throws {
    let data = try #require(testData("Data/UISettings/ui_settings_min_version.json"))
    let response = try JSONDecoder().decode(ApiUISettings.self, from: data).domain

    #expect(response.user == User(id: 3, isSuperUser: true, username: "paperless"))
    let settings = response.settings
    #expect(!settings.documentEditing.removeInboxTags)

    let permissions = response.permissions
    #expect(permissions.test(.add, for: .tag))
    #expect(permissions.test(.view, for: .document))
    #expect(permissions.test(.change, for: .document))

    #expect(!permissions.test(.delete, for: .shareLink))
    #expect(!permissions.test(.add, for: .workflow))

    #expect(settings.permissions.defaultOwner == .unset)
    #expect(settings.permissions.defaultViewUsers == [])
    #expect(settings.permissions.defaultViewGroups == [])
    #expect(settings.permissions.defaultEditUsers == [])
    #expect(settings.permissions.defaultEditGroups == [])

    // app_title not present in this older response: should decode to nil
    #expect(settings.appTitle == nil)
  }

  @Test
  func testDecode() throws {
    let data = try #require(testData("Data/UISettings/ui_settings_v2.13.5.json"))
    let response = try JSONDecoder().decode(ApiUISettings.self, from: data).domain

    #expect(response.user == User(id: 2, isSuperUser: true, username: "paperless"))
    let settings = response.settings
    #expect(settings.documentEditing.removeInboxTags)

    let permissions = response.permissions
    #expect(permissions.test(.change, for: .savedView))
    #expect(permissions.test(.delete, for: .user))

    let crudResources: [UserPermissions.Resource] = [.document, .tag]
    for resource in crudResources {
      #expect(permissions.test(.view, for: resource))
      #expect(permissions.test(.add, for: resource))
      #expect(permissions.test(.change, for: resource))
      #expect(permissions.test(.delete, for: resource))
    }

    #expect(settings.permissions.defaultOwner == .user(123))
    #expect(settings.permissions.defaultViewUsers == [])
    #expect(settings.permissions.defaultViewGroups == [1])
    #expect(settings.permissions.defaultEditUsers == [])
    #expect(settings.permissions.defaultEditGroups == [6])

    // app_title is present but null in v2.13.5: should decode to nil
    #expect(settings.appTitle == nil)

    // theme.color is "" for the web UI's default color
    #expect(settings.themeColor == nil)
  }

  @Test
  func testSavedViewsDecode() throws {
    let data = try #require(testData("Data/UISettings/ui_settings_v3.0.0_api_v10.json"))
    let response = try JSONDecoder().decode(ApiUISettings.self, from: data).domain

    let savedViews = response.settings.savedViews
    #expect(savedViews.dashboardViewsVisibleIds == [7])
    #expect(savedViews.sidebarViewsVisibleIds == [7])
  }

  @Test
  func testSavedViewsDecodePartial() throws {
    // v2.13.5 has saved_views with only warn_on_unsaved_change; visibility IDs default to []
    let data = try #require(testData("Data/UISettings/ui_settings_v2.13.5.json"))
    let response = try JSONDecoder().decode(ApiUISettings.self, from: data).domain

    let savedViews = response.settings.savedViews
    #expect(savedViews.dashboardViewsVisibleIds == [])
    #expect(savedViews.sidebarViewsVisibleIds == [])
  }

  @Test
  func testSavedViewsEncodeRoundTrip() throws {
    let savedViews = UISettingsSavedViews(
      dashboardViewsVisibleIds: [7, 10],
      sidebarViewsVisibleIds: [7]
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let encoded = try encoder.encode(ApiUISettingsSavedViews(from: savedViews))
    let decoded = try JSONDecoder().decode(ApiUISettingsSavedViews.self, from: encoded).domain

    #expect(decoded.dashboardViewsVisibleIds == savedViews.dashboardViewsVisibleIds)
    #expect(decoded.sidebarViewsVisibleIds == savedViews.sidebarViewsVisibleIds)
  }

  @Test("default_owner: absent is unset, null is none")
  func testDefaultOwnerTriState() throws {
    func decode(_ permissions: String) throws -> Owner {
      let json = "{\(permissions)}".data(using: .utf8)!
      return try JSONDecoder().decode(ApiUISettingsPermissions.self, from: json).domain
        .defaultOwner
    }

    #expect(try decode("") == .unset)
    #expect(try decode(#""default_owner": null"#) == .none)
    #expect(try decode(#""default_owner": 4"#) == .user(4))
  }

  @Test("default_owner encodes absent for unset, null for none")
  func testDefaultOwnerEncoding() throws {
    func encode(_ owner: Owner) throws -> [String: Any] {
      let wire = ApiUISettingsPermissions(from: UISettingsPermissions(defaultOwner: owner))
      let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(wire))
      return try #require(json as? [String: Any])
    }

    #expect(try !encode(.unset).keys.contains("default_owner"))
    #expect(try encode(.none)["default_owner"] is NSNull)
    #expect(try (encode(.user(4))["default_owner"] as? NSNumber)?.uintValue == 4)
  }

  @Test("Writing settings keeps the keys the app doesn't model")
  func testPostBodyKeepsUnmodeledKeys() throws {
    let current = try #require(testData("Data/UISettings/ui_settings_v3.0.0_api_v10.json"))
    var settings = try JSONDecoder().decode(ApiUISettings.self, from: current).domain.settings
    settings.savedViews.dashboardViewsVisibleIds = [7, 9]

    let body = try ApiUISettingsSettings(from: settings)
      .postBody(mergingInto: current, encoder: JSONEncoder())
    let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    let posted = try #require(json["settings"] as? [String: Any])

    let savedViews = try #require(posted["saved_views"] as? [String: Any])
    #expect(savedViews["dashboard_views_visible_ids"] as? [UInt] == [7, 9])
    #expect(savedViews["sidebar_views_visible_ids"] as? [UInt] == [7])
    #expect(savedViews["warn_on_unsaved_change"] as? Bool == true)

    let documentEditing = try #require(posted["document_editing"] as? [String: Any])
    #expect(documentEditing["overlay_thumbnail"] as? Bool == true)
    #expect(posted["notes_enabled"] as? Bool == true)
    #expect(posted["language"] as? String == "")
    #expect(posted["notifications"] is [String: Any])
  }

  @Test("Writing settings leaves an absent or null default_owner as stored")
  func testPostBodyPreservesDefaultOwnerState() throws {
    func posted(_ stored: String) throws -> [String: Any] {
      let current = """
        {"user": {"id": 1, "username": "u", "is_superuser": false, "groups": []},
         "settings": {"permissions": {\(stored)}}, "permissions": []}
        """.data(using: .utf8)!
      let settings = try JSONDecoder().decode(ApiUISettings.self, from: current).domain.settings
      let body = try ApiUISettingsSettings(from: settings)
        .postBody(mergingInto: current, encoder: JSONEncoder())
      let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
      let settingsJSON = try #require(json["settings"] as? [String: Any])
      return try #require(settingsJSON["permissions"] as? [String: Any])
    }

    #expect(try !posted("").keys.contains("default_owner"))
    #expect(try posted(#""default_owner": null"#)["default_owner"] is NSNull)
  }

  @Test("app_title decodes when present as a string")
  func testAppTitleDecodes() throws {
    let json = """
      {
        "user": {"id": 1, "username": "paperless", "is_staff": true, "is_superuser": true, "groups": []},
        "settings": {"app_title": "My Paperless"},
        "permissions": []
      }
      """.data(using: .utf8)!
    let response = try JSONDecoder().decode(ApiUISettings.self, from: json).domain
    #expect(response.settings.appTitle == "My Paperless")
  }

  @Test(
    "theme.color decodes as lowercase #rrggbb, and as nil when empty or invalid",
    arguments: [
      (#"{"color": "#A8E4B6"}"#, "#a8e4b6"),
      (#"{"color": "17541f"}"#, "#17541f"),
      (#"{"color": ""}"#, nil),
      (#"{"color": "#fff"}"#, nil),
      (#"{"color": "#zzzzzz"}"#, nil),
      (#"{}"#, nil),
    ] as [(String, String?)])
  func testThemeColorDecodes(theme: String, expected: String?) throws {
    let json = """
      {
        "user": {"id": 1, "username": "paperless", "is_staff": true, "is_superuser": true, "groups": []},
        "settings": {"theme": \(theme)},
        "permissions": []
      }
      """.data(using: .utf8)!
    let response = try JSONDecoder().decode(ApiUISettings.self, from: json).domain
    #expect(response.settings.themeColor == expected)
  }

  @Test("Writing settings leaves the stored theme as it is")
  func testPostBodyKeepsTheme() throws {
    let current = """
      {"user": {"id": 1, "username": "u", "is_superuser": false, "groups": []},
       "settings": {"theme": {"color": "#A8E4B6"}}, "permissions": []}
      """.data(using: .utf8)!
    let settings = try JSONDecoder().decode(ApiUISettings.self, from: current).domain.settings
    let body = try ApiUISettingsSettings(from: settings)
      .postBody(mergingInto: current, encoder: JSONEncoder())
    let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    let posted = try #require(json["settings"] as? [String: Any])
    let theme = try #require(posted["theme"] as? [String: Any])
    #expect(theme["color"] as? String == "#A8E4B6")
  }
}
