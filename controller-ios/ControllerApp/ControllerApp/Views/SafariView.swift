import SwiftUI
import SafariServices

/// An in-app browser sheet for the observatory and the admin panel (IOS-43).
struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

/// A page to show in the in-app browser sheet.
struct WebPage: Identifiable {
    let url: URL
    var id: URL { url }
}
