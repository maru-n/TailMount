import Foundation
import Testing

@testable import CoreKit

private let home = URL(filePath: "/Users/me", directoryHint: .isDirectory)
private let installed = URL(filePath: "/Applications/TailMount.app")
private let translocated = URL(
    filePath:
        "/private/var/folders/x_/abc/T/AppTranslocation/1234/d/TailMount.app"
)

struct OtherCopyTests {
    @Test func describesCopiesByLocation() {
        let other = URL(filePath: "/Volumes/SSHadow/TailMount.app")

        #expect(
            interferenceDetail(other: other, own: installed, home: home)
                == "The copy at /Volumes/SSHadow/TailMount.app is syncing this folder "
                + "instead of this one at /Applications/TailMount.app."
        )
    }

    @Test func shortensTheHomeFolder() {
        let other = URL(filePath: "/Users/me/Downloads/TailMount.app")

        #expect(
            interferenceDetail(other: other, own: installed, home: home)
                == "The copy at ~/Downloads/TailMount.app is syncing this folder "
                + "instead of this one at /Applications/TailMount.app."
        )
    }

    @Test func leavesSimilarlyNamedFoldersAlone() {
        let other = URL(filePath: "/Users/mel/TailMount.app")

        #expect(
            interferenceDetail(other: other, own: installed, home: home)
                == "The copy at /Users/mel/TailMount.app is syncing this folder "
                + "instead of this one at /Applications/TailMount.app."
        )
    }

    @Test func describesTranslocatedOtherCopyWithoutItsPath() {
        #expect(
            interferenceDetail(other: translocated, own: installed, home: home)
                == "A copy opened from Downloads or a disk image is syncing this "
                + "folder instead of this one at /Applications/TailMount.app."
        )
    }

    @Test func describesTranslocatedOwnCopyWithoutItsPath() {
        let other = URL(filePath: "/Applications/TailMount.app")

        #expect(
            interferenceDetail(other: other, own: translocated, home: home)
                == "The copy at /Applications/TailMount.app is syncing this folder "
                + "instead of this one."
        )
    }

    @Test func findsTheAppContainingAnExtension() {
        let appex = URL(
            filePath:
                "/Users/me/Downloads/TailMount.app/Contents/PlugIns/Extension.appex/",
            directoryHint: .isDirectory
        )

        #expect(
            interferenceDetail(
                other: appex.containingApp,
                own: installed,
                home: home
            )
                == "The copy at ~/Downloads/TailMount.app is syncing this folder "
                + "instead of this one at /Applications/TailMount.app."
        )
    }

    @Test func fixDescribesTheOtherCopyAndHowToUnregisterIt() {
        let appex = URL(
            filePath:
                "/Users/me/Downloads/TailMount.app/Contents/PlugIns/Extension.appex/",
            directoryHint: .isDirectory
        )

        let fix = UnreachableFix(otherExtension: appex, home: home)

        #expect(fix.otherCopy == "The copy at ~/Downloads/TailMount.app")
        #expect(
            fix.otherApp == URL(filePath: "/Users/me/Downloads/TailMount.app")
        )
        #expect(
            fix.command
                == "pluginkit -r /Users/me/Downloads/TailMount.app/Contents/PlugIns/Extension.appex\n"
                + "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/"
                + "LaunchServices.framework/Support/lsregister -u /Users/me/Downloads/TailMount.app\n"
                + "killall fileproviderd"
        )
    }

    @Test func fixForTranslocatedCopyHidesItsLocation() {
        let fix = UnreachableFix(
            otherExtension: translocated.appending(
                path: "Contents/PlugIns/Extension.appex"
            ),
            home: home
        )

        #expect(fix.otherCopy == "A copy opened from Downloads or a disk image")
        #expect(fix.otherApp == nil)
        #expect(
            fix.command.contains(
                "-u \(translocated.path(percentEncoded: false))"
            )
        )
    }

    @Test func fixEscapesPathsInTheCommand() {
        let fix = UnreachableFix(
            otherExtension: URL(
                filePath:
                    "/Volumes/SSHadow Beta/TailMount.app/Contents/PlugIns/Extension.appex"
            ),
            home: home
        )

        #expect(
            fix.command.hasPrefix(
                "pluginkit -r /Volumes/SSHadow\\ Beta/TailMount.app/Contents/PlugIns/Extension.appex\n"
            )
        )
        #expect(
            fix.command.contains(" -u /Volumes/SSHadow\\ Beta/TailMount.app\n")
        )
    }

    @Test func fixWithoutAnotherCopyOnlyRestartsSync() {
        let fix = UnreachableFix(otherExtension: nil, home: home)

        #expect(fix.otherCopy == nil)
        #expect(fix.otherApp == nil)
        #expect(fix.command == "killall fileproviderd")
    }
}
