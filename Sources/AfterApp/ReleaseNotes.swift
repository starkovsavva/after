import Foundation
import AfterCore

enum ReleaseChangeKind: String, CaseIterable, Sendable {
    case added, changed, fixed
}

struct ReleaseChange: Identifiable, Equatable, Sendable {
    let id: String
    let kind: ReleaseChangeKind
    let textKey: String
}

struct ReleaseFeatureUpdate: Identifiable, Equatable, Sendable {
    let id: String
    let titleKey: String
    let icon: String
    let requiredFeature: AppFeature?
    let settingsSection: String
    let isNewFeature: Bool
    let changes: [ReleaseChange]
}

enum ReleaseFeatureGroup: String, CaseIterable, Identifiable, Sendable {
    case new, used, other, disabled
    var id: String { rawValue }
    var titleKey: String {
        switch self {
        case .new: "Новые возможности"
        case .used: "Вы используете"
        case .other: "Другие изменения"
        case .disabled: "Пока не включены"
        }
    }
}

struct ReleaseFeatureSection: Identifiable, Equatable, Sendable {
    let group: ReleaseFeatureGroup
    let updates: [ReleaseFeatureUpdate]
    var id: ReleaseFeatureGroup { group }
}

/// Numeric public versions only. A legacy guide label never proves an exact
/// previous application version; the controller keeps that distinction.
struct ReleaseVersion: Comparable, Sendable {
    let components: [Int]
    init?(_ value: String) {
        let pieces = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(pieces.count), value.utf8.count <= 24,
              pieces.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              pieces.allSatisfy({ $0.count <= 4 }) else { return nil }
        let numbers = pieces.compactMap { Int($0) }
        guard numbers.count == pieces.count else { return nil }
        components = numbers + Array(repeating: 0, count: 4 - numbers.count)
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.components.lexicographicallyPrecedes(rhs.components) }
}

enum ReleaseNotesCatalog {
    private struct Entry {
        let version: String
        let updates: [ReleaseFeatureUpdate]
    }
    private static func update(_ id: String, _ title: String, _ icon: String, _ settings: String,
                               feature: AppFeature? = nil, new: Bool = false,
                               _ changes: [(String, ReleaseChangeKind, String)]) -> ReleaseFeatureUpdate {
        ReleaseFeatureUpdate(id: id, titleKey: title, icon: icon, requiredFeature: feature, settingsSection: settings,
                             isNewFeature: new, changes: changes.map { ReleaseChange(id: $0.0, kind: $0.1, textKey: $0.2) })
    }
    // Historical entries follow docs/releases exactly; current notes describe
    // the fixes included in this build, without inferring unavailable telemetry.
    private static let entries: [Entry] = [
        Entry(version: "0.17.6.2", updates: [
            update("summary", "Конспект", "text.alignleft", "ai", [
                ("summary.profile-unicode", .fixed, "Русский текст и другие Unicode-символы в контексте больше не вызывают ложную ошибку сохранённого профиля. Повторный запуск использует текущие настройки.")]),
            update("assistant", "Помощник", "mic", "features", feature: .assistant, [
                ("assistant.profile-unicode", .fixed, "Голосовые поручения с русским контекстом больше не отклоняются из-за изменения символов при передаче настроек.")]),
            update("recording", "Запись встречи", "record.circle", "record", [
                ("recording.cancel-start", .fixed, "Отмена начала записи и выход из приложения не ждут ответа на запрос доступа к микрофону. Поздний ответ не запускает отменённую запись."),
                ("recording.session-identity", .fixed, "Ошибка от предыдущей записи больше не прерывает новую сессию.")]),
            update("queue", "Фоновые задачи", "list.bullet.rectangle", "ai", [
                ("queue.chatgpt-pause", .fixed, "Пауза после лимита ChatGPT сохраняется при перезапуске. Продолжить эту очередь можно только после вашего подтверждения.")])
        ]),
        Entry(version: "0.17.6.3", updates: [
            update("appearance", "Оформление After", "paintpalette", "appearance", [
                ("appearance.icon", .changed, "Новый знак After используется в Dock, Finder, строке меню и на странице возврата после входа в ChatGPT.")])
        ]),
        Entry(version: "0.17.6.4", updates: [
            update("recording", "Запись встречи", "record.circle", "record", [
                ("recording.video-pool", .fixed, "Видео больше не останавливается на первом кадре, даже когда экран меняется редко. Сохраняются цвета и полная длительность записи."),
                ("recording.permissions", .changed, "Подсказки помогают восстановить доступ к записи экрана, если macOS его отклонила.")])
        ]),
        Entry(version: "0.17.6.5", updates: [
            update("whats-new", "Изменения для вас", "sparkles", "updates", new: true, [
                ("whats-new.personal", .added, "Изменения сгруппированы по используемым, новым и отключённым возможностям. У каждой есть переход в настройки и отдельная отметка прочтения.")]),
            update("recording", "Запись встречи", "record.circle", "record", [
                ("recording.microphone-route", .added, "При смене устройства запись пытается подключить системный микрофон заново. Пока микрофон недоступен, сохраняется тишина."),
                ("recording.audio-clock", .fixed, "Исправлены сдвиги и сокращение звука при переключении микрофона, смене частоты и числа каналов, а также паузах.")]),
            update("sources", "Источники конспекта", "quote.bubble", "ai", [
                ("sources.performance", .fixed, "Окно источников открывается быстрее на длинных встречах. Цитаты подгружаются по мере просмотра."),
                ("sources.freshness", .fixed, "Устаревшие ссылки закрываются при изменении исходных данных. Повторное открытие и переименование участников сохраняют корректную навигацию.")]),
            update("calendar", "Календарь", "calendar", "features", feature: .calendar, [
                ("calendar.unsaved-draft", .fixed, "Черновик события защищён от потери при обновлении приложения. Повторное подключение календаря не перезаписывает несохранённые изменения.")]),
            update("trash", "Корзина", "trash", "data", [
                ("trash.retry", .fixed, "Повтор завершённой операции с Корзиной учитывает сохранённый результат и не меняет уже восстановленные данные.")]),
            update("import", "Импорт аудио и видео", "arrow.down.doc", "data", [
                ("import.audio-quality", .fixed, "Прослушивание готовится из исходной аудиодорожки отдельно от копии для распознавания. Готовый файл появляется только после завершения подготовки.")]),
            update("appearance", "Оформление After", "paintpalette", "appearance", [
                ("appearance.brand", .changed, "Название After едино для русского и английского интерфейса, настроек macOS и новых установочных пакетов. Библиотека и подключения сохраняются.")])
        ]),
        Entry(version: "0.18.0", updates: [
            update("knowledgeBase", "База знаний", "books.vertical", "features", feature: .knowledgeBase, new: true, [
                ("knowledge.topics", .added, "Встречи и заметки собраны по темам. Открывайте исходные материалы, сохраняйте подборки и добавляйте свои связи; предложения не меняют оригиналы."),
                ("knowledge.layout", .fixed, "Темы и сохранённые подборки доступны прокруткой даже в небольшом окне.")]),
            update("semanticSearch", "Смысловой поиск", "sparkle.magnifyingglass", "semantic", feature: .semanticSearch, [
                ("semantic.managed", .added, "Встроенная модель After находит материалы по смыслу на этом Mac. Подготовьте её в настройках: отдельный сервер и API-ключ не нужны, загрузка занимает около 810 МБ."),
                ("semantic.status", .fixed, "Поиск объясняет, когда смысловая модель выключена или недоступна. Подготовка модели больше не удерживает вас в настройках.")]),
            update("assistant", "Помощник", "mic", "features", feature: .assistant, [
                ("assistant.library-read", .added, "Просите найти материал, открыть найденную заметку или встречу и показать последние задачи. Ответы по библиотеке содержат переходы к источникам.")]),
            update("tasks", "Задачи и агенты", "checklist", "integrations", feature: .tasks, [
                ("agents.snapshots", .added, "Передайте агенту проверенную копию задачи и выбранных заметок на 24 часа. Перед подтверждением видно всё содержимое; доступ можно отозвать отдельно."),
                ("agents.history", .added, "Отчёты агента, источники и артефакты сохраняются в истории. У отчёта видно, по какому снимку он подготовлен; новую копию нужно подтвердить снова.")]),
            update("recording", "Запись встречи", "record.circle", "record", [
                ("recording.unprocessed-playback", .fixed, "Сохранённую аудиозапись можно прослушать и экспортировать до распознавания. Статус текущей записи больше не появляется у другой выбранной встречи.")]),
            update("appearance", "Оформление After", "paintpalette", "general", [
                ("appearance.live-language", .fixed, "Переключение языка обновляет системные подписи и даты без потери черновиков. Название After используется и для процессов приложения.")])
        ]),
        Entry(version: "0.18.1", updates: [
            update("knowledgeBase", "База знаний", "books.vertical", "features", feature: .knowledgeBase, [
                ("knowledge.materials-layout", .changed, "Заметки и встречи видны в разделе «Материалы», даже если для них ещё нет связей. Даты помогают различать одинаковые названия; в пустой библиотеке можно сразу создать заметку или начать запись."),
                ("knowledge.navigation-cancel", .fixed, "Запоздалая проверка источника больше не открывает его после смены папки, поискового запроса или ухода из базы знаний."),
                ("knowledge.history-refresh", .fixed, "История базы знаний показывает актуальный результат после применения или отмены изменений, даже если предыдущее обновление списка ещё не завершилось.")]),
            update("queue", "Фоновые задачи", "list.bullet.rectangle", "ai", [
                ("queue.cancellation-races", .fixed, "Устранены гонки при отмене и повторном запуске обработки. Завершение отменённой задачи не затрагивает новый запуск.")]),
            update("summary", "Конспект", "text.alignleft", "ai", [
                ("summary.connection-routing", .fixed, "Обработка использует выбранные для операции подключение и настройки папки. Ошибка доступа к сохранённому ключу показывается до запроса к провайдеру.")]),
            update("transcription", "Распознавание речи", "waveform", "speech", [
                ("transcription.save-integrity", .fixed, "При ошибке сохранения повторного распознавания прежние транскрипт и конспект сохраняются. Устаревший конспект не показывается рядом с новым транскриптом.")])
        ]),
        Entry(version: "0.18.2", updates: [
            update("appearance", "Оформление After", "paintpalette", "appearance", [
                ("appearance.soft-controls", .changed, "Кнопки и селекторы оформлены в едином стиле. Короткие значения больше не растягиваются на всю панель, а длинные списки можно быстро сузить поиском."),
                ("appearance.settings-layout", .fixed, "Улучшены отступы, переносы фильтров и отображение сообщений в настройках при крупном тексте.")]),
            update("knowledgeBase", "База знаний", "books.vertical", "features", feature: .knowledgeBase, [
                ("knowledge.collection-picker", .changed, "Выбирать заметки для подборки удобнее по карточкам с текстом, папкой и датой. Выбор сохраняется при поиске и смене фильтра; заметку можно прочитать целиком перед добавлением."),
                ("knowledge.collection-save", .fixed, "Если подборку не удалось сохранить, окно остаётся открытым, а название и выбранные заметки сохраняются для повторной попытки."),
                ("knowledge.live-status-language", .fixed, "Служебные статусы пересборки базы знаний обновляют язык вместе с интерфейсом, сохраняя предложение и введённые инструкции.")]),
            update("tasks", "Задачи и агенты", "checklist", "integrations", feature: .tasks, [
                ("tasks.board-pointer-move", .fixed, "Карточки задач можно переносить между колонками левой кнопкой мыши. Доска прокручивается у края окна и сохраняет новый статус после переноса.")])
        ]),
        Entry(version: "0.18.3", updates: [
            update("notes", "Заметки", "note.text", "notes", [
                ("notes.material-filters", .changed, "В панели «Фильтры» можно сочетать происхождение, тему и тип заметки. Два варианта происхождения: «Создано мной» и «Создано ИИ». Импорт входит в «Создано мной». Условия сохраняются между запусками и удаляются по одному."),
                ("notes.topic-editor-continuity", .fixed, "Обновление тем больше не прерывает ввод: сохраняются текст, фокус и отмена правок. При конфликте сохранения черновик остаётся в редакторе."),
                ("notes.copy-origin", .fixed, "Сохранение копии больше не помечает заметку ИИ как созданную вручную.")]),
            update("cards", "Карточки", "rectangle.on.rectangle", "ai", feature: .cards, [
                ("cards.material-filters", .changed, "Фильтры по происхождению, типу и теме источника работают вместе с поиском, колодой и режимом повторения. Условия можно удалять по одному; выбор сохраняется."),
                ("cards.origin-history", .fixed, "При редактировании и восстановлении сохраняется происхождение карточек. Фильтры не меняют историю и расписание повторения.")]),
            update("appearance", "Оформление After", "paintpalette", "appearance", [
                ("appearance.search-fields", .changed, "Поля поиска во всех разделах оформлены спокойнее: мягкий фон без яркой рамки, высота от 36 pt и ширина, которая подстраивается под окно.")])
        ]),
        Entry(version: "0.19.0", updates: [
            update("knowledgeBase", "База знаний", "books.vertical", "features", feature: .knowledgeBase, [
                ("knowledge.graph", .added, "На графе видны связи между заметками и встречами. Нажмите на узел, чтобы открыть материал. Можно проверить предложенные моделью связи и отменить последнюю правку ИИ."),
                ("knowledge.collections-workspace", .changed, "Выбирайте подборку в списке слева. Справа видны её заметки. В разделе «Предложения» можно раскрыть тему, открыть источники и сохранить группу заметок."),
                ("knowledge.jarvis-find", .changed, "Открывайте Джарвиса по ⌘K, чтобы искать заметки и встречи и переходить к нужному материалу.")]),
            update("assistant", "Джарвис", "sparkle", "features", feature: .assistant, [
                ("assistant.library-answers", .added, "Джарвис отвечает по материалам базы знаний в компактной панели со ссылками на заметки и реплики встреч.")]),
            update("projects", "Проекты и люди", "folder", "features", [
                ("projects.meeting-brief", .added, "Перед созвоном откройте бриф проекта с последними решениями, открытыми задачами и заметками к встречам.")]),
            update("cards", "Карточки", "rectangle.on.rectangle", "ai", feature: .cards, [
                ("cards.example-stays-open", .fixed, "После запроса примера ответ остаётся раскрытым. Переход к следующей карточке происходит после оценки.")])
        ]),
        Entry(version: "0.20.0", updates: [
            update("projects", "Проекты и люди", "folder", "features", [
                ("projects.shared-history", .changed, "В проектах, у людей и в сериях доступна общая история встреч. Открывайте собеседников, конспекты и заметки прямо в списке. В серию можно добавить прошедшую встречу.")]),
            update("recording", "Запись встречи", "record.circle", "record", [
                ("recording.series", .added, "Для регулярных встреч создайте серию с проектом, человеком и числом участников. При записи или импорте можно добавить разового гостя."),
                ("recording.series-suggestion", .added, "При записи After может выбрать серию по повторяющемуся событию календаря. Для записи и импорта доступны подсказки по прошлым встречам в той же папке."),
                ("recording.voice-reference", .added, "В «Собеседниках» можно выбрать подписанный голос для серии. На другой встрече в той же папке сравните голоса на Mac и подтвердите предложенное имя."),
                ("recording.speaker-review", .changed, "В «Собеседниках» можно проверить реплику каждого голоса, подписать его или пересчитать голоса. Новое распознавание учитывает ваш выбор."),
                ("recording.track-integrity", .fixed, "Если дорожку микрофона не удалось извлечь, After сохраняет исходную запись и сообщает об ошибке. Обработку можно повторить.")]),
            update("notes", "Заметки", "note.text", "notes", [
                ("notes.background-save", .changed, "В библиотеке заметки автоматически сохраняются в фоне. Пока идёт запись, можно продолжать печатать."),
                ("notes.reload-failure", .fixed, "Если сохранённую версию не удалось прочитать, черновик остаётся в редакторе."),
                ("notes.row-storage", .changed, "After сохраняет каждую заметку отдельно. Перед переходом на новый формат приложение создаёт резервную копию базы. After 0.19.0 не откроет обновлённую базу.")]),
            update("knowledgeBase", "База знаний", "books.vertical", "features", feature: .knowledgeBase, [
                ("knowledge.note-search", .changed, "При поиске заметок через Джарвиса After больше не проверяет все записи встреч. Поиск по словам работает без модели."),
                ("knowledge.meeting-index", .changed, "При повторном поиске After обновляет индекс изменённых встреч. После перезапуска приложение сверяет индекс с файлами.")]),
            update("queue", "Фоновые задачи", "list.bullet.rectangle", "ai", [
                ("queue.meeting-refresh", .changed, "После обработки встречи After обновляет её данные, не прерывая работу с другой встречей.")]),
            update("assistant", "Джарвис", "sparkle", "features", feature: .assistant, [
                ("assistant.local-hybrid", .added, "Когда ответы и смысловой поиск работают локально, Джарвис ищет в материалах и по словам, и по смыслу. Без готового индекса остаётся поиск по словам.")])
        ])
    ]

    static func updates(from previous: String?, through current: String) -> [ReleaseFeatureUpdate] {
        guard let upper = ReleaseVersion(current) else { return [] }
        let lower = previous.flatMap(ReleaseVersion.init)
        let eligible = entries.filter {
            guard let version = ReleaseVersion($0.version) else { return false }
            return version <= upper && (lower.map { version > $0 } ?? (version == upper))
        }
        var result: [ReleaseFeatureUpdate] = []
        for entry in eligible {
            for update in entry.updates {
                if let index = result.firstIndex(where: { $0.id == update.id }) {
                    let earlier = result[index]
                    result[index] = ReleaseFeatureUpdate(id: update.id, titleKey: update.titleKey, icon: update.icon,
                                                        requiredFeature: update.requiredFeature, settingsSection: update.settingsSection,
                                                        isNewFeature: earlier.isNewFeature || update.isNewFeature,
                                                        changes: earlier.changes + update.changes.filter { change in !earlier.changes.contains { $0.id == change.id } })
                } else { result.append(update) }
            }
        }
        return result
    }
    static var featureIDs: Set<String> {
        Set(entries.flatMap(\.updates).map(\.id))
            .union(AppFeature.allCases.map(\.rawValue))
            .union(["meetings", "notes", "recording", "import", "summary", "sources", "queue", "trash", "appearance", "whats-new"])
    }
    static var latestVersion: String { entries.last?.version ?? "" }
}
