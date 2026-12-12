import Foundation

/// The window as `IDEInspectionController` sees it. `disableInspection` is beside the batch run in
/// `Inspections/IDEWorkspace+InspectCode.swift`, `performInjectLanguageCommand` in
/// `+InjectLanguage.swift` and `performRunCodeAction` in `+Run.swift`.
extension IDEWorkspace: IDEInspectionHost {
    func disableIntention(_ id: String) {
        preferences.javaDisabledIntentions.insert(id)
    }

    func openSettings(_ domain: IDEPreferencesDomain) {
        requestedSettingsDomain = domain
        showSettings()
    }
}
