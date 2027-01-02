import SwiftUI

/// The page's paper, the same as on iPad.
struct MacTemplateBackground: View {
    let template: PageTemplate
    let theme: Theme
    var isThumbnail = false

    var body: some View {
        theme.pageBackground.overlay(TemplatePatternView(template: template, isThumbnail: isThumbnail))
    }
}
