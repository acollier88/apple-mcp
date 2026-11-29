import ArgumentParser
import EventKit
import Foundation

@main
struct AppleTasks: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "apple-tasks",
        abstract: "Manage Apple Reminders as agent tasks using a [tag] title-prefix convention.",
        version: BuildInfo.versionString,
        subcommands: [
            ListTasks.self, Show.self, Add.self, AddBatch.self, Update.self,
            Complete.self, Uncomplete.self, Delete.self, Lists.self,
            RemirrorTags.self,
            Events.self, Calendars.self,
            Notes.self, Mail.self, ContactsCommand.self, Doctor.self,
            Dispatch.self, DispatchCancel.self, DispatchDiscard.self, DispatchAccept.self, DispatchRetry.self,
            DispatchPause.self, DispatchResume.self, DispatchStatus.self, StopCommand.self,
            Dispatches.self, Log.self,
            Whereami.self, NotifyCommand.self, Triage.self, Digest.self, Suggest.self,
            FindingsCommand.self, Proposals.self,
            Research.self, Heal.self, WatchdogCommand.self,
            Screenshots.self, Files.self, Audio.self, ReadingList.self,
            Watch.self, Web.self, Approve.self, ClipboardCommand.self, SyncGitHub.self,
            Gmail.self, LlmCommand.self, SecretCommand.self,
        ]
    )
}

enum StatusFilter: String, ExpressibleByArgument {
    case open, completed, all
}

enum PriorityArg: String, ExpressibleByArgument {
    case none, low, medium, high
}

// MARK: - list

struct ListTasks: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List tasks, filterable by list, tag, and status."
    )

    @Option(name: .customLong("list"), help: "Only tasks in this Reminders list.")
    var listName: String?

    @Option(name: [.customShort("t"), .customLong("tag")], help: "Require this tag (repeatable; AND).")
    var tags: [String] = []

    @Option(help: "open | completed | all (default: open).")
    var status: StatusFilter = .open

    @Option(name: .customLong("due-before"), help:
        "Only tasks due before this date: yyyy-MM-dd (inclusive of that whole day), 'yyyy-MM-dd HH:mm', or ISO8601. Tasks with no due date are excluded.")
    var dueBefore: String?

    @Flag(help: "Only tasks whose due date has passed (excludes undated tasks).")
    var overdue = false

    @Option(help: "Case-insensitive substring match over title and notes.")
    var search: String?

    func run() async throws {
        let store = Store()
        try await store.requestAccess()
        let calendars = try listName.map { [try store.calendar(named: $0)] }
        var reminders = await store.reminders(in: calendars)

        switch status {
        case .open: reminders = reminders.filter { !$0.isCompleted }
        case .completed: reminders = reminders.filter { $0.isCompleted }
        case .all: break
        }

        var dueCutoff: Date?
        if let dueBefore {
            let (date, dateOnly) = try Dates.parseDateTime(dueBefore)
            // A date-only bound should include that whole day.
            dueCutoff = dateOnly ? date.addingTimeInterval(86_400) : date
        }
        if overdue {
            dueCutoff = min(dueCutoff ?? .distantFuture, Date())
        }
        if let dueCutoff {
            let calendar = Calendar.current
            reminders = reminders.filter { r in
                guard let comps = r.dueDateComponents, let due = calendar.date(from: comps)
                else { return false }
                return due < dueCutoff
            }
        }

        var tasks = reminders.map(TaskOut.init)
        if !tags.isEmpty {
            let wanted = Set(tags.map { $0.lowercased() })
            tasks = tasks.filter { wanted.isSubset(of: $0.tags.map { $0.lowercased() }) }
        }
        if let search {
            tasks = tasks.filter {
                $0.rawTitle.localizedCaseInsensitiveContains(search)
                    || ($0.notes?.localizedCaseInsensitiveContains(search) ?? false)
            }
        }
        emit(tasks)
    }
}

// MARK: - show

struct Show: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show a single task by id.")

    @Argument(help: "Task id (internal or external identifier).")
    var id: String

    @Flag(help: "Include attachments (private helper; file content needs Full Disk Access to read).")
    var attachments = false

    @Flag(help: "Include the task's section name (private helper).")
    var section = false

    func run() async throws {
        let store = Store()
        try await store.requestAccess()
        let reminder = try await store.reminder(id: id)
        var out = TaskOut(reminder)
        let ext = reminder.calendarItemExternalIdentifier ?? ""
        if attachments {
            out.attachments = NativeTags.attachments(externalIds: [ext])?[ext] ?? []
        }
        if section {
            out.section = NativeTags.sections(externalIds: [ext])?[ext] ?? nil
        }
        emit(out)
    }
}

// MARK: - add

/// Shared by Add, AddBatch, and sync-github: validate, build, save, mirror
/// native tags, and audit one new task.
func createTask(store: Store, listName: String, title: String, tags: [String],
                        notes: String?, due: String?, priority: PriorityArg?, url: String?,
                        recurrence: String?, mirrorNativeTags: Bool, auditCommand: String) throws -> TaskOut {
    for tag in tags { try Tags.validate(tag) }

    let reminder = EKReminder(eventStore: store.ek)
    reminder.calendar = try store.calendar(named: listName)
    reminder.title = Tags.compose(tags: tags, title: title)
    reminder.notes = notes
    if let url { reminder.url = URL(string: url) }
    if let due { reminder.dueDateComponents = try Dates.parseDue(due) }
    if let recurrence {
        guard due != nil else {
            throw AppleTasksError.saveFailed("recurrence requires a due date (the first occurrence anchors the series)")
        }
        reminder.addRecurrenceRule(try Recurrence.parse(recurrence))
    }
    if let priority { reminder.priority = Priority(rawValue: priority.rawValue)!.ekValue }

    try store.save(reminder)
    var out = TaskOut(reminder)
    if mirrorNativeTags {
        var ext = reminder.calendarItemExternalIdentifier
        if ext == nil || ext?.isEmpty == true {
            // CloudKit external id can lag the first save by a beat.
            Thread.sleep(forTimeInterval: 0.25)
            if let refreshed = store.ek.calendarItem(withIdentifier: reminder.calendarItemIdentifier) as? EKReminder {
                ext = refreshed.calendarItemExternalIdentifier
                out = TaskOut(refreshed)
            }
        }
        out.nativeTags = NativeTags.mirror(tags: tags, externalId: ext)
    }
    AuditDB.shared.record(command: auditCommand, taskId: out.id, list: out.list, detail: out.rawTitle)
    return out
}

struct Add: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Create a task in a list, with tags.")

    @Option(name: .customLong("list"), help: "Reminders list to add the task to.")
    var listName: String

    @Option(name: [.customShort("t"), .customLong("tag")], help: "Tag to prefix onto the title (repeatable).")
    var tags: [String] = []

    @Option(help: "Notes body.")
    var notes: String?

    @Option(help: "Due date: yyyy-MM-dd, 'yyyy-MM-dd HH:mm', or ISO8601.")
    var due: String?

    @Option(help: "none | low | medium | high.")
    var priority: PriorityArg?

    @Option(help: "URL to attach (shows natively in Reminders; use for PR/artifact links).")
    var url: String?

    @Option(help: "Repeat rule (requires --due). \(Recurrence.helpText)")
    var recurrence: String?

    @Flag(name: .customLong("no-native-tags"), help: "Skip mirroring tags to native Reminders tags.")
    var noNativeTags = false

    @Flag(name: .customLong("literal-title"), help: "Neutralize leading [tag] prefixes in the title.")
    var literalTitle = false

    @Argument(help: "Task title (without tag prefix).")
    var title: String

    static func shouldLiteralizeTitle(literalFlag: Bool, caller: String?) -> Bool {
        if literalFlag { return true }
        guard let caller else { return false }
        return caller.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "mail-rule"
    }

    /// Neutralizes leading `[tag]` prefixes via `Tags.literal`, also trimming
    /// leading non-space whitespace (such as tabs or newlines) when doing so
    /// would otherwise expose `[tag]` prefixes on a later parse/compose pass.
    static func literalizeTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !Tags.parse(trimmed).tags.isEmpty {
            return Tags.literal(trimmed)
        }
        return Tags.literal(title)
    }

    static func effectiveTitle(_ title: String, literalFlag: Bool, caller: String?) -> String {
        shouldLiteralizeTitle(literalFlag: literalFlag, caller: caller) ? literalizeTitle(title) : title
    }

    func resolvedTitle(caller: String? = CallerGuard.currentCaller) -> String {
        Self.effectiveTitle(title, literalFlag: literalTitle, caller: caller)
    }

    func composedTitle(caller: String? = CallerGuard.currentCaller) -> String {
        Tags.compose(tags: tags, title: resolvedTitle(caller: caller))
    }

    func run() async throws {
        let caller = CallerGuard.currentCaller
        let cleanTitle = resolvedTitle(caller: caller)
        let context = DispatchableGuard.Context.live()
        let composed = Tags.compose(tags: tags, title: cleanTitle)
        if let caller,
           DispatchableGuard.shouldPropose(caller: caller, title: composed, context: context) {
            for tag in tags { try Tags.validate(tag) }
            emit(DispatchableGuard.propose(caller: caller, list: listName, title: composed,
                                           notes: notes, context: context))
            return
        }
        let store = Store()
        try await store.requestAccess()
        let out = try createTask(store: store, listName: listName, title: cleanTitle, tags: tags,
                                 notes: notes, due: due, priority: priority, url: url,
                                 recurrence: recurrence, mirrorNativeTags: !noNativeTags,
                                 auditCommand: "add")
        emit(out)
    }
}

// MARK: - add-batch

struct AddBatch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-batch",
        abstract: "Create several tasks in one call from a JSON array (stdin or --file)."
    )

    @Option(name: .customLong("file"), help: "Read the JSON items array from this file instead of stdin.")
    var file: String?

    @Flag(name: .customLong("no-native-tags"), help: "Skip mirroring tags to native Reminders tags.")
    var noNativeTags = false

    struct Item: Decodable {
        let list: String
        let title: String
        let tags: [String]?
        let notes: String?
        let due: String?
        let priority: String?
        let url: String?
        let recurrence: String?
    }

    struct FailureOut: Codable {
        let index: Int
        let title: String
        let error: String
    }

    struct BatchOut: Codable {
        let created: [TaskOut]
        let failed: [FailureOut]
        /// Items a dispatched agent marked for dispatch, filed as proposals (#66).
        let proposed: [DispatchableGuard.ProposedOut]
    }

    func run() async throws {
        let data: Data
        if let file {
            do {
                data = try Data(contentsOf: URL(fileURLWithPath: file))
            } catch {
                throw AppleTasksError.invalidInput("could not read '\(file)': \(error.localizedDescription)")
            }
        } else {
            data = FileHandle.standardInput.readDataToEndOfFile()
        }
        let items: [Item]
        do {
            items = try JSONDecoder().decode([Item].self, from: data)
        } catch {
            throw AppleTasksError.invalidInput(
                "expected a JSON array of {list, title, tags?, notes?, due?, priority?, url?, recurrence?}: \(error.localizedDescription)")
        }

        let store = Store()
        try await store.requestAccess()

        // Per-item outcomes: one bad date must not sink the rest of the batch.
        var created: [TaskOut] = []
        var failed: [FailureOut] = []
        var proposed: [DispatchableGuard.ProposedOut] = []
        let context = DispatchableGuard.Context.live()
        let caller = CallerGuard.currentCaller
        for (index, item) in items.enumerated() {
            do {
                let cleanTitle = Add.effectiveTitle(item.title, literalFlag: false, caller: caller)
                let composed = Tags.compose(tags: item.tags ?? [], title: cleanTitle)
                if let caller, DispatchableGuard.shouldPropose(caller: caller, title: composed, context: context) {
                    for tag in item.tags ?? [] { try Tags.validate(tag) }
                    proposed.append(DispatchableGuard.propose(
                        caller: caller, list: item.list, title: composed, notes: item.notes, context: context))
                    continue
                }
                var priority: PriorityArg?
                if let raw = item.priority {
                    guard let parsed = PriorityArg(rawValue: raw) else {
                        throw AppleTasksError.invalidInput("priority must be none|low|medium|high, got '\(raw)'")
                    }
                    priority = parsed
                }
                let out = try createTask(store: store, listName: item.list, title: cleanTitle,
                                         tags: item.tags ?? [], notes: item.notes, due: item.due,
                                         priority: priority, url: item.url, recurrence: item.recurrence,
                                         mirrorNativeTags: !noNativeTags, auditCommand: "add-batch")
                created.append(out)
            } catch {
                let message = (error as? AppleTasksError)?.description ?? error.localizedDescription
                failed.append(FailureOut(index: index, title: item.title, error: message))
            }
        }
        emit(BatchOut(created: created, failed: failed, proposed: proposed))
    }
}

// MARK: - update

struct Update: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Update a task's title, tags, notes, due date, priority, or list.")

    @Argument(help: "Task id.")
    var id: String

    @Option(help: "New title (tag prefix is preserved).")
    var title: String?

    @Option(name: .customLong("add-tag"), help: "Add a tag (repeatable).")
    var addTags: [String] = []

    @Option(name: .customLong("remove-tag"), help: "Remove a tag (repeatable, case-insensitive).")
    var removeTags: [String] = []

    @Option(help: "New notes body.")
    var notes: String?

    @Option(name: .customLong("append-notes"),
            help: "Append a paragraph to the notes (keeps the existing body).")
    var appendNotes: String?

    @Option(help: "New due date: yyyy-MM-dd, 'yyyy-MM-dd HH:mm', or ISO8601.")
    var due: String?

    @Flag(name: .customLong("clear-due"), help: "Remove the due date.")
    var clearDue = false

    @Option(help: "none | low | medium | high.")
    var priority: PriorityArg?

    @Option(name: .customLong("list"), help: "Move the task to this list.")
    var listName: String?

    @Option(help: "Set the task URL (use for PR/artifact links).")
    var url: String?

    @Flag(name: .customLong("clear-url"), help: "Remove the task URL.")
    var clearUrl = false

    @Option(help: "Set/replace the repeat rule. \(Recurrence.helpText)")
    var recurrence: String?

    @Flag(name: .customLong("clear-recurrence"), help: "Remove the repeat rule (series stops recurring).")
    var clearRecurrence = false

    @Flag(name: .customLong("no-native-tags"), help: "Skip mirroring added tags to native Reminders tags.")
    var noNativeTags = false

    @Flag(name: .customLong("mirror-tags"),
          help: "Re-apply every [tag] title prefix as a native Reminders hashtag (even when not adding tags).")
    var mirrorNativeTags = false

    @Option(name: .customLong("parent"), help: "Make this task a subtask of the given task id (private ReminderKit helper).")
    var parent: String?

    @Flag(name: .customLong("clear-parent"),
          help: "Detach from the parent task (the task stays in its list; private helper).")
    var clearParent = false

    @Option(name: .customLong("section"),
            help: "Move the task into this section of its list, creating the section if needed (private helper).")
    var section: String?

    @Option(name: .customLong("attach-file"),
            help: "Attach a file (copied into the Reminders store; private helper).")
    var attachFile: String?

    @Option(name: .customLong("attach-url"),
            help: "Attach a URL as a rich attachment (private helper; distinct from --url).")
    var attachUrl: String?

    func run() async throws {
        if parent != nil && clearParent {
            throw AppleTasksError.invalidInput("--parent and --clear-parent are mutually exclusive")
        }
        for tag in addTags { try Tags.validate(tag) }
        let store = Store()
        try await store.requestAccess()
        let reminder = try await store.reminder(id: id)
        let titleBefore = reminder.title ?? ""

        var (tags, cleanTitle) = Tags.parse(reminder.title ?? "")
        if let title { cleanTitle = title }
        let removals = Set(removeTags.map { $0.lowercased() })
        tags.removeAll { removals.contains($0.lowercased()) }
        for tag in addTags where !tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            tags.append(tag)
        }
        let titleAfter = Tags.compose(tags: tags, title: cleanTitle)
        try CallerGuard.enforce(
            DispatchableGuard.updateRefusal(caller: CallerGuard.currentCaller, before: titleBefore,
                                            after: titleAfter, context: .live()),
            command: "update", detail: id)
        reminder.title = titleAfter

        if let notes { reminder.notes = notes }
        if let appendNotes {
            let existing = reminder.notes.map { $0.isEmpty ? "" : $0 + "\n\n" } ?? ""
            reminder.notes = existing + appendNotes
        }
        if clearDue { reminder.dueDateComponents = nil }
        if let due { reminder.dueDateComponents = try Dates.parseDue(due) }
        if clearUrl { reminder.url = nil }
        if let url { reminder.url = URL(string: url) }
        if clearRecurrence || recurrence != nil {
            for rule in reminder.recurrenceRules ?? [] { reminder.removeRecurrenceRule(rule) }
        }
        if let recurrence {
            guard reminder.dueDateComponents != nil || due != nil else {
                throw AppleTasksError.saveFailed("--recurrence requires a due date (set one with --due)")
            }
            reminder.addRecurrenceRule(try Recurrence.parse(recurrence))
        }
        if let priority { reminder.priority = Priority(rawValue: priority.rawValue)!.ekValue }
        if let listName { reminder.calendar = try store.calendar(named: listName) }

        try store.save(reminder)
        var out = TaskOut(reminder)
        // Mirror the full title-tag set (not only newly added ones) so a
        // tag edit in Reminders → update path still paints native hashtags.
        if !noNativeTags && (!addTags.isEmpty || !removeTags.isEmpty || mirrorNativeTags) {
            if !removeTags.isEmpty {
                _ = NativeTags.remove(tags: removeTags, externalId: reminder.calendarItemExternalIdentifier)
            }
            out.nativeTags = NativeTags.mirror(tags: tags, externalId: reminder.calendarItemExternalIdentifier)
        }
        // Subtask relationship (IDEAS #26) via the private helper. Resolve the
        // parent's sync-stable externalId; save the reminder first so its own
        // externalId exists before the helper looks it up.
        if let parent {
            let parentReminder = try await store.reminder(id: parent)
            guard let parentExternalId = parentReminder.calendarItemExternalIdentifier, !parentExternalId.isEmpty else {
                throw AppleTasksError.saveFailed("parent task has no external identifier yet")
            }
            out.subtask = NativeTags.setParent(childExternalId: reminder.calendarItemExternalIdentifier,
                                               parentExternalId: parentExternalId)
        }
        if clearParent {
            out.subtask = NativeTags.clearParent(externalId: reminder.calendarItemExternalIdentifier)
        }
        // Section assignment (IDEAS #26): find-or-create by display name in
        // the task's list, membership merged CRDT-style by remindd.
        if let section {
            out.sectionApplied = NativeTags.setSection(
                externalId: reminder.calendarItemExternalIdentifier, name: section)
        }
        if attachFile != nil || attachUrl != nil {
            let absoluteFile = attachFile.map { NSString(string: $0).expandingTildeInPath }
            if let absoluteFile, !FileManager.default.fileExists(atPath: absoluteFile) {
                throw AppleTasksError.invalidInput("attach-file not found: \(absoluteFile)")
            }
            out.attached = NativeTags.attach(externalId: reminder.calendarItemExternalIdentifier,
                                             file: absoluteFile, url: attachUrl)
        }
        AuditDB.shared.record(command: "update", taskId: out.id, list: out.list, detail: out.rawTitle)
        emit(out)
    }
}

// MARK: - remirror-tags

struct RemirrorTags: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remirror-tags",
        abstract: "Reconcile native Reminders hashtags with the [tag] title prefixes: add missing, drop duplicates, and prune stale claim chips (#dispatched…/#failed…) the title no longer carries. Never removes other native tags.",
        discussion: "Use --dry-run to list what would change; the private helper is required."
    )

    @Flag(name: .customLong("dry-run"), help: "Report native hashtags and the planned adds/removals without writing.")
    var dryRun = false

    @Option(name: .customLong("list"), help: "Only tasks in this Reminders list.")
    var listName: String?

    @Option(name: [.customShort("t"), .customLong("tag")], help: "Require this title tag (repeatable; AND).")
    var tags: [String] = []

    @Option(help: "open | completed | all (default: open).")
    var status: StatusFilter = .open

    @Option(help: "Single task id (internal or external).")
    var id: String?

    struct Report: Codable {
        let id: String
        let externalId: String?
        let rawTitle: String
        let tags: [String]
        /// Native hashtag names before the reconcile (duplicates included).
        let nativeBefore: [String]?
        /// Stale claim chips the title no longer carries, removed (or would be).
        let pruned: [String]
        let duplicatesRemoved: Int?
        let added: Int?
        let nativeTags: Bool?
        let note: String?
    }

    /// Reminders stores "dispatched:mbp" as "dispatchedmbp"; compare in that form.
    private static func storedForm(_ tag: String) -> String {
        tag.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
    }

    /// Native claim chips (any host) whose title counterpart is gone.
    static func staleClaimChips(native: [String], titleTags: [String]) -> [String] {
        let present = Set(titleTags.map(storedForm))
        var seen = Set<String>()
        return native.filter { name in
            let l = name.lowercased()
            guard l.hasPrefix("dispatched") || l.hasPrefix("failed") else { return false }
            guard !present.contains(storedForm(name)) else { return false }
            return seen.insert(l).inserted
        }
    }

    func run() async throws {
        guard NativeTags.helperURL != nil else {
            throw AppleTasksError.saveFailed(
                "apple-tasks-private helper missing next to the CLI (run: make helper)")
        }
        let store = Store()
        try await store.requestAccess()

        var reminders: [EKReminder]
        if let id {
            reminders = [try await store.reminder(id: id)]
        } else {
            let calendars = try listName.map { [try store.calendar(named: $0)] }
            reminders = await store.reminders(in: calendars)
            switch status {
            case .open: reminders = reminders.filter { !$0.isCompleted }
            case .completed: reminders = reminders.filter { $0.isCompleted }
            case .all: break
            }
            if !tags.isEmpty {
                let wanted = Set(tags.map { $0.lowercased() })
                reminders = reminders.filter {
                    wanted.isSubset(of: Tags.parse($0.title ?? "").tags.map { $0.lowercased() })
                }
            }
        }

        let externalIds = reminders.compactMap(\.calendarItemExternalIdentifier)
        let nativeByExt = NativeTags.hashtags(externalIds: externalIds) ?? [:]

        var reports: [Report] = []
        for reminder in reminders {
            let parsed = Tags.parse(reminder.title ?? "")
            let ext = reminder.calendarItemExternalIdentifier
            let native = ext.flatMap { nativeByExt[$0] }
            let stale = Self.staleClaimChips(native: native ?? [], titleTags: parsed.tags)
            let dupes = (native?.count ?? 0) - Set((native ?? []).map { $0.lowercased() }).count
            let missing = parsed.tags.filter { tag in
                !(native ?? []).contains { Self.storedForm($0) == Self.storedForm(tag) }
            }
            // Nothing to paint and nothing to clean: leave it alone.
            guard !parsed.tags.isEmpty || !stale.isEmpty || dupes > 0 else {
                reports.append(Report(
                    id: reminder.calendarItemIdentifier, externalId: ext,
                    rawTitle: reminder.title ?? "", tags: [], nativeBefore: native,
                    pruned: [], duplicatesRemoved: nil, added: nil, nativeTags: nil,
                    note: "skipped: no [tag] prefixes"))
                continue
            }
            if dryRun {
                reports.append(Report(
                    id: reminder.calendarItemIdentifier, externalId: ext,
                    rawTitle: reminder.title ?? "", tags: parsed.tags, nativeBefore: native,
                    pruned: stale, duplicatesRemoved: dupes, added: missing.count, nativeTags: nil,
                    note: "dry-run: would add \(missing.count), prune \(stale.count), dedupe \(dupes)"))
                continue
            }
            let result = NativeTags.reconcile(externalId: ext, ensure: parsed.tags, remove: stale)
            let ok = result != nil
            reports.append(Report(
                id: reminder.calendarItemIdentifier, externalId: ext,
                rawTitle: reminder.title ?? "", tags: parsed.tags, nativeBefore: native,
                pruned: stale, duplicatesRemoved: result?.removed, added: result?.tagged, nativeTags: ok,
                note: ok ? nil : "reconcile failed (see stderr)"))
            AuditDB.shared.record(command: "remirror-tags",
                                  taskId: ext ?? reminder.calendarItemIdentifier,
                                  list: reminder.calendar?.title,
                                  detail: parsed.tags.joined(separator: ",")
                                      + (stale.isEmpty ? "" : " -\(stale.joined(separator: ","))")
                                      + (result.map { " removed=\($0.removed)" } ?? ""),
                                  result: ok ? "ok" : "failed")
        }
        emit(reports)
    }
}

// MARK: - complete / uncomplete / delete

struct Complete: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Mark a task completed.")

    @Argument(help: "Task id.")
    var id: String

    func run() async throws {
        let store = Store()
        try await store.requestAccess()
        let reminder = try await store.reminder(id: id)
        let caller = AuditDB.caller
        let recurring = reminder.hasRecurrenceRules
        let running = AuditDB.shared.runningDispatch(taskId: id)
        let alreadyRolled = running.map {
            AuditDB.shared.getState(AgentRecurringComplete.rolledKey($0.id)) != nil
        } ?? false
        if AgentRecurringComplete.decision(
            caller: caller,
            hasRecurrence: recurring,
            alreadyRolled: alreadyRolled
        ) == .ignore {
            var out = TaskOut(reminder)
            out.recurred = false
            AuditDB.shared.record(
                command: "complete", taskId: out.id, list: out.list,
                detail: "noop: recurring complete already rolled ledger #\(running?.id ?? 0)",
                result: "noop")
            emit(out)
            return
        }
        reminder.isCompleted = true
        try store.save(reminder)

        // Recurring reminder: EventKit archives the done occurrence as a new
        // item and reuses THIS object (same externalId, same title) as the
        // next occurrence — verified empirically 2026-07-13. The regenerated
        // occurrence must present as fresh dispatchable work, so shed the
        // lifecycle tags the finished run left behind (IDEAS #36).
        var out: TaskOut
        if !reminder.isCompleted, reminder.hasRecurrenceRules {
            let parsed = Tags.parse(reminder.title ?? "")
            // Any host's claim tags ([dispatched]/[dispatched:mbp]/[failed:x])
            // are shed — the rolled occurrence is fresh work for whoever
            // picks it up next (IDEAS #13).
            let isLifecycle = { ClaimTags.isDispatched($0) || ClaimTags.isFailed($0) }
            if parsed.tags.contains(where: isLifecycle) {
                let shed = parsed.tags.filter(isLifecycle)
                let tags = parsed.tags.filter { !isLifecycle($0) }
                reminder.title = Tags.compose(tags: tags, title: parsed.title)
                try store.save(reminder)
                // The rolled occurrence keeps the native hashtags of the
                // finished run unless we remove them too — this is how
                // #dispatched… chips piled up on weekly tasks.
                _ = NativeTags.remove(tags: shed, externalId: reminder.calendarItemExternalIdentifier)
            }
            out = TaskOut(reminder)
            out.recurred = true
        } else {
            out = TaskOut(reminder)
        }
        if let running, recurring, caller.hasPrefix("agent:") {
            let due = AuditDB.shared.occurrenceDue(id: Int64(running.id)) ?? "rolled"
            _ = AuditDB.shared.setState(AgentRecurringComplete.rolledKey(running.id), due)
        }
        AuditDB.shared.record(command: "complete", taskId: out.id, list: out.list, detail: out.rawTitle)
        emit(out)
    }
}

struct Uncomplete: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Mark a completed task open again.")

    @Argument(help: "Task id.")
    var id: String

    func run() async throws {
        let store = Store()
        try await store.requestAccess()
        let reminder = try await store.reminder(id: id)
        reminder.isCompleted = false
        try store.save(reminder)
        let out = TaskOut(reminder)
        AuditDB.shared.record(command: "uncomplete", taskId: out.id, list: out.list, detail: out.rawTitle)
        emit(out)
    }
}

struct Delete: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Delete a task.")

    @Argument(help: "Task id.")
    var id: String

    func run() async throws {
        let store = Store()
        try await store.requestAccess()
        let reminder = try await store.reminder(id: id)
        let out = TaskOut(reminder)
        do {
            try store.ek.remove(reminder, commit: true)
        } catch {
            throw AppleTasksError.saveFailed(error.localizedDescription)
        }
        AuditDB.shared.record(command: "delete", taskId: out.id, list: out.list, detail: out.rawTitle)
        emit(["deleted": id])
    }
}

// MARK: - lists

struct Lists: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show Reminders lists (plans), or create one.",
        subcommands: [ListsAdd.self]
    )

    func run() async throws {
        let store = Store()
        try await store.requestAccess()
        let lists = store.ek.calendars(for: .reminder)
            .map { ListOut(id: $0.calendarIdentifier, name: $0.title) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        emit(lists)
    }
}

struct ListsAdd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Create a new Reminders list (plan)."
    )

    @Argument(help: "Name for the new list.")
    var name: String

    func run() async throws {
        let store = Store()
        try await store.requestAccess()

        let calendar = EKCalendar(for: .reminder, eventStore: store.ek)
        calendar.title = name
        guard let source = store.ek.defaultCalendarForNewReminders()?.source
            ?? store.ek.sources.first(where: { $0.sourceType == .calDAV })
            ?? store.ek.sources.first(where: { $0.sourceType == .local })
        else {
            throw AppleTasksError.noSource
        }
        calendar.source = source
        do {
            try store.ek.saveCalendar(calendar, commit: true)
        } catch {
            throw AppleTasksError.saveFailed(error.localizedDescription)
        }
        AuditDB.shared.record(command: "lists add", list: calendar.title)
        emit(ListOut(id: calendar.calendarIdentifier, name: calendar.title))
    }
}
