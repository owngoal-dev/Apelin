@testable import ApelinProtocol
import XCTest

final class RunCodePresetRuleTests: XCTestCase {
    func testTable() {
        let allowed: [([String], [String])] = [
            (["ls", "-la"], []), (["ls", "-C"], []), (["cat", "Sources/main.m"], ["Sources/main.m"]), (["cat", "-"], []), (["cat", "/etc/passwd"], ["/etc/passwd"]),
            (["head", "-n", "5", "Sources/main.m"], ["5", "Sources/main.m"]), (["wc", "-l", "--", "Sources/main.m", "-x"], ["Sources/main.m", "-x"]),
            (["stat", "--format=%z", "a"], ["%z", "a"]), (["file", "-b", "Info.plist"], ["Info.plist"]),
            (["file", "-bi", "--mime-type", "-L", "-0", "Info.plist"], ["Info.plist"]), (["file", "--brief", "--mime", "--mime-encoding", "-N", "-k", "-h", "a"], ["a"]),
            (["plutil", "-p", "Info.plist"], ["Info.plist"]), (["git", "status"], []), (["git", "diff", "--stat"], []),
            (["git", "log", "--oneline", "-n", "5"], ["5"]), (["git", "diff", "--", "Sources"], ["Sources"]),
            (["git", "diff", "-U5", "-M50%", "-C30", "-B50/60", "-l100"], []), (["git", "log", "-n5", "-10", "-Gfoo", "-Sbar"], []), (["git", "log", "-p", "-5"], []),
            (["git", "status", "-sb"], []), (["git", "status", "-uno"], []), (["git", "status", "-unormal"], []), (["git", "status", "-uall"], []),
            (["git", "status", "-sbuno"], []), (["git", "status", "-zv"], []), (["git", "status", "-su"], []),
            (["git", "diff", "-pw"], []), (["git", "diff", "-sR"], []), (["git", "diff", "-pM"], []), (["git", "diff", "-C"], []), (["git", "diff", "-C", "Sources"], ["Sources"]),
            (["git", "log", "-pw"], []), (["git", "log", "-c"], []), (["git", "log", "-pcm"], []), (["git", "log", "-m", "-p"], []),
            (["git", "log", "--format=%h %s"], ["%h %s"]), (["git", "log", "--format=%x25G"], ["%x25G"]), (["git", "log", "--format=%+gs %-h"], ["%+gs %-h"]),
        ]
        for (argv, paths) in allowed {
            XCTAssertEqual(RunCodePresetRule.pathArguments(of: argv), paths, "\(argv)")
        }

        let refused: [[String]] = [
            ["file", "-f", "Info.plist"], ["file", "-bf", "Info.plist"], ["file", "-C", "-m", "magic"], ["file", "--comp", "-m", "magic"],
            ["file", "--files-from", "Info.plist"], ["file", "--files=Info.plist"], ["wc", "--files0-from=Info.plist"], ["wc", "--files0=Info.plist"],
            ["cat", "--files-from=Info.plist"], ["file", "-m/etc/passwd", "Info.plist"], ["file", "-m", "magic", "Info.plist"],
            ["file", "-bm/etc/passwd", "Info.plist"], ["file", "--magic-file=x:/etc/passwd", "Info.plist"], ["file", "-z", "a.gz"], ["file", "-Z", "a.gz"],
            ["file", "-bz", "a.gz"], ["file", "--uncompress", "a.gz"], ["file", "--uncompress-noreport", "a.gz"], ["file", "--mime=x", "a"],
            ["ls", "-L", "Sources"], ["ls", "-laL", "Sources"], ["ls", "-R"], ["ls", "-lR"], ["ls", "--recursive"], ["ls", "--rec"],
            ["ls", "--dereference"], ["ls", "--dereference-command-line-symlink-to-dir"], ["ls", "--deref"],
            ["plutil", "-p", "Info.plist", "-o", "copy.plist"], ["plutil", "-convert", "xml1", "Info.plist"], ["plutil", "Info.plist"],
            ["git", "commit", "-m", "x"], ["git"], ["git", "diff", "--output=/tmp/x"], ["git", "log", "--output", "log.txt"], ["git", "log", "--out=log.txt"],
            ["git", "diff", "-o", "diff.txt"], ["git", "diff", "-ofile"], ["git", "diff", "--ext-diff"], ["git", "log", "-p", "--textconv"],
            ["git", "status", "-c", "core.fsmonitor=x"], ["git", "diff", "--no-index", "/etc/hosts", "Info.plist"], ["git", "log", "--git-dir=/var"],
            ["git", "status", "--work-tree", "/"], ["git", "log", "--exec-path=/tmp"], ["git", "status", "--ignore-sub=none"],
            ["git", "diff", "--submodule=diff"], ["git", "log", "--recurse-submodules"], ["git", "diff", "-O/etc/passwd"], ["git", "diff", "-O", "order.txt"],
            ["git", "diff", "-Ux"], ["git", "diff", "-M/etc"], ["git", "diff", "-cfoo"], ["git", "diff", "-c"], ["git", "diff", "-C/"], ["git", "log", "-L1,5:/etc/passwd"],
            ["git", "status", "-ufoo"], ["git", "status", "-usb"], ["git", "status", "-sp"], ["git", "status", "-c"], ["git", "status", "-C"], ["git", "status", "-sC"],
            ["git", "diff", "-pc"], ["git", "diff", "-pO"], ["git", "diff", "-pOorder"], ["git", "diff", "-po"], ["git", "diff", "-Mp"],
            ["git", "diff", "-pC/etc"], ["git", "diff", "-pSfoo"], ["git", "log", "-pL1,5:/etc/passwd"], ["git", "log", "-pu"], ["git", "log", "-mO"],
            ["git", "log", "--show-signature"], ["git", "log", "--show-sig"], ["git", "log", "--format=%G?"], ["git", "log", "--pretty=format:%h %GS"],
            ["git", "log", "--format=%+G?"], ["git", "log", "--format=%-GS"], ["git", "log", "--format=% GK"], ["git", "log", "--pretty=tformat:%h%+GG"],
            ["rm", "-rf", "."], ["/bin/cat", "a"], ["cat", "a\0b"], [],
        ]
        for argv in refused {
            XCTAssertNil(RunCodePresetRule.pathArguments(of: argv), "\(argv)")
        }

        XCTAssertTrue(RunCodePresetRule.names("--files0", oneOf: ["--files0-from"]))
        XCTAssertTrue(RunCodePresetRule.names("--files0-from=x", oneOf: ["--files0-from"]))
        XCTAssertTrue(RunCodePresetRule.names("--outputs", oneOf: ["--output"]))
        XCTAssertFalse(RunCodePresetRule.names("--", oneOf: ["--output"]))
        XCTAssertFalse(RunCodePresetRule.names("-o", oneOf: ["--output"]))
        XCTAssertFalse(RunCodePresetRule.names("--stat", oneOf: ["--output"]))
    }
}
