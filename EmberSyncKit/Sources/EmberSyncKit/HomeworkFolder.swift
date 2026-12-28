#if os(macOS)
import CoreGraphics
import Darwin
import Foundation

/// EP247: `~/Library/Application Support/EmberPad/Homework`, where another program on this Mac writes, the night before
/// a class, one small JSON file per lesson and worksheet: `<id>.json` (`HomeworkFile`). Each time the paired iPad asks
/// for the library, and every minute without it, the files are checked against the library being served. The good ones go into the manifest
/// (`Manifest.homework`) and every answer into `result.json` beside them, for the program that wrote them.
///
/// A file is refused on its own: it never holds up another file or the library sync, and is never changed or deleted.
/// The only thing written here is `result.json`, whole, and only when an answer changed. A missing folder stays
/// missing, and one that never held a file for a lesson stays as it is. Hidden files, and files not named `*.json`,
/// are not looked at, so a file being written under such a name and then renamed is only ever seen whole.
public final class HomeworkFolder: @unchecked Sendable {
    public static let resultName = "result.json"
    /// The files looked at in one check, latest lesson first, so finished lessons left behind cannot crowd out new ones.
    static let maximumFiles = 100
    static let maximumFileBytes = 65_536

    /// `~/Library/Application Support/EmberPad/Homework`.
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/EmberPad/Homework", isDirectory: true)
    }

    public let root: URL
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    /// The shown size of each page of the worksheets named at the last check. A SHA-256 fixes its PDF's pages.
    private var pageSizes: [ContentHash: [CGSize]] = [:]

    public init(root: URL = HomeworkFolder.defaultURL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.root = root
        self.now = now
    }

    /// Checks the files as if the iPad had asked `base` for its library, so `result.json` answers the evening before,
    /// with no iPad near. Nothing is read while the folder is missing.
    public func check(serving base: any WireContentProvider) {
        guard (try? LibraryStore.requireDirectory(root)) != nil else { return }
        _ = try? HomeworkContentProvider(base: base, homework: self).manifest()
    }

    /// The instructions to offer with `manifest`, in lesson order, once `result.json` says what became of every file.
    /// `pdf` gives the bytes of a listed worksheet.
    func instructions(for manifest: Manifest, pdf: (ContentHash) -> Data?) -> [HomeworkInstruction] {
        lock.withLock {
            guard (try? LibraryStore.requireDirectory(root)) != nil,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
            let checked = check(names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") && $0 != Self.resultName },
                                against: manifest, pdf: pdf)
            record(HomeworkResult(written: now(), files: checked.map(\.answer)))
            return checked.compactMap(\.instruction).sorted { ($0.lessonStart, $0.id) < ($1.lessonStart, $1.id) }
        }
    }

    // MARK: Checking

    private struct Checked {
        let name: String
        var hash: ContentHash?
        var made = Date.distantPast
        var instruction: HomeworkInstruction?
        var refusal: HomeworkRefusal?

        var answer: HomeworkResult.File {
            HomeworkResult.File(file: name, sha256: hash, accepted: instruction != nil, reason: refusal?.reason, detail: refusal?.detail)
        }
    }

    private func check(_ names: [String], against manifest: Manifest, pdf: (ContentHash) -> Data?) -> [Checked] {
        let time = now()
        let worksheets = Dictionary(grouping: manifest.files, by: \.sha256)
        let papers = Set(manifest.files.compactMap { $0.paperKey?.rawValue })
        var looked = 0
        var used = Set<ContentHash>()
        var checked = names.sorted(by: >).map { name in
            var one = Checked(name: name)
            do {
                let id = String(name.dropLast(".json".count))
                guard HomeworkInstruction.isValidID(id) else { throw HomeworkRefusal(.badName) }
                looked += 1
                guard looked <= Self.maximumFiles else { throw HomeworkRefusal(.tooManyFiles) }
                let data = try read(name)
                one.hash = .digest(data)
                let file = try HomeworkFile.decode(data)
                guard file.id == id else { throw HomeworkRefusal(.badName) }
                guard file.lessonEnd > time else { throw HomeworkRefusal(.lessonEnded) }
                let paper = try Self.worksheet(named: file, among: worksheets[file.pdf] ?? [], listed: papers)
                used.insert(file.pdf)
                try checkPlaces(file.marks, on: sizes(of: file.pdf, pdf: pdf))
                one.made = file.made
                one.instruction = try HomeworkInstruction(
                    id: id, paperKey: paper, sha256: file.pdf, lessonStart: file.lessonStart, lessonEnd: file.lessonEnd,
                    clearInkBefore: file.clearInkBefore, marks: file.marks)
            } catch {
                one.refusal = error as? HomeworkRefusal ?? HomeworkRefusal(.unreadable)
            }
            return one
        }
        pageSizes = pageSizes.filter { used.contains($0.key) }
        settleOverlaps(&checked)
        return checked.reversed()
    }

    private func read(_ name: String) throws -> Data {
        // Not blocking, so a pipe under a file's name cannot hang the server.
        let descriptor = root.appendingPathComponent(name).withUnsafeFileSystemRepresentation {
            open($0!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw HomeworkRefusal(.unreadable) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw HomeworkRefusal(.unreadable) }
        var data = Data()
        while data.count <= Self.maximumFileBytes,
              let more = try handle.read(upToCount: Self.maximumFileBytes + 1 - data.count), !more.isEmpty { data += more }
        guard data.count <= Self.maximumFileBytes else { throw HomeworkRefusal(.tooBig) }
        return data
    }

    /// The one Student copy the file means. The bytes name it; the paper name only settles bytes that several
    /// worksheets share, because it changes when a folder is renamed. A name that is now another worksheet's
    /// contradicts the bytes, so then neither is taken.
    private static func worksheet(named file: HomeworkFile, among entries: [ManifestEntry], listed: Set<String>) throws -> PaperKey {
        guard !entries.isEmpty else { throw HomeworkRefusal(.pdfNotListed) }
        let papers = Set(entries.compactMap(\.paperKey))
        let only = papers.count == 1 && !listed.contains(file.paper) ? papers.first : nil
        guard let paper = papers.first(where: { $0.rawValue == file.paper }) ?? only else { throw HomeworkRefusal(.paperUnclear) }
        guard entries.contains(where: { $0.paperKey == paper && $0.role == .student }) else { throw HomeworkRefusal(.teacherCopy) }
        return paper
    }

    private func checkPlaces(_ marks: [HomeworkMark], on pages: [CGSize]) throws {
        for (index, mark) in marks.enumerated() {
            guard pages.indices.contains(mark.page) else { throw HomeworkRefusal(.pageOutside, "marks[\(index)]") }
            let page = pages[mark.page]
            guard mark.top < page.height, mark.bottom ?? 0 <= page.height
            else { throw HomeworkRefusal(.placeOutside, "marks[\(index)]") }
            if let label = mark.label, label.right > page.width || label.bottom > page.height {
                throw HomeworkRefusal(.labelOutside, "marks[\(index)].label")
            }
        }
    }

    /// The size of each page as it is shown: its crop box, turned by its own rotation.
    private func sizes(of hash: ContentHash, pdf: (ContentHash) -> Data?) throws -> [CGSize] {
        if let known = pageSizes[hash] { return known }
        guard let data = pdf(hash), .digest(data) == hash, let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider), document.isUnlocked, document.numberOfPages > 0
        else { throw HomeworkRefusal(.pdfUnreadable) }
        let sizes = try (1...document.numberOfPages).map { number in
            guard let page = document.page(at: number) else { throw HomeworkRefusal(.pdfUnreadable) }
            let crop = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
            return page.rotationAngle % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
        }
        pageSizes[hash] = sizes
        return sizes
    }

    /// Of two files for one worksheet whose lessons overlap, the one made later counts. Made at the same moment,
    /// neither does: nothing says which is right.
    private func settleOverlaps(_ checked: inout [Checked]) {
        let good = checked.indices.filter { checked[$0].instruction != nil }
        let all = checked
        for index in good {
            guard let mine = all[index].instruction else { continue }
            let rivals = good.filter { other in
                guard other != index, let theirs = all[other].instruction, theirs.paperKey == mine.paperKey else { return false }
                return theirs.lessonStart < mine.lessonEnd && mine.lessonStart < theirs.lessonEnd
            }
            guard let latest = rivals.map({ all[$0].made }).max(), latest >= all[index].made else { continue }
            checked[index].instruction = nil
            checked[index].refusal = HomeworkRefusal(latest > all[index].made ? .replaced : .sameWorksheetTwice)
        }
    }

    // MARK: The result

    /// Writes `result` unless the one there already gives the same answers. Failing to write it never matters to the
    /// sync, and a folder that never held a file for a lesson gets none.
    private func record(_ result: HomeworkResult) {
        let url = root.appendingPathComponent(Self.resultName)
        let isFile = (try? LibraryStore.requireRegularFile(url)) != nil
        let before = !isFile ? nil : try? ManifestCodec.decoder().decode(HomeworkResult.self, from: Data(contentsOf: url))
        guard before?.files != result.files, before != nil || !result.files.isEmpty else { return }
        try? ManifestCodec.encoder().encode(result).write(to: url, options: .atomic)
    }
}

/// `result.json`: what became of every file at the last check whose answers differed from the check before.
public struct HomeworkResult: Codable, Equatable, Sendable {
    public struct File: Codable, Equatable, Sendable {
        public let file: String
        /// Of the instruction file's own bytes, so its writer can tell an answer about these bytes from one about
        /// earlier ones. Absent when they were not read.
        public let sha256: ContentHash?
        public let accepted: Bool
        public let reason: HomeworkRefusal.Reason?
        /// Where in the file the trouble is, such as `marks[2]`. Never anything the file says.
        public let detail: String?
    }

    public var format = 1
    public let written: Date
    public let files: [File]
}

/// Why an instruction file was refused. The raw values are read by the program that writes the files: never change one.
public struct HomeworkRefusal: Error, Equatable, Sendable {
    public enum Reason: String, Codable, Sendable, CaseIterable {
        /// Not a plain file, not JSON, or cut short.
        case unreadable
        case tooBig = "too-big"
        case tooManyFiles = "too-many-files"
        /// Not named `<id>.json` after its own id.
        case badName = "bad-name"
        /// `format` is newer than this Companion knows.
        case newerFormat = "newer-format"
        /// `detail` names a field that is missing or not as it should be.
        case badField = "bad-field"
        case notConfirmed = "not-confirmed"
        case noMarks = "no-marks"
        case tooManyMarks = "too-many-marks"
        /// One question has two marks on a page, or skips a page.
        case marksOutOfOrder = "marks-out-of-order"
        /// The lesson ends before it starts or lasts over a day, or `clearInkBefore` is after it starts.
        case badTimes = "bad-times"
        case lessonEnded = "lesson-ended"
        /// No worksheet in the list for the iPad has this SHA-256.
        case pdfNotListed = "pdf-not-listed"
        /// Several worksheets have it and `paper` is none of them, or `paper` is another worksheet's name.
        case paperUnclear = "paper-unclear"
        case teacherCopy = "teacher-copy"
        /// The worksheet's own PDF is missing here or cannot be opened, so its pages cannot be checked.
        case pdfUnreadable = "pdf-unreadable"
        case pageOutside = "page-outside"
        case placeOutside = "place-outside"
        /// A question's first mark has no `label`.
        case noLabel = "no-label"
        /// A mark on a page the question only goes on to has a `label`.
        case labelOnLaterPage = "label-on-later-page"
        /// `label` is not four numbers from 0 up with `right` above `left` and `bottom` above `top`.
        case badLabel = "bad-label"
        case labelOutside = "label-outside"
        /// A file made later is for the same worksheet at the same time.
        case replaced
        /// Another file made at the same moment is for the same worksheet at the same time, so neither counts.
        case sameWorksheetTwice = "same-worksheet-twice"
    }

    public let reason: Reason
    public let detail: String?

    init(_ reason: Reason, _ detail: String? = nil) {
        self.reason = reason
        self.detail = detail
    }
}

/// One instruction file, format 1. Fields it does not know are left alone, and so is `class`: it is only for the
/// program that wrote it, and is never read here.
struct HomeworkFile: Decodable {
    static let format = 1

    let id: String
    let made: Date
    let lessonStart: Date
    let lessonEnd: Date
    let clearInkBefore: Date
    let pdf: ContentHash
    let paper: String
    let marks: [HomeworkMark]

    /// A mark that tells a bad label from a mistake anywhere else in it.
    private struct Mark: Decodable {
        let value: HomeworkMark
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: HomeworkMark.CodingKeys.self)
            do { _ = try c.decodeIfPresent(HomeworkLabel.self, forKey: .label) } catch { throw HomeworkRefusal(.badLabel) }
            value = try HomeworkMark(from: decoder)
        }
    }

    static func decode(_ data: Data) throws -> HomeworkFile {
        do { return try ManifestCodec.decoder().decode(HomeworkFile.self, from: data) }
        catch let refusal as HomeworkRefusal { throw refusal }
        catch { throw HomeworkRefusal(.unreadable) }
    }

    enum CodingKeys: String, CodingKey { case format, id, made, confirmed, lessonStart, lessonEnd, clearInkBefore, pdf, paper, marks }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func field<T: Decodable>(_ key: CodingKeys) throws -> T {
            do { return try c.decode(T.self, forKey: key) } catch { throw HomeworkRefusal(.badField, key.rawValue) }
        }
        // First, as a newer format may change everything below.
        let format: Int = try field(.format)
        guard format <= Self.format else { throw HomeworkRefusal(.newerFormat) }
        guard format == Self.format else { throw HomeworkRefusal(.badField, CodingKeys.format.rawValue) }
        guard (try? c.decode(Bool.self, forKey: .confirmed)) == true else { throw HomeworkRefusal(.notConfirmed) }
        id = try field(.id)
        made = try field(.made)
        lessonStart = try field(.lessonStart)
        lessonEnd = try field(.lessonEnd)
        clearInkBefore = try field(.clearInkBefore)
        guard HomeworkInstruction.areValidTimes(start: lessonStart, end: lessonEnd, clearInkBefore: clearInkBefore)
        else { throw HomeworkRefusal(.badTimes) }
        pdf = try field(.pdf)
        paper = try field(.paper)

        guard var list = try? c.nestedUnkeyedContainer(forKey: .marks) else { throw HomeworkRefusal(.badField, CodingKeys.marks.rawValue) }
        var marks: [HomeworkMark] = []
        while !list.isAtEnd {
            guard marks.count < HomeworkInstruction.maximumMarks else { throw HomeworkRefusal(.tooManyMarks) }
            let place = "marks[\(marks.count)]"
            do { marks.append(try list.decode(Mark.self).value) }
            catch is HomeworkRefusal { throw HomeworkRefusal(.badLabel, place + ".label") }
            catch { throw HomeworkRefusal(.badField, place) }
        }
        guard !marks.isEmpty else { throw HomeworkRefusal(.noMarks) }
        switch HomeworkInstruction.firstFault(in: marks) {
        case (let index, .outOfOrder)?: throw HomeworkRefusal(.marksOutOfOrder, "marks[\(index)]")
        case (let index, .noLabel)?: throw HomeworkRefusal(.noLabel, "marks[\(index)]")
        case (let index, .labelOnLaterPage)?: throw HomeworkRefusal(.labelOnLaterPage, "marks[\(index)].label")
        case nil: break
        }
        self.marks = marks
    }
}

/// EP247: what the sync server serves with the Homework folder: everything `base` serves, with the accepted
/// instructions as the manifest's homework list. The list goes inside the one MANIFEST answer, so an iPad always gets
/// it whole; a file that changes after that changes the digest, and the iPad syncs again. With nothing to offer the
/// manifest keeps exactly the bytes it had before EP247.
public struct HomeworkContentProvider: WireContentProvider {
    public let base: any WireContentProvider
    public let homework: HomeworkFolder

    public init(base: any WireContentProvider, homework: HomeworkFolder) {
        self.base = base
        self.homework = homework
    }

    public func manifest() throws -> Manifest {
        let manifest = try base.manifest()
        let instructions = homework.instructions(for: manifest) { hash in
            guard let file = try? base.file(for: hash) else { return nil }
            return try? file.read(at: 0, count: Int(file.size))
        }
        return instructions.isEmpty ? manifest : (try? manifest.with(homework: instructions)) ?? manifest
    }

    public func file(for hash: ContentHash) throws -> (any WireFile)? { try base.file(for: hash) }
}
#endif
