//
//  URLUtilities.swift
//  OPC_player
//
//  Shared URL utility functions
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

enum URLUtilities {
    static func extractHostname(from url: String) -> String {
        if let parsed = URL(string: url) {
            return parsed.host ?? parsed.absoluteString
        }
        return url
    }
}
