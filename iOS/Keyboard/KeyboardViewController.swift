import SwiftUI
import UIKit

final class KeyboardViewController: UIInputViewController {
    private let dictation = KeyboardDictation()

    override func viewDidLoad() {
        super.viewDidLoad()
        dictation.hasFullAccess = { [unowned self] in hasFullAccess }
        dictation.insert = { [unowned self] text in
            let spaced = Self.spaced(text, after: textDocumentProxy.documentContextBeforeInput)
            textDocumentProxy.insertText(spaced)
            return spaced
        }
        dictation.textBeforeCursor = { [unowned self] in textDocumentProxy.documentContextBeforeInput }
        dictation.fieldID = { [unowned self] in textDocumentProxy.documentIdentifier }
        dictation.removeBeforeCursor = { [unowned self] text in
            guard textDocumentProxy.documentContextBeforeInput?.hasSuffix(text) == true else { return false }
            for _ in text { textDocumentProxy.deleteBackward() }
            return true
        }

        let keys = KeyboardKeys(
            showsGlobe: needsInputModeSwitchKey,
            nextKeyboard: { [unowned self] in advanceToNextInputMode() },
            insert: { [unowned self] in textDocumentProxy.insertText($0) },
            deleteBackward: { [unowned self] in textDocumentProxy.deleteBackward() }
        )
        let hosting = UIHostingController(rootView: KeyboardView(dictation: dictation, keys: keys))
        hosting.view.backgroundColor = .clear
        hosting.sizingOptions = []
        addChild(hosting)
        view.addSubview(dictation.microphone.webView)
        view.addSubview(hosting.view)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        let height = view.heightAnchor.constraint(equalToConstant: KeyboardView.height)
        height.priority = UILayoutPriority(999)
        height.isActive = true
        hosting.didMove(toParent: self)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        dictation.appear()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        dictation.disappear()
    }

    /// Dictation continues the text: a space after a word, none at the start
    /// of a field or line or after one already typed.
    static func spaced(_ text: String, after before: String?) -> String {
        guard let last = before?.last, !last.isWhitespace else { return text }
        return " " + text
    }
}
