import CoreGraphics
import Foundation

/// What the Mac's login session is doing, as far as signing is concerned.
///
/// Xcode keeps a free Apple ID's credentials in the keychain, and on a locked
/// Mac those items cannot be read. `xcodebuild -allowProvisioningUpdates` does
/// not treat that as "try later": it logs "Invalid credentials in keychain …
/// missing Xcode-Username" and **removes the account from Xcode**. Every build
/// after that fails with "No Accounts" until someone signs in by hand. An
/// automatic refresh that fires while the lid is closed is exactly how
/// AirRefresh used to sign people out of Xcode about once a week.
enum MacSession {

    /// True while the screen is locked or the user is switched out.
    static var isLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return isLocked(session)
    }

    /// Split out so the rule is testable without a real session.
    static func isLocked(_ session: [String: Any]) -> Bool {
        if (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true { return true }
        if let onConsole = session[kCGSessionOnConsoleKey] as? NSNumber, !onConsole.boolValue { return true }
        return false
    }
}

/// The Apple IDs Xcode has signed in, read from its preferences.
enum XcodeAccounts {

    /// How many Apple IDs Xcode lists, or `nil` when the preference is missing
    /// or in a shape we do not recognise — in which case we do not guess.
    static func count() -> Int? {
        let value = CFPreferencesCopyAppValue("DVTDeveloperAccountManagerAppleIDLists" as CFString,
                                              "com.apple.dt.Xcode" as CFString)
        return count(in: value)
    }

    static func count(in value: Any?) -> Int? {
        guard let lists = value as? [String: Any] else { return nil }
        var total = 0
        for case let accounts as [Any] in lists.values { total += accounts.count }
        return total
    }
}
