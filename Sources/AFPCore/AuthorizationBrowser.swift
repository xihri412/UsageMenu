import AppKit

@MainActor public enum AuthorizationBrowser {
    public typealias Completion = (Bool) -> Void
    public typealias Launch = (URL, URL, NSWorkspace.OpenConfiguration, @escaping Completion) -> Void

    /// Do not log URLs or platform errors: they can contain authorization parameters.
    public static func open(
        _ url: URL,
        resolve: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) },
        launch: Launch = { url, application, configuration, completion in
            NSWorkspace.shared.open([url], withApplicationAt: application, configuration: configuration) { app, error in
                Task { @MainActor in completion(app != nil && error == nil) }
            }
        },
        completion: @escaping Completion
    ) {
        guard let application = resolve(url) else { completion(false); return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        launch(url, application, configuration, completion)
    }
}
