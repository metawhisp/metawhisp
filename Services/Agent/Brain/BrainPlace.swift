import Foundation

/// Where an errand's brain works (ITER-084, owner 2026-11-19: the agent acts anywhere on the Mac the user says): the
/// errand's own browser tab, or the window the user is looking at — any app. One planner for both;
/// the place says what it reads and which actions it may ask for.
enum BrainPlace: Equatable, Sendable {
    case web
    /// The window of `app` the user is looking at.
    case window(app: String)
    /// The user's Mac, with screen actions and finalizing actions left to the user.
    case computer(app: String)

    var startingApp: String? {
        switch self {
        case .web: nil
        case .window(let app), .computer(let app): app
        }
    }

    /// The actions the brain may ask for here, by the names the tool offers them. A window has no address, no tab
    /// and no page script: it is read, written in and pressed.
    var actions: Set<String> {
        switch self {
        case .web: BrainAction.names
        case .window: Set(["click", "input", "select_dropdown", "scroll", "send_keys", "wait", "search_page", "extract",
                           "recall", "done"]).union(BrainAction.screenNames)
        case .computer: Set(["click", "input", "scroll", "press_key", "inspect_window", "play_video", "play_visible_video", "clarify_playback", "wait", "search_page", "extract", "recall",
                             "done"]).union(BrainAction.screenNames)
        }
    }
}

extension BrainAction {
    /// The action's name, as the tool offers it; nil for an item that names none.
    var name: String? {
        switch self {
        case .navigate: "navigate"
        case .search: "search"
        case .click: "click"
        case .input: "input"
        case .selectDropdown: "select_dropdown"
        case .scroll: "scroll"
        case .sendKeys: "send_keys"
        case .goBack: "go_back"
        case .switchTab: "switch"
        case .closeTab: "close"
        case .wait: "wait"
        case .findText: "find_text"
        case .searchPage: "search_page"
        case .findElements: "find_elements"
        case .extract: "extract"
        case .recall: "recall"
        case .done: "done"
        case .openApp: "open_app"
        case .inspectWindow: "inspect_window"
        case .playVideo: "play_video"
        case .playVisibleVideo: "play_visible_video"
        case .clarifyPlayback: "clarify_playback"
        case .focusWindow: "focus_window"
        case .menu: "menu"
        case .pressKey: "press_key"
        case .notUnderstood: nil
        }
    }
}
