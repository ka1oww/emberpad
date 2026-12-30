import Foundation

/// EP247: which questions of one worksheet are homework for one lesson, as the Mac offers it to the iPad beside the
/// library list (`Manifest.homework`, protocol version 8). The Mac makes one only from an instruction file it accepted
/// (`HomeworkFolder`). It names exactly one worksheet, the Student copy with `paperKey` and `sha256` in the same
/// manifest, and is for no other, whatever chapter they share. It never carries the class: that stays on the Mac.
///
/// An instruction leaves the list once its lesson has ended. That says nothing about marks already shown, and an iPad
/// that has not met the Mac since may still hold the older list, so a reader checks `lessonEnd` itself.
public struct HomeworkInstruction: Equatable, Codable, Sendable {
    /// `YYYY-MM-DD-HHMM-x`: the lesson, and a letter for the worksheet. A file made again for it keeps the id.
    public let id: String
    public let paperKey: PaperKey
    public let sha256: ContentHash
    public let lessonStart: Date
    public let lessonEnd: Date
    /// Ink written at or after this moment is never cleared for this lesson. Never later than `lessonStart`.
    public let clearInkBefore: Date
    public let marks: [HomeworkMark]

    public static let maximumMarks = 200
    static let maximumLesson: TimeInterval = 24 * 3600

    public init(id: String, paperKey: PaperKey, sha256: ContentHash, lessonStart: Date, lessonEnd: Date,
                clearInkBefore: Date, marks: [HomeworkMark]) throws {
        guard Self.isValidID(id), Self.areValidTimes(start: lessonStart, end: lessonEnd, clearInkBefore: clearInkBefore),
              !marks.isEmpty, marks.count <= Self.maximumMarks, Self.firstFault(in: marks) == nil
        else { throw LibraryError.invalidManifest }
        self.id = id
        self.paperKey = paperKey
        self.sha256 = sha256
        self.lessonStart = lessonStart
        self.lessonEnd = lessonEnd
        self.clearInkBefore = clearInkBefore
        self.marks = marks
    }

    /// EP249: whether old ink may be taken off `record` for this lesson at `now`: the Student copy the Mac delivered with
    /// exactly this paper and these bytes, from `clearInkBefore` until the lesson ends, and only once.
    public func mayClearInk(of record: DocumentRecord, at now: Date) -> Bool {
        record.role == .student && record.status == .current && !record.isOutsideDeliveries && !record.isLooseImport
            && record.paperKey == paperKey && record.source.sha256 == sha256 && record.hasInk
            && clearInkBefore <= now && now < lessonEnd && !record.clearedLessons.contains(id)
    }

    enum CodingKeys: String, CodingKey { case id, paperKey, sha256, lessonStart, lessonEnd, clearInkBefore, marks }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: c.decode(String.self, forKey: .id), paperKey: c.decode(PaperKey.self, forKey: .paperKey),
                      sha256: c.decode(ContentHash.self, forKey: .sha256), lessonStart: c.decode(Date.self, forKey: .lessonStart),
                      lessonEnd: c.decode(Date.self, forKey: .lessonEnd), clearInkBefore: c.decode(Date.self, forKey: .clearInkBefore),
                      marks: c.decode([HomeworkMark].self, forKey: .marks))
    }

    /// One fixed shape, so an id can never carry a class name to the iPad.
    static func isValidID(_ id: String) -> Bool { id.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{4}-[a-z]/) != nil }

    static func areValidTimes(start: Date, end: Date, clearInkBefore: Date) -> Bool {
        start < end && end.timeIntervalSince(start) <= maximumLesson && clearInkBefore <= start
    }

    enum MarkFault { case outOfOrder, noLabel, labelOnLaterPage }

    /// A question has one mark on the page its label is printed on, with the label's box, then one without on each page
    /// it goes on to, in page order. The first mark that breaks this.
    static func firstFault(in marks: [HomeworkMark]) -> (index: Int, fault: MarkFault)? {
        var lastPage: [String: Int] = [:]
        for (index, mark) in marks.enumerated() {
            if let last = lastPage[mark.question] {
                if mark.page != last + 1 { return (index, .outOfOrder) }
                if mark.label != nil { return (index, .labelOnLaterPage) }
            } else if mark.label == nil {
                return (index, .noLabel)
            }
            lastPage[mark.question] = mark.page
        }
        return nil
    }
}

/// Where one homework question sits. Places are PDF points (1/72 inch) from the top left corner of the page as it is
/// shown: cropped, and turned by the page's own rotation. That is the space the iPad keeps ink in. `page` counts the
/// PDF's own pages from 0, so pages added on the iPad do not move it.
public struct HomeworkMark: Equatable, Codable, Sendable {
    /// `3`, `3(b)` or `3(b)(ii)`.
    public let question: String
    public let page: Int
    /// Where the question starts on this page, or on a page it goes on to, where it goes on.
    public let top: Double
    /// Where the question ends on this page, when known.
    public let bottom: Double?
    /// The label printed on this page. Always on a question's first mark and never on another.
    public let label: HomeworkLabel?

    public init(question: String, page: Int, top: Double, bottom: Double? = nil, label: HomeworkLabel? = nil) throws {
        guard Self.isValidQuestion(question), page >= 0, top.isFinite, top >= 0,
              bottom.map({ $0.isFinite && $0 > top }) ?? true else { throw LibraryError.invalidManifest }
        self.question = question
        self.page = page
        self.top = top
        self.bottom = bottom
        self.label = label
    }

    enum CodingKeys: String, CodingKey { case question, page, top, bottom, label }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(question: c.decode(String.self, forKey: .question), page: c.decode(Int.self, forKey: .page),
                      top: c.decode(Double.self, forKey: .top), bottom: c.decodeIfPresent(Double.self, forKey: .bottom),
                      label: c.decodeIfPresent(HomeworkLabel.self, forKey: .label))
    }

    static func isValidQuestion(_ question: String) -> Bool {
        question.wholeMatch(of: /[1-9][0-9]{0,2}(\([a-z]{1,5}\)){0,3}/) != nil
    }
}

/// The box of a question's own printed label, in the space of its mark: the number for a whole question, and for a part
/// only its last bracket, so the "(b)" of 3(b).
public struct HomeworkLabel: Equatable, Codable, Sendable {
    public let left: Double
    public let top: Double
    public let right: Double
    public let bottom: Double

    public init(left: Double, top: Double, right: Double, bottom: Double) throws {
        guard [left, top, right, bottom].allSatisfy(\.isFinite), left >= 0, top >= 0, right > left, bottom > top
        else { throw LibraryError.invalidManifest }
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    enum CodingKeys: String, CodingKey { case left, top, right, bottom }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(left: c.decode(Double.self, forKey: .left), top: c.decode(Double.self, forKey: .top),
                      right: c.decode(Double.self, forKey: .right), bottom: c.decode(Double.self, forKey: .bottom))
    }
}

extension Manifest {
    /// Every instruction has its own id and names exactly one Student copy listed here, by paper and by bytes.
    static func areValid(_ homework: [HomeworkInstruction], in files: [ManifestEntry]) -> Bool {
        guard Set(homework.map(\.id)).count == homework.count else { return false }
        return homework.allSatisfy { instruction in
            files.contains { $0.role == .student && $0.paperKey == instruction.paperKey && $0.sha256 == instruction.sha256 }
        }
    }
}
