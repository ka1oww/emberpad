#if os(macOS)
import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import EmberSyncKit

/// EP247: the Mac's Homework folder. What makes a file good or refused and why, the result file, what the iPad is sent,
/// older apps on either side, and that a sync settles. Every worksheet, name and lesson is made up, in temporary
/// folders; the real folder is never touched.
@Suite(.serialized)
struct HomeworkFolderTests {
    typealias Reason = HomeworkRefusal.Reason

    // MARK: - A good file

    @Test func aGoodFileIsOfferedForItsOneWorksheet() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        try mac.write(marks: [["question": "3(b)", "page": 0, "top": 451, "label": ["left": 90, "top": 451, "right": 104, "bottom": 463]],
                              ["question": "4", "page": 0, "top": 700.5, "bottom": 780,
                               "label": ["left": 70.25, "top": 700.5, "right": 76.5, "bottom": 713]],
                              ["question": "4", "page": 1, "top": 60, "bottom": 200]])
        let manifest = try mac.provider.manifest()
        let offered = try #require(manifest.homework)
        #expect(offered == [try HomeworkInstruction(
            id: mac.id, paperKey: PaperKey(rawValue: "Synthetic Subject/Toy Trains"), sha256: .digest(mac.trains),
            lessonStart: mac.start, lessonEnd: mac.start.addingTimeInterval(7200), clearInkBefore: mac.start.addingTimeInterval(-68_400),
            marks: [HomeworkMark(question: "3(b)", page: 0, top: 451, label: HomeworkLabel(left: 90, top: 451, right: 104, bottom: 463)),
                    HomeworkMark(question: "4", page: 0, top: 700.5, bottom: 780,
                                 label: HomeworkLabel(left: 70.25, top: 700.5, right: 76.5, bottom: 713)),
                    HomeworkMark(question: "4", page: 1, top: 60, bottom: 200)])])
        #expect(try mac.result() == [mac.id: "accepted"])
        // Another worksheet of the same chapter is in the list too, and is named by nothing.
        #expect(manifest.files.count == 4 && manifest.files == mac.manifest.files)
        #expect(try manifest.with(homework: nil) == mac.manifest)
    }

    @Test func theClassNameNeverLeavesTheMac() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        try mac.write(["class": "Made-up Class Zebra", "note": "Zebra", "made-later": ["Zebra": true]])
        try mac.write(id: mac.id(letter: "b"), ["class": "Made-up Class Zebra", "marks": [["question": "Zebra", "page": 0, "top": 1, "label": HomeworkMac.label]]])
        let manifest = try mac.provider.manifest()
        #expect(manifest.homework?.count == 1, "fields it does not know, and the class, do not matter")
        #expect(!String(decoding: try ManifestCodec.encode(manifest), as: UTF8.self).contains("Zebra"))
        #expect(!String(decoding: try Data(contentsOf: mac.url("result.json")), as: UTF8.self).contains("Zebra"))
        // An id has one fixed shape, so a name cannot travel in it either.
        for id in ["2027-01-04-1600-zebra", "2027-01-04-1600-A", "zebra", "2027-01-04-1600", "2027-01-04-1600-a\n", ""] {
            #expect(!HomeworkInstruction.isValidID(id), "\(id)")
        }
    }

    // MARK: - Refusals

    @Test func eachWrongFieldIsRefusedWithItsReason() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        let mark: [String: Any] = ["question": "1", "page": 0, "top": 100, "label": HomeworkMac.label]
        let next: [String: Any] = ["question": "1", "page": 1, "top": 60]
        func label(_ change: [String: Any]) -> [String: Any] { marks(["label": HomeworkMac.label.merging(change) { $1 }.filter { !($1 is NSNull) }]) }
        func marks(_ change: [String: Any]) -> [String: Any] { ["marks": [mark, mark.merging(["question": "2"]) { $1 }.merging(change) { $1 }]] }
        let cases: [(change: [String: Any], reason: Reason, detail: String?)] = [
            (["confirmed": false], .notConfirmed, nil), (["confirmed": NSNull()], .notConfirmed, nil),
            (["confirmed": "true"], .notConfirmed, nil), (["confirmed": 1], .notConfirmed, nil),
            (["format": 2, "marks": "something new"], .newerFormat, nil), (["format": 0], .badField, "format"),
            (["format": "1"], .badField, "format"), (["format": NSNull()], .badField, "format"),
            (["id": NSNull()], .badField, "id"), (["id": "2026-10-31-1600-b"], .badName, nil),
            (["made": NSNull()], .badField, "made"), (["lessonStart": "2027-01-04 16:00"], .badField, "lessonStart"),
            (["lessonStart": "2027-01-04T16:00:00"], .badField, "lessonStart"), (["lessonEnd": 5], .badField, "lessonEnd"),
            (["clearInkBefore": NSNull()], .badField, "clearInkBefore"),
            (["pdf": "abc"], .badField, "pdf"), (["paper": NSNull()], .badField, "paper"),
            (["marks": NSNull()], .badField, "marks"), (["marks": ["question": "1"]], .badField, "marks"), (["marks": []], .noMarks, nil),
            (marks(["question": "Q2"]), .badField, "marks[1]"), (marks(["question": "2(A)"]), .badField, "marks[1]"),
            (marks(["question": 2]), .badField, "marks[1]"), (marks(["page": -1]), .badField, "marks[1]"),
            (marks(["page": 0.5]), .badField, "marks[1]"), (marks(["top": -1]), .badField, "marks[1]"),
            (marks(["top": "100"]), .badField, "marks[1]"), (marks(["bottom": 100]), .badField, "marks[1]"),
            (marks(["label": NSNull()]), .noLabel, "marks[1]"), (["marks": [next]], .noLabel, "marks[0]"),
            (["marks": [mark, next.merging(["label": HomeworkMac.label]) { $1 }]], .labelOnLaterPage, "marks[1].label"),
            (marks(["label": [70, 100, 80, 112]]), .badLabel, "marks[1].label"), (marks(["label": "(b)"]), .badLabel, "marks[1].label"),
            (label(["left": NSNull()]), .badLabel, "marks[1].label"), (label(["bottom": NSNull()]), .badLabel, "marks[1].label"),
            (label(["left": -1]), .badLabel, "marks[1].label"), (label(["top": -1]), .badLabel, "marks[1].label"),
            (label(["right": 70]), .badLabel, "marks[1].label"), (label(["bottom": 100]), .badLabel, "marks[1].label"),
            (label(["right": 595.5]), .labelOutside, "marks[1].label"), (label(["bottom": 842.5]), .labelOutside, "marks[1].label"),
            (["marks": Array(repeating: mark, count: 201)], .tooManyMarks, nil),
            (["marks": [mark, mark]], .marksOutOfOrder, "marks[1]"),
            (["marks": [mark.merging(["page": 1]) { $1 }, next.merging(["page": 0]) { $1 }]], .marksOutOfOrder, "marks[1]"),
            (["marks": [mark, next.merging(["page": 2]) { $1 }]], .marksOutOfOrder, "marks[1]"),
            (["lessonEnd": mac.iso(0)], .badTimes, nil), (["lessonEnd": mac.iso(24 * 3600 + 1)], .badTimes, nil),
            (["clearInkBefore": mac.iso(1)], .badTimes, nil),
            (["pdf": ContentHash.digest(Data("not in the list".utf8)).rawValue], .pdfNotListed, nil),
            (["pdf": ContentHash.digest(mac.answers).rawValue], .teacherCopy, nil),
            (["paper": "Synthetic Subject/Toy Boats"], .paperUnclear, nil),
            (marks(["page": 2]), .pageOutside, "marks[1]"), (marks(["page": 99]), .pageOutside, "marks[1]"),
            (marks(["top": 842]), .placeOutside, "marks[1]"),
            (marks(["bottom": 842.5]), .placeOutside, "marks[1]"),
        ]
        for (change, reason, detail) in cases {
            try mac.write(change)
            #expect(try mac.provider.manifest() == mac.manifest, "\(change) is not offered, and the library is as it was")
            let answer = try #require(try mac.replies().first)
            #expect(answer.reason == reason && answer.detail == detail && !answer.accepted, "\(change): \(answer)")
        }
        // Exactly at each limit a file is good.
        try mac.write(["clearInkBefore": mac.iso(0), "lessonEnd": mac.iso(24 * 3600),
                       "marks": (1...200).map { ["question": "\($0)", "page": 1, "top": 841, "bottom": 842,
                                                "label": ["left": 0, "top": 0, "right": 595, "bottom": 842]] as [String: Any] }])
        #expect(try mac.provider.manifest().homework?.first?.marks.count == 200)
        // Every reason is spelled once, and the ones above plus the ones in the tests below are all there are.
        #expect(Set(Reason.allCases).subtracting(cases.map(\.reason))
                == [.unreadable, .tooBig, .tooManyFiles, .lessonEnded, .pdfUnreadable, .replaced, .sameWorksheetTwice])
    }

    @Test func aBrokenFileNeverStopsAGoodOneAndIsLeftAsItIs() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        let good = try mac.write()
        let whole = try Data(contentsOf: mac.url("\(mac.id).json"))
        for length in [0, 1, whole.count / 2, whole.count - 1] {
            let cut = mac.id(letter: "b") + ".json"
            try whole.prefix(length).write(to: mac.url(cut))
            #expect(try mac.provider.manifest().homework?.map(\.id) == [good])
            #expect(try mac.result()[mac.id(letter: "b")] == "unreadable")
            #expect(try Data(contentsOf: mac.url(cut)) == whole.prefix(length))
        }
        try (whole + Data(repeating: 32, count: 65_537 - whole.count)).write(to: mac.url(mac.id(letter: "c") + ".json"))
        try whole.write(to: mac.url("homework.json"))
        try FileManager.default.createDirectory(at: mac.url(mac.id(letter: "d") + ".json"), withIntermediateDirectories: true)
        let outside = mac.base.appendingPathComponent("outside.json")
        try whole.write(to: outside)
        try FileManager.default.createSymbolicLink(at: mac.url(mac.id(letter: "e") + ".json"), withDestinationURL: outside)
        #expect(mkfifo(mac.url(mac.id(letter: "f") + ".json").path, 0o600) == 0)
        // A file still being written has a hidden name, and is not looked at.
        try whole.prefix(9).write(to: mac.url(".new-1.json"))
        try whole.write(to: mac.url("\(mac.id(letter: "g")).tmp"))
        let before = try mac.listing()
        #expect(try mac.provider.manifest().homework?.map(\.id) == [good])
        #expect(try mac.result() == [good: "accepted", mac.id(letter: "b"): "unreadable", mac.id(letter: "c"): "too-big",
                                     "homework": "bad-name", mac.id(letter: "d"): "unreadable", mac.id(letter: "e"): "unreadable",
                                     mac.id(letter: "f"): "unreadable"])
        #expect(try mac.listing() == before, "nothing but the result changes")
    }

    @Test func aLessonThatEndsLeavesTheList() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        try mac.write()
        mac.clock.now = mac.start.addingTimeInterval(7199)
        #expect(try mac.provider.manifest().homework?.count == 1, "during the lesson it stays")
        mac.clock.now = mac.start.addingTimeInterval(7200)
        #expect(try mac.provider.manifest() == mac.manifest)
        #expect(try mac.result() == [mac.id: "lesson-ended"])
    }

    @Test func bytesTwoWorksheetsShareAreSettledOnlyByThePaperName() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        let trains = ContentHash.digest(mac.trains)
        let files = mac.manifest.files + [
            try publishedEntry("Synthetic Subject/Same Trains", .student).with(hash: trains),
            try publishedEntry("Synthetic Subject/Trains Answers", .teacher).with(hash: trains)]
        let provider = mac.provider(try Manifest(version: 2, generatedAt: fixtureDate, files: files))
        for (paper, expected) in [("Synthetic Subject/Toy Trains", "accepted"), ("Synthetic Subject/Same Trains", "accepted"),
                                  ("Synthetic Subject/Trains Answers", "teacher-copy"), ("Moved/Toy Trains", "paper-unclear"),
                                  ("Synthetic Subject/Toy Boats", "paper-unclear")] {
            try mac.write(["paper": paper])
            #expect(try provider.manifest().homework?.map(\.paperKey.rawValue) == (expected == "accepted" ? [paper] : nil))
            #expect(try mac.result() == [mac.id: expected], "\(paper)")
        }
        // Only one worksheet has the bytes: a name from before its folder was renamed does not matter.
        try mac.write(["paper": "Moved/Toy Trains"])
        #expect(try mac.provider.manifest().homework?.map(\.paperKey.rawValue) == ["Synthetic Subject/Toy Trains"])
    }

    @Test func aWorksheetWhosePDFCannotBeCheckedIsRefusedUntilItCan() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        try mac.write()
        for files in [[:], [ContentHash.digest(mac.trains): Data("%PDF other bytes".utf8)]] {
            let provider = HomeworkContentProvider(base: TestProvider(manifestValue: mac.manifest, files: files), homework: mac.folder)
            #expect(try provider.manifest() == mac.manifest)
            #expect(try mac.result() == [mac.id: "pdf-unreadable"])
        }
        let broken = Data("not a PDF".utf8)
        let entry = try publishedEntry("Synthetic Subject/Broken", .student, bytes: "not a PDF")
        try mac.write(["pdf": entry.sha256.rawValue])
        let provider = HomeworkContentProvider(base: TestProvider.serving([broken], manifest: try Manifest(version: 2, generatedAt: fixtureDate, files: [entry])),
                                               homework: mac.folder)
        #expect(try provider.manifest().homework == nil)
        #expect(try mac.result() == [mac.id: "pdf-unreadable"])
        try mac.write()
        #expect(try mac.provider.manifest().homework?.count == 1)
    }

    /// Places are on the page as it is shown, which is the size PDFKit gives the iPad's page.
    @Test func placesAreMeasuredOnThePageAsItIsShown() throws {
        let pdf = try HomeworkMac.pdf([
            (CGRect(x: 0, y: 0, width: 600, height: 800), nil, 0), (CGRect(x: 0, y: 0, width: 600, height: 800), nil, 90),
            (CGRect(x: 0, y: 0, width: 600, height: 800), CGRect(x: 100, y: 200, width: 300, height: 400), 0),
            (CGRect(x: 0, y: 0, width: 600, height: 800), CGRect(x: 100, y: 200, width: 300, height: 400), 270),
            (CGRect(x: 0, y: 0, width: 600, height: 800), CGRect(x: 0, y: 200, width: 300, height: 400), 180)])
        let shown = [CGSize(width: 600, height: 800), CGSize(width: 800, height: 600), CGSize(width: 300, height: 400),
                     CGSize(width: 400, height: 300), CGSize(width: 300, height: 400)]
        let document = try #require(PDFDocument(data: pdf))
        for (index, size) in shown.enumerated() {
            let page = try #require(document.page(at: index)), crop = page.bounds(for: .cropBox).size
            #expect((page.rotation % 180 == 0 ? crop : CGSize(width: crop.height, height: crop.width)) == size, "page \(index)")
        }
        let mac = try HomeworkMac(trains: pdf); defer { mac.remove() }
        for (page, size) in shown.enumerated() {
            func box(_ right: Double, _ bottom: Double) -> [String: Any] {
                ["label": ["left": size.width - 1, "top": size.height - 1, "right": right, "bottom": bottom]]
            }
            let inside = ["question": "1", "page": page, "top": size.height - 2, "bottom": size.height]
                .merging(box(size.width, size.height)) { $1 } as [String: Any]
            for (change, expected) in [([:], "accepted"), (box(size.width + 1, size.height), "label-outside"),
                                       (box(size.width, size.height + 1), "label-outside"),
                                       (["top": size.height, "bottom": NSNull()], "place-outside"), (["bottom": size.height + 1], "place-outside")]
                as [([String: Any], String)] {
                try mac.write(["marks": [inside.merging(change) { $1 }]])
                _ = try mac.provider.manifest()
                #expect(try mac.result() == [mac.id: expected], "page \(page), \(change)")
            }
        }
    }

    // MARK: - Several files

    @Test func twoClassesInOneDayAreBothOfferedInLessonOrder() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        let second = "2026-11-02-1800-a"
        // The second lesson begins the moment the first ends, on the same worksheet, with other questions.
        try mac.write(id: second, ["lessonStart": mac.iso(7200), "lessonEnd": mac.iso(14_400), "clearInkBefore": mac.iso(7200),
                                   "marks": [["question": "2", "page": 0, "top": 300, "label": HomeworkMac.label]]])
        try mac.write()
        try mac.write(id: mac.id(letter: "b"), ["pdf": ContentHash.digest(mac.boats).rawValue, "paper": "Synthetic Subject/Toy Boats"])
        #expect(try mac.provider.manifest().homework?.map(\.id) == [mac.id, mac.id(letter: "b"), second])
        #expect(Set(try mac.result().values) == ["accepted"])
        // After the first lesson only the second is left.
        mac.clock.now = mac.start.addingTimeInterval(7200)
        #expect(try mac.provider.manifest().homework?.map(\.id) == [second])
    }

    @Test func twoFilesForOneWorksheetAtOneTimeNeverBothCount() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        let other = mac.id(letter: "b")
        try mac.write()
        try mac.write(id: other, ["made": mac.iso(-3600), "lessonStart": mac.iso(1800)])
        #expect(try mac.provider.manifest().homework?.map(\.id) == [other])
        #expect(try mac.result() == [mac.id: "replaced", other: "accepted"])
        try mac.write(id: other, ["lessonStart": mac.iso(1800)])
        #expect(try mac.provider.manifest().homework == nil)
        #expect(try mac.result() == [mac.id: "same-worksheet-twice", other: "same-worksheet-twice"])
        // A refused file takes nothing from a good one.
        try mac.write(id: other, ["made": mac.iso(-3600), "confirmed": false])
        #expect(try mac.provider.manifest().homework?.map(\.id) == [mac.id])
    }

    @Test func filesLeftBehindNeverCrowdOutTheNextLesson() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        for number in 0..<100 {
            try mac.write(id: String(format: "2025-01-%02d-1600-%@", number % 25 + 1, String(UnicodeScalar(UInt8(97 + number / 25)))),
                          ["lessonStart": mac.iso(-90_000), "lessonEnd": mac.iso(-86_400), "clearInkBefore": mac.iso(-100_000)])
        }
        try mac.write()
        #expect(try mac.provider.manifest().homework?.map(\.id) == [mac.id])
        let reasons = try mac.replies().map { $0.reason?.rawValue ?? "accepted" }
        #expect(reasons.count == 101 && reasons.filter { $0 == "lesson-ended" }.count == 99 && reasons.first == "too-many-files")
    }

    // MARK: - The result file

    @Test func theResultIsWrittenOnlyWhenAnAnswerChanges() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        let result = mac.url("result.json")
        try mac.write()
        _ = try mac.provider.manifest()
        let first = try Data(contentsOf: result)
        let json = try #require(try JSONSerialization.jsonObject(with: first) as? [String: Any])
        #expect(json["format"] as? Int == 1 && json["written"] as? String == mac.iso(-86_400))
        let hash = ContentHash.digest(try Data(contentsOf: mac.url("\(mac.id).json"))).rawValue
        #expect(json["files"] as? [NSDictionary] == [["file": "\(mac.id).json", "accepted": true, "sha256": hash]])

        mac.clock.now += 60
        _ = try mac.provider.manifest()
        #expect(try Data(contentsOf: result) == first, "the same answers are not written again")
        try mac.write(["confirmed": false])
        _ = try mac.provider.manifest()
        #expect(try mac.result() == [mac.id: "not-confirmed"])
        #expect(try mac.replies().first?.sha256?.rawValue != hash)
        // Damaged or lost, it is made again; it is never taken for an instruction.
        for damage in [Data(), Data("{".utf8)] {
            try damage.write(to: result)
            _ = try mac.provider.manifest()
            #expect(try mac.result() == [mac.id: "not-confirmed"])
        }
        try FileManager.default.removeItem(at: mac.url("\(mac.id).json"))
        _ = try mac.provider.manifest()
        #expect(try mac.result().isEmpty, "a file taken away is no longer answered for")
        #expect(try mac.listing().isEmpty)
    }

    @Test func readingAMissingOrEmptyFolderCreatesNothing() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        #expect(try mac.provider.manifest() == mac.manifest)
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.root.path).isEmpty)
        try FileManager.default.removeItem(at: mac.root)
        #expect(try mac.provider.manifest() == mac.manifest)
        #expect(!FileManager.default.fileExists(atPath: mac.root.path))
    }

    @Test func filesAreAnsweredWithNoIPadNear() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        let library = TestProvider(manifestValue: mac.manifest, files: mac.files)
        try mac.write()
        try mac.write(id: mac.id(letter: "b"), ["confirmed": false])
        mac.folder.check(serving: library)
        #expect(try mac.result() == [mac.id: "accepted", mac.id(letter: "b"): "not-confirmed"])
        let result = try Data(contentsOf: mac.url("result.json"))
        _ = try mac.provider.manifest()
        #expect(try Data(contentsOf: mac.url("result.json")) == result, "an iPad that asks gets the same answers")
        // No library prepared yet: no answer, rather than a wrong one.
        try FileManager.default.removeItem(at: mac.url("result.json"))
        mac.folder.check(serving: OutboxContentProvider(outbox: LibraryOutbox(root: mac.base.appendingPathComponent("None"))))
        #expect(!FileManager.default.fileExists(atPath: mac.url("result.json").path))
        try FileManager.default.removeItem(at: mac.root)
        mac.folder.check(serving: library)
        #expect(!FileManager.default.fileExists(atPath: mac.root.path))
    }

    @Test func aResultThatCannotBeWrittenDoesNotMatter() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        try mac.write()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: mac.root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mac.root.path) }
        #expect(try mac.provider.manifest().homework?.count == 1)
        #expect(!FileManager.default.fileExists(atPath: mac.url("result.json").path))
    }

    // MARK: - The manifest

    @Test func theManifestTakesOnlyHomeworkForAStudentCopyItLists() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        func instruction(_ paper: String, _ bytes: Data, id: String = "2026-11-02-1600-a") throws -> HomeworkInstruction {
            try HomeworkInstruction(id: id, paperKey: PaperKey(rawValue: paper), sha256: .digest(bytes), lessonStart: mac.start,
                                    lessonEnd: mac.start.addingTimeInterval(60), clearInkBefore: mac.start,
                                    marks: [HomeworkMark(question: "1", page: 0, top: 0, label: HomeworkLabel(left: 0, top: 0, right: 1, bottom: 1))])
        }
        let good = try instruction("Synthetic Subject/Toy Trains", mac.trains)
        #expect(try mac.manifest.with(homework: [good]).with(imports: nil).homework == [good])
        for wrong in [[good, good], [try instruction("Synthetic Subject/Toy Boats", mac.trains)],
                      [try instruction("Synthetic Subject/Toy Trains", mac.answers)]] {
            #expect(throws: LibraryError.invalidManifest) { try mac.manifest.with(homework: wrong) }
        }
    }

    /// The iPad's receipt is the SHA-256 of the manifest as it encodes it again, so every number must come back as the
    /// same text, or it would sync again at every check.
    @Test func anyPlaceEncodesToTheSameBytesAgain() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        var random = SystemRandomNumberGenerator()
        let places = [0, 0.1, 0.30000000000000004, 1e-7, 451, 594.27999999999997] + (0..<194).map { _ in Double.random(in: 0..<595, using: &random) }
        try mac.write(["marks": places.enumerated().map { ["question": "\($0 + 1)", "page": 0, "top": $1, "label": ["left": $1, "top": $1, "right": 595, "bottom": $1 + 1]] as [String: Any] }])
        let sent = try ManifestCodec.encode(mac.provider.manifest())
        let received = try ManifestCodec.decode(sent)
        #expect(received.homework?.first?.marks.map(\.top) == places)
        #expect(received.homework?.first?.marks.map(\.label?.left) == places)
        #expect(try ManifestCodec.encode(received) == sent)
    }

    // MARK: - Syncs

    @Test func anOlderIPadIsServedExactlyTheBytesItAlwaysWas() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        let offer = try ImportOffer(name: "Sheet.pdf", folder: "数学", sha256: .digest(Data("sheet".utf8)), size: 5, modifiedAt: fixtureDate)
        let provider = mac.provider(try mac.manifest.with(imports: [offer]))
        let before = try (1...8).map { try HomeworkMac.served(provider, versions: 1...UInt16($0)).json }
        try mac.write()
        for version in 1...7 {
            #expect(try HomeworkMac.served(provider, versions: 1...UInt16(version)).json == before[version - 1], "version \(version)")
        }
        let new = try HomeworkMac.served(provider, versions: 1...8)
        #expect(new.json != before[7] && new.digest == .digest(new.json))
        #expect(try ManifestCodec.decode(new.json).homework?.count == 1)
        #expect(try ManifestCodec.decode(new.json).imports == [offer])
        // It is still told what became of the file: that does not depend on the iPad.
        #expect(try mac.result() == [mac.id: "accepted"])
    }

    @Test(.timeLimit(.minutes(1))) func anIPadSettlesAfterOneSyncForEachChange() async throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        let iPad = try HomeworkIPad(); defer { iPad.remove() }
        #expect(try await iPad.sync(mac).filesDownloaded == 4)
        #expect(try await iPad.isSettled(mac))
        let library = try await iPad.store.documents()

        func settlesInOneSync(_ expected: Int?, _ comment: Comment) async throws {
            #expect(try await !iPad.isSettled(mac), comment)
            let sync = try await iPad.sync(mac)
            #expect(sync.isComplete && sync.filesNeeded == 0, "only the list is fetched")
            #expect(try iPad.homework()?.count == expected, comment)
            #expect(try sync.homework == iPad.homework(), "the app is told the list it was sent")
            for _ in 0..<2 { #expect(try await iPad.isSettled(mac), comment) }
            #expect(try await iPad.store.documents() == library, "nothing on the iPad changes yet")
        }
        try mac.write()
        try await settlesInOneSync(1, "a new file")
        // Made again with nothing new in it, as every evening's run does: nothing to sync.
        try mac.write(["made": mac.iso(-50), "class": "Another"])
        #expect(try await iPad.isSettled(mac))
        try mac.write(["marks": [["question": "2", "page": 1, "top": 10.7, "label": HomeworkMac.label]]])
        try await settlesInOneSync(1, "other marks")
        try mac.write(id: mac.id(letter: "b"), ["confirmed": false])
        #expect(try await iPad.isSettled(mac), "a refused file")
        mac.clock.now = mac.start.addingTimeInterval(7200)
        try await settlesInOneSync(nil, "the lesson ended between two syncs")
    }

    @Test(.timeLimit(.minutes(1))) func aFileThatChangesDuringASyncComesWithTheNextOne() async throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        let iPad = try HomeworkIPad(); defer { iPad.remove() }
        try mac.write()
        try await iPad.sync(mac, whileConnected: {
            _ = try? mac.write(["marks": [["question": "2", "page": 0, "top": 9, "label": HomeworkMac.label]]])
        })
        #expect(try iPad.homework()?.first?.marks.map(\.question) == ["1"], "the list it was sent, whole")
        #expect(try await !iPad.isSettled(mac))
        try await iPad.sync(mac)
        #expect(try iPad.homework()?.first?.marks.map(\.question) == ["2"])
        #expect(try await iPad.isSettled(mac))
    }

    @Test(.timeLimit(.minutes(1))) func anOlderAppOnEitherSideSyncsAsBefore() async throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        try mac.write()
        for (server, client) in [(UInt16(8), UInt16(7)), (7, 8), (8, 1), (1, 8)] {
            let iPad = try HomeworkIPad(); defer { iPad.remove() }
            let sync = try await iPad.sync(mac, serverVersions: 1...server, clientVersions: 1...client)
            #expect(sync.isComplete && sync.filesDownloaded == 4 && sync.macVersion == min(server, client))
            #expect(try iPad.homework() == nil)
            if min(server, client) >= WireProtocol.digestVersion {
                #expect(try await iPad.isSettled(mac, serverVersions: 1...server, clientVersions: 1...client))
            }
        }
        // The iPad is updated: the list arrives with its next sync.
        let iPad = try HomeworkIPad(); defer { iPad.remove() }
        try await iPad.sync(mac, clientVersions: 1...7)
        #expect(try await !iPad.isSettled(mac))
        #expect(try await iPad.sync(mac).filesNeeded == 0)
        #expect(try iPad.homework()?.count == 1)
    }

    /// The Companion's own providers: a prepared Outbox, the Imports folder and the Homework folder.
    @Test func theCompanionsProvidersServeAllThreeTogether() throws {
        let mac = try HomeworkMac(); defer { mac.remove() }
        let outbox = LibraryOutbox(root: mac.base.appendingPathComponent("Outbox", isDirectory: true))
        let imports = ImportsFolder(root: mac.base.appendingPathComponent("Imports", isDirectory: true), settle: 0, now: { Date().addingTimeInterval(10) })
        try imports.prepare()
        let provider = HomeworkContentProvider(base: ImportsContentProvider(base: OutboxContentProvider(outbox: outbox), imports: imports),
                                               homework: mac.folder)
        try mac.write()
        #expect(throws: SyncServerError.outboxNotPrepared) { try provider.manifest() }
        #expect(!FileManager.default.fileExists(atPath: mac.url("result.json").path))
        try FileManager.default.createDirectory(at: outbox.filesFolder, withIntermediateDirectories: true)
        for data in [mac.trains, mac.boats, mac.answers] {
            try data.write(to: outbox.filesFolder.appendingPathComponent(LibraryDelivery.fileName(for: .digest(data))))
        }
        try ManifestCodec.encode(mac.manifest).write(to: outbox.manifestURL)
        try Data("%PDF dropped".utf8).write(to: imports.root.appendingPathComponent("Dropped.pdf"))
        let manifest = try provider.manifest()
        #expect(manifest.homework?.map(\.id) == [mac.id] && manifest.imports?.map(\.name) == ["Dropped.pdf"])
        #expect(try provider.file(for: .digest(mac.trains))?.size == UInt64(mac.trains.count))
        #expect(try provider.file(for: .digest(Data("%PDF dropped".utf8))) != nil)
        // The Outbox, and so the nightly copy, never carries the list.
        #expect(try outbox.previousManifest() == mac.manifest)
    }
}

// MARK: - Helpers

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private extension ManifestEntry {
    func with(hash: ContentHash) throws -> ManifestEntry {
        try ManifestEntry(source: source, sha256: hash, size: size, modifiedAt: modifiedAt, publication: publication)
    }
}

/// A Mac with a made-up library (Toy Trains, its Teacher copy, and Toy Boats and another worksheet of the same chapter)
/// and a Homework folder. Its clock stands a day before the lesson.
private struct HomeworkMac {
    let base = temporaryRoot()
    let root: URL
    let clock: Clock
    let folder: HomeworkFolder
    let trains: Data, boats: Data, answers: Data
    let manifest: Manifest
    let files: [ContentHash: Data]
    let start = Date(timeIntervalSince1970: 1_793_606_400)
    let id = "2026-11-02-1600-a"
    static var label: [String: Any] { ["left": 70, "top": 100, "right": 80, "bottom": 112] }

    init(trains: Data? = nil) throws {
        let a4 = CGRect(x: 0, y: 0, width: 595, height: 842)
        root = base.appendingPathComponent("Homework", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let clock = Clock(start.addingTimeInterval(-86_400))
        self.clock = clock
        folder = HomeworkFolder(root: root, now: { clock.now })
        self.trains = try trains ?? Self.pdf([(a4, nil, 0), (a4, nil, 0)])
        boats = try Self.pdf([(a4, nil, 0)])
        answers = try Self.pdf([(a4, nil, 0), (a4, nil, 0), (a4, nil, 0)])
        let planes = try Self.pdf([(a4, nil, 0), (a4, nil, 0), (a4, nil, 0), (a4, nil, 0)])
        var files: [ContentHash: Data] = [:]
        let entries = try [("Toy Trains", DocumentRole.student, self.trains), ("Toy Trains", .teacher, answers),
                           ("Toy Boats", .student, boats), ("Toy Planes", .student, planes)].map { name, role, data in
            files[.digest(data)] = data
            let entry = try publishedEntry("Synthetic Subject/\(name)", role)
            return try ManifestEntry(source: entry.source, sha256: .digest(data), size: Int64(data.count), modifiedAt: fixtureDate,
                                     publication: entry.publication)
        }
        self.files = files
        manifest = try Manifest(version: 2, generatedAt: fixtureDate, files: entries)
    }

    func remove() { try? FileManager.default.removeItem(at: base) }

    var provider: HomeworkContentProvider { provider(manifest) }
    func provider(_ manifest: Manifest) -> HomeworkContentProvider {
        HomeworkContentProvider(base: TestProvider(manifestValue: manifest, files: files), homework: folder)
    }

    func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    func id(letter: String) -> String { id.dropLast() + letter }

    /// Seconds from the lesson's start, as the other program writes a time: Singapore time, with its offset.
    func iso(_ seconds: TimeInterval) -> String {
        start.addingTimeInterval(seconds).formatted(.iso8601)
    }

    /// Writes a good file for Toy Trains with `change` made to it; a null takes a field out.
    @discardableResult
    func write(id: String? = nil, _ change: [String: Any] = [:], marks: [[String: Any]]? = nil) throws -> String {
        let id = id ?? self.id
        var file: [String: Any] = [
            "format": 1, "id": id, "made": iso(-68_400), "confirmed": true, "lessonStart": iso(0), "lessonEnd": iso(7200),
            "class": "Class A", "clearInkBefore": iso(-68_400), "pdf": ContentHash.digest(trains).rawValue,
            "paper": "Synthetic Subject/Toy Trains", "marks": marks ?? [["question": "1", "page": 0, "top": 100, "label": Self.label]]]
        for (key, value) in change { file[key] = value is NSNull ? nil : value }
        file["marks"] = (file["marks"] as? [[String: Any]])?.map { $0.filter { !($0.value is NSNull) } } ?? file["marks"]
        try JSONSerialization.data(withJSONObject: file).write(to: url("\(id).json"), options: .atomic)
        return id
    }

    func replies() throws -> [HomeworkResult.File] {
        try ManifestCodec.decoder().decode(HomeworkResult.self, from: Data(contentsOf: url("result.json"))).files
    }

    /// Each file without `.json`, and `accepted` or its reason.
    func result() throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try replies().map { ($0.file.replacingOccurrences(of: ".json", with: ""), $0.reason?.rawValue ?? "accepted") })
    }

    /// Everything in the folder except the result, with its size and dates.
    func listing() throws -> [String: [String]] {
        var listing: [String: [String]] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) where name != "result.json" {
            let attributes = try FileManager.default.attributesOfItem(atPath: url(name).path)
            listing[name] = [FileAttributeKey.size, .modificationDate, .type, .systemFileNumber].map { "\(attributes[$0] ?? "")" }
        }
        return listing
    }

    /// A PDF with these pages: media box, crop box if any, and the page's own rotation.
    static func pdf(_ pages: [(media: CGRect, crop: CGRect?, rotation: Int)]) throws -> Data {
        let document = PDFDocument()
        for (index, spec) in pages.enumerated() {
            let page = PDFPage()
            page.setBounds(spec.media, for: .mediaBox)
            if let crop = spec.crop { page.setBounds(crop, for: .cropBox) }
            page.rotation = spec.rotation
            document.insert(page, at: index)
        }
        return try #require(document.dataRepresentation())
    }

    /// The manifest and digest a real server session answers an iPad speaking `versions` with.
    static func served(_ provider: any WireContentProvider, versions: ClosedRange<UInt16>) throws -> (json: Data, digest: ContentHash?) {
        var pair = SessionPair(serving: provider, clientVersions: versions)
        let (_, request) = try pair.client.requestManifest(now: wireT0)
        guard case .manifest(_, let json)? = pair.toServer(request).outbound.first else { throw WireTestFailure() }
        guard versions.upperBound >= WireProtocol.digestVersion else { return (json, nil) }
        let (_, ask) = try pair.client.requestDigest(now: wireT0)
        guard case .digest(_, let digest)? = pair.toServer(ask).outbound.first else { throw WireTestFailure() }
        return (json, digest)
    }
}

/// An iPad library that syncs with a `HomeworkMac` the way `SyncClient` does.
private struct HomeworkIPad {
    let base = temporaryRoot()
    let store: LibraryStore
    let folder: LibrarySyncFolder

    init() throws {
        store = try LibraryStore(root: base.appendingPathComponent("Library", isDirectory: true))
        folder = LibrarySyncFolder(root: base.appendingPathComponent("Sync", isDirectory: true))
    }

    func remove() { try? FileManager.default.removeItem(at: base) }

    @discardableResult
    func sync(_ mac: HomeworkMac, serverVersions: ClosedRange<UInt16> = WireProtocol.supportedVersions,
              clientVersions: ClosedRange<UInt16> = WireProtocol.supportedVersions,
              whileConnected change: @escaping @Sendable () -> Void = {}) async throws -> LibrarySyncDownload {
        let (client, server) = InMemoryWireTransport.pair(capacity: 65_536, maxReadBytes: 16_384)
        let provider = mac.provider
        let serving = Task { await serveImportsLoopback(server, provider: provider, putReceiver: nil, versions: serverVersions) }
        let store = self.store, folder = self.folder
        let result = try await LibrarySyncDownloader(folder: folder, versions: clientVersions).download(
            over: client, local: { try await store.documents() }, now: fixtureDate,
            whileConnected: { _ in
                change()
                _ = try? await LibraryDeliveryApplier.applyNewest(inbox: nil, sync: folder, to: store, now: fixtureDate, pageCount: { _ in 1 })
                return nil
            })
        _ = await serving.value
        return result
    }

    /// The homework list the iPad now holds, as it was filed.
    func homework() throws -> [HomeworkInstruction]? { try folder.delivery()?.manifest.homework }

    /// The iPad's minute check: the digest the Mac answers equals the delivery the library last filed.
    func isSettled(_ mac: HomeworkMac, serverVersions: ClosedRange<UInt16> = WireProtocol.supportedVersions,
                   clientVersions: ClosedRange<UInt16> = WireProtocol.supportedVersions) async throws -> Bool {
        let filed = try #require(try await store.appliedDelivery()).manifestSHA256
        let version = min(serverVersions.upperBound, clientVersions.upperBound)
        return try HomeworkMac.served(mac.provider, versions: 1...version).digest == filed
    }
}
#endif
