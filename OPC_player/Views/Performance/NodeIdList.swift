//
//  NodeIdList.swift
//  OPC_player
//
//  Node lists typed into the performance and stress test windows
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

/// One NodeId per line, or several on a line separated by commas. A comma
/// only separates when the text after it starts a new NodeId, so string
/// identifiers containing commas (`ns=2;s=Line 1, Motor`,
/// `ns=3;s="DB1"."Matrix"[0,1]`) stay whole without any quoting.
nonisolated enum NodeIdList {
    static func parse(_ text: String) -> [String] {
        var result: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            var merged: [String] = []
            for fragment in line.split(separator: ",", omittingEmptySubsequences: false) {
                // Empty parts (",," or a trailing comma) never belong to an id.
                if fragment.allSatisfy(\.isWhitespace) { continue }
                if let last = merged.last, !startsNodeId(fragment) {
                    merged[merged.count - 1] = last + "," + fragment
                } else {
                    merged.append(String(fragment))
                }
            }
            result += merged.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        return result
    }

    /// One id per line: round-trips through `parse` whatever the ids contain.
    static func format(_ ids: [String]) -> String {
        ids.joined(separator: "\n")
    }

    /// `ids` plus those of `additions` not in it yet (same NodeId, any spelling).
    static func appending(_ additions: [String], to ids: [String]) -> [String] {
        var seen = Set(ids.map(canonical))
        var result = ids
        for id in additions where seen.insert(canonical(id)).inserted {
            result.append(id)
        }
        return result
    }

    private static func canonical(_ id: String) -> String {
        OPCUANodeId.parse(id)?.toString() ?? id
    }

    /// `ns=…;`, `nsu=…;` or one of the identifier prefixes `i= s= g= b=`.
    private static func startsNodeId(_ fragment: Substring) -> Bool {
        let text = fragment.drop(while: \.isWhitespace)
        if text.hasPrefix("ns=") || text.hasPrefix("nsu=") { return true }
        return ["i=", "s=", "g=", "b="].contains { text.hasPrefix($0) }
    }
}
