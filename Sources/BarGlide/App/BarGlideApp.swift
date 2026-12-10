import AppKit

/// Pure AppKit `@main` entrypoint for BarGlide (`LSUIElement` menu bar utility).
@MainActor
@main
enum BarGlideApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
