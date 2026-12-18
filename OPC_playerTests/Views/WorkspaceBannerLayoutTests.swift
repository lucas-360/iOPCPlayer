//
//  WorkspaceBannerLayoutTests.swift
//  OPC_playerTests
//
//  The workspace banners sit in the main window's detail column: at the
//  minimum window size with the node tree that column is about 450 pt wide
//  and 560 pt high, so a card must fit its width, show its German texts
//  whole, and the stack must leave most of the content visible.
//

import XCTest
import SwiftUI
import AppKit
@testable import OPC_player

@MainActor
final class WorkspaceBannerLayoutTests: XCTestCase {

    /// Detail column at 980 pt with sidebar (250) and node tree (280).
    private let narrowColumn: CGFloat = 450
    /// Detail column of a tab without the node tree (980 minus the sidebar).
    private let wideColumn: CGFloat = 730
    /// Detail column at 980x640: window minus toolbar (52) and status bar (28).
    private let detailHeight: CGFloat = 640 - 52 - 28

    // MARK: - German texts from the catalog

    private let germanLocale = Locale(identifier: "de_DE")

    private func germanBundle() throws -> Bundle {
        let path = try XCTUnwrap(Bundle.main.path(forResource: "de", ofType: "lproj"),
                                 "de.lproj is missing in the app bundle")
        return try XCTUnwrap(Bundle(path: path))
    }

    /// One text as the German app shows it.
    private func german(_ key: String.LocalizationValue) throws -> String {
        String(localized: key, table: "Localizable", bundle: try germanBundle(), locale: germanLocale)
    }

    /// One banner as the German app shows it: the texts the card prints and
    /// the titles of its two buttons.
    private struct GermanBanner {
        let name: String
        let icon: String
        let title: String
        let detail: String
        let secondary: String
        let primary: String
    }

    /// The three kinds of banners with the texts that make them widest: the
    /// offer of a long server name, the last session, and the dialog queue
    /// (the longest title).
    private func germanBanners() throws -> [GermanBanner] {
        let savedAt = Date(timeIntervalSince1970: 1_792_860_120) // 24 Oct 2026, evening
        let date = savedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(germanLocale))
        let server = "Simulationsserver Halle 3"
        let itemCount = 128
        let serverCount = 3
        return [
            GermanBanner(name: "offer", icon: "square.stack.3d.up",
                         title: try german("Restore last workspace (\(itemCount) items)?"),
                         detail: try german("\(server), saved \(date)"),
                         secondary: try german("Not Now"), primary: try german("Restore")),
            GermanBanner(name: "last session", icon: "clock.arrow.circlepath",
                         title: try german("Restore the last session?"),
                         detail: try german("\(serverCount) servers, \(itemCount) items"),
                         secondary: try german("Dismiss"), primary: try german("Connect")),
            GermanBanner(name: "dialog queue", icon: "network",
                         title: try german("\(serverCount) servers of the workspace wait for the connection dialog"),
                         detail: try german("Their items are restored after each connect."),
                         secondary: try german("Skip All"), primary: try german("Next Server")),
        ]
    }

    private func card(_ banner: GermanBanner,
                      textLineLimit: Int? = WorkspaceBannerMetrics.textLineLimit) -> some View {
        WorkspaceBannerCard(icon: banner.icon, title: banner.title, detail: banner.detail,
                            textLineLimit: textLineLimit) {
            Button(banner.secondary) {}
            Button(banner.primary) {}
                .buttonStyle(.borderedProminent)
        }
    }

    // MARK: - Measuring

    /// Width available to one card in a detail column of `column` pt: the
    /// stack's horizontal margin and the cards' shadow margin on both sides.
    private func cardWidth(inColumn column: CGFloat) -> CGFloat {
        min(column - 2 * DesignTokens.Spacing.sm, WorkspaceBannerMetrics.maxStackWidth) - 2 * DesignTokens.Spacing.sm
    }

    private func size(of view: some View, width: CGFloat) -> CGSize {
        let host = NSHostingController(rootView: view)
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        let own = (view as? NSScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap(scrollViews(in:))
    }

    /// The stack laid out at the bottom of a narrow detail column.
    private func hostedStack(_ stack: some View) -> NSView {
        let host = NSHostingView(rootView: stack)
        host.frame = CGRect(x: 0, y: 0, width: narrowColumn, height: detailHeight)
        host.layoutSubtreeIfNeeded()
        return host
    }

    // MARK: - Tests

    func test_catalog_givesTheGermanTexts() throws {
        // Guards the lookups below: with an English or missing text the
        // layout checks would measure the wrong strings.
        let banners = try germanBanners()
        XCTAssertEqual(banners[0].title, "Letzten Arbeitsbereich wiederherstellen (128 Elemente)?")
        XCTAssertTrue(banners[0].detail.hasPrefix("Simulationsserver Halle 3, gesichert "), banners[0].detail)
        XCTAssertEqual(banners[1].title, "Letzte Sitzung wiederherstellen?")
        XCTAssertEqual(banners[1].detail, "3 Server, 128 Elemente")
        XCTAssertEqual(banners[2].title, "3 Server des Arbeitsbereichs warten auf den Verbindungsdialog")
        XCTAssertEqual(banners[0].secondary, "Nicht jetzt")
        XCTAssertEqual(banners[0].primary, "Wiederherstellen")
    }

    func test_narrowColumn_buttonsMoveBelowTheText() throws {
        // Short texts never wrap, so the card only grows when its buttons
        // get a row of their own.
        let offer = try germanBanners()[0]
        let short = GermanBanner(name: "short", icon: offer.icon, title: "Titel", detail: "Detail",
                                 secondary: offer.secondary, primary: offer.primary)
        let narrow = size(of: card(short), width: cardWidth(inColumn: narrowColumn))
        let wide = size(of: card(short), width: cardWidth(inColumn: wideColumn))
        XCTAssertGreaterThan(narrow.height, wide.height + DesignTokens.Spacing.sm,
                             "A narrow column puts the German buttons on their own row")
    }

    func test_germanCards_fitTheirWidth() throws {
        for banner in try germanBanners() {
            for column in [narrowColumn, wideColumn] {
                let width = cardWidth(inColumn: column)
                let fitted = size(of: card(banner), width: width)
                XCTAssertLessThanOrEqual(fitted.width, width + 0.5,
                                         "The \(banner.name) card sticks out of a \(column) pt column")
            }
        }
    }

    func test_germanCards_showTheirTextsWhole() throws {
        // A card whose texts were cut at the line limit is lower than the
        // same card without a limit.
        for banner in try germanBanners() {
            for column in [narrowColumn, wideColumn] {
                let width = cardWidth(inColumn: column)
                let limited = size(of: card(banner), width: width)
                let unlimited = size(of: card(banner, textLineLimit: nil), width: width)
                XCTAssertEqual(limited.height, unlimited.height, accuracy: 0.5,
                               "The \(banner.name) card cuts its text in a \(column) pt column")
            }
        }
    }

    func test_oneCard_showsWithoutScrolling() throws {
        let banner = try germanBanners()[2]
        let stack = WorkspaceBannerColumn { self.card(banner) }
        XCTAssertTrue(scrollViews(in: hostedStack(stack)).isEmpty, "A single card does not scroll")

        let cardHeight = size(of: card(banner), width: cardWidth(inColumn: narrowColumn)).height
        let stackHeight = size(of: stack, width: narrowColumn).height
        XCTAssertEqual(stackHeight, cardHeight + 2 * DesignTokens.Spacing.sm, accuracy: 0.5,
                       "A single card shows whole, with its shadow margin")
    }

    func test_threeCards_scrollWithinTheStackLimit() throws {
        let banners = try germanBanners()
        let stack = WorkspaceBannerColumn {
            ForEach(banners, id: \.name) { self.card($0) }
        }
        let stackHeight = size(of: stack, width: narrowColumn).height
        XCTAssertLessThanOrEqual(stackHeight, WorkspaceBannerMetrics.maxStackHeight + 0.5,
                                 "Three cards stay within the stack limit")

        // The stack's scroll view is the one the ScrollView fallback adds.
        let found = scrollViews(in: hostedStack(stack))
        XCTAssertFalse(found.isEmpty, "Three cards scroll instead of being cut off")
        for scrollView in found {
            XCTAssertLessThanOrEqual(scrollView.frame.height, WorkspaceBannerMetrics.maxStackHeight + 0.5)
        }
    }

    func test_stackLimit_leavesTheContentVisible() throws {
        // Size budget of the stack in the narrow detail column.
        XCTAssertLessThanOrEqual(WorkspaceBannerMetrics.maxStackHeight, detailHeight / 3,
                                 "The stack covers at most a third of the detail column")
        // The tallest German card still shows whole without scrolling.
        let width = cardWidth(inColumn: narrowColumn)
        let tallest = try germanBanners().map { size(of: card($0), width: width).height }.max() ?? 0
        XCTAssertGreaterThanOrEqual(WorkspaceBannerMetrics.maxStackHeight, tallest + 2 * DesignTokens.Spacing.sm,
                                    "One whole card stays visible without scrolling")
    }
}
