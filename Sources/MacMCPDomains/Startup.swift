import Foundation

/// Process startup initialization (called by main.swift when starting NSApplication).
public enum Startup {
  public static func run() {
    NotifyTools.installDelegate()
  }
}
