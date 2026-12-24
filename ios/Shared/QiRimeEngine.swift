import Foundation

struct QiCandidate: Equatable {
    var text: String
    var comment: String
}

struct QiRimeSnapshot: Equatable {
    var committed: String
    var preedit: String
    var candidates: [QiCandidate]
    var highlightedIndex: Int
    var isComposing: Bool
    var schema: QiScheme
    var asciiMode: Bool
    /// 候选还没读完：横向候选栏或展开面板滚到末端时调用 loadMoreCandidates 续读。
    var hasMoreCandidates = false
}

// C1, C2: iOS 键盘扩展直接调用 librime C API，加载随应用打包的雾凇词库与 qi_switch.lua。
final class QiRimeEngine {
    static let shared = QiRimeEngine()

    private let api: UnsafeMutablePointer<RimeApi>
    private var started = false
    private var session: RimeSessionId = 0

    // 候选按需分页：首屏读 40 项，滚到末端再按批续读；索引始终是 Rime 候选列表的全局 0 基索引。
    static let firstCandidateBatch = 40
    private var candidateLimit = QiRimeEngine.firstCandidateBatch
    /// 当前分页对应的组合串与方案；任何一项变化都回到首屏，绝不把旧组合串的分页带到新组合串。
    private var pagedKey = ""

    private init() {
        api = rime_get_api()!
    }

    func startIfNeeded() {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        guard !started else {
            ensureSession()
            return
        }
        QiStore.prepareRimeData()
        guard let sharedURL = QiStore.sharedSupportDir else { return }
        start(sharedURL: sharedURL, userURL: QiStore.rimeUserDir)
    }

    func start(sharedURL: URL, userURL: URL) {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        guard !started else {
            ensureSession()
            return
        }
        let prebuiltURL = sharedURL.appendingPathComponent("build")
        let stagingURL = userURL.appendingPathComponent("build")
        try? FileManager.default.createDirectory(at: stagingURL, withIntermediateDirectories: true)

        // 预编译词库会跳过首次部署。先提供安装 ID，让 librime 首次同步就从
        // installation.yaml 推导出用户目录下的 sync/，避免使用进程相对路径。
        let installation = userURL.appendingPathComponent("installation.yaml")
        if !FileManager.default.fileExists(atPath: installation.path) {
            let yaml = "installation_id: \(UUID().uuidString.lowercased())\n"
            try? Data(yaml.utf8).write(to: installation, options: .withoutOverwriting)
        }

        var traits = RimeTraits()
        traits.data_size = Int32(MemoryLayout<RimeTraits>.size - MemoryLayout<Int32>.size)
        traits.min_log_level = 2

        let sharedPath = strdup(sharedURL.path)
        let userPath = strdup(userURL.path)
        let prebuiltPath = strdup(prebuiltURL.path)
        let stagingPath = strdup(stagingURL.path)
        let distName = strdup("一炁输入法")
        let distCode = strdup("YiQi")
        let distVer = strdup(QiUpdater.current)
        let appName = strdup("rime.yiqi")
        defer {
            free(sharedPath); free(userPath); free(prebuiltPath); free(stagingPath)
            free(distName); free(distCode); free(distVer); free(appName)
        }

        traits.shared_data_dir = UnsafePointer(sharedPath)
        traits.user_data_dir = UnsafePointer(userPath)
        traits.prebuilt_data_dir = UnsafePointer(prebuiltPath)
        traits.staging_dir = UnsafePointer(stagingPath)
        traits.distribution_name = UnsafePointer(distName)
        traits.distribution_code_name = UnsafePointer(distCode)
        traits.distribution_version = UnsafePointer(distVer)
        traits.app_name = UnsafePointer(appName)

        api.pointee.setup(&traits)
        api.pointee.initialize(&traits)
        let prebuiltSchema = prebuiltURL.appendingPathComponent("rime_frost_double_pinyin_flypy.schema.yaml")
        let stagedSchema = stagingURL.appendingPathComponent("rime_frost_double_pinyin_flypy.schema.yaml")
        if !FileManager.default.fileExists(atPath: prebuiltSchema.path) &&
            !FileManager.default.fileExists(atPath: stagedSchema.path) {
            _ = api.pointee.start_maintenance(0)
            api.pointee.join_maintenance_thread()
        }
        started = true
        ensureSession()
        syncSchemaFromStore()
        // F21：引擎就绪后在后台低优先级探测本机缺字形；键盘扩展里只扫约 421 字的主清单
        GlyphProbe.startForCurrentProcess()
    }

    // C9: 请 Rime 做一次「同步用户资料」：导出本机词库快照，并合并 sync/ 下其他设备的快照。
    // 正在输入时不做（会重启引擎）；返回 false 表示稍后再试。
    func syncUserData() -> Bool {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        guard FileManager.default.fileExists(atPath: QiStore.rimeUserDir.appendingPathComponent("rime_frost.userdb").path),
              started, session != 0, api.pointee.find_session(session) != 0,
              api.pointee.is_maintenance_mode() == 0 else { return false }
        var status = RimeStatus()
        status.data_size = Int32(MemoryLayout<RimeStatus>.size - MemoryLayout<Int32>.size)
        guard api.pointee.get_status(session, &status) != 0 else { return false }
        let composing = status.is_composing != 0
        _ = api.pointee.free_status(&status)
        guard !composing, api.pointee.get_input(session)?.pointee == 0,
              !QiEngineAccess.visibility.withLock({ QiEngineAccess.visible }) else { return false }
        _ = api.pointee.destroy_session(session)
        api.pointee.finalize()
        started = false
        session = 0
        api.pointee.deployer_initialize(nil)
        // sync_user_data 仅确认启动。join 后才能读取 librime 工作线程给出的最终结果。
        let result = MaintenanceResult()
        api.pointee.set_notification_handler({ context, _, type, value in
            guard let context, let type, let value, String(cString: type) == "deploy" else { return }
            let result = Unmanaged<MaintenanceResult>.fromOpaque(context).takeUnretainedValue()
            result.success = String(cString: value) == "success"
        }, Unmanaged.passUnretained(result).toOpaque())
        let ok = api.pointee.sync_user_data() != 0
        api.pointee.join_maintenance_thread()
        api.pointee.set_notification_handler(nil, nil)
        api.pointee.finalize()
        startIfNeeded()
        return ok && result.success
    }

    private final class MaintenanceResult { var success = false }

    private func ensureSession() {
        if session == 0 || api.pointee.find_session(session) == 0 {
            session = api.pointee.create_session()
        }
    }

    func syncSchemaFromStore() {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        guard started else { return }
        ensureSession()
        let want = QiStore.scheme
        if currentSchema() != want {
            _ = want.rawValue.withCString { api.pointee.select_schema(session, $0) }
        }
    }

    func currentSchema() -> QiScheme {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        guard started, session != 0 else { return QiStore.scheme }
        var status = RimeStatus()
        status.data_size = Int32(MemoryLayout<RimeStatus>.size - MemoryLayout<Int32>.size)
        defer { _ = api.pointee.free_status(&status) }
        if api.pointee.get_status(session, &status) != 0, let ptr = status.schema_id {
            let id = String(cString: ptr)
            if let sc = QiScheme(rawValue: id) { return sc }
        }
        return QiStore.scheme
    }

    var asciiMode: Bool {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        guard started, session != 0 else { return false }
        return api.pointee.get_option(session, "ascii_mode") != 0
    }

    @discardableResult
    func toggleAsciiMode() -> QiRimeSnapshot {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        startIfNeeded()
        resetCandidatePaging()
        api.pointee.set_option(session, "ascii_mode", asciiMode ? 0 : 1)
        return snapshot(committed: "")
    }

    // C2: 切换小鹤双拼 / 全拼，保留正在输入的拼音按新方式重新解读。
    @discardableResult
    func switchScheme(_ target: QiScheme) -> QiRimeSnapshot {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        startIfNeeded()
        resetCandidatePaging()
        QiStore.requestScheme(target)
        let prevInput = api.pointee.get_input(session).map { String(cString: $0) } ?? ""
        _ = target.rawValue.withCString { api.pointee.select_schema(session, $0) }
        if !prevInput.isEmpty {
            _ = prevInput.withCString { api.pointee.set_input(session, $0) }
        }
        return snapshot(committed: "")
    }

    func processKey(code: Int32, mask: Int32 = 0) -> (handled: Bool, snapshot: QiRimeSnapshot) {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        startIfNeeded()
        resetCandidatePaging()
        let handled = api.pointee.process_key(session, code, mask) != 0
        let committed = consumeCommit()
        return (handled, snapshot(committed: committed))
    }

    func selectCandidate(at index: Int) -> QiRimeSnapshot {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        startIfNeeded()
        // select_candidate 用全局索引；分页续读时 Rime 已备好这些候选，选第 74 位也能准确上屏
        _ = api.pointee.select_candidate(session, index)
        resetCandidatePaging()
        let committed = consumeCommit()
        return snapshot(committed: committed)
    }

    func commitComposition() -> QiRimeSnapshot {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        startIfNeeded()
        resetCandidatePaging()
        _ = api.pointee.commit_composition(session)
        let committed = consumeCommit()
        return snapshot(committed: committed)
    }

    func clearComposition() -> QiRimeSnapshot {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        startIfNeeded()
        resetCandidatePaging()
        api.pointee.clear_composition(session)
        return snapshot(committed: "")
    }

    /// 在当前组合串上多读一批候选（默认 60 项），已显示的候选与索引保持不变。
    func loadMoreCandidates(batchSize: Int = 60) -> QiRimeSnapshot {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        guard started, session != 0 else { return snapshot() }
        if pagedKey == currentPagingKey() {
            candidateLimit += max(1, batchSize)
        }
        return snapshot()
    }

    private func resetCandidatePaging() {
        candidateLimit = Self.firstCandidateBatch
        pagedKey = ""
    }

    private func currentPagingKey() -> String {
        let input = api.pointee.get_input(session).map { String(cString: $0) } ?? ""
        return input.isEmpty ? "" : "\(currentSchema().rawValue)\u{1}\(input)"
    }

    private func consumeCommit() -> String {
        var commit = RimeCommit()
        commit.data_size = Int32(MemoryLayout<RimeCommit>.size - MemoryLayout<Int32>.size)
        defer { _ = api.pointee.free_commit(&commit) }
        if api.pointee.get_commit(session, &commit) != 0, let text = commit.text {
            return String(cString: text)
        }
        return ""
    }

    func snapshot(committed: String = "") -> QiRimeSnapshot {
        QiEngineAccess.engine.lock()
        defer { QiEngineAccess.engine.unlock() }
        guard started, session != 0 else {
            return QiRimeSnapshot(committed: committed, preedit: "", candidates: [],
                                  highlightedIndex: 0, isComposing: false,
                                  schema: QiStore.scheme, asciiMode: false)
        }
        var ctx = RimeContext()
        ctx.data_size = Int32(MemoryLayout<RimeContext>.size - MemoryLayout<Int32>.size)
        defer { _ = api.pointee.free_context(&ctx) }

        var preedit = ""
        var highlighted = 0
        var cands: [QiCandidate] = []

        if api.pointee.get_context(session, &ctx) != 0 {
            if let p = ctx.composition.preedit {
                preedit = String(cString: p)
            }
            highlighted = Int(ctx.menu.highlighted_candidate_index)
        }

        // 读取当前分页上限内的候选，供横向滑动与展开面板使用；多读一项用于判断后面是否还有。
        let key = currentPagingKey()
        if key != pagedKey {
            pagedKey = key
            candidateLimit = Self.firstCandidateBatch
        }
        var more = false
        var iter = RimeCandidateListIterator()
        if api.pointee.candidate_list_begin(session, &iter) != 0 {
            defer { api.pointee.candidate_list_end(&iter) }
            while api.pointee.candidate_list_next(&iter) != 0 {
                if cands.count >= candidateLimit {
                    more = true
                    break
                }
                // 空文本候选也占一个全局索引，用空串占位以保证点选索引与 Rime 一致
                let text = iter.candidate.text.map { String(cString: $0) } ?? ""
                let comment = iter.candidate.comment.map { String(cString: $0) } ?? ""
                cands.append(QiCandidate(text: text, comment: comment))
            }
        }

        return QiRimeSnapshot(
            committed: committed,
            preedit: preedit,
            candidates: cands,
            highlightedIndex: highlighted,
            isComposing: !preedit.isEmpty || !cands.isEmpty,
            schema: currentSchema(),
            asciiMode: asciiMode,
            hasMoreCandidates: more
        )
    }
}
