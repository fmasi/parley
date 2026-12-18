import CryptoKit
import Darwin
import Foundation
import os

// The encrypted voice-print store (#68, spec §4.2).
//
// One file, `<data directory>/voices/voiceprints.bin` (`voiceprints.debug.bin` in a debug build), sealed
// with AES-GCM under a 256-bit key kept in the Keychain (`VoiceprintKeyStore`). Mode 0600 in a 0700
// folder excluded from backups, replaced whole. Plain content: names, prints and the user's
// decisions, nothing else.
//
// No cache: every call reads the file and the key again, and every change is a read-modify-write
// under the file's lock (`VoiceprintFile.withLock`, an `flock` on disk). Two instances, or the app and
// the CLI's `rename-gui` in another process, can then never undo each other's change or seal with a
// key `forgetEveryone` deleted. A single shared instance would cover one process only. The file is
// small (about 6 MB at the caps), so reading it per call is cheap.
//
// Unreadable (key missing or wrong, seal broken, bad JSON, newer schema): nothing is overwritten and
// nothing is learned. Only `forgetEveryone` starts a new file.
//
// Privacy (spec §4.7): no name, vector or score is ever logged here; logs carry counts and fault kinds.

/// Where the sealed bytes live. The seam lets tests use memory; `VoiceprintDiskFile` is the real one.
public protocol VoiceprintFile: Sendable {
    /// The file's bytes, or nil when there is no file.
    func read() throws -> Data?
    /// Replaces the file whole, or leaves the old one.
    func write(_ data: Data) throws
    /// Removes the file. Not an error when there is none.
    func delete() throws
    /// Runs `body` holding the file's lock: one read-modify-write at a time, across instances.
    func withLock<T>(_ body: () throws -> T) throws -> T
    /// Whether there is a file, asked without the lock and without making anything (no folder, no
    /// lock file): what lets the launch sweep leave a Mac that never used speaker memory untouched.
    func exists() -> Bool
}

/// The store's file on disk: 0600 in a 0700 folder excluded from backups (which covers the file), written to a
/// temporary file in the same folder, synced, then renamed over the old one.
public struct VoiceprintDiskFile: VoiceprintFile {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func read() throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    public func exists() -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    public func write(_ data: Data) throws {
        let folder = try makeFolder()
        sweepTemporaryFiles()

        let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var written = false
        defer { if !written { unlink(temporary.path) } }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        written = true
    }

    public func delete() throws {
        sweepTemporaryFiles()
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    /// An exclusive `flock` on `.<name>.lock` beside the file, held for `body`.
    public func withLock<T>(_ body: () throws -> T) throws -> T {
        let folder = try makeFolder()
        let lockPath = folder.appendingPathComponent(".\(url.lastPathComponent).lock").path
        let descriptor = open(lockPath, O_RDWR | O_CREAT, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileLocking) }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// The folder, created 0700 and excluded from backups (an existing one is made private too).
    private func makeFolder() throws -> URL {
        let folder = url.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try Self.excludeFromBackup(folder)
        return folder
    }

    /// Removes `.<name>.*.tmp` left by a write that died before its rename. Called under the lock,
    /// so no other writer's temporary file is in flight.
    private func sweepTemporaryFiles() {
        let folder = url.deletingLastPathComponent()
        let prefix = ".\(url.lastPathComponent)."
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".tmp") {
            unlink(folder.appendingPathComponent(name).path)
        }
    }

    private static func excludeFromBackup(_ url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = url
        try url.setResourceValues(values)
    }
}

/// Why the store cannot be read.
public enum VoiceprintStoreFault: String, Error, Equatable, Sendable {
    case fileUnreadable = "file_unreadable"
    case keychainFailed = "keychain_failed"
    /// A file exists and the Keychain holds no key for it.
    case keyMissing = "key_missing"
    /// The Keychain item is not a 256-bit key.
    case keyInvalid = "key_invalid"
    /// AES-GCM refused the file: wrong key or altered bytes.
    case sealBroken = "seal_broken"
    case corrupt
    /// Written by a newer Parley: never overwritten by this one.
    case newerSchema = "newer_schema"
}

public enum VoiceprintStoreStatus: Equatable, Sendable {
    case ready(people: Int)
    case unreadable(VoiceprintStoreFault)
}

public enum VoiceprintStoreError: Error, Equatable, Sendable {
    case unreadable(VoiceprintStoreFault)
    /// The key could not be stored or read for a write.
    case keychainFailed
    case writeFailed
    case deleteFailed
    case unknownPerson
    /// Blank, or a label the pipeline wrote ("Remote Speaker 2").
    case invalidName
}

/// Everything one Save of one recording says about the people in it (spec §2.3).
public struct VoiceprintContribution: Sendable {
    public struct Naming: Sendable {
        /// The name the user saved for a row.
        public let name: String
        /// The row's "This is me" box.
        public let isMe: Bool?
        /// The row's print; stored only if `SpeakerMemoryPolicy.isLearnable`.
        public let print: CandidatePrint?
        /// The channel the row is on (`SpeakerRow.localTrack` / `.remoteTrack`): the print's, or stated
        /// for a row that has none, so a name on both sides is seen even then.
        public let track: String?

        public init(name: String, isMe: Bool? = nil, print: CandidatePrint?, track: String? = nil) {
            self.name = name
            self.isMe = isMe
            self.print = print
            self.track = track ?? print?.row.track
        }
    }

    /// When the recording was made (`metadata.recorded_at`).
    public let recorded: Date
    public let namings: [Naming]
    /// People proposed for a row and changed away from by the user.
    public let rejected: [UUID]

    public init(recorded: Date, namings: [Naming], rejected: [UUID] = []) {
        self.recorded = recorded
        self.namings = namings
        self.rejected = rejected
    }
}

public struct ContributionResult: Equatable, Sendable {
    /// New names not added because the store holds `SpeakerMemoryPolicy.maxPeople` people.
    public let refusedNames: [String]

    public init(refusedNames: [String]) {
        self.refusedNames = refusedNames
    }
}

/// The prints the store holds of one recording (#68): those nobody has named yet, and those a Save
/// gave to a person. In memory only, like every print outside the store.
public struct RecordingPrints: Equatable, Sendable {
    public struct Named: Equatable, Sendable {
        public let person: UUID
        public let print: CandidatePrint

        public init(person: UUID, print: CandidatePrint) {
            self.person = person
            self.print = print
        }
    }

    /// Rows nobody has named: kept `speaker_memory_pending_days`, then dropped.
    public let unnamed: [CandidatePrint]
    /// Rows a Save named, with the person each went to.
    public let named: [Named]

    public init(unnamed: [CandidatePrint] = [], named: [Named] = []) {
        self.unnamed = unnamed
        self.named = named
    }
}

public actor VoiceprintStore {

    public static let schema = 1
    /// Bound into every seal: a sealed box made for anything else does not open as a store.
    static let authenticatedData = Data("eu.fmasi.parley.voiceprints.v1".utf8)

    /// `<data directory>/voices/voiceprints.bin`.
    /// A debug build has its own file as it has its own key: one file sealed by two keys would read
    /// as unreadable to whichever build did not write it last.
    public static func defaultFileURL(dataDirectory: URL = AppPaths.dataDirectory, isDebug: Bool = BuildConfiguration.isDebug) -> URL {
        dataDirectory.appendingPathComponent("voices", isDirectory: true)
            .appendingPathComponent(isDebug ? "voiceprints.debug.bin" : "voiceprints.bin")
    }

    /// The store at its default place, with the real Keychain.
    public static func atDefaultLocation(
        keychain: KeychainStoring = KeychainStore.shared,
        pendingLifetime: TimeInterval = TimeInterval(SpeakerMemoryPolicy.defaultPendingDays) * 86_400
    ) -> VoiceprintStore {
        VoiceprintStore(file: VoiceprintDiskFile(url: defaultFileURL()), keychain: keychain, pendingLifetime: pendingLifetime)
    }

    /// The store as `config` wants it: the default place, unnamed prints kept `speaker_memory_pending_days`.
    public static func atDefaultLocation(for config: Config) -> VoiceprintStore {
        atDefaultLocation(pendingLifetime: SpeakerMemoryPolicy.pendingLifetime(config))
    }

    struct Document: Codable, Equatable {
        var schema: Int
        var revision: Int
        var people: [Person]
        /// A recording's prints nobody has named yet (each with its row's `label`), kept until a Save
        /// gives them to a person or their days run out. Absent in a file written before they existed.
        var pending: [Voiceprint]

        init(schema: Int, revision: Int, people: [Person], pending: [Voiceprint] = []) {
            self.schema = schema
            self.revision = revision
            self.people = people
            self.pending = pending
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            schema = try c.decode(Int.self, forKey: .schema)
            revision = try c.decode(Int.self, forKey: .revision)
            people = try c.decode([Person].self, forKey: .people)
            pending = try c.decodeIfPresent([Voiceprint].self, forKey: .pending) ?? []
        }
    }

    private struct SchemaProbe: Decodable {
        let schema: Int
    }

    private let file: VoiceprintFile
    private let keychain: KeychainStoring
    private let keyService: String
    private let now: @Sendable () -> Date
    /// How long an unnamed print is kept (`SpeakerMemoryPolicy.pendingLifetime`).
    nonisolated let pendingLifetime: TimeInterval

    public init(
        file: VoiceprintFile, keychain: KeychainStoring, keyService: String = VoiceprintKeyStore.service,
        pendingLifetime: TimeInterval = TimeInterval(SpeakerMemoryPolicy.defaultPendingDays) * 86_400,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.pendingLifetime = pendingLifetime
        self.file = file
        self.keychain = keychain
        self.keyService = keyService
        self.now = now
    }

    // MARK: - Reading

    public func status() -> VoiceprintStoreStatus {
        switch load() {
        case .success(let loaded): return .ready(people: loaded.document.people.count)
        case .failure(let fault): return .unreadable(fault)
        }
    }

    public func people() throws -> [Person] {
        try loaded().document.people
    }

    // MARK: - Learning

    /// Makes the store's record of recording `source` exactly `contribution` (spec §2.3): what an earlier
    /// Save of it added — prints, confirmations, rejections — is taken back first, so a re-Save moves a
    /// print instead of adding one, and the same Save twice changes nothing. A person left with no
    /// confirmation is removed. A new name is added only with a learnable print, and not past
    /// `maxPeople` (reported, nobody is dropped). A name matches a person by `nameKey`.
    @discardableResult
    public func replaceContribution(of source: UUID, with contribution: VoiceprintContribution) throws -> ContributionResult {
        try mutate { document in try Self.apply(contribution, of: source, saved: now(), to: &document) }
    }

    /// As `replaceContribution`, only when the store has no record of `source` (`sources()`), decided
    /// and applied under the file's lock: nil, and nothing changed, when it has one. For the back-fill,
    /// which must never replace what a Save — made a moment ago in the dialog — recorded.
    @discardableResult
    public func replaceContributionIfUnrecorded(of source: UUID, with contribution: VoiceprintContribution) throws -> ContributionResult? {
        try mutate(writingUnchanged: false, abandonable: true) { document in
            guard !Self.recorded(in: document, isExpired: { isExpired($0, at: now()) }).contains(source) else { return nil }
            return try Self.apply(contribution, of: source, saved: now(), to: &document)
        }
    }

    /// The recordings `document` has a record of: an unnamed print within its days, or a Save's
    /// confirmation or rejection (a named print is always beside its Save's confirmation).
    private static func recorded(in document: Document, isExpired: (Voiceprint) -> Bool) -> Set<UUID> {
        Set(document.pending.filter { !isExpired($0) }.map(\.source))
            .union(document.people.flatMap { $0.confirmations.map(\.source) })
            .union(document.people.flatMap { $0.rejections.map(\.source) })
    }

    static func apply(
        _ contribution: VoiceprintContribution, of source: UUID, saved: Date, to document: inout Document
    ) throws -> ContributionResult {
        // The prints an earlier Save of this recording gave to people come back first: a row the
        // user names again takes its print with it below, a row no longer named keeps it unnamed.
        var unnamed = document.pending.filter { $0.source == source }
        document.pending.removeAll { $0.source == source }
        for index in document.people.indices {
            for print in document.people[index].prints where print.source == source && print.label != nil {
                unnamed.removeAll { $0.track == print.track && $0.label == print.label }
                unnamed.append(print.readded(saved))
            }
            document.people[index].prints.removeAll { $0.source == source }
            document.people[index].confirmations.removeAll { $0.source == source }
            document.people[index].rejections.removeAll { $0.source == source }
        }
        // Prune before the cap: a person only this recording had named goes now, unless it names
        // them again (then they keep their id, and the same Save twice changes nothing).
        let namedAgain = Set(contribution.namings.compactMap { validName($0.name).map(nameKey) })
        document.people.removeAll { $0.confirmations.isEmpty && !namedAgain.contains(nameKey($0.name)) }

        // One name on both sides of the recording: the mic row gives no print. What is on the mic under
        // a far-end person's name is that person through the speakers, or the mic owner's own speech
        // filed with it — never that person's voice to learn. The naming still confirms the person.
        let farEndNames = Set(contribution.namings.filter { $0.track == SpeakerRow.remoteTrack }
            .compactMap { validName($0.name).map(nameKey) })

        var refused: [String] = []
        let event = VoiceprintEvent(source: source, recorded: contribution.recorded, saved: saved)
        for naming in contribution.namings {
            guard let name = validName(naming.name) else { continue }
            let onBothSides = naming.track == SpeakerRow.localTrack && farEndNames.contains(nameKey(name))
            let print = onBothSides ? nil : naming.print.flatMap { SpeakerMemoryPolicy.isLearnable($0) ? $0 : nil }
            var index = document.people.firstIndex { nameKey($0.name) == nameKey(name) }
            if index == nil {
                guard print != nil else { continue }
                guard document.people.count < SpeakerMemoryPolicy.maxPeople else {
                    refused.append(name)
                    continue
                }
                document.people.append(Person(id: UUID(), name: name, isMe: false, created: saved))
                index = document.people.count - 1
            }
            guard let index else { continue }
            if !document.people[index].confirmations.contains(where: { $0.source == source }) {
                document.people[index].confirmations.append(event)
            }
            if let print {
                add(Voiceprint(print, of: source, added: saved), to: &document.people[index])
                // The row is this person's now: it is no longer an unnamed print.
                unnamed.removeAll { $0.track == print.row.track && $0.label == print.row.label }
            }
            switch naming.isMe {
            case true?: for other in document.people.indices { document.people[other].isMe = other == index }
            case false?: document.people[index].isMe = false
            case nil: break
            }
        }

        for rejected in Set(contribution.rejected) {
            guard let index = document.people.firstIndex(where: { $0.id == rejected }) else { continue }
            document.people[index].rejections.append(event)
        }
        // A person named again without a usable print or name match is still unconfirmed here.
        document.people.removeAll { $0.confirmations.isEmpty }
        document.pending += unnamed
        return ContributionResult(refusedNames: refused)
    }

    // MARK: - A recording's prints (unnamed until a Save)

    /// Keeps `prints` as recording `source`'s unnamed prints, in place of any it had. Prints a Save
    /// already gave to a person stay with that person. With nothing to keep and nothing kept, no file
    /// is written (and so no key made).
    public func storePending(_ prints: [CandidatePrint], of source: UUID) throws {
        try mutateIfChanged { document in
            document.pending.removeAll { $0.source == source }
            Self.keep(prints, of: source, added: now(), in: &document)
        }
    }

    /// A channel was re-detected: every print of `source` on `track` goes — unnamed ones, and those a
    /// Save gave to a person, whose rows no longer exist — and `fresh` (that track's) are kept unnamed.
    public func replacePrints(of source: UUID, track: String, with fresh: [CandidatePrint]) throws {
        try mutateIfChanged { document in
            document.pending.removeAll { $0.source == source && $0.track == track }
            for index in document.people.indices {
                document.people[index].prints.removeAll { $0.source == source && $0.track == track }
            }
            Self.keep(fresh.filter { $0.row.track == track }, of: source, added: now(), in: &document)
        }
    }

    /// Recording `source`'s prints: unnamed ones still within their days, and named ones. Internal:
    /// outside Core a recording's prints are read through `SpeakerRecognitionRecord.usablePrints`,
    /// which leaves out a channel whose prints went stale.
    func prints(of source: UUID) throws -> RecordingPrints {
        let document = try loaded().document
        let now = now()
        var named: [RecordingPrints.Named] = []
        for person in document.people {
            for print in person.prints where print.source == source {
                guard let candidate = print.candidate else { continue }
                named.append(.init(person: person.id, print: candidate))
            }
        }
        return RecordingPrints(
            unnamed: document.pending.filter { $0.source == source && !isExpired($0, at: now) }.compactMap(\.candidate),
            named: named
        )
    }

    /// The recordings the store has a record of (`recorded(in:)`). What the back-fill never touches:
    /// a Save's record of a recording is the user's, and is not rebuilt from the archive. A snapshot:
    /// the back-fill's write asks again under the lock (`replaceContributionIfUnrecorded`).
    public func sources() throws -> Set<UUID> {
        let document = try loaded().document
        let now = now()
        return Self.recorded(in: document, isExpired: { isExpired($0, at: now) })
    }

    /// Drops the unnamed prints whose days have run out from the file, when there is one to drop. Every
    /// other change of the file does the same; this is for a launch after a while without a recording.
    /// With no store file it does nothing at all, asked before the lock is taken: the real file's lock
    /// makes the store's folder and a lock file, and a Mac that never used speaker memory gets neither,
    /// and no Keychain read. (A file made between the ask and the lock is swept at the next launch.)
    public func dropExpiredPending() throws {
        guard file.exists() else { return }
        try mutateIfChanged { _ in }
    }

    /// How many unnamed prints are kept, for Settings and the log.
    public func pendingCount() throws -> Int {
        let now = now()
        return try loaded().document.pending.filter { !isExpired($0, at: now) }.count
    }

    /// One print per row, the last given; a print with no usable direction is not kept.
    private static func keep(_ prints: [CandidatePrint], of source: UUID, added: Date, in document: inout Document) {
        for print in prints {
            guard print.vector.count == print.model.dimension, VoiceprintMath.normalised(print.vector) != nil else { continue }
            document.pending.removeAll { $0.source == source && $0.track == print.row.track && $0.label == print.row.label }
            document.pending.append(Voiceprint(print, of: source, added: added))
        }
    }

    private func isExpired(_ print: Voiceprint, at now: Date) -> Bool {
        now.timeIntervalSince(print.added) >= pendingLifetime
    }

    /// Unnamed prints past their days go, and past `maxPendingPrints` the oldest: run on every change of
    /// the file, so an unnamed voice does not outlive its days by more than the wait for the next one.
    private func prunePending(_ document: inout Document) {
        let now = now()
        document.pending.removeAll { isExpired($0, at: now) }
        let excess = document.pending.count - SpeakerMemoryPolicy.maxPendingPrints
        guard excess > 0 else { return }
        let oldest = document.pending.indices.sorted {
            (document.pending[$0].added, $0) < (document.pending[$1].added, $1)
        }.prefix(excess)
        let drop = Set(oldest)
        document.pending = document.pending.indices.filter { !drop.contains($0) }.map { document.pending[$0] }
    }

    // MARK: - Settings

    /// Renames a person; to another person's name (by `nameKey`) merges the two into that person.
    public func rename(_ id: UUID, to newName: String) throws {
        try mutate { document in
            guard let index = document.people.firstIndex(where: { $0.id == id }) else { throw VoiceprintStoreError.unknownPerson }
            guard let name = Self.validName(newName) else { throw VoiceprintStoreError.invalidName }

            guard let target = document.people.firstIndex(where: { $0.id != id && Self.nameKey($0.name) == Self.nameKey(name) }) else {
                document.people[index].name = name
                return
            }
            let merged = document.people[index]
            let knownSources = Set(document.people[target].confirmations.map(\.source))
            document.people[target].confirmations += merged.confirmations.filter { !knownSources.contains($0.source) }
            document.people[target].rejections += merged.rejections
            document.people[target].isMe = document.people[target].isMe || merged.isMe
            // A person's prints share one model (`add`). The target's stays; the merged person's
            // prints of another model are dropped. A target with no print takes the merged ones.
            let targetModel = document.people[target].prints.first?.model
            for print in merged.prints.sorted(by: { $0.added < $1.added }) where targetModel == nil || print.model == targetModel {
                Self.add(print, to: &document.people[target])
            }
            document.people.remove(at: index)
        }
    }

    /// Forgets one person, at once.
    public func forget(_ id: UUID) throws {
        try mutate { document in
            guard let index = document.people.firstIndex(where: { $0.id == id }) else { throw VoiceprintStoreError.unknownPerson }
            document.people.remove(at: index)
        }
    }

    /// Deletes the file, then the key (spec §4.2). Works on an unreadable store: it is the way back.
    /// When the file cannot be deleted, the key stays, so the file is not orphaned undecryptably.
    public func forgetEveryone() throws {
        let file = file, keychain = keychain, keyService = keyService
        let outcome: Result<Void, VoiceprintStoreError>
        do {
            outcome = try file.withLock {
                do { try file.delete() } catch {
                    Logger.files.error("Voice prints: the file could not be deleted")
                    return .failure(.deleteFailed)
                }
                do { try keychain.delete(service: keyService, account: VoiceprintKeyStore.account) } catch {
                    Logger.files.error("Voice prints: the file is gone but its key could not be deleted")
                    return .failure(.keychainFailed)
                }
                return .success(())
            }
        } catch {
            throw VoiceprintStoreError.deleteFailed
        }
        try outcome.get()
    }

    // MARK: - Names

    /// The form two names are compared in: trimmed, inner whitespace collapsed, case and diacritics folded.
    public static func nameKey(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// The name as stored (trimmed, inner whitespace collapsed), or nil for a blank or pipeline label.
    static func validName(_ name: String) -> String? {
        let tidy = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !tidy.isEmpty, !SpeakerNameCarryOver.isPipelineLabel(tidy) else { return nil }
        return tidy
    }

    // MARK: - Prints

    /// Adds `print`, first dropping prints of other model identities (a new model's print replaces
    /// them), then keeps `maxPrintsPerPerson`: the oldest of the new print's track goes, never a
    /// track's last print (spec §4.2).
    static func add(_ print: Voiceprint, to person: inout Person) {
        person.prints.removeAll { $0.model != print.model }
        person.prints.append(print)
        while person.prints.count > SpeakerMemoryPolicy.maxPrintsPerPerson {
            let counts = Dictionary(grouping: person.prints, by: \.track).mapValues(\.count)
            let pool = counts[print.track, default: 0] > 1
                ? person.prints.indices.filter { person.prints[$0].track == print.track }
                : person.prints.indices.filter { counts[person.prints[$0].track, default: 0] > 1 }
            guard let oldest = pool.min(by: { person.prints[$0].added < person.prints[$1].added }) else { return }
            person.prints.remove(at: oldest)
        }
    }

    // MARK: - Sealing

    static func seal(_ plaintext: Data, key: SymmetricKey) throws -> Data {
        guard let combined = try AES.GCM.seal(plaintext, using: key, authenticating: authenticatedData).combined else {
            throw VoiceprintStoreError.writeFailed
        }
        return combined
    }

    static func open(_ sealed: Data, key: SymmetricKey) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: authenticatedData)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    // MARK: - Load and commit

    private typealias Loaded = (document: Document, key: SymmetricKey?)

    private func loaded() throws -> Loaded {
        switch load() {
        case .success(let loaded): return loaded
        case .failure(let fault): throw VoiceprintStoreError.unreadable(fault)
        }
    }

    /// The file and its key as they are now: never cached (see the header).
    private func load() -> Result<Loaded, VoiceprintStoreFault> {
        let result = Self.read(file: file, keychain: keychain, service: keyService)
        if case .failure(let fault) = result {
            Logger.files.error("Voice prints unreadable: \(fault.rawValue, privacy: .public)")
        }
        return result
    }

    /// One read-modify-write under the file's lock: read fresh, apply `change`, seal, write.
    private func mutate<T>(_ change: (inout Document) throws -> T) throws -> T {
        try mutate(writingUnchanged: true, change)
    }

    /// As `mutate`, without a write when `change` (and the pruning) left the document as it was, and
    /// abandonable: the pipeline's changes (finalize, a re-detect, the back-fill, the launch sweep) are
    /// asked for behind a deadline, and one whose caller has stopped waiting — its task cancelled —
    /// is not written. A Save, a rename and a forget are the user's and are never abandoned.
    private func mutateIfChanged(_ change: (inout Document) throws -> Void) throws {
        try mutate(writingUnchanged: false, abandonable: true, change)
    }

    private func mutate<T>(writingUnchanged: Bool, abandonable: Bool = false, _ change: (inout Document) throws -> T) throws -> T {
        do {
            return try file.withLock {
                var (document, key) = try loaded()
                let before = document
                let value = try change(&document)
                prunePending(&document)
                if abandonable { try Task.checkCancellation() }
                if writingUnchanged || document != before { try commit(document, key: key) }
                return value
            }
        } catch let error as VoiceprintStoreError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch {
            Logger.files.error("Voice prints: the file's lock could not be taken")
            throw VoiceprintStoreError.writeFailed
        }
    }

    private static func read(
        file: VoiceprintFile, keychain: KeychainStoring, service: String
    ) -> Result<Loaded, VoiceprintStoreFault> {
        let sealed: Data?
        do { sealed = try file.read() } catch { return .failure(.fileUnreadable) }
        guard let sealed else { return .success((Document(schema: schema, revision: 0, people: []), nil)) }

        let stored: String?
        do { stored = try keychain.get(service: service, account: VoiceprintKeyStore.account) } catch {
            return .failure(.keychainFailed)
        }
        guard let stored else { return .failure(.keyMissing) }
        guard let key = Self.key(from: stored) else { return .failure(.keyInvalid) }

        let plaintext: Data
        do { plaintext = try open(sealed, key: key) } catch { return .failure(.sealBroken) }
        if let probe = try? decoder.decode(SchemaProbe.self, from: plaintext), probe.schema > schema {
            return .failure(.newerSchema)
        }
        guard let document = try? decoder.decode(Document.self, from: plaintext) else { return .failure(.corrupt) }
        return .success((document, key))
    }

    private static func key(from stored: String) -> SymmetricKey? {
        guard let bytes = Data(base64Encoded: stored), bytes.count == 32 else { return nil }
        return SymmetricKey(data: bytes)
    }

    /// Seals and writes `next` with the key the file was read with, or for a new file the Keychain's.
    private func commit(_ next: Document, key: SymmetricKey?) throws {
        var next = next
        next.revision += 1
        let key = try key ?? keyForWriting()
        let sealed: Data
        do {
            sealed = try Self.seal(Self.encoder.encode(next), key: key)
        } catch {
            throw VoiceprintStoreError.writeFailed
        }
        do {
            try file.write(sealed)
        } catch {
            Logger.files.error("Voice prints: the file could not be written")
            throw VoiceprintStoreError.writeFailed
        }
        Logger.files.info("Voice prints saved: \(next.people.count, privacy: .public) people")
    }

    /// For a new file: the Keychain's key (the file may be gone while its key stayed), else a new one,
    /// stored for this device only.
    private func keyForWriting() throws -> SymmetricKey {
        do {
            if let stored = try keychain.get(service: keyService, account: VoiceprintKeyStore.account),
               let existing = Self.key(from: stored) {
                return existing
            }
            let fresh = SymmetricKey(size: .bits256)
            try keychain.set(fresh.withUnsafeBytes { Data($0) }.base64EncodedString(),
                             service: keyService, account: VoiceprintKeyStore.account,
                             accessibility: .afterFirstUnlockThisDeviceOnly)
            return fresh
        } catch {
            Logger.files.error("Voice prints: the key could not be read or stored")
            throw VoiceprintStoreError.keychainFailed
        }
    }
}
