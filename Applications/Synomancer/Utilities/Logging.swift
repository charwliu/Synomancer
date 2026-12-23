//
//  Logging.swift
//  Synomancer
//
//  Created by Liu Wei on 9/21/24.
//
import Foundation
import OSLog

enum AppLog {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.synomancer.notebook"

    static let application = Logger(subsystem: subsystem, category: "application")
    static let data = Logger(subsystem: subsystem, category: "data")
    static let view = Logger(subsystem: subsystem, category: "view")
}
