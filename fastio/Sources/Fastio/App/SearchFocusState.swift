import Combine

// MARK: - Search focus requests
//
// The shell owns Cmd+F, but focus lives inside DiscoverScreen's search field.
// A monotonically increasing generation lets a request survive the first tab
// switch (the screen may not exist yet when the shortcut fires).

@MainActor
final class SearchFocusState: ObservableObject {
    static let shared = SearchFocusState()

    @Published private(set) var generation = 0

    func request() {
        generation &+= 1
    }
}
