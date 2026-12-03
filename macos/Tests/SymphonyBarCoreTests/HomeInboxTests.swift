import XCTest
@testable import SymphonyBarCore

final class HomeInboxTests: XCTestCase {
    /// The window's minimum holds the sidebar, a readable page and the drawer, so the drawer never folds the sidebar
    /// at a width the window allows; it would under 1252 pt.
    func testTheDrawerFoldsTheSidebarOnlyWhenTheWindowCantHoldAllThree() {
        XCTAssertFalse(HomeInbox.drawerFoldsSidebar(windowWidth: DesignTokens.Layout.minWindowWidth, drawerShown: true))
        XCTAssertFalse(HomeInbox.drawerFoldsSidebar(windowWidth: DesignTokens.Layout.windowWidth, drawerShown: true))
        XCTAssertTrue(HomeInbox.drawerFoldsSidebar(windowWidth: 1200, drawerShown: true))
        XCTAssertFalse(HomeInbox.drawerFoldsSidebar(windowWidth: DesignTokens.Layout.windowWidth, drawerShown: false))
    }

    /// Home and a ticket's page present the drawer; a pull request's page opened from Home doesn't.
    func testOnlyHomeAndATicketPagePresentTheDrawer() {
        XCTAssertTrue(HomeInbox.presentsDrawer(onHome: true, onTicketPage: false))
        XCTAssertTrue(HomeInbox.presentsDrawer(onHome: false, onTicketPage: true))
        XCTAssertFalse(HomeInbox.presentsDrawer(onHome: false, onTicketPage: false))
    }
}
