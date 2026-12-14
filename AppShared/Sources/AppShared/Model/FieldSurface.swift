//
//  FieldSurface.swift
//  AppShared
//

/// A screen whose document fields the user picks: the detail view, and later
/// the document list (#336). The raw value is stored in the database.
public enum FieldSurface: String, Sendable {
  case detail
}
